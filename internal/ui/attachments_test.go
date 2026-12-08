package ui

import (
	"bytes"
	"image"
	"image/color"
	"image/png"
	"regexp"
	"strings"
	"testing"
	"time"
)

func testPNGBytes(t *testing.T) []byte {
	t.Helper()
	img := image.NewNRGBA(image.Rect(0, 0, 4, 4))
	img.SetNRGBA(0, 0, color.NRGBA{R: 32, G: 160, B: 112, A: 255})
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestUnnamedImageAttachmentsGetDistinctTemporaryNames(t *testing.T) {
	s := demoDesktop()
	s.settingsDataDir = t.TempDir()
	raw := testPNGBytes(t)

	att1, err := s.saveAttachmentBytes(raw, "")
	if err != nil {
		t.Fatal(err)
	}
	att2, err := s.saveAttachmentBytes(raw, "")
	if err != nil {
		t.Fatal(err)
	}

	re := regexp.MustCompile(`^image-\d{8}-\d{6}-[a-z0-9]{4}\.png$`)
	if !re.MatchString(att1.Name) {
		t.Fatalf("unexpected temporary image name format: %q", att1.Name)
	}
	if !re.MatchString(att2.Name) {
		t.Fatalf("unexpected temporary image name format: %q", att2.Name)
	}
	if att1.Name == att2.Name {
		t.Fatalf("expected distinct temporary names for separate images, both got %q", att1.Name)
	}
	if !strings.Contains(att1.Name, strings.ToLower(att1.ID[:4])) {
		t.Fatalf("expected temporary name %q to include ID suffix %q", att1.Name, strings.ToLower(att1.ID[:4]))
	}

	// Explicit filenames stay intact.
	named, err := s.saveAttachmentBytes(raw, "sidebar-design.png")
	if err != nil {
		t.Fatal(err)
	}
	if named.Name != "sidebar-design.png" {
		t.Fatalf("expected explicit filename preserved, got %q", named.Name)
	}
}

func TestIsGenericImageNameAndTempFormatter(t *testing.T) {
	for _, generic := range []string{"", " ", "image", "image.png", "IMAGE.JPG", "image.webp", "/tmp/image.png"} {
		if !isGenericImageName(generic) {
			t.Fatalf("expected %q to be treated as generic image name", generic)
		}
	}
	for _, real := range []string{"screenshot.png", "image-20261208-005908-abcd.png", "image2.png", "report.pdf"} {
		if isGenericImageName(real) {
			t.Fatalf("expected %q to be preserved as non-generic filename", real)
		}
	}
	ts := time.Date(2026, 12, 8, 0, 59, 8, 0, time.UTC)
	if got := tempImageAttachmentName("GZDVWFZBMM", ".png", ts); got != "image-20261208-005908-gzdv.png" {
		t.Fatalf("tempImageAttachmentName = %q, want %q", got, "image-20261208-005908-gzdv.png")
	}
}
