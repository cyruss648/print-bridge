package verify

import "testing"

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
