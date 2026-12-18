[CmdletBinding()]
param(
    [string]$AwsRegion = $(if ($env:AWS_REGION) { $env:AWS_REGION } else { "us-east-2" }),
    [string]$AwsProfile = $(if ($env:AWS_PROFILE) { $env:AWS_PROFILE } else { "lacrei-devops" }),
    [bool]$CreateGithubOidc = $true
)

$ErrorActionPreference = "Stop"

$env:Path = "$env:LOCALAPPDATA\Programs\Amazon\AWSCLIV2;$HOME\.local\bin;C:\Program Files\Amazon\AWSCLIV2;" + $env:Path

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$InfraDir = Join-Path $RepoRoot "infra"
$AwsDir = Join-Path $HOME ".aws"

function Get-FreshAwsDockerArgs {
    param(
        [string]$Region,
        [string]$Profile
    )

    $argsList = @()
    $hasStaticEnv = (-not [string]::IsNullOrWhiteSpace($env:AWS_ACCESS_KEY_ID)) -and (-not [string]::IsNullOrWhiteSpace($env:AWS_SECRET_ACCESS_KEY))
    $awsCmd = Get-Command aws -ErrorAction SilentlyContinue

    if ($hasStaticEnv) {
        foreach ($varName in @("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN")) {
            $val = [Environment]::GetEnvironmentVariable($varName)
            if (-not [string]::IsNullOrWhiteSpace($val)) {
                $argsList += @("-e", "$varName=$val")
            }
        }
    } elseif ($null -ne $awsCmd) {
        $prevErr = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $credJson = (& aws configure export-credentials --profile $Profile --format process 2>$null) -join "`n"
        $credExit = $LASTEXITCODE
        $ErrorActionPreference = $prevErr
        if ($credExit -ne 0 -or [string]::IsNullOrWhiteSpace($credJson)) {
            throw "Failed to export AWS credentials for profile '$Profile'. Run 'aws login --profile $Profile' and try again."
        }
        $creds = $credJson | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace($creds.AccessKeyId) -or [string]::IsNullOrWhiteSpace($creds.SecretAccessKey)) {
            throw "Exported AWS credentials for profile '$Profile' are incomplete."
        }
        $argsList += @("-e", "AWS_ACCESS_KEY_ID=$($creds.AccessKeyId)")
        $argsList += @("-e", "AWS_SECRET_ACCESS_KEY=$($creds.SecretAccessKey)")
        if (-not [string]::IsNullOrWhiteSpace($creds.SessionToken)) {
            $argsList += @("-e", "AWS_SESSION_TOKEN=$($creds.SessionToken)")
        }
    } else {
        if (Test-Path $AwsDir) {
            $argsList += @("-v", "${AwsDir}:/root/.aws:ro")
        }
        if (-not [string]::IsNullOrWhiteSpace($Profile)) {
            $argsList += @("-e", "AWS_PROFILE=$Profile")
        }
    }

    $argsList += @("-e", "AWS_REGION=$Region")
    $argsList += @("-e", "AWS_DEFAULT_REGION=$Region")
    return ,$argsList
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

$HasAwsDir = Test-Path $AwsDir
$HasEnvCreds = (-not [string]::IsNullOrWhiteSpace($env:AWS_ACCESS_KEY_ID)) -and (-not [string]::IsNullOrWhiteSpace($env:AWS_SECRET_ACCESS_KEY))
if (-not $HasAwsDir -and -not $HasEnvCreds) {
    Write-Host "AWS credentials not found in $HOME\.aws or AWS_* environment variables." -ForegroundColor Red
    exit 1
}

Write-Host "Initializing Terraform inside hashicorp/terraform:1.10..." -ForegroundColor Cyan
$AwsDockerArgs = Get-FreshAwsDockerArgs -Region $AwsRegion -Profile $AwsProfile
$initCmd = @("run", "--rm", "-v", "${InfraDir}:/workspace", "-w", "/workspace") + $AwsDockerArgs + @("hashicorp/terraform:1.10", "init", "-input=false")
& docker @initCmd
if ($LASTEXITCODE -ne 0) {
    throw "Terraform init failed."
}

Write-Host "Destroying all AWS resources managed by Terraform..." -ForegroundColor Yellow
$AwsDockerArgs = Get-FreshAwsDockerArgs -Region $AwsRegion -Profile $AwsProfile
$CreateOidcVar = $CreateGithubOidc.ToString().ToLower()
$destroyCmd = @("run", "--rm", "-v", "${InfraDir}:/workspace", "-w", "/workspace") + $AwsDockerArgs + @("hashicorp/terraform:1.10", "destroy", "-auto-approve", "-input=false", "-var=aws_region=$AwsRegion", "-var=create_github_oidc=$CreateOidcVar")
& docker @destroyCmd
if ($LASTEXITCODE -ne 0) {
    throw "Terraform destroy failed."
}

Write-Host "All AWS resources destroyed cleanly." -ForegroundColor Green
