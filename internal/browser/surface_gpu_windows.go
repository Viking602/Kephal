package browser

import (
	"fmt"

	"github.com/egoist/mygo/kephalimage"
	"golang.org/x/sys/windows"
)

const maxCachedTextureHandles = 64

type cachedTextureHandle struct {
	src uint64
	dst windows.Handle
}

type textureReceiver struct {
	engine  windows.Handle
	stream  uint64
	probe   *kephalimage.TextureProbe
	handles map[uint64]cachedTextureHandle
	order   []uint64
}

func newTextureReceiver() *textureReceiver {
	probe := kephalimage.NewTextureProbe()
	if probe == nil {
		return nil
	}
	return &textureReceiver{stream: kephalimage.NewTextureStream(), probe: probe}
}

func (r *textureReceiver) hello() (string, string) { return "d3d11", "" }

func (r *textureReceiver) ready(pid uint32) {
	r.closeEngine()
	if pid != 0 {
		r.engine, _ = windows.OpenProcess(windows.PROCESS_DUP_HANDLE, false, pid)
	}
}

func (r *textureReceiver) close() {
	r.closeEngine()
	r.probe.Close()
}

func (r *textureReceiver) closeEngine() {
	r.closeHandles()
	if r.engine != 0 {
		_ = windows.CloseHandle(r.engine)
		r.engine = 0
	}
}

func (r *textureReceiver) closeHandles() {
	for _, entry := range r.handles {
		if entry.dst != 0 {
			_ = windows.CloseHandle(entry.dst)
		}
	}
	r.handles = nil
	r.order = nil
}

func (r *textureReceiver) receive(msg EngineMsg) (TextureFrame, func(), error) {
	if r.engine == 0 || msg.Handle == 0 || msg.Pool == 0 || msg.Pool > 0xffffffff {
		return TextureFrame{}, nil, fmt.Errorf("invalid shared D3D11 texture lease")
	}
	id := r.stream | msg.Pool
	if entry, ok := r.handles[msg.Pool]; ok {
		if entry.src == msg.Handle && entry.dst != 0 {
			return TextureFrame{Handle: uintptr(entry.dst), ID: id}, func() {}, nil
		}
		if entry.dst != 0 {
			_ = windows.CloseHandle(entry.dst)
		}
		delete(r.handles, msg.Pool)
	}
	var handle windows.Handle
	err := windows.DuplicateHandle(r.engine, windows.Handle(msg.Handle), windows.CurrentProcess(), &handle, 0, false, windows.DUPLICATE_SAME_ACCESS)
	if err != nil {
		return TextureFrame{}, nil, err
	}
	if err := r.probe.Check(uintptr(handle), id); err != nil {
		_ = windows.CloseHandle(handle)
		return TextureFrame{}, nil, err
	}
	if r.handles == nil {
		r.handles = make(map[uint64]cachedTextureHandle, 16)
	}
	for len(r.order) >= maxCachedTextureHandles {
		oldPool := r.order[0]
		r.order = r.order[1:]
		if old, ok := r.handles[oldPool]; ok {
			if old.dst != 0 {
				_ = windows.CloseHandle(old.dst)
			}
			delete(r.handles, oldPool)
		}
	}
	r.handles[msg.Pool] = cachedTextureHandle{src: msg.Handle, dst: handle}
	r.order = append(r.order, msg.Pool)
	return TextureFrame{Handle: uintptr(handle), ID: id}, func() {}, nil
}
