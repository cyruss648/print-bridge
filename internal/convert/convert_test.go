package convert

import (
	"image/jpeg"
	"os"
	"path/filepath"
	"testing"

	cfgpkg "github.com/cyruss648/print-bridge/internal/config"
)

func TestInputsSkipsDotFiles(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.pdf"), []byte("a"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".DS_Store"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	got, err := Inputs([]string{dir})
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || filepath.Base(got[0]) != "a.pdf" {
		t.Fatalf("unexpected inputs: %#v", got)
	}
}

func TestRasterizeImageUsesLandscapeCanvas(t *testing.T) {
	magick := "/opt/homebrew/bin/magick"
	if _, err := os.Stat(magick); err != nil {
		t.Skip("magick unavailable")
	}
	dir := t.TempDir()
	input := filepath.Join(dir, "wide.png")
	if err := os.WriteFile(input, []byte("placeholder"), 0o600); err != nil {
		t.Fatal(err)
	}
	cmdOutput, err := execCommand(magick, "-size", "800x400", "xc:white", input)
	if err != nil {
		t.Fatalf("create fixture: %v: %s", err, cmdOutput)
	}
	out := filepath.Join(dir, "out.jpg")
	cfg := cfgpkg.ConvertConfig{Magick: magick, MaxWidth: 1600, MaxHeight: 2200, CanvasWidth: 1654, CanvasHeight: 2339, JPEGQuality: 92}
	if _, err := preparePage(input, input, out, cfg); err != nil {
		t.Fatal(err)
	}
	file, err := os.Open(out)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	dimensions, err := jpeg.DecodeConfig(file)
	if err != nil || dimensions.Width != cfg.CanvasHeight || dimensions.Height != cfg.CanvasWidth {
		t.Fatalf("expected landscape canvas, got %+v, %v", dimensions, err)
	}
}
