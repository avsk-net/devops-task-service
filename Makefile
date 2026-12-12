# Convenience wrappers. Everything here is also documented as plain commands in
# the README; the Makefile only saves typing. Tools run in containers so the
# only local prerequisite is Docker.
GO_IMAGE ?= golang:1.26.12-alpine
VERSION  ?= dev

.DEFAULT_GOAL := help
.PHONY: help test lint up down build

help: ## Show this help
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-12s %s\n", $$1, $$2}'

test: ## Run unit tests with coverage (in a Go container)
	docker run --rm -v "$(CURDIR)/app":/src -w /src -e CGO_ENABLED=0 $(GO_IMAGE) \
		go test -cover ./...

lint: ## Lint Dockerfile
	docker run --rm -i hadolint/hadolint < Dockerfile

build: ## Build the image locally
	docker build --build-arg VERSION=$(VERSION) -t devops-task-service:local .

up: ## Start the app on http://localhost:8080
	docker compose up -d --build

down: ## Stop everything (app + monitoring) and remove containers
	docker compose -f docker-compose.yml -f docker-compose.monitoring.yml down
