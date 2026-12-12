// Package server wires the HTTP handlers, metrics and structured logging.
package server

import (
	"encoding/json"
	"log/slog"
	"net/http"
	"time"
)

// Options configures the HTTP handler.
type Options struct {
	Version        string
	Environment    string
	FaultInjection bool
	Logger         *slog.Logger
}

// New returns the fully instrumented HTTP handler.
func New(o Options) http.Handler {
	m := newMetrics(o.Version, o.Environment)

	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{
			"message": "Hello from DevOps Task!",
			"status":  "running",
			"version": o.Version,
		})
	})
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})
	mux.Handle("GET /metrics", m.handler())
	if o.FaultInjection {
		mux.HandleFunc("GET /debug/error", func(w http.ResponseWriter, _ *http.Request) {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "injected failure"})
		})
	}
	// Fallback for everything the method-specific routes above did not match:
	// a known path with the wrong method is a 405, anything else a 404. Both
	// return JSON so that error bodies are consistent.
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if route(r) != "other" && (route(r) != "/debug/error" || o.FaultInjection) {
			w.Header().Set("Allow", http.MethodGet)
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
			return
		}
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "not found"})
	})

	return instrument(m, o.Logger, mux)
}

func instrument(m *metrics, log *slog.Logger, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		m.inflight.Inc()
		defer m.inflight.Dec()

		next.ServeHTTP(rec, r)

		rt, d := route(r), time.Since(start)
		m.observe(r.Method, rt, rec.status, d)

		// Scrapes and probes are measured but not logged per request: at one
		// probe every few seconds per pod they would drown real traffic.
		if rt == "/metrics" || rt == "/health" {
			return
		}
		lvl := slog.LevelInfo
		switch {
		case rec.status >= 500:
			lvl = slog.LevelError
		case rec.status >= 400:
			lvl = slog.LevelWarn
		}
		log.LogAttrs(r.Context(), lvl, "request",
			slog.String("method", r.Method),
			slog.String("path", r.URL.Path),
			slog.Int("status", rec.status),
			slog.Float64("duration_ms", float64(d.Microseconds())/1000),
			slog.String("remote", r.RemoteAddr),
		)
	})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
