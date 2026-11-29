package engine

import (
	"fmt"
	"image"
	"math"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"

	"vortex-browser-engine/internal/cef"
	"vortex-browser-engine/internal/output"
)

const textureFormat = "d3d11"
const textureSlots = 8

const (
	dxgiBGRA           = 87
	dxgiRGBA           = 28
	d3dCopyRegion      = 46 // ID3D11DeviceContext::CopySubresourceRegion
	d3dCopyResource    = 47
	d3dCreateTexture2D = 5
	d3dOpenShared      = 48  // ID3D11Device1::OpenSharedResource1
	d3dCreateFence     = 68  // ID3D11Device5::CreateFence
	d3dSignal          = 147 // ID3D11DeviceContext4::Signal
	d3dFlush           = 111
	dxgiGetAdapter     = 7 // IDXGIDevice::GetAdapter
	dxgiAdapterGetDesc = 8 // IDXGIAdapter::GetDesc
	dxgiAcquire        = 8
	dxgiRelease        = 9
	waitAbandoned      = 0x80
	waitTimeout        = 0x102
)

var (
	createD3D11Device = windows.NewLazySystemDLL("d3d11.dll").NewProc("D3D11CreateDevice")
	iidTexture2D      = windows.GUID{Data1: 0x6f15aaf2, Data2: 0xd208, Data3: 0x4e89, Data4: [8]byte{0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c}}
	iidDevice1        = windows.GUID{Data1: 0xa04bfb29, Data2: 0x08ef, Data3: 0x43d6, Data4: [8]byte{0xa4, 0x9c, 0xa9, 0xbd, 0xbd, 0xcb, 0xe6, 0x86}}
	iidDevice5        = windows.GUID{Data1: 0x8ffde202, Data2: 0xa0e7, Data3: 0x45df, Data4: [8]byte{0x9e, 0x01, 0xe8, 0x37, 0x80, 0x1b, 0x5e, 0xa0}}
	iidContext4       = windows.GUID{Data1: 0x917600da, Data2: 0xf58c, Data3: 0x4c33, Data4: [8]byte{0x98, 0xd8, 0x3e, 0x15, 0xb3, 0x90, 0xfa, 0x24}}
	iidFence          = windows.GUID{Data1: 0xaffde9d1, Data2: 0x1df7, Data3: 0x4bb7, Data4: [8]byte{0x8a, 0x34, 0x0f, 0x46, 0x25, 0x1d, 0xab, 0x80}}
	iidResource1      = windows.GUID{Data1: 0x30961379, Data2: 0x4609, Data3: 0x4a41, Data4: [8]byte{0x99, 0x8e, 0x54, 0xfe, 0x56, 0x7e, 0xe0, 0xc1}}
	iidKeyedMutex     = windows.GUID{Data1: 0x9d8e1289, Data2: 0xd7b3, Data3: 0x465f, Data4: [8]byte{0x81, 0x26, 0x25, 0x0e, 0x34, 0x9a, 0xf8, 0x5d}}
	iidDXGIDevice     = windows.GUID{Data1: 0x54ec77fa, Data2: 0x1377, Data3: 0x44e6, Data4: [8]byte{0x8c, 0x32, 0x88, 0xfd, 0x5f, 0x44, 0xc8, 0x4c}}
)

type dxgiAdapterDesc struct {
	description           [128]uint16
	vendorID              uint32
	deviceID              uint32
	subSysID              uint32
	revision              uint32
	dedicatedVideoMemory  uintptr
	dedicatedSystemMemory uintptr
	sharedSystemMemory    uintptr
	adapterLuidLow        uint32
	adapterLuidHigh       int32
}

type d3dTextureDesc struct {
	width, height, mipLevels, arraySize, format, count, quality uint32
	usage, bind, cpu, misc                                      uint32
}

type d3dMapped struct {
	data                 uintptr
	rowPitch, depthPitch uint32
}

type d3dBox struct {
	left, top, front, right, bottom, back uint32
}

// The prefix of cef_accelerated_paint_info_t on Windows, through extra.content_rect.
type cefD3DPaintInfo struct {
	size   uintptr
	handle uintptr
	format int32
	extra  struct {
		size      uintptr
		timestamp uint64
		codedSize cef.Size
		visible   cef.Rect
		content   cef.Rect
	}
}

type cefD3D struct {
	device, device1, context, context4, fence uintptr
	luid                                      string
	event                                     windows.Handle
	fenceValue                                uintptr
	staging                                   uintptr
	stageDesc                                 d3dTextureDesc
	scratch                                   []byte
}

//go:uintptrescapes
func d3dCall(obj uintptr, slot uintptr, args ...uintptr) uintptr {
	vtable := *(*uintptr)(unsafe.Pointer(obj))
	fn := *(*uintptr)(unsafe.Pointer(vtable + slot*unsafe.Sizeof(uintptr(0))))
	r, _, _ := syscall.SyscallN(fn, append([]uintptr{obj}, args...)...)
	return r
}

func d3dQuery(obj uintptr, iid *windows.GUID) uintptr {
	var result uintptr
	d3dCall(obj, 0, uintptr(unsafe.Pointer(iid)), uintptr(unsafe.Pointer(&result)))
	return result
}

func d3dRelease(obj uintptr) {
	if obj != 0 {
		d3dCall(obj, 2)
	}
}

func newAcceleratedSource() acceleratedSource {
	if unsafe.Sizeof(uintptr(0)) != 8 || createD3D11Device.Find() != nil {
		return nil
	}
	d := &cefD3D{}
	r, _, _ := createD3D11Device.Call(0, 1, 0, 0x20, 0, 0, 7,
		uintptr(unsafe.Pointer(&d.device)), 0, uintptr(unsafe.Pointer(&d.context)))
	if int32(r) < 0 {
		d.close()
		return nil
	}
	d.luid = queryDeviceAdapterLUID(d.device)
	d.device1 = d3dQuery(d.device, &iidDevice1)
	device5 := d3dQuery(d.device, &iidDevice5)
	defer d3dRelease(device5)
	d.context4 = d3dQuery(d.context, &iidContext4)
	if d.device1 == 0 || device5 == 0 || d.context4 == 0 {
		d.close()
		return nil
	}
	if int32(d3dCall(device5, d3dCreateFence, 0, 0,
		uintptr(unsafe.Pointer(&iidFence)), uintptr(unsafe.Pointer(&d.fence)))) < 0 {
		d.close()
		return nil
	}
	d.event, _ = windows.CreateEvent(nil, 0, 0, nil)
	if d.event == 0 {
		d.close()
		return nil
	}
	return d
}

func queryDeviceAdapterLUID(device uintptr) string {
	dxgiDev := d3dQuery(device, &iidDXGIDevice)
	if dxgiDev == 0 {
		return ""
	}
	defer d3dRelease(dxgiDev)
	var adapter uintptr
	if int32(d3dCall(dxgiDev, dxgiGetAdapter, uintptr(unsafe.Pointer(&adapter)))) < 0 || adapter == 0 {
		return ""
	}
	defer d3dRelease(adapter)
	var desc dxgiAdapterDesc
	if int32(d3dCall(adapter, dxgiAdapterGetDesc, uintptr(unsafe.Pointer(&desc)))) < 0 {
		return ""
	}
	if desc.adapterLuidHigh == 0 && desc.adapterLuidLow == 0 {
		return ""
	}
	return fmt.Sprintf("%d,%d", desc.adapterLuidHigh, desc.adapterLuidLow)
}

func (d *cefD3D) adapterLUID() string { return d.luid }

func (d *cefD3D) close() {
	if d.event != 0 {
		_ = windows.CloseHandle(d.event)
	}
	for _, obj := range []uintptr{d.staging, d.fence, d.context4, d.context, d.device1, d.device} {
		d3dRelease(obj)
	}
}

func (d *cefD3D) open(info uintptr) (uintptr, d3dTextureDesc, image.Rectangle, error) {
	if info == 0 {
		return 0, d3dTextureDesc{}, image.Rectangle{}, fmt.Errorf("missing CEF accelerated paint info")
	}
	paint := (*cefD3DPaintInfo)(unsafe.Pointer(info))
	handle := paint.handle
	var src uintptr
	var desc d3dTextureDesc
	if handle == 0 || int32(d3dCall(d.device1, d3dOpenShared, handle,
		uintptr(unsafe.Pointer(&iidTexture2D)), uintptr(unsafe.Pointer(&src)))) < 0 || src == 0 {
		return 0, desc, image.Rectangle{}, fmt.Errorf("open CEF shared D3D11 texture")
	}
	d3dCall(src, 10, uintptr(unsafe.Pointer(&desc))) // ID3D11Texture2D::GetDesc
	if desc.width == 0 || desc.height == 0 || desc.width > 16384 || desc.height > 16384 ||
		desc.count != 1 || (desc.format != dxgiBGRA && desc.format != dxgiRGBA) {
		d3dRelease(src)
		return 0, desc, image.Rectangle{}, fmt.Errorf("unsupported CEF texture description: %+v", desc)
	}
	return src, desc, paint.contentArea(desc.width, desc.height), nil
}

// CEF can letterbox the captured page into a new texture while its compositor
// catches up to a viewport resize. Copy the page area so those bars never reach the GUI.
func (p *cefD3DPaintInfo) contentArea(width, height uint32) image.Rectangle {
	bounds := image.Rect(0, 0, int(width), int(height))
	if p.size < unsafe.Sizeof(*p) || p.extra.size < unsafe.Sizeof(p.extra) {
		return bounds
	}
	area := func(r cef.Rect) image.Rectangle {
		x, y := int(r.X), int(r.Y)
		return image.Rectangle{Min: image.Pt(x, y), Max: image.Pt(x+int(r.Width), y+int(r.Height))}
	}
	visible := area(p.extra.visible).Intersect(bounds)
	if visible.Empty() {
		visible = bounds
	}
	if content := area(p.extra.content).Intersect(visible); !content.Empty() {
		return content
	}
	return visible
}

func (d *cefD3D) copyPaintArea(dst, src uintptr, desc d3dTextureDesc, area image.Rectangle) {
	if area.Dx() == int(desc.width) && area.Dy() == int(desc.height) {
		d3dCall(d.context, d3dCopyResource, dst, src)
		return
	}
	box := d3dBox{
		left: uint32(area.Min.X), top: uint32(area.Min.Y),
		right: uint32(area.Max.X), bottom: uint32(area.Max.Y), back: 1,
	}
	d3dCall(d.context, d3dCopyRegion, dst, 0, 0, 0, 0, src, 0, uintptr(unsafe.Pointer(&box)))
}

func (d *cefD3D) newTexture(desc *d3dTextureDesc) uintptr {
	var tex uintptr
	d3dCall(d.device, d3dCreateTexture2D, uintptr(unsafe.Pointer(desc)), 0, uintptr(unsafe.Pointer(&tex)))
	return tex
}

func (d *cefD3D) newShared(slot *textureSlot, desc d3dTextureDesc) error {
	desc.usage, desc.bind, desc.cpu, desc.misc = 0, 0x28, 0, 0x900
	tex := d.newTexture(&desc)
	if tex == 0 {
		return fmt.Errorf("allocate D3D11 shared texture")
	}
	mutex, resource := d3dQuery(tex, &iidKeyedMutex), d3dQuery(tex, &iidResource1)
	defer d3dRelease(resource)
	var handle windows.Handle
	if mutex == 0 || resource == 0 ||
		int32(d3dCall(resource, 13, 0, 0x80000001, 0, uintptr(unsafe.Pointer(&handle)))) < 0 {
		d3dRelease(mutex)
		d3dRelease(tex)
		return fmt.Errorf("share D3D11 texture")
	}
	slot.handle, slot.resource, slot.mutex = uintptr(handle), tex, mutex
	slot.release = func() {
		_ = windows.CloseHandle(handle)
		d3dRelease(mutex)
		d3dRelease(tex)
	}
	return nil
}

func (d *cefD3D) finishCopy() error {
	d.fenceValue++
	if int32(d3dCall(d.context4, d3dSignal, d.fence, d.fenceValue)) < 0 {
		return fmt.Errorf("signal D3D11 fence")
	}
	d3dCall(d.context, d3dFlush)
	if done := d3dCall(d.fence, 8); uint64(done) == math.MaxUint64 {
		return fmt.Errorf("D3D11 device removed")
	} else if done >= d.fenceValue {
		return nil
	}
	_ = windows.ResetEvent(d.event)
	if int32(d3dCall(d.fence, 9, d.fenceValue, uintptr(d.event))) < 0 {
		return fmt.Errorf("arm D3D11 fence")
	}
	status, err := windows.WaitForSingleObject(d.event, 250)
	done := d3dCall(d.fence, 8)
	if err != nil || status != windows.WAIT_OBJECT_0 || done < d.fenceValue || uint64(done) == math.MaxUint64 {
		return fmt.Errorf("wait for D3D11 texture copy (%d): %v", status, err)
	}
	return nil
}

func (d *cefD3D) publish(info uintptr, _ output.TextureSurface, ring *textureRing, frameID uint64) (*textureSlot, error) {
	src, sourceDesc, area, err := d.open(info)
	if err != nil {
		return nil, err
	}
	defer d3dRelease(src)
	desc := sourceDesc
	desc.width, desc.height = uint32(area.Dx()), uint32(area.Dy())
	if desc.format != dxgiBGRA {
		return nil, fmt.Errorf("CEF shared texture is not BGRA")
	}
	var skipMask uint32
	var slot *textureSlot
	for {
		var idx int
		slot, idx, err = ring.acquireFiltered(desc.width, desc.height, nil, skipMask)
		if err != nil {
			return nil, err
		}
		if slot.handle == 0 {
			if err := d.newShared(slot, desc); err != nil {
				slot.close()
				return nil, err
			}
		}
		nextMask := skipMask | (1 << uint(idx))
		hr := d3dCall(slot.mutex, dxgiAcquire, 0, 0)
		if hr == waitTimeout && !ring.hasFreeExcluding(nextMask) {
			hr = d3dCall(slot.mutex, dxgiAcquire, 0, 2)
		}
		if hr == 0 {
			break
		}
		if hr == waitTimeout {
			skipMask = nextMask
			continue
		}
		if hr == waitAbandoned {
			d3dCall(slot.mutex, dxgiRelease, 0)
			slot.close()
			slot.id, slot.width, slot.height = nextTextureSlot.Add(1), desc.width, desc.height
			if err := d.newShared(slot, desc); err != nil {
				slot.close()
				return nil, err
			}
			hr = d3dCall(slot.mutex, dxgiAcquire, 0, 2)
			if hr == 0 {
				break
			}
			if hr == waitTimeout {
				skipMask = nextMask
				continue
			}
		}
		return nil, fmt.Errorf("acquire D3D11 shared texture for write: %#x", hr)
	}
	d.copyPaintArea(slot.resource, src, sourceDesc, area)
	err = d.finishCopy()
	d3dCall(slot.mutex, dxgiRelease, 0)
	if err != nil {
		return nil, err
	}
	slot.frame = frameID
	return slot, nil
}

func (d *cefD3D) pixels(info uintptr, paint func([]byte, int, int)) error {
	src, sourceDesc, area, err := d.open(info)
	if err != nil {
		return err
	}
	defer d3dRelease(src)
	desc := sourceDesc
	desc.width, desc.height = uint32(area.Dx()), uint32(area.Dy())
	desc.usage, desc.bind, desc.cpu, desc.misc = 3, 0, 0x20000, 0
	if desc != d.stageDesc || d.staging == 0 {
		d3dRelease(d.staging)
		d.staging, d.stageDesc = d.newTexture(&desc), desc
	}
	if d.staging == 0 {
		return fmt.Errorf("allocate D3D11 readback texture")
	}
	d.copyPaintArea(d.staging, src, sourceDesc, area)
	var m d3dMapped
	if int32(d3dCall(d.context, 14, d.staging, 0, 1, 0, uintptr(unsafe.Pointer(&m)))) < 0 {
		return fmt.Errorf("map D3D11 readback texture")
	}
	defer d3dCall(d.context, 15, d.staging, 0)
	w, h, pitch := int(desc.width), int(desc.height), int(m.rowPitch)
	if m.data == 0 || pitch < w*4 {
		return fmt.Errorf("invalid D3D11 readback pitch")
	}
	pix := unsafe.Slice((*byte)(unsafe.Pointer(m.data)), (h-1)*pitch+w*4)
	if pitch == w*4 && desc.format == dxgiBGRA {
		paint(pix, w, h)
		return nil
	}
	if cap(d.scratch) < w*h*4 {
		d.scratch = make([]byte, w*h*4)
	}
	bgra := d.scratch[:w*h*4]
	for y := range h {
		copy(bgra[y*w*4:], pix[y*pitch:y*pitch+w*4])
	}
	if desc.format == dxgiRGBA {
		for i := 0; i < len(bgra); i += 4 {
			bgra[i], bgra[i+2] = bgra[i+2], bgra[i]
		}
	}
	paint(bgra, w, h)
	return nil
}
