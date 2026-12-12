# Trivy gate fails a build with a CRITICAL vulnerability

To prove the gate is real, a throwaway draft PR ([#9](https://github.com/avsk-net/devops-task-service/pull/9), closed unmerged) swapped the runtime base image for `alpine:3.12` (end of life, known CRITICAL CVEs).

Failing run: https://github.com/avsk-net/devops-task-service/actions/runs/48936653777

| Step | Result |
|---|---|
| Build image (amd64) | success |
| Smoke test the built image | success (the image itself works) |
| Trivy report (HIGH and above, informational) | success (lists the findings: 1 CRITICAL in alpine 3.12.12) |
| **Trivy gate - fail on CRITICAL** | **failure** (`--severity CRITICAL --exit-code 1`) |

hadolint, golangci-lint, tests and coverage all passed on the same commit, so the pipeline was blocked by the vulnerability scan alone, not by an unrelated error. The same pipeline passes on `main` with the distroless base image (0 HIGH/CRITICAL findings).
