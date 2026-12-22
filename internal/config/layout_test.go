package config

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestLayoutDefaults(t *testing.T) {
	var c Config
	ApplyDefaults(&c)
	l := c.Layout
	if l != c.Convert.Layout || l.Paper != "A4" || l.Orientation != "auto" || l.Scale != "fit" || l.Alignment != "center" || *l.MarginMM != 10 || !*l.DetectContent || !*l.AllowUpscale || *l.AutoCrop {
		t.Fatalf("unexpected defaults: %+v", l)
	}
	data, err := json.Marshal(c.Convert)
	if err != nil || strings.Contains(string(data), "layout") {
		t.Fatalf("convert JSON: %s %v", data, err)
	}
}

func TestLayoutProfiles(t *testing.T) {
	for _, early := range []bool{false, true} {
		var c Config
		if err := json.Unmarshal([]byte(`{"layout":{"orientation":"landscape","scale":"original","auto_crop":true,"margin_mm":12},"printers":{"inherit":{},"override":{"layout":{"orientation":"portrait","margin_mm":0,"detect_content":false,"allow_upscale":false,"auto_crop":false}}}}`), &c); err != nil {
			t.Fatal(err)
		}
		if early {
			ApplyDefaults(&c)
		}
		for _, name := range []string{"override", "inherit"} {
			p, err := c.SelectPrinter(name)
			if err != nil {
				t.Fatal(err)
			}
			ApplyDefaults(&p)
			l := p.Convert.Layout
			if l != p.Layout || l.Scale != "original" || l.Validate() != nil {
				t.Fatalf("%s: %+v", name, l)
			}
			if name == "override" {
				if l.Orientation != "portrait" || *l.MarginMM != 0 || *l.DetectContent || *l.AllowUpscale || *l.AutoCrop {
					t.Fatalf("override: %+v", l)
				}
			} else if l.Orientation != "landscape" || *l.MarginMM != 12 || !*l.DetectContent || !*l.AllowUpscale || !*l.AutoCrop {
				t.Fatalf("inherit: %+v", l)
			}
		}
	}
}

func TestLayoutValidation(t *testing.T) {
	for _, raw := range []string{`{"paper":"Letter"}`, `{"orientation":"sideways"}`, `{"scale":"fill"}`, `{"alignment":"left"}`, `{"margin_mm":-1}`, `{"margin_mm":105}`} {
		var c Config
		if err := json.Unmarshal([]byte(raw), &c.Layout); err != nil {
			t.Fatal(err)
		}
		ApplyDefaults(&c)
		if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "layout.") {
			t.Errorf("%s: %v", raw, err)
		}
	}
}
