# Desafio Técnico DevOps na Lacrei Saúde

API em **Python 3.13 + Django 5** com endpoint de verificação de saúde (`/health`), containerizada com **Docker** (build multi-stage e usuário não-root), automatizada com pipelines de **CI/CD no GitHub Actions** e infraestrutura provisionada como código com **Terraform na AWS** (ECS Fargate, Application Load Balancer com HTTPS/TLS, ECR imutável, Secrets Manager, CloudWatch e SNS).

## Visão Geral da Arquitetura

A solução foi projetada para equilibrar simplicidade operacional, segurança por padrão, observabilidade ponta a ponta e controle de custos na AWS:

- **Aplicação (`app/` e `health/`):** API Django 5 servida por **Gunicorn**, com endpoint `GET /health` (e `GET /health/`) validando conectividade com o banco de dados, cabeçalhos de segurança HTTP, CORS restritivo por variável de ambiente e logs direcionados a `stdout`/`stderr`.
- **Containerização (`Dockerfile` e `docker-compose.yml`):** imagem `python:3.13-slim` construída em dois estágios (`builder` e `runtime`), executando sem privilégios de `root` (`appuser`, UID `10001`), sem ferramentas de desenvolvimento na imagem final e com `HEALTHCHECK` nativo em Python.
- **CI/CD (`.github/workflows/`):** pipeline de integração contínua (`ci.yml`) com lint, formatação, análise estática de segurança (SAST), testes unitários, validação Terraform, build Docker, smoke test e varredura Trivy; além de pipeline de entrega contínua e rollback (`cd-aws.yml`) autenticado via **AWS OIDC**.
- **Infraestrutura AWS (`infra/`):** provisionamento completo com Terraform suportando dois modos de TLS: **HTTPS turn-key via CloudFront (`https://*.cloudfront.net/health`)** sem necessidade de domínio próprio quando `acm_certificate_arn` fica vazio (protegendo o ALB com o cabeçalho `X-Origin-Verify`), ou **HTTPS direto no ALB (TLS 1.3 via ACM)** quando `acm_certificate_arn` é informado; além de ECS Fargate com Deployment Circuit Breaker e Auto Scaling, ECR com `force_delete = true` e tags imutáveis, Secrets Manager com geração inicial automática de `DJANGO_SECRET_KEY`, IAM com menor privilégio, CloudWatch Logs, Dashboard, Alarmes e tópicos SNS.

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
    J1 -->|"Ruff + Bandit + Django Tests OK"| J3["ci.yml: docker-build-and-scan"]
    J3 -->|"Buildx + UID 10001 + Smoke /health + Trivy"| OK["CI Concluído"]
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
│   └── workflows/
│       ├── ci.yml                      # Pipeline de CI (Ruff, Bandit, testes Django, Terraform, Docker e Trivy)
│       └── cd-aws.yml                  # Pipeline manual de CD e rollback no AWS ECS Fargate via OIDC
├── app/
│   ├── __init__.py
│   ├── settings.py                     # Configurações via env vars, CORS, headers TLS/HSTS e logging
│   ├── urls.py                         # Rotas /health e /health/
│   └── wsgi.py                         # Ponto de entrada WSGI para o Gunicorn
├── health/
│   ├── __init__.py
│   ├── views.py                        # Endpoint GET /health com validação de banco de dados
│   └── tests.py                        # 7 testes unitários (health, 405, 503, headers, CORS e secret key)
├── infra/
│   ├── .terraform.lock.hcl             # Lockfile dos provedores AWS e Random
│   ├── alb.tf                          # ALB, Target Group, listeners condicionais (ACM ou CloudFront X-Origin-Verify)
│   ├── cloudfront.tf                   # Distribuição CloudFront HTTPS padrão + segredo X-Origin-Verify
│   ├── ecr.tf                          # Repositório ECR imutável (force_delete = true), scan on push e lifecycle policy
│   ├── ecs.tf                          # Cluster ECS (Container Insights), Task Definition, Service e Auto Scaling
│   ├── iam.tf                          # Roles de menor privilégio (ECS Execution/Task e GitHub OIDC)
│   ├── monitoring.tf                   # CloudWatch Log Group, Dashboard, 3 Metric Alarms e SNS
│   ├── network.tf                      # VPC, 2 subnets públicas, IGW, Route Table e Security Groups
│   ├── outputs.tf                      # Outputs úteis (public_https_url, health_endpoint_url, ECR, ALB, ECS, OIDC)
│   ├── secrets.tf                      # AWS Secrets Manager + geração inicial aleatória de DJANGO_SECRET_KEY
│   ├── terraform.tfvars.example        # Modelo de variáveis Terraform sem valores reais (acm_certificate_arn = "")
│   ├── variables.tf                    # Declaração das variáveis da infraestrutura
│   └── versions.tf                     # Versão do Terraform (>= 1.6.0), providers AWS (~> 5.0) e Random (~> 3.6)
├── scripts/
│   ├── deploy-aws.ps1                  # Deploy turn-key na AWS via Docker (sem instalar Terraform/AWS CLI no host)
│   └── destroy-aws.ps1                 # Destruição completa da infraestrutura AWS via Docker
├── .dockerignore                       # Exclusão de arquivos de infra, CI, git e dev do contexto Docker
├── .env.example                        # Modelo de variáveis de ambiente locais
├── .gitignore                          # Bloqueio de .env, caches Python, db.sqlite3 e arquivos .tfstate/.tfvars
├── Dockerfile                          # Build multi-stage python:3.13-slim com usuário não-root (UID 10001)
├── docker-compose.yml                  # Execução local simplificada em um comando
├── manage.py                           # CLI padrão do Django
├── pyproject.toml                      # Configuração do Ruff e exclusão de testes no Bandit
├── requirements.txt                    # Dependências de runtime (Django, django-cors-headers, Gunicorn)
├── requirements-dev.txt                # Dependências de desenvolvimento (herda requirements.txt + Ruff e Bandit)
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

4. Execute o lint, a formatação, a análise estática de segurança, os testes e suba o servidor:

```bash
ruff check .
ruff format --check .
bandit -r app health -ll
python manage.py check
python manage.py test --verbosity=2
python manage.py runserver 0.0.0.0:8000
```

5. Valide o endpoint `/health`:

```bash
curl http://127.0.0.1:8000/health
```

Resposta esperada (HTTP `200`):

```json
{"status": "ok", "service": "lacrei-saude-devops-api", "checks": {"database": "ok"}}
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

1. **`lint-test-security`:** instala Python 3.13 (com cache para `requirements*.txt`) e `requirements-dev.txt`, executa `ruff check .`, `ruff format --check .`, `bandit -r app health -ll`, `python manage.py check` e `python manage.py test --verbosity=2` (utilizando `secrets.DJANGO_SECRET_KEY` ou fallback efêmero exclusivo para testes em CI).
2. **`terraform-validate`:** valida todos os arquivos em `infra/` com `hashicorp/setup-terraform@v3`, executando `terraform fmt -check`, `terraform init -backend=false` e `terraform validate`.
3. **`docker-build-and-scan`:** depende de `lint-test-security`. Constrói a imagem com Docker Buildx e cache do GitHub Actions (`type=gha`), confirma `id -u` igual a `10001`, sobe o container para um smoke test real em `http://127.0.0.1:8000/health` (validando retorno JSON `status == "ok"`), exibe `docker logs` e executa scan de vulnerabilidades com `aquasecurity/trivy-action@v0.36.0` (`severity: CRITICAL,HIGH`, `ignore-unfixed: true`, `exit-code: "0"` para relatório não bloqueante).
4. **`notify-failure`:** executa apenas em caso de falha (`if: failure()`) em qualquer um dos três jobs anteriores. Envia notificação para `secrets.SLACK_WEBHOOK_URL` ou imprime aviso orientando como habilitar o secret no repositório.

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
  - **Modo padrão Free Tier sem domínio (`acm_certificate_arn = ""`):** cria uma distribuição **Amazon CloudFront** com certificado TLS gerenciado (`*.cloudfront.net`) redirecionando HTTP para HTTPS, repassando requisições sem cache (`min_ttl = 0`, `default_ttl = 0`, `max_ttl = 0`) ao ALB com o cabeçalho secreto `X-Origin-Verify` (gerado via `random_password`). O listener HTTP `80` do ALB aceita e encaminha para o Target Group **exclusivamente** requisições que possuam esse cabeçalho válido, retornando HTTP `403` para acessos diretos ao DNS do ALB.
  - **Modo com domínio próprio (`acm_certificate_arn` preenchido):** mantém os listeners HTTP `80` (redirect `301` para `443`) e HTTPS `443` direto no ALB com `ELBSecurityPolicy-TLS13-1-2-2021-06` e certificado ACM.
- **Registry e Segredos (`infra/ecr.tf` e `infra/secrets.tf`):** repositório ECR `lacrei-saude-api-prod` com `image_tag_mutability = "IMMUTABLE"`, `force_delete = true` (permitindo `terraform destroy` limpo mesmo com imagens publicadas), `scan_on_push = true`, criptografia AES256 e retenção das 10 imagens mais recentes; além de segredo no AWS Secrets Manager populado na criação inicial com `random_password` (`length = 50`) e `lifecycle { ignore_changes = [secret_string] }`, evitando `ResourceInitializationError` no primeiro boot do ECS e permitindo rotação fora do Terraform.
- **Computação e Auto Scaling (`infra/ecs.tf`):** cluster ECS com Container Insights ativo, Task Definition Fargate (`256` CPU / `512` MiB), injeção de `DJANGO_SECRET_KEY` via Secrets Manager, serviço ECS com `deployment_circuit_breaker` e Auto Scaling por CPU (mínimo `1`, máximo `3`, alvo de `75%`).
- **IAM e OIDC (`infra/iam.tf`):** `ecs_task_execution` restrita ao pull no ECR, escrita no CloudWatch Log Group e leitura exata do ARN do segredo; `ecs_task` mínima; e provedor/role OIDC do GitHub Actions restrita ao repositório informado em `var.github_repository`.

### Passo a Passo para Provisionar (Turn-Key no Windows com Docker)

Os scripts em `scripts/` executam `hashicorp/terraform:1.10` e `amazon/aws-cli` em containers Docker (aproveitando também a AWS CLI v2 local quando instalada), aceitando sessões temporárias do `aws login` (perfil padrão `lacrei-devops`, exportado em memória via `aws configure export-credentials`), `$HOME\.aws` ou variáveis `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` e `AWS_REGION` (padrão `us-east-2`).

1. **Autentique suas credenciais AWS localmente** (por exemplo `aws login --profile lacrei-devops`, `$HOME\.aws\credentials` ou variáveis de ambiente da sessão PowerShell) e garanta que o Docker Desktop esteja em execução.
2. **Execute o deploy completo com um comando:**

```powershell
.\scripts\deploy-aws.ps1 -AwsRegion "us-east-2" -AwsProfile "lacrei-devops"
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
.\scripts\destroy-aws.ps1 -AwsRegion "us-east-2" -AwsProfile "lacrei-devops"
```

## Ambiente Publicado na AWS (us-east-2)

O ambiente de produção foi provisionado e validado na região `us-east-2` com TLS via Amazon CloudFront e proteção de origem no Application Load Balancer:

- **Endpoint público HTTPS (`/health`):** [https://d1gsfjheyyzumf.cloudfront.net/health](https://d1gsfjheyyzumf.cloudfront.net/health)
- **URL base HTTPS (CloudFront):** [https://d1gsfjheyyzumf.cloudfront.net](https://d1gsfjheyyzumf.cloudfront.net) (distribuição `E2E8726WP9VTQ4`, status `Deployed`)
- **Resposta validada (`GET /health` via HTTPS):** `HTTP 200` com payload `{"status": "ok", "service": "lacrei-saude-devops-api", "checks": {"database": "ok"}}`
- **Proteção do ALB (`X-Origin-Verify`):** requisições HTTP diretas ao DNS do ALB (`http://lacrei-saude-api-prod-alb-312763758.us-east-2.elb.amazonaws.com/health`) sem o cabeçalho secreto retornam `HTTP 403 Forbidden`
- **ECS Fargate e Target Group:** cluster `lacrei-saude-api-prod-cluster`, serviço `lacrei-saude-api-prod-service` (`desiredCount = 1`, `runningCount = 1`, `rolloutState = COMPLETED`) e Target Group com estado `healthy`
- **IAM OIDC para GitHub Actions:** provedor OIDC e role `lacrei-saude-api-prod-github-actions-role` provisionados com `create_github_oidc = true`
- **Observabilidade em tempo real:** logs ativos no CloudWatch Logs (`/ecs/lacrei-saude-api-prod`) confirmando inicialização do Gunicorn, health checks `200` do `ELB-HealthChecker/2.0` e chamadas `200` via `Amazon CloudFront`

## Monitoramento e Alertas (Diferenciais)

Toda a observabilidade em nuvem está definida em `infra/monitoring.tf` e `infra/ecs.tf`:

- **CloudWatch Logs:** grupo `/ecs/lacrei-saude-api-prod` com retenção configurada para `14` dias (`retention_in_days = 14`), recebendo os fluxos `stdout` e `stderr` do Gunicorn e Django.
- **ECS Container Insights:** habilitado no cluster (`containerInsights = "enabled"`) para visibilidade granular de CPU, memória e rede das tasks.
- **CloudWatch Dashboard:** painel `lacrei-saude-api-prod-dashboard` com 4 gráficos (Utilização de CPU e Memória do ECS, RequestCount e códigos HTTP 2XX/4XX/5XX do ALB, Tempo de Resposta dos Targets e Contagem de Targets Saudáveis/Não Saudáveis).
- **3 Metric Alarms integrados ao AWS SNS (`lacrei-saude-api-prod-alerts`):**
  1. **Erros HTTP 5XX (`alb-target-5xx`):** dispara quando `HTTPCode_Target_5XX_Count >= 5` (soma em períodos de `60s`, por `2` períodos).
  2. **Alvos Não Saudáveis (`alb-unhealthy-hosts`):** dispara quando `UnHealthyHostCount >= 1` no Target Group (máximo em `60s`, por `2` períodos).
  3. **CPU Alta no ECS (`ecs-high-cpu`):** dispara quando `CPUUtilization > 80%` no serviço ECS (média em `60s`, por `2` períodos).
  - Quando `var.alert_email` é preenchido, o Terraform cria automaticamente a assinatura de e-mail no tópico SNS.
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
- [x] **HTTPS/TLS e cabeçalhos de segurança:** suporte a HTTPS turn-key via CloudFront (`*.cloudfront.net`) com proteção `X-Origin-Verify` no ALB ou terminação TLS 1.3 direta no ALB com certificado ACM (`ELBSecurityPolicy-TLS13-1-2-2021-06`), `SECURE_PROXY_SSL_HEADER`, `SESSION_COOKIE_SECURE`, `CSRF_COOKIE_SECURE`, `SECURE_CONTENT_TYPE_NOSNIFF = True`, `X_FRAME_OPTIONS = "DENY"`, `SECURE_REFERRER_POLICY = "strict-origin-when-cross-origin"`, HSTS condicional e `SECURE_REDIRECT_EXEMPT = [r"^health/?$"]`.
- [x] **Container endurecido:** build multi-stage em `python:3.13-slim`, usuário não-root `appuser` (UID `10001`), `.dockerignore` enxuto e ausência de ferramentas de desenvolvimento ou scripts shell na imagem final.
- [x] **Menor privilégio em IAM e OIDC:** pipeline de CI com `permissions: contents: read`; pipeline de CD sem credenciais IAM estáticas via OIDC (`repo:<owner/repo>:*`); role de execução do ECS restrita ao repositório ECR, Log Group e ARN exato do segredo.
- [x] **Análise estática e scan de vulnerabilidades:** **Bandit** (`bandit -r app health -ll`) no código Python e **Trivy** (`CRITICAL,HIGH`) na imagem Docker gerada pelo CI.

## Observabilidade

- **Logs estruturados em `stdout`/`stderr`:** `PYTHONUNBUFFERED=1` no container e configuração `LOGGING` em `app/settings.py` com `StreamHandler` para `django` e `health`, somados às flags `--access-logfile -` e `--error-logfile -` do Gunicorn, sem registro de segredos ou dados sensíveis.
- **Endpoint `/health` com checagem real de dependência:** as views `GET /health` e `GET /health/` executam `connection.ensure_connection()` para validar conectividade com o banco de dados:
  - Sucesso: HTTP `200` com `{"status": "ok", "service": "lacrei-saude-devops-api", "checks": {"database": "ok"}}`.
  - Falha de banco: HTTP `503` com `{"status": "error", "service": "lacrei-saude-devops-api", "checks": {"database": "unavailable"}}` e registro de erro via `logger.exception`.
- **Visibilidade nos pipelines:** execução dos testes com `--verbosity=2`, impressão do `docker logs` durante o smoke test, tabela do Trivy e checagens de formatação/validação do Terraform registradas no GitHub Actions.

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
