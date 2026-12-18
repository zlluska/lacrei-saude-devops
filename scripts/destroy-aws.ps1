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

Write-Host "Checking Docker availability..." -ForegroundColor Cyan
& docker info *> $null
if ($LASTEXITCODE -ne 0) {
    throw "Docker is not running or not installed. Start Docker Desktop and try again."
}

$HasAwsDir = Test-Path $AwsDir
$HasEnvCreds = (-not [string]::IsNullOrWhiteSpace($env:AWS_ACCESS_KEY_ID)) -and (-not [string]::IsNullOrWhiteSpace($env:AWS_SECRET_ACCESS_KEY))
if (-not $HasAwsDir -and -not $HasEnvCreds) {
    Write-Host "AWS credentials not found in $HOME\.aws or AWS_* environment variables." -ForegroundColor Red
    exit 1
}

$AwsDockerArgs = Get-AwsDockerArgs -Region $AwsRegion

Write-Host "Initializing Terraform inside hashicorp/terraform:1.10..." -ForegroundColor Cyan
$initCmd = @("run", "--rm", "-v", "${InfraDir}:/workspace", "-w", "/workspace") + $AwsDockerArgs + @("hashicorp/terraform:1.10", "init", "-input=false")
& docker @initCmd
if ($LASTEXITCODE -ne 0) {
    throw "Terraform init failed."
}

Write-Host "Destroying all AWS resources managed by Terraform..." -ForegroundColor Yellow
$destroyCmd = @("run", "--rm", "-v", "${InfraDir}:/workspace", "-w", "/workspace") + $AwsDockerArgs + @("hashicorp/terraform:1.10", "destroy", "-auto-approve", "-input=false", "-var=aws_region=$AwsRegion")
& docker @destroyCmd
if ($LASTEXITCODE -ne 0) {
    throw "Terraform destroy failed."
}

Write-Host "All AWS resources destroyed cleanly." -ForegroundColor Green
