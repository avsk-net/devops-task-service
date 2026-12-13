# CI/CD

Four workflows under `.github/workflows/`:

| Workflow | Trigger | What it does |
|---|---|---|
| `pr.yml` | every pull request | lint (gofmt, golangci-lint, hadolint, shellcheck, actionlint), unit tests with `-race` and an 80% coverage gate, script tests, Terraform fmt/validate/IaC scan/emulator apply, observability config checks, image build + smoke test + **Trivy gate (fails on CRITICAL)** |
| `release.yml` | push to `main` | build multi-arch image once, push, SBOM + provenance, Cosign signature, Trivy gate on the published digest, then deploy to **staging** |
| `promote.yml` | manual (`workflow_dispatch`) | promote an existing tag to **production** after approval; nothing is rebuilt |
| `deploy.yml` | called by the two above | SSM deploy, smoke test, automatic rollback |

## Secrets and variables

**No secrets are required.** Registry and cloud access use short-lived OIDC/`GITHUB_TOKEN` credentials; there are no access keys, passwords or tokens to store.

Repository **variables** (Settings -> Secrets and variables -> Actions -> Variables):

| Variable | Example | Purpose |
|---|---|---|
| `AWS_DEPLOY_ENABLED` | `true` | Switch for the AWS legs (ECR push, deploy). Unset = images still build, sign and publish to GHCR and the deploy jobs are skipped |
| `AWS_ROLE_ARN` | `arn:aws:iam::<account>:role/devops-task-github-deploy` | Role assumed through OIDC (output of the Terraform bootstrap stack) |
| `AWS_REGION` | `ap-southeast-1` | Region of ECR and the instances |
| `ECR_REPOSITORY` | `devops-task` | Optional, this is the default |

GitHub **environments** `staging` and `production` are configured (evidence: `docs/evidence/github/protection-and-environments.txt`). Both deploy only from `main`. `production` has a **required reviewer**, so a promotion waits for an explicit approval. The reviewer is the repository owner, so this is a manual pause, not a second pair of eyes; add a second reviewer when the team grows. The gate fires only when deploy is enabled (`AWS_DEPLOY_ENABLED=true`), so it is configured but not yet exercised. The environment name is part of the OIDC subject (`repo:<owner>/<repo>:environment:production`) that the AWS role trusts, so only jobs running in those environments (or on `main`) can obtain AWS credentials. Pull requests never can.

Built-in, nothing to configure: `GITHUB_TOKEN` (push to GHCR, `packages: write`).

## Image tags

| Tag | Example | Use |
|---|---|---|
| `<semver>-<sha7>` | `1.0.0-a1b2c3d` | the immutable release tag; what is deployed |
| `<sha7>` | `a1b2c3d` | find the image from a commit |

The semantic version comes from the `VERSION` file (validated in PRs, bumped in the PR that changes behaviour). `latest` is deliberately not published. ECR tags are immutable.

## Verify what was published

```bash
cosign verify ghcr.io/avsk-net/devops-task-service@<digest> \
  --certificate-identity-regexp '^https://github.com/avsk-net/devops-task-service/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
docker buildx imagetools inspect ghcr.io/avsk-net/devops-task-service:<tag>   # platforms, SBOM, provenance
```

## Rollback

- Automatic: `deploy-app` on the host restarts the previous image if the new one fails its smoke test; the pipeline then reports the deploy as failed. A second, external smoke test from the runner triggers `deploy-app rollback` if the public endpoint is unhealthy.
- Manual: re-run `promote.yml` with an older tag, or `aws ssm send-command ... "deploy-app rollback"`.
