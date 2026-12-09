package browser

// Release an unsolicited GPU lease and request shared-memory frames. This also
// handles a surface reconnect to an engine that still has a texture in flight.
func (sc *SidecarConn) declineTextureFrame(msg EngineMsg) {
	_ = sc.Send(HostMsg{Type: "texture_fallback", TabID: msg.TabID})
	_ = sc.Send(HostMsg{Type: "texture_read", TabID: msg.TabID, Pool: msg.Pool, FrameID: msg.FrameID})
}
