package server

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func newTestServer(t *testing.T, fault bool) (http.Handler, *bytes.Buffer) {
	t.Helper()
	var buf bytes.Buffer
	h := New(Options{
		Version: "9.9.9", Environment: "test", FaultInjection: fault,
		Logger: slog.New(slog.NewJSONHandler(&buf, nil)),
	})
	return h, &buf
}

func do(h http.Handler, method, path string) *httptest.ResponseRecorder {
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequestWithContext(context.Background(), method, path, nil))
	return rec
}

func TestRoot(t *testing.T) {
	h, _ := newTestServer(t, false)
	rec := do(h, http.MethodGet, "/")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	var got map[string]string
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"message": "Hello from DevOps Task!", "status": "running", "version": "9.9.9"}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %q, want %q", k, got[k], v)
		}
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("content-type = %q", ct)
	}
}

func TestHealth(t *testing.T) {
	h, _ := newTestServer(t, false)
	if rec := do(h, http.MethodGet, "/health"); rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
}

func TestNotFoundAndMethodNotAllowed(t *testing.T) {
	h, _ := newTestServer(t, false)
	if rec := do(h, http.MethodGet, "/nope"); rec.Code != http.StatusNotFound {
		t.Errorf("GET /nope = %d", rec.Code)
	}
	if rec := do(h, http.MethodPost, "/health"); rec.Code != http.StatusMethodNotAllowed {
		t.Errorf("POST /health = %d", rec.Code)
	}
}

func TestFaultInjectionDisabledByDefault(t *testing.T) {
	h, _ := newTestServer(t, false)
	if rec := do(h, http.MethodGet, "/debug/error"); rec.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404 when disabled", rec.Code)
	}
}

func TestMetrics(t *testing.T) {
	h, _ := newTestServer(t, true)
	do(h, http.MethodGet, "/")
	do(h, http.MethodGet, "/debug/error")
	do(h, http.MethodGet, "/some/random/scanner/path")

	rec := do(h, http.MethodGet, "/metrics")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	body, _ := io.ReadAll(rec.Body)
	text := string(body)
	for _, want := range []string{
		`http_requests_total{method="GET",route="/",status="200"} 1`,
		`http_requests_total{method="GET",route="/debug/error",status="500"} 1`,
		`http_request_errors_total{method="GET",route="/debug/error"} 1`,
		`http_request_duration_seconds_bucket{method="GET",route="/",le="0.005"}`,
		`http_request_duration_seconds_count{method="GET",route="/"} 1`,
		`app_info{environment="test",version="9.9.9"} 1`,
		// Unknown paths must collapse into one label value (bounded cardinality).
		`route="other",status="404"} 1`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("metrics missing %q", want)
		}
	}
	if strings.Contains(text, "scanner") {
		t.Error("raw request path leaked into metric labels")
	}
}

func TestStructuredLogs(t *testing.T) {
	h, buf := newTestServer(t, true)
	do(h, http.MethodGet, "/")
	do(h, http.MethodGet, "/health")
	do(h, http.MethodGet, "/debug/error")

	lines := strings.Split(strings.TrimSpace(buf.String()), "\n")
	if len(lines) != 2 { // /health is intentionally not logged
		t.Fatalf("got %d log lines, want 2: %q", len(lines), lines)
	}
	var first, second map[string]any
	if err := json.Unmarshal([]byte(lines[0]), &first); err != nil {
		t.Fatalf("log line is not JSON: %v", err)
	}
	_ = json.Unmarshal([]byte(lines[1]), &second)
	if first["level"] != "INFO" || first["path"] != "/" || first["status"] != float64(200) {
		t.Errorf("unexpected log: %v", first)
	}
	if second["level"] != "ERROR" || second["path"] != "/debug/error" {
		t.Errorf("unexpected log: %v", second)
	}
}

// A client can send any token as the HTTP method; the metric label must stay
// bounded or each new value would create new time series.
func TestMetricsMethodLabelIsBounded(t *testing.T) {
	h, _ := newTestServer(t, false)
	for _, m := range []string{"FOO1", "FOO2", "BREW"} {
		do(h, m, "/")
	}
	do(h, http.MethodGet, "/")

	rec := do(h, http.MethodGet, "/metrics")
	body, _ := io.ReadAll(rec.Body)
	text := string(body)
	if strings.Contains(text, "FOO1") || strings.Contains(text, "BREW") {
		t.Error("raw request method leaked into metric labels")
	}
	if !strings.Contains(text, `http_requests_total{method="OTHER",route="/",status="405"} 3`) {
		t.Error("unknown methods did not collapse into method=\"OTHER\"")
	}
}
