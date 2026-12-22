package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"sort"
	"time"

	cfgpkg "github.com/cyruss648/print-bridge/internal/config"
	"github.com/cyruss648/print-bridge/internal/convert"
	"github.com/cyruss648/print-bridge/internal/remote"
	"github.com/cyruss648/print-bridge/internal/verify"
)

type options struct {
	dryRun      bool
	noVerify    bool
	keepWork    bool
	jsonOutput  bool
	verifyTries int
	configPath  string
	printerName string
	orientation string
	scale       string
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "print-bridge:", err)
		os.Exit(1)
	}
}

func run() error {
	var opts options
	fs := flag.NewFlagSet("print-bridge", flag.ContinueOnError)
	fs.BoolVar(&opts.dryRun, "dry-run", false, "prepare print jobs but do not upload or print")
	fs.BoolVar(&opts.noVerify, "no-verify", false, "do not query printer job history")
	fs.BoolVar(&opts.keepWork, "keep-work", false, "keep converted temporary files")
	fs.BoolVar(&opts.jsonOutput, "json", false, "print machine-readable output")
	fs.IntVar(&opts.verifyTries, "verify-tries", 6, "number of job history checks")
	fs.StringVar(&opts.configPath, "config", "", "config path (overrides PRINT_BRIDGE_CONFIG, then ../config/config.json relative to the executable directory if it is bin and the file exists, then ~/.config/print-bridge/config.json)")
	fs.StringVar(&opts.printerName, "printer", "", "printer profile name from config")
	fs.Func("orientation", "override layout orientation (auto, portrait, landscape)", func(value string) error {
		if value == "" {
			return fmt.Errorf("orientation cannot be empty")
		}
		opts.orientation = value
		return (cfgpkg.LayoutConfig{Orientation: value}).Validate()
	})
	fs.Func("scale", "override layout scale (fit, original)", func(value string) error {
		if value == "" {
			return fmt.Errorf("scale cannot be empty")
		}
		opts.scale = value
		return (cfgpkg.LayoutConfig{Scale: value}).Validate()
	})
	if err := fs.Parse(os.Args[1:]); err != nil {
		if err == flag.ErrHelp {
			return nil
		}
		return err
	}
	if fs.NArg() == 0 {
		return fmt.Errorf("usage: print-bridge [flags] <file-or-directory>...")
	}

	configPath := opts.configPath
	if configPath == "" {
		var err error
		configPath, err = cfgpkg.DefaultPath()
		if err != nil {
			return err
		}
	}
	cfg, err := cfgpkg.Load(configPath)
	if err != nil {
		return err
	}
	printerConfig, err := cfg.SelectPrinter(opts.printerName)
	if err != nil {
		return err
	}
	cfg = printerConfig
	if opts.orientation != "" {
		cfg.Layout.Orientation = opts.orientation
	}
	if opts.scale != "" {
		cfg.Layout.Scale = opts.scale
	}
	cfgpkg.ApplyDefaults(&cfg)
	if err := cfg.Validate(); err != nil {
		return err
	}

	inputs, err := convert.Inputs(fs.Args())
	if err != nil {
		return err
	}
	if len(inputs) == 0 {
		return fmt.Errorf("no printable files found")
	}
	workDir, err := os.MkdirTemp("", "print-bridge-")
	if err != nil {
		return err
	}
	if !opts.keepWork {
		defer os.RemoveAll(workDir)
	}
	jobs, err := convert.Prepare(inputs, workDir, cfg.Convert)
	if err != nil {
		return err
	}

	if opts.dryRun {
		return emitPlan(opts.jsonOutput, cfg, jobs, workDir)
	}

	password, err := cfg.Password()
	if err != nil {
		return err
	}
	client, err := remote.Connect(cfg, password)
	if err != nil {
		return err
	}
	defer client.Close()
	if err := client.UploadAndPrint(jobs); err != nil {
		return err
	}

	var results []verify.Result
	if !opts.noVerify {
		results, err = verify.Wait(cfg.Verify, cfg.SSH.User, jobs, opts.verifyTries, 2*time.Second)
	}
	if outputErr := emitResult(opts.jsonOutput, jobs, results, opts.noVerify); outputErr != nil {
		return fmt.Errorf("submitted %d jobs; failed to report status: %w", len(jobs), outputErr)
	}
	if err != nil {
		return fmt.Errorf("submitted %d jobs; verification failed, check history before retrying: %w", len(jobs), err)
	}
	return nil
}

func emitPlan(asJSON bool, cfg cfgpkg.Config, jobs []convert.Job, workDir string) error {
	plan := map[string]any{
		"config":  cfg.SSH.User + "@" + cfg.SSH.Host,
		"printer": cfg.Print.PrinterName,
		"workdir": workDir,
		"jobs":    jobs,
	}
	if asJSON {
		data, err := json.MarshalIndent(plan, "", "  ")
		if err != nil {
			return err
		}
		fmt.Println(string(data))
		return nil
	}
	fmt.Printf("dry-run user=%s printer=%s jobs=%d workdir=%s\n", cfg.SSH.User, cfg.Print.PrinterName, len(jobs), workDir)
	for i, job := range jobs {
		fmt.Printf("%d\t%s\tlandscape=%t\t%s\n", i+1, job.Name, job.Landscape, job.Source)
	}
	return nil
}

func emitResult(asJSON bool, jobs []convert.Job, results []verify.Result, noVerify bool) error {
	if asJSON {
		verified := !noVerify && len(results) == len(jobs)
		for _, result := range results {
			verified = verified && result.Matched
		}
		data, err := json.MarshalIndent(map[string]any{
			"submitted": len(jobs),
			"verified":  verified,
			"results":   results,
		}, "", "  ")
		if err != nil {
			return err
		}
		fmt.Println(string(data))
		return nil
	}
	fmt.Printf("submitted=%d\n", len(jobs))
	if noVerify {
		return nil
	}
	sort.Slice(results, func(i, j int) bool { return results[i].Name < results[j].Name })
	for _, r := range results {
		fmt.Printf("%s\tjob=%s\tuser=%s\tstatus=%s\tmatched=%t\n", r.Name, r.JobID, r.User, r.Status, r.Matched)
	}
	return nil
}
