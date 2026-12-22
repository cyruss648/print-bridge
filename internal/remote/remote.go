package remote

import (
	"bytes"
	"fmt"
	"io"
	"net"
	"os"
	"path"
	"strconv"
	"strings"
	"time"

	cfgpkg "github.com/cyruss648/print-bridge/internal/config"
	"github.com/cyruss648/print-bridge/internal/convert"
	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
)

type Client struct {
	client    *ssh.Client
	cfg       cfgpkg.Config
	transport net.Conn
	timeout   time.Duration
}

func Connect(cfg cfgpkg.Config, password string) (*Client, error) {
	config := &ssh.ClientConfig{
		User:            cfg.SSH.User,
		Auth:            []ssh.AuthMethod{ssh.Password(password)},
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         10 * time.Second,
	}
	addr := net.JoinHostPort(strings.Trim(cfg.SSH.Host, "[]"), strconv.Itoa(cfg.SSH.Port))
	conn, err := net.DialTimeout("tcp", addr, config.Timeout)
	if err != nil {
		return nil, fmt.Errorf("ssh dial: %w", err)
	}
	if err := conn.SetDeadline(time.Now().Add(config.Timeout)); err != nil {
		conn.Close()
		return nil, err
	}
	sshConn, channels, requests, err := ssh.NewClientConn(conn, addr, config)
	if err != nil {
		conn.Close()
		return nil, fmt.Errorf("ssh handshake: %w", err)
	}
	timeout := time.Duration(cfg.Print.TimeoutSeconds) * time.Second
	if timeout <= 0 {
		timeout = 120 * time.Second
	}
	return &Client{
		client:    ssh.NewClient(sshConn, channels, requests),
		transport: conn,
		cfg:       cfg,
		timeout:   timeout,
	}, nil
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

// Bound the underlying socket: a stalled SSH channel can also block Close.
func (c *Client) deadline() error {
	return c.transport.SetDeadline(time.Now().Add(c.timeout))
}

func (c *Client) UploadAndPrint(jobs []convert.Job) error {
	if err := c.deadline(); err != nil {
		return err
	}
	files, err := sftp.NewClient(c.client)
	if err != nil {
		return fmt.Errorf("start SFTP: %w", err)
	}
	defer files.Close()
	dir := strings.ReplaceAll(c.cfg.Print.RemoteDir, "\\", "/")
	if err := files.MkdirAll(dir); err != nil {
		return fmt.Errorf("prepare SFTP directory: %w", err)
	}
	for _, job := range jobs {
		if err := c.deadline(); err != nil {
			return err
		}
		if err := upload(files, dir, job); err != nil {
			return fmt.Errorf("SFTP upload %s: %w", job.Name, err)
		}
	}
	if err := c.deadline(); err != nil {
		return err
	}
	if err := c.print(jobs); err != nil {
		return fmt.Errorf("submission uncertain; check queue before retrying: %w", err)
	}
	return nil
}

func upload(files *sftp.Client, dir string, job convert.Job) error {
	local, err := os.Open(job.LocalPath)
	if err != nil {
		return err
	}
	defer local.Close()
	info, err := local.Stat()
	if err != nil {
		return err
	}
	remotePath := path.Join(dir, path.Base(job.Name))
	remote, err := files.OpenFile(remotePath, os.O_WRONLY|os.O_CREATE|os.O_EXCL)
	if err != nil {
		return err
	}
	written, copyErr := io.Copy(remote, local)
	closeErr := remote.Close()
	if copyErr != nil {
		return copyErr
	}
	if closeErr != nil {
		return closeErr
	}
	stat, err := files.Stat(remotePath)
	if err != nil {
		return err
	}
	if written != info.Size() || stat.Size() != written {
		return fmt.Errorf("size mismatch: local %d, transferred %d, remote %d", info.Size(), written, stat.Size())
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
		fmt.Fprintf(&b, "  @{Name='%s'; Landscape=$%t}\n", escapePowerShellSingleQuoted(job.Name), job.Landscape)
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
	b.WriteString("  $pd.PrintController=New-Object System.Drawing.Printing.StandardPrintController\n")
	b.WriteString("  $pd.DocumentName=$job.Name\n")
	b.WriteString("  $pd.PrinterSettings.Copies=1\n")
	b.WriteString("  $pd.DefaultPageSettings.Landscape=[bool]$job.Landscape\n")
	b.WriteString("  $h={ param($s,$e) $e.Graphics.DrawImage($script:imgToPrint,$e.PageBounds); $e.HasMorePages=$false }\n")
	b.WriteString("  $pd.add_PrintPage($h)\n")
	b.WriteString("  try { $pd.Print() } finally {\n")
	b.WriteString("    $pd.remove_PrintPage($h)\n    $pd.Dispose()\n")
	b.WriteString("    $img.Dispose()\n  }\n")
	b.WriteString("  Write-Output ('SUBMITTED '+$job.Name)\n")
	b.WriteString("}\n")
	b.WriteString("Write-Output 'ALL_SUBMITTED'\n")
	return b.String()
}

func escapePowerShellSingleQuoted(s string) string {
	return strings.ReplaceAll(s, "'", "''")
}
