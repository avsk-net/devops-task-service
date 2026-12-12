// Command app is a small HTTP service used to demonstrate a production-grade
// build, ship, deploy and monitor pipeline.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/avsk-net/devops-task-service/internal/config"
	"github.com/avsk-net/devops-task-service/internal/server"
)

// version is injected at build time: -ldflags "-X main.version=1.2.3".
var version = "dev"

func main() { os.Exit(realMain()) }

// realMain exists so that deferred cleanup runs before the process exits.
func realMain() int {
	// `app healthcheck` lets the container HEALTHCHECK work in a distroless
	// image that has no shell, curl or wget.
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		return healthcheck(os.Getenv("PORT"))
	}

	// SIGTERM is what Docker, systemd and Kubernetes send on stop/rollout.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	cfg, err := config.Load()
	if err == nil {
		err = run(ctx, cfg, os.Stdout)
	}
	if err != nil {
		slog.New(slog.NewJSONHandler(os.Stdout, nil)).Error("fatal", "error", err)
		return 1
	}
	return 0
}

// run serves HTTP until ctx is cancelled, then drains in-flight requests.
// Taking ctx and an io.Writer (instead of reading signals and os.Stdout
// directly) is what makes the shutdown path unit-testable.
func run(ctx context.Context, cfg config.Config, out io.Writer) error {
	log := slog.New(slog.NewJSONHandler(out, &slog.HandlerOptions{Level: cfg.LogLevel})).
		With("service", "app", "env", cfg.Environment, "version", version)

	srv := &http.Server{
		Addr: ":" + cfg.Port,
		Handler: server.New(server.Options{
			Version:        version,
			Environment:    cfg.Environment,
			FaultInjection: cfg.FaultInjection,
			Logger:         log,
		}),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      15 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	errCh := make(chan error, 1)
	go func() {
		log.Info("server starting", "addr", srv.Addr, "fault_injection", cfg.FaultInjection)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
	}()

	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
	}

	log.Info("shutdown signal received, draining connections", "timeout", cfg.ShutdownTimeout.String())
	shutdownCtx, cancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("graceful shutdown failed: %w", err)
	}
	log.Info("shutdown complete")
	return nil
}

func healthcheck(port string) int {
	if port == "" {
		port = "8080"
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet,
		"http://"+net.JoinHostPort("127.0.0.1", port)+"/health", nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, "healthcheck:", err)
		return 1
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		fmt.Fprintln(os.Stderr, "healthcheck:", err)
		return 1
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		fmt.Fprintln(os.Stderr, "healthcheck: unexpected status", resp.StatusCode)
		return 1
	}
	return 0
}
