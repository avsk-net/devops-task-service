# Terraform

Two stacks, deliberately separate:

| Stack | Path | Purpose | State |
|---|---|---|---|
| bootstrap | `terraform/bootstrap` | Shared, once per account: S3 state bucket (versioned, KMS-encrypted, TLS-only), the ECR repository, the GitHub OIDC provider and the CI deploy role | local file (it creates the bucket the others use) |
| environment | `terraform/` | Per environment: security group, EC2 instance + least-privilege instance profile, CloudWatch log group | S3, one key per environment, native locking (`use_lockfile`) |

`staging` and `production` are the **same code** with different inputs
(`environments/<env>.tfvars`) and different state keys (`environments/<env>.backend.hcl`).

## What gets created

- **Network**: default VPC. Security group allows inbound **TCP 80 only**; outbound **TCP 443 only**. There is no SSH: the host is managed through SSM.
- **Compute**: one EC2 instance (Amazon Linux 2023, encrypted gp3 root, IMDSv2 required, hop limit 1). User-data installs Docker and the `deploy-app` tool, then optionally starts `initial_image`.
- **IAM (instance)**: SSM agent managed policy + pull from the one ECR repository + write to the one log group. No static keys anywhere.
- **IAM (CI)**: role assumable via GitHub OIDC only from `main` or the `staging`/`production` environments (never from pull requests); may push to the one ECR repository and run `AWS-RunShellScript` on instances tagged with this project.
- **Logs**: container stdout goes to CloudWatch Logs through Docker's `awslogs` driver; retention is explicit (7 days staging, 30 days production).

## Run it (needs an AWS account)

```bash
# 0. credentials: any standard mechanism (aws configure sso / env vars). Never commit keys.
export AWS_REGION=ap-southeast-1

# 1. one-time bootstrap
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap apply
terraform -chdir=terraform/bootstrap output          # note state_bucket and github_deploy_role_arn

# 2. tell GitHub (Settings -> Secrets and variables -> Actions -> Variables)
#    AWS_ROLE_ARN = <github_deploy_role_arn>, AWS_REGION = ap-southeast-1, AWS_DEPLOY_ENABLED = true

# 3. an environment (staging shown; production is identical with its own files)
BUCKET=$(terraform -chdir=terraform/bootstrap output -raw state_bucket)
terraform -chdir=terraform init \
  -backend-config=environments/staging.backend.hcl -backend-config="bucket=${BUCKET}"
terraform -chdir=terraform plan  -var-file=environments/staging.tfvars -out=staging.plan
terraform -chdir=terraform apply staging.plan

# switching environment: re-init with the other backend file (-reconfigure)

# 4. tear everything down when finished testing (order matters)
terraform -chdir=terraform destroy -var-file=environments/staging.tfvars
terraform -chdir=terraform/bootstrap destroy        # needs state_bucket_force_destroy=true if it holds state
```

The first application release is delivered by the CI pipeline (push to `main`), which calls `deploy-app` on the instance through SSM. To start the app straight from Terraform instead, pass `-var initial_image=<account>.dkr.ecr.<region>.amazonaws.com/devops-task:<tag>`.

## Test without an AWS account

```bash
terraform/tests/moto/run.sh
```

Applies bootstrap + both environments to [moto](https://github.com/getmoto/moto) (an AWS API emulator), asserts on the created resources (only port 80 in / 443 out, IMDSv2, log retention, KMS rotation, OIDC trust excludes pull requests, no credentials in user-data, ...) and destroys them. It runs in CI. **It is not a substitute for a real apply**: an emulator does not enforce IAM, run user-data or boot a machine. Real-account evidence is under `docs/evidence/terraform/` when available.

Static checks: `terraform fmt -check -recursive`, `terraform validate`, and `trivy config` (fails on HIGH/CRITICAL). Every suppressed finding carries a written justification next to the resource.
