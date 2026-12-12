variable "region" {
  description = "AWS region for the shared resources."
  type        = string
  default     = "ap-southeast-1"
}

variable "project" {
  description = "Project name, used as a prefix and as the Project tag."
  type        = string
  default     = "devops-task"
}

variable "github_repository" {
  description = "GitHub repository (owner/name) allowed to assume the CI role through OIDC."
  type        = string
  default     = "avsk-net/devops-task-service"
}

variable "github_environments" {
  description = "GitHub Actions environments allowed to deploy (they appear in the OIDC subject claim)."
  type        = list(string)
  default     = ["staging", "production"]
}

variable "create_github_oidc_provider" {
  description = "Create the GitHub OIDC provider. Set false if the account already has one (only one per URL is allowed)."
  type        = bool
  default     = true
}

variable "ecr_images_to_keep" {
  description = "How many images the ECR lifecycle policy retains."
  type        = number
  default     = 20
}

variable "state_bucket_force_destroy" {
  description = "Allow `terraform destroy` to delete the state bucket even when it holds objects. Keep false outside of throw-away demos."
  type        = bool
  default     = false
}
