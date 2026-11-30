# ---------------------------------------------------------------------------
# ARM64 image builder (CodeBuild)
#
# AgentCore Runtime only accepts ARM64 images. Rather than requiring Docker +
# buildx on every workstation, this builds natively on ARM64 CodeBuild compute
# inside the target region, so `docker build` produces arm64 without emulation.
#
# Source type is NO_SOURCE: the inline buildspec clones the public fork itself.
# That avoids wiring up GitHub source credentials for a public repository.
#
# One project serves both services; the service-specific values are supplied
# per build via --environment-variables-override (see scripts/build.ps1).
# ---------------------------------------------------------------------------

variable "enable_codebuild_builder" {
  type        = bool
  description = "Create the CodeBuild project used to build ARM64 images."
  default     = true
}

variable "builder_repo_url" {
  type        = string
  description = "Git repository containing the MCP servers."
  default     = "https://github.com/mengchencloud/mcp.git"
}

data "aws_iam_policy_document" "codebuild_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["codebuild.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "codebuild" {
  count = var.enable_codebuild_builder ? 1 : 0

  name               = "${var.project_name}-builder"
  description        = "CodeBuild role for building ARM64 MCP server images"
  assume_role_policy = data.aws_iam_policy_document.codebuild_assume.json

  tags = local.common_tags
}

data "aws_iam_policy_document" "codebuild" {
  count = var.enable_codebuild_builder ? 1 : 0

  statement {
    sid    = "Logs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "EcrAuthToken"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "EcrPush"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [for r in aws_ecr_repository.mcp : r.arn]
  }
}

resource "aws_iam_role_policy" "codebuild" {
  count = var.enable_codebuild_builder ? 1 : 0

  name   = "build-and-push"
  role   = aws_iam_role.codebuild[0].id
  policy = data.aws_iam_policy_document.codebuild[0].json
}

resource "aws_codebuild_project" "builder" {
  count = var.enable_codebuild_builder ? 1 : 0

  name          = "${var.project_name}-builder"
  description   = "Builds ARM64 MCP server images and pushes them to ECR"
  service_role  = aws_iam_role.codebuild[0].arn
  build_timeout = 30

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    # ARM_CONTAINER so the resulting image is natively arm64.
    type                        = "ARM_CONTAINER"
    compute_type                = "BUILD_GENERAL1_SMALL"
    image                       = "aws/codebuild/amazonlinux2-aarch64-standard:3.0"
    image_pull_credentials_type = "CODEBUILD"
    privileged_mode             = true # required to run dockerd

    environment_variable {
      name  = "REGISTRY"
      value = "${local.account_id}.dkr.ecr.${var.region}.${local.dns_suffix}"
    }

    environment_variable {
      name  = "REPO_URL"
      value = var.builder_repo_url
    }

    # Overridden per build.
    environment_variable {
      name  = "REPO_REF"
      value = "main"
    }

    environment_variable {
      name  = "SRC_SUBDIR"
      value = "src/aws-api-mcp-server"
    }

    environment_variable {
      name  = "IMAGE_URI"
      value = "unset"
    }
  }

  source {
    type = "NO_SOURCE"

    # Every command is a single-quoted YAML scalar on purpose. An unquoted
    # scalar containing " : " (space-colon-space) is parsed by YAML as a
    # mapping, which CodeBuild rejects with YAML_FILE_ERROR before the build
    # even starts. Quoting sidesteps that for colons, braces and pipes alike.
    #
    # The architecture check is deliberate: ARM_CONTAINER builds arm64
    # natively, but a wrong-arch image is accepted by AgentCore and only fails
    # later at session start, which is a confusing way to find out.
    buildspec = <<-EOT
      version: 0.2
      phases:
        pre_build:
          commands:
            - 'echo "target image = $IMAGE_URI"'
            - 'echo "source = $REPO_URL ref=$REPO_REF subdir=$SRC_SUBDIR"'
            - 'if [ "$IMAGE_URI" = "unset" ]; then echo "IMAGE_URI was not overridden"; exit 1; fi'
            - 'aws ecr get-login-password --region $AWS_DEFAULT_REGION | docker login --username AWS --password-stdin $REGISTRY'
        build:
          commands:
            - 'git clone --branch "$REPO_REF" --depth 1 "$REPO_URL" /tmp/src'
            - 'cd /tmp/src/$SRC_SUBDIR && docker build -t "$IMAGE_URI" .'
            - 'ARCH=$(docker image inspect "$IMAGE_URI" --format "{{.Architecture}}"); echo "built architecture = $ARCH"; if [ "$ARCH" != "arm64" ]; then echo "expected arm64"; exit 1; fi'
        post_build:
          commands:
            - 'docker push "$IMAGE_URI"'
            - 'echo "pushed $IMAGE_URI"'
    EOT
  }

  logs_config {
    cloudwatch_logs {
      group_name  = "/aws/codebuild/${var.project_name}-builder"
      stream_name = "build"
    }
  }

  tags = local.common_tags
}

output "builder_project_name" {
  description = "CodeBuild project that builds the ARM64 images."
  value       = var.enable_codebuild_builder ? aws_codebuild_project.builder[0].name : null
}
