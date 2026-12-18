# Desafio Técnico DevOps na Lacrei Saúde

API simples em **Python 3.13 + Django 5** com endpoint `/health`, containerizada com **Docker** e automatizada com pipeline de **CI/CD no GitHub Actions**, seguindo boas práticas de segurança, observabilidade, deploy e rollback.

## Visão Geral da Arquitetura

- **Aplicação:** API Django 5 com endpoint `GET /health` (retorna HTTP `200` com JSON de status) e cabeçalhos de segurança configurados.
- **Containerização:** `Dockerfile` enxuto baseado em `python:3.13-slim`, rodando com usuário não-root (`appuser`), servidor WSGI `gunicorn`, `HEALTHCHECK` nativo e `.dockerignore` configurado.
- **CI/CD:** Workflow no GitHub Actions (`.github/workflows/ci.yml`) com lint (`ruff`), testes automatizados (`manage.py test`), build da imagem Docker e smoke test do container.

## Estrutura do Projeto

```text
.
├── .github/
│   └── workflows/
│       └── ci.yml          # Pipeline CI/CD (Ruff, testes e build Docker)
├── app/
│   ├── settings.py         # Configurações via variáveis de ambiente, CORS e logs
│   ├── urls.py             # Rotas da aplicação (/health)
│   └── wsgi.py             # Ponto de entrada WSGI para o Gunicorn
├── health/
│   ├── views.py            # View do endpoint /health
│   └── tests.py            # Testes automatizados da API e headers
├── manage.py
├── pyproject.toml          # Configuração do Ruff
├── requirements.txt        # Dependências Python
├── .env.example            # Modelo de variáveis de ambiente (sem segredos reais)
├── .gitignore              # Proteção contra versionamento de .env e artefatos
├── .dockerignore           # Redução do contexto de build Docker
├── Dockerfile              # Imagem enxuta e segura com usuário não-root
└── README.md
```

## Como Rodar a Aplicação

### 1. Rodando localmente (Python 3.13)

1. Crie e ative um ambiente virtual:

```bash
python -m venv .venv
# Linux/macOS:
source .venv/bin/activate
# Windows (PowerShell):
.venv\Scripts\Activate.ps1
```

2. Instale as dependências:

```bash
pip install -r requirements.txt
```

3. Crie o arquivo `.env` a partir do `.env.example` (não versione o `.env`) e defina as variáveis no shell:

```bash
cp .env.example .env
```

No PowerShell:

```powershell
$env:DJANGO_SECRET_KEY="chave-local-apenas-para-desenvolvimento"
$env:DJANGO_DEBUG="True"
$env:DJANGO_ALLOWED_HOSTS="localhost,127.0.0.1"
```

4. Execute o lint, os testes e o servidor:

```bash
ruff check .
ruff format --check .
python manage.py test
python manage.py runserver 0.0.0.0:8000
```

5. Teste o endpoint:

```bash
curl http://127.0.0.1:8000/health
```

Resposta esperada:

```json
{"status": "ok", "service": "lacrei-saude-devops-api"}
```

### 2. Rodando com Docker

1. Faça o build da imagem:

```bash
docker build -t lacrei-saude-devops-api:local .
```

2. Execute o container passando as variáveis de ambiente de forma segura (sem embutir segredos na imagem):

```bash
docker run -d --name lacrei-api -p 8000:8000 \
  -e DJANGO_SECRET_KEY="chave-local-apenas-para-teste" \
  -e DJANGO_DEBUG="False" \
  -e DJANGO_ALLOWED_HOSTS="localhost,127.0.0.1" \
  lacrei-saude-devops-api:local
```

3. Valide o endpoint e os logs em `stdout`/`stderr`:

```bash
curl http://127.0.0.1:8000/health
docker logs lacrei-api
```

4. Para parar e remover o container:

```bash
docker rm -f lacrei-api
```

## Fluxo de CI/CD

O pipeline é acionado automaticamente em `push` e `pull_request` para a branch `main`.

```mermaid
flowchart LR
    A["Push ou Pull Request (main)"] --> B["Job 1: lint-and-test"]
    B --> C["Ruff Lint e Format Check"]
    C --> D["Testes Django (manage.py test)"]
    D --> E["Job 2: docker-build"]
    E --> F["Build da Imagem Docker (Buildx)"]
    F --> G["Smoke Test (/health) e Verificação de Logs"]
```

### Etapas do Pipeline

1. **Lint e Formatação (`ruff`):** garante padrão de código limpo e detecção precoce de erros de sintaxe ou imports.
2. **Testes Automatizados (`manage.py test`):** valida o comportamento do endpoint `/health`, rejeição de métodos não permitidos (`405` em `POST`) e presença de cabeçalhos de segurança.
3. **Build Docker e Smoke Test:** constrói a imagem com cache do GitHub Actions (`type=gha`), sobe o container em execução isolada, valida resposta HTTP `200` no `/health` e exibe os logs emitidos pelo Gunicorn/Django.

## Estratégia de Deploy (Arquitetura Proposta na AWS)

Embora o deploy em nuvem seja opcional neste desafio, a arquitetura recomendada para produção na AWS prioriza segurança, alta disponibilidade e baixo esforço operacional:

1. **Registry de Imagens (Amazon ECR):** a cada merge na `main`, o pipeline autentica via **OIDC** (OpenID Connect, sem chaves IAM estáticas) e envia a imagem Docker marcada com a tag imutável do commit (`${{ github.sha }}`).
2. **Computação (AWS ECS com Fargate):** executa os containers sem necessidade de gerenciar servidores EC2, mantendo o princípio de usuário não-root e escalabilidade automática (Auto Scaling) baseada em CPU/memória.
3. **Entrada e TLS (Application Load Balancer + ACM):** todo o tráfego externo passa pelo ALB com redirecionamento obrigatório de HTTP (`80`) para HTTPS (`443`), utilizando certificado gerenciado pelo **AWS Certificate Manager (ACM)**. O ALB consulta periodicamente o endpoint `/health` para rotear tráfego apenas para tasks saudáveis.
4. **Segredos (AWS Secrets Manager):** variáveis sensíveis como `DJANGO_SECRET_KEY` e credenciais de banco são armazenadas no Secrets Manager e injetadas na Task Definition em tempo de execução, nunca no código ou na imagem.
5. **Rede e Acesso (VPC + IAM):** tasks do ECS em sub-redes privadas (sem IP público direto), Security Groups permitindo entrada apenas da porta `8000` vinda do ALB e roles IAM seguindo estritamente o princípio do menor privilégio.

## Proposta de Rollback

Para garantir recuperação rápida e segura em caso de falha após um deploy:

1. **Estratégia Principal (Blue/Green no ECS com ALB):**
   - A nova versão (`Green`) sobe em paralelo à versão estável (`Blue`).
   - O ALB só direciona tráfego para `Green` após o `/health` responder `200 OK` de forma consistente.
   - Se ocorrer erro de aplicação ou aumento de latência/5xx, o listener do ALB volta imediatamente 100% do tráfego para o Target Group `Blue` em segundos.
2. **Estratégia de Contingência (Revert de Imagem Docker por Tag Imutável):**
   - Como todas as imagens no ECR são marcadas com o SHA do commit (`<repo>:<sha>`), nunca dependemos da tag mutável `latest`.
   - Em caso de falha, atualiza-se a Task Definition do ECS para apontar para a revisão anterior (com a imagem `<sha-estavel>`) e força-se um novo deployment:
     ```bash
     aws ecs update-service --cluster lacrei-cluster --service lacrei-api --task-definition lacrei-api:<revisao-anterior>
     ```
3. **Rollback de Código no Git:**
   - Caso a falha tenha origem no código recém-mesclado, executa-se `git revert <commit-problematico>` na branch `main` para preservar o histórico auditável e acionar automaticamente o pipeline de CI/CD com a versão corrigida.

## Checklist de Segurança Aplicado

- [x] **Proteção contra vazamento no Git:** `.env` e arquivos locais bloqueados no `.gitignore`; fornecido apenas `.env.example` com placeholders.
- [x] **Gerenciamento de segredos:** ausência de segredos hardcoded; `DJANGO_SECRET_KEY` exigida via variável de ambiente quando `DEBUG=False` e uso de `secrets.DJANGO_SECRET_KEY` no GitHub Actions (com recomendação de AWS Secrets Manager em produção).
- [x] **Container com usuário não-root:** `Dockerfile` cria e utiliza `appuser` (UID `10001`), reduzindo impacto de eventual comprometimento do processo.
- [x] **Imagem enxuta e contexto limpo:** uso de `python:3.13-slim`, `--no-cache-dir` no `pip` e `.dockerignore` removendo `.git`, `.env` e caches do build.
- [x] **CORS restritivo por padrão:** configurado via `django-cors-headers` com `CORS_ALLOWED_ORIGINS` controlado por variável de ambiente e `CORS_ALLOW_CREDENTIALS = False`.
- [x] **Cabeçalhos de segurança:** `X_FRAME_OPTIONS = "DENY"`, `SECURE_CONTENT_TYPE_NOSNIFF = True` e cookies seguros habilitados quando `DEBUG=False`.
- [x] **HTTPS/TLS e Menor Privilégio (arquitetados):** terminação TLS no ALB com ACM, tasks em sub-redes privadas e autenticação CI/CD via OIDC com permissões mínimas (`permissions: contents: read` no workflow).

## Observabilidade

- **Aplicação e Container:** `PYTHONUNBUFFERED=1` e `LOGGING` configurado para enviar logs formatados de `django` e `health` diretamente para `stdout`/`stderr`, além de `--access-logfile -` e `--error-logfile -` no Gunicorn. Isso permite inspeção imediata com `docker logs` e coleta nativa por agentes como AWS CloudWatch Logs.
- **Pipeline CI/CD:** cada execução no GitHub Actions registra o detalhamento de lint, verbosidade dos testes (`--verbosity=2`) e saída de logs do container no smoke test.

## Erros Encontrados, Decisões Técnicas e Melhorias Futuras

### Erros e Ajustes Durante a Construção
- **Falha de startup sem `DJANGO_SECRET_KEY` com `DEBUG=False`:** ao testar a aplicação em modo de produção local (`DEBUG=False`), o Django levantou `ValueError` corretamente porque a chave não estava definida. Isso confirmou a proteção contra execução insegura em produção e orientou o uso explícito da variável de ambiente tanto no `docker run` quanto no workflow do GitHub Actions.
- **Compatibilidade de rota `/health` com e sem barra final:** para evitar redirecionamentos `301` indesejados em health checks de Load Balancers que chamam `/health` sem barra final, ambas as rotas (`health` e `health/`) foram mapeadas diretamente em `app/urls.py`.

### Decisões Técnicas
- **Escolha do `pip` + `requirements.txt`:** opção simples, rápida e amplamente suportada no `python:3.13-slim` e no cache nativo do GitHub Actions.
- **Healthcheck sem `curl` no container:** o `HEALTHCHECK` do `Dockerfile` utiliza `urllib.request` nativo do Python 3.13, evitando instalar pacotes extras no sistema operacional da imagem.
- **Gunicorn como servidor WSGI:** escolhido no lugar do `runserver` do Django por ser adequado para produção e suportar múltiplos workers com logs em `stdout`/`stderr`.

### Melhorias Futuras Propostas
- Provisionamento da infraestrutura AWS (VPC, ECR, ECS Fargate, ALB, ACM e CloudWatch) usando **Terraform** com estado remoto em S3.
- Adição de verificação de vulnerabilidades na imagem Docker (ex.: **Trivy**) e análise estática de segurança em Python (ex.: **Bandit**) no pipeline de CI.
- Endpoint `/health/ready` separado para checar conectividade com banco de dados relacional (PostgreSQL/RDS) e cache em produção.
- Configuração de alarmes no **AWS CloudWatch** integrados ao **AWS SNS** ou Slack para taxa de erros 5xx e falha de health check.

## Uso de IA e Refatoração

Neste projeto, foi utilizado assistente de IA (Antigravity / Gemini) como apoio passo a passo para estruturar a aplicação Django, configurar o `Dockerfile`, montar o workflow do GitHub Actions e revisar a documentação.

- **Cuidados com LGPD e Segurança:** nenhum segredo real, token de acesso ou dado pessoal foi enviado nos prompts; todas as variáveis foram tratadas com placeholders.
- **Limitações observadas e refatoração:** a primeira abordagem simples de `settings.py` poderia deixar uma chave padrão ativa mesmo com `DEBUG=False`, o que foi refatorado para lançar exceção explícita caso `DJANGO_SECRET_KEY` não seja informada em produção. Além disso, o `HEALTHCHECK` foi refatorado para usar `urllib.request` nativo em vez de depender de `curl` na imagem `slim`, e todos os comandos de lint, testes e build Docker foram validados diretamente em ambiente local antes da entrega.
