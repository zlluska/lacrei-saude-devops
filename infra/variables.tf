variable "project_name" {
  description = "Base project identifier used for naming AWS resources."
  type        = string
  default     = "lacrei-saude-api"
}

variable "environment" {
  description = "Deployment environment name (e.g., staging, prod)."
  type        = string
  default     = "prod"
}

variable "aws_region" {
  description = "AWS region where resources will be provisioned."
  type        = string
  default     = "us-east-2"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC."
  type        = string
  default     = "10.0.0.0/16"
}

variable "container_port" {
  description = "TCP port exposed by the Django Gunicorn container."
  type        = number
  default     = 8000
}

variable "container_cpu" {
  description = "Fargate task CPU units (256 = 0.25 vCPU)."
  type        = number
  default     = 256
}

variable "container_memory" {
  description = "Fargate task memory in MiB."
  type        = number
  default     = 512
}

variable "desired_count" {
  description = "Initial desired number of ECS tasks."
  type        = number
  default     = 1
}

variable "image_tag" {
  description = "Immutable Docker image tag (commit SHA) deployed from ECR."
  type        = string
  default     = "latest"
}

variable "acm_certificate_arn" {
  description = "Optional ACM certificate ARN for direct ALB HTTPS on port 443. Leave empty to expose the API via CloudFront with the default *.cloudfront.net TLS certificate."
  type        = string
  default     = ""
}

variable "alert_email" {
  description = "Optional email address subscribed to the CloudWatch SNS alerts topic."
  type        = string
  default     = ""
}

variable "cors_allowed_origins" {
  description = "Comma-separated list of allowed CORS origins for the Django API."
  type        = string
  default     = "https://app.lacreisaude.com.br"
}

variable "github_repository" {
  description = "GitHub OIDC repository subject prefix without repo: (owner@id/name@id for immutable subjects, owner/name for legacy subjects). Only main may assume the deployment role."
  type        = string
  default     = "zlluska@204783680/lacrei-saude-devops@1502370619"
}

variable "create_github_oidc" {
  description = "Whether to create the GitHub Actions OIDC provider and deploy role."
  type        = bool
  default     = true
}
