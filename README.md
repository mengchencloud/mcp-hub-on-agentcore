# agentcore-mcp-hub-awscn

Host AWS MCP servers on **Amazon Bedrock AgentCore Runtime** in the AWS China
regions. No ALB, no VPC, no bearer tokens, no always-on tasks.

在 **Amazon Bedrock AgentCore Runtime** 上托管 AWS MCP Server（中国区）。
不需要 ALB、不需要自建 VPC、不需要 Bearer Token、不需要常驻任务。

> **Demo / reference project.** This is the AgentCore counterpart to the
> ALB + ECS Fargate deployment pattern
> ([mcp-hub-on-ecs](https://github.com/mengchencloud/mcp-hub-on-ecs)).
> It ships the two general-purpose servers only: `aws-api` and `aws-doc`.
>
> **演示 / 参考项目。** 这是 ALB + ECS Fargate 方案
> （[mcp-hub-on-ecs](https://github.com/mengchencloud/mcp-hub-on-ecs)）的
> AgentCore 对照版本，只包含两个通用 server：`aws-api` 和 `aws-doc`。

---

## Why / 为什么

A self-managed MCP platform on ALB + ECS makes you own TLS termination, path
routing, token issuance and rotation, a VPC with NAT, security-group allowlists,
and 24/7 Fargate billing. AgentCore Runtime removes all of it and adds
per-session microVM isolation. The trade-offs are real and documented in
[`docs/alb-ecs-vs-agentcore.md`](docs/alb-ecs-vs-agentcore.md).

ALB + ECS 自建方案要求你自己负责 TLS 终结、路径路由、Token 发放与轮转、
带 NAT 的 VPC、安全组白名单，以及 7×24 的 Fargate 计费。AgentCore Runtime
把这些全部拿掉，并换来会话级 microVM 硬隔离。代价同样真实，逐项记录在
[`docs/alb-ecs-vs-agentcore.md`](docs/alb-ecs-vs-agentcore.md)。

| | ALB + ECS | AgentCore |
|---|---|---|
| Resources per service / 每服务资源数 | ~8 | 1 |
| Shared infra / 共享基础设施 | VPC · NAT · ALB · ACM · DNS · SG | — |
| Billing / 计费 | 24/7 task-seconds | active CPU + memory |
| Client auth / 客户端认证 | long-lived bearer token | IAM SigV4 |
| Isolation / 隔离 | shared process | microVM per session |

---

## Services / 服务

| Service | Tools | Source branch | Why not upstream |
|---|---|---|---|
| `aws-api` | AWS CLI execution | `feat/cross-account-support` | upstream has no cross-account `AssumeRole` (PR #2702) |
| `aws-doc` | AWS China documentation search | `feature/aws-doc-streamable-http` | upstream has **no streamable-HTTP transport at all** (PR #2247) |

Both build from a fork of `awslabs/mcp`. The `aws-doc` case is blocking rather
than cosmetic: AgentCore Runtime can only host streamable-HTTP MCP servers, so
the stdio-only upstream version cannot be deployed here at all. Switch to
upstream once both PRs merge — see the header of `scripts/build-and-push.sh`.

两者都从 `awslabs/mcp` 的 fork 构建。`aws-doc` 这一项是硬阻塞而非可选优化：
AgentCore Runtime 只能托管 streamable-HTTP 的 MCP server，上游只有 stdio 的
版本根本部署不上去。两个 PR 合并后可切回上游，见 `scripts/build-and-push.sh`
文件头。

Internal / customer-specific servers (cost, script runner, ticketing) are
deliberately **not** here — they belong in a separate private project.

内部专用 server（成本采集、脚本执行、工单等）**刻意不放在这里**，
应另起私有项目。

---

## Prerequisites / 前置条件

- An AWS China account in `cn-north-1` or `cn-northwest-1`
- Terraform >= 1.5 (AWS provider >= 6.60 — `aws_bedrockagentcore_*` resources)
- Docker with **buildx** (ARM64 cross-build is mandatory)
- Python >= 3.9 with `boto3` (for the verification script)

> AgentCore Runtime only accepts **ARM64** images. An x86_64 image is accepted
> by the API and then fails to start.
>
> AgentCore Runtime 只接受 **ARM64** 镜像。x86_64 镜像能被 API 接受，
> 但容器起不来 —— 这是最常见的坑。

---

## Quick start / 快速开始

No local Docker required — images are built on ARM64 CodeBuild compute in the
target region, so the architecture is correct by construction.

不需要本地 Docker —— 镜像在目标区域的 ARM64 CodeBuild 上构建，架构天然正确。

### 1. Create ECR repositories, IAM roles and the builder

```powershell
cd terraform
cp terraform.tfvars.example terraform.tfvars
terraform init
terraform apply "-target=aws_ecr_repository.mcp" "-target=aws_ecr_lifecycle_policy.mcp" "-target=aws_codebuild_project.builder" "-target=aws_iam_role_policy.codebuild"
```

> PowerShell splits bare `-target=...`, so quote each one.
> PowerShell 会拆开未加引号的 `-target=...`，每个都要加引号。

### 2. Build and push ARM64 images / 构建并推送 ARM64 镜像

```powershell
cd ..
.\scripts\build.ps1                    # both services / 两个服务
.\scripts\build.ps1 -Service aws-doc   # just one / 只构建一个
```

The build verifies `docker image inspect --format '{{.Architecture}}'` is
`arm64` before pushing, then writes the image URIs into `terraform.tfvars`.

构建会在推送前校验架构确实是 `arm64`，然后把镜像 URI 写回 `terraform.tfvars`。

> Have local Docker and prefer to build on your machine? `scripts/build-and-push.sh`
> does the same thing with `docker buildx`.
> 本机有 Docker 想本地构建？`scripts/build-and-push.sh` 用 `buildx` 做同样的事。

### 3. Create the runtimes / 创建 Runtime

```powershell
cd terraform
terraform apply
```

Runtime creation takes about 4 minutes each.
每个 Runtime 创建约 4 分钟。

### 4. Restrict by source IP / 限制来源 IP

```powershell
cd ..
.\scripts\update-ip-policy.ps1          # auto-detect this machine's public IP
.\scripts\update-ip-policy.ps1 -Show    # inspect what is attached
.\scripts\update-ip-policy.ps1 -Remove  # lift the restriction
```

Applied **out-of-band on purpose**: no IP is ever written into
`terraform.tfvars` or tfstate. Keep `allowed_source_cidrs` unset so Terraform
reports no drift.

**刻意走带外应用**：IP 不会写进 `terraform.tfvars`，也不进 tfstate。
`allowed_source_cidrs` 保持不设置，Terraform 就不会报漂移。

### 5. Verify / 验证

```powershell
python scripts/verify_runtime.py --from-terraform --service aws-api
python scripts/verify_runtime.py --from-terraform --service aws-doc
```

Exits 0 only when the server returns a non-empty tool list.
仅当 server 返回非空工具列表时退出码才为 0。

---

## Permission model / 权限模型

Two **independent** layers. Conflating them is the most common source of
confusion when moving off bearer tokens.

两层**彼此独立**。从 Bearer Token 迁过来时，最容易搞混的就是这两层。

```
        ┌─ layer 1: inbound ─────────┐   ┌─ layer 2: outbound ──────────┐
client ─┤ caller's own IAM identity  ├──>┤ runtime execution role       ├──> AWS APIs
        │ bedrock-agentcore:         │   │ ReadOnlyAccess               │
        │   InvokeAgentRuntime       │   │ sts:AssumeRole -> target acct│
        └────────────────────────────┘   └──────────────────────────────┘
          decides WHO MAY CALL             decides WHAT THE SERVER CAN DO
          谁可以调用                        server 能做什么
```

**Layer 1 — the client's permission to call.** This is what replaces the bearer
token. Terraform creates a ready-made policy; attach it to whoever runs the
client:

**第一层 —— 客户端的调用权限。** 这是 Bearer Token 的替代品。Terraform 已
生成好对应 policy，挂到运行客户端的身份上即可：

```bash
terraform output -raw client_attach_command
# aws iam attach-role-policy --role-name <your-client-role> \
#   --policy-arn arn:aws-cn:iam::<acct>:policy/agentcore-mcp-hub-client-invoke ...
```

The policy grants `bedrock-agentcore:InvokeAgentRuntime`, scoped to these
runtimes only. Note it lists **both** `<runtime-arn>` and `<runtime-arn>/*`:
authorization is hierarchical and AWS evaluates the action against the runtime
**and** the endpoint resource. Granting only the bare runtime ARN yields
`AccessDenied`.

该 policy 只授予这几个 Runtime 上的 `bedrock-agentcore:InvokeAgentRuntime`。
注意它同时列出 `<runtime-arn>` 和 `<runtime-arn>/*` —— 授权是分层的，AWS 会
对 runtime **和** endpoint 两个资源分别校验。只授裸 runtime ARN 会拿到
`AccessDenied`。

**Layer 2 — where `aws-api` gets its AWS permissions.** From the runtime
execution role, **not** from the caller. Exactly like the ECS task role before
it: `ReadOnlyAccess` for same-account reads, plus `sts:AssumeRole` into target
accounts. Terraform creates and attaches this automatically.

**第二层 —— `aws-api` 的 AWS 权限从哪来。** 来自 Runtime 执行角色，**不是**
来自调用方。和之前的 ECS Task Role 完全一致：同账号读用 `ReadOnlyAccess`，
跨账号用 `sts:AssumeRole`。Terraform 自动创建并挂载。

> **The caller's identity does NOT flow through to the AWS API calls.**
> Every client that can invoke the runtime gets the same effective AWS
> permissions. SigV4 gates *whether* you may call, not *what the server may do*.
> This matches the old ALB behaviour (one shared token, one shared task role),
> so it is not a regression — but it is not per-user authorization either.
>
> **调用方身份不会透传到下游 AWS API 调用。** 任何能调用该 Runtime 的客户端，
> 拿到的实际 AWS 权限都相同。SigV4 管的是*能不能调用*，不是*server 能做什么*。
> 这和原来 ALB 的行为一致（一个共享 Token + 一个共享 Task Role），所以不是
> 退步，但也确实不是按用户区分的授权。

### Can the caller's identity be propagated into the runtime?
### 调用方身份能透传进 Runtime 吗？

Yes, but only via HTTP headers, and the two available paths differ in whether
the value can be **trusted**. This matters more than the mechanism.

可以，但只能通过 HTTP header，而两条路的区别在于这个值**能不能被信任**。
这比机制本身更重要。

Headers are forwarded only if allowlisted on the runtime
(`request_header_allowlist` in `terraform.tfvars`). The MCP server then reads
them from its request context. Platform limits: 20 headers, 4 KB each.

只有在 Runtime 上加入白名单（`terraform.tfvars` 的 `request_header_allowlist`）
的 header 才会被转发，MCP server 从请求上下文读取。平台上限：20 个 header，
每个 4 KB。

| | Verified identity / 可验证身份 | Context hint / 上下文提示 |
|---|---|---|
| Inbound auth | `CUSTOM_JWT` | `AWS_IAM` (SigV4) or `CUSTOM_JWT` |
| Header | `Authorization` (the JWT itself) | `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*` |
| Who sets the value | the IdP, signed | the client, unsigned |
| Server can trust it? | **Yes** — validate the signature and read claims | **No** — any caller can put any value there |
| China-region catch | IdP cannot be Cognito, must be publicly resolvable | none |

```hcl
# Verified: forward the JWT so the server can read user claims.
# Only works alongside jwt_discovery_url.
request_header_allowlist = ["Authorization"]

# Unverified: pass a user id as a hint. Fine for logging and session
# scoping among trusted internal clients; NOT an authorization control.
request_header_allowlist = ["X-Amzn-Bedrock-AgentCore-Runtime-Custom-UserId"]
```

Two hard constraints worth knowing:

两个硬约束：

- **The SigV4 caller ARN is never forwarded.** Headers beginning `x-amz-` /
  `x-amzn-` are reserved for request signing and rejected by the allowlist
  (the only exception is `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*`). So under
  SigV4 there is no way for the server to learn *verifiably* who called it.
  CloudTrail still records the real principal, so you keep an audit trail —
  just not an in-band one the server can act on.
  **SigV4 的调用方 ARN 不会被转发。** `x-amz-` / `x-amzn-` 前缀的 header 被
  保留给请求签名，白名单直接拒绝（唯一例外是
  `X-Amzn-Bedrock-AgentCore-Runtime-Custom-*`）。所以 SigV4 下 server 无法
  *可验证地*知道是谁调的。审计仍在 —— CloudTrail 记录真实 principal ——
  只是 server 自己拿不到、没法据此做判断。
- **`Authorization` requires `CUSTOM_JWT`.** The platform rejects it on a
  SigV4-only runtime. So verified identity propagation and SigV4 are mutually
  exclusive: pick one.
  **转发 `Authorization` 必须配 `CUSTOM_JWT`。** 纯 SigV4 的 Runtime 上平台
  会拒绝。所以"可验证的身份透传"和 SigV4 二者只能选一个。

Practical read: for an internal platform with trusted clients, SigV4 plus an
unverified user-id header covers logging and per-user session scoping, which is
usually all that is wanted. If a *security decision* depends on who the caller
is, you need `CUSTOM_JWT`.

实际取舍：内部平台、客户端可信的话，SigV4 + 不可验证的 user-id header 足够
支撑日志和按用户分会话，通常需求就到这里。但如果有**安全决策**依赖调用方
身份，就必须上 `CUSTOM_JWT`。

### Differentiated AWS permissions per caller
### 按调用方区分 AWS 权限

Three options, in increasing effort:

三个选项，成本递增：

1. **One runtime per permission tier.** Deploy the same image twice with
   different execution roles, and grant each client only the tier it needs.
   Cheapest, since a runtime costs nothing while idle.
   **按权限档位拆 Runtime** —— 同一镜像部署两份、挂不同执行角色，按需授权。
   最省，因为 Runtime 空闲不计费。
2. **Pass the target role in the tool call.** The `aws-api` fork already accepts
   a `role_arn` argument; keep the execution role's `sts:AssumeRole` narrow so
   only approved roles are reachable.
   **在工具调用里传目标角色** —— fork 版 `aws-api` 已支持 `role_arn` 参数，
   把执行角色的 `sts:AssumeRole` 范围收紧即可。
3. **Switch to `CUSTOM_JWT` and carry claims.** The caller's identity then
   reaches the server, which can enforce per-user logic itself. Most work, and
   in the China regions the IdP cannot be Cognito.
   **改用 `CUSTOM_JWT` 并传递 claim** —— 调用方身份能到 server 内部，由
   server 自己做按用户的判断。工作量最大，且中国区 IdP 不能用 Cognito。

---

## Client credentials / 客户端凭证

**No access keys required.** The proxy uses the standard boto3 credential
chain, so whatever already authenticates your AWS CLI works. In preference
order:

**不需要 AKSK。** 代理走标准 boto3 凭证链，你的 AWS CLI 能用的东西它就能用。
按推荐顺序：

| Method / 方式 | Config / 配置 | Notes |
|---|---|---|
| IAM Identity Center (SSO) | `aws sso login --profile <p>` then `AWS_PROFILE=<p>` | **Best.** Short-lived credentials, auto-refreshed, central revocation. IAM Identity Center is available in the China regions. 最佳：短期凭证、自动续期、集中吊销。 |
| Assume-role profile | `~/.aws/config` with `role_arn` + `source_profile` | Good for cross-account. STS session is short-lived. |
| EC2 / ECS instance role | nothing | Zero config when the client runs on AWS. |
| Static access keys | `~/.aws/credentials` | Works, but a long-lived secret on disk — exactly what SigV4 was meant to avoid. 能用，但盘上留了长期密钥，与改用 SigV4 的初衷相悖。 |

Put the **profile name**, not credentials, in the MCP config. Never paste an
access key into `mcp.json` — these files routinely get committed.

MCP 配置里只放 **profile 名**，不要放凭证。永远不要把 AKSK 粘进 `mcp.json` ——
这类文件经常被误提交。

---

## Client configuration / 客户端配置

### Why a proxy is required / 为什么必须有代理

MCP clients can do two things: spawn a local process and talk JSON-RPC over
stdio, or open HTTPS with **static** headers. AgentCore Runtime authenticates
with SigV4, and a SigV4 signature is derived per request from the body hash and
a timestamp — it cannot be a fixed header. So something local has to sign.

MCP 客户端只会两件事：启动本地进程走 stdio，或者带**固定** header 发 HTTPS。
而 AgentCore Runtime 用 SigV4，签名是每个请求根据 body 哈希和时间戳算出来的，
不可能写成固定 header。所以必须有个本地进程来签名。

This is not an AgentCore quirk — it is a structural gap in MCP: the spec defines
OAuth as the auth mechanism, and SigV4 is not part of it. AWS ships an official
proxy for exactly this, and this project uses it.

这不是 AgentCore 的特殊限制，而是 MCP 生态的结构性缺口：规范只定义了 OAuth，
SigV4 不在其中。AWS 为此出了官方代理，本项目直接用它。

```
client --stdio--> mcp-proxy-for-aws --SigV4 HTTPS--> AgentCore Runtime --> :8000/mcp
```

> The same pattern applies to any remote MCP server needing per-request
> credentials. `mcp-remote` is its OAuth equivalent. Only static-token servers
> can be configured as plain `url` + `headers`.
>
> 任何需要"每请求动态凭证"的远程 MCP 都是这个模式。`mcp-remote` 是 OAuth 版的
> 等价物。只有静态 Token 的 server 才能直接用 `url` + `headers`。

### Generate the config / 生成配置

Do not hand-copy ARNs. This reads them from terraform output and prints a
ready-to-paste block:

不要手抄 ARN。这个脚本从 terraform output 读取并打印可直接粘贴的配置：

```powershell
.\scripts\print-mcp-config.ps1                  # Kiro / Claude Desktop / Cline
.\scripts\print-mcp-config.ps1 -Client vscode   # GitHub Copilot in VS Code
.\scripts\print-mcp-config.ps1 -Fallback        # bundled proxy instead
```

Merge the printed entries into your client config and restart the client.
把输出合并进客户端配置，然后重启客户端。

### What it produces / 产出形态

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

**No credentials in the config** — only a profile name. The proxy re-reads
credentials from disk on every request, so `aws sso login` takes effect
immediately without restarting the client.

**配置里没有凭证** —— 只有 profile 名。代理每次请求都重新读磁盘凭证，所以
`aws sso login` 之后立刻生效，不用重启客户端。

For GitHub Copilot the top-level key is **`servers`** (not `mcpServers`) and
each entry needs an explicit `"type": "stdio"` — VS Code will not infer it.
`-Client vscode` handles both. Open the file via the Command Palette:
**MCP: Open Workspace Folder MCP Configuration**, then use Copilot
**Agent mode** — MCP tools are not offered in plain Ask mode.

Copilot 的顶层 key 是 **`servers`**（不是 `mcpServers`），且每项必须显式写
`"type": "stdio"`，VS Code 不会推断。`-Client vscode` 已处理这两点。用命令面板
**MCP: Open Workspace Folder MCP Configuration** 打开，然后用 Copilot 的
**Agent 模式** —— 普通 Ask 模式不调 MCP 工具。

### Two flags worth knowing / 两个值得知道的参数

**Do NOT use `--read-only` on `aws-api`.** It drops every tool not annotated
`readOnlyHint=true`, which removes `call_aws` — the entire point of the server.
Verified against the deployed runtime: the tool list goes from 4 tools to 2,
losing `call_aws` and `clear_assumed_role_cache`.

**`aws-api` 不要加 `--read-only`。** 它会丢掉所有没标注 `readOnlyHint=true` 的
工具，`call_aws` 首当其冲 —— 那是这个 server 的全部意义。实测：工具数从 4 掉到
2，`call_aws` 和 `clear_assumed_role_cache` 都没了。

Read-only enforcement belongs on the **server** instead, via
`aws_api_read_operations_only` (default `true`), which sets
`READ_OPERATIONS_ONLY` on the runtime. That keeps `call_aws` but refuses
mutating commands. IAM remains the primary control — the execution role already
carries `ReadOnlyAccess`.

只读限制应该放在 **server 侧**，用 `aws_api_read_operations_only`（默认 `true`）
设置 Runtime 的 `READ_OPERATIONS_ONLY`。这样 `call_aws` 保留，但拒绝改动类命令。
IAM 仍是主控 —— 执行角色本来就挂了 `ReadOnlyAccess`。

**Multi-account:** `AWS_MCP_PROXY_PROFILES="prod dev staging"` lets the agent
pass `aws_profile` per call and switch accounts without a restart.

**多账号：** `AWS_MCP_PROXY_PROFILES="prod dev staging"` 可以让 agent 按调用传
`aws_profile`，不重启就切账号。

### Fallback proxy / 备选代理

`scripts/mcp_stdio_proxy.py` does the same job in ~150 lines with only boto3.
Use it when `uvx` is unavailable, or to A/B a suspected proxy bug. It also
forces UTF-8 on stdio and strips a BOM, which the official proxy does not —
useful if you hit `Invalid JSON: expected value at line 1 column 1`.

`scripts/mcp_stdio_proxy.py` 用约 150 行和 boto3 做同样的事。`uvx` 不可用、或者
怀疑官方代理有问题想对照排查时用它。它还强制 stdio 为 UTF-8 并剥掉 BOM
（官方代理没做），如果你遇到 `Invalid JSON: expected value at line 1 column 1`
可以切过去试。

Both proxies write diagnostics to **stderr** only, so they appear in the
client's MCP log without corrupting the JSON-RPC stream on stdout.

两个代理都只往 **stderr** 写日志，所以能在客户端 MCP 日志里看到，同时不污染
stdout 上的 JSON-RPC 流。

---

## Inbound authorization / 入站授权

Default is **IAM SigV4** — recommended for internal platforms: existing
IAM/SSO identities are reused, no long-lived secret is distributed, and
CloudTrail attributes every call to a real principal.

默认是 **IAM SigV4** —— 内部平台推荐：复用现有 IAM/SSO 身份、不下发长期
密钥、CloudTrail 可归因到具体 principal。

To use OIDC JWT instead, set `jwt_discovery_url` in `terraform.tfvars`.

**China-region constraints / 中国区限制**

- Amazon Cognito user pools **cannot** be used as an inbound authorizer.
  Cognito 用户池**不能**用作入站授权方。
- Private IdP configurations are unavailable; the discovery URL must be
  publicly resolvable. 不支持私有 IdP，discovery URL 必须公网可解析。

---

## AgentCore in the China regions / 中国区可用范围

Available in both `cn-north-1` and `cn-northwest-1`:
**Runtime · Gateway · Identity · Code Interpreter · Browser · Observability**

Not yet available: **Memory · Policy · Harness · Evaluations · Optimizations ·
Knowledge Bases · Registry · Payments**

Memory's absence is the one that changes architecture. It does not affect this
project (both servers are stateless), but any multi-turn conversational agent
needs a hand-built memory layer. See
[`docs/alb-ecs-vs-agentcore.md`](docs/alb-ecs-vs-agentcore.md) section 6.

Memory 缺失是唯一会改变架构的一项。本项目不受影响（两个 server 都无状态），
但多轮对话 Agent 需要自建记忆层，详见差异文档第 6 节。

Feature coverage keeps expanding — re-check before trusting any "unavailable"
entry:

能力持续补齐中 —— 依赖"未上线"结论前请先实测：

```bash
aws bedrock-agentcore-control list-agent-runtimes --region cn-northwest-1 --no-cli-pager
```

---

## Session limits / 会话限制

| Phase | Limit | Variable |
|---|---|---|
| Idle timeout / 空闲回收 | 15 min | `idle_session_timeout_seconds` |
| Max lifetime / 会话上限 | 8 h | `max_session_lifetime_seconds` |

MicroVM is the only capacity provider in the China regions. The Instances
provider (14-day sessions, EC2-commitment-eligible) is **not** available, so
8 hours is a hard ceiling and the session filesystem is always ephemeral.

中国区只有 MicroVM 容量类型。Instances（14 天会话、可用 EC2 预留抵扣）
**未上线**，所以 8 小时是硬上限，会话文件系统始终是临时的。

---

## Layout / 目录结构

```
terraform/
  main.tf              ECR + IAM roles + client invoke policy + Runtimes
  build.tf             ARM64 CodeBuild builder
scripts/
  build.ps1            trigger CodeBuild -> wait -> write image URIs to tfvars
  build-and-push.sh    local alternative, needs Docker + buildx
  update-ip-policy.ps1 source-IP allowlist, applied out-of-band (no IP in git)
  print-mcp-config.ps1 generate client config from terraform output
  mcp_stdio_proxy.py   fallback SigV4 bridge (official proxy preferred)
  verify_runtime.py    one-shot check: initialize + tools/list
docs/
  alb-ecs-vs-agentcore.md    核心差异 / core differences
  access-control.md          客户端部署与访问控制 / client deployment + access control
```

> **Deploying to customers who cannot install the proxy?** Switch the runtime to
> `CUSTOM_JWT` and clients connect with a plain URL + `Authorization: Bearer` —
> no local install, no AWS credentials. See
> [`docs/access-control.md`](docs/access-control.md).
>
> **客户端装不了代理？** 把 Runtime 改成 `CUSTOM_JWT`，客户端用 URL +
> `Authorization: Bearer` 直连，不装任何东西、不需要 AWS 凭证。详见
> [`docs/access-control.md`](docs/access-control.md)。

---

## Cleanup / 清理

```bash
cd terraform && terraform destroy
```

---

## License

Apache-2.0
