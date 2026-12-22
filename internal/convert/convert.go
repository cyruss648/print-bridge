package convert

import (
	"crypto/rand"
	"fmt"
	"image"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	cfgpkg "github.com/cyruss648/print-bridge/internal/config"
)

type Job struct {
	Name      string
	LocalPath string
	Landscape bool
	Source    string
}

func Inputs(paths []string) ([]string, error) {
	var result []string
	for _, p := range paths {
		info, err := os.Stat(p)
		if err != nil {
			return nil, fmt.Errorf("stat %s: %w", p, err)
		}
		if info.IsDir() {
			entries, err := os.ReadDir(p)
			if err != nil {
				return nil, fmt.Errorf("read dir %s: %w", p, err)
			}
			for _, e := range entries {
				if e.IsDir() || strings.HasPrefix(e.Name(), ".") {
					continue
				}
				result = append(result, filepath.Join(p, e.Name()))
			}
			continue
		}
		result = append(result, p)
	}
	sort.Strings(result)
	return result, nil
}

func Prepare(inputs []string, workDir string, cfg cfgpkg.ConvertConfig) ([]Job, error) {
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		return nil, err
	}
	// Keep names short for printer history and unique across concurrent batches.
	batchID := rand.Text()[:12]
	var jobs []Job
	for i, input := range inputs {
		ext := strings.ToLower(filepath.Ext(input))
		switch ext {
		case ".pdf":
			pageJobs, err := preparePDF(input, workDir, cfg, i+1, batchID)
			if err != nil {
				return nil, err
			}
			jobs = append(jobs, pageJobs...)
		case ".jpg", ".jpeg", ".png":
			out := filepath.Join(workDir, fmt.Sprintf("PB%s-J%03d.jpg", batchID, i+1))
			job, err := preparePage(input, input, out, cfg)
			if err != nil {
				return nil, err
			}
			jobs = append(jobs, job)
		default:
			return nil, fmt.Errorf("unsupported file type: %s", input)
		}
	}
	return jobs, nil
}

func preparePDF(input, workDir string, cfg cfgpkg.ConvertConfig, index int, batchID string) ([]Job, error) {
	prefix := filepath.Join(workDir, fmt.Sprintf("PB%s-P%03d", batchID, index))
	cmd := exec.Command(cfg.Pdftoppm, "-r", strconv.Itoa(cfg.DPI), "-png", input, prefix)
	if out, err := cmd.CombinedOutput(); err != nil {
		return nil, fmt.Errorf("pdftoppm %s: %v: %s", input, err, strings.TrimSpace(string(out)))
	}
	matches, err := filepath.Glob(prefix + "-*.png")
	if err != nil || len(matches) == 0 {
		return nil, fmt.Errorf("pdftoppm produced no pages for %s", input)
	}
	sort.Strings(matches)
	var jobs []Job
	for i, page := range matches {
		out := filepath.Join(workDir, fmt.Sprintf("PB%s-P%03d-%03d.jpg", batchID, index, i+1))
		job, err := preparePage(input, page, out, cfg)
		if err != nil {
			return nil, err
		}
		jobs = append(jobs, job)
	}
	return jobs, nil
}

// Normalize EXIF and transparency identically for analysis and rendering.
func pageArgs(input string) []string {
	return []string{input, "-auto-orient", "+repage", "-colorspace", "sRGB", "-background", "white", "-alpha", "remove", "-alpha", "off"}
}

type pageLayout struct {
	landscape bool
	frame     image.Rectangle // source area used to calculate the scale
	bounds    image.Rectangle // all non-white pixels, including faint marks
	content   image.Rectangle // visible content used to choose the center
}

func inspectPage(input string, cfg cfgpkg.ConvertConfig) (pageLayout, error) {
	args := pageArgs(input)
	// A white border makes the bounding boxes independent of the corner pixel.
	args = append(args, "-format", "%w %h ", "-write", "info:", "-bordercolor", "white", "-border", "1",
		"-format", "%@ ", "-write", "info:", "-fuzz", "4%", "-format", "%@", "info:")
	data, err := exec.Command(cfg.Magick, args...).Output()
	if err != nil {
		return pageLayout{}, fmt.Errorf("inspect %s: %w", input, err)
	}
	var w, h, bw, bh, bx, by, iw, ih, ix, iy int
	n, err := fmt.Sscanf(string(data), "%d %d %dx%d+%d+%d %dx%d+%d+%d", &w, &h, &bw, &bh, &bx, &by, &iw, &ih, &ix, &iy)
	if err != nil || n != 10 || w <= 0 || h <= 0 {
		return pageLayout{}, fmt.Errorf("invalid page dimensions for %s: %q", input, data)
	}
	page := image.Rect(0, 0, w, h)
	// Subtract the temporary one-pixel border.
	bounds := image.Rect(bx-1, by-1, bx-1+bw, by-1+bh).Intersect(page)
	ink := image.Rect(ix-1, iy-1, ix-1+iw, iy-1+ih).Intersect(bounds)
	return chooseLayout(page, bounds, ink, cfg.Layout), nil
}

func chooseLayout(page, bounds, ink image.Rectangle, layout cfgpkg.LayoutConfig) pageLayout {
	plan := pageLayout{landscape: page.Dx() > page.Dy(), frame: page, bounds: page, content: page}
	detect := layout.DetectContent == nil || *layout.DetectContent
	autoCrop := layout.AutoCrop != nil && *layout.AutoCrop
	// A lone heading, small stamp or nearly square block gives weak evidence.
	w, h := ink.Dx(), ink.Dy()
	reliable := w*h*20 >= page.Dx()*page.Dy() && min(w, h)*20 >= min(page.Dx(), page.Dy()) && max(w, h)*100 > min(w, h)*105
	switch layout.Orientation {
	case "portrait":
		plan.landscape = false
	case "landscape":
		plan.landscape = true
	default:
		if detect && reliable {
			plan.landscape = w > h
		}
	}
	if !ink.Empty() && (detect || autoCrop) {
		plan.bounds, plan.content = bounds, ink
		if autoCrop || (detect && reliable && plan.landscape != (page.Dx() > page.Dy())) {
			plan.frame = bounds
		}
	}
	return plan
}

func preparePage(source, page, output string, cfg cfgpkg.ConvertConfig) (Job, error) {
	plan, err := inspectPage(page, cfg)
	if err != nil {
		return Job{}, err
	}
	if err := renderPage(page, output, plan, cfg); err != nil {
		return Job{}, err
	}
	return Job{Name: filepath.Base(output), LocalPath: output, Landscape: plan.landscape, Source: source}, nil
}

func renderPage(input, output string, plan pageLayout, cfg cfgpkg.ConvertConfig) error {
	width, height := cfg.CanvasWidth, cfg.CanvasHeight
	margin := 10.0
	if cfg.Layout.MarginMM != nil {
		margin = *cfg.Layout.MarginMM
	}
	maxW := width - 2*int(math.Round(margin*float64(width)/210))
	maxH := height - 2*int(math.Round(margin*float64(height)/297))
	if cfg.MaxWidth > 0 {
		maxW = min(maxW, cfg.MaxWidth)
	}
	if cfg.MaxHeight > 0 {
		maxH = min(maxH, cfg.MaxHeight)
	}
	if maxW <= 0 || maxH <= 0 {
		return fmt.Errorf("layout margin leaves no printable area")
	}
	if plan.landscape {
		width, height = height, width
		maxW, maxH = maxH, maxW
	}
	scale := math.Min(float64(maxW)/float64(plan.frame.Dx()), float64(maxH)/float64(plan.frame.Dy()))
	if cfg.Layout.Scale == "original" || (cfg.Layout.AllowUpscale != nil && !*cfg.Layout.AllowUpscale) {
		scale = min(scale, 1)
	}
	b := plan.bounds
	outW := max(1, int(math.Round(float64(b.Dx())*scale)))
	outH := max(1, int(math.Round(float64(b.Dy())*scale)))
	// Center the visible ink, but clamp the offset to retain all pale edges.
	left := place(width, maxW, outW, plan.content.Min.X+plan.content.Max.X-2*b.Min.X, b.Dx())
	top := place(height, maxH, outH, plan.content.Min.Y+plan.content.Max.Y-2*b.Min.Y, b.Dy())
	args := pageArgs(input)
	args = append(args, "-crop", fmt.Sprintf("%dx%d+%d+%d", b.Dx(), b.Dy(), b.Min.X, b.Min.Y), "+repage",
		"-resize", fmt.Sprintf("%dx%d!", outW, outH), "-gravity", "northwest",
		"-extent", fmt.Sprintf("%dx%d-%d-%d", width, height, left, top), "-quality", strconv.Itoa(cfg.JPEGQuality), output)
	if out, err := exec.Command(cfg.Magick, args...).CombinedOutput(); err != nil {
		return fmt.Errorf("magick %s: %w: %s", input, err, strings.TrimSpace(string(out)))
	}
	return nil
}

func place(canvas, limit, size, twiceCenter, sourceSize int) int {
	margin := (canvas - limit) / 2
	offset := math.Round((float64(canvas) - float64(twiceCenter)*float64(size)/float64(sourceSize)) / 2)
	return max(margin, min(int(offset), canvas-margin-size))
}
