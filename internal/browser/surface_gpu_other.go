//go:build !windows && !darwin

package browser

import "errors"

type textureReceiver struct{}

func newTextureReceiver() *textureReceiver       { return nil }
func (*textureReceiver) hello() (string, string) { return "", "" }
func (*textureReceiver) ready(uint32)            {}
func (*textureReceiver) close()                  {}
func (*textureReceiver) receive(EngineMsg) (TextureFrame, func(), error) {
	return TextureFrame{}, nil, errors.New("native browser textures unavailable")
}
