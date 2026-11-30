output "ecr_repositories" {
  description = "ECR repository URLs. Push ARM64 images here."
  value       = { for k, v in aws_ecr_repository.mcp : k => v.repository_url }
}

output "runtime_arns" {
  description = "AgentCore Runtime ARNs, keyed by service name."
  value       = { for k, v in aws_bedrockagentcore_agent_runtime.mcp : k => v.agent_runtime_arn }
}

output "runtime_ids" {
  description = "AgentCore Runtime IDs, keyed by service name."
  value       = { for k, v in aws_bedrockagentcore_agent_runtime.mcp : k => v.agent_runtime_id }
}

output "execution_role_arns" {
  description = "Runtime execution role ARNs. Trust these from cross-account roles."
  value       = { for k, v in aws_iam_role.runtime : k => v.arn }
}

output "invoke_endpoints" {
  description = "HTTPS endpoints for InvokeAgentRuntime. The ARN is URL-encoded in the path."
  value = {
    for k, v in aws_bedrockagentcore_agent_runtime.mcp :
    k => "https://bedrock-agentcore.${var.region}.${local.dns_suffix}/runtimes/${urlencode(v.agent_runtime_arn)}/invocations?qualifier=DEFAULT"
  }
}

output "inbound_auth_mode" {
  description = "Which inbound authorization the runtimes were created with."
  value       = local.use_jwt ? "CUSTOM_JWT (${var.jwt_discovery_url})" : "AWS_IAM (SigV4)"
}

output "client_invoke_policy_arn" {
  description = "Attach this policy to whoever runs the MCP client. Replaces the bearer token."
  value       = aws_iam_policy.client_invoke.arn
}

output "client_attach_command" {
  description = "Ready-to-run command to grant a role access to the MCP runtimes."
  value       = "aws iam attach-role-policy --role-name <your-client-role> --policy-arn ${aws_iam_policy.client_invoke.arn} --region ${var.region} --no-cli-pager"
}
