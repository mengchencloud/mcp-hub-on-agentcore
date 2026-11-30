<#
.SYNOPSIS
    Builds an MCP server as an ARM64 image via CodeBuild and pushes it to ECR.

.DESCRIPTION
    AgentCore Runtime only accepts ARM64 images. This runs the build on ARM64
    CodeBuild compute in the target region, so no local Docker (or buildx
    emulation) is needed and the architecture is correct by construction.
    The buildspec verifies the architecture before pushing anyway.

    On success the resulting image URI is written into terraform.tfvars.

.PARAMETER Service
    aws-api or aws-doc. Omit to build both.

.PARAMETER NoWait
    Start the build(s) and return immediately.

.EXAMPLE
    .\scripts\build.ps1
    .\scripts\build.ps1 -Service aws-doc
#>
[CmdletBinding()]
param(
    [ValidateSet('aws-api', 'aws-doc')]
    [string[]]$Service = @('aws-api', 'aws-doc'),

    [switch]$NoWait,

    [string]$TerraformDir
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is not reliably populated during parameter binding, so resolve
# the default here instead of in the param block.
if (-not $TerraformDir) {
    $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    $TerraformDir = Join-Path $scriptDir '..\terraform'
}

# Which fork branch and source directory each service builds from.
#   aws-api : upstream lacks cross-account AssumeRole          (PR #2702)
#   aws-doc : upstream lacks streamable-HTTP transport entirely (PR #2247)
$spec = @{
    'aws-api' = @{
        Ref      = 'feat/cross-account-support'
        Subdir   = 'src/aws-api-mcp-server'
        TfvarKey = 'aws_api_image'
    }
    'aws-doc' = @{
        Ref      = 'feature/aws-doc-streamable-http'
        Subdir   = 'src/aws-documentation-mcp-server'
        TfvarKey = 'aws_doc_image'
    }
}

Push-Location $TerraformDir
try {
    $outputs = (terraform output -json | ConvertFrom-Json)
}
finally {
    Pop-Location
}

$project = $outputs.builder_project_name.value
$repos = $outputs.ecr_repositories.value
if (-not $project) { throw "builder_project_name output missing. Apply the ECR/CodeBuild stage first." }

$region = 'cn-northwest-1'
if ($outputs.runtime_arns -and $outputs.runtime_arns.value.PSObject.Properties.Count -gt 0) {
    $anyArn = $outputs.runtime_arns.value.PSObject.Properties[0].Value
    $region = ($anyArn -split ':')[3]
}

$started = @()

foreach ($svc in $Service) {
    $cfg = $spec[$svc]
    $imageUri = "$($repos.$svc):arm64"

    Write-Host "Starting build: $svc" -ForegroundColor Cyan
    Write-Host "  branch : $($cfg.Ref)"
    Write-Host "  image  : $imageUri"

    $buildId = aws codebuild start-build `
        --project-name $project `
        --environment-variables-override `
        "name=REPO_REF,value=$($cfg.Ref)" `
        "name=SRC_SUBDIR,value=$($cfg.Subdir)" `
        "name=IMAGE_URI,value=$imageUri" `
        --query 'build.id' --output text `
        --region $region --no-cli-pager

    if ($LASTEXITCODE -ne 0) { throw "start-build failed for $svc" }

    $started += [pscustomobject]@{
        Service  = $svc
        BuildId  = $buildId
        ImageUri = $imageUri
        TfvarKey = $cfg.TfvarKey
    }
    Write-Host "  build  : $buildId" -ForegroundColor DarkGray
}

if ($NoWait) {
    Write-Host "`nBuilds started. Poll with:"
    foreach ($b in $started) {
        Write-Host "  aws codebuild batch-get-builds --ids $($b.BuildId) --region $region --no-cli-pager"
    }
    return
}

Write-Host "`nWaiting for builds to finish..." -ForegroundColor Yellow

$deadline = (Get-Date).AddMinutes(35)
$pending = $started.BuildId | ForEach-Object { $_ }
$results = @{}

while ($pending.Count -gt 0 -and (Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 20

    $json = aws codebuild batch-get-builds --ids $pending `
        --query 'builds[].{Id:id,Status:buildStatus,Phase:currentPhase}' `
        --region $region --no-cli-pager | ConvertFrom-Json

    $stillPending = @()
    foreach ($b in $json) {
        if ($b.Status -eq 'IN_PROGRESS') {
            $svc = ($started | Where-Object BuildId -eq $b.Id).Service
            Write-Host ("  {0,-8} {1}" -f $svc, $b.Phase) -ForegroundColor DarkGray
            $stillPending += $b.Id
        }
        else {
            $results[$b.Id] = $b.Status
        }
    }
    $pending = $stillPending
}

if ($pending.Count -gt 0) { throw "Timed out waiting for: $($pending -join ', ')" }

Write-Host ""
$failed = @()

foreach ($b in $started) {
    $status = $results[$b.BuildId]
    if ($status -eq 'SUCCEEDED') {
        Write-Host "  SUCCEEDED  $($b.Service)" -ForegroundColor Green
    }
    else {
        Write-Host "  $status  $($b.Service)" -ForegroundColor Red
        Write-Host "    logs: aws codebuild batch-get-builds --ids $($b.BuildId) --region $region --no-cli-pager"
        $failed += $b.Service
    }
}

if ($failed.Count -gt 0) { throw "Build failed for: $($failed -join ', ')" }

# Record the image URIs so `terraform apply` picks them up.
$tfvars = Join-Path $TerraformDir 'terraform.tfvars'
$lines = if (Test-Path $tfvars) { Get-Content $tfvars } else { @() }

foreach ($b in $started) {
    $line = "$($b.TfvarKey) = `"$($b.ImageUri)`""
    if ($lines -match "^\s*$($b.TfvarKey)\s*=") {
        $lines = $lines -replace "^\s*$($b.TfvarKey)\s*=.*$", $line
    }
    else {
        $lines += $line
    }
}

Set-Content -Path $tfvars -Value $lines -Encoding utf8
Write-Host "`nUpdated terraform.tfvars with the image URIs." -ForegroundColor Green
Write-Host "Next: cd terraform && terraform apply"
