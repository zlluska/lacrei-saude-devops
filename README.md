# Desafio Técnico DevOps na Lacrei Saúde

[![CI Pipeline](https://github.com/zlluska/lacrei-saude-devops/actions/workflows/ci.yml/badge.svg)](https://github.com/zlluska/lacrei-saude-devops/actions/workflows/ci.yml)

API em **Python 3.13 + Django 5** com probes operacionais (`/`, `/health`, `/health/live`, `/health/ready`), logs JSON estruturados compatíveis com LGPD e correlação via `X-Request-ID`, containerizada com **Docker** (build multi-stage, usuário não-root `10001` e `read_only` / `cap_drop: ALL`), automatizada com pipelines de **CI/CD no GitHub Actions** (`pip-audit`, cobertura mínima de `>=90%`, Trivy + SBOM CycloneDX e Dependabot) e infraestrutura provisionada como código com **Terraform na AWS** (ECS Fargate com `readonlyRootFilesystem`, Application Load Balancer, CloudFront com cabeçalhos de segurança, ECR imutável, Secrets Manager, CloudWatch Logs Insights, FinOps Budget e SNS).

> Documentação operacional e decisões de arquitetura: consulte o [Runbook Operacional](docs/RUNBOOK.md) e os registros em [docs/adr/](docs/adr/).

## Visão Geral da Arquitetura

A solução foi projetada para equilibrar simplicidade operacional, segurança por padrão, observabilidade ponta a ponta e controle de custos na AWS:

- **Aplicação (`app/` e `health/`):** API Django 5 servida por **Gunicorn** (`--worker-tmp-dir /dev/shm`), expondo `GET /`, `GET /health` (e `/health/`), `GET /health/live` (liveness) e `GET /health/ready` (readiness com `db_latency_ms`), correlação por `X-Request-ID`, cabeçalhos defensivos (`Cache-Control: no-store`, `Content-Security-Policy`, `Permissions-Policy`), CORS restritivo por variável de ambiente e logs JSON de linha única em `stdout`/`stderr` com IP mascarado (`client_ip_masked`) para conformidade com a LGPD.
- **Containerização (`Dockerfile` e `docker-compose.yml`):** imagem `python:3.13-slim` construída em dois estágios (`builder` e `runtime`), executando sem privilégios de `root` (`appuser`, UID `10001`), sem ferramentas de desenvolvimento na imagem final, com suporte a rootfs somente leitura (`read_only: true`, `cap_drop: ALL`, `no-new-privileges:true`) e `HEALTHCHECK` nativo em Python.
- **CI/CD e Governança (`.github/`):** pipeline de integração contínua (`ci.yml`) com `ruff`, `bandit`, `pip-audit`, testes Django com gate de cobertura `>=90%`, validação Terraform, build Docker, smoke test com container `--read-only --cap-drop ALL`, varredura Trivy e geração/upload do artefato `sbom-cyclonedx` (`sbom-cyclonedx.json`); pipeline de entrega contínua e rollback (`cd-aws.yml`) via **AWS OIDC**; e atualizações automáticas via [Dependabot](.github/dependabot.yml).
- **Infraestrutura AWS (`infra/`):** provisionamento completo com Terraform suportando **HTTPS turn-key via CloudFront (`https://*.cloudfront.net`)** com `aws_cloudfront_response_headers_policy` (HSTS, `nosniff`, `DENY`, `Referrer-Policy`, `X-XSS-Protection`) e proteção `X-Origin-Verify` no ALB (ou **HTTPS direto no ALB TLS 1.3 via ACM** quando `acm_certificate_arn` é informado); ECS Fargate com `readonlyRootFilesystem = true`, Deployment Circuit Breaker e Auto Scaling; ECR com `force_delete = true` e tags imutáveis; Secrets Manager; IAM com menor privilégio; CloudWatch Logs, consultas salvas no Logs Insights, Dashboard, 3 Alarmes, SNS e guarda-chuva FinOps (`aws_budgets_budget`).

### Arquitetura da Infraestrutura AWS

> **Nota de desenho de rede e custo:** Para evitar o custo fixo de um NAT Gateway em ambiente de laboratório ou Free Tier, as tasks do ECS Fargate operam em duas sub-redes públicas em Zonas de Disponibilidade distintas, porém protegidas por Security Group restritivo (`ecs-tasks-sg`) que aceita tráfego de entrada **exclusivamente** na porta `8000` proveniente do Security Group do ALB (`alb-sg`). Em um cenário corporativo com orçamento dedicado, as tasks podem ser movidas para sub-redes privadas com NAT Gateway ou VPC Endpoints sem alterar a aplicação.

```mermaid
flowchart LR
    User["Cliente / Usuário"] -->|"HTTPS 443 (TLS *.cloudfront.net)"| CF["Amazon CloudFront (sem domínio próprio)"]
    CF -->|"HTTP 80 + X-Origin-Verify"| ALB["Application Load Balancer"]
    User -.->|"Opcional (se acm_certificate_arn definido): HTTPS 443"| ALB
    ALB -->|"HTTP 8000 (Health Check /health)"| TG["ALB Target Group"]
    TG -->|"TCP 8000 (apenas ALB SG)"| ECS["ECS Fargate Service (non-root UID 10001)"]
    ECS -->|"Pull de imagem imutável"| ECR["Amazon ECR (scan on push / AES256)"]
    ECS -->|"Injeção DJANGO_SECRET_KEY"| SM["AWS Secrets Manager"]
    ECS -->|"Driver awslogs (14 dias)"| CWLogs["CloudWatch Logs"]
    CWLogs --> CWAlarms["CloudWatch Dashboard e 3 Alarmes"]
    ECS --> CWAlarms
    ALB --> CWAlarms
    CWAlarms -->|"Notificação"| SNS["AWS SNS (Alertas por E-mail)"]
    GHA["GitHub Actions (cd-aws.yml)"] -->|"OIDC (sem chaves estáticas)"| IAM["IAM Deploy Role"]
    IAM -->|"Push SHA e Update Service"| ECR
    IAM -->|"Nova Task Definition"| ECS
```

### Fluxo do Pipeline de CI/CD

```mermaid
flowchart TD
    Push["Push ou Pull Request (main)"] --> J1["ci.yml: lint-test-security"]
    Push --> J2["ci.yml: terraform-validate"]
    J1 -->|"Ruff + Bandit + pip-audit + Coverage >=90%"| J3["ci.yml: docker-build-and-scan"]
    J3 -->|"UID 10001 + Read-Only Smoke + Trivy + SBOM"| OK["CI Concluído"]
    J1 -->|"Falha"| J4["ci.yml: notify-failure (Slack)"]
    J2 -->|"Falha"| J4
    J3 -->|"Falha"| J4

    Manual["Disparo Manual (workflow_dispatch)"] --> CD["cd-aws.yml: deploy-or-rollback"]
    CD -->|"Auth OIDC"| Choice{"Ação selecionada?"}
    Choice -->|"deploy"| BuildPush["Build e Push ECR (tag github.sha)"]
    Choice -->|"rollback"| CheckTag["Valida tag existente no ECR"]
    BuildPush --> UpdateECS["Renderiza Task Definition e Atualiza ECS"]
    CheckTag --> UpdateECS
    UpdateECS --> WaitStable["aws ecs wait services-stable"]
    WaitStable --> SlackCD["Notifica Slack (sucesso ou falha)"]
```

## Estrutura Completa do Repositório

```text
.
├── .github/
│   ├── dependabot.yml                  # Atualizações semanais de pip, Docker, Terraform e GitHub Actions
│   └── workflows/
│       ├── ci.yml                      # Pipeline de CI (Ruff, Bandit, pip-audit, coverage >=90%, Terraform, Docker, Trivy e SBOM)
│       └── cd-aws.yml                  # Pipeline manual de CD e rollback no AWS ECS Fargate via OIDC
├── app/
│   ├── __init__.py
│   ├── logging_utils.py                # Formatador JSON de linha única e mascaramento LGPD de IP (client_ip_masked)
│   ├── middleware.py                   # Correlação X-Request-ID, cabeçalhos defensivos e access log JSON
│   ├── settings.py                     # Configurações via env vars, SQLite em /dev/shm (read-only), CORS, TLS/HSTS e logging
│   ├── urls.py                         # Rotas /, /health, /health/, /health/live e /health/ready
│   └── wsgi.py                         # Ponto de entrada WSGI para o Gunicorn
├── docs/
│   ├── RUNBOOK.md                      # Runbook operacional (probes, Logs Insights, alarmes, rollback, rotação e teardown)
│   └── adr/
│       ├── 0001-cloudfront-origin-verify-https.md
│       ├── 0002-immutable-readonly-nonroot-containers.md
│       └── 0003-four-layer-rollback-and-oidc.md
├── health/
│   ├── __init__.py
│   ├── views.py                        # Endpoints GET /, /health, /health/live e /health/ready (db_latency_ms)
│   └── tests.py                        # 18 testes unitários (probes, headers, X-Request-ID, mascaramento LGPD, CORS e secret key)
├── infra/
│   ├── .terraform.lock.hcl             # Lockfile dos provedores AWS e Random
│   ├── alb.tf                          # ALB, Target Group, listeners condicionais (ACM ou CloudFront X-Origin-Verify)
│   ├── cloudfront.tf                   # CloudFront HTTPS + Response Headers Policy de segurança + segredo X-Origin-Verify
│   ├── ecr.tf                          # Repositório ECR imutável (force_delete = true), scan on push e lifecycle policy
│   ├── ecs.tf                          # Cluster ECS (Container Insights), Task Definition (readonlyRootFilesystem), Service e Auto Scaling
│   ├── iam.tf                          # Roles de menor privilégio (ECS Execution/Task e GitHub OIDC)
│   ├── monitoring.tf                   # CloudWatch Log Group, Dashboard, 3 Metric Alarms, 2 Logs Insights queries, SNS e AWS Budget
│   ├── network.tf                      # VPC, 2 subnets públicas, IGW, Route Table e Security Groups
│   ├── outputs.tf                      # Outputs úteis (public_https_url, health_endpoint_url, ECR, ALB, ECS, OIDC)
│   ├── secrets.tf                      # AWS Secrets Manager + geração inicial aleatória de DJANGO_SECRET_KEY
│   ├── terraform.tfvars.example        # Modelo de variáveis Terraform sem valores reais (acm_certificate_arn = "")
│   ├── variables.tf                    # Declaração das variáveis da infraestrutura
│   └── versions.tf                     # Versão do Terraform (>= 1.6.0), providers AWS (~> 5.0) e Random (~> 3.6)
├── scripts/
│   ├── check.ps1                       # Gate local completo no Windows via Docker (qualidade, coverage >=90%, Terraform, smoke e Trivy)
│   ├── deploy-aws.ps1                  # Deploy turn-key na AWS via Docker (sem instalar Terraform/AWS CLI no host)
│   └── destroy-aws.ps1                 # Destruição completa da infraestrutura AWS via Docker
├── .dockerignore                       # Exclusão de arquivos de infra, CI, git e dev do contexto Docker
├── .env.example                        # Modelo de variáveis de ambiente locais
├── .gitignore                          # Bloqueio de .env, caches Python, db.sqlite3 e arquivos .tfstate/.tfvars
├── Dockerfile                          # Build multi-stage python:3.13-slim com usuário não-root (UID 10001) e /dev/shm
├── docker-compose.yml                  # Execução local endurecida (read_only, tmpfs /tmp, cap_drop ALL, no-new-privileges)
├── Makefile                            # Alvos padronizados (all, lint, security, test, tf-validate, docker-smoke)
├── manage.py                           # CLI padrão do Django
├── pyproject.toml                      # Configuração do Ruff, Bandit e gate de cobertura (fail_under = 90)
├── requirements.txt                    # Dependências de runtime (Django, django-cors-headers, Gunicorn)
├── requirements-dev.txt                # Dependências de desenvolvimento (Ruff, Bandit, pip-audit e coverage)
└── README.md                           # Documentação técnica completa do projeto
```

## Como Rodar a Aplicação

### 1. Rodando localmente (Python 3.13 e `venv`)

1. Crie e ative um ambiente virtual:

```bash
python -m venv .venv
# Linux/macOS:
source .venv/bin/activate
# Windows (PowerShell):
.venv\Scripts\Activate.ps1
```

2. Instale as dependências de desenvolvimento (que incluem as de produção via `-r requirements.txt`, além de `ruff` e `bandit`):

```bash
pip install -r requirements-dev.txt
```

3. Crie o arquivo `.env` a partir do `.env.example` (nunca versione o `.env`) e exporte as variáveis no terminal:

```bash
cp .env.example .env
```

No PowerShell:

```powershell
$env:DJANGO_SECRET_KEY="chave-local-apenas-para-desenvolvimento"
$env:DJANGO_DEBUG="True"
$env:DJANGO_ALLOWED_HOSTS="localhost,127.0.0.1"
$env:CORS_ALLOWED_ORIGINS="http://localhost:3000"
$env:DJANGO_SECURE_SSL_REDIRECT="False"
$env:LOG_LEVEL="INFO"
```

4. Execute o lint, a formatação, a análise estática de segurança, a auditoria de dependências, os testes com cobertura (`>=90%`) e suba o servidor:

```bash
ruff check .
ruff format --check .
bandit -r app health -ll
pip-audit -r requirements.txt
python manage.py check
coverage run manage.py test --verbosity=2
coverage report --fail-under=90
python manage.py runserver 0.0.0.0:8000
```

Alternativamente, execute toda a suíte de verificação local em containers padronizados (lint, segurança, cobertura `>=90%`, validação Terraform, smoke test endurecido e Trivy):

```powershell
# Windows (PowerShell + Docker):
.\scripts\check.ps1
```

```bash
# Linux/macOS (Makefile + Docker):
make all
```

5. Valide os endpoints de descoberta e saúde (`/`, `/health`, `/health/live`, `/health/ready`):

```bash
curl http://127.0.0.1:8000/
curl http://127.0.0.1:8000/health
curl http://127.0.0.1:8000/health/live
curl http://127.0.0.1:8000/health/ready
```

Resposta esperada em `/health` (HTTP `200`, com cabeçalho `X-Request-ID` e campo `version`):

```json
{"status": "ok", "service": "lacrei-saude-devops-api", "version": "dev", "checks": {"database": "ok"}}
```

### 2. Rodando com Docker

O `Dockerfile` utiliza **build multi-stage** baseado em `python:3.13-slim`:
- O estágio `builder` cria um virtualenv isolado em `/opt/venv` e instala apenas `requirements.txt` com `--no-cache-dir`, sem incluir `ruff` ou `bandit` na imagem final.
- O estágio `runtime` cria o usuário não-root `appuser` (UID/GID `10001`), copia `/opt/venv` e o código com `--chown=appuser:appgroup`, configura `HEALTHCHECK` usando `urllib.request` nativo do Python e inicia o **Gunicorn** na porta `8000`.

1. Faça o build da imagem:

```bash
docker build -t lacrei-saude-devops-api:local .
```

2. Confirme que o container executa como usuário não-root (deve retornar `10001`):

```bash
docker run --rm lacrei-saude-devops-api:local id -u
```

3. Execute o container injetando as variáveis de ambiente em tempo de execução:

```bash
docker run -d --name lacrei-api -p 8000:8000 \
  -e DJANGO_SECRET_KEY="chave-local-apenas-para-teste" \
  -e DJANGO_DEBUG="False" \
  -e DJANGO_ALLOWED_HOSTS="localhost,127.0.0.1" \
  -e CORS_ALLOWED_ORIGINS="http://localhost:3000" \
  -e DJANGO_SECURE_SSL_REDIRECT="False" \
  lacrei-saude-devops-api:local
```

4. Valide o endpoint e os logs em `stdout`/`stderr`:

```bash
curl http://127.0.0.1:8000/health
docker logs lacrei-api
```

5. Remova o container ao finalizar:

```bash
docker rm -f lacrei-api
```

### 3. Rodando com Docker Compose

O arquivo `docker-compose.yml` permite subir a API com um único comando, já com valores padrão seguros para desenvolvimento local, exposição da porta `8000:8000` e `healthcheck` configurado:

```bash
docker compose up --build -d
curl http://127.0.0.1:8000/health
docker compose logs -f
```

Para encerrar e remover os recursos locais do Compose:

```bash
docker compose down
```

## Fluxo de CI/CD

### Pipeline de Integração Contínua (`.github/workflows/ci.yml`)

Acionado automaticamente em `push` e `pull_request` para a branch `main`, com permissão mínima (`permissions: contents: read`), composto por 4 jobs:

1. **`lint-test-security`:** instala Python 3.13 (com cache para `requirements*.txt`) e `requirements-dev.txt`, executa `ruff check .`, `ruff format --check .`, `bandit -r app health -ll`, `pip-audit -r requirements.txt`, `python manage.py check` e `coverage run manage.py test --verbosity=2 && coverage report --fail-under=90` (utilizando `secrets.DJANGO_SECRET_KEY` ou fallback efêmero exclusivo para testes em CI), gerando tabela resumo no `GITHUB_STEP_SUMMARY`.
2. **`terraform-validate`:** valida todos os arquivos em `infra/` com `hashicorp/setup-terraform@v3`, executando `terraform fmt -check`, `terraform init -backend=false` e `terraform validate`, registrando o resumo no `GITHUB_STEP_SUMMARY`.
3. **`docker-build-and-scan`:** depende de `lint-test-security`. Constrói a imagem com Docker Buildx, `APP_VERSION=${{ github.sha }}` e cache do GitHub Actions (`type=gha`), confirma `id -u` igual a `10001`, sobe o container endurecido (`--read-only --cap-drop ALL --security-opt no-new-privileges:true`) para smoke test real em `/`, `/health`, `/health/live` e `/health/ready` (validando `version`, `probe`, `db_latency_ms` e eco do cabeçalho `X-Request-ID`), exibe `docker logs` JSON, executa scan de vulnerabilidades com `aquasecurity/trivy-action@v0.36.0` (`severity: CRITICAL,HIGH`, `ignore-unfixed: true`, `exit-code: "0"`), gera SBOM em formato CycloneDX (`sbom-cyclonedx.json`) e publica o artefato `sbom-cyclonedx` com retenção de `30` dias.
4. **`notify-failure`:** executa apenas em caso de falha (`if: failure()`) em qualquer um dos três jobs anteriores. Envia notificação para `secrets.SLACK_WEBHOOK_URL` ou imprime aviso orientando como habilitar o secret no repositório.

Complementarmente, o arquivo [`.github/dependabot.yml`](.github/dependabot.yml) mantém verificações semanais automáticas para dependências `pip`, imagem base `docker`, provedores `terraform` (`/infra`) e `github-actions`.

### Pipeline de Entrega Contínua e Rollback (`.github/workflows/cd-aws.yml`)

Acionado manualmente via `workflow_dispatch` (evitando custos acidentais em AWS a cada commit de estudo), recebendo os parâmetros `action` (`deploy` ou `rollback`) e `rollback_image_tag`:

- **Autenticação segura sem chaves estáticas:** usa `permissions: id-token: write` e `aws-actions/configure-aws-credentials@v4` para assumir a role configurada em `secrets.AWS_OIDC_ROLE_ARN`.
- **Modo `deploy`:** realiza login no Amazon ECR, constrói e publica a imagem com a tag imutável do commit (`${{ github.sha }}`).
- **Modo `rollback`:** valida previamente no ECR se a `rollback_image_tag` informada existe via `aws ecr describe-images`.
- **Atualização do ECS:** baixa a Task Definition atual (`lacrei-saude-api-prod`), renderiza uma nova revisão apontando para a imagem alvo, registra a revisão, atualiza o serviço (`aws ecs update-service --force-new-deployment`) e aguarda estabilização (`aws ecs wait services-stable`). Ao final (`if: always()`), envia o status para o Slack caso `secrets.SLACK_WEBHOOK_URL` esteja definido.

## Estratégia de Deploy na AWS e Guia Prático com Terraform (`infra/`)

### Recursos Provisionados

- **Rede (`infra/network.tf`):** VPC dedicada (`10.0.0.0/16`) com DNS habilitado, 2 sub-redes públicas em AZs diferentes, Internet Gateway, tabela de rotas e dois Security Groups (`alb-sg` aceitando 80/443 da internet e `ecs-tasks-sg` aceitando TCP `8000` apenas do `alb-sg`).
- **Load Balancing, CloudFront e TLS (`infra/alb.tf` e `infra/cloudfront.tf`):**
  - **Modo padrão Free Tier sem domínio (`acm_certificate_arn = ""`):** cria uma distribuição **Amazon CloudFront** com certificado TLS gerenciado (`*.cloudfront.net`) redirecionando HTTP para HTTPS, repassando requisições sem cache (`min_ttl = 0`, `default_ttl = 0`, `max_ttl = 0`) ao ALB com o cabeçalho secreto `X-Origin-Verify` (gerado via `random_password`) e anexando a política `aws_cloudfront_response_headers_policy.security_headers` (HSTS `max-age=31536000; includeSubDomains`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: strict-origin-when-cross-origin` e `X-XSS-Protection`). O listener HTTP `80` do ALB aceita e encaminha para o Target Group **exclusivamente** requisições que possuam esse cabeçalho válido, retornando HTTP `403` para acessos diretos ao DNS do ALB.
  - **Modo com domínio próprio (`acm_certificate_arn` preenchido):** mantém os listeners HTTP `80` (redirect `301` para `443`) e HTTPS `443` direto no ALB com `ELBSecurityPolicy-TLS13-1-2-2021-06` e certificado ACM.
- **Registry e Segredos (`infra/ecr.tf` e `infra/secrets.tf`):** repositório ECR `lacrei-saude-api-prod` com `image_tag_mutability = "IMMUTABLE"`, `force_delete = true` (permitindo `terraform destroy` limpo mesmo com imagens publicadas), `scan_on_push = true`, criptografia AES256 e retenção das 10 imagens mais recentes; além de segredo no AWS Secrets Manager populado na criação inicial com `random_password` (`length = 50`) e `lifecycle { ignore_changes = [secret_string] }`, evitando `ResourceInitializationError` no primeiro boot do ECS e permitindo rotação fora do Terraform.
- **Computação e Auto Scaling (`infra/ecs.tf`):** cluster ECS com Container Insights ativo, Task Definition Fargate (`256` CPU / `512` MiB) com `readonlyRootFilesystem = true`, injeção de `APP_VERSION` e `DJANGO_SECRET_KEY` via Secrets Manager, serviço ECS com `deployment_circuit_breaker` e Auto Scaling por CPU (mínimo `1`, máximo `3`, alvo de `75%`).
- **IAM e OIDC (`infra/iam.tf`):** `ecs_task_execution` restrita ao pull no ECR, escrita no CloudWatch Log Group e leitura exata do ARN do segredo; `ecs_task` mínima; e provedor/role OIDC do GitHub Actions restrita à branch `main` do repositório identificado por `var.github_repository` (formato imutável `owner@id/repo@id` para este repositório).

### Passo a Passo para Provisionar (Turn-Key no Windows com Docker)

Os scripts em `scripts/` executam `hashicorp/terraform:1.10` e `amazon/aws-cli` em containers Docker (aproveitando também a AWS CLI v2 local quando instalada), aceitando sessões temporárias do `aws login` (perfil padrão `lacrei-free`, exportado em memória via `aws configure export-credentials`), `$HOME\.aws` ou variáveis `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` e `AWS_REGION` (padrão `us-east-2`).

1. **Autentique suas credenciais AWS localmente** (por exemplo `aws login --profile lacrei-free`, `$HOME\.aws\credentials` ou variáveis de ambiente da sessão PowerShell), confirme a identidade e o plano do projeto AWS e garanta que o Docker Desktop esteja em execução.
2. **Execute o deploy completo com um comando:**

```powershell
.\scripts\deploy-aws.ps1 -AwsRegion "us-east-2" -AwsProfile "lacrei-free"
```

O script executa automaticamente:
   - Validação de identidade AWS via `sts get-caller-identity`.
   - `terraform init` e criação inicial do repositório ECR (`-target=aws_ecr_repository.app`).
   - Login no ECR, build da imagem Docker multi-stage e push com a tag imutável do commit Git atual (`:<commit_sha>`).
   - `terraform apply -auto-approve` da stack completa (VPC, ALB, CloudFront HTTPS, Secrets Manager, ECS Fargate, CloudWatch e IAM OIDC) e exibição das URLs `public_https_url` e `health_endpoint_url`.

3. **(Opcional) Uso com domínio próprio e ACM ou execução manual do Terraform:** caso deseje usar certificado ACM direto no ALB, copie `infra/terraform.tfvars.example` para `infra/terraform.tfvars`, preencha `acm_certificate_arn`, e execute normalmente. Para rotacionar a chave `DJANGO_SECRET_KEY` fora do estado Terraform após o deploy:

```bash
aws secretsmanager put-secret-value \
  --secret-id lacrei-saude-api-prod/django-secret-key \
  --secret-string "sua-chave-secreta-forte-e-aleatoria" \
  --region us-east-2
```

4. **Configure os segredos no GitHub Actions:**
   - Em *Repository Settings > Secrets and variables > Actions*, crie `AWS_OIDC_ROLE_ARN` com o valor do output `github_actions_role_arn` gerado pelo Terraform.
   - Opcionalmente, adicione `SLACK_WEBHOOK_URL` para receber notificações de falha no CI e resultados do CD.
   - Execute o workflow **CD AWS ECS Fargate** com `action = deploy` para publicar novas versões pelo commit SHA e atualizar o serviço ECS.

### Cuidados com Custos (Free Tier) e Destruição Obrigatória

- **Atenção a cobranças contínuas:** recursos como Application Load Balancer, endereços IPv4 públicos e tasks ECS Fargate em execução 24/7 geram cobrança por hora após eventuais créditos/franquias do AWS Free Tier. A configuração padrão usa `desired_count = 1`, `256` CPU (0.25 vCPU), `512` MiB e evita NAT Gateway para manter o custo enxuto em laboratório.
- **Destruição obrigatória após testes ou avaliação:** execute o script abaixo assim que terminar de validar o ambiente em nuvem (o segredo no Secrets Manager usa `recovery_window_in_days = 0` e o ECR usa `force_delete = true` para garantir remoção de 100% dos recursos):

```powershell
.\scripts\destroy-aws.ps1 -AwsRegion "us-east-2" -AwsProfile "lacrei-free"
```

## Ambiente Publicado na AWS (us-east-2)

O ambiente de produção foi reprovisionado e validado em 18/12/2026 na região `us-east-2`, em um projeto AWS com plano gratuito ativo. A infraestrutura utiliza TLS via Amazon CloudFront, política de cabeçalhos de segurança na borda, container endurecido (`readonlyRootFilesystem = true`) e proteção de origem no Application Load Balancer:

- **URL base HTTPS (CloudFront):** [https://d296feorw1rp5n.cloudfront.net](https://d296feorw1rp5n.cloudfront.net) (distribuição `E36CHGW3YNMEUO`, status `Deployed`, `ResponseHeadersPolicyId = ecf40323-eb10-46d5-83d7-ed819fd0ff0d`)
- **Endpoint `GET /`:** `HTTP 200` com metadados operacionais e `version: "aff8aeb37690608d2bfcd7c991b88f9c8a9747fb"`
- **Endpoint público HTTPS (`GET /health`):** [https://d296feorw1rp5n.cloudfront.net/health](https://d296feorw1rp5n.cloudfront.net/health) retornando `HTTP 200` com `{"status": "ok", "service": "lacrei-saude-devops-api", "version": "aff8aeb37690608d2bfcd7c991b88f9c8a9747fb", "checks": {"database": "ok"}}` e cabeçalhos `X-Request-ID`, `Strict-Transport-Security: max-age=31536000; includeSubDomains`, `Cache-Control: no-store`, `Content-Security-Policy: default-src 'none'; frame-ancestors 'none'`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: strict-origin-when-cross-origin` e `Permissions-Policy`
- **Probes dedicados:** [`/health/live`](https://d296feorw1rp5n.cloudfront.net/health/live) retornando `HTTP 200` (`"probe": "liveness"`) e [`/health/ready`](https://d296feorw1rp5n.cloudfront.net/health/ready) retornando `HTTP 200` (`"probe": "readiness"`, `"db_latency_ms": 0.3` durante a validação)
- **Proteção do ALB (`X-Origin-Verify`):** requisições HTTP diretas ao DNS do ALB sem o cabeçalho secreto retornaram `HTTP 403 Forbidden`
- **ECS Fargate e Target Group:** cluster `lacrei-saude-api-prod-cluster`, serviço `lacrei-saude-api-prod-service`, revisão `lacrei-saude-api-prod:4` (`desiredCount = 1`, `runningCount = 1`, `rolloutState = COMPLETED`) e Target Group com estado `healthy`
- **Imagem imutável ECR:** SHA `aff8aeb37690608d2bfcd7c991b88f9c8a9747fb`, digest `sha256:736f6c6c5e04c6cc0a57c9a2e6bbfb3ad98f34b60b8b9576363a27c712e69c5c`
- **IAM OIDC para GitHub Actions:** provedor OIDC e role `lacrei-saude-api-prod-github-actions-role` provisionados com `create_github_oidc = true`
- **Observabilidade em tempo real:** logs JSON de linha única ativos no CloudWatch Logs (`/ecs/lacrei-saude-api-prod`) contendo `request_id`, `version`, `duration_ms` e `client_ip_masked` mascarado conforme LGPD
- **Drill real de rollback e roll-forward executado no ambiente anterior em `us-east-2`:** ciclo completo entre `lacrei-saude-api-prod:3` (`8176ecdd767e94747b85748e5e976af2cdf79285`), rollback para `lacrei-saude-api-prod:4` (especificação da revisão `2` com imagem `c597dde5897fbc83d487afe063ed711026683942`) e roll-forward de volta para `lacrei-saude-api-prod:3`, executado entre `2026-12-18T19:54:57Z` e `2026-12-18T20:00:36Z` (`339.5s` totais) com `HTTP 200` contínuo e zero downtime. A infraestrutura anterior foi descomissionada para controle de custos (detalhes em [docs/RUNBOOK.md](docs/RUNBOOK.md)).

### Validação do CD via GitHub Actions no ambiente atual

O ambiente atual passou por um novo ciclo real de deploy, rollback e roll-forward em 18/12/2026 (horário de Brasília), com autenticação AWS OIDC sem chaves de acesso estáticas. O commit implantado passou na [CI com SBOM CycloneDX](https://github.com/zlluska/lacrei-saude-devops/actions/runs/50428374638).

| Execução | Revisão ECS | Resultado |
| --- | --- | --- |
| [Deploy via OIDC](https://github.com/zlluska/lacrei-saude-devops/actions/runs/50428764223) | `:2` | Imagem `aff8aeb...` construída, publicada e implantada |
| [Rollback via ECR](https://github.com/zlluska/lacrei-saude-devops/actions/runs/50429343889) | `:3` | Imagem anterior `91f860e...` validada e restaurada |
| [Roll-forward com reutilização de tag](https://github.com/zlluska/lacrei-saude-devops/actions/runs/50429909929) | `:4` | Imagem `aff8aeb...` reutilizada e serviço estabilizado |

As três execuções finalizaram com sucesso. Todas as amostras de `/health` durante as transições de rollback e roll-forward retornaram HTTP 200, e a versão retornada acompanhou a troca de imagens. Os quatro endpoints foram novamente verificados na revisão final. A documentação complementar está disponível no [Notion público](https://excellent-protest-d95.notion.site/Desafio-T-cnico-DevOps-Lacrei-Sa-de-Runbook-e-Documenta-o-Complementar-43a7220889388195bf1ac018c9b82850).

## Monitoramento, Alertas e FinOps (Diferenciais)

Toda a observabilidade e governança de custos em nuvem estão definidas em `infra/monitoring.tf` e `infra/ecs.tf`:

- **CloudWatch Logs:** grupo `/ecs/lacrei-saude-api-prod` com retenção configurada para `14` dias (`retention_in_days = 14`), recebendo os fluxos JSON `stdout` e `stderr` do Gunicorn e Django.
- **Consultas salvas no CloudWatch Logs Insights:** duas queries provisionadas em `infra/monitoring.tf`: `lacrei-saude-api-prod/api-recent-json-logs` (inspeção de logs por `request_id`, `path`, `status_code`, `duration_ms` e `client_ip_masked`) e `lacrei-saude-api-prod/api-latency-and-5xx-stats` (agregação de volume, latência média, `p95` e contagem de erros 5xx por rota).
- **ECS Container Insights:** habilitado no cluster (`containerInsights = "enabled"`) para visibilidade granular de CPU, memória e rede das tasks.
- **CloudWatch Dashboard:** painel `lacrei-saude-api-prod-dashboard` com 4 gráficos (Utilização de CPU e Memória do ECS, RequestCount e códigos HTTP 2XX/4XX/5XX do ALB, Tempo de Resposta dos Targets e Contagem de Targets Saudáveis/Não Saudáveis).
- **3 Metric Alarms integrados ao AWS SNS (`lacrei-saude-api-prod-alerts`):**
  1. **Erros HTTP 5XX (`alb-target-5xx`):** dispara quando `HTTPCode_Target_5XX_Count >= 5` (soma em períodos de `60s`, por `2` períodos).
  2. **Alvos Não Saudáveis (`alb-unhealthy-hosts`):** dispara quando `UnHealthyHostCount >= 1` no Target Group (máximo em `60s`, por `2` períodos).
  3. **CPU Alta no ECS (`ecs-high-cpu`):** dispara quando `CPUUtilization > 80%` no serviço ECS (média em `60s`, por `2` períodos).
  - Quando `var.alert_email` é preenchido, o Terraform cria automaticamente a assinatura de e-mail no tópico SNS.
- **Guarda-chuva FinOps (`aws_budgets_budget.monthly_cost_guardrail`):** quando `var.alert_email` é informado, cria orçamento mensal de `USD 5` com alertas aos `80%` de custo realizado e `100%` de custo previsto.
- **Alertas no Slack pelo GitHub Actions:** notificação imediata em caso de falha do CI (`notify-failure` em `ci.yml`) e resumo de status após execuções do workflow `cd-aws.yml`.

## Proposta de Rollback

A arquitetura contempla quatro camadas complementares de recuperação rápida:

1. **Rollback Automático via ECS Deployment Circuit Breaker:** o serviço ECS possui `deployment_circuit_breaker { enable = true, rollback = true }`, com `deployment_minimum_healthy_percent = 100` e `deployment_maximum_percent = 200`. Se as novas tasks falharem no health check `/health`, o próprio ECS aborta a implantação e restaura a revisão saudável anterior sem intervenção humana.
2. **Blue/Green Traffic Shift no ALB:** ao operar com dois Target Groups (`Blue` estável e `Green` candidata), o ALB valida o endpoint `/health` na versão `Green` antes de direcionar usuários. Em caso de regressão funcional após a virada, o listener HTTPS `443` retorna 100% do tráfego para `Blue` em segundos.
3. **Reversão por Tag Imutável no Amazon ECR:** como o repositório ECR usa `image_tag_mutability = "IMMUTABLE"` e cada build de produção recebe a tag `${{ github.sha }}`, nunca há sobrescrita da tag `latest`. Para reverter, basta rodar o workflow `CD AWS ECS Fargate` (`cd-aws.yml`) selecionando `action = rollback` e informando o SHA estável em `rollback_image_tag`, ou executar diretamente:

```bash
aws ecs update-service \
  --cluster lacrei-saude-api-prod-cluster \
  --service lacrei-saude-api-prod-service \
  --task-definition lacrei-saude-api-prod:<revisao-anterior> \
  --force-new-deployment
```

4. **Rollback de Código no Git (`git revert`):** quando a falha decorre de alteração recém-mesclada na `main`, aplica-se `git revert <commit-problematico>`, mantendo histórico auditável e disparando o pipeline completo de CI antes de um novo deploy.

## Checklist de Segurança Aplicado

- [x] **Higiene de repositório (`.gitignore` e `.env.example`):** bloqueio de `.env`, `.env.*`, `db.sqlite3`, `.terraform/`, `*.tfstate` e `*.tfvars`; mantidos apenas templates de exemplo sem segredos.
- [x] **Gerenciamento de segredos:** ausência de chaves hardcoded; `DJANGO_SECRET_KEY` obrigatória via variável de ambiente quando `DEBUG=False`, uso de GitHub Secrets no CI/CD e AWS Secrets Manager em produção.
- [x] **CORS restritivo testado:** `CORS_ALLOW_ALL_ORIGINS = False`, `CORS_ALLOW_CREDENTIALS = False` e `CORS_ALLOWED_ORIGINS` controlada por variável de ambiente, validada por teste unitário comparando origem permitida e não permitida.
- [x] **HTTPS/TLS e cabeçalhos de segurança:** suporte a HTTPS turn-key via CloudFront (`*.cloudfront.net`) com `aws_cloudfront_response_headers_policy` e proteção `X-Origin-Verify` no ALB (ou terminação TLS 1.3 direta no ALB com certificado ACM `ELBSecurityPolicy-TLS13-1-2-2021-06`), `SECURE_PROXY_SSL_HEADER`, `SESSION_COOKIE_SECURE`, `CSRF_COOKIE_SECURE`, `SECURE_CONTENT_TYPE_NOSNIFF = True`, `X_FRAME_OPTIONS = "DENY"`, `SECURE_REFERRER_POLICY = "strict-origin-when-cross-origin"`, `Cache-Control: no-store`, `Content-Security-Policy`, `Permissions-Policy`, HSTS e `SECURE_REDIRECT_EXEMPT = [r"^health(?:/live|/ready)?/?$"]`.
- [x] **Container endurecido:** build multi-stage em `python:3.13-slim`, usuário não-root `appuser` (UID `10001`), `readonlyRootFilesystem = true` no ECS Fargate, `read_only: true` + `cap_drop: ALL` + `no-new-privileges:true` no Compose e no smoke test de CI, `.dockerignore` enxuto e ausência de ferramentas de desenvolvimento na imagem final.
- [x] **Menor privilégio em IAM e OIDC:** pipeline de CI com `permissions: contents: read`; pipeline de CD sem credenciais IAM estáticas via OIDC (`repo:<owner@id/repo@id>:ref:refs/heads/main`); role de execução do ECS restrita ao repositório ECR, Log Group e ARN exato do segredo.
- [x] **Análise estática, SCA, cobertura e SBOM:** **Ruff**, **Bandit** (`bandit -r app health -ll`), **pip-audit** (`pip-audit -r requirements.txt`), gate de cobertura de testes `>=90%`, **Trivy** (`CRITICAL,HIGH`) e geração de artefato **CycloneDX SBOM** (`sbom-cyclonedx`) no CI, além de **Dependabot**.

## Observabilidade

- **Logs JSON estruturados e conformidade LGPD (`app/logging_utils.py` e `app/middleware.py`):** `PYTHONUNBUFFERED=1` no container, emissão de logs em JSON de linha única (`timestamp`, `level`, `logger`, `service`, `version`, `request_id`, `message`, `method`, `path`, `status_code`, `duration_ms` e `client_ip_masked`), mascaramento de IPs IPv4/IPv6 e correlação ponta a ponta via cabeçalho `X-Request-ID`.
- **Probes de saúde e descoberta (`health/views.py`):**
  - `GET /`: metadados do serviço, `version` ativa e lista de probes.
  - `GET /health` (e `/health/`): verifica conectividade com o banco via `connection.ensure_connection()`, retornando HTTP `200` (`checks.database = "ok"`) ou HTTP `503` (`checks.database = "unavailable"`).
  - `GET /health/live`: probe de liveness (`"probe": "liveness"`) sem consulta ao banco.
  - `GET /health/ready`: probe de readiness (`"probe": "readiness"`) com medição de latência (`db_latency_ms`).
- **Visibilidade nos pipelines e runbook:** execução de cobertura `>=90%`, impressão dos logs JSON durante o smoke test `--read-only`, tabela do Trivy, artefato SBOM CycloneDX no GitHub Actions, consultas salvas no CloudWatch Logs Insights e procedimentos completos em [docs/RUNBOOK.md](docs/RUNBOOK.md).

## Erros Encontrados, Decisões Técnicas e Melhorias Futuras

### Erros e Ajustes Reais Durante a Construção

- **Falha intencional sem `DJANGO_SECRET_KEY` quando `DEBUG=False`:** ao executar a aplicação em modo de produção local sem definir `DJANGO_SECRET_KEY`, o `app/settings.py` levantou `ValueError`, validando a trava contra inicialização insegura (comportamento coberto por teste unitário dedicado).
- **Prevenção de loop `301` em health checks com `DJANGO_SECURE_SSL_REDIRECT`:** o ALB Target Group e o `HEALTHCHECK` do Docker consultam `http://<host>:8000/health` internamente sem cabeçalho HTTPS. Para evitar redirecionamentos `301` que marcariam o container como não saudável, foi configurado `SECURE_REDIRECT_EXEMPT = [r"^health/?$"]` e o mapeamento explícito de `health` e `health/` em `app/urls.py`.
- **Separação de `requirements.txt` e `requirements-dev.txt`:** inicialmente ferramentas de qualidade poderiam acabar na imagem final; a divisão permitiu que o estágio `builder` do Docker instale apenas runtime (`Django`, `django-cors-headers`, `gunicorn`), mantendo `ruff` e `bandit` restritos ao ambiente local e ao CI.
- **Uso de `ruff --no-cache` em containers sem escrita de cache:** ao validar lint e formatação dentro de containers montados com restrições de permissão ou sem diretório gravável de cache, o uso de `--no-cache` evitou falhas ao gravar `.ruff_cache`.
- **Tags imutáveis no ECR (`IMMUTABLE`):** impede reutilização silenciosa de tags como `latest` em produção, exigindo uso da tag única `${{ github.sha }}` no `cd-aws.yml` e garantindo rastreabilidade entre commit, imagem e revisão do ECS.
- **Descoberta do IP privado da task ECS Fargate para o health check do ALB (`DisallowedHost`):** durante o primeiro deploy em `us-east-2`, o `ELB-HealthChecker/2.0` consultou `/health` usando o IP privado dinâmico da ENI da task no modo `awsvpc` como cabeçalho `Host`, resultando em `HTTP 400`. A função `_get_ecs_task_ips()` adicionada em `app/settings.py` lê `ECS_CONTAINER_METADATA_URI_V4` (com fallback por hostname local) e adiciona o IP da task em `ALLOWED_HOSTS`, garantindo `TargetHealth = healthy` sem recorrer a `ALLOWED_HOSTS = ["*"]`.

### Decisões Técnicas

- **Gunicorn + `urllib.request` nativo no `HEALTHCHECK`:** substitui o `runserver` por servidor WSGI de produção e elimina a necessidade de instalar `curl` na imagem `python:3.13-slim`.
- **Separação entre CI contínuo e CD manual:** evita execuções automáticas contra a AWS a cada commit de estudo, mantendo validação completa em toda PR/push e deploy controlado sob demanda.
- **Sub-redes públicas com Security Group estrito vs NAT Gateway:** opção consciente para manter o laboratório compatível com controle de custos do Free Tier sem abrir a porta da aplicação (`8000`) para a internet.

### Melhorias Futuras

- Migração para **Amazon RDS (PostgreSQL)** em sub-redes privadas isoladas, acompanhada de NAT Gateway ou VPC Endpoints para ECR, Secrets Manager e CloudWatch.
- Ativação de **backend remoto Terraform** em bucket S3 criptografado com tabela DynamoDB para lock de estado (estrutura comentada pronta em `infra/versions.tf`).
- Inclusão de **AWS WAF** no Application Load Balancer e rate limiting na borda.
- Evolução do scan Trivy no CI para modo bloqueante (`exit-code: "1"`) após política formal de triagem e exceção de CVEs.

## Uso de IA e Refatoração

Durante o desenvolvimento, ferramentas de IA generativa foram utilizadas como apoio técnico para estruturar a API Django, elaborar o pipeline CI/CD, escrever os módulos Terraform e revisar a documentação.

- **Conformidade com a LGPD e Segurança:** nenhum segredo real, credencial AWS, chave privada ou dado pessoal foi enviado em prompts; todas as configurações sensíveis foram tratadas exclusivamente por meio de placeholders (`.env.example` e `infra/terraform.tfvars.example`).
- **Verificação e Refatoração Aplicadas:** o código passou por múltiplas rodadas de revisão e testes automatizados em ambiente containerizado, resultando em refatorações concretas sobre a versão inicial: exigência explícita de `DJANGO_SECRET_KEY` fora do modo debug, checagem real de conectividade de banco no `/health`, isenção do `/health` no redirect SSL, build Docker multi-stage sem usuário `root`, separação entre dependências de runtime e desenvolvimento, e criação da infraestrutura completa em Terraform com circuit breaker, OIDC e alarmes no CloudWatch/SNS.
