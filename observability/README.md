# Observability stack

Metrics, logs, dashboards and alerts for the app, defined entirely as code and
started with one command. Everything lives in this directory plus
`docker-compose.monitoring.yml` (an overlay on `docker-compose.yml`).

| Component | Role | Version (pinned with digest in the compose file) |
|-----------|------|---------------------------------------------------|
| Prometheus | metrics storage, alert rule evaluation | v3.17.0 |
| Grafana | dashboards, log exploration | 13.3.3 |
| Loki | log storage | 3.7.11 |
| Grafana Alloy | log collection (Docker discovery, JSON parsing) | v1.22.1 |
| Node Exporter | host metrics | v1.13.1 |
| cAdvisor | per-container metrics | v0.61.1 |
| Alertmanager | alert grouping and Discord delivery (see [Alert delivery](#alert-delivery-alertmanager---discord)) | v0.35.1 |
| docker-socket-proxy | read-only filter in front of the Docker socket | v0.5.0 |

## Quick start

```sh
cp .env.example .env                 # then set GRAFANA_ADMIN_PASSWORD (required, no default)
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d
# Grafana: http://127.0.0.1:3000  (user: admin unless GRAFANA_ADMIN_USER is set)
```

Useful variables (all in `.env.example`): `GRAFANA_PORT` (default 3000),
`GRAFANA_BIND` (default `127.0.0.1`), `APP_PORT` (default 8080),
`ENABLE_FAULT_INJECTION=true` (exposes `GET /debug/error` for the demo),
`APP_ENV` (becomes the `env` log label). Stop with
`docker compose -f docker-compose.yml -f docker-compose.monitoring.yml down`
(add `-v` to also delete the stored metrics, logs and Grafana state).

Demo traffic (healthy, then an error burst, then recovery; about 20 minutes):

```sh
ENABLE_FAULT_INJECTION=true docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d
APP_URL=http://127.0.0.1:8080 observability/scripts/generate-traffic.sh
```

## Architecture

```
                     host (127.0.0.1:3000 only)
                              |
 edge (bridge) ----+          |        ui (bridge, outbound allowed)
                   |          |            |
                 [app] ---+   +---------[grafana]
                          |                |
   monitoring (internal: true, no route out of Docker)
   -------------------------------------------------------------
   app:8080 <-- prometheus:9090 --> node-exporter:9100, cadvisor:8080,
                     ^                loki:3100, alloy:12345
                     |  (datasource)
   grafana --> prometheus, loki
   alloy --> docker-socket-proxy:2375 (container list + logs) --> loki:3100/push
   cadvisor --> docker-socket-proxy:2375 (container metadata)
```

* **Networks.** `monitoring` is `internal: true`: its containers can talk to each
  other but have no route to the LAN or the internet, so a compromised
  exporter cannot call out. `ui` is a normal network that only Grafana joins;
  Docker needs a non-internal network to publish a port. The app joins
  `monitoring` (in addition to `edge`) so Prometheus can scrape it.
* **Published ports.** Only Grafana: `127.0.0.1:${GRAFANA_PORT:-3000}`. Binding to
  loopback keeps the login page and admin API off the LAN/internet by default;
  on a server use an SSH tunnel (`ssh -L 3000:127.0.0.1:3000 host`) or a TLS
  reverse proxy, and set `GRAFANA_BIND` deliberately if you must.
* **Volumes.** `prometheus-data`, `loki-data`, `grafana-data`, `alloy-data`
  (named volumes; the only writable paths, all root filesystems are read-only).

```
observability/
  prometheus/  prometheus.yml, rules/*.yml (alerts), tests/*.test.yml (promtool tests)
  loki/        loki.yml
  alloy/       config.alloy
  grafana/     provisioning/{datasources,dashboards}, dashboards/*.json
  scripts/     gen_dashboards.py, generate-traffic.sh, capture-screenshots.{sh,mjs}
```

## Metrics

Prometheus scrapes every 15s: the app (`/metrics`), node-exporter, cAdvisor,
Loki, Alloy and itself (`prometheus.yml`). Scraping Loki and Alloy means a
stalled log pipeline shows up as a failing target instead of silently as "no
logs".

**Retention** (flags in the compose file): `--storage.tsdb.retention.time=15d`
and `--storage.tsdb.retention.size=2GB`; whichever limit is reached first wins,
so metrics can never fill the disk.

**Project scope.** cAdvisor and Alloy can see every container on the Docker
host. This stack is restricted to the Compose project `devops-task`:
cAdvisor runs with `--docker_only` and `--store_container_labels=false`
(keeping only the compose project/service labels), Prometheus drops every
cAdvisor series of other projects in `metric_relabel_configs`, Alloy filters
discovery by `com.docker.compose.project=devops-task`, and the dashboards use a
constant `project` variable. The project name is configurable in those places
(each has a comment); on the single-host EC2 deployment it is the same project.

## Logs and label strategy

Alloy (`alloy/config.alloy`) discovers containers via the Docker API, tails
their stdout/stderr and parses each line before sending it to Loki.

Loki indexes **labels** only; each distinct combination of label values is a
separate *stream*. Few, stable label values keep the index small and queries
fast. High-cardinality values (paths, status codes, client addresses,
durations) as labels would create thousands of tiny streams, which is the
classic way to make Loki slow and expensive.

| Field | Where | Why |
|-------|-------|-----|
| `service` (compose service) | label | ~7 values; the main way to select logs |
| `container` | label | ~7 values; distinguishes replicas |
| `env` | label | 1-2 values (from `APP_ENV`); separates environments |
| `level` | label | 5 values (`debug info warn error unknown`); the most common filter during incidents, worth an index entry |
| `method`, `path`, `status`, `duration_ms`, `remote`, `version` | **structured metadata** | unbounded or numeric values; stored per line, **not indexed**, still filterable without parsing (`\| path="/x"`, `\| status >= 500`) and shown in the Grafana log details |

How the pipeline derives them: the app logs one JSON object per request
(`{"level":"ERROR","method":"GET","path":"/debug/error","status":500,...}`);
`stage.json` extracts the fields, `stage.template` lower-cases the level (slog
writes `ERROR`, other tools `error`) and maps a missing level to `unknown`,
`stage.labels` promotes only `level`, and `stage.structured_metadata` attaches
the rest. The other services log logfmt (`level=info ...`), from which only
`level` is extracted. The original line is stored unchanged, so
`| json` also works at query time.

LogQL cheat sheet (Grafana Explore, data source *Loki*):

```logql
{service="app", level="error"}                                  # all app errors
{service="app", level="error"} | path="/debug/error"            # filter by structured metadata
{service="app"} | status >= 500 | duration_ms > 100             # numeric filters
{service="app", level="error"} | json | path="/debug/error"     # same, parsing the JSON line
sum by (level) (count_over_time({service="app"}[1m]))           # log volume by level
{service=~".+"} |= "error" != "healthcheck"                     # text search over all services
```

Note: after `| json`, parsed fields that collide with existing metadata get an
`_extracted` suffix (`path_extracted`); the first form above is simpler and
faster because nothing has to be parsed.

**Retention:** the Loki compactor enforces `retention_period: 168h` (7 days)
(`compactor.retention_enabled: true`; without it Loki keeps data forever).
Deleted chunks are removed 2 hours after being marked, so a retention mistake
can still be noticed. The index is TSDB with schema v13 (required for
structured metadata), storage is the local filesystem.

## Dashboards

Provisioned from `grafana/provisioning/` (data sources `Prometheus` uid
`prometheus` and `Loki` uid `loki`, plus a file provider for
`grafana/dashboards/*.json`); nothing is configured in the UI and UI edits are
not persisted. The JSON is generated by `scripts/gen_dashboards.py` (committed,
deterministic) so queries, units and thresholds are reviewable in a short
script; regenerate with `python3 observability/scripts/gen_dashboards.py`.

| Dashboard (uid) | Content |
|-----------------|---------|
| **Application - Overview** (`app-overview`) | up, request rate, 5xx ratio, p95/p99; request rate by status; p50/p95/p99; **5xx ratio next to the Loki logs panel** with a `level` variable and a free-text `search` box; log volume by level |
| **Host - Overview** (`host-overview`) | CPU busy and per mode, memory, filesystem usage (red at the 80% alert line), disk throughput, network (**the Node Exporter container's own interfaces, not the host NIC**, see the limitation in `docker-compose.monitoring.yml`), load, uptime |
| **Containers - Overview** (`containers-overview`) | per-container memory working set **relative to the configured limit** (bar gauge, table with limit in bytes, time series with the 90% alert line), CPU and CPU vs limit, network, uptime, OOM kills |

Request-based panels exclude `/health` and `/metrics` (probes and scrapes are
always fast 200s and would hide a real error ratio), the same as the alerts.
Thresholds drawn in the panels (5%, 500ms, 80%, 90%) are the alert thresholds.
All dashboards share the time range and crosshair; the navigation links at
the top keep the selected time range when you switch dashboard.

## Alerts

Rules live in `prometheus/rules/*.yml`, are evaluated by Prometheus every 15s
and are visible in Grafana under *Alerting > Alert rules* (data source managed)
and in the Prometheus API. They are also sent to **Alertmanager**, which groups
them, suppresses consequences and delivers them to Discord (next section). Each
rule carries its reasoning in a comment next to it; summary:

| Alert | Expression (short) | Threshold | `for` | Severity | Why these values |
|-------|--------------------|-----------|-------|----------|------------------|
| `AppDown` | `up{job="app"} == 0` | scrape fails | 1m | critical | 4 missed 15s scrapes: rides out a restart or one dropped scrape, pages fast on a real outage |
| `HighErrorRate` | 5xx / all user requests over 5m, probes excluded | > 5% and > 0.05 req/s | 2m | critical | 5% = about 1 user in 20 affected; the traffic floor stops 1 failed request at low traffic from being "100% errors"; 5m window smooths bursts, 2m `for` stops blips, so a real incident fires in ~3-5 min |
| `HighLatencyP99` | p99 of request duration over 5m, probes excluded | > 0.5s and > 0.05 req/s | 10m | warning | normal latency is a few ms, 500ms is 100x slower and a histogram bucket edge; slow degradations deserve a ticket, not a page, so a longer `for` |
| `HostDiskUsageHigh` | used % of real filesystems (avail-based) | > 80% | 15m | warning | 80% still leaves days of runway for growth; 95% breaks everything; disk fills slowly, so 15m only filters transient spikes |
| `HostHighCpu` | 100 - avg idle over 5m | > 85% | 15m | warning | above 85% there is no headroom for spikes; CPU is bursty, only sustained saturation is actionable |
| `ContainerMemoryNearLimit` | working set / memory limit (limit > 0) | > 90% | 5m | warning | working set is what the OOM killer counts; 90% leaves time to react before a kill; `for` filters allocation peaks |
| `MonitoringTargetDown` | `up{job!="app"} == 0` | scrape fails | 5m | warning | a blind monitoring stack makes the other alerts untrustworthy, but it is not user-impacting |

Validate and test the rules (run from the repository root; promtool comes from
the Prometheus image):

```sh
PROM=prom/prometheus:v3.17.0
docker run --rm --entrypoint promtool -v "$PWD/observability/prometheus:/etc/prometheus:ro" $PROM \
  check config /etc/prometheus/prometheus.yml
docker run --rm --entrypoint promtool -v "$PWD/observability/prometheus:/etc/prometheus:ro" $PROM \
  test rules /etc/prometheus/tests/app.test.yml /etc/prometheus/tests/host.test.yml /etc/prometheus/tests/containers.test.yml
```

The unit tests (`prometheus/tests/*.test.yml`) feed synthetic series and assert
for every alert that it is silent before its `for:` has elapsed, fires after
it, stays silent below the threshold, and (where relevant) ignores probe
traffic, traffic below the floor, and containers without a memory limit.
Pending alerts are not returned by promtool, so "silent at minute X" proves
the `for:` delay.

## Alert delivery (Alertmanager -> Discord)

Prometheus sends firing alerts to Alertmanager (`alertmanager:9093`, internal
network only, not published). Config: `alertmanager/alertmanager.yml`.

| Setting | Value | Why |
|---|---|---|
| `group_by` | `alertname`, `severity` | one message per problem, not one per time series |
| `group_wait` | 30s | lets related alerts join the first notification |
| `group_interval` | 5m | gap between updates for an already-notified group |
| `repeat_interval` | 4h (critical: 1h) | warnings are tickets; criticals keep paging until acted on |
| `send_resolved` | true | the channel also learns when it is over |
| inhibit | `AppDown` suppresses `HighErrorRate`, `HighLatencyP99` | those are consequences of an outage, not separate pages |

**Enable Discord:** create a webhook in the channel (Server settings ->
Integrations -> Webhooks), put its URL in a file that is not committed, and
point compose at it:

```bash
mkdir -p .secrets && printf '%s' 'https://discord.com/api/webhooks/<id>/<token>' > .secrets/discord_webhook
chmod 600 .secrets/discord_webhook
DISCORD_WEBHOOK_FILE=./.secrets/discord_webhook \
  docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d
```

The URL is a credential: it is mounted as a Docker secret (never in the
repository, in the compose file or in `docker inspect`). Without it, the
`null` receiver is used and the stack runs normally. Alertmanager is the only
service attached to the non-internal `egress` network, because delivering a
message requires reaching discord.com; everything else stays isolated.

**Test the delivery path without Discord:** `observability/scripts/test-alertmanager.sh`
starts Alertmanager with this exact config and a local stand-in receiver, posts a
synthetic `AppDown` alert and asserts the Discord-format payload arrives at the
URL read from the secret file, and that `HighErrorRate` is inhibited. It runs in CI.
Slack works the same way by swapping `discord_configs` for `slack_configs`.

## Security and hygiene

**Secrets.** `GRAFANA_ADMIN_PASSWORD` is read from the environment with
`${GRAFANA_ADMIN_PASSWORD:?...}`: compose refuses to start without it and no
default exists in any file. `.env` is git-ignored; `.env.example` holds a
placeholder. Anonymous access and sign-up are disabled, telemetry and update
checks are off.

**Pinned images.** Every image uses an exact tag plus its multi-arch digest.
Upgrade by choosing a tag, running `docker buildx imagetools inspect <image>:<tag>`
and replacing tag and digest.

**Every service:** `restart: unless-stopped`, CPU/memory/pids limits,
`no-new-privileges`, `cap_drop: ALL`, read-only root filesystem (writable named
volumes or tmpfs only), nothing runs `privileged`. Alloy runs as its
unprivileged `alloy` user; Prometheus, Loki and Grafana use their images'
non-root users.

### Host access of the exporters (and why)

| Service | Mounts / privileges | Why |
|---------|--------------------|-----|
| node-exporter | `pid: host`; `/:/host:ro,rslave`; `--path.rootfs=/host`; no capabilities | host-wide process/CPU view and read-only access to host filesystems for usage figures. `rslave` makes later host mounts appear. Nothing is writable. |
| cAdvisor | `/sys/fs/cgroup:ro`, `/proc:/rootfs/proc:ro`, `/run/containerd/containerd.sock:ro`; Docker API via the socket proxy; not privileged; no capabilities; runs as root (needed to read cgroup/proc data) | cgroup files give CPU/memory/limits; `/rootfs/proc/<pid>/net/dev` gives per-container network; the containerd socket is needed for cAdvisor to start when Docker uses the containerd image store (default since Docker 29). |
| Alloy | no host mounts, no socket; talks to the Docker API through the socket proxy over TCP | only needs container list and logs |
| docker-socket-proxy | `/var/run/docker.sock:ro`; only `CONTAINERS`, `NETWORKS`, `INFO` enabled (GET only, `POST=0`) | the single holder of the Docker socket |

cAdvisor's documentation suggests more mounts (`/`, `/var/run`,
`/var/lib/docker`, `/dev/disk`, `/dev/kmsg`). They were tried and removed one
at a time; the list above is the verified minimum on this host (cgroup v2,
Docker 29). Dropping `/var/lib/docker` costs per-container disk usage
(disabled metrics `disk,diskIO`), dropping `/dev/kmsg` costs OOM events read
from the kernel log (`container_oom_events_total` still counts kills from the
cgroup). `privileged: true` was never needed.

**Docker socket trade-off (honest).** Access to `docker.sock` is root-equivalent
on the host: anyone who can send `POST /containers/create` can start a
privileged container. A read-only bind mount does *not* help, because it only
protects the socket file, not the API behind it. Therefore only
`docker-socket-proxy` mounts the socket. It is an HAProxy allow-list that
returns 403 for everything not enabled: verified with `POST /containers/create`
(403), `GET /images/json` (403) and `GET /volumes` (403), while
`GET /containers/json` works. Alloy and cAdvisor reach the Docker API only
through it, and it is only reachable on the internal network. What remains:
`CONTAINERS=1` allows every GET below `/containers`, including *inspect*
(shows container environment variables, so keep secrets out of env vars) and
*archive* (reads files out of a container), and a compromise of the proxy
container itself would expose the socket. This is a real reduction of power
(no start/exec/create), not elimination of risk. The same reasoning applies
to the containerd socket given to cAdvisor, for which no proxy exists.

**Known limitations.**
* `node_network_*` reflects node-exporter's own network namespace (the
  container's `eth0`), not the host NICs, because the exporter must stay on the
  internal network. For true host NIC counters run it with `network_mode: host`
  (which publishes port 9100 on the host and must then be firewalled). The
  Containers dashboard has real per-container traffic.
* Loki's image is distroless, so it has no container healthcheck; Prometheus
  watches `loki:3100/metrics` (alert `MonitoringTargetDown`).
* Alerts are delivered only if a Discord webhook is configured (see
  *Alert delivery*); otherwise Alertmanager uses a `null` receiver and they are
  visible but not sent.

## Walkthrough: an error spike appears on the Application dashboard

Scenario: the *Error rate (5xx)* stat turns red and the alert
`HighErrorRate` fires. The steps use only this stack.

1. **See it and scope it.** Open *Application - Overview* (Grafana home).
   The *Request rate by status* panel shows a growing red `5xx` band, the
   *Error rate (5xx ratio)* panel crosses the red 5% line, and *Log volume by
   level* shows a matching rise of `error` lines. Latency panels tell you if
   it is also slow (p99 line vs the 500ms threshold) or only failing. Note
   the time the spike starts and drag-select it on any panel: all panels (and the
   logs) follow the same time range.
2. **Which alert fired.** *Alerting > Alert rules* lists `HighErrorRate`
   (critical, firing) with its description; `AppDown` not firing means the app
   is up but failing. The rule fires only when more than 5% of user requests
   fail for 2 minutes with at least 0.05 req/s, so this is a sustained incident,
   not a blip.
3. **Read the cause in the logs, same view.** On the right of the 5xx panel the
   *Application logs* panel shows the log lines for the same time range. Set the
   `Log level` variable (top of the dashboard) to `error`: only failing
   requests remain, formatted as `error GET /debug/error status=500 0.02ms`.
   Click a line to see its structured metadata (`path`, `status`, `method`,
   `remote`, `duration_ms`, `version`) and the raw JSON. If all errors share one
   `path`, that endpoint is the cause; type a path in the *Search logs* box
   to confirm.
4. **Go deeper in Explore** (compass icon on the logs panel, or *Explore* with
   data source *Loki*, same time range):

   ```logql
   {service="app", level="error"} | path="/debug/error"
   sum by (path) (count_over_time({service="app", level="error"}[1m]))
   {service="app"} | status >= 500 | duration_ms > 100
   ```

   The second query groups the errors per path: one dominant path means a
   single broken endpoint; spread over all paths means a shared dependency or a
   resource problem. Also check whether other services logged errors at the
   same time: `{service=~".+", level="error"}`. Check the `version` field
   to see whether the errors started with a deployment.
5. **Pivot to resources.** Open *Containers - Overview* from the links at the
   top (the time range is kept). Check the app container: *Memory usage
   relative to limit* (near 100% of the 128M limit, or a sudden drop in
   *Container uptime*, means OOM kill/restart; *OOM kills in range* above 0
   confirms it), *CPU usage vs limit* (near 100% = throttling, which also
   explains latency), and the neighbours (Loki, Alloy) in case the stack
   itself is starved. Then *Host - Overview* for host CPU, memory and disk
   (`HostDiskUsageHigh` would explain write failures).
6. **Conclude.** Errors only on one path with normal CPU/memory = application
   bug or failing dependency on that path (fix/rollback, verify the 5xx ratio
   falls and the alert resolves after the 5m window clears); errors plus memory
   at the limit = capacity (raise the limit, look for a leak); errors for all
   paths plus a down dependency or host saturation = infrastructure.

## Operations notes

* Change the project scope: `prometheus.yml` (cAdvisor `metric_relabel_configs`),
  `alloy/config.alloy` (`filter` and `keep` rule), the `project` constant
  variable of the Containers dashboard (`gen_dashboards.py`).
* Change retention: Prometheus flags in the compose file; Loki
  `limits_config.retention_period` in `loki/loki.yml` (multiple of 24h).
* Edit dashboards in `scripts/gen_dashboards.py`, regenerate, commit both;
  Grafana reloads the folder every 30s.
* Evidence of a real run is in `docs/evidence/observability/` and
  `docs/evidence/dashboards/`.

## What was verified on a real run

| Check | Result | Evidence |
|-------|--------|----------|
| `docker compose ... config -q`; stack up; services healthy | passed (Loki has no healthcheck, see above) | `docker-compose-ps.txt` |
| `promtool check config` / `check rules` | passed (7 rules in 3 files) | `promtool-check.txt` |
| `promtool test rules` | passed (all unit tests); also confirmed to fail when a threshold or `for:` is weakened | `promtool-test.txt` |
| Prometheus targets | all 6 jobs `up` | `targets-up.json` |
| cAdvisor limits | `container_spec_memory_limit_bytes` = 134217728 for the app container (128M limit) next to `container_memory_working_set_bytes`; only the `devops-task` project is stored | dashboards |
| Loki labels and parsing | only `container, env, level, service` are labels; `path`, `status`, ... are structured metadata; `{service="app", level="error"} \| path="/debug/error"` returns the injected errors | `loki-query-example.txt` |
| Alert on real traffic | `HighErrorRate` went `pending` then `firing` (2m `for`) during a 20% error burst with the unmodified production thresholds | `alert-firing.json`, `alerts-firing.png` |
| Docker socket proxy | POST and non-container GETs return 403 | `docker-socket-proxy-acl.txt` |
| Dashboards | provisioned without errors; every panel returns data after traffic | `docs/evidence/dashboards/*.png` |

Findings from the run: Grafana 13 idles at about 330MB, so its limit is 512M
(384M triggered `ContainerMemoryNearLimit` while the stack started); the
Docker host here uses the containerd image store, which made the containerd
socket mount necessary for cAdvisor.
