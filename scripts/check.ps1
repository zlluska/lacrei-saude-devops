[CmdletBinding()]
param(
    [string]$AppVersion = "local-check",
    [switch]$SkipDockerSmoke,
    [switch]$SkipTerraform
)

$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$InfraDir = Join-Path $RepoRoot "infra"
$PythonImage = "python:3.13-slim"
$TerraformImage = "hashicorp/terraform:1.10"
$SmokeImage = "lacrei-saude-api:check"
$SmokeContainer = "lacrei-saude-check-smoke"
$SmokePort = 18082

function Assert-CommandSucceeded {
    param([string]$StepName)
    if ($LASTEXITCODE -ne 0) {
        throw "Verification failed at step: $StepName (exit code $LASTEXITCODE)."
    }
}

Write-Host "Checking Docker availability..." -ForegroundColor Cyan
$prevErr = $ErrorActionPreference
$ErrorActionPreference = "Continue"
& docker info *> $null
$dockerExit = $LASTEXITCODE
$ErrorActionPreference = $prevErr
if ($dockerExit -ne 0) {
    throw "Docker is not running or not installed. Start Docker Desktop and try again."
}

Write-Host "1/5 Running Python quality, security, and coverage gate (Ruff, Bandit, pip-audit, Django >= 90%)..." -ForegroundColor Cyan
$pythonCmd = @(
    "pip install --no-cache-dir -q -r requirements-dev.txt",
    "ruff check --no-cache .",
    "ruff format --no-cache --check .",
    "bandit -r app health -ll",
    "pip-audit -r requirements.txt",
    "python manage.py check",
    "coverage run manage.py test --verbosity=2",
    "coverage report --fail-under=90"
) -join " && "

try {
    & docker run --rm `
        -v "${RepoRoot}:/workspace" `
        -w /workspace `
        -e "DJANGO_SECRET_KEY=local-check-secret-key" `
        -e "DJANGO_DEBUG=False" `
        -e "DJANGO_ALLOWED_HOSTS=localhost,127.0.0.1,testserver" `
        $PythonImage sh -c $pythonCmd
    Assert-CommandSucceeded "Python quality and coverage gate"
} finally {
    Remove-Item (Join-Path $RepoRoot ".coverage") -Force -ErrorAction SilentlyContinue
}

if (-not $SkipTerraform) {
    Write-Host "2/5 Running Terraform fmt -check and validate via $TerraformImage..." -ForegroundColor Cyan
    try {
        & docker run --rm -v "${InfraDir}:/workspace" -w /workspace $TerraformImage fmt -check
        Assert-CommandSucceeded "Terraform fmt -check"

        & docker run --rm -v "${InfraDir}:/workspace" -w /workspace $TerraformImage init -backend=false
        Assert-CommandSucceeded "Terraform init -backend=false"

        & docker run --rm -v "${InfraDir}:/workspace" -w /workspace $TerraformImage validate
        Assert-CommandSucceeded "Terraform validate"
    } finally {
        Remove-Item (Join-Path $InfraDir ".terraform") -Recurse -Force -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "2/5 Skipping Terraform checks (-SkipTerraform)." -ForegroundColor Yellow
}

if (-not $SkipDockerSmoke) {
    Write-Host "3/5 Building multi-stage Docker image and running read-only hardened smoke test..." -ForegroundColor Cyan
    try {
        & docker build --build-arg "APP_VERSION=$AppVersion" -t $SmokeImage $RepoRoot
        Assert-CommandSucceeded "Docker build"

        $uid = (& docker run --rm $SmokeImage id -u).Trim()
        Assert-CommandSucceeded "Verify non-root UID"
        if ($uid -ne "10001") {
            throw "Expected container UID 10001, got '$uid'."
        }
        Write-Host "Verified non-root container UID: $uid" -ForegroundColor Gray

        $prevErr = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        & docker rm -f $SmokeContainer *> $null
        $ErrorActionPreference = $prevErr

        & docker run -d `
            --name $SmokeContainer `
            --read-only `
            --cap-drop ALL `
            --security-opt no-new-privileges:true `
            -p "127.0.0.1:${SmokePort}:8000" `
            -e "DJANGO_SECRET_KEY=local-smoke-secret-key" `
            -e "DJANGO_DEBUG=False" `
            -e "DJANGO_ALLOWED_HOSTS=localhost,127.0.0.1" `
            -e "APP_VERSION=$AppVersion" `
            $SmokeImage | Out-Null
        Assert-CommandSucceeded "Start hardened smoke container"

        $ready = $false
        for ($i = 0; $i -lt 30; $i++) {
            try {
                $probe = Invoke-WebRequest -Uri "http://127.0.0.1:${SmokePort}/health/live" -UseBasicParsing -TimeoutSec 2
                if ($probe.StatusCode -eq 200) {
                    $ready = $true
                    break
                }
            } catch {
                Start-Sleep -Milliseconds 500
            }
        }
        if (-not $ready) {
            $logs = & docker logs $SmokeContainer 2>&1
            throw "Smoke container did not become ready in time. Logs:`n$logs"
        }

        foreach ($path in @("/", "/health", "/health/live", "/health/ready")) {
            $resp = Invoke-WebRequest -Uri "http://127.0.0.1:${SmokePort}${path}" -UseBasicParsing -TimeoutSec 5
            if ($resp.StatusCode -ne 200) {
                throw "Expected HTTP 200 on $path, got $($resp.StatusCode)."
            }
            $reqId = $resp.Headers["X-Request-ID"]
            if ([string]::IsNullOrWhiteSpace($reqId)) {
                throw "Missing X-Request-ID response header on $path."
            }
            if ($path -eq "/health") {
                $body = $resp.Content | ConvertFrom-Json
                if ($body.status -ne "ok" -or $body.version -ne $AppVersion) {
                    throw "Unexpected /health payload: $($resp.Content)"
                }
            }
            Write-Host "  GET $path -> HTTP $($resp.StatusCode) (X-Request-ID: $reqId)" -ForegroundColor Green
        }
    } finally {
        $prevErr = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        & docker rm -f $SmokeContainer *> $null
        & docker rmi $SmokeImage *> $null
        $ErrorActionPreference = $prevErr
    }
} else {
    Write-Host "3/5 Skipping Docker smoke test (-SkipDockerSmoke)." -ForegroundColor Yellow
}

Write-Host "4/5 Validating docker compose config..." -ForegroundColor Cyan
& docker compose -f (Join-Path $RepoRoot "docker-compose.yml") config -q
Assert-CommandSucceeded "docker compose config"

Write-Host "5/5 Running style hygiene scan (no U+2014, U+2013, or standalone triple-hyphen lines)..." -ForegroundColor Cyan
$emDash = [string][char]0x2014
$enDash = [string][char]0x2013
$violations = @()

$gitCmd = Get-Command git -ErrorAction SilentlyContinue
if ($null -ne $gitCmd) {
    $tracked = & git -C $RepoRoot ls-files
    $untracked = & git -C $RepoRoot ls-files --others --exclude-standard
    $relativeFiles = ($tracked + $untracked) | Sort-Object -Unique
    $filesToScan = foreach ($rel in $relativeFiles) {
        if (-not [string]::IsNullOrWhiteSpace($rel)) {
            $full = Join-Path $RepoRoot $rel
            if (Test-Path $full -PathType Leaf) { $full }
        }
    }
} else {
    $filesToScan = Get-ChildItem -Path $RepoRoot -Recurse -File | Where-Object {
        $_.FullName -notmatch "\\(\.git|\.terraform|__pycache__)\\" -and
        $_.Name -notlike "*.tfstate*" -and
        $_.Name -ne "AGENTS.md"
    } | Select-Object -ExpandProperty FullName
}

foreach ($filePath in $filesToScan) {
    $ext = [System.IO.Path]::GetExtension($filePath).ToLowerInvariant()
    if ($ext -in @(".png", ".jpg", ".jpeg", ".gif", ".ico", ".zip", ".gz", ".exe", ".dll", ".pyc")) {
        continue
    }
    $lines = Get-Content -Path $filePath -Encoding UTF8 -ErrorAction SilentlyContinue
    if ($null -eq $lines) { continue }
    $lineNum = 0
    foreach ($line in $lines) {
        $lineNum++
        if ($line.Contains($emDash)) {
            $violations += "${filePath}:${lineNum}: contains U+2014"
        }
        if ($line.Contains($enDash)) {
            $violations += "${filePath}:${lineNum}: contains U+2013"
        }
        if ($line -match "^\s*-{3}\s*$") {
            $violations += "${filePath}:${lineNum}: contains standalone triple-hyphen line"
        }
    }
}

if ($violations.Count -gt 0) {
    $msg = $violations -join "`n"
    throw "Style hygiene violations detected:`n$msg"
}

Write-Host ""
Write-Host "All local verification checks passed." -ForegroundColor Green
