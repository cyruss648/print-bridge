package verify

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"time"

	cfgpkg "github.com/cyruss648/print-bridge/internal/config"
	"github.com/cyruss648/print-bridge/internal/convert"
)

type Result struct {
	JobID   string
	Name    string
	Status  string
	User    string
	Found   bool
	Matched bool
}

func (r Result) MarshalJSON() ([]byte, error) {
	return json.Marshal(map[string]any{
		"job_id":  r.JobID,
		"name":    r.Name,
		"status":  r.Status,
		"user":    r.User,
		"found":   r.Found,
		"matched": r.Matched,
	})
}

type row struct {
	id     string
	user   string
	status string
}

var rowPattern = regexp.MustCompile("(?s)<tr[^>]*>(.*?)</tr>")
var cellPattern = regexp.MustCompile("(?s)<t[dh][^>]*>(.*?)</t[dh]>")
var tagPattern = regexp.MustCompile("<[^>]+>")

func Wait(cfg cfgpkg.VerifyConfig, user string, jobs []convert.Job, attempts int, interval time.Duration) ([]Result, error) {
	if cfg.BaseURL == "" || cfg.HistoryPath == "" {
		return nil, fmt.Errorf("verify.base_url and verify.history_path are required")
	}
	url := strings.TrimRight(cfg.BaseURL, "/") + "/" + strings.TrimLeft(cfg.HistoryPath, "/")
	want := make(map[string]bool, len(jobs))
	for _, job := range jobs {
		want[job.Name] = true
	}
	var results []Result
	for attempt := 0; attempt < attempts; attempt++ {
		resp, err := http.Get(url)
		if err != nil {
			return nil, fmt.Errorf("GET %s: %w", url, err)
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			return nil, err
		}
		rows := parseRows(string(body))
		results = results[:0]
		for name := range want {
			row, found := rows[name]
			r := Result{Name: name, Found: found}
			if found {
				r.JobID = row.id
				r.Status = row.status
				r.User = row.user
				r.Matched = strings.Contains(row.status, "打印完成") && strings.EqualFold(strings.TrimSpace(row.user), strings.TrimSpace(user))
			}
			results = append(results, r)
		}
		allMatched := len(results) > 0
		for _, r := range results {
			if !r.Matched {
				allMatched = false
			}
		}
		if allMatched {
			return results, nil
		}
		if attempt+1 < attempts {
			time.Sleep(interval)
		}
	}
	return results, nil
}

func parseRows(html string) map[string]row {
	result := map[string]row{}
	for _, tr := range rowPattern.FindAllStringSubmatch(html, -1) {
		cells := cellPattern.FindAllStringSubmatch(tr[1], -1)
		if len(cells) < 5 {
			continue
		}
		values := make([]string, len(cells))
		for i, cell := range cells {
			values[i] = strings.TrimSpace(tagPattern.ReplaceAllString(cell[1], " "))
			values[i] = strings.Join(strings.Fields(values[i]), " ")
		}
		name := values[3]
		if name == "" {
			continue
		}
		result[name] = row{id: values[0], user: values[1], status: values[4]}
	}
	return result
}

func Encode(results []Result) ([]byte, error) {
	return json.MarshalIndent(results, "", "  ")
}
