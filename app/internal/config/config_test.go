package config

import (
	"log/slog"
	"testing"
	"time"
)

func env(m map[string]string) func(string) string { return func(k string) string { return m[k] } }

func TestLoadDefaults(t *testing.T) {
	c, err := load(env(nil))
	if err != nil {
		t.Fatal(err)
	}
	if c.Port != "8080" || c.Environment != "local" || c.LogLevel != slog.LevelInfo ||
		c.ShutdownTimeout != 10*time.Second || c.FaultInjection {
		t.Fatalf("unexpected defaults: %+v", c)
	}
}

func TestLoadOverrides(t *testing.T) {
	c, err := load(env(map[string]string{
		"PORT": "9000", "APP_ENV": "staging", "LOG_LEVEL": "DEBUG",
		"SHUTDOWN_TIMEOUT": "3s", "ENABLE_FAULT_INJECTION": "true",
	}))
	if err != nil {
		t.Fatal(err)
	}
	if c.Port != "9000" || c.Environment != "staging" || c.LogLevel != slog.LevelDebug ||
		c.ShutdownTimeout != 3*time.Second || !c.FaultInjection {
		t.Fatalf("unexpected config: %+v", c)
	}
}

func TestLoadInvalid(t *testing.T) {
	for name, m := range map[string]map[string]string{
		"port text":    {"PORT": "abc"},
		"port range":   {"PORT": "70000"},
		"log level":    {"LOG_LEVEL": "loud"},
		"timeout":      {"SHUTDOWN_TIMEOUT": "soon"},
		"timeout zero": {"SHUTDOWN_TIMEOUT": "0s"},
		"fault flag":   {"ENABLE_FAULT_INJECTION": "maybe"},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := load(env(m)); err == nil {
				t.Fatalf("expected error for %v", m)
			}
		})
	}
}
