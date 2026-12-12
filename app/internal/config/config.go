// Package config loads all runtime configuration from environment variables.
package config

import (
	"fmt"
	"log/slog"
	"os"
	"strconv"
	"strings"
	"time"
)

// Config holds the runtime configuration of the service.
type Config struct {
	Port            string
	LogLevel        slog.Level
	Environment     string
	ShutdownTimeout time.Duration
	// FaultInjection enables GET /debug/error, used to demo alerting and
	// log-based investigation. It must stay disabled in production.
	FaultInjection bool
}

// Load reads configuration from the process environment.
func Load() (Config, error) { return load(os.Getenv) }

func load(get func(string) string) (Config, error) {
	c := Config{
		Port:            or(get("PORT"), "8080"),
		Environment:     or(get("APP_ENV"), "local"),
		ShutdownTimeout: 10 * time.Second,
	}

	if p, err := strconv.Atoi(c.Port); err != nil || p < 1 || p > 65535 {
		return Config{}, fmt.Errorf("invalid PORT %q: must be 1-65535", c.Port)
	}

	if err := c.LogLevel.UnmarshalText([]byte(strings.ToLower(or(get("LOG_LEVEL"), "info")))); err != nil {
		return Config{}, fmt.Errorf("invalid LOG_LEVEL %q: %w", get("LOG_LEVEL"), err)
	}

	if v := get("SHUTDOWN_TIMEOUT"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d <= 0 {
			return Config{}, fmt.Errorf("invalid SHUTDOWN_TIMEOUT %q: want a positive duration like 10s", v)
		}
		c.ShutdownTimeout = d
	}

	if v := get("ENABLE_FAULT_INJECTION"); v != "" {
		b, err := strconv.ParseBool(v)
		if err != nil {
			return Config{}, fmt.Errorf("invalid ENABLE_FAULT_INJECTION %q: %w", v, err)
		}
		c.FaultInjection = b
	}
	return c, nil
}

func or(v, def string) string {
	if v == "" {
		return def
	}
	return v
}
