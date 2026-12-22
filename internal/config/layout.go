package config

import (
	"fmt"
	"math"
)

type LayoutConfig struct {
	Paper         string   `json:"paper"`
	Orientation   string   `json:"orientation"`
	Scale         string   `json:"scale"`
	Alignment     string   `json:"alignment"`
	MarginMM      *float64 `json:"margin_mm"`
	DetectContent *bool    `json:"detect_content"`
	AllowUpscale  *bool    `json:"allow_upscale"`
	AutoCrop      *bool    `json:"auto_crop"`
}

func (l *LayoutConfig) inherit(base LayoutConfig) {
	if l.Paper == "" {
		l.Paper = base.Paper
	}
	if l.Orientation == "" {
		l.Orientation = base.Orientation
	}
	if l.Scale == "" {
		l.Scale = base.Scale
	}
	if l.Alignment == "" {
		l.Alignment = base.Alignment
	}
	if l.MarginMM == nil {
		l.MarginMM = base.MarginMM
	}
	if l.DetectContent == nil {
		l.DetectContent = base.DetectContent
	}
	if l.AllowUpscale == nil {
		l.AllowUpscale = base.AllowUpscale
	}
	if l.AutoCrop == nil {
		l.AutoCrop = base.AutoCrop
	}
}

func (l *LayoutConfig) applyDefaults() {
	margin, detect, upscale, crop := 10.0, true, true, false
	l.inherit(LayoutConfig{
		Paper: "A4", Orientation: "auto", Scale: "fit", Alignment: "center",
		MarginMM: &margin, DetectContent: &detect, AllowUpscale: &upscale, AutoCrop: &crop,
	})
}

func (l LayoutConfig) Validate() error {
	l.applyDefaults()
	if l.Paper != "A4" {
		return fmt.Errorf("layout.paper must be A4")
	}
	switch l.Orientation {
	case "auto", "portrait", "landscape":
	default:
		return fmt.Errorf("layout.orientation must be auto, portrait or landscape")
	}
	if l.Scale != "fit" && l.Scale != "original" {
		return fmt.Errorf("layout.scale must be fit or original")
	}
	if l.Alignment != "center" {
		return fmt.Errorf("layout.alignment must be center")
	}
	// Two margins must leave positive space on the 210 mm side of A4.
	if m := *l.MarginMM; math.IsNaN(m) || m < 0 || m >= 105 {
		return fmt.Errorf("layout.margin_mm must be at least 0 and less than 105 for A4")
	}
	return nil
}
