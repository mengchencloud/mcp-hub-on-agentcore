# mcp-hub-on-agentcore

[English](#english) | [中文](#中文)

---

## English

Run the AWS MCP servers `aws-api` and `aws-doc` on Amazon Bedrock AgentCore
Runtime in the AWS China regions (`cn-north-1`, `cn-northwest-1`).

This is a reference project. It does the same job as
[mcp-hub-on-ecs](https://github.com/mengchencloud/mcp-hub-on-ecs), which runs
the servers on ECS Fargate behind an ALB. Here there is no ALB, no VPC, no
bearer token and no task running around the clock.

### Why AgentCore

With ALB + ECS you run TLS termination, path routing, token issuing and
rotation, a VPC with NAT, security-group allowlists, and Fargate tasks billed
24/7. AgentCore Runtime takes care of all of that and runs each session in its
own microVM. It also has limits, listed in
[`docs/alb-ecs-vs-agentcore.md`](docs/alb-ecs-vs-agentcore.md).

| | ALB + ECS | AgentCore |
|---|---|---|
| Resources per service | about 8 | 1 |
| Shared infrastructure | VPC, NAT, ALB, ACM, DNS, security groups | none |
| Billing | task-seconds, 24/7 | active CPU and memory |
| Client auth | long-lived bearer token | IAM SigV4 |
| Isolation | shared process | one microVM per session |

### Services

| Service | What it does | Source branch | Why not upstream |
|---|---|---|---|
| `aws-api` | runs AWS CLI commands | `feat/cross-account-support` | upstream has no cross-account `AssumeRole` (PR #2702) |
| `aws-doc` | searches AWS China documentation | `feature/aws-doc-streamable-http` | upstream has no streamable-HTTP transport (PR #2247) |

Both images are built from the fork
[mengchencloud/mcp](https://github.com/mengchencloud/mcp) of `awslabs/mcp`.
For `aws-doc` the fork is required: AgentCore Runtime only hosts
streamable-HTTP MCP servers, and the upstream server only speaks stdio. When
both PRs are merged upstream you can build from `awslabs/mcp` instead (see the
header of `scripts/build-and-push.sh`).

Servers for internal or account-specific work (cost collection, script
runners, ticketing) are not part of this project.

### Prerequisites

- An AWS China account
- Terraform 1.5 or later, AWS provider 6.60 or later (for the
  `aws_bedrockagentcore_*` resources)
- Python 3.9 or later with `boto3` (verification script, Linux scripts)
- Linux scripts: bash 4 or later, AWS CLI v2, `curl`
- Local Docker with buildx only if you build images on your own machine

AgentCore Runtime only accepts ARM64 images. The API accepts an x86_64 image,
and the container then fails to start.

### Quick start

Every script has a Windows version (`.ps1`) and a Linux version (`.sh`) with
the same behaviour. Images are built on ARM64 CodeBuild in the target region,
so you do not need Docker locally.

#### 1. Create the ECR repositories, IAM roles and the builder

Windows (PowerShell):

```powershell
cd terraform
copy terraform.tfvars.example terraform.tfvars
terraform init
terraform apply "-target=aws_ecr_repository.mcp" "-target=aws_ecr_lifecycle_policy.mcp" "-target=aws_codebuild_project.builder" "-target=aws_iam_role_policy.codebuild"
```

PowerShell splits an unquoted `-target=...` argument, so each one is quoted.

Linux:

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
terraform init
terraform apply -target=aws_ecr_repository.mcp -target=aws_ecr_lifecycle_policy.mcp \
  -target=aws_codebuild_project.builder -target=aws_iam_role_policy.codebuild
```

#### 2. Build and push the ARM64 images

```powershell
cd ..
.\scripts\build.ps1                    # both services
.\scripts\build.ps1 -Service aws-doc   # one service
```

```bash
cd ..
./scripts/build.sh                     # both services
./scripts/build.sh aws-doc             # one service
```

The build checks that `docker image inspect --format '{{.Architecture}}'`
returns `arm64` before it pushes. The scripts then write the image URIs into
`terraform.tfvars`.

To build on your own machine with Docker instead, use
`scripts/build-and-push.sh` (requires `docker buildx`).

#### 3. Create the runtimes

```bash
cd terraform
terraform apply
```

Each runtime takes about 4 minutes to create.

#### 4. Allow only your source IP

```powershell
cd ..
.\scripts\update-ip-policy.ps1          # detect this machine's public IP
.\scripts\update-ip-policy.ps1 -Show    # print the attached policies
.\scripts\update-ip-policy.ps1 -Remove  # remove the restriction
```

```bash
cd ..
./scripts/update-ip-policy.sh            # detect this machine's public IP
./scripts/update-ip-policy.sh --show
./scripts/update-ip-policy.sh --remove
./scripts/update-ip-policy.sh --dry-run  # print the policies, apply nothing
```

The script calls the AgentCore API directly, so the IP never goes into
`terraform.tfvars` or tfstate. Leave `allowed_source_cidrs` unset and
Terraform reports no drift.

If an AgentCore Gateway calls these runtimes, its calls do not come from your
IP. Exempt the Gateway role with `-ExemptPrincipalArns <role-arn>` (Windows)
or `--exempt <role-arn>` (Linux). The IP rule still applies to every other
caller.

#### 5. Verify

```bash
python scripts/verify_runtime.py --from-terraform --service aws-api
python scripts/verify_runtime.py --from-terraform --service aws-doc
```

The script exits with 0 only when the server returns a non-empty tool list.

### Permission model

There are two separate permission layers.

```
        ┌─ layer 1: inbound ─────────┐   ┌─ layer 2: outbound ──────────┐
client ─┤ caller's own IAM identity  ├──>┤ runtime execution role       ├──> AWS APIs
        │ bedrock-agentcore:         │   │ ReadOnlyAccess               │
        │   InvokeAgentRuntime       │   │ sts:AssumeRole -> target acct│
        └────────────────────────────┘   └──────────────────────────────┘
          who may call                     what the server can do
```

**Layer 1: who may call the runtime.** This replaces the bearer token.
Terraform creates a policy for it. Attach it to the identity that runs the
MCP client:

```bash
terraform output -raw client_attach_command
# aws iam attach-role-policy --role-name <your-client-role> \
#   --policy-arn arn:aws-cn:iam::<acct>:policy/agentcore-mcp-hub-client-invoke ...
```

The policy grants `bedrock-agentcore:InvokeAgentRuntime` on these runtimes
only. It lists both `<runtime-arn>` and `<runtime-arn>/*`, because AWS checks
the action against the runtime and against its endpoint. If you grant only the
runtime ARN, calls fail with `AccessDenied`.

**Layer 2: what `aws-api` can do in AWS.** These permissions come from the
runtime execution role, not from the caller. This works the same way as the
ECS task role: `ReadOnlyAccess` for the same account and `sts:AssumeRole` for
target accounts. Terraform creates and attaches the role.

The caller's identity is not passed on to the AWS API calls. Everyone who can
invoke the runtime gets the same AWS permissions. SigV4 controls whether you
can call the server, not what the server can do. The ALB setup behaved the
same way (one shared token, one shared task role), but neither setup gives you
per-user authorization.

#### Passing the caller's identity into the runtime

You can pass identity in HTTP headers. There are two ways, and they differ in
whether the server can trust the value.

The runtime only forwards headers listed in `request_header_allowlist` in
`terraform.tfvars`. The MCP server reads them from the request context. The
platform allows up to 20 headers of up to 4 KB each.

| | Verified identity | Unverified hint |
|---|---|---|
| Inbound auth | `CUSTOM_JWT` | `AWS_IAM` (SigV4) or `CUSTOM_JWT` |
| Header | `Authorization` (the JWT) | `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` |
| Set by | the IdP, signed | the client, unsigned |
| Can the server trust it? | yes, after validating the signature | no, any caller can set any value |
| China-region limit | IdP cannot be Cognito and must be publicly resolvable | none |

```hcl
# Verified: forward the JWT so the server can read user claims.
# Only works together with jwt_discovery_url.
request_header_allowlist = ["Authorization"]

# Unverified: pass a user id as a hint. Fine for logging and per-user
# sessions among trusted internal clients. Not an access control.
request_header_allowlist = ["X-Amzn-Bedrock-AgentCore-Runtime-Custom-UserId"]
```

Two hard limits:

- The SigV4 caller ARN is never forwarded. Headers starting with `x-amz-` or
  `x-amzn-` are reserved for request signing and the allowlist rejects them.
  The only exception is `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*`. Under
  SigV4 the server cannot verify who called it. CloudTrail still records the
  real principal for auditing.
- Forwarding `Authorization` requires `CUSTOM_JWT`. The platform rejects it on
  a SigV4-only runtime, so you choose either verified identity or SigV4.

For an internal platform with trusted clients, SigV4 plus an unverified
user-id header is usually enough for logging and per-user sessions. If a
security decision depends on the caller's identity, use `CUSTOM_JWT`.

#### Giving different callers different AWS permissions

From least to most work:

1. **One runtime per permission level.** Deploy the same image twice with
   different execution roles and give each client access to the one it needs.
   An idle runtime costs nothing, so this is the cheapest option.
2. **Pass the target role in the tool call.** The `aws-api` fork accepts a
   `role_arn` argument. Limit the execution role's `sts:AssumeRole` to the
   roles you approve.
3. **Switch to `CUSTOM_JWT` and use claims.** The server then sees the
   caller's identity and can apply per-user rules itself. This takes the most
   work, and in the China regions the IdP cannot be Cognito.

### Client credentials

You do not need access keys. The proxy uses the standard boto3 credential
chain, so whatever your AWS CLI uses also works here. In order of preference:

| Method | Setup | Notes |
|---|---|---|
| IAM Identity Center (SSO) | `aws sso login --profile <p>`, then `AWS_PROFILE=<p>` | Recommended. Short-lived credentials that refresh automatically and can be revoked centrally. Available in the China regions. |
| Assume-role profile | `~/.aws/config` with `role_arn` and `source_profile` | Good for cross-account access. The STS session is short-lived. |
| EC2 or ECS instance role | nothing | No setup when the client runs on AWS. |
| Static access keys | `~/.aws/credentials` | Works, but leaves a long-lived secret on disk, which SigV4 is meant to avoid. |

Put only the profile name in the MCP config. Do not paste an access key into
`mcp.json`, because these files often end up in git.

### Client configuration

#### Why a proxy is needed

An MCP client can either start a local process and talk JSON-RPC over stdio,
or open an HTTPS connection with fixed headers. AgentCore Runtime uses SigV4,
and a SigV4 signature is computed for each request from the body hash and a
timestamp, so it cannot be a fixed header. A local process has to sign the
requests.

This applies to MCP in general, not only to AgentCore: the MCP spec defines
OAuth for authentication and does not cover SigV4. AWS publishes an official
proxy for this case, and this project uses it.

```
client --stdio--> mcp-proxy-for-aws --SigV4 HTTPS--> AgentCore Runtime --> :8000/mcp
```

Any remote MCP server that needs per-request credentials works this way.
`mcp-remote` does the same for OAuth. Only servers with a static token can be
configured as a plain `url` plus `headers`.

#### Generate the config

The script reads the ARNs from terraform output and prints a block you can
paste, so you do not copy ARNs by hand.

```powershell
.\scripts\print-mcp-config.ps1                  # Kiro / Claude Desktop / Cline
.\scripts\print-mcp-config.ps1 -Client vscode   # GitHub Copilot in VS Code
.\scripts\print-mcp-config.ps1 -Fallback        # bundled proxy instead
```

```bash
./scripts/print-mcp-config.sh
./scripts/print-mcp-config.sh --client vscode
./scripts/print-mcp-config.sh --fallback
```

Merge the printed entries into your client config and restart the client.

#### Example output

```json
{
  "mcpServers": {
    "aws-doc-agentcore": {
      "command": "uvx",
      "args": [
        "mcp-proxy-for-aws-cli@latest",
        "<invoke endpoint from terraform output>",
        "--service", "bedrock-agentcore",
        "--region", "cn-northwest-1"
      ],
      "env": {
        "AWS_PROFILE": "default",
        "UV_DEFAULT_INDEX": "https://pypi.tuna.tsinghua.edu.cn/simple"
      },
      "autoApprove": ["read_documentation", "get_available_services"],
      "timeout": 180000
    }
  }
}
```

The config holds a profile name and no credentials. The proxy reads the
credentials from disk on every request, so after `aws sso login` the new
session works without restarting the client.

For GitHub Copilot the top-level key is `servers` (not `mcpServers`), and
each entry needs `"type": "stdio"`, because VS Code does not infer it. The
`vscode` client option handles both. Open the file from the Command Palette
with **MCP: Open Workspace Folder MCP Configuration**, and use Copilot in
Agent mode, because Ask mode does not call MCP tools.

#### Two options to know

Do not add `--read-only` to `aws-api`. It removes every tool not marked
`readOnlyHint=true`, and that includes `call_aws`, the main tool of the
server. On the deployed runtime the tool count dropped from 4 to 2, losing
`call_aws` and `clear_assumed_role_cache`.

Enforce read-only on the server side instead, with
`aws_api_read_operations_only` (default `true`). It sets
`READ_OPERATIONS_ONLY` on the runtime, which keeps `call_aws` and refuses
commands that change resources. IAM is still the main control: the execution
role already has `ReadOnlyAccess`.

For several accounts, set `AWS_MCP_PROXY_PROFILES="prod dev staging"`. The
agent can then pass `aws_profile` on each call and switch accounts without a
restart.

#### Fallback proxy

`scripts/mcp_stdio_proxy.py` does the same job in about 150 lines and needs
only boto3. Use it when `uvx` is not available, or to check whether a problem
comes from the official proxy. It also forces UTF-8 on stdio and strips a
BOM, which the official proxy does not do. Try it if you see
`Invalid JSON: expected value at line 1 column 1`.

Both proxies write logs to stderr only. The logs show up in the client's MCP
log and do not interfere with the JSON-RPC stream on stdout.

### Inbound authorization

The default is IAM SigV4, which suits internal platforms: you reuse existing
IAM or SSO identities, hand out no long-lived secrets, and CloudTrail records
the principal of every call.

To use OIDC JWT instead, set `jwt_discovery_url` in `terraform.tfvars`.
In the China regions:

- An Amazon Cognito user pool cannot be the inbound authorizer.
- Private IdPs are not supported. The discovery URL must be publicly
  resolvable.

### AgentCore in the China regions

Available in `cn-north-1` and `cn-northwest-1`: Runtime, Gateway, Identity,
Code Interpreter, Browser, Observability.

Not available yet: Memory, Policy, Harness, Evaluations, Optimizations,
Knowledge Bases, Registry, Payments.

Of these, only the missing Memory changes how you design an agent. This
project is not affected because both servers are stateless, but a multi-turn
conversational agent needs its own memory layer. See section 6 of
[`docs/alb-ecs-vs-agentcore.md`](docs/alb-ecs-vs-agentcore.md).

The list changes over time. Check in your account before relying on a
feature being unavailable:

```bash
aws bedrock-agentcore-control list-agent-runtimes --region cn-northwest-1 --no-cli-pager
```

### Session limits

| Limit | Value | Variable |
|---|---|---|
| Idle timeout | 15 min | `idle_session_timeout_seconds` |
| Maximum lifetime | 8 h | `max_session_lifetime_seconds` |

MicroVM is the only capacity type in the China regions. The Instances type
(14-day sessions, covered by EC2 commitments) is not available, so 8 hours is
the hard limit and the session filesystem is always temporary.

### Layout

```
terraform/
  main.tf                 ECR, IAM roles, client invoke policy, runtimes
  build.tf                ARM64 CodeBuild builder
scripts/
  build.ps1 / .sh         start CodeBuild, wait, write image URIs to tfvars
  build-and-push.sh       local build with Docker buildx
  update-ip-policy.ps1 / .sh  source-IP allowlist, applied outside Terraform
  print-mcp-config.ps1 / .sh  client config from terraform output
  mcp_stdio_proxy.py      fallback SigV4 proxy
  verify_runtime.py       one-shot check: initialize + tools/list
docs/
  alb-ecs-vs-agentcore.md differences from the ALB + ECS setup
  access-control.md       client deployment and access control
```

If clients cannot install the proxy, switch the runtime to `CUSTOM_JWT`.
Clients then connect with a URL and an `Authorization: Bearer` header,
without installing anything or holding AWS credentials. See
[`docs/access-control.md`](docs/access-control.md).

### Cleanup

```bash
cd terraform
terraform destroy
```

### License

Apache-2.0

---

## 中文

在亚马逊云科技中国区（`cn-north-1`、`cn-northwest-1`）的 Amazon Bedrock
AgentCore Runtime 上运行 AWS MCP Server `aws-api` 和 `aws-doc`。

这是一个参考项目，功能和
[mcp-hub-on-ecs](https://github.com/mengchencloud/mcp-hub-on-ecs) 相同，后者把
server 跑在 ALB 后面的 ECS Fargate 上。这里不用 ALB、不建 VPC、不发 Bearer
Token，也没有常驻任务。

### 为什么用 AgentCore

ALB + ECS 方案里，TLS 终结、路径路由、Token 签发和轮换、带 NAT 的 VPC、安全组
白名单都要自己管，Fargate 任务还要 7×24 计费。AgentCore Runtime 把这些都接管了，
并且每个会话跑在单独的 microVM 里。它也有限制，见
[`docs/alb-ecs-vs-agentcore.md`](docs/alb-ecs-vs-agentcore.md)。

| | ALB + ECS | AgentCore |
|---|---|---|
| 每个服务的资源数 | 约 8 个 | 1 个 |
| 共享基础设施 | VPC、NAT、ALB、ACM、DNS、安全组 | 无 |
| 计费 | 按任务秒数，7×24 | 按实际使用的 CPU 和内存 |
| 客户端认证 | 长期有效的 Bearer Token | IAM SigV4 |
| 隔离 | 共享进程 | 每个会话一个 microVM |

### 服务

| 服务 | 作用 | 源码分支 | 不用上游的原因 |
|---|---|---|---|
| `aws-api` | 执行 AWS CLI 命令 | `feat/cross-account-support` | 上游不支持跨账号 `AssumeRole`（PR #2702） |
| `aws-doc` | 搜索亚马逊云科技中国区文档 | `feature/aws-doc-streamable-http` | 上游没有 streamable-HTTP 传输（PR #2247） |

两个镜像都从 `awslabs/mcp` 的 fork
[mengchencloud/mcp](https://github.com/mengchencloud/mcp) 构建。`aws-doc` 必须用
fork：AgentCore Runtime 只能托管 streamable-HTTP 的 MCP server，而上游版本只支持
stdio。两个 PR 合并进上游后，可以改回从 `awslabs/mcp` 构建（见
`scripts/build-and-push.sh` 文件头）。

成本采集、脚本执行、工单这类内部或针对特定账号的 server 不在本项目里。

### 前置条件

- 一个亚马逊云科技中国区账号
- Terraform 1.5 及以上，AWS provider 6.60 及以上（需要 `aws_bedrockagentcore_*`
  资源）
- Python 3.9 及以上，装好 `boto3`（验证脚本和 Linux 脚本要用）
- Linux 脚本另需 bash 4 及以上、AWS CLI v2、`curl`
- 只有在本机构建镜像时才需要 Docker 和 buildx

AgentCore Runtime 只接受 ARM64 镜像。x86_64 镜像能通过 API 创建，但容器起不来。

### 快速开始

每个脚本都有 Windows 版（`.ps1`）和 Linux 版（`.sh`），行为一致。镜像在目标区域的
ARM64 CodeBuild 上构建，本机不需要 Docker。

#### 1. 创建 ECR 仓库、IAM 角色和构建项目

Windows（PowerShell）：

```powershell
cd terraform
copy terraform.tfvars.example terraform.tfvars
terraform init
terraform apply "-target=aws_ecr_repository.mcp" "-target=aws_ecr_lifecycle_policy.mcp" "-target=aws_codebuild_project.builder" "-target=aws_iam_role_policy.codebuild"
```

PowerShell 会拆开没加引号的 `-target=...`，所以每个参数都加了引号。

Linux：

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
terraform init
terraform apply -target=aws_ecr_repository.mcp -target=aws_ecr_lifecycle_policy.mcp \
  -target=aws_codebuild_project.builder -target=aws_iam_role_policy.codebuild
```

#### 2. 构建并推送 ARM64 镜像

```powershell
cd ..
.\scripts\build.ps1                    # 两个服务
.\scripts\build.ps1 -Service aws-doc   # 只构建一个
```

```bash
cd ..
./scripts/build.sh                     # 两个服务
./scripts/build.sh aws-doc             # 只构建一个
```

推送前，构建会检查 `docker image inspect --format '{{.Architecture}}'` 的结果是
`arm64`。成功后脚本把镜像 URI 写进 `terraform.tfvars`。

想在本机用 Docker 构建，可以用 `scripts/build-and-push.sh`（需要
`docker buildx`）。

#### 3. 创建 Runtime

```bash
cd terraform
terraform apply
```

每个 Runtime 创建大约需要 4 分钟。

#### 4. 只允许自己的来源 IP

```powershell
cd ..
.\scripts\update-ip-policy.ps1          # 自动检测本机公网 IP
.\scripts\update-ip-policy.ps1 -Show    # 查看已挂的策略
.\scripts\update-ip-policy.ps1 -Remove  # 取消限制
```

```bash
cd ..
./scripts/update-ip-policy.sh            # 自动检测本机公网 IP
./scripts/update-ip-policy.sh --show
./scripts/update-ip-policy.sh --remove
./scripts/update-ip-policy.sh --dry-run  # 只打印策略，不应用
```

脚本直接调用 AgentCore API，IP 不会写进 `terraform.tfvars`，也不会进 tfstate。
`allowed_source_cidrs` 保持不设，Terraform 就不会报漂移。

如果有 AgentCore Gateway 调用这些 Runtime，它的请求不是从你的 IP 发出的。用
`-ExemptPrincipalArns <role-arn>`（Windows）或 `--exempt <role-arn>`（Linux）放行
Gateway 的角色，其他调用方仍然受 IP 限制。

#### 5. 验证

```bash
python scripts/verify_runtime.py --from-terraform --service aws-api
python scripts/verify_runtime.py --from-terraform --service aws-doc
```

只有 server 返回的工具列表不为空时，脚本才以 0 退出。

### 权限模型

权限分两层，彼此独立。

```
        ┌─ 第一层：入站 ─────────────┐   ┌─ 第二层：出站 ───────────────┐
client ─┤ 调用方自己的 IAM 身份      ├──>┤ Runtime 执行角色             ├──> AWS API
        │ bedrock-agentcore:         │   │ ReadOnlyAccess               │
        │   InvokeAgentRuntime       │   │ sts:AssumeRole -> 目标账号   │
        └────────────────────────────┘   └──────────────────────────────┘
          谁可以调用                        server 能做什么
```

**第一层：谁可以调用 Runtime。** 这一层取代了 Bearer Token。Terraform 已经建好
对应的 policy，挂到运行 MCP 客户端的身份上即可：

```bash
terraform output -raw client_attach_command
# aws iam attach-role-policy --role-name <your-client-role> \
#   --policy-arn arn:aws-cn:iam::<acct>:policy/agentcore-mcp-hub-client-invoke ...
```

这个 policy 只授予这几个 Runtime 上的 `bedrock-agentcore:InvokeAgentRuntime`。
它同时列出 `<runtime-arn>` 和 `<runtime-arn>/*`，因为 AWS 会分别对 Runtime 和它的
endpoint 做授权检查。只授权 Runtime ARN 的话，调用会返回 `AccessDenied`。

**第二层：`aws-api` 在 AWS 里能做什么。** 这些权限来自 Runtime 执行角色，和调用方
无关，用法与 ECS Task Role 相同：本账号用 `ReadOnlyAccess`，跨账号用
`sts:AssumeRole`。角色由 Terraform 创建并挂载。

调用方的身份不会传到下游的 AWS API 调用。所有能调用 Runtime 的人拿到的 AWS 权限都
一样。SigV4 决定的是能不能调用 server，而不是 server 能做什么。原来的 ALB 方案也是
这样（一个共享 Token、一个共享 Task Role），两种方案都做不到按用户授权。

#### 把调用方身份传进 Runtime

可以通过 HTTP header 传身份，有两种做法，区别在于 server 能不能信任这个值。

Runtime 只转发 `terraform.tfvars` 里 `request_header_allowlist` 列出的 header，
MCP server 从请求上下文读取。平台最多允许 20 个 header，每个不超过 4 KB。

| | 可验证的身份 | 不可验证的提示 |
|---|---|---|
| 入站认证 | `CUSTOM_JWT` | `AWS_IAM`（SigV4）或 `CUSTOM_JWT` |
| Header | `Authorization`（JWT 本身） | `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` |
| 由谁设置 | IdP，带签名 | 客户端，无签名 |
| server 能否信任 | 能，验证签名后读取 claim | 不能，任何调用方都能填任意值 |
| 中国区限制 | IdP 不能是 Cognito，且必须公网可解析 | 无 |

```hcl
# Verified: forward the JWT so the server can read user claims.
# Only works together with jwt_discovery_url.
request_header_allowlist = ["Authorization"]

# Unverified: pass a user id as a hint. Fine for logging and per-user
# sessions among trusted internal clients. Not an access control.
request_header_allowlist = ["X-Amzn-Bedrock-AgentCore-Runtime-Custom-UserId"]
```

两条硬性限制：

- SigV4 的调用方 ARN 不会被转发。`x-amz-`、`x-amzn-` 开头的 header 保留给请求
  签名，白名单会拒绝，唯一例外是 `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*`。
  所以在 SigV4 下，server 无法验证是谁调用的。审计不受影响，CloudTrail 仍然记录
  真实的 principal。
- 转发 `Authorization` 必须用 `CUSTOM_JWT`，纯 SigV4 的 Runtime 会拒绝。可验证的
  身份传递和 SigV4 只能二选一。

内部平台、客户端可信的情况下，SigV4 加一个不可验证的 user-id header，一般就够用来
记日志和按用户区分会话。如果有安全决策依赖调用方身份，就要用 `CUSTOM_JWT`。

#### 给不同调用方不同的 AWS 权限

按工作量从小到大：

1. **按权限级别拆 Runtime。** 同一个镜像部署两份，挂不同的执行角色，每个客户端只
   授权它需要的那个。Runtime 空闲时不收费，所以这是最省的做法。
2. **在工具调用里传目标角色。** fork 版 `aws-api` 支持 `role_arn` 参数。把执行角色
   的 `sts:AssumeRole` 限定在你批准的角色范围内。
3. **改用 `CUSTOM_JWT`，通过 claim 传身份。** server 能拿到调用方身份，自己做按用户
   的判断。工作量最大，而且中国区的 IdP 不能用 Cognito。

### 客户端凭证

不需要 AKSK。代理使用标准的 boto3 凭证链，AWS CLI 能用的凭证这里都能用。按推荐
顺序：

| 方式 | 配置 | 说明 |
|---|---|---|
| IAM Identity Center（SSO） | `aws sso login --profile <p>`，然后设 `AWS_PROFILE=<p>` | 推荐。短期凭证，自动续期，可以集中吊销。中国区可用。 |
| Assume-role profile | `~/.aws/config` 里配 `role_arn` 和 `source_profile` | 适合跨账号。STS 会话是短期的。 |
| EC2 或 ECS 实例角色 | 无需配置 | 客户端跑在 AWS 上时直接可用。 |
| 静态 AKSK | `~/.aws/credentials` | 能用，但磁盘上会留长期密钥，这正是改用 SigV4 想避免的。 |

MCP 配置里只写 profile 名。不要把 AKSK 粘进 `mcp.json`，这类文件经常被提交进 git。

### 客户端配置

#### 为什么需要代理

MCP 客户端要么启动本地进程、通过 stdio 走 JSON-RPC，要么带固定 header 发 HTTPS
请求。AgentCore Runtime 用 SigV4，签名要根据每个请求的 body 哈希和时间戳计算，没法
写成固定 header，所以需要本地进程来签名。

这是 MCP 本身的情况，不只是 AgentCore：MCP 规范定义的认证方式是 OAuth，没有覆盖
SigV4。AWS 为此发布了官方代理，本项目直接用它。

```
client --stdio--> mcp-proxy-for-aws --SigV4 HTTPS--> AgentCore Runtime --> :8000/mcp
```

所有需要每次请求动态凭证的远程 MCP server 都是这种接法，`mcp-remote` 是 OAuth 场景
下的同类工具。只有使用静态 Token 的 server 才能直接配成 `url` 加 `headers`。

#### 生成配置

脚本从 terraform output 读取 ARN，打印可以直接粘贴的配置，不用手抄 ARN。

```powershell
.\scripts\print-mcp-config.ps1                  # Kiro / Claude Desktop / Cline
.\scripts\print-mcp-config.ps1 -Client vscode   # VS Code 里的 GitHub Copilot
.\scripts\print-mcp-config.ps1 -Fallback        # 改用自带的代理
```

```bash
./scripts/print-mcp-config.sh
./scripts/print-mcp-config.sh --client vscode
./scripts/print-mcp-config.sh --fallback
```

把输出的条目合并进客户端配置，然后重启客户端。

#### 输出示例

```json
{
  "mcpServers": {
    "aws-doc-agentcore": {
      "command": "uvx",
      "args": [
        "mcp-proxy-for-aws-cli@latest",
        "<invoke endpoint from terraform output>",
        "--service", "bedrock-agentcore",
        "--region", "cn-northwest-1"
      ],
      "env": {
        "AWS_PROFILE": "default",
        "UV_DEFAULT_INDEX": "https://pypi.tuna.tsinghua.edu.cn/simple"
      },
      "autoApprove": ["read_documentation", "get_available_services"],
      "timeout": 180000
    }
  }
}
```

配置里只有 profile 名，没有凭证。代理每次请求都重新从磁盘读凭证，所以
`aws sso login` 之后不用重启客户端就能用。

GitHub Copilot 的顶层 key 是 `servers`（不是 `mcpServers`），每个条目还要写
`"type": "stdio"`，VS Code 不会自己推断。脚本的 `vscode` 选项会处理这两点。在命令
面板里用 **MCP: Open Workspace Folder MCP Configuration** 打开配置文件，然后在
Copilot 的 Agent 模式下使用，Ask 模式不会调用 MCP 工具。

#### 两个要注意的参数

`aws-api` 不要加 `--read-only`。它会去掉所有没有标注 `readOnlyHint=true` 的工具，
其中就包括这个 server 的主要工具 `call_aws`。在已部署的 Runtime 上实测，工具数从 4
个变成 2 个，`call_aws` 和 `clear_assumed_role_cache` 都没了。

只读限制应该放在 server 端，用 `aws_api_read_operations_only`（默认 `true`）在
Runtime 上设置 `READ_OPERATIONS_ONLY`。这样 `call_aws` 还在，但会拒绝修改资源的
命令。主要的控制仍然是 IAM，执行角色本来就只挂了 `ReadOnlyAccess`。

多账号场景下，设置 `AWS_MCP_PROXY_PROFILES="prod dev staging"`，agent 就能在每次
调用时传 `aws_profile`，不用重启就切换账号。

#### 备用代理

`scripts/mcp_stdio_proxy.py` 用大约 150 行代码做同样的事，只依赖 boto3。没有 `uvx`
时可以用它，也可以用来判断问题是不是出在官方代理上。它会把 stdio 强制设成 UTF-8 并
去掉 BOM，官方代理不做这一步。遇到
`Invalid JSON: expected value at line 1 column 1` 时可以换它试试。

两个代理都只把日志写到 stderr。日志会出现在客户端的 MCP 日志里，不影响 stdout 上的
JSON-RPC 数据。

### 入站授权

默认用 IAM SigV4，适合内部平台：直接用现有的 IAM 或 SSO 身份，不用分发长期密钥，
CloudTrail 能记录每次调用的 principal。

要改用 OIDC JWT，在 `terraform.tfvars` 里设置 `jwt_discovery_url`。中国区的限制：

- Amazon Cognito 用户池不能作为入站授权方。
- 不支持私有 IdP，discovery URL 必须公网可解析。

### AgentCore 在中国区的可用范围

`cn-north-1` 和 `cn-northwest-1` 都可用：Runtime、Gateway、Identity、Code
Interpreter、Browser、Observability。

暂未上线：Memory、Policy、Harness、Evaluations、Optimizations、Knowledge
Bases、Registry、Payments。

其中只有 Memory 的缺失会影响 agent 的设计。本项目的两个 server 都是无状态的，不受
影响；多轮对话的 agent 则需要自己做记忆层。详见
[`docs/alb-ecs-vs-agentcore.md`](docs/alb-ecs-vs-agentcore.md) 第 6 节。

可用范围会变化。依赖某项功能"还没上线"之前，先在账号里实测：

```bash
aws bedrock-agentcore-control list-agent-runtimes --region cn-northwest-1 --no-cli-pager
```

### 会话限制

| 限制 | 值 | 变量 |
|---|---|---|
| 空闲超时 | 15 分钟 | `idle_session_timeout_seconds` |
| 最长存活时间 | 8 小时 | `max_session_lifetime_seconds` |

中国区只有 MicroVM 这一种容量类型。Instances 类型（会话最长 14 天，可以用 EC2
承诺抵扣）没有上线，所以 8 小时是硬上限，会话的文件系统也始终是临时的。

### 目录结构

```
terraform/
  main.tf                 ECR、IAM 角色、客户端调用 policy、Runtime
  build.tf                ARM64 CodeBuild 构建项目
scripts/
  build.ps1 / .sh         触发 CodeBuild，等待完成，把镜像 URI 写进 tfvars
  build-and-push.sh       本机用 Docker buildx 构建
  update-ip-policy.ps1 / .sh  来源 IP 白名单，在 Terraform 之外应用
  print-mcp-config.ps1 / .sh  根据 terraform output 生成客户端配置
  mcp_stdio_proxy.py      备用 SigV4 代理
  verify_runtime.py       一次性检查：initialize + tools/list
docs/
  alb-ecs-vs-agentcore.md 与 ALB + ECS 方案的差异
  access-control.md       客户端部署与访问控制
```

如果客户端装不了代理，可以把 Runtime 改成 `CUSTOM_JWT`。客户端用 URL 加
`Authorization: Bearer` header 直接连接，不用安装任何东西，也不需要 AWS 凭证。详见
[`docs/access-control.md`](docs/access-control.md)。

### 清理

```bash
cd terraform
terraform destroy
```

### 许可证

Apache-2.0
