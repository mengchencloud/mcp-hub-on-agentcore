#!/usr/bin/env bash
#
# Apply, show or remove a source-IP allowlist on the AgentCore MCP runtimes.
# Linux/macOS counterpart of scripts/update-ip-policy.ps1.
#
# The allowlist stays out of Terraform so no public IP ends up in a tracked
# file or in tfstate. Leave allowed_source_cidrs unset in terraform.tfvars and
# Terraform reports no drift.
#
# The policy is an explicit Deny on NotIpAddress, attached to both the runtime
# and its DEFAULT endpoint, because InvokeAgentRuntime is authorized against
# both resources.
#
# Usage:
#   ./scripts/update-ip-policy.sh                                  # this machine's public IP
#   ./scripts/update-ip-policy.sh --cidrs 203.0.113.10/32,198.51.100.0/24
#   ./scripts/update-ip-policy.sh --exempt arn:aws-cn:iam::111122223333:role/my-gateway-role
#   ./scripts/update-ip-policy.sh --services aws-api               # limit to some runtimes
#   ./scripts/update-ip-policy.sh --show
#   ./scripts/update-ip-policy.sh --remove
#   ./scripts/update-ip-policy.sh --dry-run                        # print policies, apply nothing
#
# --exempt: IAM role ARNs that may invoke from any IP, e.g. an AgentCore
#   Gateway role whose calls do not come from your CIDRs. The IP rule still
#   applies to everyone else, and these roles still need IAM permission.
#
# Requires: aws, terraform, python3, curl
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${TF_DIR:-${SCRIPT_DIR}/../terraform}"
MODE=apply CIDRS="" EXEMPT="" SERVICES="" DRY_RUN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --cidrs)    CIDRS="$2"; shift 2 ;;
    --exempt)   EXEMPT="$2"; shift 2 ;;
    --services) SERVICES="$2"; shift 2 ;;
    --show)     MODE=show; shift ;;
    --remove)   MODE=remove; shift ;;
    --dry-run)  DRY_RUN=1; shift ;;
    -h|--help)  sed -n '2,28p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1 (see --help)" >&2; exit 1 ;;
  esac
done

for bin in aws terraform python3 curl; do
  command -v "$bin" >/dev/null || { echo "ERROR: '$bin' not found in PATH" >&2; exit 1; }
done

OUTPUTS="$(terraform -chdir="$TF_DIR" output -json 2>/dev/null)" \
  || { echo "ERROR: terraform output failed. Has the stack been applied?" >&2; exit 1; }

# One line per target: "<service> <scope> <arn>". The endpoint segment is
# "runtime-endpoint", not "endpoint" as some doc examples show; a wrong ARN
# surfaces as AccessDeniedException, not NotFound.
TARGETS="$(TF_OUTPUTS="$OUTPUTS" python3 - "$SERVICES" <<'PY'
import json, os, sys
wanted = [s for s in sys.argv[1].split(",") if s]
arns = json.loads(os.environ["TF_OUTPUTS"]).get("runtime_arns", {}).get("value") or {}
for svc, arn in sorted(arns.items()):
    if wanted and svc not in wanted:
        continue
    print(svc, "runtime", arn)
    print(svc, "endpoint", f"{arn}/runtime-endpoint/DEFAULT")
PY
)"
TARGETS="${TARGETS//$'\r'/}"  # Git Bash on Windows: python prints CRLF
[ -n "$TARGETS" ] || { echo "ERROR: no runtime found (check --services and that runtimes are applied)." >&2; exit 1; }
REGION="$(echo "$TARGETS" | head -n1 | awk '{print $3}' | cut -d: -f4)"

if [ "$MODE" = show ]; then
  while read -r svc scope arn; do
    echo; echo "$svc [$scope]"
    aws bedrock-agentcore-control get-resource-policy --resource-arn "$arn" \
      --region "$REGION" --no-cli-pager 2>/dev/null || echo "  (no resource policy attached)"
  done <<<"$TARGETS"
  exit 0
fi

if [ "$MODE" = remove ]; then
  echo "Removing IP allowlist policies..."
  while read -r svc scope arn; do
    if aws bedrock-agentcore-control delete-resource-policy --resource-arn "$arn" \
         --region "$REGION" --no-cli-pager >/dev/null 2>&1; then
      echo "  removed  $svc [$scope]"
    else
      echo "  none     $svc [$scope]"
    fi
  done <<<"$TARGETS"
  echo; echo "Done. The runtimes are reachable from any IP again (IAM still applies)."
  exit 0
fi

# ---- apply ----
if [ -z "$CIDRS" ]; then
  for url in https://checkip.amazonaws.com https://api.ipify.org https://ifconfig.me/ip; do
    ip="$(curl -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]')" || true
    if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
      echo "Detected public IP via $url"; CIDRS="$ip/32"; break
    fi
  done
  [ -n "$CIDRS" ] || { echo "ERROR: could not detect public IP. Pass --cidrs." >&2; exit 1; }
fi

IFS=, read -ra CIDR_LIST <<<"$CIDRS"
for c in "${CIDR_LIST[@]}"; do
  [[ "$c" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] \
    || { echo "ERROR: not a valid IPv4 CIDR: '$c' (e.g. 203.0.113.10/32)" >&2; exit 1; }
done
IFS=, read -ra EXEMPT_LIST <<<"$EXEMPT"
for p in "${EXEMPT_LIST[@]}"; do
  [[ "$p" =~ ^arn:aws(-cn)?:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@/_-]+$ ]] \
    || { echo "ERROR: not an IAM role ARN: '$p'" >&2; exit 1; }
done

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text --region "$REGION" | tr -d '\r')"
echo "Region  : $REGION"
echo "Account : $ACCOUNT_ID"
echo "Allowing: $CIDRS"
[ -n "$EXEMPT" ] && echo "Exempt  : $EXEMPT"
echo

# Policy files go to a private temp dir outside the repo and are deleted on exit.
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

while read -r svc scope arn; do
  file="$TMP_DIR/$svc-$scope.json"
  python3 - "$arn" "$ACCOUNT_ID" "$CIDRS" "$EXEMPT" >"$file" <<'PY'
import json, sys
arn, account, cidrs, exempt = sys.argv[1:]
cond = {"NotIpAddress": {"aws:SourceIp": cidrs.split(",")}}
if exempt:
    # Conditions in one statement are ANDed: deny = outside CIDRs AND not exempt.
    cond["ArnNotEquals"] = {"aws:PrincipalArn": exempt.split(",")}
print(json.dumps({
    "Version": "2012-10-17",
    "Statement": [
        {"Sid": "AllowAccountPrincipals", "Effect": "Allow",
         "Principal": {"AWS": account},
         "Action": "bedrock-agentcore:InvokeAgentRuntime", "Resource": arn},
        {"Sid": "DenyOutsideAllowedCidrs", "Effect": "Deny",
         "Principal": {"AWS": "*"},
         "Action": "bedrock-agentcore:InvokeAgentRuntime", "Resource": arn,
         "Condition": cond},
    ],
}, indent=2))
PY
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "--- $svc [$scope] (dry run, not applied)"; cat "$file"; continue
  fi
  aws bedrock-agentcore-control put-resource-policy --resource-arn "$arn" \
    --policy "file://$file" --region "$REGION" --no-cli-pager >/dev/null
  echo "  applied  $svc [$scope]"
done <<<"$TARGETS"

[ "$DRY_RUN" -eq 1 ] && { echo; echo "Dry run: nothing applied."; exit 0; }
echo; echo "Done. Invocation is now restricted to the CIDRs above."
echo "Check with: ./scripts/update-ip-policy.sh --show"
echo "Undo with : ./scripts/update-ip-policy.sh --remove"
