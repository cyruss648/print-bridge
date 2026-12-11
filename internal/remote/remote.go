package remote

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"path"
	"strings"
	"time"

	cfgpkg "github.com/cyruss648/print-bridge/internal/config"
	"github.com/cyruss648/print-bridge/internal/convert"
	"golang.org/x/crypto/ssh"
)

type Client struct {
	client   *ssh.Client
	cfg      cfgpkg.Config
	password string
}

func Connect(cfg cfgpkg.Config, password string) (*Client, error) {
	config := &ssh.ClientConfig{
		User:            cfg.SSH.User,
		Auth:            []ssh.AuthMethod{ssh.Password(password)},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         10 * time.Second,
	}
	addr := fmt.Sprintf("%s:%d", cfg.SSH.Host, cfg.SSH.Port)
	client, err := ssh.Dial("tcp", addr, config)
	if err != nil {
		return nil, fmt.Errorf("ssh dial %s: %w", addr, err)
	}
	return &Client{client: client, cfg: cfg, password: password}, nil
}

func (c *Client) Close() error {
	return c.client.Close()
}

func (c *Client) Run(command string) (string, error) {
	session, err := c.client.NewSession()
	if err != nil {
		return "", err
	}
	defer session.Close()
	var stdout, stderr bytes.Buffer
	session.Stdout = &stdout
	session.Stderr = &stderr
	if err := session.Run(command); err != nil {
		return stdout.String(), fmt.Errorf("run remote command: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	return stdout.String(), nil
}

func (c *Client) EnsureRemoteDir() error {
	command := fmt.Sprintf("powershell -NoProfile -NonInteractive -Command \"New-Item -ItemType Directory -Force -Path '%s' | Out-Null; Write-Output REMOTE_DIR_READY\"", escapePowerShellSingleQuoted(c.cfg.Print.RemoteDir))
	out, err := c.Run(command)
	if err != nil {
		return err
	}
	if !strings.Contains(out, "REMOTE_DIR_READY") {
		return fmt.Errorf("remote dir not ready: %s", strings.TrimSpace(out))
	}
	return nil
}

func (c *Client) UploadAndPrint(jobs []convert.Job) error {
	if err := c.EnsureRemoteDir(); err != nil {
		return err
	}
	for _, job := range jobs {
		if err := c.upload(job); err != nil {
			return err
		}
	}
	return c.print(jobs)
}

func (c *Client) upload(job convert.Job) error {
	local, err := os.Open(job.LocalPath)
	if err != nil {
		return fmt.Errorf("open %s: %w", job.LocalPath, err)
	}
	defer local.Close()
	remotePath := remoteJoin(c.cfg.Print.RemoteDir, job.Name)
	command := fmt.Sprintf("powershell -NoProfile -NonInteractive -Command \"$p='%s'; [IO.File]::WriteAllBytes($p,[Convert]::FromBase64String([Console]::In.ReadToEnd())); Write-Output ('UPLOADED '+$p)\"", escapePowerShellSingleQuoted(remotePath))
	session, err := c.client.NewSession()
	if err != nil {
		return err
	}
	defer session.Close()
	stdin, err := session.StdinPipe()
	if err != nil {
		return err
	}
	var stdout, stderr bytes.Buffer
	session.Stdout = &stdout
	session.Stderr = &stderr
	if err := session.Start(command); err != nil {
		return err
	}
	data, err := io.ReadAll(local)
	if err != nil {
		return err
	}
	if _, err := stdin.Write(encodeBase64Bytes(data)); err != nil {
		return err
	}
	if err := stdin.Close(); err != nil {
		return err
	}
	if err := session.Wait(); err != nil {
		return fmt.Errorf("upload %s: %w: %s", job.Name, err, strings.TrimSpace(stderr.String()))
	}
	if !strings.Contains(stdout.String(), "UPLOADED") {
		return fmt.Errorf("upload response missing for %s: %s", job.Name, strings.TrimSpace(stdout.String()))
	}
	return nil
}

func (c *Client) print(jobs []convert.Job) error {
	script := buildPrintScript(c.cfg.Print.RemoteDir, c.cfg.Print.PrinterName, jobs)
	command := "powershell -NoProfile -NonInteractive -EncodedCommand " + encodeUTF16LEBase64(script)
	out, err := c.Run(command)
	if err != nil {
		return err
	}
	if !strings.Contains(out, "ALL_SUBMITTED") {
		return fmt.Errorf("print submission incomplete: %s", strings.TrimSpace(out))
	}
	return nil
}

func buildPrintScript(remoteDir, printerName string, jobs []convert.Job) string {
	var b strings.Builder
	b.WriteString("$ErrorActionPreference='Stop'\n")
	fmt.Fprintf(&b, "$dir='%s'\n", escapePowerShellSingleQuoted(remoteDir))
	fmt.Fprintf(&b, "$printer='%s'\n", escapePowerShellSingleQuoted(printerName))
	b.WriteString("Add-Type -AssemblyName System.Drawing\n")
	b.WriteString("$jobs=@(\n")
	for _, job := range jobs {
		fmt.Fprintf(&b, "  @{Name='%s'; Landscape=%t}\n", escapePowerShellSingleQuoted(job.Name), job.Landscape)
	}
	b.WriteString(")\n")
	b.WriteString("foreach($job in $jobs){\n")
	b.WriteString("  $p=Join-Path $dir $job.Name\n")
	b.WriteString("  if(-not (Test-Path $p)){ throw ('Missing '+$p) }\n")
	b.WriteString("  $img=[System.Drawing.Image]::FromFile($p)\n")
	b.WriteString("  $pd=New-Object System.Drawing.Printing.PrintDocument\n")
	b.WriteString("  $pd.PrinterSettings.PrinterName=$printer\n")
	b.WriteString("  if(-not $pd.PrinterSettings.IsValid){ $img.Dispose(); throw 'Invalid printer' }\n")
	b.WriteString("  $script:imgToPrint=$img\n")
	b.WriteString("  $pd.DocumentName='print-bridge-'+$job.Name\n")
	b.WriteString("  $pd.PrinterSettings.Copies=1\n")
	b.WriteString("  $pd.PrinterSettings.DefaultPageSettings.Landscape=[bool]$job.Landscape\n")
	b.WriteString("  $h={ param($s,$e) $e.Graphics.DrawImage($script:imgToPrint,$e.PageBounds); $e.HasMorePages=$false }\n")
	b.WriteString("  $pd.add_PrintPage($h)\n")
	b.WriteString("  $pd.Print()\n")
	b.WriteString("  $pd.remove_PrintPage($h)\n")
	b.WriteString("  $img.Dispose()\n")
	b.WriteString("  Write-Output ('SUBMITTED '+$job.Name)\n")
	b.WriteString("}\n")
	b.WriteString("Write-Output 'ALL_SUBMITTED'\n")
	return b.String()
}

func remoteJoin(dir, name string) string {
	dir = strings.TrimRight(dir, "\\/")
	return dir + "\\" + path.Base(name)
}

func escapePowerShellSingleQuoted(s string) string {
	return strings.ReplaceAll(s, "'", "''")
}
