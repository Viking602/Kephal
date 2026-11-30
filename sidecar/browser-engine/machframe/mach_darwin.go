package machframe

import (
	"crypto/rand"
	"errors"
	"fmt"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
)

const (
	complexMessage    = 0x80000000
	copySend          = 19
	portSend          = 17
	messageID         = 0x56545846
	portLimitsInfo    = 1 // MACH_PORT_LIMITS_INFO
	portLimitsCount   = 1 // MACH_PORT_LIMITS_INFO_COUNT
	portQueueLimit    = 64
	machSendTimedOut  = 0x10000004 // MACH_SEND_TIMED_OUT
)

// ErrQueueFull reports transient Mach port backpressure when the receiver has
// not yet drained queued surface descriptors.
var ErrQueueFull = errors.New("browser IOSurface Mach queue full")

type portLimits struct {
	qlimit uint32
}

type message struct {
	bits, size, remote, local, voucher, id uint32
	count, port, pad1                      uint32
	pad2                                   uint16
	disposition, descriptor                uint8
	slot, frame                            uint64
}

var api struct {
	once            sync.Once
	ok              bool
	task, bootstrap uint32
	special         func(uint32, int32, *uint32) int32
	allocate        func(uint32, int32, *uint32) int32
	setAttributes   func(uint32, uint32, int32, unsafe.Pointer, uint32) int32
	deallocate      func(uint32, uint32) int32
	destroy         func(uint32, uint32) int32
	register        func(uint32, string, uint32, uint64) int32
	lookup          func(uint32, string, *uint32) int32
	msg             func(unsafe.Pointer, uint32, uint32, uint32, uint32, uint32, uint32) int32
	destroyMsg      func(unsafe.Pointer)
	exportSurface   func(uintptr) uint32
	importSurface   func(uint32) uintptr
	retain          func(uintptr) uintptr
	release         func(uintptr)
}

func Available() bool {
	api.once.Do(func() {
		const root = "/System/Library/Frameworks/"
		system, err := purego.Dlopen("/usr/lib/libSystem.B.dylib", purego.RTLD_NOW|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		io, err := purego.Dlopen(root+"IOSurface.framework/IOSurface", purego.RTLD_NOW|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		cf, err := purego.Dlopen(root+"CoreFoundation.framework/CoreFoundation", purego.RTLD_NOW|purego.RTLD_GLOBAL)
		if err != nil {
			return
		}
		task, err := purego.Dlsym(system, "mach_task_self_")
		if err != nil {
			return
		}
		api.task = *(*uint32)(unsafe.Pointer(task))
		for _, f := range []struct {
			lib    uintptr
			name   string
			target any
		}{
			{system, "task_get_special_port", &api.special},
			{system, "mach_port_allocate", &api.allocate},
			{system, "mach_port_set_attributes", &api.setAttributes},
			{system, "mach_port_deallocate", &api.deallocate},
			{system, "mach_port_destroy", &api.destroy},
			{system, "bootstrap_register2", &api.register},
			{system, "bootstrap_look_up", &api.lookup},
			{system, "mach_msg", &api.msg},
			{system, "mach_msg_destroy", &api.destroyMsg},
			{io, "IOSurfaceCreateMachPort", &api.exportSurface},
			{io, "IOSurfaceLookupFromMachPort", &api.importSurface},
			{cf, "CFRetain", &api.retain},
			{cf, "CFRelease", &api.release},
		} {
			sym, err := purego.Dlsym(f.lib, f.name)
			if err != nil {
				return
			}
			purego.RegisterFunc(f.target, sym)
		}
		api.ok = api.special(api.task, 4, &api.bootstrap) == 0
	})
	return api.ok
}

type Listener struct {
	port uint32
	name string
}

func Listen() (*Listener, error) {
	if !Available() {
		return nil, fmt.Errorf("Mach surface transport unavailable")
	}
	name := "dev.kephal.browser." + rand.Text()
	var port uint32
	if status := api.allocate(api.task, 1, &port); status != 0 {
		return nil, fmt.Errorf("allocate Mach receive right: %d", status)
	}
	// Raise the kernel queue limit above MACH_PORT_QLIMIT_DEFAULT (5) so
	// 120 Hz ProMotion resize/scroll bursts never drop frames or trigger CPU
	// readback fallback before the GUI socket reader drains the port.
	limits := portLimits{qlimit: portQueueLimit}
	_ = api.setAttributes(api.task, port, portLimitsInfo, unsafe.Pointer(&limits), portLimitsCount)
	if status := api.register(api.bootstrap, name, port, 0); status != 0 {
		api.destroy(api.task, port)
		return nil, fmt.Errorf("register browser Mach endpoint: %d", status)
	}
	return &Listener{port: port, name: name}, nil
}

func (l *Listener) Name() string { return l.name }

func (l *Listener) Close() {
	api.register(api.bootstrap, l.name, 0, 0)
	api.destroy(api.task, l.port)
}

func (l *Listener) Receive(slot, frame uint64) (uintptr, error) {
	var buf struct {
		msg     message
		trailer [80]byte
	}
	p := unsafe.Pointer(&buf)
	const receiveNonblocking = 2 | 0x100
	if status := api.msg(p, receiveNonblocking, 0, uint32(unsafe.Sizeof(buf)), l.port, 0, 0); status != 0 {
		return 0, fmt.Errorf("receive browser IOSurface: %d", status)
	}
	defer api.destroyMsg(p)
	m := &buf.msg
	if m.bits&complexMessage == 0 || m.size != uint32(unsafe.Sizeof(*m)) ||
		m.id != messageID || m.count != 1 || m.descriptor != 0 || m.disposition != portSend ||
		m.slot != slot || m.frame != frame || m.port == 0 {
		return 0, fmt.Errorf("invalid browser IOSurface message")
	}
	surface := api.importSurface(m.port)
	if surface == 0 {
		return 0, fmt.Errorf("import browser IOSurface")
	}
	return surface, nil
}

type Sender uint32

func Dial(name string) (Sender, error) {
	var port uint32
	if status := api.lookup(api.bootstrap, name, &port); status != 0 {
		return 0, fmt.Errorf("look up browser Mach endpoint: %d", status)
	}
	return Sender(port), nil
}

func (s Sender) Close() {
	if s != 0 {
		api.deallocate(api.task, uint32(s))
	}
}

func (s Sender) Send(surface uintptr, slot, frame uint64) error {
	port := api.exportSurface(surface)
	if port == 0 {
		return fmt.Errorf("export browser IOSurface")
	}
	defer api.deallocate(api.task, port)
	m := message{
		bits: complexMessage | copySend, remote: uint32(s), id: messageID,
		count: 1, port: port, disposition: copySend, slot: slot, frame: frame,
	}
	m.size = uint32(unsafe.Sizeof(m))
	const sendNonblocking = 1 | 0x10
	if status := api.msg(unsafe.Pointer(&m), sendNonblocking, m.size, 0, 0, 0, 0); status != 0 {
		if uint32(status) == machSendTimedOut {
			return fmt.Errorf("send browser IOSurface: %w", ErrQueueFull)
		}
		return fmt.Errorf("send browser IOSurface: %d", status)
	}
	return nil
}

func Retain(surface uintptr) { api.retain(surface) }

func Release(surface uintptr) { api.release(surface) }
