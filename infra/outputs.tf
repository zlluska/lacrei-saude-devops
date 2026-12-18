output "ecr_repository_url" {
  description = "URL of the Amazon ECR repository for Docker images."
  value       = aws_ecr_repository.app.repository_url
}

output "alb_dns_name" {
  description = "DNS name of the Application Load Balancer."
  value       = aws_lb.main.dns_name
}

output "alb_https_url" {
  description = "Direct HTTPS endpoint URL of the Application Load Balancer (when acm_certificate_arn is set)."
  value       = var.acm_certificate_arn != "" ? "https://${aws_lb.main.dns_name}" : ""
}

output "cloudfront_domain_name" {
  description = "CloudFront distribution domain name (when acm_certificate_arn is empty)."
  value       = var.acm_certificate_arn == "" ? aws_cloudfront_distribution.api[0].domain_name : ""
}

output "public_https_url" {
  description = "Public browser-trusted HTTPS base URL for the API."
  value       = var.acm_certificate_arn != "" ? "https://${aws_lb.main.dns_name}" : "https://${aws_cloudfront_distribution.api[0].domain_name}"
}

output "health_endpoint_url" {
  description = "Public HTTPS /health endpoint URL."
  value       = "${var.acm_certificate_arn != "" ? "https://${aws_lb.main.dns_name}" : "https://${aws_cloudfront_distribution.api[0].domain_name}"}/health"
}

output "health_live_url" {
  description = "Public HTTPS /health/live liveness probe endpoint URL."
  value       = "${var.acm_certificate_arn != "" ? "https://${aws_lb.main.dns_name}" : "https://${aws_cloudfront_distribution.api[0].domain_name}"}/health/live"
}

output "health_ready_url" {
  description = "Public HTTPS /health/ready readiness probe endpoint URL."
  value       = "${var.acm_certificate_arn != "" ? "https://${aws_lb.main.dns_name}" : "https://${aws_cloudfront_distribution.api[0].domain_name}"}/health/ready"
}

output "ecs_cluster_name" {
  description = "Name of the Amazon ECS cluster."
  value       = aws_ecs_cluster.main.name
}

output "ecs_service_name" {
  description = "Name of the Amazon ECS Fargate service."
  value       = aws_ecs_service.app.name
}

output "cloudwatch_log_group_name" {
  description = "Name of the CloudWatch Log Group collecting ECS container logs."
  value       = aws_cloudwatch_log_group.ecs.name
}

output "sns_topic_arn" {
  description = "ARN of the SNS topic used for CloudWatch monitoring alerts."
  value       = aws_sns_topic.alerts.arn
}

output "github_actions_role_arn" {
  description = "ARN of the IAM role assumed by GitHub Actions via OIDC."
  value       = var.create_github_oidc ? aws_iam_role.github_actions[0].arn : ""
}
