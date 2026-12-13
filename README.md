# DevOps task: build, ship, deploy and monitor a small web service

A small Go web service taken from source to a production-style, observable and
securely deployed state: container image, CI/CD with security gates, AWS
infrastructure as code, a Kubernetes deployment, a metrics + logs + alerting
stack, and an operations script. Every claim below links to the file or the
captured output that proves it.

> **Honesty note on scope.** I did not have an AWS account while building
> this. Everything that does not need one was built **and run for real**.
> Everything AWS-related is written, linted, scanned and applied against an AWS
> *emulator*, but not against real AWS yet. The status table says exactly which
> is which, and the evidence folder labels emulator output as such.

## Status at a glance

| Area | State | Proof |
|---|---|---|
| App, tests, Dockerfile, compose | done, run | [`app/`](app), image 4.7 MB compressed |
| CI on pull requests (lint, test, coverage, hadolint, shellcheck, Trivy gate) | done, green | [`docs/ci-cd.md`](docs/ci-cd.md), [evidence](docs/evidence/ci) |
| Release pipeline on `main` (multi-arch, tags, GHCR push, SBOM, Cosign, Trivy) | done, ran on `main` | [run](https://github.com/avsk-net/devops-task-service/actions/runs/48936360554) (later runs on `main` are green too), [Cosign verify](docs/evidence/ci/cosign-verify.txt) |
| Deploy to EC2 over SSM with smoke test and auto-rollback | written; deploy/rollback logic **tested locally** | [local test](docs/evidence/ec2-deploy/local-deploy-rollback-test.txt) |
| Terraform (bootstrap + staging/production) | written, scanned, **applied to an emulator** | [emulator run](docs/evidence/terraform/emulator-apply-test.txt) |
| Real `terraform apply`, ECR push, EC2 deploy, CloudWatch logs | **pending an AWS account** | see [Running it on AWS](#8-running-it-on-aws) |
| Kubernetes (kind): rolling update, rollback, HPA | done, run | [evidence](docs/evidence/kubernetes) |
| Observability: Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor (+ Alertmanager) | done, run | [screenshots](docs/evidence/dashboards), [evidence](docs/evidence/observability) |
| Ansible host hardening + health-check roles (bonus) | done, linted, **converged in Debian and Amazon Linux containers** (systemd path and SSM connection untested) | [evidence](docs/evidence/ansible) |
| `system_health.sh` | done, 106 tests | [evidence](docs/evidence/health-script) |

## Repository map

```
app/                  Go service (cmd, config, server, tests)
Dockerfile            multi-stage, distroless, non-root
docker-compose.yml    the app (health check, restart policy, limits)
docker-compose.monitoring.yml   Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor, Alertmanager
observability/        configs, alert rules + unit tests, dashboards (JSON), screenshot tooling
.github/workflows/    pr.yml, release.yml, deploy.yml (reusable), promote.yml
deploy/ec2/           deploy-app.sh (runs on the host) + local test
terraform/            bootstrap/ (state, ECR, OIDC role) and the per-environment stack
k8s/                  Kustomize base + staging/production overlays, kind setup, demo scripts
scripts/              system_health.sh, systemd units, cron entry, tests
ansible/              host hardening + health-check roles (bonus), container-tested
docs/                 ci-cd.md and evidence/ (real outputs and screenshots)
```

## 1. Run it locally

**Prerequisites:** Docker with Compose v2. Nothing else; every tool (Go, linters,
scanners) runs in a container. `make help` lists the shortcuts.

### The app

```bash
git clone https://github.com/avsk-net/devops-task-service && cd devops-task-service
docker compose up -d --build            # http://localhost:8080
curl -s localhost:8080/                 # {"message":"Hello from DevOps Task!","status":"running","version":"dev"}
curl -s localhost:8080/health           # {"status":"ok"}
curl -s localhost:8080/metrics | head   # Prometheus format
APP_PORT=18080 docker compose up -d     # if 8080 is already taken on your machine
```

Configuration is environment variables only (`PORT`, `LOG_LEVEL`, `APP_ENV`,
`SHUTDOWN_TIMEOUT`); logs are JSON on stdout; SIGTERM drains in-flight requests.

**Image:** distroless/static, runs as uid 65532. **Final size: 19.8 MB on disk
(`docker images`), 4.7 MB compressed (amd64; 4.3 MB arm64)** as pushed to the
registry. The image is public and multi-arch: `docker run -p 8080:8080
ghcr.io/avsk-net/devops-task-service:<tag>` works without logging in.

### The observability stack

```bash
cp .env.example .env && $EDITOR .env    # set GRAFANA_ADMIN_PASSWORD (no default exists)
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d
# Grafana: http://127.0.0.1:3000  (user: admin, password: the one you set)
```

Open **Dashboards**: *Application - Overview*, *Host - Overview*,
*Containers - Overview*. To create traffic and an error spike:
`ENABLE_FAULT_INJECTION=true` on the app, then
`observability/scripts/generate-traffic.sh`. Only Grafana is published (to
`127.0.0.1`); everything else talks over an internal Docker network. Details,
retention, label strategy and the mounts granted to cAdvisor/Node Exporter are
in [`observability/README.md`](observability/README.md).

| Application | Host | Containers |
|---|---|---|
| ![Application](docs/evidence/dashboards/application.png) | ![Host](docs/evidence/dashboards/host.png) | ![Containers](docs/evidence/dashboards/containers.png) |

**Walkthrough: "an error spike appears on the Application dashboard; how do you
find the cause using these tools?"**

1. The *Error rate (5xx)* stat and the alert `HighErrorRate` (Alertmanager ->
   Discord) tell you *that* it happened and *since when*. Note the time window.
2. On the same dashboard the **Request rate by status** panel shows which status
   codes grew; the **latency** panel shows whether requests also got slow.
3. Scroll to **Investigate**: the Loki logs panel sits next to the error-rate
   panel and shares the time range. Set the `level` variable to `error`; every
   line carries `method`, `path`, `status`, `duration_ms`. A wall of
   `GET /debug/error status=500` says *which endpoint*.
4. Pivot in Loki Explore with a query instead of eyeballing:
   `{service="app", level="error"} | path="/debug/error"` (path is structured
   metadata, so no `| json` needed); `sum by (path) (count_over_time(...))` shows
   whether it is one route or all.
5. Rule out resources: the **Containers** dashboard shows memory vs limit and
   CPU for that container at the same time (an OOM-kill or a throttled CPU would
   show here), and **Host** shows whether the machine itself was starved.
6. Conclude: one route + only 5xx + normal memory/CPU = a code/dependency bug in
   that route; all routes + memory at the limit = capacity; errors only after a
   deploy = roll back (see below).

![Error spike with logs next to the metrics](docs/evidence/dashboards/application-logs-correlation.png)

### Tests, health script, Terraform, Kubernetes

```bash
make test                               # Go unit tests + coverage (85%; CI gate is 80%)
make lint                               # hadolint on the Dockerfile
make alerts-test                        # promtool: validate and unit-test the alert rules

scripts/system_health.sh --help         # see scripts/README.md for flags and exit codes
scripts/tests/test_system_health.sh     # 106 checks
deploy/ec2/test-deploy.sh               # deploy + failed deploy + automatic rollback, local registry

terraform/tests/moto/run.sh             # real apply of both environments to an AWS emulator
ansible/tests/run-tests.sh              # ansible-lint + converge on Debian and Amazon Linux, idempotency check
k8s/scripts/kind-up.sh                  # kind cluster + Traefik + metrics-server + app (about 4 min)
k8s/scripts/demo-rollout.sh             # zero-downtime update + rollback under load
```

Terraform on real AWS is in [`terraform/README.md`](terraform/README.md) and
[Running it on AWS](#8-running-it-on-aws); Kubernetes in [`k8s/README.md`](k8s/README.md).

## 2. Architecture

### Delivery pipeline

```mermaid
flowchart LR
  dev[Developer] -->|pull request| pr[pr.yml<br/>lint, test + coverage gate,<br/>hadolint, shellcheck,<br/>Terraform + k8s + observability checks,<br/>build + Trivy CRITICAL gate]
  pr -->|merge to main| rel[release.yml<br/>multi-arch build, tags semver-sha7 + sha7,<br/>SBOM + provenance, Cosign, Trivy on digest]
  rel --> ghcr[(GHCR<br/>public)]
  rel --> ecr[(ECR<br/>immutable tags)]
  rel -->|OIDC, no keys| stg[deploy.yml: staging]
  stg -->|SSM Run Command| ec2s[EC2 staging<br/>deploy-app: pull, replace,<br/>smoke test, rollback]
  stg --> smoke[external smoke test<br/>health + served version]
  prom[promote.yml<br/>manual, approval] -->|same image| ec2p[EC2 production]
  ec2s -->|awslogs| cw[(CloudWatch Logs<br/>retention set)]
  ec2p -->|awslogs| cw
```

### Kubernetes flow (local kind; EKS notes in [`k8s/README.md`](k8s/README.md))

```mermaid
flowchart LR
  user[client] --> ing[Traefik Ingress<br/>app.localtest.me]
  ing --> svc[Service]
  svc --> p1[Pod 1]
  svc --> p2[Pod 2..N]
  hpa[HPA<br/>CPU 70% of request] -.scales.-> dep[Deployment<br/>maxSurge 1, maxUnavailable 0]
  dep --> p1
  dep --> p2
  cm[ConfigMap] --> p1
  sec[Secret<br/>created out of band] --> p1
```

### Observability

```mermaid
flowchart LR
  app[app :8080] -->|/metrics| prom[Prometheus<br/>15d / 2GB]
  ne[Node Exporter<br/>host metrics] --> prom
  cad[cAdvisor<br/>container metrics] --> prom
  prom -->|rules| am[Alertmanager] -->|webhook secret file| dis[Discord]
  app -.JSON stdout.-> docker[(Docker logs)]
  docker -->|service discovery via socket proxy| alloy[Grafana Alloy<br/>parse JSON, labels]
  alloy --> loki[Loki<br/>7d retention]
  prom --> graf[Grafana<br/>provisioned datasources + dashboards]
  loki --> graf
  am --> graf
  graf -->|only published port, 127.0.0.1| you[you]
```

## 3. Design decisions

| Decision | Choice | Why, and the trade-off |
|---|---|---|
| Language | Go | Single static binary: tiny image, instant start, trivial graceful shutdown, no runtime to patch. Trade-off: fewer batteries than a framework; irrelevant for three endpoints. |
| Base image | **distroless/static (nonroot)**, not Alpine | No shell, no package manager, no libc to patch: Trivy reports 0 findings and there is almost nothing for an attacker to use. Trade-off: no `sh`/`curl` to debug with, so the binary has a `healthcheck` subcommand for `HEALTHCHECK`, and debugging uses `kubectl debug`/an ephemeral container. Alpine would be ~7 MB, easier to poke at, but musl and apk are extra surface. |
| Image pinning | tag **and** digest, Dependabot bumps them | Reproducible builds; a moved tag cannot change what we ship. |
| Build | cross-compile on the build platform (`--platform=$BUILDPLATFORM`) | arm64 image without QEMU: fast and no emulation bugs. |
| Compute target | **EC2 + Docker**, deployed over SSM | The brief asks for EC2. Simplest thing that is honest: one host per environment, no inbound management port, no SSH keys. ECS/Fargate would remove host patching and give rolling deploys for free; EKS only pays off with many services (the control plane alone is $73/month, see cost). I use Kubernetes locally to show the skills, not because this service needs it. |
| Tagging | `<semver>-<sha7>` (deployed) and `<sha7>` (find by commit); no `latest` | `VERSION` is bumped in the PR; the sha makes every build unique and traceable. ECR tags are **immutable**, so a tag always means the same bytes. |
| Registries | GHCR (public) **and** ECR | ECR is what the instance profile pulls from (no stored credentials). GHCR lets a reviewer run the image without an AWS account. |
| Cloud auth | GitHub OIDC, role trusts `main` + the staging/production environments only | No access keys to leak or rotate; a pull request can never obtain credentials. |
| Terraform state | S3, versioned, KMS-encrypted, `use_lockfile` | Native S3 locking, so no DynamoDB table to run. Bootstrap stack uses local state on purpose (it creates the bucket). Trade-off: a lost bootstrap state file must be re-imported; it holds no secrets. |
| Staging vs production | one code base, `tfvars` + one state key per environment | The same code provisions both; production differs only by inputs (size, retention). One ECR repo, so the image promoted to production is byte-for-byte what ran in staging. |
| Secrets | none in the repo; workflows need none; K8s Secret created out of band; Discord URL in a file mounted as a Docker secret | See [Security](#5-security-considerations). |
| Log labels (Loki) | only `service`, `container`, `env`, `level` | Labels multiply streams, and streams are what Loki indexes: `path` or `status` as labels would create thousands. They are **structured metadata** instead, filterable without a label cost: `{service="app"} \| path="/x"`. `level` earns a label because it is the first filter anyone applies and has ~4 values. |
| Metric labels | `route` is a fixed allow-list, unknown paths collapse to `other` | A scanner hitting random URLs cannot blow up Prometheus cardinality. |
| Probes | one `/health` for startup, readiness and liveness, with different timings | Readiness (fast, 2x5s) removes a pod from traffic; liveness (slow, 3x10s) restarts only a pod that stays dead. The app has no dependencies, so a shallow check is correct; with a database I would add a separate `/ready`. |
| Ingress controller | Traefik, not ingress-nginx | `kubernetes/ingress-nginx` was archived in March 2026; Traefik is maintained and reads standard `Ingress` objects. |
| Compose layout | separate `docker-compose.monitoring.yml` | `docker compose up` stays minimal; monitoring is opt-in and merged with `-f`. |
| Docker socket for Alloy | via a read-only `docker-socket-proxy` allowing only list/inspect/logs | Direct socket access is root-equivalent. The residual risk is documented in [`observability/README.md`](observability/README.md). |

## 4. Deployment and rollback strategy

**How a release reaches production**

1. A PR must pass every gate in `pr.yml` (below) before merge. `VERSION` is bumped there.
2. Merge to `main` runs `release.yml`: build once for amd64+arm64, push, attach SBOM and provenance, sign the digest (Cosign, keyless), scan the *published* digest (fail on CRITICAL).
3. The same run deploys that tag to **staging** over SSM and smoke-tests it from the outside: `/health` must answer **and** `/` must report the version that was released.
4. **Production is a separate, approved promotion** (`promote.yml`, GitHub environment `production` with a required reviewer and `main` as the only deployment branch; `main` itself requires the 12 PR checks, no force pushes, and linear history; see [`docs/evidence/github/protection-and-environments.txt`](docs/evidence/github/protection-and-environments.txt)). The reviewer gate is configured but activates only once AWS deploy is enabled. Nothing is rebuilt; the exact staged image is promoted.

**Pipeline gates (every PR):** gofmt + golangci-lint; unit tests with `-race` and an 80% coverage gate; hadolint; shellcheck (all scripts); actionlint; script test suites; Terraform fmt/validate/IaC scan/emulator apply; Kubernetes schema + security lint; promtool and Alertmanager tests; image build, smoke test and a **Trivy gate that fails on CRITICAL** (shown failing on a deliberately vulnerable base image: [evidence](docs/evidence/ci/trivy-gate-failure.md)).

**Rollback, by layer**

| Where | How | Proven by |
|---|---|---|
| EC2, automatic | `deploy-app` replaces the container, polls `/health`; on failure it restarts the previous image and exits non-zero so CI marks the deploy failed. A second, external smoke test triggers `deploy-app rollback`. | [local test](docs/evidence/ec2-deploy/local-deploy-rollback-test.txt): a crash-looping release is rolled back, service stays on the old version |
| EC2, manual | re-run `promote.yml` with an older tag, or `deploy-app rollback` | same test |
| Kubernetes | `maxUnavailable: 0` keeps old pods serving while a bad rollout stalls; `kubectl rollout undo` | [rolling update](docs/evidence/kubernetes/rolling-update.txt) (1115 requests, all 200), [rollback](docs/evidence/kubernetes/rollback.txt), [bad image](docs/evidence/kubernetes/failed-rollout.txt) |
| Infrastructure | Terraform state is versioned in S3; revert the commit and apply | design |

Kubernetes rolling update, as run (full output in the evidence folder):

```text
$ kubectl set image deployment/devops-task-service app=devops-task-service:1.1.0
$ kubectl rollout status deployment/devops-task-service
... deployment "devops-task-service" successfully rolled out
total requests: 1115   HTTP 200: 1115   transport errors: 0
responses by version:  1.0.0: 625  1.1.0: 490   (mixed from t=8.1s to t=19.9s)
$ kubectl rollout undo deployment/devops-task-service   # 1112 requests, all 200
```

A single EC2 host restarts the container (a second or two of unavailability);
true zero-downtime on EC2 needs two hosts behind a load balancer, which is what
the Kubernetes and "improve" sections cover.

## 5. Security considerations

- **Secrets.** Nothing sensitive is in git. CI needs **no secrets** (OIDC + the built-in token; three repository *variables* are documented in [`docs/ci-cd.md`](docs/ci-cd.md)). Grafana's admin password comes from `.env` with no default (compose refuses to start without it). The Discord webhook URL is read from a file mounted as a Docker secret. The Kubernetes Secret is created from an env var by a script; the repo holds only `secret.example.yaml`. Production option: External Secrets Operator + AWS Secrets Manager.
- **Image scanning.** Trivy fails the PR on CRITICAL in the built image, fails the release on the *published digest*, and scans Terraform and Kubernetes manifests (HIGH/CRITICAL and all severities respectively). Every suppression has a written reason next to it. Dependabot keeps actions, base images and Go modules current.
- **Supply chain.** Actions pinned by commit SHA; tools run as digest-pinned containers; images signed with keyless Cosign and published with SBOM and provenance (verify command in `docs/ci-cd.md`).
- **IAM.** The instance role: SSM agent policy + pull from **one** ECR repository + write to **one** log group. The CI role: push to one repository and `SendCommand` only with the stock shell document on instances tagged for this project; it can be assumed only from `main` or the staging/production environments. No wildcard actions.
- **Network exposure.** Security group: inbound **TCP 80 only**, outbound **TCP 443 only**; no SSH (SSM instead); IMDSv2 required with hop limit 1. Locally only Grafana is published, bound to `127.0.0.1`; Prometheus, Loki, Alloy and the exporters sit on an `internal: true` network (Alertmanager alone also joins an egress network to reach Discord).
- **Runtime hardening.** Non-root, read-only root filesystem, all capabilities dropped, no-new-privileges, `RuntimeDefault` seccomp, resource limits, Pod Security Admission `restricted` in Kubernetes.
- **Known gaps (deliberate, listed so they are not discovered later).** The default VPC and a public IP are used for the EC2 host; egress is open on 443 (production uses VPC endpoints); S3 state access logging is off; CloudWatch logs and ECR use AWS-managed rather than customer-managed keys; Docker socket access for log discovery is proxied but still sensitive. Each suppression is annotated in the Terraform with the production alternative.

## 6. Cost estimate (AWS, Singapore `ap-southeast-1`, on-demand, 730 h/month)

Rates were read from the AWS public price lists on the build date; usage figures are my assumptions.

| Item | Basis | $/month |
|---|---|---|
| EC2 production, t3.small | 0.0264 $/h | 19.27 |
| EC2 staging, t3.micro | 0.0132 $/h | 9.64 |
| EBS gp3, 20 GB + 12 GB | 0.096 $/GB-mo | 3.07 |
| Public IPv4, 2 addresses | 0.005 $/h each | 7.30 |
| CloudWatch Logs | ~1.2 GB ingested (0.70 $/GB) + ~1 GB stored (0.03) | 0.87 |
| Data transfer out | ~20 GB at 0.12 $/GB, no free allowance counted | 2.40 |
| KMS key (state bucket) | 1 $/key-month | 1.00 |
| ECR (~0.2 GB), S3 state, SSM, GitHub Actions on a public repo | 0.10 $/GB-mo / negligible / free / free | ~0.05 |
| **Total, both environments** | | **~$43.6** |

Production alone is roughly **$30** (staging can be stopped when idle). For
scale: the same service on **EKS** would add a $73 control plane (0.10 $/h),
two t3.medium nodes (~$77) and an ALB (~$18 + LCU), i.e. **$170+/month** before
logs and NAT: the right trade for many services, wasteful for this one. The
first year on a new AWS account may be partly or fully covered by the Free Tier
or credits; set a budget alert before applying anything.

## 7. What I would improve with more time

- **Real AWS evidence and a second host.** Apply on a real account, capture the plan/apply/destroy and CloudWatch logs, and run two instances behind an ALB (or move to ECS/Fargate) for genuine zero-downtime deploys on AWS, with blue/green and CodeDeploy-style traffic shifting.
- **Network.** Private subnets, VPC endpoints for ECR/Logs/SSM, a WAF/CloudFront in front, TLS with ACM; remove the public IP.
- **Terraform in CI.** Plan on every PR through a read-only OIDC role, apply on merge with approval, drift detection on a schedule; split state per component.
- **Observability.** Distributed tracing (OpenTelemetry + Tempo), SLOs with burn-rate alerts instead of single-threshold alerts, log-based alerts from Loki, Alloy on the EC2 host shipping to a managed backend, long-term metrics storage, runbooks linked from every alert.
- **Supply chain.** Verify the Cosign signature in-cluster with an admission policy (Kyverno), pin and verify by digest end to end, generate and store SBOMs with vulnerability re-scans on a schedule.
- **Kubernetes.** NetworkPolicies, an External Secrets setup, Helm packaging with per-environment values, kube-prometheus-stack, Karpenter, multi-AZ spread proved on a multi-node cluster.
- **Application.** Real dependencies would justify a separate readiness endpoint, structured request IDs and trace propagation.
- **Known limitation: host network panel.** Node Exporter runs inside the internal Docker network, so the `node_network_*` series (and the network panel of the Host dashboard) show that container's interfaces, not the physical host NIC. Real NIC counters need `network_mode: host`, which would break the required internal-network isolation, so I kept isolation. Per-container traffic comes from cAdvisor (Containers dashboard). On the EC2 host, node_exporter would run as a host service instead.
- **Known limitation: scheduled health check.** `system-health.service` and `.timer` are checked with `systemd-analyze verify` in CI, and the script is tested in containers, but the timer firing on a real host is not demonstrated.
- **Known limitation: host logs.** Alloy collects container logs only (Docker discovery). Host logs, such as the systemd journal and the health script's own journal entries, are not shipped to Loki. The health script also writes a file log on the host, which is not shipped either. Next step: a `loki.source.journal` block with the host journal mounted read-only, which needs a distro-specific group for read access; I did not add it because it could not be validated here and widens the container's access.
- **Bonus items not done:** Helm chart, Tempo tracing and the kube-prometheus-stack on Kubernetes. I preferred finishing the core and the other bonuses properly.

## 8. Running it on AWS

Prerequisites: an AWS account (a budget alert first), the AWS CLI configured
through SSO or environment variables (never commit keys), Terraform >= 1.10.

1. `terraform -chdir=terraform/bootstrap init && terraform -chdir=terraform/bootstrap apply`
2. In GitHub (Settings -> Variables): `AWS_ROLE_ARN` (bootstrap output), `AWS_REGION`, `AWS_DEPLOY_ENABLED=true`; create the `staging` and `production` environments (reviewer on production).
3. `terraform -chdir=terraform init -backend-config=environments/staging.backend.hcl -backend-config="bucket=<state_bucket>"`, then `plan` and `apply` with `-var-file=environments/staging.tfvars`.
4. Push to `main`: the release workflow builds, pushes to ECR, deploys over SSM and smoke-tests.
5. Tear down when done: `terraform destroy` in both stacks (see [`terraform/README.md`](terraform/README.md)).

## 9. Use of AI tools

I used an AI coding assistant (Claude Code, by Anthropic) during this task. It helped me write code and configuration faster and worked on separate parts in parallel, while I set the scope, made the design decisions and reviewed the results. I treated its output as a draft to verify. Each component was run and checked: unit tests, image and IaC scanners, a local Kubernetes cluster, the Compose stack, and emulator-based Terraform tests. The evidence in `docs/evidence/` comes from those runs. The checks caught real problems, such as a `.gitignore` rule that hid the Terraform variable files, and a later review found more, such as an unbounded metric label. The real AWS path (apply, ECR push, OIDC, SSM deploy) has not run yet and is marked as pending wherever it appears.
