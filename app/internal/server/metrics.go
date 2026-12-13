package server

import (
	"net/http"
	"strconv"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// metrics groups the Prometheus collectors. A dedicated registry (instead of
// the global default) keeps tests isolated and the exposed series explicit.
type metrics struct {
	reg      *prometheus.Registry
	requests *prometheus.CounterVec
	errors   *prometheus.CounterVec
	latency  *prometheus.HistogramVec
	inflight prometheus.Gauge
}

func newMetrics(version, env string) *metrics {
	m := &metrics{
		reg: prometheus.NewRegistry(),
		requests: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "http_requests_total",
			Help: "Total HTTP requests by method, route and status code.",
		}, []string{"method", "route", "status"}),
		errors: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "http_request_errors_total",
			Help: "Total HTTP requests that ended with a 5xx status, by route.",
		}, []string{"method", "route"}),
		latency: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name: "http_request_duration_seconds",
			Help: "HTTP request latency in seconds.",
			// Tuned for a service whose normal latency is sub-millisecond to
			// single-digit ms (the first buckets keep p50/p95 meaningful).
			Buckets: []float64{.0001, .00025, .0005, .001, .0025, .005, .01, .025, .05, .1, .25, .5, 1, 2.5},
		}, []string{"method", "route"}),
		inflight: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "http_requests_in_flight",
			Help: "Requests currently being served.",
		}),
	}
	info := prometheus.NewGauge(prometheus.GaugeOpts{
		Name:        "app_info",
		Help:        "Build information; value is always 1.",
		ConstLabels: prometheus.Labels{"version": version, "environment": env},
	})
	info.Set(1)
	m.reg.MustRegister(m.requests, m.errors, m.latency, m.inflight, info,
		collectors.NewGoCollector(), collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}))
	return m
}

func (m *metrics) handler() http.Handler {
	return promhttp.HandlerFor(m.reg, promhttp.HandlerOpts{})
}

// statusRecorder captures the status code written by a handler.
type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (s *statusRecorder) WriteHeader(code int) {
	s.status = code
	s.ResponseWriter.WriteHeader(code)
}

// route maps a request to a bounded set of label values. Using the raw URL
// path would let a scanner create unbounded time series (cardinality bomb).
func route(r *http.Request) string {
	switch r.URL.Path {
	case "/", "/health", "/metrics", "/debug/error":
		return r.URL.Path
	default:
		return "other"
	}
}

// methodLabel keeps the method label bounded: a client can send any token as
// the HTTP method, and every new value would otherwise create new series.
func methodLabel(method string) string {
	switch method {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut,
		http.MethodPatch, http.MethodDelete, http.MethodOptions:
		return method
	default:
		return "OTHER"
	}
}

func (m *metrics) observe(method, rt string, status int, d time.Duration) {
	method = methodLabel(method)
	m.requests.WithLabelValues(method, rt, strconv.Itoa(status)).Inc()
	m.latency.WithLabelValues(method, rt).Observe(d.Seconds())
	if status >= 500 {
		m.errors.WithLabelValues(method, rt).Inc()
	}
}
