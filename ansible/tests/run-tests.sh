#!/usr/bin/env bash
# run-tests.sh - reproduce every check for the Ansible deliverable from a clean
# checkout. Only Docker is required (no Ansible on the host). Needs internet
# access for image pulls, pip and Galaxy.
#
#   ansible/tests/run-tests.sh              # lint + syntax + both converge tests
#   ansible/tests/run-tests.sh lint         # only lint and syntax-check
#   ansible/tests/run-tests.sh debian       # only the debian:12 convergence
#   ansible/tests/run-tests.sh amazonlinux  # only the amazonlinux:2023 convergence
#
# Evidence (command first, exit code last) is written to docs/evidence/ansible/
# unless EVIDENCE_DIR is set. Containers are unprivileged, named ansible-test-*,
# removed on exit, and the repo is mounted read-only.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
# shellcheck source=/dev/null
# shellcheck source=/dev/null
. "$HERE/versions.env"
EVIDENCE_DIR=${EVIDENCE_DIR:-$REPO/docs/evidence/ansible}
TOOLS_IMAGE=ansible-test-tools:${ANSIBLE_CORE_VERSION}-${ANSIBLE_LINT_VERSION}
TARGET=${1:-all}
mkdir -p "$EVIDENCE_DIR"

# Modest resources: other workloads share this machine.
LIMITS=(--memory 1g --cpus 1)
STARTED=()
# shellcheck disable=SC2329  # invoked through the EXIT trap
cleanup() { for c in "${STARTED[@]:-}"; do [ -n "$c" ] && docker rm -f "$c" >/dev/null 2>&1; done; }
trap cleanup EXIT

# evidence FILE "display command" cmd... : first line the command, then its
# combined output, last line the exit code. Returns the command's exit code.
evidence() {
  local file=$1 shown=$2 rc
  shift 2
  { printf '$ %s\n' "$shown"; "$@" 2>&1; rc=$?; printf '\nexit code: %s\n' "$rc"; } >"$EVIDENCE_DIR/$file"
  rc=$(tail -n 1 "$EVIDENCE_DIR/$file" | sed 's/exit code: //')
  printf '%-28s exit %s\n' "$file" "$rc"
  return "$rc"
}

FAIL=0

run_lint() {
  docker build -q -f "$HERE/Dockerfile" \
    --build-arg BASE_IMAGE="$TOOLS_BASE_IMAGE" \
    --build-arg ANSIBLE_CORE_VERSION="$ANSIBLE_CORE_VERSION" \
    --build-arg ANSIBLE_LINT_VERSION="$ANSIBLE_LINT_VERSION" \
    -t "$TOOLS_IMAGE" "$HERE/.." >/dev/null || { echo "tools image build failed"; FAIL=1; return; }
  # The repo is read-only: work on a copy in /tmp (ansible-lint writes a cache).
  local prep='rm -rf /tmp/w && mkdir /tmp/w && cp -r /repo/ansible /repo/scripts /tmp/w/ && cd /tmp/w/ansible'
  local name=ansible-test-lint
  STARTED+=("$name")
  evidence lint.txt "ansible-lint (v${ANSIBLE_LINT_VERSION}, profile production, in ${TOOLS_IMAGE})" \
    docker run --rm --name "$name" "${LIMITS[@]}" -v "$REPO:/repo:ro" "$TOOLS_IMAGE" \
    sh -c "$prep && ansible-lint --version && ansible-lint -p site.yml" || FAIL=1
  name=ansible-test-syntax
  STARTED+=("$name")
  evidence syntax-check.txt "ansible-playbook -i tests/inventory.ini site.yml --syntax-check (ansible-core ${ANSIBLE_CORE_VERSION})" \
    docker run --rm --name "$name" "${LIMITS[@]}" -v "$REPO:/repo:ro" "$TOOLS_IMAGE" \
    sh -c "$prep && ansible --version | head -1 && ansible-playbook -i tests/inventory.ini site.yml --syntax-check" || FAIL=1
}

run_converge() { # run_converge short-name image evidence-file
  local name=ansible-test-$1
  STARTED+=("$name")
  evidence "$3" "docker run --rm --name $name --memory 1g --cpus 1 -v <repo>:/repo:ro $2 bash /repo/ansible/tests/converge-in-container.sh" \
    docker run --rm --name "$name" "${LIMITS[@]}" -v "$REPO:/repo:ro" "$2" \
    bash /repo/ansible/tests/converge-in-container.sh || FAIL=1
}

case "$TARGET" in all | lint) run_lint ;; esac
case "$TARGET" in all | debian) run_converge debian "$DEBIAN_IMAGE" converge-debian.txt ;; esac
case "$TARGET" in all | amazonlinux) run_converge amazonlinux "$AMAZONLINUX_IMAGE" converge-amazonlinux.txt ;; esac

# idempotency.txt: the second-run recaps pulled out of the convergence logs.
if [ "$TARGET" = all ]; then
  {
    echo '$ grep IDEMPOTENCY docs/evidence/ansible/converge-*.txt   # second-run recaps'
    for f in converge-debian.txt converge-amazonlinux.txt; do
      echo "--- $f"
      grep -E '^(Container OS|IDEMPOTENCY|PASS: second run|FAIL: second run|ALL CHECKS|[0-9]+ CHECK)' "$EVIDENCE_DIR/$f"
      # The full recap block of the idempotency run.
      awk '/^==== Run 2/{f=1} f&&/PLAY RECAP/{p=1} p{print} p&&/^localhost/{exit}' "$EVIDENCE_DIR/$f"
    done
    printf '\nexit code: %s\n' "$FAIL"
  } >"$EVIDENCE_DIR/idempotency.txt"
fi

echo
[ "$FAIL" -eq 0 ] && echo "ALL TESTS PASSED" || echo "SOME TESTS FAILED"
exit "$FAIL"
