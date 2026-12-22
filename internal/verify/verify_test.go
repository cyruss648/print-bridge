package verify

import (
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"

	"github.com/cyruss648/print-bridge/internal/config"
	"github.com/cyruss648/print-bridge/internal/convert"
)

func TestParseRows(t *testing.T) {
	html := "<table><tr><td>1958</td><td>d</td><td>-</td><td>TwoFiles-L01.jpg</td><td>打印完成</td></tr></table>"
	rows := parseRows(html)
	row, ok := rows["TwoFiles-L01.jpg"]
	if !ok {
		t.Fatal("row not found")
	}
	if row.id != "1958" || row.user != "d" || row.status != "打印完成" {
		t.Fatalf("unexpected row: %#v", row)
	}
}

func TestWaitPreservesPartialResultsOnFailure(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if requests.Add(1) == 1 {
			io.WriteString(w, "<tr><td>17</td><td>fixture</td><td>-</td><td>first.jpg</td><td>打印完成</td></tr>")
			return
		}
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer server.Close()
	cfg := config.VerifyConfig{BaseURL: server.URL, HistoryPath: "history"}
	jobs := []convert.Job{{Name: "first.jpg"}, {Name: "second.jpg"}}
	results, err := Wait(cfg, "fixture", jobs, 2, 0)
	if err == nil || len(results) != 2 || !results[0].Matched || results[0].JobID != "17" || results[1].Name != "second.jpg" || results[1].Matched {
		t.Fatalf("expected one confirmed and one pending job, got %+v, %v", results, err)
	}
}
