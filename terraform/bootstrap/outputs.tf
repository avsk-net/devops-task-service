output "state_bucket" {
  description = "Bucket to pass as -backend-config=bucket=... when initialising the environments."
  value       = aws_s3_bucket.state.bucket
}

output "ecr_repository_url" {
  description = "Registry path the pipeline pushes to."
  value       = aws_ecr_repository.app.repository_url
}

output "ecr_repository_name" {
  value = aws_ecr_repository.app.name
}

output "github_deploy_role_arn" {
  description = "Set this as the AWS_ROLE_ARN repository variable in GitHub."
  value       = aws_iam_role.github_deploy.arn
}

output "region" {
  value = var.region
}
