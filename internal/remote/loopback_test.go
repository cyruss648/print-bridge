package remote

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyruss648/print-bridge/internal/config"
	"github.com/cyruss648/print-bridge/internal/convert"
	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
)

type loopbackRelay struct {
	fs          sftp.Handlers
	mode        string
	stop        chan struct{}
	second      atomic.Bool
	submissions atomic.Int32
}

func (r *loopbackRelay) Filewrite(req *sftp.Request) (io.WriterAt, error) {
	if req.Filepath == "/C:/incoming/second.jpg" {
		r.second.Store(true)
		switch r.mode {
		case "blocked upload":
			<-r.stop
			return nil, io.ErrClosedPipe
		case "upload rejected":
			return nil, os.ErrPermission
		}
	}
	return r.fs.FilePut.Filewrite(req)
}

func (r *loopbackRelay) session(ch ssh.Channel, requests <-chan *ssh.Request) {
	defer ch.Close()
	for req := range requests {
		var payload struct{ Value string }
		if ssh.Unmarshal(req.Payload, &payload) != nil {
			req.Reply(false, nil)
			continue
		}
		switch {
		case req.Type == "subsystem" && payload.Value == "sftp":
			req.Reply(true, nil)
			handlers := r.fs
			handlers.FilePut = r
			server := sftp.NewRequestServer(ch, handlers)
			defer server.Close()
			server.Serve()
			return
		case req.Type == "exec":
			// Acknowledge protocol markers only. Never run the command.
			req.Reply(true, nil)
			r.submissions.Add(1)
			if r.mode == "blocked submission" {
				<-r.stop
				return
			}
			io.WriteString(ch, "ALL_SUBMITTED\n")
			ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
			return
		default:
			req.Reply(false, nil)
		}
	}
}

func (r *loopbackRelay) connect(t *testing.T, timeout int) *Client {
	t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	const password = "loopback-only"
	server := &ssh.ServerConfig{PasswordCallback: func(meta ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
		if meta.User() != "fixture" || string(pw) != password {
			return nil, errors.New("unexpected fixture credentials")
		}
		return nil, nil
	}}
	server.AddHostKey(signer)
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		raw, err := ln.Accept()
		if err != nil {
			return
		}
		defer raw.Close()
		// Bound a regression even if the client never enforces its own timeout.
		raw.SetDeadline(time.Now().Add(6 * time.Second))
		conn, channels, requests, err := ssh.NewServerConn(raw, server)
		if err != nil {
			return
		}
		defer conn.Close()
		go ssh.DiscardRequests(requests)
		var sessions sync.WaitGroup
		defer sessions.Wait()
		for incoming := range channels {
			if incoming.ChannelType() != "session" {
				incoming.Reject(ssh.UnknownChannelType, "session only")
				continue
			}
			ch, reqs, err := incoming.Accept()
			if err != nil {
				return
			}
			sessions.Add(1)
			go func() { defer sessions.Done(); r.session(ch, reqs) }()
		}
	}()
	t.Cleanup(func() { close(r.stop); ln.Close(); <-done })
	cfg := config.Config{
		SSH:   config.SSHConfig{Host: "127.0.0.1", Port: ln.Addr().(*net.TCPAddr).Port, User: "fixture"},
		Print: config.PrintConfig{RemoteDir: "C:\\incoming", PrinterName: "fixture", TimeoutSeconds: timeout},
	}
	client, err := Connect(cfg, password)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	return client
}

func TestLoopbackUploadAndPrint(t *testing.T) {
	for _, tc := range []struct {
		mode        string
		timeout     int
		submissions int32
	}{
		{"success", 4, 1},
		{"upload rejected", 4, 0},
		{"blocked upload", 1, 0},
		{"blocked submission", 2, 1},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			local := t.TempDir()
			relay := &loopbackRelay{fs: sftp.InMemHandler(), mode: tc.mode, stop: make(chan struct{})}
			data := [][]byte{bytes.Repeat([]byte{0xff, 0, 0x80, 13, 10}, 32001), {0, 1, 2, 0xff, 0xd9}}
			var jobs []convert.Job
			for i, name := range []string{"first.jpg", "second.jpg"} {
				file := filepath.Join(local, name)
				if err := os.WriteFile(file, data[i], 0600); err != nil {
					t.Fatal(err)
				}
				jobs = append(jobs, convert.Job{Name: name, LocalPath: file, Landscape: i == 1})
			}
			client := relay.connect(t, tc.timeout)
			start := time.Now()
			err := client.UploadAndPrint(jobs)
			elapsed := time.Since(start)
			if (err == nil) != (tc.mode == "success") {
				t.Fatalf("UploadAndPrint returned %v", err)
			}
			if !relay.second.Load() {
				t.Fatalf("second SFTP open never reached, result %v", err)
			}
			if got := relay.submissions.Load(); got != tc.submissions {
				t.Errorf("submission requests = %d, want %d", got, tc.submissions)
			}
			if strings.HasPrefix(tc.mode, "blocked") {
				want := time.Duration(tc.timeout) * time.Second
				if elapsed < want-200*time.Millisecond || elapsed > want+750*time.Millisecond {
					t.Errorf("returned after %v, configured timeout %v, error %v", elapsed, want, err)
				}
			}
			for i, job := range jobs {
				if i == 1 && tc.submissions == 0 {
					continue
				}
				req := sftp.NewRequest("Get", "/C:/incoming/"+job.Name)
				req.Flags = 1 // SSH_FXF_READ
				file, err := relay.fs.FileGet.Fileread(req)
				if err != nil {
					t.Fatal(err)
				}
				got, err := io.ReadAll(io.NewSectionReader(file, 0, int64(len(data[i])+1)))
				if err != nil {
					t.Fatal(err)
				}
				if !bytes.Equal(got, data[i]) {
					t.Errorf("%s content mismatch, received %d bytes, want %d", job.Name, len(got), len(data[i]))
				}
			}
		})
	}
}
