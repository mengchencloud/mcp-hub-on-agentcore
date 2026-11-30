#!/usr/bin/env bash
#
# Print ready-to-paste MCP client config for the deployed runtimes.
# Linux/macOS counterpart of scripts/print-mcp-config.ps1.
#
# Reads the runtime ARNs from terraform output, so there is no ARN to copy and
# no URL to assemble. By default the config uses the official AWS proxy
# (mcp-proxy-for-aws), which signs each request with SigV4.
#
# Usage:
#   ./scripts/print-mcp-config.sh                    # Kiro / Claude Desktop / Cline
#   ./scripts/print-mcp-config.sh --client vscode    # GitHub Copilot in VS Code
#   ./scripts/print-mcp-config.sh --fallback         # bundled scripts/mcp_stdio_proxy.py
#   ./scripts/print-mcp-config.sh --profile prod --pypi-index https://pypi.org/simple
#
# Requires: terraform, python3
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${TF_DIR:-${SCRIPT_DIR}/../terraform}"
CLIENT=kiro FALLBACK=0 PROFILE=default
PYPI_INDEX="https://pypi.tuna.tsinghua.edu.cn/simple"

while [ $# -gt 0 ]; do
  case "$1" in
    --client)     CLIENT="$2"; shift 2 ;;
    --fallback)   FALLBACK=1; shift ;;
    --profile)    PROFILE="$2"; shift 2 ;;
    --pypi-index) PYPI_INDEX="$2"; shift 2 ;;
    -h|--help)    sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1 (see --help)" >&2; exit 1 ;;
  esac
done
case "$CLIENT" in kiro|vscode|claude) ;; *) echo "--client must be kiro, vscode or claude" >&2; exit 1 ;; esac

OUTPUTS="$(terraform -chdir="$TF_DIR" output -json)" \
  || { echo "ERROR: terraform output failed. Has the stack been applied?" >&2; exit 1; }

case "$CLIENT" in
  kiro)   TARGET="~/.kiro/settings/mcp.json" ;;
  vscode) TARGET=".vscode/mcp.json  (or: MCP: Open User Configuration)" ;;
  claude) TARGET="claude_desktop_config.json" ;;
esac
ROOT_KEY=$([ "$CLIENT" = vscode ] && echo servers || echo mcpServers)

echo >&2
echo "Merge the \"$ROOT_KEY\" entries below into: $TARGET" >&2
if [ "$FALLBACK" -eq 1 ]; then
  echo "Using the bundled fallback proxy (scripts/mcp_stdio_proxy.py)." >&2
else
  echo "Using the official AWS proxy (mcp-proxy-for-aws). Requires uvx." >&2
fi
echo >&2

TF_OUTPUTS="$OUTPUTS" python3 - "$CLIENT" "$FALLBACK" "$PROFILE" "$PYPI_INDEX" \
  "$(cd "$SCRIPT_DIR" && pwd)/mcp_stdio_proxy.py" <<'PY'
import json, os, sys
from urllib.parse import quote

client, fallback, profile, pypi, proxy_path = sys.argv[1:]
arns = json.loads(os.environ["TF_OUTPUTS"]).get("runtime_arns", {}).get("value") or {}
if not arns:
    sys.exit("ERROR: no runtime_arns output found.")

# call_aws is left out on purpose: it runs AWS CLI commands, so a confirmation
# prompt is worth it even with READ_OPERATIONS_ONLY and a ReadOnlyAccess role.
auto_approve = {
    "aws-api": ["suggest_aws_commands", "get_credential_cache_stats"],
    "aws-doc": ["read_documentation", "get_available_services"],
}

servers = {}
for svc, arn in sorted(arns.items()):
    region = arn.split(":")[3]
    entry = {"type": "stdio"} if client == "vscode" else {}
    if fallback == "1":
        entry.update(command="python3", args=[proxy_path],
                     env={"AGENTCORE_RUNTIME_ARN": arn, "AWS_PROFILE": profile})
    else:
        url = (f"https://bedrock-agentcore.{region}.amazonaws.com.cn/runtimes/"
               f"{quote(arn, safe='')}/invocations?qualifier=DEFAULT")
        entry.update(command="uvx",
                     args=["mcp-proxy-for-aws-cli@latest", url,
                           "--service", "bedrock-agentcore", "--region", region],
                     env={"AWS_PROFILE": profile, "UV_DEFAULT_INDEX": pypi})
    entry.update(autoApprove=auto_approve.get(svc, []), disabled=False, timeout=180000)
    servers[f"{svc}-agentcore"] = entry

print(json.dumps({"servers" if client == "vscode" else "mcpServers": servers}, indent=2))
PY

cat >&2 <<'EOF'

Notes:
  - No credentials in this config: the proxy signs with AWS_PROFILE.
  - call_aws is not auto-approved on purpose.
  - Do not add --read-only: it removes call_aws.
  - Restart the client after editing its config.
EOF
