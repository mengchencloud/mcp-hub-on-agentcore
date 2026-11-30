# ALB + ECS vs. AgentCore Runtime

How hosting an MCP server changes when you move it from a self-managed
ALB + ECS Fargate stack to Amazon Bedrock AgentCore Runtime, in the AWS China
regions (`cn-north-1`, `cn-northwest-1`).

Reference workload for everything below: the `aws-api` MCP server, a stateless
streamable-HTTP server that executes AWS CLI commands and can hop into other
accounts via `sts:AssumeRole`.

---

## 1. The short version

The MCP server container does **not** change. Both deployments need the same
thing from it: listen on `0.0.0.0:8000`, expose `POST /mcp`, run stateless
streamable-HTTP. What changes is everything *around* the container.

| | ALB + ECS | AgentCore Runtime |
|---|---|---|
| Resources per service | ~8 (task def, service, target group, listener rule, log group, ...) | 1 (`aws_bedrockagentcore_agent_runtime`) |
| Shared infrastructure | VPC, 2x public + 2x private subnet, NAT GW, 2x SG, ALB, ACM cert, DNS record | none |
| Billing shape | per running task-second, 24/7 | per active CPU/memory, idle memory reclaimed |
| Client credential | long-lived bearer token | IAM SigV4, or OIDC JWT |
| Isolation boundary | OS process inside a shared container | dedicated microVM per session |
| CPU architecture | x86_64 or ARM64 | **ARM64 only** |

The net effect is that a large amount of undifferentiated plumbing disappears,
and in exchange you accept a fixed 8-hour session ceiling and you have to build
your own memory layer (AgentCore Memory is not in the China regions yet).

---

## 2. Request path

**ALB + ECS**

```
client --HTTPS--> ALB :443
                   |  listener rule: path /aws-api/*
                   |  listener rule: check Authorization header == <token>
                   |  rewrite /aws-api/mcp -> /mcp
                   v
                 target group :8000
                   |
                   v
                 Fargate task (private subnet) --NAT GW--> AWS APIs
```

Five things you own here: TLS termination, path routing, path rewriting, token
validation, and the egress path.

**AgentCore Runtime**

```
client --SigV4--> POST https://bedrock-agentcore.<region>.amazonaws.com.cn
                       /runtimes/<url-encoded-arn>/invocations?qualifier=DEFAULT
                   |  (platform: validate IAM identity, place session,
                   |   inject Mcp-Session-Id if absent)
                   v
                 microVM :8000/mcp  --> AWS APIs
```

You own none of those five. The payload of `InvokeAgentRuntime` is passed
through verbatim, which is exactly why MCP's JSON-RPC messages can be proxied
without translation.

### Consequence: no more path-based multiplexing

The ALB fanned out to services by path prefix, so one hostname served every MCP
server. On AgentCore each runtime has its own ARN and therefore its own
endpoint. Two ways to get back to a single entry point:

- Keep per-runtime endpoints and let the client config list several servers.
  Simplest, and what this repo does.
- Put an **AgentCore Gateway** in front, aggregating runtimes into one virtual
  MCP server. Note the China-region caveat in section 6.

---

## 3. Authentication

| | ALB + ECS | AgentCore Runtime |
|---|---|---|
| Mechanism | ALB listener rule compares the `Authorization` header to a shared secret | IAM SigV4 (`AWS_IAM`) or OIDC JWT (`CUSTOM_JWT`) |
| Secret lifetime | long-lived, rotated by hand | SigV4: none to rotate. JWT: IdP-managed TTL |
| Per-user attribution | none - one token for everyone | caller identity on every request |
| Revocation | rotate the token, update every client | remove the IAM principal / revoke at the IdP |
| Blast radius if leaked | full access until someone notices | SigV4: no standing secret exists |

This repo defaults to SigV4. For an internal tooling platform it is strictly
better: existing IAM/SSO identities are reused, nothing long-lived is
distributed to clients, and CloudTrail attributes each call to a real principal.

### What SigV4 does and does not change

Two separate permission layers, and only the first one changed:

| Layer | ALB + ECS | AgentCore |
|---|---|---|
| 1. May the client call at all? | shared bearer token checked by an ALB rule | caller's IAM identity needs `bedrock-agentcore:InvokeAgentRuntime` |
| 2. What can the server then do? | ECS task role: `ReadOnlyAccess` + `sts:AssumeRole` | runtime execution role: **identical** |

Layer 2 is where `aws-api` gets its AWS permissions, and it comes from the
runtime's own execution role — **not** from the caller's credentials. The
caller's identity does not flow through to downstream AWS API calls, so every
client that can invoke the runtime has the same effective AWS access.

That is the same property the ALB deployment had (one shared token, one shared
task role), so migrating is not a regression. But it is worth stating plainly,
because "we switched to IAM" can easily be misread as "we now have per-user
authorization". We do not. Section 7 of the README lists the three ways to get
there if you need it.

One non-obvious implementation detail: authorization for `InvokeAgentRuntime`
is **hierarchical**. AWS evaluates the action against both the agent runtime
and the agent endpoint resource, so an identity policy scoped only to
`arn:...:runtime/<id>` is denied. The policy must also cover the endpoint
sub-resource — this repo grants `<runtime-arn>` plus `<runtime-arn>/*`.

Authorization also moves *out of the container*. The ECS deployment set
`AUTH_TYPE=no-auth` and relied on the ALB; on AgentCore the same setting now
relies on the platform's Identity layer instead. Same value, different enforcer.

**China-region constraints**

- Amazon Cognito user pools cannot be used as an inbound authorizer. Use
  another OIDC-compliant IdP, or stay on SigV4.
- Private IdP configurations are unavailable, so a JWT `discovery_url` has to
  be publicly resolvable.

---

## 4. Compute, sessions and isolation

This is the most consequential difference and the easiest to overlook.

**ALB + ECS.** One long-lived container serves every caller. Requests from
different users share a process, a filesystem, and a memory space. The task
runs 24/7 and is billed 24/7 whether or not anyone calls it. Scaling means
raising `desired_count` and waiting for a task to start.

**AgentCore Runtime.** Each `runtimeSessionId` gets a dedicated microVM with its
own kernel, CPU, memory and filesystem. When the session ends the microVM is
destroyed and its memory sanitized. Billing follows active CPU and memory, and
idle memory is reclaimed.

Session lifecycle, and the numbers that constrain your design:

| Phase | Limit | Tunable via |
|---|---|---|
| Idle timeout | 15 min of inactivity | `lifecycle_configuration.idle_runtime_session_timeout` |
| Max lifetime | 8 h | `lifecycle_configuration.max_lifetime` |

Three design rules follow:

1. **State is ephemeral.** The filesystem resets on every new session, and the
   China regions do not offer the S3 Files bring-your-own-filesystem option.
   Anything that must outlive a session has to be checkpointed to S3 explicitly.
2. **Nothing may run longer than 8 hours.** The Instances capacity provider,
   which allows 14-day sessions, is not available in the China regions - MicroVM
   is the only choice. Long jobs must be resumable across invocations.
3. **Existing EC2 commitments do not apply.** Because Instances are unavailable,
   Reserved Instances and Savings Plans cannot offset AgentCore compute.

On the other hand, per-session hardware isolation is a genuine upgrade for this
particular workload: `aws-api` assumes roles into customer accounts, and a
shared process was the weakest part of the old design.

---

## 5. IAM

Barely changes, which is the point.

| | ALB + ECS | AgentCore Runtime |
|---|---|---|
| Identity | ECS task role | runtime execution role |
| Trust principal | `ecs-tasks.amazonaws.com` | `bedrock-agentcore.amazonaws.com` |
| Same-account reads | `ReadOnlyAccess` | `ReadOnlyAccess` |
| Cross-account | `sts:AssumeRole` -> target role | identical |
| Image pull | execution role pulls from ECR | execution role pulls from ECR |

The cross-account pattern carries over untouched, so `cfn/mcp-cross-account-role.yaml`
from the ECS project still works - only the trusted principal ARN changes.

Two additions on the AgentCore side:

- `bedrock-agentcore:GetWorkloadAccessToken`, so the runtime can mint workload
  identity tokens.
- `aws:SourceAccount` / `aws:SourceArn` conditions on the trust policy. Worth
  adding: without them any AgentCore runtime in any account could in principle
  assume the role.

---

## 6. What you give up

Honest accounting of the things the ECS stack did that AgentCore in China does
not, or does differently.

**AgentCore Memory is not available.** The biggest one. For `aws-api` and
`aws-doc` it is irrelevant - both are stateless request/response tools. It
becomes the dominant cost for any multi-turn conversational agent, which then
needs a hand-built memory layer (DynamoDB for structured summaries, OpenSearch
or pgvector for semantic recall). Design it behind an interface so the
implementation can be swapped when Memory lands.

**Gateway has gaps.** If you consolidate behind a Gateway: there is no semantic
tool search, so the model sees the full tool list and selection accuracy degrades
as it grows - split Gateways by business domain and keep each under roughly
20-30 tools. Inference targets, gateway rules, ConfigBundle A/B testing, the
console connector catalog (Slack/Jira/Salesforce/Microsoft) and WAF integration
are also unavailable. The "no authorization" inbound mode is removed, so even a
dev Gateway must use `CUSTOM_JWT` or `AWS_IAM`.

**No WAF in front of the runtime.** The ALB could sit behind AWS WAF. Perimeter
control now rests on IAM/JWT plus, if you need network-level scoping,
`network_mode = "VPC"`.

**No SG IP allowlist.** This cuts both ways. The ECS stack restricted the ALB to
specific CIDRs, which was real defence but also the single biggest source of
per-run Terraform drift and CI conflicts. SigV4 replaces "where you are calling
from" with "who you are", which is the better control for a tooling platform.

**ARM64 only.** Any x86-only dependency in the image has to be dealt with before
migrating.

---

## 7. Migration checklist for one service

What it actually took to move `aws-api`, in order:

1. **Confirm the MCP contract.** `0.0.0.0`, port `8000`, `POST /mcp`,
   `stateless_http=true`. The ECS env vars already satisfied all four, so no
   application change was needed.
2. **Rebuild as ARM64.** `docker buildx build --platform linux/arm64`. Verify
   with `docker image inspect --format '{{.Architecture}}'` before pushing -
   the API accepts an x86 image and then fails to start, which is a confusing
   way to find out.
3. **Port the IAM role.** Swap the trust principal, keep the permissions, add
   `GetWorkloadAccessToken` and the source-account conditions.
4. **Create the runtime.** One resource. Carry the env map over verbatim;
   `protocol_configuration.server_protocol = "MCP"`.
5. **Switch the client to SigV4** and drop the bearer token from its config.
6. **Verify.** `python scripts/verify_runtime.py --from-terraform --service aws-api`
   must return a non-empty tool list.
7. **Only then** decommission the ALB listener rule, target group, certificate
   and DNS record for that path.

Steps 1-6 are additive: the ALB path keeps working throughout, so rolling back
is a client-config change with no data migration.

---

## 8. Verified facts and their sources

| Claim | How it was established |
|---|---|
| 6 components available in the China regions (Runtime, Gateway, Identity, Code Interpreter, Browser, Observability); 8 unavailable (Memory, Policy, Harness, Evaluations, Optimizations, Knowledge Bases, Registry, Payments) | AWS China documentation, "How Amazon Bedrock AgentCore differs" |
| Control plane live in both `cn-north-1` and `cn-northwest-1` | `aws bedrock-agentcore-control list-agent-runtimes` / `list-gateways` / `list-browsers` / `list-code-interpreters` / `list-workload-identities` / `list-oauth2-credential-providers` all return successfully |
| Memory genuinely absent, not just an IAM problem | `list-memories` returns `AccessDeniedException: Unable to determine service/operation name to be authorized` while every other call on the same credentials succeeds |
| MicroVM only; no Instances, no S3 Files, no Cognito inbound | AWS China documentation, Runtime differences section |
| MCP contract (ARM64, `0.0.0.0:8000`, `POST /mcp`, stateless streamable-HTTP) | AgentCore Developer Guide, "MCP protocol contract" |
| Session limits: 15 min idle, 8 h max | AgentCore Developer Guide, Quotas - lifetime session lifecycle parameters |
| Terraform `aws_bedrockagentcore_agent_runtime` works in `aws-cn` | `terraform init` (provider 6.68.0) + `validate` + `plan` against `cn-northwest-1`; partition resolved to `aws-cn` |

China-region feature coverage is still filling in. Re-check with
`aws bedrock-agentcore-control list-*` before relying on any "unavailable" entry.
