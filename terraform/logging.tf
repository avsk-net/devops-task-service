#trivy:ignore:AWS-0017 -- logs are encrypted at rest with the AWS-managed key; the app logs no secrets or personal data (see README, Security Considerations). A CMK is the production upgrade.
resource "aws_cloudwatch_log_group" "app" {
  name              = local.log_group_name
  retention_in_days = var.log_retention_days
}
