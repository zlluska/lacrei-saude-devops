# ADR 0003: Estratégia de Rollback em Quatro Camadas, OIDC na AWS e Tags Imutáveis

Data: 2026-12-18
Status: Aceito

## Contexto

Deployments em produção precisam conciliar agilidade na entrega contínua com segurança de autenticação e recuperação rápida diante de falhas. Credenciais estáticas da AWS (`AWS_ACCESS_KEY_ID` e `AWS_SECRET_ACCESS_KEY`) armazenadas em segredos de CI/CD representam risco de vazamento e exigem rotação manual constante. Da mesma forma, tags mutáveis de imagem Docker como `latest` dificultam saber qual código está rodando em produção e inviabilizam rollbacks determinísticos.

## Decisão

Adotamos três pilares integrados em `.github/workflows/cd-aws.yml`, `infra/ecr.tf`, `infra/iam.tf` e `infra/ecs.tf`:

1. **Autenticação sem chaves estáticas via AWS IAM OIDC**:
   - O provedor OIDC `token.actions.githubusercontent.com` (`aws_iam_openid_connect_provider.github`) e a role `aws_iam_role.github_actions` em `infra/iam.tf` restringem a federação por `aud = "sts.amazonaws.com"` e `sub = "repo:<github_repository>:ref:refs/heads/main"`. O prefixo do repositório utiliza os identificadores imutáveis `owner@id/repo@id`, conforme o token observado no CloudTrail.
   - O workflow de CD solicita `permissions: id-token: write` e assume a role temporária via `aws-actions/configure-aws-credentials@v4`, com permissões restritas ao ECR, registro de Task Definitions, atualização do serviço ECS e `iam:PassRole` limitado às roles do ECS.

2. **Tags imutáveis baseadas em SHA do Git no Amazon ECR**:
   - O repositório `aws_ecr_repository.app` em `infra/ecr.tf` define `image_tag_mutability = "IMMUTABLE"`, `scan_on_push = true` e criptografia `AES256`, além de política de ciclo de vida mantendo as 10 imagens mais recentes.
   - Tanto o CI quanto o CD (`.github/workflows/cd-aws.yml`) e o script local (`scripts/deploy-aws.ps1`) constroem imagens com a tag `${{ github.sha }}` e passam `--build-arg APP_VERSION=${{ github.sha }}`.

3. **Estratégia de rollback em 4 camadas**:
   - **Camada 1 (Automática no ECS)**: `deployment_circuit_breaker { enable = true, rollback = true }` em `infra/ecs.tf` detecta falhas de inicialização ou reprovação no health check `/health` do ALB e reverte automaticamente o serviço para a revisão anterior estável.
   - **Camada 2 (Manual rápida via GitHub Actions)**: o workflow `.github/workflows/cd-aws.yml` (`workflow_dispatch`) aceita `action: rollback` e `rollback_image_tag: <sha>`, valida que a imagem existe no ECR, renderiza uma nova revisão da Task Definition apontando para o SHA anterior e aguarda estabilização do serviço.
   - **Camada 3 (Emergencial via AWS CLI)**: atualização direta do serviço ECS para uma revisão anterior conhecida da Task Definition (`aws ecs update-service --task-definition <family>:<rev>`) quando o GitHub Actions estiver indisponível.
   - **Camada 4 (Declarativa via Git e Terraform)**: `git revert` no repositório e `terraform apply -var="image_tag=<sha_anterior>"` para garantir convergência entre código, estado do Terraform e infraestrutura ativa.

## Alternativas Consideradas

1. **Chaves de acesso IAM estáticas em GitHub Secrets**: rejeitada pelo risco de exposição permanente e carga operacional de rotação manual.
2. **Tags Docker mutáveis (`latest` ou `prod`)**: rejeitada por impedir auditoria exata da versão em execução e quebrar a previsibilidade de rollbacks.
3. **Rollback apenas via Terraform**: rejeitada como mecanismo único por ser mais lenta durante incidentes críticos do que o circuit breaker nativo do ECS ou o dispatch do CD.

## Consequências

### Positivas
- Zero credenciais AWS de longa duração armazenadas no GitHub.
- Cada imagem publicada no ECR possui correspondência única e imutável com um commit do repositório e com o campo `version` dos endpoints de saúde e logs JSON.
- Recuperação escalonada desde reversão automática em segundos/minutos (Camada 1) até reconciliação completa de IaC (Camada 4).

### Negativas e Riscos
- Após um rollback pelas camadas 1, 2 ou 3, a variável `image_tag` no estado do Terraform pode divergir temporariamente da revisão em execução no ECS até que a Camada 4 ou um novo deploy alinhe o estado.
- A política de ciclo de vida do ECR mantém apenas as últimas 10 imagens; rollbacks muito antigos exigem rebuild a partir do commit correspondente no Git.
