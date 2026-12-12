#!/usr/bin/env bash
# Bring up the whole local environment:
#   kind cluster -> Traefik ingress -> metrics-server -> app images -> Secret -> app
# Idempotent: safe to re-run. Requires docker, kind, kubectl, helm and internet access.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "$0")/common.sh"
need docker kind kubectl helm curl

# 0. Preflight: the host ports must be free (only if the cluster is not ours already).
if ! grep -qx "$CLUSTER" < <(kind get clusters 2>/dev/null); then
  for p in "$HTTP_PORT" "$HTTPS_PORT"; do
    if grep -qE "[:.]${p}$" < <(ss -ltn 2>/dev/null | awk '{print $4}'); then
      echo "host port ${p} is already in use; free it or change k8s/kind/cluster.yaml" >&2
      exit 1
    fi
  done
fi

# 1. Cluster (single control-plane node; ports published per k8s/kind/cluster.yaml).
if grep -qx "$CLUSTER" < <(kind get clusters 2>/dev/null); then
  echo ">> kind cluster '${CLUSTER}' already exists, reusing it"
else
  echo ">> creating kind cluster '${CLUSTER}'"
  kind create cluster --config k8s/kind/cluster.yaml --wait 120s
fi

# 2. Ingress controller: Traefik, chart version pinned.
echo ">> installing Traefik ${TRAEFIK_CHART_VERSION}"
helm upgrade --install traefik traefik \
  --repo https://traefik.github.io/charts \
  --version "$TRAEFIK_CHART_VERSION" \
  --namespace traefik --create-namespace \
  --values k8s/kind/traefik-values.yaml \
  --wait --timeout 5m

# 3. metrics-server (release pinned in the kustomization; kind-only TLS flag).
echo ">> installing metrics-server (pinned, with the kind-only --kubelet-insecure-tls)"
kubectl apply -k k8s/kind/metrics-server
kubectl -n kube-system rollout status deployment/metrics-server --timeout=180s

# 4. App images: the same Dockerfile built twice, differing only in VERSION, so
#    a rollout visibly changes what GET / returns. They are loaded straight into
#    the kind node because there is no registry (on EKS the image comes from ECR).
for v in 1.0.0 1.1.0; do
  echo ">> building ${IMAGE}:${v}"
  docker build --quiet --build-arg VERSION="$v" -t "${IMAGE}:${v}" .
  kind load docker-image "${IMAGE}:${v}" --name "$CLUSTER"
done

# 5. Namespace first (with its Pod Security labels), then the Secret, then the
#    app, so the pods find the Secret the first time they start.
kubectl apply -f k8s/overlays/staging/namespace.yaml
"$SCRIPT_DIR/create-secret.sh" "$NS"

# 6. The application.
kubectl apply -k k8s/overlays/staging
kubectl -n "$NS" rollout status deployment/"$DEPLOY" --timeout=180s

echo
kubectl -n "$NS" get deploy,pods,svc,ingress,hpa
echo
echo "Ready: curl http://${HOST}:${HTTP_PORT}/   (or: curl --resolve ${HOST}:${HTTP_PORT}:127.0.0.1 ...)"
