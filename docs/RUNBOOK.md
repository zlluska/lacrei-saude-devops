# Runbook Operacional: API Lacrei Saúde DevOps (AWS ECS Fargate)

Este runbook descreve os procedimentos de triagem, observabilidade, resposta a incidentes, rollback em 4 camadas, rotação de segredos e encerramento seguro do ambiente em produção (`us-east-2`).

## 1. Referência Rápida do Ambiente

- **Região AWS**: `us-east-2`
- **Cluster ECS**: `lacrei-saude-api-prod-cluster`
- **Serviço ECS**: `lacrei-saude-api-prod-service`
- **Task Definition Family**: `lacrei-saude-api-prod`
- **Nome do Contêiner**: `lacrei-saude-api`
- **Repositório ECR**: `lacrei-saude-api-prod`
- **Log Group CloudWatch**: `/ecs/lacrei-saude-api-prod`
- **Segredo Secrets Manager**: `lacrei-saude-api-prod/django-secret-key`
- **Tópico SNS de Alertas**: `lacrei-saude-api-prod-alerts`
- **Dashboard CloudWatch**: `lacrei-saude-api-prod-dashboard`

## 2. Triagem Inicial com Probes de Saúde

A aplicação expõe quatro endpoints JSON estruturados, todos retornando o cabeçalho `X-Request-ID` e o campo `version` (`APP_VERSION`):

1. **`GET /health/live` (Liveness)**:
   - Verifica apenas se o processo Django/Gunicorn está vivo e respondendo HTTP `200`.
   - Não executa consulta ao banco de dados.
   - Se falhar ou der timeout: o processo travou, o contêiner caiu ou há bloqueio de rede/ALB/CloudFront.

2. **`GET /health/ready` (Readiness)**:
   - Executa `connection.ensure_connection()` e retorna `db_latency_ms`.
   - Retorna HTTP `200` com `"probe": "readiness"` quando saudável, ou HTTP `503` se a dependência falhar.
   - Se `/health/live` retornar `200` e `/health/ready` retornar `503`: o processo está ativo, mas a camada de persistência está indisponível.

3. **`GET /health` (Health check principal do ALB)**:
   - Utilizado pelo Target Group `lacrei-saude-api-prod-tg` a cada 30 segundos (`matcher = "200"`).
   - Se retornar `503`, o ALB marcará a tarefa como `unhealthy` após 3 falhas consecutivas.

4. **`GET /` (Status operacional)**:
   - Confirma conectividade de borda, `version` ativa e lista de endpoints disponíveis.

Comandos rápidos de diagnóstico externo (substitua `<CLOUDFRONT_DOMAIN>` pelo domínio retornado por `terraform output -raw cloudfront_domain_name`):

```bash
curl -i "https://<CLOUDFRONT_DOMAIN>/health/live"
curl -i "https://<CLOUDFRONT_DOMAIN>/health/ready"
curl -i "https://<CLOUDFRONT_DOMAIN>/health"
```

Nota: requisições HTTP diretas ao DNS do ALB sem o cabeçalho `X-Origin-Verify` devem retornar `403 Forbidden` (comportamento esperado da regra `aws_lb_listener_rule.cloudfront_origin_verify`).

## 3. Consultas no CloudWatch Logs Insights

Os logs de aplicação e acesso (`app.access`) são emitidos em JSON de linha única para o Log Group `/ecs/lacrei-saude-api-prod` com os campos `timestamp`, `level`, `logger`, `service`, `version`, `request_id`, `message`, `method`, `path`, `status_code`, `duration_ms` e `client_ip_masked` (mascarado para conformidade LGPD).

O Terraform também provisiona duas consultas salvas em `infra/monitoring.tf` (`api_recent_json_logs` e `api_latency_and_5xx_stats`).

### 3.1 Rastrear uma requisição específica por `request_id`

```sql
fields @timestamp, level, logger, version, request_id, method, path, status_code, duration_ms, client_ip_masked, message
| filter request_id = "COLE_O_REQUEST_ID_AQUI"
| sort @timestamp asc
```

### 3.2 Investigar requisições por IP mascarado (`client_ip_masked`)

```sql
fields @timestamp, level, request_id, method, path, status_code, duration_ms, client_ip_masked, message
| filter client_ip_masked = "203.0.113.xxx"
| sort @timestamp desc
| limit 100
```

### 3.3 Listar erros 5xx e exceções recentes

```sql
fields @timestamp, level, version, request_id, method, path, status_code, duration_ms, client_ip_masked, message
| filter status_code >= 500 or level = "ERROR"
| sort @timestamp desc
| limit 50
```

### 3.4 Estatísticas de latência (p95) e erros 5xx por rota

```sql
filter ispresent(status_code)
| stats count(*) as requests, avg(duration_ms) as avg_ms, pct(duration_ms, 95) as p95_ms, sum(status_code >= 500) as errors_5xx by path
```

## 4. Resposta aos Alarmes do CloudWatch e SNS

### 4.1 Alarme `lacrei-saude-api-prod-alb-target-5xx` (`HTTPCode_Target_5XX_Count >= 5` em 2 períodos de 60s)
1. Verifique os logs de erro no CloudWatch Logs Insights usando a consulta da seção 3.3 para identificar `version`, `path` e `request_id`.
2. Teste `/health/live` e `/health/ready` para isolar falha de processo vs falha de banco/dependência.
3. Confira eventos recentes do serviço ECS para verificar se um deploy acabou de ocorrer:
   ```bash
   aws ecs describe-services --cluster lacrei-saude-api-prod-cluster --services lacrei-saude-api-prod-service --region us-east-2 --query "services[0].events[0:10]"
   ```
4. Se o pico começou logo após um deploy, execute o rollback pela Camada 2 ou Camada 3 (seção 5).

### 4.2 Alarme `lacrei-saude-api-prod-alb-unhealthy-hosts` (`UnHealthyHostCount >= 1` em 2 períodos de 60s)
1. Inspecione o estado de saúde no Target Group e tarefas paradas:
   ```bash
   aws ecs list-tasks --cluster lacrei-saude-api-prod-cluster --service-name lacrei-saude-api-prod-service --desired-status STOPPED --region us-east-2
   aws ecs describe-tasks --cluster lacrei-saude-api-prod-cluster --tasks <TASK_ARN> --region us-east-2 --query "tasks[0].{stoppedReason:stoppedReason,containers:containers[*].{name:name,exitCode:exitCode,reason:reason}}"
   ```
2. Verifique no CloudWatch Logs se houve falha de startup (por exemplo, erro em `DJANGO_SECRET_KEY`, `ALLOWED_HOSTS` ou escrita em rootfs somente leitura).
3. O `deployment_circuit_breaker` do ECS reverterá automaticamente deployments novos que falharem nos health checks; se tarefas antigas ficaram sem resposta, force substituição com `--force-new-deployment` ou execute rollback.

### 4.3 Alarme `lacrei-saude-api-prod-ecs-high-cpu` (`CPUUtilization > 80%` em 2 períodos de 60s)
1. Verifique se o Application Auto Scaling (`lacrei-saude-api-prod-cpu-scaling`, alvo 75%, mínimo 1, máximo 3 tarefas) já iniciou o scale-out:
   ```bash
   aws ecs describe-services --cluster lacrei-saude-api-prod-cluster --services lacrei-saude-api-prod-service --region us-east-2 --query "services[0].{desired:desiredCount,running:runningCount,pending:pendingCount}"
   ```
2. Analise no Logs Insights (seção 3.4) qual rota concentra maior volume de requisições ou maior `p95_ms`.
3. Se houver padrão anômalo de tráfego por `client_ip_masked`, avalie restrições na borda (WAF no CloudFront) ou ajuste temporário de `container_cpu` / `max_capacity` em `infra/ecs.tf`.

## 5. Procedimentos de Rollback (4 Camadas)

### Camada 1: Rollback Automático (ECS Deployment Circuit Breaker)
Já habilitado em `infra/ecs.tf` (`deployment_circuit_breaker { enable = true, rollback = true }`). Caso um novo deploy falhe repetidamente ao iniciar ou reprove no health check `/health`, o ECS interrompe o rollout e restaura automaticamente a Task Definition anterior sem intervenção manual.

Acompanhe o progresso pelo comando:
```bash
aws ecs describe-services --cluster lacrei-saude-api-prod-cluster --services lacrei-saude-api-prod-service --region us-east-2 --query "services[0].deployments"
```

### Camada 2: Rollback Manual via GitHub Actions CD (Recomendado)
1. Identifique a tag imutável (SHA completo de 40 caracteres) da última imagem estável no ECR:
   ```bash
   aws ecr describe-images --repository-name lacrei-saude-api-prod --region us-east-2 --query "sort_by(imageDetails,&imagePushedAt)[-5:].{pushed:imagePushedAt,tags:imageTags}" --output table
   ```
2. No GitHub, acesse **Actions** > **CD AWS ECS Fargate** > **Run workflow**.
3. Selecione:
   - `action`: `rollback`
   - `rollback_image_tag`: `<SHA_ESTAVEL>`
4. Confirme que o workflow concluiu `aws ecs wait services-stable` com sucesso e valide `/health` e `version` em produção.

### Camada 3: Rollback Emergencial Direto via AWS CLI
Use caso o GitHub Actions esteja indisponível:

```bash
# 1. Listar revisões recentes da Task Definition
aws ecs list-task-definitions --family-prefix lacrei-saude-api-prod --sort DESC --max-items 5 --region us-east-2

# 2. Inspecionar a imagem usada em uma revisão específica (ex.: revisão 3)
aws ecs describe-task-definition --task-definition lacrei-saude-api-prod:3 --region us-east-2 --query "taskDefinition.containerDefinitions[0].image"

# 3. Atualizar o serviço ECS para a revisão estável e aguardar estabilização
aws ecs update-service --cluster lacrei-saude-api-prod-cluster --service lacrei-saude-api-prod-service --task-definition lacrei-saude-api-prod:3 --force-new-deployment --region us-east-2
aws ecs wait services-stable --cluster lacrei-saude-api-prod-cluster --services lacrei-saude-api-prod-service --region us-east-2
```

### Camada 4: Rollback Declarativo via Git e Terraform
Após estabilizar o incidente ou quando houver mudanças de infraestrutura a reverter:

```powershell
# 1. Reverter o commit problemático no Git (sem reescrever histórico publicado)
git revert <SHA_PROBLEMATICO>
git push origin main

# 2. Alinhar o estado do Terraform com a tag SHA estável
docker run --rm -v "${PWD}/infra:/workspace" -w /workspace `
  -e AWS_REGION=us-east-2 `
  hashicorp/terraform:1.10 apply -var="aws_region=us-east-2" -var="image_tag=<SHA_ESTAVEL>"
```

## 6. Rotação de `DJANGO_SECRET_KEY` no AWS Secrets Manager

O segredo `lacrei-saude-api-prod/django-secret-key` possui `lifecycle { ignore_changes = [secret_string] }` em `infra/secrets.tf`, permitindo rotação fora de banda sem que o Terraform sobrescreva o valor posteriormente.

Passo a passo:

1. Gere uma nova chave aleatória de 50 caracteres (sem expô-la no terminal em logs compartilhados) e atualize o segredo no Secrets Manager:
   ```bash
   NEW_SECRET=$(python3 -c 'import secrets, string; alphabet = string.ascii_letters + string.digits; print("".join(secrets.choice(alphabet) for _ in range(50)))')
   aws secretsmanager put-secret-value \
     --secret-id "lacrei-saude-api-prod/django-secret-key" \
     --secret-string "$NEW_SECRET" \
     --region us-east-2
   unset NEW_SECRET
   ```
2. Force um novo deployment no ECS Fargate para que novas tarefas leiam a versão atualizada do segredo na inicialização (deployment rolling com `deployment_minimum_healthy_percent = 100`):
   ```bash
   aws ecs update-service \
     --cluster lacrei-saude-api-prod-cluster \
     --service lacrei-saude-api-prod-service \
     --force-new-deployment \
     --region us-east-2
   aws ecs wait services-stable \
     --cluster lacrei-saude-api-prod-cluster \
     --services lacrei-saude-api-prod-service \
     --region us-east-2
   ```
3. Valide o endpoint `https://<CLOUDFRONT_DOMAIN>/health` e confira os logs em `/ecs/lacrei-saude-api-prod` para confirmar que as novas tarefas subiram sem erros.

## 7. Encerramento Seguro do Ambiente (Teardown)

Para destruir todos os recursos provisionados na AWS sem deixar custos residuais (ALB, Fargate, ECR, Secrets Manager com `recovery_window_in_days = 0`, CloudWatch, SNS e CloudFront):

1. No PowerShell, a partir da raiz do repositório, execute o script oficial:
   ```powershell
   .\scripts\destroy-aws.ps1 -AwsRegion "us-east-2" -AwsProfile "lacrei-free"
   ```
   Caso o provedor OIDC do GitHub Actions não tenha sido criado (`create_github_oidc=false`), informe `-CreateGithubOidc $false`.
2. Aguarde a conclusão do `terraform destroy` dentro do contêiner `hashicorp/terraform:1.10`.
3. Verifique se não restaram tarefas ou clusters ativos e confirme o consumo no painel AWS Settings > Billing:
   ```bash
   aws ecs list-clusters --region us-east-2 --profile lacrei-free
   aws ecr describe-repositories --region us-east-2 --profile lacrei-free
   ```
4. Não faça commit de arquivos `infra/terraform.tfstate*` ou diretórios `infra/.terraform/` no repositório Git.

## 8. Evidencia Real de Drill de Rollback Executado na AWS (us-east-2)

Em `2026-12-18`, foi executado um drill real completo de rollback e roll-forward no serviço ECS Fargate do ambiente anterior em `us-east-2`, sem downtime durante as trocas de tarefas (`deployment_minimum_healthy_percent = 100`, `deployment_maximum_percent = 200`). Esse ambiente foi posteriormente descomissionado. Os dados abaixo preservam o histórico do experimento:

- **Ambiente histórico:** Cluster `lacrei-saude-api-prod-cluster`, Serviço `lacrei-saude-api-prod-service`, endpoint anterior `https://d1gsfjheyyzumf.cloudfront.net`
- **Revisão N (atual v2):** `lacrei-saude-api-prod:3` (imagem imutável ECR `8176ecdd767e94747b85748e5e976af2cdf79285`, com `readonlyRootFilesystem = true`)
- **Revisão N-1 (anterior saudável):** `lacrei-saude-api-prod:2` (imagem imutável ECR `c597dde5897fbc83d487afe063ed711026683942`)
- **Observação operacional de Task Definition:** como `skip_destroy` não estava habilitado no recurso `aws_ecs_task_definition.app`, a revisão `2` encontrava-se em estado `INACTIVE` após a substituição pelo Terraform. Seguindo o mesmo padrão da Camada 2 (`.github/workflows/cd-aws.yml`), a especificação exata da revisão `2` foi re-registrada como revisão ativa `lacrei-saude-api-prod:4` apontando para a tag imutável `c597dde5897fbc83d487afe063ed711026683942` antes da execução do `aws ecs update-service`.

### Linha do tempo e métricas observadas (UTC)

| Etapa | Horário UTC | Ação executada | Evidência observada |
| :- | :- | :- | :- |
| Início do drill | `2026-12-18T19:54:57Z` | Registro de `lacrei-saude-api-prod:4` (imagem `c597dde5897fbc83d487afe063ed711026683942`) e `aws ecs update-service` para rollback | `GET /health` durante transição retornou `HTTP 200` (zero downtime) |
| Rollback estável | `2026-12-18T19:57:40Z` | `aws ecs wait services-stable` concluído em `163s` | `GET /health` retornou `HTTP 200` com `{"status": "ok", "service": "lacrei-saude-devops-api", "checks": {"database": "ok"}}` |
| Início do roll-forward | `2026-12-18T19:57:40Z` | `aws ecs update-service` restaurando `lacrei-saude-api-prod:3` (`8176ecdd767e94747b85748e5e976af2cdf79285`) | `GET /health` durante transição retornou `HTTP 200` (zero downtime) |
| Fim do drill (estável) | `2026-12-18T20:00:36Z` | `aws ecs wait services-stable` concluído em `176s` (`rolloutState = COMPLETED`, `runningCount = 1`) | `GET /health` -> `HTTP 200` com `"version": "8176ecdd767e94747b85748e5e976af2cdf79285"`; `GET /health/ready` -> `HTTP 200` com `"probe": "readiness"` e `"db_latency_ms": 0.27` |

- **Duração total do ciclo completo (rollback + validação + roll-forward):** `339.5` segundos (aproximadamente `5` minutos e `40` segundos), com disponibilidade contínua (`HTTP 200`) em todas as verificações externas via CloudFront.

## 9. Validação do ambiente atual

Em 18/12/2026 (horário de Brasília), o ambiente foi reprovisionado na região `us-east-2` em um projeto AWS com plano gratuito ativo. O Terraform concluiu a criação do ECR e dos demais 39 recursos.

- Endpoint HTTPS atual: [https://d296feorw1rp5n.cloudfront.net](https://d296feorw1rp5n.cloudfront.net).
- Imagem ECR: `91f860e96e9d9cb3bdb9da264308e4593c283cb3`, digest `sha256:4be5c002d6096d7886d7e3aa58bd7dd62187df9e4bdb39d4618ebfe8080b47eb`.
- ECS: revisão `lacrei-saude-api-prod:1`, uma task em execução, rollout `COMPLETED`; Target Group `healthy`.
- CloudFront: distribuição `E36CHGW3YNMEUO`, estado `Deployed`.
- Todos os quatro endpoints retornaram HTTP `200` por HTTPS; acesso direto à origem ALB retornou HTTP `403`.
- O `X-Request-ID` `75d1e2c444f6428ba02eef3ed78778b0` retornado por `/health` foi localizado nos logs JSON da aplicação, com `duration_ms` e `client_ip_masked`.
- Os três alarmes CloudWatch estavam em estado `OK`. O tópico SNS está provisionado; o orçamento e a assinatura de e-mail dependem de preencher `var.alert_email`.

## 10. Validação do pipeline CD no ambiente atual

Após o provisionamento inicial, foram realizadas três execuções bem-sucedidas do workflow `cd-aws.yml` na branch `main` em 18/12/2026, horário de Brasília.

| Ação | Evidência | Revisão e imagem |
| --- | --- | --- |
| Deploy real por GitHub Actions e OIDC | [Run 50428764223](https://github.com/zlluska/lacrei-saude-devops/actions/runs/50428764223) | `:2`, `aff8aeb37690608d2bfcd7c991b88f9c8a9747fb` |
| Rollback | [Run 50429343889](https://github.com/zlluska/lacrei-saude-devops/actions/runs/50429343889) | `:3`, `91f860e96e9d9cb3bdb9da264308e4593c283cb3` |
| Roll-forward com imagem imutável existente | [Run 50429909929](https://github.com/zlluska/lacrei-saude-devops/actions/runs/50429909929) | `:4`, `aff8aeb37690608d2bfcd7c991b88f9c8a9747fb` |

- O primeiro run apresentou uma falha de `sts:AssumeRoleWithWebIdentity`. O CloudTrail mostrou que o token usa identificadores imutáveis do proprietário e do repositório. A trust policy passou a exigir esse subject e a branch `main`, com `aud = sts.amazonaws.com`.
- A role recebeu leitura `ecr:DescribeImages` apenas no ECR do projeto. O workflow atualiza `APP_VERSION` junto com a imagem e confirma a revisão ativa do ECS após o waiter, detectando eventuais rollbacks automáticos.
- O rollback retornou a versão anterior em `/health`. O roll-forward reutilizou a tag ECR já publicada, pulando o build e o push. As verificações HTTP amostradas durante ambas as transições retornaram 200.
- Estado final: revisão `lacrei-saude-api-prod:4`, `runningCount = 1`, `pendingCount = 0`, `rolloutState = COMPLETED`, target `healthy` e quatro endpoints HTTPS com HTTP 200 e SHA `aff8aeb37690608d2bfcd7c991b88f9c8a9747fb`.

Os commits de documentação posteriores à implantação registram a evidência operacional. A versão da API corresponde ao SHA da imagem efetivamente implantada. Ao executar Terraform novamente, use o SHA desejado para evitar retornar involuntariamente à revisão inicial; o CD gerencia as revisões posteriores à inicialização da stack.
