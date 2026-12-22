package remote

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"testing"
	"unicode/utf16"

	"github.com/cyruss648/print-bridge/internal/convert"
)

func TestPrintLayoutA4Orientation(t *testing.T) {
	script := buildPrintScript("incoming", "test", []convert.Job{{Name: "portrait.jpg"}, {Name: "landscape.jpg", Landscape: true}})
	for _, part := range []string{
		"Name='portrait.jpg'; Landscape=$false",
		"Name='landscape.jpg'; Landscape=$true",
		"foreach($job in $jobs)",
		"$pd.PrinterSettings.PaperSizes",
		"$_.Kind -eq [System.Drawing.Printing.PaperKind]::A4",
		"if($null -eq $a4){",
		"$_.Kind -eq [System.Drawing.Printing.PaperKind]::Custom",
		"[Math]::Abs($_.Width - 827) -le 2",
		"[Math]::Abs($_.Height - 1169) -le 2",
		"if($null -eq $a4){ throw",
		"$pd.DefaultPageSettings.PaperSize=$a4",
		"$pd.DefaultPageSettings.Landscape=[bool]$job.Landscape",
		"$pd.Print()",
	} {
		_, rest, ok := strings.Cut(script, part)
		if !ok {
			t.Fatalf("missing or out of order: %s", part)
		}
		script = rest
	}
}

func TestPrintLayoutCenterOnPhysicalPage(t *testing.T) {
	script := buildPrintScript("incoming", "test", []convert.Job{{Name: "page.jpg"}})
	for _, part := range []string{
		"$pd.DefaultPageSettings.Margins=[System.Drawing.Printing.Margins]::new(0,0,0,0)",
		"$pd.OriginAtMargins=$true",
		"$page=$e.PageBounds",
		"$scale=[Math]::Min(($page.Width / $image.Width),($page.Height / $image.Height))",
		"$width=$image.Width * $scale",
		"$height=$image.Height * $scale",
		"$x=($page.Width - $width) / 2",
		"$y=($page.Height - $height) / 2",
		"$dest=[System.Drawing.RectangleF]::new($x,$y,$width,$height)",
		"$e.Graphics.DrawImage($image,$dest)",
	} {
		if !strings.Contains(script, part) {
			t.Errorf("missing layout operation: %s", part)
		}
	}
	for _, part := range []string{"MarginBounds", "PrintableArea", "TranslateTransform", "HardMargin"} {
		if strings.Contains(script, part) {
			t.Errorf("unexpected second margin adjustment: %s", part)
		}
	}
}

func TestPrintBatchesLong(t *testing.T) {
	const dir, printer = "C:/测试'目录", "A4 打印机"
	jobs := make([]convert.Job, 300)
	for i := range jobs {
		jobs[i] = convert.Job{Name: fmt.Sprintf("任务'📄-%04d-0123456789abcdef0123456789abcdef.jpg", i), Landscape: i%2 == 1}
	}
	deadlines, calls, next := 0, 0, 0
	deadline := func() error { deadlines++; return nil }
	run := func(command string) (string, error) {
		calls++
		if deadlines != calls || len(command) > 8000 || !strings.HasPrefix(command, printCommandPrefix) {
			t.Fatalf("batch %d: deadlines=%d length=%d", calls, deadlines, len(command))
		}
		raw, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(command, printCommandPrefix))
		if err != nil || len(raw)%2 != 0 {
			t.Fatal("invalid encoded command", err)
		}
		units := make([]uint16, len(raw)/2)
		for i := range units {
			units[i] = binary.LittleEndian.Uint16(raw[2*i:])
		}
		script := string(utf16.Decode(units))
		end := next + strings.Count(script, "  @{Name=")
		if end <= next || end > len(jobs) || script != buildPrintScript(dir, printer, jobs[next:end]) {
			t.Fatalf("batch %d incorrect pages starting at %d", calls, next)
		}
		next = end
		return "ALL_SUBMITTED\r\n", nil
	}
	if err := submitPrintBatches(dir, printer, jobs, deadline, run); err != nil {
		t.Fatal(err)
	}
	if next != len(jobs) || calls < 3 || calls != deadlines {
		t.Fatalf("pages=%d batches=%d deadlines=%d", next, calls, deadlines)
	}
	t.Logf("%d pages in %d batches", next, calls)
}

func TestPrintBatchesStop(t *testing.T) {
	jobs := make([]convert.Job, 50)
	for i := range jobs {
		jobs[i].Name = strings.Repeat("a", 100) + ".jpg"
	}
	for _, mode := range []string{"deadline", "run", "missing marker", "oversize"} {
		t.Run(mode, func(t *testing.T) {
			batch := append([]convert.Job(nil), jobs...)
			wantDeadlines, wantCalls := 2, 2
			if mode == "deadline" {
				wantCalls = 1
			}
			if mode == "oversize" {
				batch[len(batch)-1].Name = strings.Repeat("x", 4000)
				wantDeadlines, wantCalls = 0, 0
			}
			deadlines, calls := 0, 0
			err := submitPrintBatches("dir", "printer", batch, func() error {
				deadlines++
				if mode == "deadline" && deadlines == 2 {
					return errors.New("deadline failed")
				}
				return nil
			}, func(string) (string, error) {
				calls++
				if calls == 2 {
					if mode == "run" {
						return "", errors.New("timeout")
					}
					if mode == "missing marker" {
						return "SUBMITTED ALL_SUBMITTED.jpg\r\n", nil
					}
				}
				return "ALL_SUBMITTED\n", nil
			})
			if err == nil || deadlines != wantDeadlines || calls != wantCalls {
				t.Fatalf("error=%v deadlines=%d calls=%d", err, deadlines, calls)
			}
		})
	}
}
