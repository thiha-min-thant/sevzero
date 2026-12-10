package docker

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/moby/moby/client"

	"github.com/thiha-min-thant/sevzero/internal/runtime"
	"github.com/thiha-min-thant/sevzero/internal/scenario"
	"github.com/thiha-min-thant/sevzero/internal/session"
)

// halfCloseConn wraps net.Pipe with CloseWrite support while preserving
// net.Pipe's real SetReadDeadline/SetWriteDeadline behavior needed by net/http.
type halfCloseConn struct {
	net.Conn
	peer           net.Conn
	writeEOF       chan struct{}
	readEOF        chan struct{}
	closeWriteOnce sync.Once
}

func newDuplexPair() (*halfCloseConn, *halfCloseConn) {
	c1, c2 := net.Pipe()
	eof1to2 := make(chan struct{})
	eof2to1 := make(chan struct{})
	return &halfCloseConn{Conn: c1, peer: c2, writeEOF: eof1to2, readEOF: eof2to1},
		&halfCloseConn{Conn: c2, peer: c1, writeEOF: eof2to1, readEOF: eof1to2}
}

func (c *halfCloseConn) Read(p []byte) (int, error) {
	select {
	case <-c.readEOF:
		return 0, io.EOF
	default:
	}
	n, err := c.Conn.Read(p)
	if err != nil {
		select {
		case <-c.readEOF:
			if n > 0 {
				return n, nil
			}
			return 0, io.EOF
		default:
		}
	}
	return n, err
}

func (c *halfCloseConn) CloseWrite() error {
	c.closeWriteOnce.Do(func() {
		close(c.writeEOF)
		_ = c.peer.SetReadDeadline(time.Unix(1, 0))
	})
	return nil
}

func (c *halfCloseConn) Close() error {
	_ = c.CloseWrite()
	return c.Conn.Close()
}

type memAddr string

func (a memAddr) Network() string { return "mem" }
func (a memAddr) String() string  { return string(a) }

type memListener struct {
	conns  chan net.Conn
	closed chan struct{}
	once   sync.Once
}

func newMemListener() *memListener {
	return &memListener{
		conns:  make(chan net.Conn, 16),
		closed: make(chan struct{}),
	}
}

func (l *memListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.conns:
		return c, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *memListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

func (l *memListener) Addr() net.Addr { return memAddr("mock-docker") }

func (l *memListener) dial(ctx context.Context, _, _ string) (net.Conn, error) {
	clientSide, serverSide := newDuplexPair()
	select {
	case l.conns <- serverSide:
		return clientSide, nil
	case <-l.closed:
		_ = clientSide.Close()
		_ = serverSide.Close()
		return nil, net.ErrClosed
	case <-ctx.Done():
		_ = clientSide.Close()
		_ = serverSide.Close()
		return nil, ctx.Err()
	}
}

// mockDaemon serves a minimal subset of the Docker Engine HTTP API over an
// in-memory listener so tests run without a real Docker daemon or OS sockets.
type mockDaemon struct {
	server *httptest.Server
	ln     *memListener
	host   string

	mu sync.Mutex

	pingStatus int

	imageInspectFn func(path string) (int, any)

	containerCreateStatus int
	containerCreateID     string
	containerCreateWarns  []string
	containerCreateBody   any

	containerStartStatus int
	containerStopStatus  int
	containerStopErrMsg  string
	containerRemoveStat  int
	containerRemoveErr   string

	containerInspectStatus int
	containerInspectBody   any

	containerListStatus int
	containerListBody   any

	execCreateStatus int
	execCreateID     string
	execAttachFn     func(w http.ResponseWriter, r *http.Request)
	execInspectFn    func(id string) (int, any)

	// Default exec attach output when execAttachFn is nil.
	execStdout string
	execStderr string

	// Recorded calls.
	stopCalls       []string
	removeCalls     []string
	lastExecCreate  map[string]any
	lastCreateBody  map[string]any
	execStdin       string
	imageInspectCnt int
}

func newMockDaemon(t *testing.T) *mockDaemon {
	t.Helper()
	d := &mockDaemon{
		pingStatus:             http.StatusOK,
		containerCreateStatus:  http.StatusCreated,
		containerCreateID:      "abcdef0123456789abcdef0123456789",
		containerStartStatus:   http.StatusNoContent,
		containerStopStatus:    http.StatusNoContent,
		containerRemoveStat:    http.StatusNoContent,
		containerInspectStatus: http.StatusOK,
		containerListStatus:    http.StatusOK,
		execCreateStatus:       http.StatusCreated,
		execCreateID:           "exec-1",
	}

	ln := newMemListener()
	srv := httptest.NewUnstartedServer(http.HandlerFunc(d.serveHTTP))
	srv.Listener = ln
	srv.Start()
	t.Cleanup(srv.Close)

	d.server = srv
	d.ln = ln
	d.host = "http://mock-docker"
	return d
}

func (d *mockDaemon) newRuntime(t *testing.T, opts Options) *Runtime {
	t.Helper()
	cli, err := client.New(
		client.WithHost(d.host),
		client.WithDialContext(d.ln.dial),
		client.WithAPIVersionNegotiation(),
	)
	if err != nil {
		t.Fatalf("client.New against mock daemon: %v", err)
	}
	r := &Runtime{
		cli:    cli,
		out:    opts.Out,
		stdin:  opts.Stdin,
		stdout: opts.Stdout,
		stderr: opts.Stderr,
		docker: opts.DockerBinary,
		host:   d.host,
	}
	if r.out == nil {
		r.out = io.Discard
	}
	if r.stdin == nil {
		r.stdin = os.Stdin
	}
	if r.stdout == nil {
		r.stdout = os.Stdout
	}
	if r.stderr == nil {
		r.stderr = os.Stderr
	}
	if r.docker == "" {
		r.docker = "docker"
	}
	t.Cleanup(func() { _ = r.Close() })
	return r
}

func stripAPIVersion(p string) string {
	// Routes look like /_ping or /v1.47/containers/...
	if strings.HasPrefix(p, "/v") {
		if idx := strings.IndexByte(p[1:], '/'); idx >= 0 {
			return p[idx+1:]
		}
	}
	return p
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if v != nil {
		_ = json.NewEncoder(w).Encode(v)
	}
}

func writeDockerErr(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"message": msg})
}

func (d *mockDaemon) serveHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("API-Version", "1.47")
	path := stripAPIVersion(r.URL.Path)

	switch {
	case path == "/_ping":
		d.mu.Lock()
		st := d.pingStatus
		d.mu.Unlock()
		if st != http.StatusOK {
			writeDockerErr(w, st, "daemon unavailable")
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("OK"))

	case strings.HasPrefix(path, "/images/") && strings.HasSuffix(path, "/json") && r.Method == http.MethodGet:
		d.mu.Lock()
		d.imageInspectCnt++
		fn := d.imageInspectFn
		d.mu.Unlock()
		if fn != nil {
			st, body := fn(path)
			writeJSON(w, st, body)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"Id":     "sha256:1111",
			"Config": map[string]any{"User": "sev"},
		})

	case path == "/containers/create" && r.Method == http.MethodPost:
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		d.mu.Lock()
		d.lastCreateBody = body
		st := d.containerCreateStatus
		id := d.containerCreateID
		warns := d.containerCreateWarns
		custom := d.containerCreateBody
		d.mu.Unlock()
		if st >= 400 {
			writeDockerErr(w, st, "create failed")
			return
		}
		if custom != nil {
			writeJSON(w, st, custom)
			return
		}
		writeJSON(w, st, map[string]any{"Id": id, "Warnings": warns})

	case strings.HasPrefix(path, "/containers/") && strings.HasSuffix(path, "/start") && r.Method == http.MethodPost:
		d.mu.Lock()
		st := d.containerStartStatus
		d.mu.Unlock()
		if st >= 400 {
			writeDockerErr(w, st, "start failed")
			return
		}
		w.WriteHeader(st)

	case strings.HasPrefix(path, "/containers/") && strings.HasSuffix(path, "/stop") && r.Method == http.MethodPost:
		id := strings.TrimSuffix(strings.TrimPrefix(path, "/containers/"), "/stop")
		d.mu.Lock()
		d.stopCalls = append(d.stopCalls, id)
		st := d.containerStopStatus
		msg := d.containerStopErrMsg
		d.mu.Unlock()
		if st >= 400 {
			if msg == "" {
				msg = "stop failed"
			}
			writeDockerErr(w, st, msg)
			return
		}
		w.WriteHeader(st)

	case strings.HasPrefix(path, "/containers/") && strings.HasSuffix(path, "/json") && r.Method == http.MethodGet:
		if path == "/containers/json" {
			d.mu.Lock()
			st := d.containerListStatus
			body := d.containerListBody
			d.mu.Unlock()
			if st >= 400 {
				writeDockerErr(w, st, "list failed")
				return
			}
			if body == nil {
				body = []any{}
			}
			writeJSON(w, st, body)
			return
		}
		d.mu.Lock()
		st := d.containerInspectStatus
		body := d.containerInspectBody
		d.mu.Unlock()
		if st >= 400 {
			writeDockerErr(w, st, "No such container")
			return
		}
		if body == nil {
			body = map[string]any{
				"Id":     "abcdef0123456789",
				"Config": map[string]any{"User": "sev"},
				"State":  map[string]any{"Running": true},
			}
		}
		writeJSON(w, st, body)

	case strings.HasPrefix(path, "/containers/") && strings.HasSuffix(path, "/exec") && r.Method == http.MethodPost:
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		d.mu.Lock()
		d.lastExecCreate = body
		st := d.execCreateStatus
		id := d.execCreateID
		d.mu.Unlock()
		if st >= 400 {
			writeDockerErr(w, st, "exec create failed")
			return
		}
		writeJSON(w, st, map[string]string{"Id": id})

	case strings.HasPrefix(path, "/containers/") && r.Method == http.MethodDelete:
		id := strings.TrimPrefix(path, "/containers/")
		d.mu.Lock()
		d.removeCalls = append(d.removeCalls, id)
		st := d.containerRemoveStat
		msg := d.containerRemoveErr
		d.mu.Unlock()
		if st >= 400 {
			if msg == "" {
				msg = "remove failed"
			}
			writeDockerErr(w, st, msg)
			return
		}
		w.WriteHeader(st)

	case strings.HasPrefix(path, "/exec/") && strings.HasSuffix(path, "/start") && r.Method == http.MethodPost:
		_, _ = io.Copy(io.Discard, r.Body)
		d.mu.Lock()
		fn := d.execAttachFn
		outStr := d.execStdout
		errStr := d.execStderr
		d.mu.Unlock()
		if fn != nil {
			fn(w, r)
			return
		}
		d.hijackExec(w, outStr, errStr)

	case strings.HasPrefix(path, "/exec/") && strings.HasSuffix(path, "/json") && r.Method == http.MethodGet:
		id := strings.TrimSuffix(strings.TrimPrefix(path, "/exec/"), "/json")
		d.mu.Lock()
		fn := d.execInspectFn
		d.mu.Unlock()
		if fn != nil {
			st, body := fn(id)
			writeJSON(w, st, body)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"Running": false, "ExitCode": 0})

	default:
		writeDockerErr(w, http.StatusNotFound, "unhandled route: "+r.Method+" "+path)
	}
}

func (d *mockDaemon) hijackExec(w http.ResponseWriter, stdoutData, stderrData string) {
	hj, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "hijack unsupported", http.StatusInternalServerError)
		return
	}
	conn, rw, err := hj.Hijack()
	if err != nil {
		return
	}
	defer conn.Close()

	_, _ = rw.WriteString("HTTP/1.1 101 UPGRADED\r\n" +
		"Content-Type: application/vnd.docker.raw-stream\r\n" +
		"Connection: Upgrade\r\n" +
		"Upgrade: tcp\r\n\r\n")
	_ = rw.Flush()

	// Read whatever the client writes to stdin until EOF (CloseWrite).
	stdinBytes, _ := io.ReadAll(rw.Reader)
	d.mu.Lock()
	d.execStdin = string(stdinBytes)
	d.mu.Unlock()

	if stdoutData != "" {
		writeStdFrame(conn, 1, stdoutData)
	}
	if stderrData != "" {
		writeStdFrame(conn, 2, stderrData)
	}
}

func writeStdFrame(w io.Writer, streamType byte, data string) {
	var hdr [8]byte
	hdr[0] = streamType
	binary.BigEndian.PutUint32(hdr[4:], uint32(len(data)))
	_, _ = w.Write(hdr[:])
	_, _ = io.WriteString(w, data)
}

func makeTestScenario(t *testing.T, privs []string) *scenario.Spec {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "linux", "test", "unit")
	privYAML := ""
	if len(privs) > 0 {
		privYAML = "privileges:\n"
		for _, p := range privs {
			privYAML += "  - " + p + "\n"
		}
	}
	writeFiles(t, dir, map[string]string{
		"scenario.yaml": `spec_version: 1
id: linux/test/unit
title: Mock daemon fixture
description: Fixture used by mock Docker daemon unit tests.
track: linux
topic: test
level: beginner
time_limit: 5m
type: fix
` + privYAML + `hints:
  - Test hint.
`,
		"Dockerfile":  "FROM scratch\nUSER sev\n",
		"setup.sh":    "#!/usr/bin/env bash\necho setup-ok\n",
		"check.sh":    "#!/usr/bin/env bash\necho check-ok\n",
		"solution.sh": "#!/usr/bin/env bash\necho sol\n",
	})
	spec, err := scenario.Load(dir)
	if err != nil {
		t.Fatalf("scenario.Load: %v", err)
	}
	return spec
}

func makeFakeDockerCLI(t *testing.T, body string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "fake-docker")
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestNewAndMetadata(t *testing.T) {
	t.Run("name and close", func(t *testing.T) {
		d := newMockDaemon(t)
		rt := d.newRuntime(t, Options{})
		if rt.Name() != "docker" {
			t.Errorf("Name() = %q, want docker", rt.Name())
		}
		if err := rt.Close(); err != nil {
			t.Errorf("Close: %v", err)
		}
	})

	t.Run("unreachable host returns actionable error", func(t *testing.T) {
		_, err := New(context.Background(), Options{Host: "unix:///nonexistent/sevzero-test.sock"})
		if err == nil || !strings.Contains(err.Error(), "Docker is not reachable") {
			t.Fatalf("New(unreachable) = %v, want unreachable error", err)
		}
	})
}

func TestInspectWithMockDaemon(t *testing.T) {
	d := newMockDaemon(t)
	rt := d.newRuntime(t, Options{})
	sess := &session.Session{ID: "s-1", Runtime: map[string]string{keyContainerID: "cid-1"}}

	ins, err := rt.Inspect(context.Background(), sess)
	if err != nil {
		t.Fatalf("Inspect: %v", err)
	}
	if ins.ID != "abcdef0123456789" || ins.Config == nil || ins.Config.User != "sev" {
		t.Errorf("unexpected inspect response: %+v", ins)
	}

	d.mu.Lock()
	d.containerInspectStatus = http.StatusNotFound
	d.mu.Unlock()
	if _, err := rt.Inspect(context.Background(), sess); err == nil {
		t.Error("expected error on 404 inspect")
	}
}

func TestStopAndFindContainer(t *testing.T) {
	t.Run("stop with container ID", func(t *testing.T) {
		d := newMockDaemon(t)
		var out bytes.Buffer
		rt := d.newRuntime(t, Options{Out: &out})
		sess := &session.Session{ID: "s-1", Runtime: map[string]string{keyContainerID: "1234567890abcdef"}}

		if err := rt.Stop(context.Background(), sess); err != nil {
			t.Fatalf("Stop: %v", err)
		}
		if len(d.stopCalls) != 1 || len(d.removeCalls) != 1 {
			t.Errorf("calls: stop=%v remove=%v", d.stopCalls, d.removeCalls)
		}
		if out.Len() != 0 {
			t.Errorf("unexpected warning output: %q", out.String())
		}
	})

	t.Run("stop warns on non-404 stop error but removes anyway", func(t *testing.T) {
		d := newMockDaemon(t)
		d.containerStopStatus = http.StatusInternalServerError
		var out bytes.Buffer
		rt := d.newRuntime(t, Options{Out: &out})
		sess := &session.Session{ID: "s-2", Runtime: map[string]string{keyContainerID: "1234567890abcdef"}}

		if err := rt.Stop(context.Background(), sess); err != nil {
			t.Fatalf("Stop: %v", err)
		}
		if !strings.Contains(out.String(), "removing anyway") || !strings.Contains(out.String(), "1234567890ab") {
			t.Errorf("expected warning with shortID, got %q", out.String())
		}
	})

	t.Run("stop ignores 404 on stop and remove", func(t *testing.T) {
		d := newMockDaemon(t)
		d.containerStopStatus = http.StatusNotFound
		d.containerStopErrMsg = "No such container"
		d.containerRemoveStat = http.StatusNotFound
		d.containerRemoveErr = "No such container"
		var out bytes.Buffer
		rt := d.newRuntime(t, Options{Out: &out})
		sess := &session.Session{ID: "s-3", Runtime: map[string]string{keyContainerID: "gone-id"}}

		if err := rt.Stop(context.Background(), sess); err != nil {
			t.Fatalf("Stop(404): %v", err)
		}
		if out.Len() != 0 {
			t.Errorf("unexpected warning on 404: %q", out.String())
		}
	})

	t.Run("remove error returned", func(t *testing.T) {
		d := newMockDaemon(t)
		d.containerRemoveStat = http.StatusInternalServerError
		d.containerRemoveErr = "busy"
		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-4", Runtime: map[string]string{keyContainerID: "1234567890abcdef"}}

		err := rt.Stop(context.Background(), sess)
		if err == nil || !strings.Contains(err.Error(), "remove container 1234567890ab") {
			t.Fatalf("Stop(remove err) = %v", err)
		}
	})

	t.Run("findContainer discovers container when ID empty", func(t *testing.T) {
		d := newMockDaemon(t)
		d.containerListBody = []map[string]any{{"Id": "found-cid-123456"}}
		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-5"}

		if err := rt.Stop(context.Background(), sess); err != nil {
			t.Fatalf("Stop via findContainer: %v", err)
		}
		if len(d.removeCalls) != 1 || d.removeCalls[0] != "found-cid-123456" {
			t.Errorf("removeCalls = %v", d.removeCalls)
		}
	})

	t.Run("findContainer empty list is no-op", func(t *testing.T) {
		d := newMockDaemon(t)
		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-6"}

		if err := rt.Stop(context.Background(), sess); err != nil {
			t.Fatalf("Stop(not found): %v", err)
		}
		if len(d.stopCalls) != 0 || len(d.removeCalls) != 0 {
			t.Errorf("expected no stop/remove calls")
		}
	})

	t.Run("findContainer list error propagated", func(t *testing.T) {
		d := newMockDaemon(t)
		d.containerListStatus = http.StatusInternalServerError
		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-7"}

		err := rt.Stop(context.Background(), sess)
		if err == nil || !strings.Contains(err.Error(), "list containers") {
			t.Fatalf("Stop(list err) = %v", err)
		}
	})
}

func TestEnsureImage(t *testing.T) {
	t.Run("already present skips build", func(t *testing.T) {
		d := newMockDaemon(t)
		var out bytes.Buffer
		rt := d.newRuntime(t, Options{Out: &out, DockerBinary: "/nonexistent/docker"})

		if err := rt.ensureImage(context.Background(), "sevzero/test:abc", []byte("tar")); err != nil {
			t.Fatalf("ensureImage: %v", err)
		}
		if out.Len() != 0 {
			t.Errorf("unexpected build output: %q", out.String())
		}
	})

	t.Run("builds missing image and passes archive and env", func(t *testing.T) {
		t.Setenv("DOCKER_HOST", "")
		d := newMockDaemon(t)
		var calls atomic.Int32
		d.imageInspectFn = func(string) (int, any) {
			if calls.Add(1) == 1 {
				return http.StatusNotFound, map[string]string{"message": "No such image"}
			}
			return http.StatusOK, map[string]any{"Id": "sha256:built", "Config": map[string]any{"User": "sev"}}
		}
		stdinCapture := filepath.Join(t.TempDir(), "stdin.bin")
		envCapture := filepath.Join(t.TempDir(), "env.txt")
		cli := makeFakeDockerCLI(t, "cat > "+stdinCapture+"\nprintf '%s|%s' \"$DOCKER_BUILDKIT\" \"$DOCKER_HOST\" > "+envCapture+"\necho built-ok")

		var out bytes.Buffer
		rt := d.newRuntime(t, Options{Out: &out, DockerBinary: cli})

		if err := rt.ensureImage(context.Background(), "sevzero/test:new", []byte("tar-payload")); err != nil {
			t.Fatalf("ensureImage(build): %v", err)
		}
		if !strings.Contains(out.String(), "building image sevzero/test:new") {
			t.Errorf("missing progress message: %q", out.String())
		}
		gotStdin, _ := os.ReadFile(stdinCapture)
		if string(gotStdin) != "tar-payload" {
			t.Errorf("build stdin = %q, want tar-payload", string(gotStdin))
		}
		gotEnv, _ := os.ReadFile(envCapture)
		if string(gotEnv) != "1|"+d.host {
			t.Errorf("build env = %q, want 1|%s", string(gotEnv), d.host)
		}
	})

	t.Run("build command fails", func(t *testing.T) {
		d := newMockDaemon(t)
		d.imageInspectFn = func(string) (int, any) {
			return http.StatusNotFound, map[string]string{"message": "No such image"}
		}
		cli := makeFakeDockerCLI(t, "echo 'syntax error in Dockerfile' >&2; exit 1")
		rt := d.newRuntime(t, Options{DockerBinary: cli})

		err := rt.ensureImage(context.Background(), "sevzero/test:fail", []byte("tar"))
		if err == nil || !strings.Contains(err.Error(), "docker build failed") || !strings.Contains(err.Error(), "syntax error in Dockerfile") {
			t.Fatalf("ensureImage(fail) = %v", err)
		}
	})

	t.Run("image missing after successful build", func(t *testing.T) {
		d := newMockDaemon(t)
		d.imageInspectFn = func(string) (int, any) {
			return http.StatusNotFound, map[string]string{"message": "No such image"}
		}
		cli := makeFakeDockerCLI(t, "cat >/dev/null; exit 0")
		rt := d.newRuntime(t, Options{DockerBinary: cli})

		err := rt.ensureImage(context.Background(), "sevzero/test:ghost", []byte("tar"))
		if err == nil || !strings.Contains(err.Error(), "missing after build") {
			t.Fatalf("ensureImage(missing) = %v", err)
		}
	})
}

func TestExecAndWaitExec(t *testing.T) {
	t.Run("happy path with polling waitExec", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execStdout = "hello stdout\n"
		d.execStderr = "hello stderr\n"
		var polls atomic.Int32
		d.execInspectFn = func(string) (int, any) {
			if polls.Add(1) == 1 {
				return http.StatusOK, map[string]any{"Running": true, "ExitCode": 0}
			}
			return http.StatusOK, map[string]any{"Running": false, "ExitCode": 7}
		}

		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-1", Runtime: map[string]string{keyContainerID: "cid-1", keyExecUser: "0"}}

		res, err := rt.Exec(context.Background(), sess, []byte("echo hi\n"), runtime.ExecOptions{
			Label: "probe",
			Env:   []string{"FOO=bar"},
		})
		if err != nil {
			t.Fatalf("Exec: %v", err)
		}
		if res.ExitCode != 7 || res.Stdout != "hello stdout\n" || res.Stderr != "hello stderr\n" {
			t.Errorf("res = %+v", res)
		}
		d.mu.Lock()
		gotStdin := d.execStdin
		gotUser := d.lastExecCreate["User"]
		d.mu.Unlock()
		if gotStdin != "echo hi\n" {
			t.Errorf("stdin = %q", gotStdin)
		}
		if gotUser != "0" {
			t.Errorf("exec user = %v, want 0", gotUser)
		}
	})

	t.Run("exec create error", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execCreateStatus = http.StatusInternalServerError
		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-1", Runtime: map[string]string{keyContainerID: "cid-1"}}

		_, err := rt.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{Label: "setup"})
		if err == nil || !strings.Contains(err.Error(), "setup: create exec") {
			t.Fatalf("err = %v", err)
		}
	})

	t.Run("exec attach error", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execAttachFn = func(w http.ResponseWriter, _ *http.Request) {
			writeDockerErr(w, http.StatusInternalServerError, "attach boom")
		}
		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-1", Runtime: map[string]string{keyContainerID: "cid-1"}}

		_, err := rt.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{Label: "check"})
		if err == nil || !strings.Contains(err.Error(), "check: attach exec") {
			t.Fatalf("err = %v", err)
		}
	})

	t.Run("stdcopy read error on corrupted stream", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execAttachFn = func(w http.ResponseWriter, _ *http.Request) {
			hj := w.(http.Hijacker)
			conn, rw, err := hj.Hijack()
			if err != nil {
				return
			}
			defer conn.Close()
			_, _ = rw.WriteString("HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
			_ = rw.Flush()
			// Invalid stdcopy header (stream type 99) causes stdcopy.StdCopy to fail.
			_, _ = conn.Write([]byte{99, 0, 0, 0, 0, 0, 0, 4, 'a', 'b', 'c', 'd'})
		}
		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-1", Runtime: map[string]string{keyContainerID: "cid-1"}}

		_, err := rt.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{Label: "check"})
		if err == nil || !strings.Contains(err.Error(), "check: read output") {
			t.Fatalf("err = %v", err)
		}
	})

	t.Run("waitExec inspect error", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execInspectFn = func(string) (int, any) {
			return http.StatusInternalServerError, map[string]string{"message": "inspect failed"}
		}
		rt := d.newRuntime(t, Options{})
		sess := &session.Session{ID: "s-1", Runtime: map[string]string{keyContainerID: "cid-1"}}

		_, err := rt.Exec(context.Background(), sess, []byte("true"), runtime.ExecOptions{Label: "check"})
		if err == nil || !strings.Contains(err.Error(), "check: inspect exec") {
			t.Fatalf("err = %v", err)
		}
	})

	t.Run("waitExec respects cancelled context", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execInspectFn = func(string) (int, any) {
			return http.StatusOK, map[string]any{"Running": true}
		}
		rt := d.newRuntime(t, Options{})
		ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
		defer cancel()

		_, err := rt.waitExec(ctx, "exec-1")
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("waitExec err = %v, want DeadlineExceeded", err)
		}
	})
}

func TestShellWithMockDaemon(t *testing.T) {
	t.Run("non-TTY shell copies stdout stderr and transcript", func(t *testing.T) {
		t.Setenv("TERM", "")
		d := newMockDaemon(t)
		d.execStdout = "prompt$ ok\n"
		d.execStderr = "warn\n"

		var stdout, stderr, transcript bytes.Buffer
		rt := d.newRuntime(t, Options{
			Stdin:  strings.NewReader("ls\n"),
			Stdout: &stdout,
			Stderr: &stderr,
		})
		sess := &session.Session{ID: "s-shell", Runtime: map[string]string{keyContainerID: "cid-1"}}

		if err := rt.Shell(context.Background(), sess, &transcript); err != nil {
			t.Fatalf("Shell: %v", err)
		}
		if stdout.String() != "prompt$ ok\n" || stderr.String() != "warn\n" {
			t.Errorf("stdout=%q stderr=%q", stdout.String(), stderr.String())
		}
		if !strings.Contains(transcript.String(), "prompt$ ok") || !strings.Contains(transcript.String(), "warn") {
			t.Errorf("transcript = %q", transcript.String())
		}
		d.mu.Lock()
		gotStdin := d.execStdin
		d.mu.Unlock()
		if gotStdin != "ls\n" {
			t.Errorf("shell stdin = %q, want ls\\n", gotStdin)
		}
	})

	t.Run("shell create error", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execCreateStatus = http.StatusInternalServerError
		rt := d.newRuntime(t, Options{Stdin: strings.NewReader("")})
		sess := &session.Session{ID: "s-shell", Runtime: map[string]string{keyContainerID: "cid-1"}}

		err := rt.Shell(context.Background(), sess, nil)
		if err == nil || !strings.Contains(err.Error(), "create shell") {
			t.Fatalf("err = %v", err)
		}
	})

	t.Run("shell attach error", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execAttachFn = func(w http.ResponseWriter, _ *http.Request) {
			writeDockerErr(w, http.StatusInternalServerError, "no attach")
		}
		rt := d.newRuntime(t, Options{Stdin: strings.NewReader("")})
		sess := &session.Session{ID: "s-shell", Runtime: map[string]string{keyContainerID: "cid-1"}}

		err := rt.Shell(context.Background(), sess, nil)
		if err == nil || !strings.Contains(err.Error(), "attach shell") {
			t.Fatalf("err = %v", err)
		}
	})

	t.Run("shell read error returned", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execAttachFn = func(w http.ResponseWriter, _ *http.Request) {
			hj := w.(http.Hijacker)
			conn, rw, err := hj.Hijack()
			if err != nil {
				return
			}
			defer conn.Close()
			_, _ = rw.WriteString("HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n")
			_ = rw.Flush()
			_, _ = conn.Write([]byte{99, 0, 0, 0, 0, 0, 0, 2, 'x', 'y'})
		}
		rt := d.newRuntime(t, Options{Stdin: strings.NewReader(""), Stdout: io.Discard, Stderr: io.Discard})
		sess := &session.Session{ID: "s-shell", Runtime: map[string]string{keyContainerID: "cid-1"}}

		err := rt.Shell(context.Background(), sess, nil)
		if err == nil || !strings.Contains(err.Error(), "shell:") {
			t.Fatalf("err = %v", err)
		}
	})
}

func TestStartAndCheckWithMockDaemon(t *testing.T) {
	t.Run("rejects non-linux track", func(t *testing.T) {
		d := newMockDaemon(t)
		rt := d.newRuntime(t, Options{})
		spec := &scenario.Spec{ID: "k8s/t/x", Track: scenario.TrackK8s}
		err := rt.Start(context.Background(), spec, &session.Session{ID: "s-1"})
		if err == nil || !strings.Contains(err.Error(), "cannot run k8s scenarios") {
			t.Fatalf("err = %v", err)
		}
	})

	t.Run("happy path with warnings and check", func(t *testing.T) {
		d := newMockDaemon(t)
		d.containerCreateWarns = []string{"memory swap ignored"}
		d.execStdout = "ok\n"
		var out bytes.Buffer
		rt := d.newRuntime(t, Options{Out: &out})
		spec := makeTestScenario(t, nil)
		sess := &session.Session{ID: "s-ok", StartedAt: time.Now()}

		if err := rt.Start(context.Background(), spec, sess); err != nil {
			t.Fatalf("Start: %v", err)
		}
		if sess.Runtime[keyContainerID] != d.containerCreateID {
			t.Errorf("container_id = %q", sess.Runtime[keyContainerID])
		}
		if sess.Runtime[keyImage] == "" {
			t.Error("image not recorded on session")
		}
		if !strings.Contains(out.String(), "docker: memory swap ignored") {
			t.Errorf("warning not logged: %q", out.String())
		}
		if sess.Runtime[keyExecUser] != "" {
			t.Errorf("exec_user should be empty for non-root, got %q", sess.Runtime[keyExecUser])
		}

		// Verify Check delegates cleanly through RunCheck.
		res, err := rt.Check(context.Background(), spec, sess, runtime.CheckOptions{})
		if err != nil {
			t.Fatalf("Check: %v", err)
		}
		if !res.Passed || res.Output != "ok" {
			t.Errorf("Check = %+v", res)
		}
	})

	t.Run("root privilege sets exec_user to 0", func(t *testing.T) {
		d := newMockDaemon(t)
		d.imageInspectFn = func(string) (int, any) {
			return http.StatusOK, map[string]any{"Id": "sha256:root", "Config": map[string]any{"User": "root"}}
		}
		rt := d.newRuntime(t, Options{})
		spec := makeTestScenario(t, []string{"root"})
		sess := &session.Session{ID: "s-root"}

		if err := rt.Start(context.Background(), spec, sess); err != nil {
			t.Fatalf("Start(root): %v", err)
		}
		if sess.Runtime[keyExecUser] != "0" {
			t.Errorf("exec_user = %q, want 0", sess.Runtime[keyExecUser])
		}
	})

	t.Run("refuses root image without root privilege", func(t *testing.T) {
		d := newMockDaemon(t)
		d.imageInspectFn = func(string) (int, any) {
			return http.StatusOK, map[string]any{"Id": "sha256:root", "Config": map[string]any{"User": ""}}
		}
		rt := d.newRuntime(t, Options{})
		spec := makeTestScenario(t, nil)
		sess := &session.Session{ID: "s-noroot"}

		err := rt.Start(context.Background(), spec, sess)
		if err == nil || !strings.Contains(err.Error(), "non-root") {
			t.Fatalf("err = %v, want non-root refusal", err)
		}
	})

	t.Run("create failure returns error", func(t *testing.T) {
		d := newMockDaemon(t)
		d.containerCreateStatus = http.StatusInternalServerError
		rt := d.newRuntime(t, Options{})
		spec := makeTestScenario(t, nil)

		err := rt.Start(context.Background(), spec, &session.Session{ID: "s-create-fail"})
		if err == nil || !strings.Contains(err.Error(), "create container") {
			t.Fatalf("err = %v", err)
		}
	})

	t.Run("start failure tears down container", func(t *testing.T) {
		d := newMockDaemon(t)
		d.containerStartStatus = http.StatusInternalServerError
		rt := d.newRuntime(t, Options{})
		spec := makeTestScenario(t, nil)
		sess := &session.Session{ID: "s-start-fail"}

		err := rt.Start(context.Background(), spec, sess)
		if err == nil || !strings.Contains(err.Error(), "start container") {
			t.Fatalf("err = %v", err)
		}
		if len(d.removeCalls) != 1 {
			t.Errorf("expected teardown remove call, got %v", d.removeCalls)
		}
	})

	t.Run("setup nonzero exit tears down container", func(t *testing.T) {
		d := newMockDaemon(t)
		d.execStderr = "setup broke\n"
		d.execInspectFn = func(string) (int, any) {
			return http.StatusOK, map[string]any{"Running": false, "ExitCode": 1}
		}
		rt := d.newRuntime(t, Options{})
		spec := makeTestScenario(t, nil)
		sess := &session.Session{ID: "s-setup-fail"}

		err := rt.Start(context.Background(), spec, sess)
		if err == nil || !strings.Contains(err.Error(), "setup.sh exited 1") || !strings.Contains(err.Error(), "setup broke") {
			t.Fatalf("err = %v", err)
		}
		if len(d.removeCalls) != 1 {
			t.Errorf("expected teardown remove call, got %v", d.removeCalls)
		}
	})

	t.Run("missing setup script tears down container", func(t *testing.T) {
		d := newMockDaemon(t)
		rt := d.newRuntime(t, Options{})
		spec := makeTestScenario(t, nil)
		if err := os.Remove(filepath.Join(spec.Dir, scenario.FileSetup)); err != nil {
			t.Fatal(err)
		}
		sess := &session.Session{ID: "s-no-setup"}

		if err := rt.Start(context.Background(), spec, sess); err == nil {
			t.Fatal("expected error when setup.sh is missing")
		}
		if len(d.removeCalls) != 1 {
			t.Errorf("expected teardown remove call, got %v", d.removeCalls)
		}
	})

	t.Run("build context error on missing dir", func(t *testing.T) {
		d := newMockDaemon(t)
		rt := d.newRuntime(t, Options{})
		spec := &scenario.Spec{ID: "linux/t/missing", Track: scenario.TrackLinux, Dir: filepath.Join(t.TempDir(), "nope")}

		if err := rt.Start(context.Background(), spec, &session.Session{ID: "s-nodir"}); err == nil {
			t.Fatal("expected error for missing scenario dir")
		}
	})
}
