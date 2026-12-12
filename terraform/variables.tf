variable "project" {
  description = "Project name. Also the ECR repository name and the Project tag the CI role is scoped to."
  type        = string
  default     = "devops-task"
}

variable "environment" {
  description = "Deployment environment."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be \"staging\" or \"production\"."
  }
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "ap-southeast-1"
}

variable "instance_type" {
  description = "EC2 instance type. t3.micro is Free Tier eligible in most regions."
  type        = string
  default     = "t3.micro"
}

variable "ami_ssm_parameter" {
  description = "Public SSM parameter that resolves to the latest Amazon Linux 2023 AMI. Use the arm64 parameter together with a Graviton instance type."
  type        = string
  default     = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size (gp3, encrypted)."
  type        = number
  default     = 12
}

variable "http_port" {
  description = "Public port the application is published on."
  type        = number
  default     = 80
}

variable "allowed_http_cidrs" {
  description = "Source CIDRs allowed to reach the application. The service is public by design, so the default is open; narrow it for internal apps."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for the application log group. Must be a value CloudWatch accepts."
  type        = number
  default     = 14

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be one of the retention periods CloudWatch Logs supports."
  }
}

variable "initial_image" {
  description = "Optional full image reference to start on first boot. Leave empty to let the pipeline perform the first deploy."
  type        = string
  default     = ""
}

variable "log_level" {
  description = "LOG_LEVEL passed to the application container."
  type        = string
  default     = "info"
}
