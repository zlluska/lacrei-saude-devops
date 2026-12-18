# Secret container and initial auto-generated value for DJANGO_SECRET_KEY.
# lifecycle.ignore_changes allows rotating the secret out-of-band via AWS CLI or Console
# without Terraform overwriting it on subsequent applies, while ensuring ECS boots cleanly
# on the very first terraform apply.
resource "random_password" "django_secret_key" {
  length  = 50
  special = false
}

resource "aws_secretsmanager_secret" "django_secret_key" {
  name                    = "${local.name_prefix}/django-secret-key"
  description             = "Django SECRET_KEY injected into ECS tasks at runtime."
  recovery_window_in_days = 0

  tags = {
    Name = "${local.name_prefix}-django-secret-key"
  }
}

resource "aws_secretsmanager_secret_version" "django_secret_key" {
  secret_id     = aws_secretsmanager_secret.django_secret_key.id
  secret_string = random_password.django_secret_key.result

  lifecycle {
    ignore_changes = [secret_string]
  }
}
