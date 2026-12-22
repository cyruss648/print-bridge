package convert

import (
	"image"
	"image/draw"
	"image/jpeg"
	"image/png"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/cyruss648/print-bridge/internal/config"
)

func layoutTestConfig(t *testing.T) config.ConvertConfig {
	t.Helper()
	lookup := func(name string) string {
		t.Helper()
		path, err := exec.LookPath(name)
		if err != nil {
			t.Skipf("ImageMagick unavailable: %v", err)
		}
		return path
	}
	// A4 at two pixels per mm. Default margins leave 380 x 554 pixels.
	return config.ConvertConfig{Magick: lookup("magick"), Identify: lookup("identify"), DPI: 51,
		CanvasWidth: 420, CanvasHeight: 594, MaxWidth: 420, MaxHeight: 594, JPEGQuality: 95}
}

func layoutPNG(t *testing.T, path string, w, h int, ink image.Rectangle) {
	t.Helper()
	page := image.NewGray(image.Rect(0, 0, w, h))
	draw.Draw(page, page.Bounds(), image.White, image.Point{}, draw.Src)
	draw.Draw(page, ink, image.Black, image.Point{}, draw.Src)
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	err = png.Encode(f, page)
	if closeErr := f.Close(); closeErr != nil {
		t.Fatal(closeErr)
	}
	if err != nil {
		t.Fatal(err)
	}
}

func checkLayoutPage(t *testing.T, job Job, landscape bool, want image.Rectangle) {
	t.Helper()
	size := image.Pt(420, 594)
	if landscape {
		size = image.Pt(594, 420)
	}
	f, err := os.Open(job.LocalPath)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	page, err := jpeg.Decode(f)
	if err != nil {
		t.Fatal(err)
	}
	if job.Landscape != landscape || page.Bounds().Size() != size {
		t.Errorf("%s: landscape=%v canvas=%v, want %v %v", job.Name, job.Landscape, page.Bounds().Size(), landscape, size)
	}
	// Ignore JPEG ringing and allow two pixels for resize rounding.
	var got image.Rectangle
	for y := 0; y < page.Bounds().Dy(); y++ {
		for x := 0; x < page.Bounds().Dx(); x++ {
			r, _, _, _ := page.At(x, y).RGBA()
			if r < 0x8000 {
				got = got.Union(image.Rect(x, y, x+1, y+1))
			}
		}
	}
	if got.Empty() != want.Empty() || !got.In(want.Inset(-2)) || !want.In(got.Inset(-2)) {
		t.Errorf("%s: ink bounds %v, want %v (±2 px)", job.Name, got, want)
	}
}

func TestPrepareLayoutMixedPDF(t *testing.T) {
	cfg := layoutTestConfig(t)
	dir := t.TempDir()
	pdf := filepath.Join(dir, "mixed pages.pdf")
	if err := os.WriteFile(pdf, []byte("%PDF-1.4\n"), 0600); err != nil {
		t.Fatal(err)
	}
	cfg.Pdftoppm = filepath.Join(dir, "pdftoppm")
	// The last two arguments are the PDF path and output prefix.
	const stub = `#!/bin/sh
set -eu
while [ "$#" -gt 2 ]; do shift; done
for n in 4 3 2 1; do
 cp "$1.$n.png" "$2-$n.png"
done
`
	if err := os.WriteFile(cfg.Pdftoppm, []byte(stub), 0700); err != nil {
		t.Fatal(err)
	}
	layoutPNG(t, pdf+".1.png", 190, 270, image.Rect(20, 30, 80, 150))
	layoutPNG(t, pdf+".2.png", 190, 270, image.Rect(10, 15, 170, 95))
	layoutPNG(t, pdf+".3.png", 190, 270, image.Rectangle{})
	layoutPNG(t, pdf+".4.png", 270, 190, image.Rectangle{})
	jobs, err := Prepare([]string{pdf}, filepath.Join(dir, "work"), cfg)
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != 4 {
		t.Fatalf("got %d jobs, want 4", len(jobs))
	}
	// Center the first page at its full-page scale. Only the second page needs
	// its outer whitespace removed to fit the horizontal receipt.
	checkLayoutPage(t, jobs[0], false, image.Rect(150, 177, 270, 417))
	checkLayoutPage(t, jobs[1], true, image.Rect(20, 71, 574, 348))
	checkLayoutPage(t, jobs[2], false, image.Rectangle{})
	checkLayoutPage(t, jobs[3], true, image.Rectangle{})
}

func TestPrepareLayoutImage(t *testing.T) {
	base := layoutTestConfig(t)
	zero, off, on := 0.0, false, true
	wide := image.Rect(0, 0, 160, 80)
	tall := image.Rect(0, 0, 80, 160)
	for _, tc := range []struct {
		name      string
		w, h      int
		ink       image.Rectangle
		layout    config.LayoutConfig
		landscape bool
		want      image.Rectangle
	}{
		{"sparse heading", 190, 270, image.Rect(10, 12, 170, 18), config.LayoutConfig{}, false, image.Rect(50, 291, 370, 303)},
		{"small stamp", 190, 270, image.Rect(120, 198, 160, 218), config.LayoutConfig{}, false, image.Rect(170, 277, 250, 317)},
		{"near square", 190, 270, image.Rect(15, 15, 119, 115), config.LayoutConfig{}, false, image.Rect(106, 197, 314, 397)},
		{"forced original orientation", 190, 270, image.Rect(10, 15, 170, 95), config.LayoutConfig{Orientation: "portrait"}, false, image.Rect(50, 217, 370, 377)},
		{"default fit", 160, 80, wide, config.LayoutConfig{}, true, image.Rect(20, 71, 574, 348)},
		{"zero margin", 160, 80, wide, config.LayoutConfig{Orientation: "auto", Scale: "fit", MarginMM: &zero}, true, image.Rect(0, 61, 594, 358)},
		{"original", 160, 80, wide, config.LayoutConfig{Scale: "original"}, true, image.Rect(217, 170, 377, 250)},
		{"disable upscale", 160, 80, wide, config.LayoutConfig{AllowUpscale: &off}, true, image.Rect(217, 170, 377, 250)},
		{"force portrait", 160, 80, wide, config.LayoutConfig{Orientation: "portrait"}, false, image.Rect(20, 202, 400, 392)},
		{"force landscape", 80, 160, tall, config.LayoutConfig{Orientation: "landscape"}, true, image.Rect(202, 20, 392, 400)},
		{"disable detection", 190, 270, image.Rect(10, 15, 170, 95), config.LayoutConfig{DetectContent: &off}, false, image.Rect(40, 57, 360, 217)},
		{"explicit crop", 190, 270, image.Rect(20, 30, 80, 150), config.LayoutConfig{AutoCrop: &on}, false, image.Rect(71, 20, 348, 574)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := base
			cfg.Layout = tc.layout
			dir := t.TempDir()
			input := filepath.Join(dir, "page.png")
			layoutPNG(t, input, tc.w, tc.h, tc.ink)
			jobs, err := Prepare([]string{input}, filepath.Join(dir, "work"), cfg)
			if err != nil {
				t.Fatal(err)
			}
			if len(jobs) != 1 {
				t.Fatalf("got %d jobs, want 1", len(jobs))
			}
			checkLayoutPage(t, jobs[0], tc.landscape, tc.want)
		})
	}
}
