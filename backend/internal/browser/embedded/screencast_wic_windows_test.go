package embedded

import (
	"bytes"
	"image"
	"image/color"
	"image/draw"
	"image/jpeg"
	"testing"
)

func TestWICScreencastReusesRGBABuffer(t *testing.T) {
	if wicConvertBitmapSource.Find() != nil {
		t.Skip("Windows Imaging Component is unavailable")
	}
	var dst image.RGBA
	encode := func(width, height int, col color.RGBA) []byte {
		t.Helper()
		img := image.NewRGBA(image.Rect(0, 0, width, height))
		draw.Draw(img, img.Bounds(), image.NewUniform(col), image.Point{}, draw.Src)
		var raw bytes.Buffer
		if err := jpeg.Encode(&raw, img, nil); err != nil {
			t.Fatal(err)
		}
		return raw.Bytes()
	}
	if !decodeNativeScreencastJPEG(encode(32, 24, color.RGBA{R: 230, A: 255}), &dst) || dst.Bounds() != image.Rect(0, 0, 32, 24) {
		t.Fatal("could not decode the first JPEG")
	}
	if p := dst.RGBAAt(4, 4); p.R < 220 || p.G > 10 || p.B > 10 || p.A != 255 {
		t.Fatalf("expected opaque red RGBA pixels, got %v", p)
	}
	buf := &dst.Pix[0]
	if !decodeNativeScreencastJPEG(encode(16, 8, color.RGBA{B: 230, A: 255}), &dst) || dst.Bounds() != image.Rect(0, 0, 16, 8) || &dst.Pix[0] != buf {
		t.Fatal("expected a resized view of the reusable RGBA buffer")
	}
	if p := dst.RGBAAt(4, 4); p.B < 220 || p.R > 10 || p.G > 10 || p.A != 255 {
		t.Fatalf("expected the second JPEG's opaque blue pixels, got %v", p)
	}
	if decodeNativeScreencastJPEG([]byte{0xff, 0xd8, 0x00}, &dst) {
		t.Fatal("accepted a truncated JPEG")
	}
}
