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
	results := make([]Result, len(jobs))
	for i, job := range jobs {
		results[i].Name = job.Name
	}
	if cfg.BaseURL == "" || cfg.HistoryPath == "" {
		return results, fmt.Errorf("verify.base_url and verify.history_path are required")
	}
	url := strings.TrimRight(cfg.BaseURL, "/") + "/" + strings.TrimLeft(cfg.HistoryPath, "/")
	client := &http.Client{Timeout: 10 * time.Second}
	for attempt := 0; attempt < attempts; attempt++ {
		resp, err := client.Get(url)
		if err != nil {
			return results, fmt.Errorf("GET %s: %w", url, err)
		}
		if resp.StatusCode != http.StatusOK {
			resp.Body.Close()
			return results, fmt.Errorf("job history: %s", resp.Status)
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			return results, err
		}
		rows := parseRows(string(body))
		allMatched := len(results) > 0
		for i, job := range jobs {
			row, found := rows[job.Name]
			if found {
				results[i] = Result{
					Name: job.Name, JobID: row.id, Status: row.status, User: row.user, Found: true,
					Matched: strings.Contains(row.status, "打印完成") && strings.EqualFold(strings.TrimSpace(row.user), strings.TrimSpace(user)),
				}
			}
			allMatched = allMatched && results[i].Matched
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
