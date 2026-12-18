.PHONY: all lint security test tf-validate docker-smoke

PYTHON_IMAGE := python:3.13-slim
TERRAFORM_IMAGE := hashicorp/terraform:1.10
SMOKE_IMAGE := lacrei-saude-api:smoke
SMOKE_CONTAINER := lacrei-saude-smoke
APP_VERSION ?= local-make

all: lint security test tf-validate docker-smoke

lint:
	docker run --rm -v "$(CURDIR):/workspace" -w /workspace $(PYTHON_IMAGE) sh -c "pip install --no-cache-dir -q -r requirements-dev.txt && ruff check --no-cache . && ruff format --no-cache --check ."

security:
	docker run --rm -v "$(CURDIR):/workspace" -w /workspace $(PYTHON_IMAGE) sh -c "pip install --no-cache-dir -q -r requirements-dev.txt && bandit -r app health -ll && pip-audit -r requirements.txt"

test:
	docker run --rm -v "$(CURDIR):/workspace" -w /workspace -e DJANGO_SECRET_KEY=local-make-secret-key -e DJANGO_DEBUG=False -e DJANGO_ALLOWED_HOSTS=localhost,127.0.0.1,testserver $(PYTHON_IMAGE) sh -c "pip install --no-cache-dir -q -r requirements-dev.txt && python manage.py check && coverage run manage.py test --verbosity=2 && coverage report --fail-under=90; rc=$$?; rm -f .coverage; exit $$rc"

tf-validate:
	docker run --rm -v "$(CURDIR)/infra:/workspace" -w /workspace $(TERRAFORM_IMAGE) fmt -check
	docker run --rm -v "$(CURDIR)/infra:/workspace" -w /workspace $(TERRAFORM_IMAGE) init -backend=false
	docker run --rm -v "$(CURDIR)/infra:/workspace" -w /workspace $(TERRAFORM_IMAGE) validate
	rm -rf infra/.terraform

docker-smoke:
	docker compose config -q
	docker build --build-arg APP_VERSION=$(APP_VERSION) -t $(SMOKE_IMAGE) .
	test "$$(docker run --rm $(SMOKE_IMAGE) id -u)" = "10001"
	docker rm -f $(SMOKE_CONTAINER) >/dev/null 2>&1 || true
	docker run -d --name $(SMOKE_CONTAINER) --read-only --cap-drop ALL --security-opt no-new-privileges:true -e DJANGO_SECRET_KEY=local-smoke-secret-key -e DJANGO_DEBUG=False -e DJANGO_ALLOWED_HOSTS=localhost,127.0.0.1 -e APP_VERSION=$(APP_VERSION) $(SMOKE_IMAGE) >/dev/null
	docker exec $(SMOKE_CONTAINER) python -c "import json, time, urllib.request; \
ready = False; \
for _ in range(30): \
    try: \
        if urllib.request.urlopen('http://127.0.0.1:8000/health/live', timeout=2).status == 200: ready = True; break \
    except Exception: time.sleep(0.5); \
assert ready, 'container not ready'; \
for p in ('/', '/health', '/health/live', '/health/ready'): \
    r = urllib.request.urlopen('http://127.0.0.1:8000' + p, timeout=3); \
    body = json.loads(r.read().decode()); \
    assert r.status == 200 and r.headers.get('X-Request-ID'), p; \
    if p == '/health': assert body.get('status') == 'ok' and body.get('version') == '$(APP_VERSION)', body; \
    print(p, r.status, r.headers.get('X-Request-ID'))" ; \
	rc=$$?; docker rm -f $(SMOKE_CONTAINER) >/dev/null 2>&1 || true; docker rmi $(SMOKE_IMAGE) >/dev/null 2>&1 || true; exit $$rc
