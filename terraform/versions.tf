terraform {
  required_version = ">= 1.10.0" # `use_lockfile` (native S3 state locking)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Partial configuration: the bucket and key are supplied at `terraform init`
  # time (see environments/*.backend.hcl and the README) so the same code can
  # serve staging and production with fully separate state files.
  backend "s3" {
    encrypt      = true
    use_lockfile = true # S3 conditional writes: no DynamoDB table required
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
