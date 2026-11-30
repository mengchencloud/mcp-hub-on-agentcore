variable "region" {
  type        = string
  description = "AWS China region. AgentCore is available in cn-north-1 and cn-northwest-1."
  default     = "cn-northwest-1"

  validation {
    condition     = contains(["cn-north-1", "cn-northwest-1"], var.region)
    error_message = "AgentCore in the China partition is only available in cn-north-1 and cn-northwest-1."
  }
}

variable "project_name" {
  type        = string
  description = "Name prefix for all resources."
  default     = "agentcore-mcp-hub"
}

# ---------------------------------------------------------------------------
# Service toggles
# ---------------------------------------------------------------------------

variable "deploy_aws_api" {
  type        = bool
  description = "Deploy the aws-api MCP server (AWS CLI execution, cross-account AssumeRole)."
  default     = true
}

variable "deploy_aws_doc" {
  type        = bool
  description = "Deploy the aws-doc MCP server (AWS China documentation search)."
  default     = true
}

# ---------------------------------------------------------------------------
# Container images
#
# AgentCore Runtime REQUIRES ARM64 images. Build them with
# scripts/build-and-push-*.sh (docker buildx --platform linux/arm64).
# Leave empty to fall back to "<ecr-repo-url>:arm64".
# ---------------------------------------------------------------------------

variable "aws_api_image" {
  type        = string
  description = "Full ECR image URI for the aws-api MCP server (ARM64)."
  default     = ""
}

variable "aws_doc_image" {
  type        = string
  description = "Full ECR image URI for the aws-doc MCP server (ARM64)."
  default     = ""
}

# ---------------------------------------------------------------------------
# Inbound authorization
#
# China region notes:
#   - Amazon Cognito CANNOT be used as an inbound authorizer.
#   - Private IdP configurations are not available.
#   - Leaving jwt_discovery_url empty selects IAM SigV4, which is the simplest
#     and recommended choice for an internal tooling platform.
# ---------------------------------------------------------------------------

variable "jwt_discovery_url" {
  type        = string
  description = "OIDC discovery URL ending in /.well-known/openid-configuration. Empty = use IAM SigV4 instead of CUSTOM_JWT."
  default     = ""
}

variable "jwt_allowed_audience" {
  type        = list(string)
  description = "Allowed JWT audiences. Only used when jwt_discovery_url is set."
  default     = []
}

variable "jwt_allowed_clients" {
  type        = list(string)
  description = "Allowed JWT client IDs. Only used when jwt_discovery_url is set."
  default     = []
}

# ---------------------------------------------------------------------------
# Session lifecycle
# ---------------------------------------------------------------------------

variable "idle_session_timeout_seconds" {
  type        = number
  description = "Idle runtime session timeout in seconds. Platform default is 900 (15 min)."
  default     = 900
}

variable "max_session_lifetime_seconds" {
  type        = number
  description = "Maximum session lifetime in seconds. MicroVM hard ceiling is 28800 (8 h)."
  default     = 28800

  validation {
    condition     = var.max_session_lifetime_seconds <= 28800
    error_message = "MicroVM sessions cannot exceed 8 hours (28800 s). The 14-day Instances capacity provider is not available in the China regions."
  }
}

# ---------------------------------------------------------------------------
# Cross-account access (aws-api only)
# ---------------------------------------------------------------------------

variable "cross_account_role_name" {
  type        = string
  description = "Role name the aws-api runtime may assume in target accounts."
  default     = "McpCrossAccountReadOnly"
}

variable "tags" {
  type        = map(string)
  description = "Extra tags applied to all resources."
  default     = {}
}

# ---------------------------------------------------------------------------
# Request header pass-through (identity / context propagation)
#
# Headers listed here are forwarded to the container, where the MCP server can
# read them from the request context. This is the ONLY supported way to get
# caller context into the runtime.
#
# Rules enforced by the platform:
#   - up to 20 headers, each value <= 4 KB
#   - "x-amz-*" and "x-amzn-*" are rejected (reserved for SigV4), EXCEPT
#     "X-Amzn-Bedrock-AgentCore-Runtime-Custom-*"
#   - "Authorization" is only allowed when a customJWTAuthorizer is configured
#   - a long list of standard headers is restricted (Host, Cookie, Accept, ...)
#
# SECURITY: under SigV4 these values are ASSERTED BY THE CLIENT and are not
# verified against the caller's IAM identity. Treat them as hints, not as
# authentication. For a verified identity use CUSTOM_JWT and forward
# "Authorization" so the server can validate the token itself.
# ---------------------------------------------------------------------------

variable "request_header_allowlist" {
  type        = list(string)
  description = "HTTP headers forwarded to the MCP server container. Empty = forward none."
  default     = []

  validation {
    condition     = length(var.request_header_allowlist) <= 20
    error_message = "AgentCore Runtime allows at most 20 allowlisted headers."
  }

  validation {
    condition = alltrue([
      for h in var.request_header_allowlist :
      !can(regex("(?i)^x-amzn?-", h)) || can(regex("(?i)^x-amzn-bedrock-agentcore-runtime-custom-", h))
    ])
    error_message = "Headers starting with x-amz- or x-amzn- are reserved, except X-Amzn-Bedrock-AgentCore-Runtime-Custom-*."
  }
}

# ---------------------------------------------------------------------------
# Source IP allowlist (resource-based policy)
#
# Pins invocation to a set of CIDRs, e.g. the customer's office egress NAT.
# Implemented as an explicit Deny on NotIpAddress, because an explicit deny
# always wins and cannot be bypassed by a permissive identity policy.
#
# Caveat: aws:SourceIp is the PUBLIC IP as seen by the AWS API endpoint. It is
# meaningless for traffic arriving over a VPC interface endpoint - use
# aws:SourceVpc / aws:SourceVpce there instead. Note also that in the China
# regions there is no PrivateLink endpoint for the Runtime DATA plane (only
# bedrock-agentcore-control and bedrock-agentcore.gateway), so VPC-scoped
# access to a Runtime has to go through a Gateway.
# ---------------------------------------------------------------------------

variable "allowed_source_cidrs" {
  type        = list(string)
  description = "Public CIDRs permitted to invoke the runtimes. Empty = no IP restriction."
  default     = []

  validation {
    condition = alltrue([
      for c in var.allowed_source_cidrs : can(cidrnetmask(c))
    ])
    error_message = "Each entry must be a valid IPv4 CIDR, for example 203.0.113.10/32."
  }
}

# ---------------------------------------------------------------------------
# aws-api hardening
#
# Server-side read-only enforcement. The server compares each CLI command
# against a list of known read-only actions and refuses anything else, while
# keeping the call_aws tool itself available.
#
# This is the right lever, NOT the proxy's --read-only flag: that flag drops
# any tool not annotated readOnlyHint=true, which removes call_aws entirely
# and leaves the server useless (verified against the deployed runtime).
#
# IAM remains the primary control - the execution role already carries
# ReadOnlyAccess. This is defence in depth on top of it.
# ---------------------------------------------------------------------------

variable "aws_api_read_operations_only" {
  type        = bool
  description = "Set READ_OPERATIONS_ONLY on the aws-api server, blocking mutating CLI commands."
  default     = true
}
