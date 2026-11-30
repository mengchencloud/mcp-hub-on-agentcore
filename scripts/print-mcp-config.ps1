<#
.SYNOPSIS
    Prints ready-to-paste MCP client configuration for the deployed runtimes.

.DESCRIPTION
    Reads the runtime ARNs from terraform output and emits a config block using
    the official AWS proxy (mcp-proxy-for-aws), so there is no ARN to copy by
    hand and no URL to assemble.

    Why a proxy at all: AgentCore Runtime authenticates with SigV4, and a SigV4
    signature is computed per request from the body hash and timestamp. MCP
    clients can only send static headers, so something local has to sign. AWS
    ships mcp-proxy-for-aws for exactly this.

.PARAMETER Client
    kiro (default) | vscode | claude
    kiro/claude use the "mcpServers" key; vscode (GitHub Copilot) uses "servers"
    and requires an explicit "type".

.PARAMETER Fallback
    Emit config for the bundled scripts/mcp_stdio_proxy.py instead of the
    official proxy. Useful when uvx is unavailable or for A/B debugging.

.EXAMPLE
    .\scripts\print-mcp-config.ps1
    .\scripts\print-mcp-config.ps1 -Client vscode
    .\scripts\print-mcp-config.ps1 -Fallback
#>
[CmdletBinding()]
param(
    [ValidateSet('kiro', 'vscode', 'claude')]
    [string]$Client = 'kiro',

    [switch]$Fallback,

    [string]$Profile = 'default',

    [string]$PypiIndex = 'https://pypi.tuna.tsinghua.edu.cn/simple',

    [string]$TerraformDir
)

$ErrorActionPreference = 'Stop'

if (-not $TerraformDir) {
    $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    $TerraformDir = Join-Path $scriptDir '..\terraform'
}

$repoRoot = Resolve-Path (Join-Path $TerraformDir '..')

Push-Location $TerraformDir
try {
    $raw = terraform output -json
    if ($LASTEXITCODE -ne 0) { throw "terraform output failed. Has the stack been applied?" }
}
finally {
    Pop-Location
}

$outputs = $raw | ConvertFrom-Json
if (-not $outputs.runtime_arns) { throw "No runtime_arns output found." }

# Tools worth auto-approving per service. call_aws stays out deliberately:
# it executes AWS CLI commands, so a confirmation prompt is worth the friction
# even with READ_OPERATIONS_ONLY and a ReadOnlyAccess role behind it.
$autoApprove = @{
    'aws-api' = @('suggest_aws_commands', 'get_credential_cache_stats')
    'aws-doc' = @('read_documentation', 'get_available_services')
}

$servers = [ordered]@{}

foreach ($prop in ($outputs.runtime_arns.value.PSObject.Properties | Sort-Object Name)) {
    $svc = $prop.Name
    $arn = $prop.Value
    $region = ($arn -split ':')[3]
    $name = "$svc-agentcore"

    if ($Fallback) {
        $entry = [ordered]@{
            command = 'python'
            args    = @((Join-Path $repoRoot 'scripts\mcp_stdio_proxy.py'))
            env     = [ordered]@{
                AGENTCORE_RUNTIME_ARN = $arn
                AWS_PROFILE           = $Profile
            }
        }
    }
    else {
        # The ARN is URL-encoded into the invocation path.
        $encoded = $arn.Replace(':', '%3A').Replace('/', '%2F')
        $url = "https://bedrock-agentcore.$region.amazonaws.com.cn/runtimes/$encoded/invocations?qualifier=DEFAULT"

        $entry = [ordered]@{
            command = 'uvx'
            args    = @(
                'mcp-proxy-for-aws-cli@latest',
                $url,
                '--service', 'bedrock-agentcore',
                '--region', $region
            )
            env     = [ordered]@{
                AWS_PROFILE      = $Profile
                UV_DEFAULT_INDEX = $PypiIndex
            }
        }
    }

    if ($Client -eq 'vscode') {
        # VS Code will not infer the transport.
        $entry.Insert(0, 'type', 'stdio')
    }

    $entry['autoApprove'] = $autoApprove[$svc]
    $entry['disabled'] = $false
    $entry['timeout'] = 180000

    $servers[$name] = $entry
}

$rootKey = if ($Client -eq 'vscode') { 'servers' } else { 'mcpServers' }
$config = [ordered]@{ $rootKey = $servers }

$target = switch ($Client) {
    'kiro' { '~\.kiro\settings\mcp.json' }
    'vscode' { '.vscode\mcp.json  (or: MCP: Open User Configuration)' }
    'claude' { 'claude_desktop_config.json' }
}

Write-Host ""
Write-Host "Merge the `"$rootKey`" entries below into: $target" -ForegroundColor Cyan
if ($Fallback) {
    Write-Host "Using the bundled fallback proxy (scripts/mcp_stdio_proxy.py)." -ForegroundColor Yellow
}
else {
    Write-Host "Using the official AWS proxy (mcp-proxy-for-aws). Requires uvx." -ForegroundColor DarkGray
}
Write-Host ""

$config | ConvertTo-Json -Depth 10

Write-Host ""
Write-Host "Notes:" -ForegroundColor DarkGray
Write-Host "  - No credentials in this config: the proxy signs with AWS_PROFILE." -ForegroundColor DarkGray
Write-Host "  - call_aws is intentionally NOT auto-approved." -ForegroundColor DarkGray
Write-Host "  - Do NOT add --read-only: it removes call_aws entirely." -ForegroundColor DarkGray
Write-Host "  - Restart the client after editing its config." -ForegroundColor DarkGray
