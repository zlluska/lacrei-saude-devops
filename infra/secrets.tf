# Secret container for DJANGO_SECRET_KEY.
# Populate the secret value out-of-band via AWS CLI or Console after apply
# so no real secret is ever stored in Terraform files or state.
resource "aws_secretsmanager_secret" "django_secret_key" {
  name                    = "${local.name_prefix}/django-secret-key"
  description             = "Django SECRET_KEY injected into ECS tasks at runtime."
  recovery_window_in_days = 0

  tags = {
    Name = "${local.name_prefix}-django-secret-key"
  }
}
