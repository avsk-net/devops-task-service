package main

import (
	"bytes"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/avsk-net/devops-task-service/internal/config"
)

// lockedBuffer lets the test read logs while the server goroutine writes them.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

func freePort(t *testing.T) string {
	t.Helper()
	l, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = l.Close() }()
	_, port, _ := net.SplitHostPort(l.Addr().String())
	return port
}

func get(t *testing.T, url string) (int, error) {
	t.Helper()
	req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer func() { _ = resp.Body.Close() }()
	return resp.StatusCode, nil
}

func TestRunServesThenShutsDownGracefully(t *testing.T) {
	port := freePort(t)
	out := &lockedBuffer{}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	done := make(chan error, 1)
	go func() { done <- run(ctx, config.Config{Port: port, ShutdownTimeout: 2 * time.Second}, out) }()

	// Wait until the server answers.
	deadline := time.Now().Add(3 * time.Second)
	for {
		if code, err := get(t, "http://127.0.0.1:"+port+"/health"); err == nil && code == http.StatusOK {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("server did not become healthy")
		}
		time.Sleep(20 * time.Millisecond)
	}

	cancel() // equivalent to receiving SIGTERM
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("run returned %v, want nil after graceful shutdown", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("run did not return after shutdown signal")
	}
	for _, want := range []string{"server starting", "draining connections", "shutdown complete"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("logs missing %q:\n%s", want, out.String())
		}
	}
}

func TestRunFailsWhenPortIsTaken(t *testing.T) {
	// Hold a wildcard listener so that run() cannot bind the same port.
	l, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", ":0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = l.Close() }()
	_, port, _ := net.SplitHostPort(l.Addr().String())

	err = run(context.Background(), config.Config{Port: port, ShutdownTimeout: time.Second}, &lockedBuffer{})
	if err == nil {
		t.Fatal("expected an error when the port is already in use")
	}
}

func TestHealthcheck(t *testing.T) {
	status := http.StatusOK
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/health" {
			t.Errorf("probed %q, want /health", r.URL.Path)
		}
		w.WriteHeader(status)
	}))
	u, _ := url.Parse(srv.URL)

	if code := healthcheck(u.Port()); code != 0 {
		t.Errorf("healthy server: exit %d, want 0", code)
	}
	status = http.StatusServiceUnavailable
	if code := healthcheck(u.Port()); code != 1 {
		t.Errorf("unhealthy server: exit %d, want 1", code)
	}
	srv.Close()
	if code := healthcheck(u.Port()); code != 1 {
		t.Errorf("unreachable server: exit %d, want 1", code)
	}
}
