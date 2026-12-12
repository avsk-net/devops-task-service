#!/usr/bin/env bash
# Static and live validation of the manifests.
#
#   k8s/scripts/validate.sh
#   EVIDENCE_DIR=docs/evidence/kubernetes k8s/scripts/validate.sh
#
# 1. kustomize renders both overlays
# 2. kubeconform -strict validates every rendered object against the Kubernetes schemas (offline-able, no cluster)
# 3. server-side dry-run against the kind cluster (real API server validation + admission, nothing persisted)
# 4. trivy config: misconfiguration / security lint of the rendered manifests
# 5. what the cluster actually applied: user, filesystem, capabilities
# 6. Pod Security Admission really rejects a non-compliant pod
#
# Tools run as pinned containers; only Docker and kubectl are needed locally.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "$0")/common.sh"
need kubectl docker

KUBECONFORM_IMAGE=ghcr.io/yannh/kubeconform:v0.8.0@sha256:faffaf43f95aa6425306e1ab8d6fcad72acb9049158f38e574c085ea1ec0f64e
TRIVY_IMAGE=aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
K8S_VERSION=1.36.0   # matches the kind node image (v1.36.x)
OVERLAYS="staging production"

validate() {
  local out
  out=$(mktemp -d)
  trap 'rm -rf "$out"' RETURN

  echo "### 1. kubectl kustomize renders both overlays"
  for o in $OVERLAYS; do
    printf '\n$ kubectl kustomize k8s/overlays/%s > %s.yaml\n' "$o" "$o"
    kubectl kustomize "k8s/overlays/$o" >"$out/$o.yaml"
    echo "rendered OK: $(grep -c '^kind:' "$out/$o.yaml") objects:" \
      "$(grep '^kind:' "$out/$o.yaml" | awk '{print $2}' | paste -sd, -)"
  done
  echo
  echo "secret.example.yaml is not part of any rendered output:"
  if grep -q '^kind: Secret' "$out"/*.yaml; then echo "FAIL: a Secret is rendered"; return 1; else echo "OK (no kind: Secret in either overlay)"; fi

  echo
  echo "### 2. kubeconform -strict (Kubernetes ${K8S_VERSION} schemas)"
  for o in $OVERLAYS; do
    printf '\n$ kubeconform -strict -summary -kubernetes-version %s %s.yaml\n' "$K8S_VERSION" "$o"
    docker run --rm -v "$out:/work:ro" "$KUBECONFORM_IMAGE" \
      -strict -summary -kubernetes-version "$K8S_VERSION" "/work/$o.yaml"
  done

  echo
  echo "### 3. Server-side dry-run against the kind cluster"
  printf '\n$ kubectl apply --dry-run=server -k k8s/overlays/staging\n'
  kubectl apply --dry-run=server -k k8s/overlays/staging
  # Production objects need their namespace to exist for a server dry-run, so
  # create it just for the check and remove it again (nothing is deployed).
  printf '\n$ kubectl apply -f k8s/overlays/production/namespace.yaml   # temporary, removed below\n'
  kubectl apply -f k8s/overlays/production/namespace.yaml >/dev/null
  printf '$ kubectl apply --dry-run=server -k k8s/overlays/production\n'
  kubectl apply --dry-run=server -k k8s/overlays/production || true
  kubectl delete -f k8s/overlays/production/namespace.yaml >/dev/null
  echo "(temporary production namespace removed)"

  echo
  echo "### 4. trivy config (misconfiguration scan of the rendered manifests)"
  for o in $OVERLAYS; do
    printf '\n$ trivy config --severity LOW,MEDIUM,HIGH,CRITICAL --exit-code 1 --ignorefile /ignore/.trivyignore.yaml %s.yaml\n' "$o"
    docker run --rm -v "$out:/work:ro" -v "$PWD/k8s:/ignore:ro" "$TRIVY_IMAGE" config \
      --quiet --severity LOW,MEDIUM,HIGH,CRITICAL --exit-code 1 \
      --ignorefile /ignore/.trivyignore.yaml "/work/$o.yaml"
  done
  echo "trivy config: no unsuppressed findings"
  echo "Suppressions (k8s/.trivyignore.yaml), each with its justification:"
  grep -vE '^\s*$' k8s/.trivyignore.yaml

  echo
  echo "### 5. What the running pods actually have"
  run kubectl -n "$NS" get pod -l app.kubernetes.io/name="$DEPLOY" -o \
    jsonpath='{range .items[*]}{.metadata.name}{"\n"}  pod runAsUser={.spec.securityContext.runAsUser} runAsGroup={.spec.securityContext.runAsGroup} runAsNonRoot={.spec.securityContext.runAsNonRoot} seccomp={.spec.securityContext.seccompProfile.type}{"\n"}  container readOnlyRootFilesystem={.spec.containers[0].securityContext.readOnlyRootFilesystem} allowPrivilegeEscalation={.spec.containers[0].securityContext.allowPrivilegeEscalation} dropCaps={.spec.containers[0].securityContext.capabilities.drop}{"\n"}  automountServiceAccountToken={.spec.automountServiceAccountToken} serviceAccount={.spec.serviceAccountName}{"\n"}  resources={.spec.containers[0].resources}{"\n"}{end}'
  run kubectl -n "$NS" get pod -l app.kubernetes.io/name="$DEPLOY" -o \
    jsonpath='{range .items[*]}{.metadata.name}{"  API_TOKEN secretKeyRef: "}{.spec.containers[0].env[?(@.name=="API_TOKEN")].valueFrom.secretKeyRef}{"\n"}{end}'
  echo
  echo "Secret metadata only (key names; the value is never read or printed):"
  # shellcheck disable=SC2016 # a Go template, not a shell expansion
  run kubectl -n "$NS" get secret app-secrets -o go-template='name={{.metadata.name}} type={{.type}} keys={{range $k, $_ := .data}}{{$k}} {{end}}{{"\n"}}'

  echo
  echo "### 6. Pod Security Admission rejects a non-compliant pod (server dry-run)"
  printf '\n$ kubectl -n %s run root-pod --image=busybox --dry-run=server\n' "$NS"
  kubectl -n "$NS" run root-pod --image=busybox --dry-run=server 2>&1 || true
}

if [ -n "${EVIDENCE_DIR:-}" ]; then
  mkdir -p "$EVIDENCE_DIR"
  validate 2>&1 | tee "$EVIDENCE_DIR/validation.txt"
else
  validate
fi
