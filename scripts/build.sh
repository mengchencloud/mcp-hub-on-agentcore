#!/usr/bin/env bash
#
# Build MCP server images as ARM64 on CodeBuild and push them to ECR.
# Linux/macOS counterpart of scripts/build.ps1.
#
# The build runs on ARM64 CodeBuild compute in the target region, so no local
# Docker is needed. The buildspec still checks the image architecture before
# pushing. On success the image URIs are written into terraform/terraform.tfvars.
#
# Usage:
#   ./scripts/build.sh                 # both services
#   ./scripts/build.sh aws-doc         # one service
#   ./scripts/build.sh --no-wait       # start builds and return
#
# Requires: aws, terraform, python3
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${TF_DIR:-${SCRIPT_DIR}/../terraform}"
NO_WAIT=0
SERVICES=()

for arg in "$@"; do
  case "$arg" in
    aws-api|aws-doc) SERVICES+=("$arg") ;;
    --no-wait)       NO_WAIT=1 ;;
    *) echo "Usage: $0 [aws-api] [aws-doc] [--no-wait]" >&2; exit 1 ;;
  esac
done
[ ${#SERVICES[@]} -eq 0 ] && SERVICES=(aws-api aws-doc)

for bin in aws terraform python3; do
  command -v "$bin" >/dev/null || { echo "ERROR: '$bin' not found in PATH" >&2; exit 1; }
done

# Fork branch and source directory per service.
#   aws-api : upstream lacks cross-account AssumeRole           (PR #2702)
#   aws-doc : upstream lacks streamable-HTTP transport entirely (PR #2247)
spec() {
  case "$1" in
    aws-api) echo "feat/cross-account-support src/aws-api-mcp-server aws_api_image" ;;
    aws-doc) echo "feature/aws-doc-streamable-http src/aws-documentation-mcp-server aws_doc_image" ;;
  esac
}

OUTPUTS="$(terraform -chdir="$TF_DIR" output -json)"
tfout() {  # tfout <output> [map-key]
  python3 -c '
import json, sys
o = json.loads(sys.stdin.read()).get(sys.argv[1], {}).get("value")
if len(sys.argv) > 2:
    o = (o or {}).get(sys.argv[2])
elif isinstance(o, dict):
    o = next(iter(o.values()), None)
print(o or "")' "$@" <<<"$OUTPUTS" | tr -d '\r'
}

PROJECT="$(tfout builder_project_name)"
[ -n "$PROJECT" ] || { echo "ERROR: builder_project_name output missing. Apply the ECR/CodeBuild stage first." >&2; exit 1; }

# Region from any runtime ARN; default cn-northwest-1 before runtimes exist.
ANY_ARN="$(tfout runtime_arns)"
REGION="${REGION:-$( [ -n "$ANY_ARN" ] && echo "$ANY_ARN" | cut -d: -f4 || echo cn-northwest-1 )}"

declare -A BUILD_ID IMAGE TFVAR
for svc in "${SERVICES[@]}"; do
  read -r ref subdir key <<<"$(spec "$svc")"
  image="$(tfout ecr_repositories "$svc"):arm64"
  echo "==> Starting build: $svc"
  echo "    branch: $ref"
  echo "    image : $image"
  id="$(aws codebuild start-build \
    --project-name "$PROJECT" \
    --environment-variables-override \
      "name=REPO_REF,value=$ref" \
      "name=SRC_SUBDIR,value=$subdir" \
      "name=IMAGE_URI,value=$image" \
    --query 'build.id' --output text \
    --region "$REGION" --no-cli-pager)"
  echo "    build : $id"
  BUILD_ID[$svc]="$id"; IMAGE[$svc]="$image"; TFVAR[$svc]="$key"
done

if [ "$NO_WAIT" -eq 1 ]; then
  echo; echo "Builds started. Check them with:"
  for svc in "${SERVICES[@]}"; do
    echo "  aws codebuild batch-get-builds --ids ${BUILD_ID[$svc]} --region $REGION --no-cli-pager"
  done
  exit 0
fi

echo; echo "==> Waiting for builds (up to 35 min)"
deadline=$(( $(date +%s) + 35*60 ))
declare -A STATUS
while :; do
  pending=0
  for svc in "${SERVICES[@]}"; do
    [ -n "${STATUS[$svc]:-}" ] && continue
    read -r st phase <<<"$(aws codebuild batch-get-builds --ids "${BUILD_ID[$svc]}" \
      --query 'builds[0].[buildStatus,currentPhase]' --output text \
      --region "$REGION" --no-cli-pager)"
    if [ "$st" = "IN_PROGRESS" ]; then
      printf '    %-8s %s\n' "$svc" "$phase"; pending=1
    else
      STATUS[$svc]="$st"
    fi
  done
  [ "$pending" -eq 0 ] && break
  [ "$(date +%s)" -ge "$deadline" ] && { echo "ERROR: timed out waiting for builds" >&2; exit 1; }
  sleep 20
done

failed=0
for svc in "${SERVICES[@]}"; do
  echo "    ${STATUS[$svc]}  $svc"
  if [ "${STATUS[$svc]}" != "SUCCEEDED" ]; then
    echo "      logs: aws codebuild batch-get-builds --ids ${BUILD_ID[$svc]} --region $REGION --no-cli-pager"
    failed=1
  fi
done
[ "$failed" -eq 0 ] || { echo "ERROR: build failed" >&2; exit 1; }

# Write the image URIs into terraform.tfvars so `terraform apply` uses them.
TFVARS="$TF_DIR/terraform.tfvars"
touch "$TFVARS"
for svc in "${SERVICES[@]}"; do
  key="${TFVAR[$svc]}"; line="$key = \"${IMAGE[$svc]}\""
  if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$TFVARS"; then
    python3 - "$TFVARS" "$key" "$line" <<'PY'
import re, sys
path, key, line = sys.argv[1:]
text = open(path, encoding="utf-8").read()
text = re.sub(rf"(?m)^\s*{re.escape(key)}\s*=.*$", line, text)
open(path, "w", encoding="utf-8").write(text)
PY
  else
    printf '%s\n' "$line" >>"$TFVARS"
  fi
done

echo; echo "Updated terraform.tfvars with the image URIs."
echo "Next: cd terraform && terraform apply"
