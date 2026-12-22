package config

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestDefaultPath(t *testing.T) {
	root := t.TempDir()
	t.Setenv("HOME", root)
	t.Setenv("USERPROFILE", root)
	t.Setenv("PRINT_BRIDGE_CONFIG", " ")
	legacy := filepath.Join(root, ".config", "print-bridge", "config.json")
	bundled := filepath.Join(root, "config", "config.json")
	executable := func() (string, error) {
		return filepath.Join(root, "bin", "print-bridge"), nil
	}

	t.Run("missing file", func(t *testing.T) {
		if got, err := defaultPath(executable, os.Stat); err != nil || got != legacy {
			t.Fatalf("got %q, %v, want %q", got, err, legacy)
		}
	})
	if err := os.Mkdir(filepath.Dir(bundled), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bundled, []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Run("bundled file", func(t *testing.T) {
		if got, err := defaultPath(executable, os.Stat); err != nil || got != bundled {
			t.Fatalf("got %q, %v, want %q", got, err, bundled)
		}
	})
	t.Run("outside bin", func(t *testing.T) {
		other := func() (string, error) {
			return filepath.Join(root, "sbin", "print-bridge"), nil
		}
		if got, err := defaultPath(other, os.Stat); err != nil || got != legacy {
			t.Fatalf("got %q, %v, want %q", got, err, legacy)
		}
	})
	t.Run("permission denied", func(t *testing.T) {
		denied := func(path string) (os.FileInfo, error) {
			return nil, &os.PathError{Op: "stat", Path: path, Err: os.ErrPermission}
		}
		if got, err := defaultPath(executable, denied); !errors.Is(err, os.ErrPermission) || got != "" {
			t.Fatalf("got %q, %v, want permission error", got, err)
		}
	})
	t.Run("environment overrides bundled file", func(t *testing.T) {
		t.Setenv("PRINT_BRIDGE_CONFIG", " custom.json ")
		if got, err := defaultPath(executable, os.Stat); err != nil || got != "custom.json" {
			t.Fatalf("got %q, %v, want custom.json", got, err)
		}
	})
}
