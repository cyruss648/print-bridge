package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

type Config struct {
	DefaultPrinter string            `json:"default_printer,omitempty"`
	Printers       map[string]Config `json:"printers,omitempty"`
	SSH            SSHConfig         `json:"ssh,omitempty"`
	Print          PrintConfig       `json:"print,omitempty"`
	Convert        ConvertConfig     `json:"convert,omitempty"`
	Layout         LayoutConfig      `json:"layout,omitempty"`
	Verify         VerifyConfig      `json:"verify,omitempty"`
}

type SSHConfig struct {
	Host     string `json:"host"`
	Port     int    `json:"port"`
	User     string `json:"user"`
	Password string `json:"password,omitempty"`
}

type PrintConfig struct {
	PrinterName    string `json:"printer_name"`
	RemoteDir      string `json:"remote_dir"`
	TimeoutSeconds int    `json:"timeout_seconds"`
}

type ConvertConfig struct {
	Layout       LayoutConfig `json:"-"`
	Pdftoppm     string       `json:"pdftoppm"`
	Magick       string       `json:"magick"`
	Identify     string       `json:"identify"`
	DPI          int          `json:"dpi"`
	MaxWidth     int          `json:"max_width"`
	MaxHeight    int          `json:"max_height"`
	CanvasWidth  int          `json:"canvas_width"`
	CanvasHeight int          `json:"canvas_height"`
	JPEGQuality  int          `json:"jpeg_quality"`
}

type VerifyConfig struct {
	BaseURL     string `json:"base_url"`
	HistoryPath string `json:"history_path"`
}

func DefaultPath() (string, error) {
	return defaultPath(os.Executable, os.Stat)
}

func defaultPath(executable func() (string, error), stat func(string) (os.FileInfo, error)) (string, error) {
	if p := strings.TrimSpace(os.Getenv("PRINT_BRIDGE_CONFIG")); p != "" {
		return p, nil
	}
	exe, err := executable()
	if err == nil && filepath.Base(filepath.Dir(exe)) == "bin" {
		path := filepath.Join(filepath.Dir(exe), "..", "config", "config.json")
		if _, err := stat(path); err == nil {
			return path, nil
		} else if !errors.Is(err, os.ErrNotExist) {
			return "", fmt.Errorf("check bundled config: %w", err)
		}
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".config", "print-bridge", "config.json"), nil
}

func Load(path string) (Config, error) {
	var cfg Config
	data, err := os.ReadFile(path)
	if err != nil {
		return cfg, fmt.Errorf("read config: %w", err)
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		return cfg, fmt.Errorf("parse config: %w", err)
	}
	return cfg, nil
}

func (c Config) Validate() error {
	if err := c.Layout.Validate(); err != nil {
		return err
	}
	if c.SSH.Host == "" || c.SSH.User == "" || c.SSH.Port == 0 {
		return fmt.Errorf("ssh host, port, and user are required")
	}
	if strings.TrimSpace(c.SSH.Password) == "" {
		return fmt.Errorf("ssh.password is required in the local config file")
	}
	if c.Print.PrinterName == "" || c.Print.RemoteDir == "" {
		return fmt.Errorf("print.printer_name and print.remote_dir are required")
	}
	if c.Convert.Pdftoppm == "" || c.Convert.Magick == "" {
		return fmt.Errorf("convert.pdftoppm and convert.magick are required")
	}
	return nil
}

func (c Config) Password() (string, error) {
	if c.SSH.Password == "" {
		return "", fmt.Errorf("ssh.password is empty")
	}
	return c.SSH.Password, nil
}

func (c Config) SelectPrinter(name string) (Config, error) {
	if name == "" {
		name = c.DefaultPrinter
	}
	if name == "" && len(c.Printers) == 1 {
		for only := range c.Printers {
			name = only
		}
	}
	if name == "" {
		return c, fmt.Errorf("no printer selected; set default_printer or use --printer")
	}
	selected, ok := c.Printers[name]
	if !ok {
		return c, fmt.Errorf("printer %q not found in config", name)
	}
	if selected.SSH.Host == "" {
		selected.SSH = c.SSH
	}
	if selected.Print.PrinterName == "" {
		selected.Print.PrinterName = c.Print.PrinterName
	}
	if selected.Print.RemoteDir == "" {
		selected.Print.RemoteDir = c.Print.RemoteDir
	}
	if selected.Print.TimeoutSeconds == 0 {
		selected.Print.TimeoutSeconds = c.Print.TimeoutSeconds
	}
	if selected.Convert == (ConvertConfig{}) {
		selected.Convert = c.Convert
	}
	if selected.Verify == (VerifyConfig{}) {
		selected.Verify = c.Verify
	}
	if selected.Convert.Pdftoppm == "" {
		selected.Convert.Pdftoppm = c.Convert.Pdftoppm
	}
	if selected.Convert.Magick == "" {
		selected.Convert.Magick = c.Convert.Magick
	}
	if selected.Convert.Identify == "" {
		selected.Convert.Identify = c.Convert.Identify
	}
	if selected.Convert.DPI == 0 {
		selected.Convert.DPI = c.Convert.DPI
	}
	if selected.Convert.MaxWidth == 0 {
		selected.Convert.MaxWidth = c.Convert.MaxWidth
	}
	if selected.Convert.MaxHeight == 0 {
		selected.Convert.MaxHeight = c.Convert.MaxHeight
	}
	if selected.Convert.CanvasWidth == 0 {
		selected.Convert.CanvasWidth = c.Convert.CanvasWidth
	}
	if selected.Convert.CanvasHeight == 0 {
		selected.Convert.CanvasHeight = c.Convert.CanvasHeight
	}
	if selected.Convert.JPEGQuality == 0 {
		selected.Convert.JPEGQuality = c.Convert.JPEGQuality
	}
	selected.Layout.inherit(c.Layout)
	selected.DefaultPrinter = name
	return selected, nil
}

func ApplyDefaults(cfg *Config) {
	cfg.Layout.applyDefaults()
	cfg.Convert.Layout = cfg.Layout
	applyDefaultsTo(&cfg.SSH, &cfg.Print, &cfg.Convert)
	for name, printer := range cfg.Printers {
		printer.Layout.inherit(cfg.Layout)
		printer.Convert.Layout = printer.Layout
		applyDefaultsTo(&printer.SSH, &printer.Print, &printer.Convert)
		cfg.Printers[name] = printer
	}
}

func applyDefaultsTo(ssh *SSHConfig, printCfg *PrintConfig, convert *ConvertConfig) {
	if ssh.Port == 0 {
		ssh.Port = 22
	}
	if printCfg.TimeoutSeconds == 0 {
		printCfg.TimeoutSeconds = 120
	}
	if convert.DPI == 0 {
		convert.DPI = 200
	}
	if convert.MaxWidth == 0 {
		convert.MaxWidth = 1600
	}
	if convert.MaxHeight == 0 {
		convert.MaxHeight = 2200
	}
	if convert.CanvasWidth == 0 {
		convert.CanvasWidth = 1654
	}
	if convert.CanvasHeight == 0 {
		convert.CanvasHeight = 2339
	}
	if convert.JPEGQuality == 0 {
		convert.JPEGQuality = 92
	}
}
