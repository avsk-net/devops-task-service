#!/usr/bin/env bash
#
# Offline apply test: runs the REAL Terraform code (bootstrap + staging +
# production) against `moto`, an open-source AWS API emulator, then inspects
# what was created and destroys it again.
#
# This is NOT a substitute for a real AWS apply (an emulator does not enforce
# IAM, run user-data or boot instances); it proves the code plans, applies,
# destroys cleanly and creates the resources with the intended attributes.
#
# Needs: docker, terraform, aws-cli. Run from the repository root.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
work="$(mktemp -d)"
port="${MOTO_PORT:-15001}"
endpoint="http://127.0.0.1:${port}"
name=terraform-moto-test

cleanup() { docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=ap-southeast-1
export TF_IN_AUTOMATION=1
aws_() { aws --endpoint-url "$endpoint" "$@"; }
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; exit 1; }
expect() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi; }
step() { printf '\n== %s\n' "$*"; }

step "Start moto on ${endpoint}"
docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" -e MOTO_IAM_LOAD_MANAGED_POLICIES=true -p "127.0.0.1:${port}:5000" motoserver/moto:latest >/dev/null
for _ in $(seq 1 30); do curl -fsS "${endpoint}/moto-api/" >/dev/null 2>&1 && break; sleep 1; done

# Work on a copy so the override file never lands in the repository.
mkdir -p "$work/terraform" "$work/deploy"
cp -R "$root/terraform/." "$work/terraform/"
cp -R "$root/deploy/." "$work/deploy/"
rm -rf "$work/terraform/tests"

write_override() {
  cat >"$1/moto_override.tf" <<OVERRIDE
provider "aws" {
  region                      = "ap-southeast-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
  s3_use_path_style           = true
  endpoints {
    s3  = "${endpoint}"
    iam = "${endpoint}"
    ec2 = "${endpoint}"
    ecr = "${endpoint}"
    ssm = "${endpoint}"
    sts = "${endpoint}"
    kms = "${endpoint}"
    cloudwatchlogs = "${endpoint}"
  }
  default_tags {
    tags = { Project = var.project, Environment = "emulator", ManagedBy = "terraform" }
  }
}
OVERRIDE
}
# The bootstrap stack has no `environment` variable; give it its own override.
sed_boot() { sed -i 's/Environment = "emulator", //' "$1/moto_override.tf"; }

tf() { (cd "$1" && shift && terraform "$@" -no-color); }

step "bootstrap: init, validate, apply"
write_override "$work/terraform/bootstrap"; sed_boot "$work/terraform/bootstrap"
tf "$work/terraform/bootstrap" init -backend=false -input=false >/dev/null
tf "$work/terraform/bootstrap" validate
tf "$work/terraform/bootstrap" apply -auto-approve -input=false | tail -12

bucket="$(tf "$work/terraform/bootstrap" output -raw state_bucket)"
expect "state bucket exists" "$bucket" "$(aws_ s3api list-buckets --query "Buckets[?Name=='${bucket}'].Name | [0]" --output text)"
expect "state bucket versioning enabled" Enabled "$(aws_ s3api get-bucket-versioning --bucket "$bucket" --query Status --output text)"
expect "state bucket encrypted with a customer-managed KMS key" aws:kms "$(aws_ s3api get-bucket-encryption --bucket "$bucket" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text)"
key_id="$(aws_ kms list-aliases --query "Aliases[?AliasName=='alias/devops-task-tfstate'].TargetKeyId | [0]" --output text)"
expect "KMS key rotation enabled" True "$(aws_ kms get-key-rotation-status --key-id "$key_id" --query KeyRotationEnabled --output text)"
expect "state bucket blocks public ACLs" True "$(aws_ s3api get-public-access-block --bucket "$bucket" --query PublicAccessBlockConfiguration.BlockPublicAcls --output text)"
expect "ECR tags are immutable" IMMUTABLE "$(aws_ ecr describe-repositories --repository-names devops-task --query 'repositories[0].imageTagMutability' --output text)"
role_policy="$(aws_ iam get-role --role-name devops-task-github-deploy --query 'Role.AssumeRolePolicyDocument' --output json)"
case "$role_policy" in *"refs/heads/main"*) pass "OIDC trust is limited to main/environments";; *) fail "trust policy missing ref condition";; esac
case "$role_policy" in *"pull_request"*) fail "trust policy must not allow pull_request";; *) pass "pull requests cannot assume the deploy role";; esac

for env in staging production; do
  step "${env}: init, validate, apply"
  # One copy per environment => one local state file each (the S3 backend is
  # removed from the copy only; the repository code is untouched).
  d="$work/${env}"
  mkdir -p "$d"
  cp -R "$root/terraform/." "$d/"
  rm -rf "$d/tests" "$d/bootstrap"
  awk '/^  backend "s3" \{/ {skip=1} !skip {print} skip && /^  \}/ {skip=0}' "$d/versions.tf" >"$d/versions.tf.new" && mv "$d/versions.tf.new" "$d/versions.tf"
  write_override "$d"
  tf "$d" init -input=false >/dev/null
  tf "$d" validate
  tf "$d" apply -auto-approve -input=false -var-file="environments/${env}.tfvars" | tail -14

  sg="$(terraform -chdir="$d" output -raw security_group_id)"
  iid="$(terraform -chdir="$d" output -raw instance_id)"
  lg="$(terraform -chdir="$d" output -raw log_group_name)"

  ingress="$(aws_ ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[0].IpPermissions[].[IpProtocol,FromPort,ToPort]' --output text | tr '\n' ';')"
  expect "${env}: only tcp/80 ingress" "tcp	80	80;" "$ingress"
  egress="$(aws_ ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[0].IpPermissionsEgress[].[IpProtocol,FromPort,ToPort]' --output text | tr '\n' ';')"
  expect "${env}: only tcp/443 egress" "tcp	443	443;" "$egress"
  expect "${env}: IMDSv2 required" required "$(aws_ ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].MetadataOptions.HttpTokens' --output text)"
  want_ret="$(grep -E '^log_retention_days' "$d/environments/${env}.tfvars" | sed 's/[^0-9]*\([0-9]*\).*/\1/')"
  expect "${env}: log retention = ${want_ret} days" "$want_ret" "$(aws_ logs describe-log-groups --log-group-name-prefix "$lg" --query 'logGroups[0].retentionInDays' --output text)"
  expect "${env}: log group name" "/devops-task/${env}/app" "$lg"
  ud="$(aws_ ec2 describe-instance-attribute --instance-id "$iid" --attribute userData --query UserData.Value --output text | base64 -d)"
  case "$ud" in *"APP_ENV=${env}"*) pass "${env}: user-data carries APP_ENV=${env}";; *) fail "${env}: user-data missing APP_ENV";; esac
  case "$ud" in *AKIA*|*aws_secret*) fail "${env}: credentials found in user-data";; *) pass "${env}: no credentials in user-data";; esac
  # The instance role may only pull from the one repository and write one log group.
  pol="$(aws_ iam get-role-policy --role-name "devops-task-${env}-instance" --policy-name app --query PolicyDocument --output json)"
  expect "${env}: instance role has no wildcard actions" 0 "$(printf '%s' "$pol" | grep -c '"Action": "\*"' || true)"
done

step "destroy (proves clean teardown)"
for env in production staging; do
  tf "$work/${env}" destroy -auto-approve -input=false -var-file="environments/${env}.tfvars" | tail -2
done
tf "$work/terraform/bootstrap" destroy -auto-approve -input=false | tail -2
printf '\nAll emulator checks passed.\n'
