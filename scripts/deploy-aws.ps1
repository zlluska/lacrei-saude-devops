[CmdletBinding()]
param(
    [string]$AwsRegion = $(if ($env:AWS_REGION) { $env:AWS_REGION } else { "sa-east-1" })
)

$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$InfraDir = Join-Path $RepoRoot "infra"
$AwsDir = Join-Path $HOME ".aws"

function Get-AwsDockerArgs {
    param([string]$Region)

    $argsList = @()
    if (Test-Path $AwsDir) {
        $argsList += @("-v", "${AwsDir}:/root/.aws:ro")
    }

    foreach ($varName in @("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_PROFILE")) {
        $val = [Environment]::GetEnvironmentVariable($varName)
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            $argsList += @("-e", "$varName=$val")
        }
    }

    $argsList += @("-e", "AWS_REGION=$Region")
    $argsList += @("-e", "AWS_DEFAULT_REGION=$Region")
    return ,$argsList
}

function Invoke-TerraformDocker {
    param(
        [string[]]$TerraformArgs,
        [string[]]$AwsDockerArgs
    )

    $dockerCmd = @("run", "--rm", "-v", "${InfraDir}:/workspace", "-w", "/workspace") + $AwsDockerArgs + @("hashicorp/terraform:1.10") + $TerraformArgs
    & docker @dockerCmd
    if ($LASTEXITCODE -ne 0) {
        throw "Terraform command failed: terraform $($TerraformArgs -join ' ')"
    }
}

Write-Host "Checking Docker availability..." -ForegroundColor Cyan
& docker info *> $null
if ($LASTEXITCODE -ne 0) {
    throw "Docker is not running or not installed. Start Docker Desktop and try again."
}

$HasAwsDir = Test-Path $AwsDir
$HasEnvCreds = (-not [string]::IsNullOrWhiteSpace($env:AWS_ACCESS_KEY_ID)) -and (-not [string]::IsNullOrWhiteSpace($env:AWS_SECRET_ACCESS_KEY))
if (-not $HasAwsDir -and -not $HasEnvCreds) {
    Write-Host ""
    Write-Host "AWS credentials were not found locally." -ForegroundColor Red
    Write-Host "Configure local credentials using one of the options below (never paste keys in chat):" -ForegroundColor Yellow
    Write-Host "  Option A (recommended): create $HOME\.aws\credentials with:"
    Write-Host "    [default]"
    Write-Host "    aws_access_key_id = YOUR_ACCESS_KEY_ID"
    Write-Host "    aws_secret_access_key = YOUR_SECRET_ACCESS_KEY"
    Write-Host "    And $HOME\.aws\config with:"
    Write-Host "    [default]"
    Write-Host "    region = $AwsRegion"
    Write-Host "  Option B: export environment variables in this PowerShell session:"
    Write-Host '    $env:AWS_ACCESS_KEY_ID = "YOUR_ACCESS_KEY_ID"'
    Write-Host '    $env:AWS_SECRET_ACCESS_KEY = "YOUR_SECRET_ACCESS_KEY"'
    Write-Host "    `$env:AWS_REGION = `"$AwsRegion`""
    exit 1
}

$AwsDockerArgs = Get-AwsDockerArgs -Region $AwsRegion

Write-Host "1/4 Verifying AWS credentials via amazon/aws-cli..." -ForegroundColor Cyan
$stsArgs = @("run", "--rm") + $AwsDockerArgs + @("amazon/aws-cli", "sts", "get-caller-identity", "--output", "json")
& docker @stsArgs
if ($LASTEXITCODE -ne 0) {
    Write-Host ""
    Write-Host "AWS credential verification failed. Check $HOME\.aws\credentials or AWS_* environment variables." -ForegroundColor Red
    exit 1
}

$Sha = (& git -C $RepoRoot rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($Sha)) {
    throw "Failed to resolve current git commit SHA."
}
Write-Host "Using immutable image tag (git SHA): $Sha" -ForegroundColor Gray

Write-Host "2/4 Initializing Terraform and provisioning ECR repository..." -ForegroundColor Cyan
Invoke-TerraformDocker -TerraformArgs @("init", "-input=false") -AwsDockerArgs $AwsDockerArgs
Invoke-TerraformDocker -TerraformArgs @("apply", "-auto-approve", "-input=false", "-target=aws_ecr_repository.app", "-var=image_tag=$Sha", "-var=aws_region=$AwsRegion") -AwsDockerArgs $AwsDockerArgs

$ecrOutputCmd = @("run", "--rm", "-v", "${InfraDir}:/workspace", "-w", "/workspace") + $AwsDockerArgs + @("hashicorp/terraform:1.10", "output", "-raw", "ecr_repository_url")
$EcrRepoUrl = (& docker @ecrOutputCmd).Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($EcrRepoUrl)) {
    throw "Failed to read ecr_repository_url from Terraform outputs."
}

$EcrRegistry = ($EcrRepoUrl -split "/")[0]
$EcrRepoName = ($EcrRepoUrl -split "/")[1]
$ImageUri = "${EcrRepoUrl}:${Sha}"

Write-Host "3/4 Logging into ECR, building multi-stage Docker image, and pushing $ImageUri..." -ForegroundColor Cyan
$ecrPassCmd = @("run", "--rm") + $AwsDockerArgs + @("amazon/aws-cli", "ecr", "get-login-password", "--region", $AwsRegion)
$EcrPassword = (& docker @ecrPassCmd).Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($EcrPassword)) {
    throw "Failed to obtain ECR login password."
}

$EcrPassword | & docker login --username AWS --password-stdin $EcrRegistry
if ($LASTEXITCODE -ne 0) {
    throw "Docker login to ECR failed."
}

& docker build -t $ImageUri $RepoRoot
if ($LASTEXITCODE -ne 0) {
    throw "Docker image build failed."
}

$checkTagCmd = @("run", "--rm") + $AwsDockerArgs + @("amazon/aws-cli", "ecr", "describe-images", "--repository-name", $EcrRepoName, "--image-ids", "imageTag=$Sha", "--region", $AwsRegion)
& docker @checkTagCmd *> $null
if ($LASTEXITCODE -eq 0) {
    Write-Host "Immutable tag $Sha already exists in ECR; skipping push." -ForegroundColor Yellow
} else {
    & docker push $ImageUri
    if ($LASTEXITCODE -ne 0) {
        throw "Docker push to ECR failed."
    }
}

Write-Host "4/4 Provisioning full AWS stack via Terraform (ALB, ECS Fargate, Secrets Manager, CloudFront)..." -ForegroundColor Cyan
Invoke-TerraformDocker -TerraformArgs @("apply", "-auto-approve", "-input=false", "-var=image_tag=$Sha", "-var=aws_region=$AwsRegion") -AwsDockerArgs $AwsDockerArgs

$publicUrlCmd = @("run", "--rm", "-v", "${InfraDir}:/workspace", "-w", "/workspace") + $AwsDockerArgs + @("hashicorp/terraform:1.10", "output", "-raw", "public_https_url")
$PublicHttpsUrl = (& docker @publicUrlCmd).Trim()

$healthUrlCmd = @("run", "--rm", "-v", "${InfraDir}:/workspace", "-w", "/workspace") + $AwsDockerArgs + @("hashicorp/terraform:1.10", "output", "-raw", "health_endpoint_url")
$HealthEndpointUrl = (& docker @healthUrlCmd).Trim()

Write-Host ""
Write-Host "Deployment applied successfully." -ForegroundColor Green
Write-Host "  public_https_url    : $PublicHttpsUrl" -ForegroundColor Green
Write-Host "  health_endpoint_url : $HealthEndpointUrl" -ForegroundColor Green
Write-Host ""
Write-Host "Checking health endpoint (new CloudFront distributions can take 2 to 5 minutes to propagate)..." -ForegroundColor Cyan
try {
    $response = Invoke-WebRequest -Uri $HealthEndpointUrl -UseBasicParsing -TimeoutSec 15
    Write-Host "Health check HTTP $($response.StatusCode): $($response.Content)" -ForegroundColor Green
} catch {
    Write-Host "Endpoint is still initializing or propagating DNS/TLS. Retry in a few minutes:" -ForegroundColor Yellow
    Write-Host "  curl $HealthEndpointUrl" -ForegroundColor Yellow
}
