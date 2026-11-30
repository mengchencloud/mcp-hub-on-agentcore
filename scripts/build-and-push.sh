#!/usr/bin/env bash
#
# Build an MCP server as an ARM64 image and push it to ECR.
#
# ARM64 is a hard requirement of AgentCore Runtime. An x86_64 image is accepted
# by the API but the runtime will fail to start, so we verify the architecture
# of the built image before pushing.
#
# Usage:
#   ./scripts/build-and-push.sh aws-api
#   ./scripts/build-and-push.sh aws-doc
#
# Environment overrides:
#   REGION        default cn-northwest-1
#   PROJECT_NAME  default agentcore-mcp-hub  (must match terraform var)
#   IMAGE_TAG     default arm64
#   MCP_REPO_URL  default https://github.com/mengchencloud/mcp.git
#   AWS_API_REF / AWS_DOC_REF   git ref to build
#
# Why a fork and not awslabs/mcp upstream:
#   - aws-api  : upstream has no cross-account AssumeRole support (PR #2702)
#   - aws-doc  : upstream has no streamable-HTTP transport at all (PR #2247),
#                and AgentCore Runtime can only host streamable-HTTP servers
# Once both PRs merge upstream, switch with:
#   MCP_REPO_URL=https://github.com/awslabs/mcp.git AWS_API_REF=main ...
set -euo pipefail

SERVICE="${1:-}"
REGION="${REGION:-cn-northwest-1}"
PROJECT_NAME="${PROJECT_NAME:-agentcore-mcp-hub}"
IMAGE_TAG="${IMAGE_TAG:-arm64}"
REPO_URL="${MCP_REPO_URL:-https://github.com/mengchencloud/mcp.git}"

case "$SERVICE" in
  aws-api)
    # Adds cross-account AssumeRole to call_aws.
    REPO_REF="${AWS_API_REF:-feat/cross-account-support}"
    SRC_SUBDIR="src/aws-api-mcp-server"
    TFVAR_KEY="aws_api_image"
    ;;
  aws-doc)
    # Adds streamable-HTTP transport, which upstream lacks entirely.
    REPO_REF="${AWS_DOC_REF:-feature/aws-doc-streamable-http}"
    SRC_SUBDIR="src/aws-documentation-mcp-server"
    TFVAR_KEY="aws_doc_image"
    ;;
  *)
    echo "Usage: $0 <aws-api|aws-doc>" >&2
    exit 1
    ;;
esac

for bin in aws docker git; do
  command -v "$bin" >/dev/null || { echo "ERROR: '$bin' not found in PATH" >&2; exit 1; }
done

docker buildx version >/dev/null 2>&1 || {
  echo "ERROR: 'docker buildx' is required to cross-build ARM64 images." >&2
  exit 1
}

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text --region "$REGION")"
REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com.cn"
ECR_REPO="${REGISTRY}/${PROJECT_NAME}/${SERVICE}"
IMAGE_URI="${ECR_REPO}:${IMAGE_TAG}"

echo "==> Service     : ${SERVICE}"
echo "==> Region      : ${REGION}"
echo "==> Target image: ${IMAGE_URI}"

WORKDIR="$(mktemp -d)"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

echo "==> Cloning ${REPO_URL} (${REPO_REF})"
git clone --branch "$REPO_REF" --depth 1 "$REPO_URL" "${WORKDIR}/mcp"

BUILD_CTX="${WORKDIR}/mcp/${SRC_SUBDIR}"
[ -d "$BUILD_CTX" ] || { echo "ERROR: build context not found: ${SRC_SUBDIR}" >&2; exit 1; }

echo "==> Logging in to ECR"
aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY"

# Ensure a builder capable of cross-platform builds exists.
docker buildx inspect agentcore-builder >/dev/null 2>&1 \
  || docker buildx create --name agentcore-builder --use
docker buildx use agentcore-builder

echo "==> Building linux/arm64 image (loading locally first, to verify arch)"
docker buildx build \
  --platform linux/arm64 \
  --tag "$IMAGE_URI" \
  --load \
  "$BUILD_CTX"

ACTUAL_ARCH="$(docker image inspect "$IMAGE_URI" --format '{{.Architecture}}')"
if [ "$ACTUAL_ARCH" != "arm64" ]; then
  echo "ERROR: built image architecture is '${ACTUAL_ARCH}', expected 'arm64'." >&2
  echo "       AgentCore Runtime would accept this image but fail to start." >&2
  exit 1
fi
echo "==> Architecture verified: ${ACTUAL_ARCH}"

echo "==> Pushing"
docker push "$IMAGE_URI"

echo
echo "Done. Add this to terraform/terraform.tfvars:"
echo "  ${TFVAR_KEY} = \"${IMAGE_URI}\""
