<#
.SYNOPSIS
    Applies (or removes) a source-IP allowlist on the AgentCore MCP runtimes.

.DESCRIPTION
    The IP allowlist is deliberately kept OUT of Terraform so that no public IP
    is ever written into a tracked file or into tfstate. This script talks to
    bedrock-agentcore-control directly.

    Terraform does not manage these policies (leave allowed_source_cidrs unset
    in terraform.tfvars), so applying them here causes no drift.

    The policy is an explicit Deny on NotIpAddress: an explicit deny always
    wins, so the restriction cannot be undone by a broader identity policy.
    It is attached to BOTH the runtime and its DEFAULT endpoint, because
    authorization for InvokeAgentRuntime is evaluated against both resources.

.PARAMETER Cidrs
    CIDRs to allow. Omit to auto-detect this machine's current public IP, which
    avoids ever typing or storing it.

.PARAMETER Remove
    Delete the policies instead of applying them.

.PARAMETER Show
    Print the policies currently attached, then exit.

.PARAMETER ExemptPrincipalArns
    IAM role ARNs that may invoke the runtimes from any source IP (e.g. an AgentCore
    Gateway service role, whose calls do not come from your CIDRs). Adds
    ArnNotEquals aws:PrincipalArn to the Deny, so the IP rule still applies to
    everyone else. IAM permission is still required for these roles.

.PARAMETER Services
    Limit the apply to these runtime keys (terraform output runtime_arns), e.g. aws_api.
    Default: all runtimes.

.EXAMPLE
    .\scripts\update-ip-policy.ps1
    Allow only this machine's current public IP.

.EXAMPLE
    .\scripts\update-ip-policy.ps1 -Cidrs "203.0.113.10/32","198.51.100.0/24"

.EXAMPLE
    .\scripts\update-ip-policy.ps1 -Show
    .\scripts\update-ip-policy.ps1 -Remove
#>
[CmdletBinding(DefaultParameterSetName = 'Apply')]
param(
    [Parameter(ParameterSetName = 'Apply')]
    [string[]]$Cidrs,

    [Parameter(ParameterSetName = 'Apply')]
    [string[]]$ExemptPrincipalArns,

    [string[]]$Services,

    [Parameter(ParameterSetName = 'Remove')]
    [switch]$Remove,

    [Parameter(ParameterSetName = 'Show')]
    [switch]$Show,

    [string]$TerraformDir
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is not reliably populated during parameter binding, so resolve
# the default here instead of in the param block.
if (-not $TerraformDir) {
    $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    $TerraformDir = Join-Path $scriptDir '..\terraform'
}

function Get-RuntimeTargets {
    param([string]$Dir)

    Push-Location $Dir
    try {
        $raw = terraform output -json 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $raw) {
            throw "terraform output failed. Has the stack been applied?"
        }
    }
    finally {
        Pop-Location
    }

    $outputs = $raw | ConvertFrom-Json
    if (-not $outputs.runtime_arns) {
        throw "No runtime_arns output found. Apply the runtimes first."
    }

    $targets = @()
    foreach ($prop in $outputs.runtime_arns.value.PSObject.Properties) {
        $arn = $prop.Value
        # Both levels must carry the policy; covering only one leaves a gap.
        $targets += [pscustomobject]@{ Service = $prop.Name; Scope = 'runtime'; Arn = $arn }
        # The endpoint segment is "runtime-endpoint", NOT "endpoint" as shown
        # in some documentation examples. Verified with
        # list-agent-runtime-endpoints. A wrong ARN here surfaces as
        # AccessDeniedException on PutResourcePolicy, not NotFound.
        $targets += [pscustomobject]@{ Service = $prop.Name; Scope = 'endpoint'; Arn = "$arn/runtime-endpoint/DEFAULT" }
    }

    # Region comes from the ARN so this never drifts from the deployment.
    $region = ($targets[0].Arn -split ':')[3]
    return [pscustomobject]@{ Targets = $targets; Region = $region }
}

function Get-PublicIp {
    # Several providers, in case one is unreachable.
    $endpoints = @(
        'https://checkip.amazonaws.com',
        'https://api.ipify.org',
        'https://ifconfig.me/ip'
    )

    foreach ($url in $endpoints) {
        try {
            $ip = (Invoke-RestMethod -Uri $url -TimeoutSec 10).ToString().Trim()
            if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') {
                Write-Host "Detected public IP via $url" -ForegroundColor DarkGray
                return $ip
            }
        }
        catch {
            Write-Host "  $url unreachable, trying next" -ForegroundColor DarkGray
        }
    }

    throw "Could not determine public IP. Pass -Cidrs explicitly."
}

$info = Get-RuntimeTargets -Dir $TerraformDir
$region = $info.Region
if ($Services) {
    $info.Targets = @($info.Targets | Where-Object { $Services -contains $_.Service })
    if ($info.Targets.Count -eq 0) { throw "No runtime matches -Services $($Services -join ', ')." }
}

# ---------------------------------------------------------------- Show -------
if ($Show) {
    foreach ($t in $info.Targets) {
        Write-Host "`n$($t.Service) [$($t.Scope)]" -ForegroundColor Cyan
        $policy = aws bedrock-agentcore-control get-resource-policy `
            --resource-arn $t.Arn --region $region --no-cli-pager 2>$null
        if ($LASTEXITCODE -eq 0 -and $policy) {
            $policy
        }
        else {
            Write-Host "  (no resource policy attached)" -ForegroundColor DarkGray
        }
    }
    return
}

# -------------------------------------------------------------- Remove -------
if ($Remove) {
    Write-Host "Removing IP allowlist policies..." -ForegroundColor Yellow
    foreach ($t in $info.Targets) {
        aws bedrock-agentcore-control delete-resource-policy `
            --resource-arn $t.Arn --region $region --no-cli-pager 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "  removed  $($t.Service) [$($t.Scope)]" -ForegroundColor Green
        }
        else {
            Write-Host "  none     $($t.Service) [$($t.Scope)]" -ForegroundColor DarkGray
        }
    }
    Write-Host "`nDone. The runtimes are now reachable from any IP (IAM still applies)."
    return
}

# --------------------------------------------------------------- Apply -------
if (-not $Cidrs -or $Cidrs.Count -eq 0) {
    $Cidrs = @("$(Get-PublicIp)/32")
}

foreach ($c in $Cidrs) {
    if ($c -notmatch '^\d{1,3}(\.\d{1,3}){3}/\d{1,2}$') {
        throw "Not a valid IPv4 CIDR: '$c'. Use e.g. 203.0.113.10/32"
    }
}
foreach ($p in $ExemptPrincipalArns) {
    if ($p -notmatch '^arn:aws(-cn)?:iam::\d{12}:role/[\w+=,.@/-]+$') {
        throw "Not an IAM role ARN: '$p'"
    }
}

$denyCondition = [ordered]@{ NotIpAddress = @{ 'aws:SourceIp' = @($Cidrs) } }
if ($ExemptPrincipalArns) {
    # Conditions in one statement are ANDed: deny = outside CIDRs AND not an exempt role.
    $denyCondition['ArnNotEquals'] = @{ 'aws:PrincipalArn' = @($ExemptPrincipalArns) }
}

$accountId = (aws sts get-caller-identity --query Account --output text --region $region)
if ($LASTEXITCODE -ne 0) { throw "Could not resolve caller identity." }

Write-Host "Region  : $region"
Write-Host "Account : $accountId"
Write-Host ("Allowing: {0}" -f ($Cidrs -join ', ')) -ForegroundColor Cyan
if ($ExemptPrincipalArns) { Write-Host ("Exempt  : {0}" -f ($ExemptPrincipalArns -join ', ')) -ForegroundColor Cyan }
Write-Host ("Targets : {0}" -f (($info.Targets | ForEach-Object { "$($_.Service)[$($_.Scope)]" }) -join ', '))
Write-Host ""

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) "agentcore-ip-policy"
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

try {
    foreach ($t in $info.Targets) {
        $policy = [ordered]@{
            Version   = '2012-10-17'
            Statement = @(
                [ordered]@{
                    Sid       = 'AllowAccountPrincipals'
                    Effect    = 'Allow'
                    Principal = @{ AWS = $accountId }
                    Action    = 'bedrock-agentcore:InvokeAgentRuntime'
                    Resource  = $t.Arn
                },
                [ordered]@{
                    Sid       = 'DenyOutsideAllowedCidrs'
                    Effect    = 'Deny'
                    Principal = @{ AWS = '*' }
                    Action    = 'bedrock-agentcore:InvokeAgentRuntime'
                    Resource  = $t.Arn
                    Condition = $denyCondition
                }
            )
        }

        # Written to the OS temp dir, never inside the repo.
        # Must be UTF-8 WITHOUT a BOM: Set-Content -Encoding utf8 on
        # PowerShell 5.1 emits a BOM, and PutResourcePolicy then rejects the
        # document with "This policy contains invalid Json".
        $file = Join-Path $tmpDir "$($t.Service)-$($t.Scope).json"
        $json = $policy | ConvertTo-Json -Depth 10
        [System.IO.File]::WriteAllText($file, $json, (New-Object System.Text.UTF8Encoding($false)))

        aws bedrock-agentcore-control put-resource-policy `
            --resource-arn $t.Arn `
            --policy "file://$file" `
            --region $region --no-cli-pager | Out-Null

        if ($LASTEXITCODE -ne 0) { throw "put-resource-policy failed for $($t.Arn)" }
        Write-Host "  applied  $($t.Service) [$($t.Scope)]" -ForegroundColor Green
    }
}
finally {
    Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`nDone. Invocation is now restricted to the CIDRs above."
Write-Host "Verify with: .\scripts\update-ip-policy.ps1 -Show"
Write-Host "Revert with: .\scripts\update-ip-policy.ps1 -Remove"
