"""Independent HTTP peers, bound to loopback with ephemeral keys and ports."""
import asyncio
import base64
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from ipaddress import ip_address
import ssl

from aioquic.asyncio import QuicConnectionProtocol, serve
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import HandshakeCompleted, ProtocolNegotiated, StreamDataReceived
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.x509.oid import NameOID
from h2.config import H2Configuration
from h2.connection import H2Connection
from h2.settings import SettingCodes, Settings
from h2.events import RequestReceived, StreamEnded, StreamReset, WindowUpdated
from h2.events import DataReceived as H2Data
from websockets.asyncio.server import serve as ws_serve
from websockets.exceptions import ConnectionClosed
from websockets.frames import Opcode
from websockets.protocol import Protocol, Side
from websockets.server import ServerProtocol

HOST = "127.0.0.1"
DNS = "http-test.invalid"


TLS12 = {
    "http2-tls12": "ECDHE-ECDSA-AES128-GCM-SHA256",
    "http2-tls12-rsa": "ECDHE-RSA-AES256-GCM-SHA384",
    "http2-tls12-chacha": "ECDHE-ECDSA-CHACHA20-POLY1305",
}


def certificates(folder, *, rsa_leaf=False):
    now = datetime.now(timezone.utc)
    root = ec.generate_private_key(ec.SECP256R1())
    key = rsa.generate_private_key(65537, 2048) if rsa_leaf else ec.generate_private_key(ec.SECP256R1())
    issuer = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Temporary Kephal test root")])
    for ca, filename, subject, private in [(True, "ca.pem", issuer, root),
            (False, "server.pem", x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, DNS)]), key)]:
        builder = (x509.CertificateBuilder().subject_name(subject).issuer_name(issuer)
                   .public_key(private.public_key()).serial_number(x509.random_serial_number())
                   .not_valid_before(now - timedelta(minutes=10))
                   .not_valid_after(now + timedelta(days=1))
                   .add_extension(x509.BasicConstraints(ca=ca, path_length=None), True))
        if not ca:
            builder = builder.add_extension(x509.SubjectAlternativeName([
                x509.DNSName(DNS), x509.DNSName("localhost"),
                x509.IPAddress(ip_address(HOST)), x509.IPAddress(ip_address("::1")),
                # A dNSName with digits cannot authenticate an IP origin.
                x509.DNSName("127.0.0.2"),
            ]), False)
        cert = builder.sign(root, hashes.SHA256())
        (folder / filename).write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    (folder / "key.pem").write_bytes(key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))


def tls(folder, protocol, *, check_origin=False):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(folder / "server.pem", folder / "key.pem")
    ctx.set_alpn_protocols([protocol])

    def check_sni(connection, name, context):
        if name in (HOST, "::1"):
            return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME
    if check_origin:
        ctx.set_servername_callback(check_sni)
    return ctx


class Requests:
    """One instance per connection. A new socket cannot satisfy the barrier."""
    def __init__(self):
        self.inputs = {}
        self.barrier = []

    def begin(self, sid, headers):
        self.inputs[sid] = (dict(headers), bytearray())

    def data(self, sid, body, reply):
        headers, data = self.inputs[sid]
        if headers[b":path"] == b"/partial-upload" and body and not data:
            reply(sid, b"accepted")
        data.extend(body)

    def complete(self, sid, reply):
        headers, data = self.inputs.pop(sid)
        path = headers[b":path"]
        if path.startswith(b"/barrier/"):
            _, _, count, index = path.split(b"/")
            if headers[b":method"] == b"POST":
                assert data == b"u" * 4096
            self.barrier.append((sid, index))
            if len(self.barrier) == int(count):
                for stream, number in reversed(self.barrier):
                    reply(stream, number)
                self.barrier.clear()
            return
        if path == b"/stall":
            return
        authorities = (b"127.0.0.1:", b"[::1]:") if path == b"/ip" else (b"http-test.invalid:",)
        if headers.get(b"x-case") != b"test" or not headers[b":authority"].startswith(authorities):
            reply(sid, b"wrong request headers")
        elif headers[b":method"] == b"HEAD":
            reply(sid, None)
        elif path == b"/window":
            reply(sid, b"w" * 65536)
        elif path == b"/large":
            reply(sid, b"x" * 1_100_000)
        elif path == b"/partial-upload":
            return
        elif path == b"/upload":
            assert b"content-length" not in headers and b"transfer-encoding" not in headers
            reply(sid, bytes(data))
        elif path == b"/echo?q=1":
            reply(sid, bytes(data))
        else:
            reply(sid, b"ok")


def response_headers(body):
    length = len(body) if body is not None else 2
    return [(b":status", b"200"), (b"x-confirmed", b"yes"), (b"content-length", str(length).encode())]


class WebSocketStreams:
    """Use the same independent RFC 6455 parser on H2 and H3 DATA."""
    def __init__(self, headers, data, scheme):
        self.headers, self.data, self.scheme = headers, data, scheme
        self.open = {}
        self.stalled = set()
        self.reset = set()

    def begin(self, sid, fields):
        h = dict(fields)
        if h[b":method"] != b"CONNECT":
            return False
        assert h[b":scheme"] == self.scheme and h[b":authority"].startswith(b"http-test.invalid:")
        assert h[b":protocol"] == b"websocket" and h[b"sec-websocket-version"] == b"13"
        assert h[b"sec-websocket-protocol"] == b"echo, chat" and h[b"x-case"] == b"tunnel"
        assert not {b"sec-websocket-key", b"connection", b"upgrade", b"content-length", b"host"} & h.keys()
        path = h[b":path"]
        sub = b"other" if path == b"/unrequested" else b"chat"
        status = b"403" if path == b"/reject" else b"200"
        self.open[sid] = Protocol(Side.SERVER, max_size=4 << 20)
        self.headers(sid, [(b":status", status), (b"sec-websocket-protocol", sub)])
        if path == b"/stall-writes":
            self.stalled.add(sid)
        elif path == b"/reset":
            self.reset.add(sid)
        elif path == b"/close":
            ws = self.open[sid]
            ws.send_close(4002, "finished")
            self.data(sid, b"".join(ws.data_to_send()), True)
        return True

    def receive(self, sid, payload):
        ws = self.open.get(sid)
        if ws is None:
            return False
        ws.receive_data(payload)
        for frame in ws.events_received():
            if frame.opcode == Opcode.BINARY:
                ws.send_binary(frame.data)
            elif frame.opcode == Opcode.TEXT:
                ws.send_text(frame.data[:1], fin=False)
                ws.send_ping(b"test")
                ws.send_continuation(frame.data[1:], fin=True)
            elif frame.opcode == Opcode.PONG:
                assert frame.data == b"test"
                ws.send_text(b"pong received")
        wire = ws.data_to_send()
        # A lone EOF acknowledges a server-initiated Close + END_STREAM.
        if any(wire):
            self.data(sid, b"".join(wire), b"" in wire)
        return True


async def h2_peer(reader, writer, *, extended=True):
    conn = H2Connection(config=H2Configuration(client_side=False))
    if extended:
        conn.local_settings = Settings(client=False, initial_values={SettingCodes.ENABLE_CONNECT_PROTOCOL: 1})
    conn.initiate_connection()
    # The client advertises 64 KiB for responses. Offer a different cap
    # for requests so neither side can accidentally use the wrong value.
    conn.update_settings({SettingCodes.MAX_FRAME_SIZE: 32768})
    conn.ping(b"testping")
    requests, pending = Requests(), {}
    large_uploads = set()

    def send_more(sid):
        while sid in pending:
            data, fin = pending[sid]
            n = min(len(data), conn.local_flow_control_window(sid), conn.max_outbound_frame_size)
            if n <= 0:
                break
            conn.send_data(sid, data[:n].tobytes(), end_stream=fin and n == len(data))
            if n == len(data):
                pending.pop(sid)
            else:
                pending[sid] = data[n:], fin

    def queue(sid, body, fin):
        if sid in pending:
            body = pending[sid][0].tobytes() + body
        pending[sid] = memoryview(body), fin
        send_more(sid)

    websockets = WebSocketStreams(conn.send_headers, queue, b"https" if writer.get_extra_info("ssl_object") else b"http")

    def reply(sid, body):
        conn.send_headers(sid, response_headers(body), end_stream=not body)
        if body:
            queue(sid, body, True)

    try:
        writer.write(conn.data_to_send())
        while data := await reader.read(65536):
            # receive_data applies the entire buffer before returning events.
            # A request and its cancellation can arrive in the same read.
            events = conn.receive_data(data)
            split = hold_reads = False
            resets = {ev.stream_id for ev in events if isinstance(ev, StreamReset)}
            for sid in resets:
                pending.pop(sid, None)
                requests.inputs.pop(sid, None)
                large_uploads.discard(sid)
                websockets.open.pop(sid, None)
                websockets.stalled.discard(sid)
                websockets.reset.discard(sid)
            for event in events:
                if getattr(event, "stream_id", None) in resets:
                    if isinstance(event, H2Data):
                        conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                    continue
                if isinstance(event, RequestReceived):
                    if not websockets.begin(event.stream_id, event.headers):
                        requests.begin(event.stream_id, event.headers)
                        if dict(event.headers)[b":path"] == b"/continue-upload":
                            conn.send_headers(event.stream_id, response_headers(b"ok"))
                elif isinstance(event, H2Data):
                    if event.stream_id in websockets.stalled:
                        # Restore the connection-level window only.
                        conn.increment_flow_control_window(event.flow_controlled_length)
                        continue
                    if event.stream_id in websockets.reset:
                        conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                        conn.reset_stream(event.stream_id, 8)
                        continue
                    if not websockets.receive(event.stream_id, event.data):
                        if len(event.data) > 16384:
                            large_uploads.add(event.stream_id)
                        headers, received = requests.inputs[event.stream_id]
                        if headers[b":path"] == b"/paced-upload" and (
                                len(received) // 65536 != (len(received) + len(event.data)) // 65536):
                            await asyncio.sleep(.035)
                        requests.data(event.stream_id, event.data, reply)
                    conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
                elif isinstance(event, StreamEnded):
                    sid = event.stream_id
                    if websockets.open.pop(sid, None) is not None:
                        continue
                    path = requests.inputs[sid][0][b":path"]
                    split |= path in (b"/split-frame", b"/frame-limits")
                    if path == b"/continue-upload":
                        _, body = requests.inputs.pop(sid)
                        assert body == (b"a" * (90*1024 + 7) + b"b" * (90*1024 + 7))
                        conn.send_data(sid, b"ok", end_stream=True)
                    elif path == b"/hold-reads":
                        # Advertise more credit than the TCP send queue can
                        # hold, then stop draining it. Do not withhold H2
                        # credit: this exercises real socket backpressure.
                        del requests.inputs[sid]
                        conn.update_settings({SettingCodes.INITIAL_WINDOW_SIZE: 32 << 20})
                        conn.increment_flow_control_window(32 << 20)
                        reply(sid, b"ready")
                        hold_reads = True
                    elif path == b"/current-limit":
                        del requests.inputs[sid]
                        reply(sid, str(conn.max_outbound_frame_size).encode())
                    elif path == b"/frame-limits":
                        _, body = requests.inputs.pop(sid)
                        if sid not in large_uploads or conn.max_outbound_frame_size != 65536:
                            reply(sid, b"frame limits did not match")
                        else:
                            reply(sid, bytes(body))
                    else:
                        requests.complete(sid, reply)
                    large_uploads.discard(sid)
                elif isinstance(event, WindowUpdated):
                    for sid in list(pending):
                        if event.stream_id in (0, sid):
                            send_more(sid)
            wire = conn.data_to_send()
            if split:
                # Leave both an incomplete frame header and an incomplete
                # DATA frame across separate, delayed transport reads.
                writer.write(wire[:5])
                await writer.drain()
                await asyncio.sleep(.006)
                writer.write(wire[5:-1])
                await writer.drain()
                await asyncio.sleep(.006)
                wire = wire[-1:]
            writer.write(wire)
            await writer.drain()
            if hold_reads:
                await asyncio.sleep(.85)
    except (ConnectionError, ssl.SSLError):
        pass
    finally:
        writer.close()


async def http1_peer(reader, writer):
    try:
        while head := await reader.readuntil(b"\r\n\r\n"):
            request, *fields = head.split(b"\r\n")
            body = b"ok"
            if request.startswith(b"POST /echo?q=1 "):
                length = next(int(h.split(b":", 1)[1]) for h in fields if h.lower().startswith(b"content-length:"))
                assert 0 <= length <= 2 << 20
                body = await reader.readexactly(length)
            writer.write(b"HTTP/1.1 200 OK\r\nx-confirmed: yes\r\nContent-Length: %d\r\n\r\n" % len(body))
            if request.startswith(b"GET /split-frame "):
                await writer.drain()
                await asyncio.sleep(0.002)
            writer.write(body)
            await writer.drain()
    except (ConnectionError, asyncio.IncompleteReadError, ssl.SSLError):
        pass
    finally:
        writer.close()


class StreamPeer(QuicConnectionProtocol):
    """An application protocol without HTTP framing, including server opens."""

    def quic_event_received(self, event):
        if isinstance(event, HandshakeCompleted):
            assert event.alpn_protocol == "echo-test"
            self._quic.send_stream_data(1, b"server", end_stream=True)
        elif isinstance(event, StreamDataReceived):
            sid = event.stream_id
            if sid == 8:
                if event.end_stream:
                    self._quic.reset_stream(sid, error_code=17)
            elif sid == 1:
                if event.end_stream:
                    self._quic.send_stream_data(7, b"", end_stream=True)
            elif sid == 2:
                self._quic.send_stream_data(3, event.data, end_stream=event.end_stream)
            elif sid & 3 == 2:
                # A unidirectional stream needs a separate return stream.
                if event.end_stream:
                    reply = self._quic.get_next_available_stream_id(is_unidirectional=True)
                    self._quic.send_stream_data(reply, event.data, end_stream=True)
            elif sid != 12:
                self._quic.send_stream_data(sid, event.data, end_stream=event.end_stream)


class H3Peer(QuicConnectionProtocol):
    http = None
    early_body = None
    verifier = None

    def reply(self, sid, body):
        self.http.send_headers(sid, response_headers(body), end_stream=not body)
        if body:
            self.http.send_data(sid, body, end_stream=True)

    def quic_event_received(self, event):
        if isinstance(event, ProtocolNegotiated):
            self.http = H3Connection(self._quic)
            self.requests = Requests()
            self.websockets = WebSocketStreams(self.http.send_headers, self.http.send_data, b"https")
        if self.http:
            for ev in self.http.handle_event(event):
                if isinstance(ev, HeadersReceived):
                    if self.websockets.begin(ev.stream_id, ev.headers):
                        continue
                    self.requests.begin(ev.stream_id, ev.headers)
                    if dict(ev.headers)[b":path"] == b"/continue-upload":
                        self.http.send_headers(ev.stream_id, response_headers(b"ok"))
                        self.transmit()
                    elif dict(ev.headers)[b":path"] == b"/early":
                        self.reply(ev.stream_id, b"accepted")
                        self.transmit()
                elif isinstance(ev, DataReceived):
                    if ev.stream_id in self.websockets.reset:
                        self.websockets.reset.discard(ev.stream_id)
                        self._quic.stop_stream(ev.stream_id, 0x10C)
                        self._quic.reset_stream(ev.stream_id, 0x10C)
                        continue
                    if self.websockets.receive(ev.stream_id, ev.data):
                        if ev.stream_ended:
                            del self.websockets.open[ev.stream_id]
                        continue
                    self.requests.data(ev.stream_id, ev.data, self.reply)
                else:
                    continue
                if ev.stream_ended:
                    headers, _ = self.requests.inputs[ev.stream_id]
                    if headers[b":path"] in (b"/early", b"/verify-early"):
                        _, body = self.requests.inputs.pop(ev.stream_id)
                        if headers[b":path"] == b"/early":
                            self.early_body = bytes(body)
                        else:
                            self.verifier = ev.stream_id
                        if self.early_body is not None and self.verifier is not None:
                            self.reply(self.verifier, self.early_body)
                            self.early_body = self.verifier = None
                    elif headers[b":path"] == b"/continue-upload":
                        _, body = self.requests.inputs.pop(ev.stream_id)
                        assert body == (b"a" * (90*1024 + 7) + b"b" * (90*1024 + 7))
                        self.http.send_data(ev.stream_id, b"ok", end_stream=True)
                    elif headers[b":path"] == b"/separate-fin":
                        del self.requests.inputs[ev.stream_id]
                        self.http.send_headers(ev.stream_id, response_headers(b"ok"))
                        self.http.send_data(ev.stream_id, b"ok", end_stream=False)
                        self.transmit()
                        self._quic.send_stream_data(ev.stream_id, b"", end_stream=True)
                    else:
                        self.requests.complete(ev.stream_id, self.reply)


async def ws_peer(socket):
    try:
        if socket.request.path == "/fragment?case=1":
            assert socket.request.headers["X-Case"] == "hello"
            assert socket.subprotocol == "chat"
            assert await socket.recv() == "hello 指令"

            async def parts():
                yield "分"
                pong = await socket.ping(b"test")
                await asyncio.wait_for(pong, 2)
                yield "片"

            await socket.send(parts())
            for _ in range(6):
                await socket.send(await socket.recv())
            await socket.close(4001, "finished")
        elif socket.request.path == "/stall":
            await socket.wait_closed()
        elif socket.request.path == "/limit":
            await socket.send([b"abc", b"def"])
            await socket.wait_closed()
        elif socket.request.path == "/partial":
            socket.transport.write(b"\x82\x06a")
            await asyncio.sleep(.15)
            socket.transport.write(b"bcdef")
            await socket.wait_closed()
        elif socket.request.path == "/invalid":
            socket.transport.write(b"\x81\x80" + bytes(4))
            await socket.wait_closed()
        else:
            async for message in socket:
                await socket.send(message)
    except ConnectionClosed:
        pass


PROXIES = ("connect", "secureproxy", "socks5", "socks5h", "wssproxy")


async def tunnel(mode, port, reader, writer):
    async def relay(source, target):
        try:
            while data := await source.read(64 * 1024):
                target.write(data)
                await target.drain()
        except ConnectionError:
            pass
        finally:
            target.close()

    async def field():
        return await reader.readexactly((await reader.readexactly(1))[0])

    try:
        if mode in ("connect", "secureproxy"):
            head = await reader.readuntil(b"\r\n\r\n")
            assert head.startswith(b"CONNECT http-test.invalid:443 HTTP/1.1\r\n")
            assert b"Proxy-Authorization: Basic " + base64.b64encode(b"user:p@ss") in head
            writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        else:
            assert await reader.readexactly(1) == b"\x05"
            assert 2 in await field()
            writer.write(b"\x05\x02")
            assert await reader.readexactly(1) == b"\x01"
            assert await field() == b"user" and await field() == b"p@ss"
            writer.write(b"\x01\x00")
            assert await reader.readexactly(3) == b"\x05\x01\x00"
            if mode == "socks5":
                assert await reader.readexactly(5) == b"\x01\x7f\x00\x00\x01"
                assert int.from_bytes(await reader.readexactly(2), "big") == 80
            else:
                assert await reader.readexactly(1) == b"\x03" and await field() == DNS.encode()
                assert int.from_bytes(await reader.readexactly(2), "big") == 443
            writer.write(b"\x05\x00\x00\x01" + bytes(6))
        rx, tx = await asyncio.open_connection(HOST, port)
        await asyncio.gather(relay(reader, tx), relay(rx, writer))
    finally:
        writer.close()


async def fallback_peer(reader, writer):
    if writer.get_extra_info("ssl_object").selected_alpn_protocol() == "h2":
        return await h2_peer(reader, writer, extended=False)
    try:
        server = ServerProtocol()
        server.receive_data(await reader.readuntil(b"\r\n\r\n"))
        server.send_response(server.accept(server.events_received()[0]))
        server.send_text(b"fallback")
        writer.writelines(server.data_to_send())
        await writer.drain()
    finally:
        writer.close()


@asynccontextmanager
async def peer(folder, mode):
    mode = {"ws-h2c": "h2c", "ws-h2": "http2", "ws-h3": "http3"}.get(mode, mode)
    if mode in PROXIES:
        target = "wss" if mode == "wssproxy" else "plain" if mode == "socks5" else "http2"
        context = tls(folder, "http/1.1") if mode == "secureproxy" else None
        async with peer(folder, target) as target_port:
            async def handler(reader, writer):
                await tunnel(mode, target_port, reader, writer)

            async with await asyncio.start_server(handler, HOST, 0, ssl=context) as proxy:
                yield proxy.sockets[0].getsockname()[1]
        return
    if mode in ("ws", "wss"):
        context = tls(folder, "http/1.1") if mode == "wss" else None
        async with ws_serve(ws_peer, HOST, 0, ssl=context, subprotocols=["chat"],
                            compression=None, close_timeout=1, ping_interval=None) as server:
            yield server.sockets[0].getsockname()[1]
        return
    if mode in ("http3", "quic", "loss", "mtu", "delayed"):
        alpn = "echo-test" if mode == "quic" else "h3"
        config = QuicConfiguration(is_client=False, alpn_protocols=[alpn])
        config.load_cert_chain(folder / "server.pem", folder / "key.pem")
        faults = set()

        initial_credits = []
        loss_until = 0.0

        class RecoveryPeer(H3Peer):
            def reply(self, sid, body):
                nonlocal loss_until
                if mode == "loss" and body == b"accepted":
                    loss_until = asyncio.get_running_loop().time() + 0.05
                if mode == "delayed":
                    # Observe the grant before the server sends response data.
                    initial_credits.append(self._quic._streams[sid].max_stream_data_remote)
                super().reply(sid, body)
                # The first request proves the handshake and path are live.
                # Only disrupt client application packets after this point.
                faults.add("ready")

        handler = StreamPeer if mode == "quic" else H3Peer if mode == "http3" else RecoveryPeer
        server = await serve(HOST, 0, configuration=config, create_protocol=handler,
                             retry=mode in ("loss", "quic"))
        if mode == "loss":
            receive = server.datagram_received
            held = None

            def drop_and_reorder(data, addr):
                nonlocal held
                if "initial" not in faults:
                    faults.add("initial")
                    return
                # Force retransmission after the reply has reached the
                # application. Ordinary ACKs and small requests still pass.
                if len(data) > 1000 and asyncio.get_running_loop().time() < loss_until:
                    faults.add("after-response")
                    return
                # Short header (1-RTT). Skip small, ACK-only datagrams.
                if "ready" in faults and data and not data[0] & 0x80 and len(data) > 54:
                    if "stream" not in faults:
                        faults.add("stream")
                        return
                    if "reordered" not in faults:
                        if held is None:
                            held = data, addr
                            return
                        faults.add("reordered")
                        receive(data, addr)
                        receive(*held)
                        held = None
                        return
                receive(data, addr)

            server.datagram_received = drop_and_reorder
        elif mode == "delayed":
            receive = server.datagram_received
            loop = asyncio.get_running_loop()

            def delayed(data, addr):
                loop.call_later(0.010, receive, data, addr)

            server.datagram_received = delayed
        elif mode == "mtu":
            receive = server.datagram_received
            dropped = 0

            def reduce_mtu(data, addr):
                nonlocal dropped
                if "ready" in faults and len(data) > 1200:
                    dropped += 1
                    return
                receive(data, addr)

            server.datagram_received = reduce_mtu
        try:
            yield server._transport.get_extra_info("sockname")[1]
            if mode == "delayed":
                if len(initial_credits) != 21 or min(initial_credits) < 65536:
                    raise AssertionError(f"delayed response received insufficient credit {initial_credits}")
                print(f"  {len(initial_credits)} replies granted at least {min(initial_credits)} bytes", flush=True)
            if mode == "mtu":
                if "ready" not in faults:
                    raise AssertionError("path did not become ready")
                print(f"  dropped {dropped} datagrams larger than 1200 bytes", flush=True)
            if mode == "loss" and faults != {"initial", "ready", "stream", "reordered", "after-response"}:
                raise AssertionError(f"missing loss or reordering coverage, saw {faults}")
        finally:
            server.close()
    else:
        context = None if mode in ("h2c", "plain") else tls(folder, "http/1.1" if mode == "http1" else "h2", check_origin=True)
        if mode in TLS12:
            context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_2
            context.set_ciphers(TLS12[mode])
        handler = http1_peer if mode in ("http1", "plain") else h2_peer
        if mode == "ws-fallback":
            context.set_alpn_protocols(["h2", "http/1.1"])
            handler = fallback_peer
        async with await asyncio.start_server(handler, HOST, 0, ssl=context) as server:
            yield server.sockets[0].getsockname()[1]
