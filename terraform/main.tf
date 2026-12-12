data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

# The shared repository is created by the bootstrap stack.
data "aws_ecr_repository" "app" {
  name = var.project
}

# Default VPC is acceptable for this task (see README for the production VPC
# design). Pick the first default subnet deterministically.
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

data "aws_ssm_parameter" "ami" {
  name = var.ami_ssm_parameter
}

locals {
  name           = "${var.project}-${var.environment}"
  log_group_name = "/${var.project}/${var.environment}/app"
  subnet_id      = sort(data.aws_subnets.default.ids)[0]
}
