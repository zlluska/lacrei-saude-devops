# ADR 0002: Contêineres Imutáveis, Rootless e com Sistema de Arquivos Somente Leitura

Data: 2026-12-18
Status: Aceito

## Contexto

Contêineres que executam como usuário `root` (UID 0), mantêm compiladores ou ferramentas de build na imagem final, ou permitem escrita irrestrita no sistema de arquivos raiz ampliam significativamente a superfície de ataque caso ocorra alguma vulnerabilidade na camada de aplicação.

Além disso, plataformas de orquestração como Amazon ECS Fargate permitem restringir o sistema de arquivos raiz como somente leitura (`readonlyRootFilesystem = true`) e remover todas as capacidades Linux do kernel, mas aplicações Python/Gunicorn frequentemente falham nesses modos se tentarem gravar arquivos de heartbeat, bytecode ou banco SQLite local no diretório da aplicação.

## Decisão

Padronizamos o empacotamento e a execução do serviço no `Dockerfile`, `docker-compose.yml`, `infra/ecs.tf` e `app/settings.py` com as seguintes medidas:

1. **Build multi-stage sobre `python:3.13-slim`**:
   - O estágio `builder` cria um virtualenv isolado em `/opt/venv` e instala apenas as dependências de produção declaradas em `requirements.txt`.
   - O estágio `runtime` copia somente `/opt/venv` e o código da aplicação, deixando ferramentas de desenvolvimento (`ruff`, `bandit`, `coverage`, `pip-audit`) fora da imagem publicada.
   - Metadados de rastreabilidade são embutidos via `ARG APP_VERSION=dev`, `ENV APP_VERSION=${APP_VERSION}` e labels OCI (`org.opencontainers.image.*`).

2. **Execução não-privilegiada com UID/GID 10001**:
   - Criação explícita de `appgroup` (GID `10001`) e `appuser` (UID `10001`) com shell `/usr/sbin/nologin` e diretiva `USER appuser`.
   - O pipeline de CI valida em cada build que `id -u` dentro do contêiner retorna `10001`.

3. **Sistema de arquivos raiz somente leitura e remoção de capacidades**:
   - Em `infra/ecs.tf`, a definição de tarefa Fargate configura `readonlyRootFilesystem = true`.
   - Em `docker-compose.yml` e no smoke test de CI (`.github/workflows/ci.yml`), o contêiner é executado com `--read-only`, `--cap-drop ALL` e `--security-opt no-new-privileges:true`.
   - O comando `CMD` do Gunicorn utiliza `--worker-tmp-dir /dev/shm` para armazenar arquivos temporários de heartbeat dos workers em memória compartilhada, evitando falhas sem exigir montagem `--tmpfs /tmp` dedicada no CI.
   - Em `app/settings.py`, `DATABASES["default"]["NAME"]` utiliza `/dev/shm/lacrei.sqlite3` (ou `/tmp/lacrei.sqlite3` / `:memory:` como fallback) quando `DEBUG=False`, com `PYTHONDONTWRITEBYTECODE=1` para impedir escrita de arquivos `.pyc`.

## Alternativas Consideradas

1. **Imagem single-stage executando como `root`**: rejeitada por aumentar o tamanho da imagem, expor ferramentas desnecessárias e violar o princípio do menor privilégio.
2. **Usar `distroless` sem shell**: considerada para etapas futuras, porém `python:3.13-slim` com usuário `nologin` e `HEALTHCHECK` nativo em Python mantém compatibilidade simples com ECS Fargate e inspeção de runtime no CI.
3. **Manter rootfs gravável em produção**: rejeitada por permitir persistência de binários ou alteração de código em caso de comprometimento de processo.

## Consequências

### Positivas
- Redução expressiva de superfície de ataque: ausência de root, ausência de capacidades Linux extras e impossibilidade de alterar arquivos da aplicação em runtime.
- Compatibilidade total entre ambiente local (`docker-compose.yml`), smoke test no GitHub Actions (`--read-only --cap-drop ALL`) e AWS ECS Fargate (`readonlyRootFilesystem = true`).
- Rastreabilidade imediata da versão em execução via `APP_VERSION` exposto nos endpoints `/`, `/health`, `/health/live`, `/health/ready` e nos logs JSON.

### Negativas e Riscos
- Qualquer nova biblioteca ou recurso que tente gravar em `/app` ou `/var` falhará em runtime; o smoke test no CI com `--read-only` garante que esse tipo de regressão seja bloqueado antes do deploy.
- O banco SQLite em `/dev/shm` é efêmero por tarefa; caso a API evolua para persistência de dados de negócio, será obrigatório migrar `DATABASES` para um banco gerenciado (como Amazon RDS).
