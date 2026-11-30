data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition  # aws-cn
  dns_suffix = data.aws_partition.current.dns_suffix # amazonaws.com.cn

  common_tags = merge({
    Project   = var.project_name
    ManagedBy = "Terraform"
    Platform  = "BedrockAgentCore"
  }, var.tags)

  # Enabled services, keyed by short name. The key becomes part of every
  # resource name, so keep it DNS/identifier friendly.
  services = {
    for name, cfg in {
      aws-api = {
        enabled     = var.deploy_aws_api
        image       = var.aws_api_image
        description = "AWS API MCP server - AWS CLI execution with cross-account AssumeRole"
        # Same env contract as the ECS deployment. The MCP protocol contract
        # (0.0.0.0:8000/mcp, stateless streamable-http) is already satisfied by
        # these variables, which is why the container itself needs no change.
        environment_variables = {
          AWS_REGION                  = var.region
          AWS_API_MCP_TRANSPORT       = "streamable-http"
          AWS_API_MCP_STATELESS_HTTP  = "true"
          AWS_API_MCP_HOST            = "0.0.0.0"
          AWS_API_MCP_PORT            = "8000"
          AWS_API_MCP_ALLOWED_HOSTS   = "*"
          AWS_API_MCP_ALLOWED_ORIGINS = "*"
          # Authorization moved up to the AgentCore Identity layer, so the
          # container no longer validates bearer tokens itself.
          AUTH_TYPE = "no-auth"
          # Server-side read-only enforcement, on top of the role's
          # ReadOnlyAccess. Keeps call_aws available but refuses mutating
          # commands. See variables.tf for why the proxy's --read-only flag
          # is the wrong tool for this.
          READ_OPERATIONS_ONLY = var.aws_api_read_operations_only ? "true" : "false"
        }
      }
      aws-doc = {
        enabled     = var.deploy_aws_doc
        image       = var.aws_doc_image
        description = "AWS Documentation MCP server - AWS China documentation search"
        environment_variables = {
          AWS_DOCUMENTATION_PARTITION = "aws-cn"
          FASTMCP_TRANSPORT           = "streamable-http"
          FASTMCP_STATELESS_HTTP      = "true"
          FASTMCP_HOST                = "0.0.0.0"
          FASTMCP_PORT                = "8000"
          FASTMCP_LOG_LEVEL           = "INFO"
        }
      }
    } : name => cfg if cfg.enabled
  }

  # Runtime names must be identifier-safe: no dashes allowed.
  runtime_names = {
    for name, _ in local.services :
    name => replace("${var.project_name}_${name}", "-", "_")
  }

  use_jwt = var.jwt_discovery_url != ""
}

# ---------------------------------------------------------------------------
# ECR - one repository per MCP server, holding ARM64 images
# ---------------------------------------------------------------------------

resource "aws_ecr_repository" "mcp" {
  for_each = local.services

  name                 = "${var.project_name}/${each.key}"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = local.common_tags
}

resource "aws_ecr_lifecycle_policy" "mcp" {
  for_each = aws_ecr_repository.mcp

  repository = each.value.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the 10 most recent images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 10
      }
      action = { type = "expire" }
    }]
  })
}

# ---------------------------------------------------------------------------
# IAM - AgentCore Runtime execution role (one per service, least privilege)
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["bedrock-agentcore.amazonaws.com"]
    }

    # Confused-deputy protection: only this account's runtimes may assume it.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${local.partition}:bedrock-agentcore:${var.region}:${local.account_id}:*"]
    }
  }
}

resource "aws_iam_role" "runtime" {
  for_each = local.services

  name               = "${var.project_name}-${each.key}-runtime"
  description        = "AgentCore Runtime execution role for ${each.key}"
  assume_role_policy = data.aws_iam_policy_document.assume_role.json

  tags = local.common_tags
}

# Baseline permissions every AgentCore Runtime needs: pull its image, write
# logs and traces, and mint workload access tokens.
data "aws_iam_policy_document" "runtime_baseline" {
  for_each = local.services

  statement {
    sid       = "EcrAuthToken"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "EcrPullImage"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [aws_ecr_repository.mcp[each.key].arn]
  }

  statement {
    sid    = "Observability"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogStreams",
      "cloudwatch:PutMetricData",
      "xray:PutTraceSegments",
      "xray:PutTelemetryRecords",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "WorkloadIdentity"
    effect    = "Allow"
    actions   = ["bedrock-agentcore:GetWorkloadAccessToken"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "runtime_baseline" {
  for_each = local.services

  name   = "baseline"
  role   = aws_iam_role.runtime[each.key].id
  policy = data.aws_iam_policy_document.runtime_baseline[each.key].json
}

# aws-api additionally needs read-only AWS access plus the ability to hop into
# target accounts. This mirrors the ECS task role exactly, so the cross-account
# model carries over unchanged.
resource "aws_iam_role_policy_attachment" "aws_api_readonly" {
  count = var.deploy_aws_api ? 1 : 0

  role       = aws_iam_role.runtime["aws-api"].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "aws_api_cross_account" {
  count = var.deploy_aws_api ? 1 : 0

  statement {
    sid       = "AssumeCrossAccountReadOnly"
    effect    = "Allow"
    actions   = ["sts:AssumeRole"]
    resources = ["arn:${local.partition}:iam::*:role/${var.cross_account_role_name}"]
  }
}

resource "aws_iam_role_policy" "aws_api_cross_account" {
  count = var.deploy_aws_api ? 1 : 0

  name   = "cross-account"
  role   = aws_iam_role.runtime["aws-api"].id
  policy = data.aws_iam_policy_document.aws_api_cross_account[0].json
}

# ---------------------------------------------------------------------------
# AgentCore Runtime - one per MCP server
#
# This single resource replaces, per service: an ECS task definition, an ECS
# service, an ALB target group, an ALB listener rule with its token check and
# path rewrite, and the surrounding VPC / subnet / NAT / security-group plumbing.
# ---------------------------------------------------------------------------

resource "aws_bedrockagentcore_agent_runtime" "mcp" {
  for_each = local.services

  agent_runtime_name = local.runtime_names[each.key]
  description        = each.value.description
  role_arn           = aws_iam_role.runtime[each.key].arn

  agent_runtime_artifact {
    container_configuration {
      # MUST be an ARM64 image.
      container_uri = each.value.image != "" ? each.value.image : "${aws_ecr_repository.mcp[each.key].repository_url}:arm64"
    }
  }

  environment_variables = each.value.environment_variables

  # MCP, not HTTP: the platform then expects /mcp on port 8000 and injects
  # Mcp-Session-Id for requests that arrive without one.
  protocol_configuration {
    server_protocol = "MCP"
  }

  # PUBLIC keeps the demo simple. Switch to VPC (with network_mode_config) when
  # the server has to reach private resources.
  network_configuration {
    network_mode = "PUBLIC"
  }

  lifecycle_configuration {
    idle_runtime_session_timeout = var.idle_session_timeout_seconds
    max_lifetime                 = var.max_session_lifetime_seconds
  }

  # Forward caller context into the container. Under SigV4 these values are
  # client-asserted and unverified; see variables.tf for the security note.
  dynamic "request_header_configuration" {
    for_each = length(var.request_header_allowlist) > 0 ? [1] : []

    content {
      request_header_allowlist = var.request_header_allowlist
    }
  }

  # Omitted entirely => IAM SigV4 inbound authorization.
  # China region: Cognito user pools are NOT supported here; discovery_url must
  # point at another OIDC-compliant provider.
  dynamic "authorizer_configuration" {
    for_each = local.use_jwt ? [1] : []

    content {
      custom_jwt_authorizer {
        discovery_url    = var.jwt_discovery_url
        allowed_audience = var.jwt_allowed_audience
        allowed_clients  = var.jwt_allowed_clients
      }
    }
  }

  tags = merge(local.common_tags, { Service = each.key })

  depends_on = [aws_iam_role_policy.runtime_baseline]
}

# ---------------------------------------------------------------------------
# Client invoke policy - the inbound half of the SigV4 model
#
# This is what replaces the bearer token. Attach it to the IAM user, role or
# SSO permission set that runs the MCP client.
#
# Authorization for InvokeAgentRuntime is HIERARCHICAL: AWS evaluates the
# identity-based policy against BOTH the agent runtime and the agent endpoint
# resource. Granting only the bare runtime ARN results in AccessDenied, which
# is why "${arn}/*" is included to cover the endpoint sub-resource (the
# DEFAULT endpoint, when qualifier=DEFAULT).
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "client_invoke" {
  statement {
    sid     = "InvokeMcpRuntimes"
    effect  = "Allow"
    actions = ["bedrock-agentcore:InvokeAgentRuntime"]

    resources = flatten([
      for r in aws_bedrockagentcore_agent_runtime.mcp : [
        r.agent_runtime_arn,        # the runtime itself
        "${r.agent_runtime_arn}/*", # its endpoints (DEFAULT, and any versioned ones)
      ]
    ])
  }
}

resource "aws_iam_policy" "client_invoke" {
  name        = "${var.project_name}-client-invoke"
  description = "Allows an MCP client to invoke the hosted MCP runtimes via SigV4"
  policy      = data.aws_iam_policy_document.client_invoke.json

  tags = local.common_tags
}

# ---------------------------------------------------------------------------
# Resource-based policy: source IP allowlist
#
# This is the AgentCore equivalent of the ALB security-group allowlist, and it
# is enforced by IAM rather than by the network.
#
# Authorization is hierarchical, so the policy is attached to BOTH the runtime
# and its DEFAULT endpoint. Attaching it to only one leaves the other path open.
#
# Shape note: a resource policy must name its own exact ARN; "Resource": "*"
# is rejected at validation time.
# ---------------------------------------------------------------------------

locals {
  # runtime ARN -> its DEFAULT endpoint ARN, so both levels get the policy.
  policy_targets = length(var.allowed_source_cidrs) == 0 ? {} : merge(
    {
      for k, r in aws_bedrockagentcore_agent_runtime.mcp :
      "${k}-runtime" => r.agent_runtime_arn
    },
    {
      # "runtime-endpoint", not "endpoint": verified against
      # list-agent-runtime-endpoints. An incorrect ARN fails as AccessDenied.
      for k, r in aws_bedrockagentcore_agent_runtime.mcp :
      "${k}-endpoint" => "${r.agent_runtime_arn}/runtime-endpoint/DEFAULT"
    }
  )
}

data "aws_iam_policy_document" "source_ip" {
  for_each = local.policy_targets

  # Allow the account's own principals ...
  statement {
    sid     = "AllowAccountPrincipals"
    effect  = "Allow"
    actions = ["bedrock-agentcore:InvokeAgentRuntime"]

    principals {
      type        = "AWS"
      identifiers = [local.account_id]
    }

    resources = [each.value]
  }

  # ... but deny everything that does not come from an approved CIDR.
  # Explicit deny wins over any Allow, including a broad identity policy.
  statement {
    sid     = "DenyOutsideAllowedCidrs"
    effect  = "Deny"
    actions = ["bedrock-agentcore:InvokeAgentRuntime"]

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    resources = [each.value]

    condition {
      test     = "NotIpAddress"
      variable = "aws:SourceIp"
      values   = var.allowed_source_cidrs
    }
  }
}

resource "aws_bedrockagentcore_resource_policy" "source_ip" {
  for_each = local.policy_targets

  resource_arn = each.value
  policy       = data.aws_iam_policy_document.source_ip[each.key].json
}
