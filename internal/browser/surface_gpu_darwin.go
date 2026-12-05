package browser

import "kephal.dev/machframe"

type textureReceiver struct {
	listener *machframe.Listener
}

func newTextureReceiver() *textureReceiver {
	listener, err := machframe.Listen()
	if err != nil {
		return nil
	}
	return &textureReceiver{listener: listener}
}

func (r *textureReceiver) hello() (string, string) { return "iosurface", r.listener.Name() }
func (*textureReceiver) ready(uint32)              {}
func (r *textureReceiver) close()                  { r.listener.Close() }

func (r *textureReceiver) receive(msg EngineMsg) (TextureFrame, func(), error) {
	surface, err := r.listener.Receive(msg.Pool, msg.FrameID)
	if err != nil {
		return TextureFrame{}, nil, err
	}
	return TextureFrame{Handle: surface}, func() { machframe.Release(surface) }, nil
}
