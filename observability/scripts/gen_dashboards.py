#!/usr/bin/env python3
"""Generate the Grafana dashboard JSON files in observability/grafana/dashboards.

Why a generator: a Grafana dashboard is ~1000 lines of JSON that is mostly
repetition (datasource refs, field defaults, grid positions). Keeping the
*intent* (queries, units, thresholds) in a short script makes reviews and
changes easy; the generated JSON is committed too, so the stack runs without
Python. Regenerate after editing:

    python3 observability/scripts/gen_dashboards.py

The script is deterministic: same input, byte-identical output.
"""
import json
import pathlib

OUT = pathlib.Path(__file__).resolve().parent.parent / "grafana" / "dashboards"

PROM = {"type": "prometheus", "uid": "prometheus"}  # uids fixed in provisioning/datasources
LOKI = {"type": "loki", "uid": "loki"}
SCHEMA_VERSION = 42  # current dashboard schema of Grafana 13.x

# Request-based panels exclude probe/scrape traffic, exactly like the alerts.
USER_ROUTES = 'route!~"/health|/metrics", route=~"$route"'

GREEN, YELLOW, ORANGE, RED, BLUE = "green", "#EAB839", "orange", "red", "blue"

NAV_LINKS = [
    {
        "title": "DevOps Task dashboards",
        "type": "dashboards",
        "tags": ["devops-task"],
        "asDropdown": False,
        "includeVars": False,
        "keepTime": True,  # keep the selected time range when switching dashboard
        "icon": "external link",
        "targetBlank": False,
    }
]


# --------------------------------------------------------------------------
# Small builders. Each returns a plain dict in Grafana's panel JSON format.
# --------------------------------------------------------------------------
class Ids:
    """Hands out unique panel ids per dashboard."""

    def __init__(self):
        self.n = 0

    def __call__(self):
        self.n += 1
        return self.n


def steps(*pairs):
    """steps((None, 'green'), (0.05, 'red')) -> Grafana threshold steps."""
    return [{"color": c, "value": v} for v, c in pairs]


def target(expr, legend="", ds=PROM, ref="A", instant=False, fmt=None):
    t = {"datasource": ds, "expr": expr, "legendFormat": legend, "refId": ref}
    if instant:
        t["instant"] = True
        t["range"] = False
    if fmt:
        t["format"] = fmt
    return t


def row(pid, title, y):
    return {"id": pid, "type": "row", "title": title, "collapsed": False,
            "gridPos": {"h": 1, "w": 24, "x": 0, "y": y}, "panels": []}


def stat(pid, title, desc, expr, unit, th, pos, decimals=None, mappings=None, color_mode="value"):
    return {
        "id": pid, "type": "stat", "title": title, "description": desc,
        "datasource": PROM, "gridPos": pos,
        "targets": [target(expr)],
        "fieldConfig": {"defaults": {
            "unit": unit, "decimals": decimals, "mappings": mappings or [],
            "thresholds": {"mode": "absolute", "steps": th},
            "color": {"mode": "thresholds"},
        }, "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                    "colorMode": color_mode, "graphMode": "area", "textMode": "auto",
                    "justifyMode": "auto", "orientation": "auto"},
    }


def timeseries(pid, title, desc, targets, unit, pos, th=None, overrides=None,
               stack=False, minv=None, maxv=None, ds=PROM, bars=False, legend_calcs=None):
    custom = {
        "drawStyle": "bars" if bars else "line", "lineWidth": 1,
        "fillOpacity": 30 if (stack or bars) else 10, "showPoints": "never",
        "spanNulls": False,
        "stacking": {"mode": "normal" if stack else "none", "group": "A"},
        "axisPlacement": "auto", "gradientMode": "none",
        "thresholdsStyle": {"mode": "line" if th else "off"},
    }
    defaults = {"unit": unit, "custom": custom, "color": {"mode": "palette-classic"},
                "thresholds": {"mode": "absolute", "steps": th or steps((None, GREEN))}}
    if minv is not None:
        defaults["min"] = minv
    if maxv is not None:
        defaults["max"] = maxv
    return {
        "id": pid, "type": "timeseries", "title": title, "description": desc,
        "datasource": ds, "gridPos": pos, "targets": targets,
        "fieldConfig": {"defaults": defaults, "overrides": overrides or []},
        "options": {"legend": {"displayMode": "list", "placement": "bottom", "showLegend": True,
                               "calcs": legend_calcs or []},
                    "tooltip": {"mode": "multi", "sort": "desc"}},
    }


def bargauge(pid, title, desc, targets, unit, th, pos, minv=0, maxv=None):
    defaults = {"unit": unit, "min": minv,
                "thresholds": {"mode": "absolute", "steps": th},
                "color": {"mode": "thresholds"}}
    if maxv is not None:
        defaults["max"] = maxv
    return {
        "id": pid, "type": "bargauge", "title": title, "description": desc,
        "datasource": PROM, "gridPos": pos, "targets": targets,
        "fieldConfig": {"defaults": defaults, "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                    "orientation": "horizontal", "displayMode": "gradient",
                    "showUnfilled": True, "valueMode": "color"},
    }


def color_override(regex, color):
    """Colour every series whose name matches `regex`."""
    return {"matcher": {"id": "byRegexp", "options": regex},
            "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": color}}]}


def dashboard(uid, title, desc, panels, variables, tags=None, refresh="30s"):
    return {
        "uid": uid, "title": title, "description": desc,
        "tags": ["devops-task"] + (tags or []),
        "schemaVersion": SCHEMA_VERSION, "version": 1, "editable": False,
        "graphTooltip": 1,  # shared crosshair across all panels of the dashboard
        "refresh": refresh, "time": {"from": "now-30m", "to": "now"},
        "timezone": "browser", "fiscalYearStartMonth": 0,
        "links": NAV_LINKS, "panels": panels,
        "templating": {"list": variables}, "annotations": {"list": []},
    }


def write(name, dash):
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / name).write_text(json.dumps(dash, indent=2) + "\n")


# --------------------------------------------------------------------------
# 1. Application dashboard (app metrics + Loki logs side by side)
# --------------------------------------------------------------------------
def application():
    i = Ids()
    req = f'http_requests_total{{job="app", {USER_ROUTES}}}'
    err = f'http_request_errors_total{{job="app", {USER_ROUTES}}}'
    bkt = f'http_request_duration_seconds_bucket{{job="app", {USER_ROUTES}}}'
    ri = "$__rate_interval"
    ratio = f'(sum(rate({err}[{ri}])) or vector(0)) / sum(rate({req}[{ri}]))'

    def q(p):
        return f'histogram_quantile({p}, sum by (le) (rate({bkt}[{ri}])))'

    panels = [
        # Row of KPI stats ----------------------------------------------------
        stat(i(), "App up", "1 when Prometheus can scrape the app (alert AppDown).",
             'min(up{job="app"})', "none", steps((None, RED), (1, GREEN)),
             {"h": 4, "w": 4, "x": 0, "y": 0}, color_mode="background",
             mappings=[{"type": "value", "options": {"0": {"text": "DOWN"}, "1": {"text": "UP"}}}]),
        stat(i(), "Request rate", "User-facing requests per second (probes and scrapes excluded).",
             f'sum(rate({req}[{ri}]))', "reqps", steps((None, BLUE)),
             {"h": 4, "w": 5, "x": 4, "y": 0}, decimals=2),
        stat(i(), "Error rate (5xx)",
             "Share of requests answered with 5xx. Yellow from 1%, red from 5% (alert HighErrorRate threshold).",
             ratio, "percentunit", steps((None, GREEN), (0.01, YELLOW), (0.05, RED)),
             {"h": 4, "w": 5, "x": 9, "y": 0}, decimals=1),
        stat(i(), "p95 latency", "95th percentile request duration.",
             q(0.95), "s", steps((None, GREEN), (0.25, YELLOW), (0.5, RED)),
             {"h": 4, "w": 5, "x": 14, "y": 0}, decimals=1),
        stat(i(), "p99 latency", "99th percentile request duration. Red from 500ms (alert HighLatencyP99 threshold).",
             q(0.99), "s", steps((None, GREEN), (0.25, YELLOW), (0.5, RED)),
             {"h": 4, "w": 5, "x": 19, "y": 0}, decimals=1),
        # Rate and latency ----------------------------------------------------
        timeseries(i(), "Request rate by status",
                   "Requests per second by HTTP status code. Probes (/health) and scrapes (/metrics) are excluded.",
                   [target(f'sum by (status) (rate({req}[{ri}]))', "{{status}}")], "reqps",
                   {"h": 8, "w": 12, "x": 0, "y": 4}, stack=True,
                   overrides=[color_override("/^2.*/", GREEN), color_override("/^4.*/", YELLOW),
                              color_override("/^5.*/", RED)]),
        timeseries(i(), "Latency percentiles (p50 / p95 / p99)",
                   "Request duration percentiles from the http_request_duration_seconds histogram. "
                   "The red line is the 500ms alert threshold.",
                   [target(q(0.50), "p50", ref="A"), target(q(0.95), "p95", ref="B"),
                    target(q(0.99), "p99", ref="C")], "s",
                   {"h": 8, "w": 12, "x": 12, "y": 4}, th=steps((None, GREEN), (0.5, RED)), minv=0),
        # Metrics (left) and logs (right) for the same time range ---------------
        row(i(), "Investigate: metrics on the left, logs for the same time range on the right", 12),
        timeseries(i(), "Error rate (5xx ratio)",
                   "5xx responses divided by all user-facing responses. Red line = 5% (alert HighErrorRate).",
                   [target(ratio, "5xx ratio")], "percentunit",
                   {"h": 8, "w": 12, "x": 0, "y": 13}, th=steps((None, GREEN), (0.05, RED)), minv=0,
                   overrides=[color_override("5xx ratio", RED)]),
        {
            "id": i(), "type": "logs", "title": "Application logs (Loki) - filtered by the level variable",
            "description": "One line per request. Use the `level` variable and the `search` box above; "
                           "click a line to see its structured metadata (path, status, method, duration, ...).",
            "datasource": LOKI, "gridPos": {"h": 16, "w": 12, "x": 12, "y": 13},
            "targets": [{
                "datasource": LOKI, "refId": "A", "queryType": "range", "maxLines": 500,
                # Stream selector uses the indexed labels; path/status/method come from
                # structured metadata and are available without `| json`.
                "expr": '{service="app", level=~"$level"} |= "$search" '
                        '| line_format "{{.level}} {{.method}} {{.path}} status={{.status}} {{.duration_ms}}ms"',
            }],
            "options": {"showTime": True, "showLabels": False, "showCommonLabels": False,
                        "wrapLogMessage": False, "prettifyLogMessage": False, "enableLogDetails": True,
                        "dedupStrategy": "none", "sortOrder": "Descending"},
        },
        timeseries(i(), "Log volume by level (Loki)",
                   "Number of app log lines per interval, by level. An error spike here lines up with the "
                   "5xx ratio above.",
                   [target('sum by (level) (count_over_time({service="app", level=~"$level"}[$__interval]))',
                           "{{level}}", ds=LOKI)], "short",
                   {"h": 8, "w": 12, "x": 0, "y": 21}, ds=LOKI, bars=True, stack=True,
                   overrides=[color_override("error", RED), color_override("warn", ORANGE),
                              color_override("info", BLUE)]),
    ]
    variables = [
        {"name": "route", "label": "Route", "type": "query", "datasource": PROM,
         "query": {"query": 'label_values(http_requests_total{job="app", route!~"/health|/metrics"}, route)',
                   "refId": "route"},
         "refresh": 2, "includeAll": True, "multi": True, "allValue": ".*",
         "current": {"selected": True, "text": "All", "value": "$__all"}, "sort": 1},
        {"name": "level", "label": "Log level", "type": "custom",
         "query": "error,warn,info,debug", "includeAll": True, "multi": True, "allValue": ".+",
         "current": {"selected": True, "text": "All", "value": "$__all"},
         "options": [{"selected": s, "text": t, "value": v} for s, t, v in
                     [(True, "All", "$__all"), (False, "error", "error"), (False, "warn", "warn"),
                      (False, "info", "info"), (False, "debug", "debug")]]},
        {"name": "search", "label": "Search logs", "type": "textbox", "query": "",
         "current": {"selected": False, "text": "", "value": ""},
         "options": [{"selected": True, "text": "", "value": ""}]},
    ]
    write("app-overview.json", dashboard(
        "app-overview", "Application - Overview",
        "Golden signals of the app (rate, errors, latency) with the matching Loki logs next to them.",
        panels, variables, tags=["app"]))


# --------------------------------------------------------------------------
# 2. Host dashboard (node-exporter)
# --------------------------------------------------------------------------
def host():
    i = Ids()
    ri = "$__rate_interval"
    cpu_busy = f'100 * (1 - avg(rate(node_cpu_seconds_total{{mode="idle"}}[{ri}])))'
    mem_used = '100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)'
    fs = 'fstype!~"tmpfs|ramfs|overlay|squashfs|devtmpfs|nsfs|fuse.*"'
    disk_pct = f'100 * (1 - node_filesystem_avail_bytes{{{fs}}} / node_filesystem_size_bytes{{{fs}}})'
    root_disk = (f'100 * (1 - node_filesystem_avail_bytes{{mountpoint="/", {fs}}} '
                 f'/ node_filesystem_size_bytes{{mountpoint="/", {fs}}})')
    dev = 'device!~"loop.*|ram.*|dm-.*|zram.*"'
    panels = [
        stat(i(), "CPU busy", "100% minus idle time, averaged over all cores. Alert HostHighCpu fires above 85% for 15m.",
             cpu_busy, "percent", steps((None, GREEN), (70, YELLOW), (85, RED)),
             {"h": 4, "w": 5, "x": 0, "y": 0}, decimals=0),
        stat(i(), "Memory used", "Memory not available to new processes (excludes reclaimable cache).",
             mem_used, "percent", steps((None, GREEN), (80, YELLOW), (90, RED)),
             {"h": 4, "w": 5, "x": 5, "y": 0}, decimals=0),
        stat(i(), "Root disk used", "Used space on / . Alert HostDiskUsageHigh fires above 80% for 15m.",
             root_disk, "percent",
             steps((None, GREEN), (70, YELLOW), (80, RED)), {"h": 4, "w": 5, "x": 10, "y": 0}, decimals=0),
        stat(i(), "Load average (1m)", "Runnable processes averaged over 1 minute; compare with the core count.",
             'node_load1', "none", steps((None, GREEN)), {"h": 4, "w": 5, "x": 15, "y": 0}, decimals=2),
        stat(i(), "Uptime", "Time since the host booted.", 'time() - node_boot_time_seconds', "s",
             steps((None, BLUE)), {"h": 4, "w": 4, "x": 20, "y": 0}, decimals=0),
        # CPU -----------------------------------------------------------------
        timeseries(i(), "CPU usage by mode",
                   "Share of total CPU time per mode (idle excluded). Stacked: the top edge is total busy %.",
                   [target(f'100 * sum by (mode) (rate(node_cpu_seconds_total{{mode!="idle"}}[{ri}])) '
                           f'/ scalar(sum(rate(node_cpu_seconds_total[{ri}])))', "{{mode}}")],
                   "percent", {"h": 8, "w": 12, "x": 0, "y": 4}, stack=True, minv=0, maxv=100,
                   th=steps((None, GREEN), (85, RED))),
        timeseries(i(), "Memory",
                   "Total, used (total - available) and available memory of the host.",
                   [target('node_memory_MemTotal_bytes', "total", ref="A"),
                    target('node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes', "used", ref="B"),
                    target('node_memory_MemAvailable_bytes', "available", ref="C")],
                   "bytes", {"h": 8, "w": 12, "x": 12, "y": 4}, minv=0,
                   overrides=[color_override("total", "text"), color_override("used", ORANGE),
                              color_override("available", GREEN)]),
        # Disk ----------------------------------------------------------------
        bargauge(i(), "Filesystem usage", "Used % per mounted filesystem. Red from 80% (alert threshold).",
                 [target(disk_pct, "{{mountpoint}}", instant=True)], "percent",
                 steps((None, GREEN), (70, YELLOW), (80, RED)), {"h": 8, "w": 12, "x": 0, "y": 12}, maxv=100),
        timeseries(i(), "Disk throughput",
                   "Bytes read and written per second per block device (reads shown negative).",
                   [target(f'sum by (device) (rate(node_disk_written_bytes_total{{{dev}}}[{ri}]))', "{{device}} write", ref="A"),
                    target(f'-sum by (device) (rate(node_disk_read_bytes_total{{{dev}}}[{ri}]))', "{{device}} read", ref="B")],
                   "Bps", {"h": 8, "w": 12, "x": 12, "y": 12}),
        # Network -------------------------------------------------------------
        timeseries(i(), "Network traffic (interfaces visible to node-exporter)",
                   "Receive (negative) and transmit per second. node-exporter runs in its own network namespace "
                   "on the internal monitoring network, so this is traffic of THAT namespace, not of the host NICs "
                   "(see observability/README.md). Per-container traffic is on the Containers dashboard.",
                   [target(f'sum by (device) (rate(node_network_transmit_bytes_total{{device!="lo"}}[{ri}]))', "{{device}} tx", ref="A"),
                    target(f'-sum by (device) (rate(node_network_receive_bytes_total{{device!="lo"}}[{ri}]))', "{{device}} rx", ref="B")],
                   "Bps", {"h": 8, "w": 12, "x": 0, "y": 20}),
        timeseries(i(), "Load average",
                   "1, 5 and 15 minute load averages.",
                   [target('node_load1', "1m", ref="A"), target('node_load5', "5m", ref="B"),
                    target('node_load15', "15m", ref="C")], "none", {"h": 8, "w": 12, "x": 12, "y": 20}, minv=0),
    ]
    write("host-overview.json", dashboard(
        "host-overview", "Host - Overview",
        "CPU, memory, disk and network of the Docker host, from node-exporter.", panels, [], tags=["host"]))


# --------------------------------------------------------------------------
# 3. Containers dashboard (cAdvisor)
# --------------------------------------------------------------------------
def containers():
    i = Ids()
    ri = "$__rate_interval"
    # The `project` constant is the scope filter (same value as in prometheus.yml
    # and config.alloy). Change it in all three places to widen/narrow the scope.
    sel = ('container_label_com_docker_compose_project="$project", '
           'container_label_com_docker_compose_service=~"$service", name!=""')
    mem = f'container_memory_working_set_bytes{{{sel}}}'
    lim = f'container_spec_memory_limit_bytes{{{sel}}}'
    pct = f'100 * {mem} / ({lim} > 0)'
    cpu = f'sum by (name) (rate(container_cpu_usage_seconds_total{{{sel}}}[{ri}]))'
    cpu_lim = f'(container_spec_cpu_quota{{{sel}}} / container_spec_cpu_period{{{sel}}} > 0)'
    mem_th = steps((None, GREEN), (70, YELLOW), (90, RED))

    table = {
        "id": i(), "type": "table", "title": "Memory: working set vs configured limit",
        "description": "Current working set, the limit from `deploy.resources.limits.memory`, and the ratio.",
        "datasource": PROM, "gridPos": {"h": 11, "w": 12, "x": 12, "y": 4},
        "targets": [target(mem, ref="A", instant=True, fmt="table"),
                    target(lim, ref="B", instant=True, fmt="table"),
                    target(pct, ref="C", instant=True, fmt="table")],
        "transformations": [
            {"id": "joinByField", "options": {"byField": "name", "mode": "outer"}},
            {"id": "organize", "options": {
                "excludeByName": {k: True for k in ["Time 1", "Time 2", "Time 3"]},
                "indexByName": {"name": 0, "Value #A": 1, "Value #B": 2, "Value #C": 3},
                "renameByName": {"name": "Container", "Value #A": "Working set",
                                 "Value #B": "Limit", "Value #C": "Used of limit"}}},
            {"id": "filterFieldsByName", "options": {"include": {"names": [
                "Container", "Working set", "Limit", "Used of limit"]}}},
        ],
        "fieldConfig": {"defaults": {"custom": {"align": "auto", "cellOptions": {"type": "auto"}}},
                        "overrides": [
                            {"matcher": {"id": "byName", "options": "Working set"},
                             "properties": [{"id": "unit", "value": "bytes"}]},
                            {"matcher": {"id": "byName", "options": "Limit"},
                             "properties": [{"id": "unit", "value": "bytes"}]},
                            {"matcher": {"id": "byName", "options": "Used of limit"},
                             "properties": [{"id": "unit", "value": "percent"},
                                            {"id": "decimals", "value": 1},
                                            {"id": "min", "value": 0}, {"id": "max", "value": 100},
                                            {"id": "custom.cellOptions", "value": {"type": "gauge", "mode": "gradient"}},
                                            {"id": "thresholds", "value": {"mode": "absolute", "steps": mem_th}},
                                            {"id": "color", "value": {"mode": "thresholds"}}]}]},
        "options": {"showHeader": True, "sortBy": [{"displayName": "Used of limit", "desc": True}]},
    }

    panels = [
        stat(i(), "Containers running", "Containers of the project currently reported by cAdvisor.",
             f'count(container_last_seen{{{sel}}})', "none", steps((None, BLUE)),
             {"h": 4, "w": 4, "x": 0, "y": 0}, decimals=0),
        stat(i(), "OOM kills in range", "Out-of-memory kills in the selected time range. Anything above 0 is bad.",
             f'sum(increase(container_oom_events_total{{{sel}}}[$__range])) or vector(0)', "none",
             steps((None, GREEN), (1, RED)), {"h": 4, "w": 4, "x": 4, "y": 0}, decimals=0, color_mode="background"),
        stat(i(), "Highest memory use vs limit", "Highest working-set/limit ratio among the selected containers. "
             "Alert ContainerMemoryNearLimit fires above 90% for 5m.",
             f'max({pct})', "percent", mem_th, {"h": 4, "w": 8, "x": 8, "y": 0}, decimals=1),
        stat(i(), "Total container memory", "Sum of the working sets of all selected containers.",
             f'sum({mem})', "bytes", steps((None, BLUE)), {"h": 4, "w": 8, "x": 16, "y": 0}),
        # Memory ----------------------------------------------------------------
        bargauge(i(), "Memory usage relative to limit",
                 "Working set as % of the container's memory limit. Red from 90% (alert threshold).",
                 [target(pct, "{{name}}", instant=True)], "percent", mem_th,
                 {"h": 11, "w": 12, "x": 0, "y": 4}, maxv=100),
        table,
        timeseries(i(), "Memory usage vs limit over time (%)",
                   "Working set divided by the memory limit, per container. Red line = 90% alert threshold.",
                   [target(f'max by (name) ({pct})', "{{name}}")], "percent", {"h": 8, "w": 12, "x": 0, "y": 15},
                   th=steps((None, GREEN), (90, RED)), minv=0, maxv=100),
        timeseries(i(), "Memory working set (bytes)",
                   "Working set per container (what the OOM killer looks at).",
                   [target(f'max by (name) ({mem})', "{{name}}")], "bytes",
                   {"h": 8, "w": 12, "x": 12, "y": 15}, minv=0),
        # CPU --------------------------------------------------------------------
        timeseries(i(), "CPU usage (cores)",
                   "CPU seconds used per second, per container (1 = one full core).",
                   [target(cpu, "{{name}}")], "none", {"h": 8, "w": 12, "x": 0, "y": 23}, minv=0),
        timeseries(i(), "CPU usage vs limit (%)",
                   "CPU usage as % of the CPU limit (`deploy.resources.limits.cpus`). Near 100% means throttling.",
                   [target(f'100 * {cpu} / on (name) sum by (name) {cpu_lim}', "{{name}}")],
                   "percent", {"h": 8, "w": 12, "x": 12, "y": 23}, minv=0,
                   th=steps((None, GREEN), (90, RED))),
        # Network ----------------------------------------------------------------
        timeseries(i(), "Network traffic per container",
                   "Receive (negative) and transmit bytes per second per container.",
                   [target(f'sum by (name) (rate(container_network_transmit_bytes_total{{{sel}}}[{ri}]))', "{{name}} tx", ref="A"),
                    target(f'-sum by (name) (rate(container_network_receive_bytes_total{{{sel}}}[{ri}]))', "{{name}} rx", ref="B")],
                   "Bps", {"h": 8, "w": 12, "x": 0, "y": 31}),
        timeseries(i(), "Container uptime",
                   "Seconds since each container started. A sudden drop means it restarted (crash or OOM kill).",
                   [target(f'max by (name) (time() - container_start_time_seconds{{{sel}}})', "{{name}}")], "s",
                   {"h": 8, "w": 12, "x": 12, "y": 31}, minv=0),
    ]
    variables = [
        {"name": "project", "label": "Compose project", "type": "constant", "hide": 2,
         "query": "devops-task", "current": {"text": "devops-task", "value": "devops-task"},
         "options": [{"selected": True, "text": "devops-task", "value": "devops-task"}]},
        {"name": "service", "label": "Service", "type": "query", "datasource": PROM,
         "query": {"query": 'label_values(container_last_seen{container_label_com_docker_compose_project="$project"}, '
                            'container_label_com_docker_compose_service)', "refId": "service"},
         "refresh": 2, "includeAll": True, "multi": True, "allValue": ".*",
         "current": {"selected": True, "text": "All", "value": "$__all"}, "sort": 1},
    ]
    write("containers-overview.json", dashboard(
        "containers-overview", "Containers - Overview",
        "Per-container CPU, memory (including usage relative to the configured limit) and network, from cAdvisor.",
        panels, variables, tags=["containers"]))


if __name__ == "__main__":
    application()
    host()
    containers()
    print(f"wrote dashboards to {OUT}")
