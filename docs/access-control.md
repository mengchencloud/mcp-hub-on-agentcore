# Access control and client deployment

How to let clients reach an MCP server on AgentCore Runtime, and how to
restrict who can. Written for the AWS China regions, where some of the usual
options are missing.

Two questions drive everything here:

1. Does anything have to be installed on the client machine?
2. How do you restrict access — by identity, by key, by IP, by network?

---

## 1. Why the local proxy exists, and how to avoid it

Standard MCP clients (Kiro, GitHub Copilot, Claude Desktop, Cline) can do two
things: spawn a local process and talk JSON-RPC over stdio, or open an HTTPS
connection with static headers. **None of them can produce a SigV4 signature.**

That single fact decides the deployment model:

| Inbound auth | Client needs | Local install | Feels like |
|---|---|---|---|
| `AWS_IAM` (SigV4) | AWS credentials + a signing proxy | **yes** — `mcp-proxy-for-aws` | AWS CLI |
| `CUSTOM_JWT` (OAuth) | a bearer token | **no** | the old ALB setup |

For the SigV4 path, use the official AWS proxy
([`aws/mcp-proxy-for-aws`](https://github.com/aws/mcp-proxy-for-aws)) rather
than hand-rolled signing. AWS documents it as the supported route for
IDE-based agents including Kiro, and it handles credential refresh, retries and
multi-profile switching. `scripts/print-mcp-config.ps1` emits the config.
The bundled `scripts/mcp_stdio_proxy.py` remains as a fallback.

With `CUSTOM_JWT` the client connects straight to the service endpoint with a
plain `Authorization: Bearer` header — no SDK, no proxy, no AWS credentials.
This is the official remote-invocation pattern:

```python
encoded_arn = agent_arn.replace(':', '%3A').replace('/', '%2F')
mcp_url = f"https://bedrock-agentcore.{region}.amazonaws.com.cn/runtimes/{encoded_arn}/invocations?qualifier=DEFAULT"
headers = {"authorization": f"Bearer {token}", "Content-Type": "application/json"}
# then: streamablehttp_client(mcp_url, headers, ...)
```

Which maps directly onto a normal MCP client config:

```json
{
  "mcpServers": {
    "aws-api": {
      "url": "https://bedrock-agentcore.cn-northwest-1.amazonaws.com.cn/runtimes/<encoded-arn>/invocations?qualifier=DEFAULT",
      "headers": {
        "Authorization": "Bearer <token>",
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream"
      }
    }
  }
}
```

Three requirements to make that work:

- Set `jwt_discovery_url` (and friends) so the runtime is created with
  `CUSTOM_JWT`.
- Add `"Authorization"` to `request_header_allowlist`, otherwise the token is
  not forwarded to the server.
- `Accept` must be `application/json` and/or `text/event-stream`. Other media
  types are rejected.

> **Auth mode is fixed at creation time.** A runtime is either SigV4 or OAuth,
> never both. Switching means replacing the runtime, so decide before rollout.

### Choosing

- **Internal users with AWS accounts** → SigV4. The proxy is a 150-line script,
  credentials already exist, nothing new to operate.
- **Customers, contractors, or locked-down desktops** → `CUSTOM_JWT`. Zero
  client install, and you hand out a token instead of an AWS identity.

---

## 2. "Key + IP allowlist"

The closest equivalent of an API key plus a firewall rule. Both halves exist,
but neither is quite what the words suggest.

### The key half

AgentCore has **no native inbound API key**. Inbound auth is SigV4 or OAuth
JWT, full stop. To get key-like behaviour, use the OAuth
**client_credentials** grant: the client holds a `client_id` + `client_secret`
(that is the "key"), exchanges them for a short-lived token, and sends the
token:

```bash
curl -X POST "${TOKEN_ENDPOINT}" \
  -H "Content-Type: application/x-www-form-urlencoded" \
  -d "grant_type=client_credentials&client_id=${CLIENT_ID}&client_secret=${CLIENT_SECRET}"
# -> {"access_token": "...", "token_type": "Bearer", "expires_in": 3600}
```

This is better than a static bearer token: the long-lived secret never travels
to the API, tokens expire on their own, and revocation happens at the IdP
instead of requiring a redeploy. The client refreshes on expiry.

The catch in the China regions: the IdP **cannot be Amazon Cognito**, and
private IdP endpoints are unsupported, so the discovery URL must be publicly
resolvable.

### The IP half

Source-IP restriction is done with a **resource-based policy**, not a security
group. Implemented in `terraform.tfvars`:

```hcl
allowed_source_cidrs = ["203.0.113.10/32", "198.51.100.0/24"]
```

This generates an explicit `Deny` on `NotIpAddress` / `aws:SourceIp`:

```json
{
  "Sid": "DenyOutsideAllowedCidrs",
  "Effect": "Deny",
  "Principal": { "AWS": "*" },
  "Action": "bedrock-agentcore:InvokeAgentRuntime",
  "Resource": "arn:aws-cn:bedrock-agentcore:cn-northwest-1:<acct>:runtime/<id>",
  "Condition": {
    "NotIpAddress": { "aws:SourceIp": ["203.0.113.10/32", "198.51.100.0/24"] }
  }
}
```

Deny rather than Allow on purpose: **an explicit deny always wins**, so the
restriction cannot be undone by someone attaching a broader identity policy.

Four details that cause real failures:

1. **Attach to the runtime *and* the endpoint.** Authorization is hierarchical
   — AWS evaluates both. Covering only the runtime leaves the endpoint path
   unprotected. The Terraform here attaches to both (hence 2 policies per
   service).
2. **`Resource: "*"` is rejected.** A resource policy must name its own exact
   ARN or it fails validation.
3. **With OAuth you must use `"Principal": "*"`.** Named AWS principals are
   only meaningful for SigV4. The token is validated before policy evaluation,
   so the wildcard is not as open as it looks — but it does mean conditions are
   your only scoping tool.
4. **`aws:SourceIp` is the public IP seen by the AWS endpoint.** Behind a
   corporate NAT you must allowlist the NAT's egress range, not the laptop. It
   is also meaningless for traffic arriving over a VPC endpoint.

### Putting it together

Recommended shape for an external customer:

```hcl
jwt_discovery_url        = "https://<idp>/.well-known/openid-configuration"
jwt_allowed_clients      = ["<client-id>"]
request_header_allowlist = ["Authorization"]
allowed_source_cidrs     = ["<customer-nat>/32"]
```

Result: no client install, a revocable credential, expiring tokens, and traffic
pinned to known egress IPs. Two independent controls — a stolen token is
useless from the wrong network.

---

## 3. Private network access, and a China-region gap

If IP allowlisting is not enough and the traffic must stay off the public
internet, you would normally use PrivateLink plus an `aws:SourceVpc` /
`aws:SourceVpce` condition.

**In the China regions only two AgentCore interface endpoints exist.** Verified
with `aws ec2 describe-vpc-endpoint-services` in both regions:

| Endpoint service | cn-north-1 | cn-northwest-1 | Covers |
|---|---|---|---|
| `bedrock-agentcore-control` | available | available | control plane (create/update/list) |
| `bedrock-agentcore.gateway` | available | available | `InvokeGateway` |
| *Runtime data plane* (`InvokeAgentRuntime`) | **absent** | **absent** | — |

So **you cannot reach a Runtime privately by invoking it directly** in the
China regions today. `InvokeAgentRuntime` only has a public endpoint, which
means:

- `aws:SourceVpc` / `aws:SourceVpce` conditions are not usable on a Runtime
  resource policy here — there is no VPC path for them to match.
- Private access has to go through a **Gateway**, which does have a PrivateLink
  endpoint. Clients hit the Gateway from inside the VPC; the Gateway reaches the
  Runtime.

That changes the recommendation: if a customer's requirement is "must not
traverse the public internet", the answer is Gateway-fronted, not
Runtime-direct. Re-check the table above before designing around it — China
coverage keeps expanding.

```bash
aws ec2 describe-vpc-endpoint-services \
  --query "ServiceNames[?contains(@,'agentcore')]" \
  --region cn-northwest-1 --no-cli-pager
```

Also note `network_mode` on the runtime is about **outbound** traffic (what the
server can reach), not inbound. Setting `VPC` does not make the invocation
endpoint private.

---

## 4. Decision table

| Requirement | Inbound auth | Client install | Extra controls |
|---|---|---|---|
| Internal team, AWS identities | SigV4 | stdio proxy | identity policy; optional IP deny |
| External customer, no install allowed | `CUSTOM_JWT` | none | client_credentials + `allowed_source_cidrs` |
| Cross-account, same org | SigV4 | stdio proxy | resource policy naming the peer role, on runtime **and** endpoint |
| Must not touch public internet | `CUSTOM_JWT` or SigV4 | none / proxy | **Gateway** + its PrivateLink endpoint + `aws:SourceVpce` |
| Per-user authorization inside the server | `CUSTOM_JWT` | none | forward `Authorization`, validate claims in the server |

---

## 5. What was verified, and how

| Claim | Evidence |
|---|---|
| OAuth clients need no SDK or proxy; plain URL + Bearer works | AgentCore Developer Guide, "Deploy MCP servers in AgentCore Runtime", remote client example using `streamablehttp_client` |
| A runtime is SigV4 **or** OAuth, fixed at creation | Developer Guide, "Resource-based policies" - authentication type considerations |
| Resource policies support `aws:SourceIp`, and `Resource: "*"` is invalid | same page - "Deny traffic based on source IP address", policy structure |
| Authorization evaluates runtime **and** endpoint | same page - hierarchical authorization |
| OAuth resource policies require `"Principal": "*"` | same page - OAuth with VPC restriction example |
| No Runtime data-plane PrivateLink in the China regions | `aws ec2 describe-vpc-endpoint-services` in cn-north-1 and cn-northwest-1 returns only `bedrock-agentcore-control` and `bedrock-agentcore.gateway` |
| Terraform can manage all of this in `aws-cn` | `terraform validate` + `plan` with provider 6.68.0: 13 resources without IP restriction, 17 with (4 resource policies = runtime + endpoint per service) |

---

## 6. Case study: Copilot Studio over the public internet, no private line

Scenario: the customer has no Direct Connect. Staff use office PCs, and the MCP
client is **Microsoft Copilot Studio** — a cloud service. This changes the
threat model in a way that is easy to get wrong.

### The two-hop problem

```
office PC ──hop 1──> Copilot Studio (Microsoft cloud) ──hop 2──> AgentCore (AWS China)
    ▲                                                      ▲
    │ Power Platform IP firewall                           │ aws:SourceIp sees
    │ (controls which user IPs                             │ MICROSOFT's egress,
    │  may use the environment)                            │ NOT the office IP
```

**Copilot Studio is the client, not the office PC.** The connection to AgentCore
originates from Microsoft's datacentre, so:

> **Allowlisting the customer's office NAT in `allowed_source_cidrs` will block
> all legitimate traffic.** The office IP never appears in `aws:SourceIp`.

And allowlisting Microsoft's ranges instead is close to useless as a security
control. Power Platform connector egress uses published per-region ranges
(Azure service tag `AzureConnectors`). Those ranges are:

- **shared by every Power Platform tenant** in the region — allowing them means
  allowing anyone else's Copilot Studio agent to reach your endpoint, so it
  proves nothing about identity;
- **broad**, covering large Azure blocks;
- **mutable**, updated by Microsoft without reference to you.

Treat an Azure-range allowlist as defence-in-depth noise reduction at best.
It is not the control the customer thinks it is. The real control has to be
the credential.

Note the IP firewall that *is* worth enabling lives on hop 1: Power Platform
environments support an IP firewall restricting which user IPs may access
Copilot Studio. That is configured on the Microsoft side, by the customer, and
it does genuinely pin staff to the office network. It just has nothing to do
with `aws:SourceIp`.

### What Copilot Studio can actually authenticate with

When adding an existing MCP server, Copilot Studio offers exactly three
options: **None**, **API key**, **OAuth 2.0**. There is no SigV4.

| Option | Works against AgentCore directly? |
|---|---|
| None | No. Runtime always requires SigV4 or JWT; Gateway in the China regions has no "no authorization" mode either. |
| API key | **No.** AgentCore has no inbound API-key validation. A key can only be checked by something you put in front. |
| OAuth 2.0 | **Yes** — maps onto `CUSTOM_JWT`. This is the one to use. |

So there are two viable architectures.

### Option A — direct, OAuth only

```
Copilot Studio ──client_credentials──> IdP
               ──Bearer token────────> AgentCore Runtime (CUSTOM_JWT)
```

```hcl
jwt_discovery_url        = "https://<idp>/.well-known/openid-configuration"
jwt_allowed_clients      = ["<copilot-studio-client-id>"]
jwt_allowed_audience     = ["agentcore-mcp-hub"]
request_header_allowlist = ["Authorization"]
# allowed_source_cidrs: leave EMPTY. See the two-hop problem above.
```

Controls you get: a revocable per-tenant credential, tokens that expire on
their own, `allowed_clients` / `allowed_audience` enforced by the platform,
the JWT forwarded to the server so it can apply its own per-caller rules, and
full CloudTrail + AgentCore Observability.

Controls you do **not** get: no WAF (unavailable for AgentCore in the China
regions), no rate limiting, no request quotas, no usable IP restriction.

Good enough when the counterparty is trusted and the tools are low-risk.

### Option B — thin front door, when the customer wants the classic controls

If the requirement is literally "API key plus IP allowlist plus rate limiting",
AgentCore cannot provide it alone. Put a serverless front door in front:

```
Copilot Studio ──x-api-key──> API Gateway (+ WAF) ──SigV4──> AgentCore Runtime
                              │
                              ├─ API keys + usage plans (real keys, per-tenant)
                              ├─ throttling / quotas (req/s, req/month)
                              ├─ resource policy: IP allowlist
                              ├─ AWS WAF: rules, rate-based blocking
                              └─ access logs
```

A small Lambda (or HTTP proxy integration) re-signs the call with SigV4 to the
runtime, so the client needs no AWS credentials. This gives back everything the
old ALB design had — API keys, IP rules, WAF, quotas — while keeping AgentCore's
session isolation and per-request billing, and without a 24/7 ALB or NAT.

Pick B when any of these are true: the counterparty is external or
semi-trusted, you must enforce quotas, or a security review requires WAF.

### Two things to settle before writing any code

**1. Can AWS China reach the IdP?** With `CUSTOM_JWT`, the AWS side fetches the
OIDC discovery document and JWKS from `jwt_discovery_url`. If the IdP is a
global endpoint such as Entra ID (`login.microsoftonline.com`), that fetch
crosses the border out of AWS China. Verify reachability and latency in a PoC
before committing — this is the most likely thing to fail, and it fails at
runtime, not at `terraform apply`. Cognito is not an option here regardless,
and private IdP endpoints are unsupported, so the discovery URL must be
publicly resolvable.

**2. Where does the data end up?** Every tool result travels from AWS China to
Copilot Studio in Microsoft's cloud. For `aws-api` that means account IDs,
resource inventory, configuration, possibly cost data — leaving China. For a
Chinese enterprise this is a cross-border data transfer question, and it is
usually a bigger blocker than any of the technical controls above. Raise it
with the customer's compliance function **first**; a perfect IAM design does
not help if the data flow itself is not permitted.

### Least privilege matters more here than anywhere else

With network controls weak and the client outside your trust boundary, the
execution role is doing most of the work. For an internet-facing Copilot Studio
integration:

- **Do not expose `aws-api` with `ReadOnlyAccess`.** It executes arbitrary AWS
  CLI commands; `ReadOnlyAccess` over the public internet to an external agent
  is far too broad. Either scope the role down to the specific services the use
  case needs, or do not expose this server at all.
- **One runtime per tenant**, each with its own narrow execution role. Runtimes
  cost nothing while idle, so this is cheap isolation.
- **Start with `aws-doc`.** It reads public documentation, holds no customer
  data, and makes a safe first integration while the auth and compliance
  questions get settled.

### Verified for this section

| Claim | Evidence |
|---|---|
| Copilot Studio MCP auth = None / API key / OAuth 2.0 | Microsoft Learn, "Connect your agent to an existing MCP server" |
| Power Platform connector egress uses published, tenant-shared Azure ranges / service tags | Microsoft Learn, "Managed connectors outbound IP addresses" and Power Automate IP address configuration (`AzureConnectors` service tag) |
| Power Platform environments support an inbound IP firewall for Copilot Studio | Microsoft Learn, "Block connections from unapproved IP addresses" / "IP firewall in Power Platform environments" |
| AgentCore inbound is SigV4 or OAuth only, fixed at creation | AgentCore Developer Guide, resource-based policies - authentication type considerations |
| No WAF for AgentCore Gateway in the China regions | AWS China documentation, "How Amazon Bedrock AgentCore differs" |
