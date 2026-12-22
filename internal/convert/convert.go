package convert

import (
	"crypto/rand"
	"fmt"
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
			landscape, err := isLandscape(cfg.Identify, input)
			if err != nil {
				return nil, err
			}
			out := filepath.Join(workDir, fmt.Sprintf("PB%s-J%03d.jpg", batchID, i+1))
			if err := rasterizeImage(cfg.Magick, input, out, landscape, cfg); err != nil {
				return nil, err
			}
			jobs = append(jobs, Job{Name: filepath.Base(out), LocalPath: out, Landscape: landscape, Source: input})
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
		if err := rasterizeImage(cfg.Magick, page, out, false, cfg); err != nil {
			return nil, err
		}
		jobs = append(jobs, Job{Name: filepath.Base(out), LocalPath: out, Landscape: false, Source: input})
	}
	return jobs, nil
}

func isLandscape(identify, input string) (bool, error) {
	cmd := exec.Command(identify, "-format", "%w %h", input)
	out, err := cmd.Output()
	if err != nil {
		return false, fmt.Errorf("identify %s: %w", input, err)
	}
	fields := strings.Fields(string(out))
	if len(fields) < 2 {
		return false, fmt.Errorf("unexpected identify output for %s: %s", input, string(out))
	}
	w, err1 := strconv.Atoi(fields[0])
	h, err2 := strconv.Atoi(fields[1])
	if err1 != nil || err2 != nil {
		return false, fmt.Errorf("invalid dimensions for %s", input)
	}
	return w > h, nil
}

func rasterizeImage(magick, input, output string, landscape bool, cfg cfgpkg.ConvertConfig) error {
	maxGeometry := fmt.Sprintf("%dx%d>", cfg.MaxWidth, cfg.MaxHeight)
	if landscape {
		maxGeometry = fmt.Sprintf("%dx%d>", cfg.MaxHeight, cfg.MaxWidth)
	}
	canvas := fmt.Sprintf("%dx%d", cfg.CanvasWidth, cfg.CanvasHeight)
	if landscape {
		canvas = fmt.Sprintf("%dx%d", cfg.CanvasHeight, cfg.CanvasWidth)
	}
	args := []string{input, "-colorspace", "sRGB", "-resize", maxGeometry, "-background", "white", "-gravity", "center", "-extent", canvas, "-quality", strconv.Itoa(cfg.JPEGQuality), output}
	cmd := exec.Command(magick, args...)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("magick %s: %v: %s", input, err, strings.TrimSpace(string(out)))
	}
	return nil
}
