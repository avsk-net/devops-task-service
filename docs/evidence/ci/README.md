# CI/CD evidence

| Evidence | Where |
|---|---|
| Pull-request pipeline (lint, test, coverage, hadolint, shellcheck, Terraform, Trivy gate) | e.g. https://github.com/avsk-net/devops-task-service/actions/runs/48931157338 (PR #2) |
| Release run on push to `main`: multi-arch build, GHCR push, SBOM/provenance, Cosign, Trivy | https://github.com/avsk-net/devops-task-service/actions/runs/48936360554 |
| Multi-arch manifest (amd64 + arm64) and tags `<semver>-<sha7>`, `<sha7>` | [image-manifest.txt](image-manifest.txt) |
| Signature verification | [cosign-verify.txt](cosign-verify.txt) |
| Trivy gate failing on a CRITICAL vulnerability | see `trivy-gate-failure.md` (added with the demonstration PR) |
| EC2 deploy + automatic rollback | [../ec2-deploy/](../ec2-deploy/) (local registry test); AWS run evidence is added once an AWS account is available |

GitHub keeps workflow logs for 90 days, so the screenshots/text in this folder are the durable copy.
