# Kubernetes deployment (local kind cluster)

The service runs on a local [kind](https://kind.sigs.k8s.io/) cluster, described with Kustomize. Everything below was run for real; the raw console output is in [`docs/evidence/kubernetes/`](../docs/evidence/kubernetes).

```
k8s/
├── base/                    environment-neutral manifests (no namespace, no host)
│   ├── serviceaccount.yaml  dedicated SA, token not mounted
│   ├── deployment.yaml      rolling update, probes, resources, security context, preStop
│   ├── service.yaml         ClusterIP :80 -> container port "http" (8080)
│   ├── ingress.yaml         networking.k8s.io/v1, class traefik
│   ├── hpa.yaml             autoscaling/v2, CPU 70%, min 2
│   ├── pdb.yaml             minAvailable 1
│   └── kustomization.yaml   + generated ConfigMap (hash suffix => config changes roll out)
├── overlays/
│   ├── staging/             namespace, host app.localtest.me, image tag, demo-only shortened timers
│   └── production/          3 replicas, more CPU/memory, zone spread, PDB 2, host, HPA 3-10
├── kind/
│   ├── cluster.yaml         single node, host ports 18088/18443 -> NodePorts 30080/30443
│   ├── traefik-values.yaml  ingress controller (Helm values)
│   └── metrics-server/      pinned v0.9.1 + kind-only --kubelet-insecure-tls
├── scripts/                 kind-up, kind-down, create-secret, demo-*, validate
├── secret.example.yaml      placeholder only; NOT in any kustomization
└── .trivyignore.yaml        one documented false-positive suppression
```

## Run it

```bash
k8s/scripts/kind-up.sh                 # cluster, Traefik, metrics-server, images, Secret, app (about 4 min the first time)
curl http://app.localtest.me:18088/    # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
k8s/scripts/demo-rollout.sh            # zero-downtime update 1.0.0 -> 1.1.0, then rollout undo
k8s/scripts/demo-bad-rollout.sh        # failed rollout (bad image) and recovery
k8s/scripts/demo-hpa.sh                # CPU load -> scale out -> scale in (about 6 min)
k8s/scripts/demo-port-forward.sh       # the no-Ingress alternative
k8s/scripts/validate.sh                # kubeconform, server dry-run, trivy config, live securityContext
k8s/scripts/kind-down.sh               # delete the cluster
```

Prerequisites: Docker, kind, kubectl, helm. Every script pins `--context kind-devops-task`, so it can never act on another cluster, and every script accepts `EVIDENCE_DIR=...` to also save its output.

`*.localtest.me` is public wildcard DNS that resolves to 127.0.0.1, so no `/etc/hosts` edit is needed. (It also returns `::1`; kind publishes IPv4 only and curl falls back automatically. The demo scripts use `curl --resolve` so they work without DNS.) Host ports 18088/18443 are used instead of 80/443/8080 because those are often taken on a developer machine.

**Image handling on kind.** `kind-up.sh` builds the repo `Dockerfile` twice, `--build-arg VERSION=1.0.0` and `1.1.0`, tags `devops-task-service:1.0.0` / `:1.1.0` and runs `kind load docker-image` (there is no registry, and nothing is pushed). Because `GET /` returns the build-time version, a rollout is visible in the response body. On EKS the image comes from ECR (see the last section).

## Design decisions

### Ingress controller: Traefik (pinned), not ingress-nginx
The community `kubernetes/ingress-nginx` repository is **archived** (read-only; last push 2026-03-23) after its retirement announcement, so it receives no security fixes and is a poor choice for new work. Traefik is actively released (v3.8.x as of this work), runs fine on kind as a single NodePort Service, and reads the same standard `networking.k8s.io/v1` Ingress, so the manifest in `base/ingress.yaml` is controller-neutral. Pinned to Helm chart `traefik/traefik` **43.1.0** (Traefik v3.8.0). Gateway API would be the forward-looking alternative; plain Ingress was kept because the task asks for it and it is what ALB/other controllers understand today.

### Deployment and rolling update
| Setting | Value | Why |
|---|---|---|
| `replicas` | 2 | one pod can be replaced or lost while another serves |
| `strategy` | RollingUpdate, `maxSurge: 1`, `maxUnavailable: 0` | a new pod must be Ready before any old pod is removed: capacity never drops |
| `minReadySeconds` | 5 | a new pod must stay Ready 5s before it counts, catching start-then-crash pods |
| `revisionHistoryLimit` | 10 | ten old ReplicaSets kept as `rollout undo` targets |
| `progressDeadlineSeconds` | 120 (staging 60, demo only) | no progress for this long marks the rollout failed. Old pods keep serving; Kubernetes does **not** roll back by itself, CI/CD or a human reacts to the failed `rollout status` |
| `terminationGracePeriodSeconds` | 30 | preStop 5s + app drain (`SHUTDOWN_TIMEOUT` 10s) = 15s, doubled for margin |
| `kubernetes.io/change-cause` | annotation | makes `kubectl rollout history` meaningful |

**preStop `sleep: 5` (native action).** When a pod is deleted, endpoint removal and SIGTERM happen concurrently, so the ingress controller can still route to a pod that has begun shutting down. The 5s pause keeps the pod serving while the removal propagates; then SIGTERM starts the app's own graceful drain. The native `lifecycle.preStop.sleep` is used because the distroless image has **no shell and no `sleep` binary**: an `exec: ["sleep","5"]` hook would fail with `FailedPreStopHook` and delay nothing. I did not run a with/without comparison, so the 5s is a conservative, standard value rather than a measured minimum.

**Probes** (all `GET /health`, executed by the kubelet, so the image needs no curl):
- `startupProbe` (2s period, 15 failures = 30s budget): gives a slow start room so `livenessProbe` can be strict without guessing an `initialDelaySeconds`. The Go binary starts in milliseconds; this is cheap insurance.
- `readinessProbe` (5s period, 2 failures): decides whether the pod is in the Service endpoints. Failure removes it from traffic (about 10s), it does not restart it.
- `livenessProbe` (10s period, 3 failures = 30s): restarts a wedged process. Deliberately slower than readiness so a briefly slow or throttled pod is taken out of rotation first and only restarted if it stays dead.
- `/health` is a shallow check, which is right for this app (no dependencies). With a database you would keep liveness shallow and make readiness (or a separate `/ready`) check the dependency, so a database blip drains traffic instead of restarting every pod.

**Spreading.** `topologySpreadConstraints` on `kubernetes.io/hostname`, `maxSkew: 1`, `ScheduleAnyway` (soft). This is the modern replacement for pod anti-affinity: it expresses "spread evenly" rather than "never co-locate", and soft means a single-node kind cluster (or a degraded real cluster) still schedules. On the single-node demo cluster it cannot actually separate pods; that needs 2+ nodes, which I skipped to keep the workstation light. The production overlay adds a zone constraint.

**PodDisruptionBudget** `minAvailable: 1` (production 2) limits *voluntary* disruption (node drains, upgrades, autoscaler consolidation). It does not govern rolling updates (that is `maxUnavailable: 0`) or node crashes.

### Resources
`requests: 50m CPU / 64Mi`, `limits: 250m CPU / 128Mi`. Idle usage measured with `kubectl top` is 1-7m CPU and 2-7Mi memory, so the requests are small but real; the memory limit matches the compose file (128M). The request is also the HPA's 100%. Production: 100m/128Mi requests, 500m/256Mi limits.

### HPA (autoscaling/v2, CPU)
`min 2`, `max 5` in staging (6 in base, 10 in production), target **70% of the CPU request**. Utilization is computed against the request, which is why requests are mandatory (without them the HPA shows `<unknown>`). 70% leaves about 30% headroom for traffic that arrives while new pods start (10-15s), without the waste and flapping of a very low target. Scale-up is fast (up to +2 pods per 30s, no stabilization); scale-down is slow (one pod per 60s after a stabilization window) to avoid oscillation. The window is Kubernetes' default **300s** in base and production; the **staging overlay lowers it to 60s for the demo only**, so scale-in is visible in minutes. `metrics-server` is required: pinned to v0.9.1 with `--kubelet-insecure-tls`, **a kind-only flag**, because kind kubelets use self-signed certificates. Do not use it on EKS/GKE/AKS.

### Security context
Pod: `runAsNonRoot: true`, `runAsUser/Group: 65532` (the image's own user), `seccompProfile: RuntimeDefault`. Container: `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities.drop: [ALL]`. No volumes are needed because the app writes nothing. A dedicated ServiceAccount with `automountServiceAccountToken: false` (the app never calls the API), and `enableServiceLinks: false`. The namespaces carry Pod Security Admission labels `restricted` (enforce/warn/audit): the cluster itself rejects non-compliant pods, which `validate.sh` demonstrates.

### Configuration and Secrets
- **ConfigMap**: generated by Kustomize (`PORT`, `LOG_LEVEL`, `APP_ENV`, `SHUTDOWN_TIMEOUT`). The generated name has a content hash, so editing a value changes the pod template and triggers a normal rolling update (and is undoable with `rollout undo`). A hand-written ConfigMap would silently not restart pods.
- **Secret**: **no secret value is in git.** The Secret `app-secrets` is created out-of-band by `k8s/scripts/create-secret.sh` from the `APP_API_TOKEN` environment variable (a random value is generated if unset; it is never printed and is passed via process substitution so it does not appear in `ps`). The repo holds only `k8s/secret.example.yaml` with a placeholder, deliberately outside every `kustomization.yaml` so `kubectl apply -k` cannot deploy or leak it.
- **Honest note:** the demo app does not read `API_TOKEN`. The `env` entry in the Deployment (`secretKeyRef`, `optional: true`) is a clearly labelled **placeholder** that demonstrates the wiring; `optional: true` lets pods start when the Secret is absent. Env vars are read at container start, so rotating a Secret needs `kubectl rollout restart`.
- Production options, in order of preference: **External Secrets Operator** syncing from **AWS Secrets Manager** (or SSM Parameter Store) using IRSA/Pod Identity, so the source of truth is in AWS with audit and rotation; **Sealed Secrets** (encrypted `SealedSecret` committed to git, decrypted only by the in-cluster controller); **SOPS** (+ KMS) for encrypted-in-git files applied by a GitOps tool. Also enable EKS envelope encryption of Secrets with a KMS key, since a base64 Secret is not encryption.

## Evidence (real runs)

All requests go through the real ingress (host port 18088 -> Traefik -> Service -> pods) from 4 parallel bash+curl loops, about 44 requests/s total. Each request is logged with HTTP status, curl exit code and the `version` in the response body.

| Demo | Requests | HTTP 200 | Failed / transport errors | Versions served | Evidence |
|---|---|---|---|---|---|
| Rolling update 1.0.0 -> 1.1.0 | 1115 | 1115 | 0 / 0 | both during the roll, then only 1.1.0 | [`rolling-update.txt`](../docs/evidence/kubernetes/rolling-update.txt) |
| `rollout undo` back to 1.0.0 | 1112 | 1112 | 0 / 0 | both during the undo, then only 1.0.0 | [`rollback.txt`](../docs/evidence/kubernetes/rollback.txt) |
| Failed rollout (bad tag) then undo | 3076 | 3076 | 0 / 0 | 1.0.0 only (old pods served throughout) | [`failed-rollout.txt`](../docs/evidence/kubernetes/failed-rollout.txt) |
| HPA under load | n/a | fortio: 1,398,880 calls, 100% 200 | n/a | 2 -> 4 -> 5 -> 4 -> 3 -> 2 replicas | [`hpa-scale.txt`](../docs/evidence/kubernetes/hpa-scale.txt) |
| Validation | | | | | [`validation.txt`](../docs/evidence/kubernetes/validation.txt) |
| Port-forward | | | | | [`port-forward.txt`](../docs/evidence/kubernetes/port-forward.txt) |

- **Rolling update.** The served version flips gradually between t=8.1s and t=19.9s (both versions answer while the roll progresses; with `maxSurge 1 / maxUnavailable 0` the new pod is added first, then the old one is removed). The per-second timeline in the file shows no second with a failed request, including the seconds when the old pods are in their preStop/drain.
- **Rollback.** `kubectl rollout history` before and after shows meaningful change-causes. `rollout undo` reuses the old ReplicaSet (revision 1 becomes revision 3), and traffic moves back with the same zero-failure accounting.
- **Failed rollout.** `devops-task-service:9.9.9-does-not-exist` leaves the new pod in `ErrImagePull`/`ImagePullBackOff` and never Ready. The two old pods stay in service (`maxUnavailable: 0`), `kubectl rollout status` exits **1** with `exceeded its progress deadline` (`Progressing=False, reason=ProgressDeadlineExceeded`, `Available=True`), then `rollout undo` restores the previous ReplicaSet. No failed request at any point.
- **HPA.** CPU rose to about 495% of the request; the HPA went 2 -> 4 -> 5 (staging max), then after the load ended shrank one pod per minute, 5 -> 4 -> 3 -> 2, following the 60s staging window. The first scale-up lags the load by 30-40s: metrics-server scrapes every 15s and the HPA syncs every 15s. (A first run that also pulled the fortio image looked slower for that reason; the timer now starts after the load pod is Ready.)
- **Validation.** `kubectl kustomize` renders both overlays; `kubeconform -strict` (Kubernetes 1.36 schemas) passes 8/8 objects per overlay; `kubectl apply --dry-run=server` accepts both against the live cluster (production namespace created temporarily for the check, then removed); `trivy config` (0.77.0) reports no findings after one documented false-positive suppression (KSV-01010 treats the ConfigMap key `PORT` as sensitive, see `.trivyignore.yaml`); `kubectl get pod -o jsonpath` shows `runAsUser=65532`, `readOnlyRootFilesystem=true`, `allowPrivilegeEscalation=false`, capabilities `["ALL"]` dropped; and a non-compliant pod is rejected by Pod Security Admission.

### Port-forward alternative
Without an ingress controller, or to separate "app problem" from "ingress problem":

```bash
kubectl --context kind-devops-task -n devops-task-staging port-forward svc/devops-task-service 18090:80
curl http://127.0.0.1:18090/        # in another terminal
```

### Limitations and things not verified
- Single-node cluster: topology spread is configured but cannot be exercised; node-level failure and `PodDisruptionBudget` drain behaviour were not tested.
- The `production` overlay is rendered, schema-validated and server-dry-run only; it was never deployed. Its image reference, host (`app.example.com`) and ALB annotations are placeholders.
- No TLS locally (Traefik serves its default self-signed certificate on 18443).
- `kubectl set image` is used in the demo for clarity, so the live Deployment drifts from the overlay's `newTag` until it is bumped there; a later `kubectl apply -k` would re-assert the git version. In a real pipeline the tag change is a commit.
- The container's effective uid was verified from the pod spec, not from inside the container (the image has no shell).

## What changes for production on EKS

| Concern | Local (this repo) | EKS |
|---|---|---|
| Ingress | Traefik NodePort + kind port mapping | **AWS Load Balancer Controller** provisioning an ALB from the same Ingress (`ingressClassName: alb`, `alb.ingress.kubernetes.io/scheme`, `target-type: ip`, ACM certificate, health-check path `/health`, WAF). `target-type: ip` sends traffic straight to pod IPs, so keep the preStop pause and add the pod readiness gate (`elbv2.k8s.aws/pod-readiness-gate-inject`) so a rollout waits for ALB target health, plus a deregistration delay aligned with the grace period. External DNS for the host. |
| Secrets | Script-created Secret | **External Secrets Operator** + AWS Secrets Manager, authenticated by **IRSA** or **EKS Pod Identity** on the `devops-task-service` ServiceAccount (annotate it with the role ARN / create a Pod Identity association); least-privilege IAM role scoped to this secret; KMS envelope encryption of etcd Secrets. |
| Image | `kind load` of a local tag | Pulled from **ECR** (the registry created in `terraform/bootstrap`), referenced by an immutable **digest** (`images:` with `newName` + `digest:`), tags immutable in ECR, signature/scan gate in CI. The node role pulls via ECR permissions; no pull secret. `imagePullPolicy: IfNotPresent` is safe with digests. |
| Nodes and scaling | One node | Managed node groups across 3 AZs. **Karpenter** (or Cluster Autoscaler) adds nodes when the HPA's new pods are Pending, and consolidates them while respecting the PDB. |
| Spread | Soft hostname spread | Hostname **and zone** constraints (the production overlay already adds zone), so an AZ outage leaves capacity; consider `DoNotSchedule` for zone once there are enough nodes. |
| Availability during maintenance | PDB 1 | PDB sized to replicas (2 of 3 here) so node drains/upgrades proceed one pod at a time. |
| Network | Flat network | **NetworkPolicy** default-deny in the namespace; allow ingress only from the ALB/ingress controller on 8080 and egress only to DNS (and Prometheus scrape if used). Requires a policy engine: VPC CNI network policy support or Cilium. |
| Pod hardening | PSA `restricted` on the namespace | Same label (already in the overlays), plus admission policy (Kyverno/Gatekeeper) to require digests, non-root and resource limits cluster-wide. |
| metrics-server | with `--kubelet-insecure-tls` (kind only) | Stock manifest or the EKS add-on, **without** that flag. |
| Delivery | `kubectl apply -k` by script | GitOps (Argo CD / Flux) or a CI job with OIDC; omit `replicas` from the Deployment so the HPA is the only owner; progressive delivery (Argo Rollouts) if automatic rollback on failed analysis is wanted, since a plain Deployment never rolls back by itself. |
| Observability | none in cluster | The app already exposes `/metrics` and JSON logs; scrape via ServiceMonitor (Prometheus Operator / Amazon Managed Prometheus) and ship logs with Fluent Bit or Alloy. |
