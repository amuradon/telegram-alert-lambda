<#
.SYNOPSIS
    Builds, releases, packages, and uploads the Java 25 Telegram Alert Lambda .zip package to Amazon S3.

.DESCRIPTION
    1. Executes Maven release with optional SemVer versioning (e.g. 1.0.7).
       - If -Version x.y.z is supplied: sets -DreleaseVersion=x.y.z and -DdevelopmentVersion=x.y.(z+1)-SNAPSHOT.
       - If -Version is omitted: Maven release automatically increments the patch version in batch mode.
    2. Packages the Java 25 Lambda .zip deployment artifact (lib/*.jar) via Maven.
    3. Resolves the Amazon S3 artifacts bucket provisioned by infra/telegram-alert-base.yaml.
    4. Uploads the versioned .zip package and updates the 'telegram-alert-latest.zip' key in Amazon S3.
    5. If the Lambda function already exists (PackageType=Zip), updates its code in-place from S3.

.PARAMETER Version
    Optional SemVer version for Maven release (format: x.y.z). If omitted, patch version is incremented automatically.

.PARAMETER Region
    Target AWS Region (default: eu-west-2; e.g. eu-west-1).

.PARAMETER BaseStackName
    Name of the Telegram Alert Base Infrastructure stack (default: polymarket-bot-alert-base).

.PARAMETER BucketName
    Amazon S3 artifacts bucket name override. If omitted, resolved from BaseStackName outputs.

.PARAMETER S3Prefix
    S3 key prefix for uploaded .zip deployment packages (default: telegram-alert).

.PARAMETER FunctionName
    Optional Lambda function name to update in-place if it already exists (default: polymarket-bot-alert-lambda-function).

.PARAMETER SkipRelease
    If specified, skips running Maven release.

.PARAMETER SkipBuild
    If specified, skips running Maven package.

.EXAMPLE
    # Auto-increment patch version:
    .\infra\deploy-telegram-alert.ps1

    # Specify exact SemVer release version:
    .\infra\deploy-telegram-alert.ps1 -Version "1.0.7"

    # Build and deploy current snapshot without Maven release:
    .\infra\deploy-telegram-alert.ps1 -SkipRelease

    # Deploy to eu-west-1 (Dublin) instead of default eu-west-2 (London):
    .\infra\deploy-telegram-alert.ps1 -Region "eu-west-1"
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$Version = "",

    [Parameter(Mandatory = $false)]
    [string]$Region = "eu-west-2",

    [Parameter(Mandatory = $false)]
    [string]$BaseStackName = "polymarket-bot-alert-base",

    [Parameter(Mandatory = $false)]
    [string]$BucketName = "",

    [Parameter(Mandatory = $false)]
    [string]$S3Prefix = "telegram-alert",

    [Parameter(Mandatory = $false)]
    [string]$FunctionName = "polymarket-bot-alert-lambda-function",

    [Parameter(Mandatory = $false)]
    [switch]$SkipRelease,

    [Parameter(Mandatory = $false)]
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$AlertModuleDir = Split-Path -Parent $ScriptDir
if (-not (Test-Path (Join-Path $AlertModuleDir "pom.xml"))) {
    $AlertModuleDir = $ScriptDir
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Polymarket Bot: Release & Upload Java 25 Lambda (.zip/S3)" -ForegroundColor Cyan
Write-Host " Region: $Region | Base Stack: $BaseStackName" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

$MvnCmd = if (Test-Path (Join-Path $AlertModuleDir "mvnw.cmd")) { Join-Path $AlertModuleDir "mvnw.cmd" } else { "mvn" }

# 1. Determine SemVer & Execute Maven Release
$ReleaseVersion = ""
if (-not $SkipRelease) {
    Write-Host "[1/4] Executing Maven release..." -ForegroundColor Yellow
    Push-Location $AlertModuleDir
    try {
        if ($Version) {
            if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)$') {
                throw "Invalid version format '$Version'. Version must be in format x.y.z (SemVer), e.g. 1.0.7"
            }
            $major = $matches[1]
            $minor = $matches[2]
            $patch = [int]$matches[3]
            $nextPatch = $patch + 1
            $devVersion = "$major.$minor.$nextPatch-SNAPSHOT"
            $ReleaseVersion = $Version

            Write-Host "      Release version:     $ReleaseVersion" -ForegroundColor Green
            Write-Host "      Development version: $devVersion" -ForegroundColor Green

            & $MvnCmd -B release:clean release:prepare `
                "-DreleaseVersion=$ReleaseVersion" `
                "-DdevelopmentVersion=$devVersion" `
                "-Dtag=telegram-alert-$ReleaseVersion"
        } else {
            [xml]$pomXml = Get-Content (Join-Path $AlertModuleDir "pom.xml")
            $rawVer = $pomXml.project.version
            $ReleaseVersion = $rawVer -replace '-SNAPSHOT', ''
            Write-Host "      Auto-incrementing from current POM version: $rawVer (Release: $ReleaseVersion)" -ForegroundColor Green

            & $MvnCmd -B release:clean release:prepare
        }

        if ($LASTEXITCODE -ne 0) {
            throw "Maven release failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
} else {
    Write-Host "[1/4] Skipping Maven release as requested..." -ForegroundColor Yellow
    if ($Version) {
        $ReleaseVersion = $Version
    } else {
        [xml]$pomXml = Get-Content (Join-Path $AlertModuleDir "pom.xml")
        $ReleaseVersion = $pomXml.project.version
    }
    Write-Host "      Target artifact version: $ReleaseVersion" -ForegroundColor Green
}

# 2. Package the Java 25 Lambda .zip deployment artifact via Maven
if (-not $SkipBuild) {
    Write-Host "[2/4] Packaging Java 25 Lambda .zip artifact via Maven..." -ForegroundColor Yellow
    Push-Location $AlertModuleDir
    try {
        & $MvnCmd clean package -DskipTests
        if ($LASTEXITCODE -ne 0) {
            throw "Maven package failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
} else {
    Write-Host "[2/4] Skipping Maven package as requested..." -ForegroundColor Yellow
}

$ZipPath = Join-Path $AlertModuleDir "target\telegram-alert-$ReleaseVersion.zip"
if (-not (Test-Path $ZipPath)) {
    $FoundZip = Get-ChildItem -Path (Join-Path $AlertModuleDir "target") -Filter "telegram-alert-*.zip" | Select-Object -First 1
    if ($FoundZip) {
        $ZipPath = $FoundZip.FullName
    } else {
        throw "Target Lambda .zip artifact not found in $AlertModuleDir\target. Please run without -SkipBuild."
    }
}
Write-Host "      Using Lambda .zip package: $ZipPath" -ForegroundColor Green

# 3. Resolve Amazon S3 Artifacts Bucket Name
if (-not $BucketName) {
    Write-Host "[3/4] Resolving Amazon S3 artifacts bucket from stack '$BaseStackName'..." -ForegroundColor Yellow
    try {
        $BucketName = (aws cloudformation describe-stacks `
            --stack-name $BaseStackName `
            --region $Region `
            --query "Stacks[0].Outputs[?OutputKey=='TelegramAlertArtifactsBucketName'].OutputValue" `
            --output text 2>$null).Trim()
    } catch {
        $BucketName = ""
    }

    if (-not $BucketName -or $BucketName -eq "None") {
        throw "Could not resolve S3 artifacts bucket from CloudFormation stack '$BaseStackName' in region '$Region'. Deploy 'infra/telegram-alert-base.yaml' first or pass -BucketName."
    }
}
Write-Host "      S3 Artifacts Bucket: $BucketName" -ForegroundColor Green

# 4. Upload Lambda .zip to Amazon S3 (versioned + latest)
Write-Host "[4/4] Uploading Lambda .zip package to Amazon S3..." -ForegroundColor Yellow
$NormalizedPrefix = $S3Prefix.Trim('/')
if ($NormalizedPrefix) {
    $VersionedKey = "$NormalizedPrefix/telegram-alert-$ReleaseVersion.zip"
    $LatestKey = "$NormalizedPrefix/telegram-alert-latest.zip"
} else {
    $VersionedKey = "telegram-alert-$ReleaseVersion.zip"
    $LatestKey = "telegram-alert-latest.zip"
}

$ObjectVersion = (aws s3api put-object `
    --bucket $BucketName `
    --key $VersionedKey `
    --body $ZipPath `
    --region $Region `
    --query "VersionId" `
    --output text).Trim()

if ($LASTEXITCODE -ne 0) {
    throw "Failed to upload $ZipPath to s3://$BucketName/$VersionedKey (exit code $LASTEXITCODE)"
}

aws s3 cp "s3://$BucketName/$VersionedKey" "s3://$BucketName/$LatestKey" `
    --region $Region `
    --no-progress | Out-Null

if ($LASTEXITCODE -ne 0) {
    throw "Failed to copy s3://$BucketName/$VersionedKey to s3://$BucketName/$LatestKey (exit code $LASTEXITCODE)"
}

Write-Host "SUCCESS: Uploaded s3://$BucketName/$VersionedKey and updated s3://$BucketName/$LatestKey." -ForegroundColor Green

# 5. Update existing Lambda function if present
$prevErrorAction = $ErrorActionPreference
$ErrorActionPreference = "SilentlyContinue"
$ExistingPackageType = (aws lambda get-function-configuration `
    --function-name $FunctionName `
    --region $Region `
    --query "PackageType" `
    --output text 2>$null)
$FunctionExists = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = $prevErrorAction

if ($FunctionExists) {
    $ExistingPackageType = $ExistingPackageType.Trim()
    if ($ExistingPackageType -eq "Image") {
        throw "Deployed Lambda function '$FunctionName' still uses PackageType=Image (container image). AWS Lambda does not support converting Image functions to Zip in-place; recreate the Lambda stack using 'infra/telegram-alert-lambda.yaml' first."
    }

    Write-Host "Updating deployed Lambda function '$FunctionName' from s3://$BucketName/$VersionedKey..." -ForegroundColor Yellow
    $UpdateArgs = @(
        "lambda", "update-function-code",
        "--function-name", $FunctionName,
        "--s3-bucket", $BucketName,
        "--s3-key", $VersionedKey,
        "--region", $Region,
        "--no-cli-pager"
    )
    if ($ObjectVersion -and $ObjectVersion -ne "None") {
        $UpdateArgs += @("--s3-object-version", $ObjectVersion)
    }

    & aws @UpdateArgs | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "aws lambda update-function-code failed with exit code $LASTEXITCODE"
    }

    aws lambda wait function-updated `
        --function-name $FunctionName `
        --region $Region

    if ($LASTEXITCODE -ne 0) {
        throw "aws lambda wait function-updated failed with exit code $LASTEXITCODE"
    }

    Write-Host "SUCCESS: Lambda function '$FunctionName' updated to s3://$BucketName/$VersionedKey" -ForegroundColor Green
} else {
    Write-Host "NOTE: Function '$FunctionName' not yet created. Deploy CFN stack 'infra/telegram-alert-lambda.yaml' (default CodeS3Key='$LatestKey', or CodeS3Key='$VersionedKey')." -ForegroundColor Cyan
}
