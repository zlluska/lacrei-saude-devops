# ADR 0001: Terminação HTTPS via CloudFront com Cabeçalho X-Origin-Verify

Data: 2026-12-18
Status: Aceito

## Contexto

A API da Lacrei Saúde precisa expor tráfego público exclusivamente sobre HTTPS com certificado confiável por navegadores e clientes HTTP, mantendo custo mínimo em AWS (Free Tier) e sem exigir a compra imediata de um domínio customizado no Route 53 com validação de certificado no AWS Certificate Manager (ACM).

Ao mesmo tempo, o Application Load Balancer (ALB) provisionado em `infra/alb.tf` não pode aceitar certificados do ACM sem um domínio próprio associado, o que deixaria o tráfego público restrito a HTTP puro caso o ALB fosse exposto diretamente sem proteção adicional.

## Decisão

Adotamos uma arquitetura condicional controlada pela variável `var.acm_certificate_arn` em `infra/variables.tf`, `infra/cloudfront.tf` e `infra/alb.tf`:

1. Quando `var.acm_certificate_arn` está vazio (modo padrão sem domínio customizado):
   - Uma distribuição Amazon CloudFront (`aws_cloudfront_distribution.api`) atua como ponto de entrada público com `viewer_protocol_policy = "redirect-to-https"` e certificado gerenciado `*.cloudfront.net`.
   - O CloudFront adiciona o cabeçalho secreto `X-Origin-Verify` (gerado via `random_password.origin_verify` com 32 caracteres) em todas as requisições encaminhadas à origem do ALB.
   - Uma política de cabeçalhos de segurança (`aws_cloudfront_response_headers_policy.security_headers`) injeta HSTS (`max-age=31536000; includeSubDomains`), `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: strict-origin-when-cross-origin` e `X-XSS-Protection` diretamente na borda.
   - O listener HTTP na porta 80 do ALB (`aws_lb_listener.http_cloudfront`) bloqueia qualquer acesso direto que contorne o CloudFront retornando HTTP `403 Forbidden` por padrão, encaminhando tráfego ao Target Group somente na regra `aws_lb_listener_rule.cloudfront_origin_verify` quando o header `X-Origin-Verify` corresponde exatamente ao segredo gerado.
   - O cache na borda é desabilitado (`min_ttl = 0`, `default_ttl = 0`, `max_ttl = 0`) com encaminhamento de `query_string` e cabeçalhos de CORS (`Origin`, `Access-Control-Request-Method`, `Access-Control-Request-Headers`), preservando o comportamento dinâmico da API.

2. Quando `var.acm_certificate_arn` é informado (modo com domínio customizado):
   - Os recursos do CloudFront são omitidos via `count`.
   - O ALB ativa redirecionamento HTTP 80 para HTTPS 443 (`HTTP_301`) e termina TLS diretamente na porta 443 com a política `ELBSecurityPolicy-TLS13-1-2-2021-06`.

## Alternativas Consideradas

1. **Expor o ALB diretamente em HTTP (porta 80)**: rejeitada por trafegar dados sem criptografia em trânsito e falhar requisitos básicos de segurança em produção.
2. **Exigir domínio pago e certificado ACM desde o início**: rejeitada para o ambiente de desafio e validação rápida por criar dependência manual de DNS externo e custos adicionais de zona hospedada.
3. **VPC Origin ou lista fixa de prefixos IP do CloudFront no Security Group**: alternativa válida, porém a verificação criptográfica via `X-Origin-Verify` no listener do ALB é mais simples de auditar, não depende de atualização de prefix lists gerenciadas e impede spoofing direto pelo DNS público do ALB.

## Consequências

### Positivas
- HTTPS válido com TLS gerenciado pela AWS a custo adicional zero no Free Tier do CloudFront.
- Proteção contra bypass da borda: chamadas diretas ao DNS do ALB sem `X-Origin-Verify` recebem `403 Forbidden`.
- Transição transparente para domínio próprio: basta preencher `acm_certificate_arn` no `terraform.tfvars` e aplicar o plano.

### Negativas e Riscos
- O trecho entre CloudFront e ALB no modo sem ACM utiliza HTTP na rede da AWS (`origin_protocol_policy = "http-only"`), mitigado pela exigência de `X-Origin-Verify` secreto e cabeçalho `X-Forwarded-Proto: https` tratado por `SECURE_PROXY_SSL_HEADER` em `app/settings.py`.
- A rotação de `random_password.origin_verify` exige atualização coordenada entre CloudFront e regra do ALB via `terraform apply` (pode causar breves 403 durante a propagação).
