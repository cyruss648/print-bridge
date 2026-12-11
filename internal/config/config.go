package config

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

type Config struct {
	SSH     SSHConfig     `json:"ssh"`
	Print   PrintConfig   `json:"print"`
	Convert ConvertConfig `json:"convert"`
	Verify  VerifyConfig  `json:"verify"`
}

type SSHConfig struct {
	Host         string `json:"host"`
	Port         int    `json:"port"`
	User         string `json:"user"`
	PasswordEnv  string `json:"password_env"`
	PasswordFile string `json:"password_file,omitempty"`
}

type PrintConfig struct {
	PrinterName    string `json:"printer_name"`
	RemoteDir      string `json:"remote_dir"`
	TimeoutSeconds int    `json:"timeout_seconds"`
}

type ConvertConfig struct {
	Pdftoppm     string `json:"pdftoppm"`
	Magick       string `json:"magick"`
	Identify     string `json:"identify"`
	DPI          int    `json:"dpi"`
	MaxWidth     int    `json:"max_width"`
	MaxHeight    int    `json:"max_height"`
	CanvasWidth  int    `json:"canvas_width"`
	CanvasHeight int    `json:"canvas_height"`
	JPEGQuality  int    `json:"jpeg_quality"`
}

type VerifyConfig struct {
	BaseURL     string `json:"base_url"`
	HistoryPath string `json:"history_path"`
}

func DefaultPath() (string, error) {
	if p := strings.TrimSpace(os.Getenv("PRINT_BRIDGE_CONFIG")); p != "" {
		return p, nil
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
	if c.SSH.Host == "" || c.SSH.User == "" || c.SSH.Port == 0 {
		return fmt.Errorf("ssh host, port, and user are required")
	}
	if c.SSH.PasswordEnv == "" && c.SSH.PasswordFile == "" {
		return fmt.Errorf("password_env or password_file is required")
	}
	if c.Print.PrinterName == "" || c.Print.RemoteDir == "" {
		return fmt.Errorf("print.printer_name and print.remote_dir are required")
	}
	if c.Convert.Pdftoppm == "" || c.Convert.Magick == "" || c.Convert.Identify == "" {
		return fmt.Errorf("convert.pdftoppm, convert.magick, and convert.identify are required")
	}
	return nil
}

func (c Config) Password() (string, error) {
	if c.SSH.PasswordFile != "" {
		data, err := os.ReadFile(c.SSH.PasswordFile)
		if err != nil {
			return "", fmt.Errorf("read password file: %w", err)
		}
		return strings.TrimSpace(string(data)), nil
	}
	if c.SSH.PasswordEnv == "" {
		return "", fmt.Errorf("no password source configured")
	}
	password := os.Getenv(c.SSH.PasswordEnv)
	if password == "" {
		return "", fmt.Errorf("environment variable %s is empty", c.SSH.PasswordEnv)
	}
	return password, nil
}

func ApplyDefaults(cfg *Config) {
	if cfg.SSH.Port == 0 {
		cfg.SSH.Port = 22
	}
	if cfg.Print.TimeoutSeconds == 0 {
		cfg.Print.TimeoutSeconds = 120
	}
	if cfg.Convert.DPI == 0 {
		cfg.Convert.DPI = 200
	}
	if cfg.Convert.MaxWidth == 0 {
		cfg.Convert.MaxWidth = 1600
	}
	if cfg.Convert.MaxHeight == 0 {
		cfg.Convert.MaxHeight = 2200
	}
	if cfg.Convert.CanvasWidth == 0 {
		cfg.Convert.CanvasWidth = 1654
	}
	if cfg.Convert.CanvasHeight == 0 {
		cfg.Convert.CanvasHeight = 2339
	}
	if cfg.Convert.JPEGQuality == 0 {
		cfg.Convert.JPEGQuality = 92
	}
}
