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
$HasLocalAwsCli = $null -ne (Get-Command aws -ErrorAction SilentlyContinue)
$AwsProfileArgs = if (-not $HasEnvCreds -and -not [string]::IsNullOrWhiteSpace($AwsProfile)) { @("--profile", $AwsProfile) } else { @() }

if (-not $HasAwsDir -and -not $HasEnvCreds) {
    Write-Host ""
    Write-Host "AWS credentials were not found locally." -ForegroundColor Red
    Write-Host "Configure local credentials using one of the options below (never paste keys in chat):" -ForegroundColor Yellow
    Write-Host "  Option A (recommended): run 'aws login --profile $AwsProfile'"
    Write-Host "  Option B: configure $HOME\.aws\credentials and $HOME\.aws\config"
    Write-Host "  Option C: export environment variables in this PowerShell session:"
    Write-Host '    $env:AWS_ACCESS_KEY_ID = "YOUR_ACCESS_KEY_ID"'
    Write-Host '    $env:AWS_SECRET_ACCESS_KEY = "YOUR_SECRET_ACCESS_KEY"'
    Write-Host "    `$env:AWS_REGION = `"$AwsRegion`""
    exit 1
}

Write-Host "1/4 Verifying AWS credentials..." -ForegroundColor Cyan
if ($HasLocalAwsCli) {
    & aws sts get-caller-identity --region $AwsRegion @AwsProfileArgs --output json
    if ($LASTEXITCODE -ne 0) {
        Write-Host ""
        Write-Host "AWS credential verification failed. Run 'aws login --profile $AwsProfile' or check AWS_* environment variables." -ForegroundColor Red
        exit 1
    }
} else {
    $AwsDockerArgs = Get-FreshAwsDockerArgs -Region $AwsRegion -Profile $AwsProfile
    $stsArgs = @("run", "--rm") + $AwsDockerArgs + @("amazon/aws-cli", "sts", "get-caller-identity", "--output", "json")
    & docker @stsArgs
    if ($LASTEXITCODE -ne 0) {
        Write-Host ""
        Write-Host "AWS credential verification failed. Check $HOME\.aws\credentials or AWS_* environment variables." -ForegroundColor Red
        exit 1
    }
}

$Sha = (& git -C $RepoRoot rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($Sha)) {
    throw "Failed to resolve current git commit SHA."
}
Write-Host "Using immutable image tag (git SHA): $Sha" -ForegroundColor Gray

Write-Host "2/4 Initializing Terraform and provisioning ECR repository..." -ForegroundColor Cyan
$AwsDockerArgs = Get-FreshAwsDockerArgs -Region $AwsRegion -Profile $AwsProfile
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
if ($HasLocalAwsCli) {
    $EcrPassword = (& aws ecr get-login-password --region $AwsRegion @AwsProfileArgs).Trim()
} else {
    $ecrPassCmd = @("run", "--rm") + $AwsDockerArgs + @("amazon/aws-cli", "ecr", "get-login-password", "--region", $AwsRegion)
    $EcrPassword = (& docker @ecrPassCmd).Trim()
}
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($EcrPassword)) {
    throw "Failed to obtain ECR login password."
}

$EcrPassword | & docker login --username AWS --password-stdin $EcrRegistry
if ($LASTEXITCODE -ne 0) {
    throw "Docker login to ECR failed."
}

& docker build --build-arg "APP_VERSION=$Sha" -t $ImageUri $RepoRoot
if ($LASTEXITCODE -ne 0) {
    throw "Docker image build failed."
}

$prevErr = $ErrorActionPreference
$ErrorActionPreference = "Continue"
if ($HasLocalAwsCli) {
    & aws ecr describe-images --repository-name $EcrRepoName --image-ids "imageTag=$Sha" --region $AwsRegion @AwsProfileArgs *> $null
} else {
    $checkTagCmd = @("run", "--rm") + $AwsDockerArgs + @("amazon/aws-cli", "ecr", "describe-images", "--repository-name", $EcrRepoName, "--image-ids", "imageTag=$Sha", "--region", $AwsRegion)
    & docker @checkTagCmd *> $null
}
$imageCheckExit = $LASTEXITCODE
$ErrorActionPreference = $prevErr
if ($imageCheckExit -eq 0) {
    Write-Host "Immutable tag $Sha already exists in ECR; skipping push." -ForegroundColor Yellow
} else {
    & docker push $ImageUri
    if ($LASTEXITCODE -ne 0) {
        throw "Docker push to ECR failed."
    }
}

Write-Host "4/4 Provisioning full AWS stack via Terraform (ALB, ECS Fargate, Secrets Manager, CloudFront)..." -ForegroundColor Cyan
$AwsDockerArgs = Get-FreshAwsDockerArgs -Region $AwsRegion -Profile $AwsProfile
$CreateOidcVar = $CreateGithubOidc.ToString().ToLower()
Invoke-TerraformDocker -TerraformArgs @("apply", "-auto-approve", "-input=false", "-var=image_tag=$Sha", "-var=aws_region=$AwsRegion", "-var=create_github_oidc=$CreateOidcVar") -AwsDockerArgs $AwsDockerArgs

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
