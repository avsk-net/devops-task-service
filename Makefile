# Convenience wrappers. Everything here is also documented as plain commands in
# the README; the Makefile only saves typing. Tools run in containers so the
# only local prerequisite is Docker.
GO_IMAGE ?= golang:1.26.12-alpine
VERSION  ?= dev

.DEFAULT_GOAL := help
.PHONY: help test lint up down build monitoring-up alerts-test k8s-up k8s-down ansible-test k8s-validate k8s-demo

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

MON = -f docker-compose.yml -f docker-compose.monitoring.yml
PROM_IMAGE ?= prom/prometheus:v3.17.0

monitoring-up: ## Start the app plus Prometheus, Grafana, Loki, Alloy, node-exporter, cAdvisor (needs .env)
	docker compose $(MON) up -d --build

alerts-test: ## Validate Prometheus config/rules and run the alert unit tests
	docker run --rm --entrypoint promtool -v "$(CURDIR)/observability/prometheus:/etc/prometheus:ro" $(PROM_IMAGE) check config /etc/prometheus/prometheus.yml
	docker run --rm --entrypoint promtool -v "$(CURDIR)/observability/prometheus:/etc/prometheus:ro" $(PROM_IMAGE) test rules /etc/prometheus/tests/app.test.yml /etc/prometheus/tests/host.test.yml /etc/prometheus/tests/containers.test.yml

k8s-up: ## Create the kind cluster, install Traefik + metrics-server, deploy the app (about 4 min)
	k8s/scripts/kind-up.sh

ansible-test: ## Lint and converge the Ansible roles in throw-away containers (needs Docker)
	ansible/tests/run-tests.sh

k8s-validate: ## Render, schema-check and lint the manifests; check the live cluster
	k8s/scripts/validate.sh

k8s-demo: ## Zero-downtime rolling update + rollback with request accounting
	k8s/scripts/demo-rollout.sh

k8s-down: ## Delete the kind cluster
	k8s/scripts/kind-down.sh

down: ## Stop everything (app + monitoring) and remove containers
	docker compose $(MON) down
