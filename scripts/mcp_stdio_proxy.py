#!/usr/bin/env python3
"""stdio <-> AgentCore Runtime bridge for MCP clients.

MCP clients (Kiro, GitHub Copilot in VS Code, Claude Desktop, Cline) speak
newline-delimited JSON-RPC over stdio. AgentCore Runtime speaks HTTPS and
requires SigV4-signed requests, which none of those clients can produce.

This proxy sits in between: it reads JSON-RPC from stdin, forwards each message
verbatim to InvokeAgentRuntime (boto3 signs it), and writes the reply to stdout.
The payload is passed through unchanged, which is what makes MCP-over-AgentCore
work at all.

    client --stdio--> this proxy --SigV4 HTTPS--> AgentCore Runtime --> /mcp

Credentials come from the standard boto3 chain, so any of these work:
AWS_PROFILE, SSO cache, environment variables, EC2/ECS role. No access keys
need to be written into the MCP client config.

Configuration (environment variables):
    AGENTCORE_RUNTIME_ARN   required
    AWS_REGION              optional, inferred from the ARN
    AGENTCORE_QUALIFIER     optional, default DEFAULT
    AWS_PROFILE             optional, standard boto3 variable

Diagnostics go to stderr, never stdout: anything on stdout must be valid
JSON-RPC or the client will drop the connection.
"""

from __future__ import annotations

import json
import os
import sys
import uuid

try:
    import boto3
    from botocore.exceptions import BotoCoreError, ClientError
except ImportError:
    sys.exit("ERROR: boto3 is required. Install with: pip install boto3")

# JSON-RPC error codes. -32603 is "internal error" in the spec.
INTERNAL_ERROR = -32603


def _force_utf8_streams() -> None:
    """Pin stdio to UTF-8 regardless of the host locale.

    MCP is UTF-8 over stdio, but on Windows Python defaults to the system code
    page (e.g. cp936 on Chinese Windows). Without this, non-ASCII tool results
    raise UnicodeEncodeError and a UTF-8 BOM arrives as mojibake instead of
    U+FEFF.
    """
    for stream in (sys.stdin, sys.stdout):
        reconfigure = getattr(stream, "reconfigure", None)
        if reconfigure is not None:
            reconfigure(encoding="utf-8", errors="replace")


def log(message: str) -> None:
    print(f"[agentcore-proxy] {message}", file=sys.stderr, flush=True)


def write_message(message: dict) -> None:
    sys.stdout.write(json.dumps(message, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def error_reply(request_id, message: str) -> dict:
    return {
        "jsonrpc": "2.0",
        "id": request_id,
        "error": {"code": INTERNAL_ERROR, "message": message},
    }


def decode_response(raw: bytes) -> dict | None:
    """AgentCore returns either plain JSON or an SSE-framed JSON-RPC reply."""
    text = raw.decode("utf-8", errors="replace").strip()
    if not text:
        return None

    if text.startswith("{"):
        try:
            return json.loads(text)
        except json.JSONDecodeError:
            pass

    for line in text.splitlines():
        line = line.strip()
        if line.startswith("data:"):
            chunk = line[len("data:"):].strip()
            if chunk and chunk != "[DONE]":
                try:
                    return json.loads(chunk)
                except json.JSONDecodeError:
                    continue

    log(f"could not parse response: {text[:300]}")
    return None


def main() -> int:
    _force_utf8_streams()

    arn = os.environ.get("AGENTCORE_RUNTIME_ARN", "").strip()
    if not arn:
        log("AGENTCORE_RUNTIME_ARN is not set")
        return 1

    region = os.environ.get("AWS_REGION", "").strip()
    if not region:
        parts = arn.split(":")
        if len(parts) < 5:
            log(f"cannot infer region from ARN: {arn}")
            return 1
        region = parts[3]

    qualifier = os.environ.get("AGENTCORE_QUALIFIER", "DEFAULT")

    # One session per proxy process, so a client's successive calls land on the
    # same microVM and keep their context. Must be at least 33 characters.
    session_id = uuid.uuid4().hex + uuid.uuid4().hex

    try:
        client = boto3.client("bedrock-agentcore", region_name=region)
    except (BotoCoreError, ClientError) as exc:
        log(f"could not create AWS client: {exc}")
        return 1

    log(f"region={region} qualifier={qualifier}")
    log(f"runtime={arn}")
    log("ready")

    for line in sys.stdin:
        # Strip a UTF-8 BOM if the client (or a shell redirect) emitted one;
        # json.loads rejects it outright.
        line = line.lstrip("\ufeff").strip()
        if not line:
            continue

        try:
            request = json.loads(line)
        except json.JSONDecodeError as exc:
            log(f"ignoring malformed input: {exc}")
            continue

        # Requests carry an "id"; notifications do not and must not be answered.
        request_id = request.get("id")
        is_notification = "id" not in request

        try:
            response = client.invoke_agent_runtime(
                agentRuntimeArn=arn,
                qualifier=qualifier,
                runtimeSessionId=session_id,
                contentType="application/json",
                accept="application/json, text/event-stream",
                payload=line.encode("utf-8"),
            )
            decoded = decode_response(response["response"].read())

        except ClientError as exc:
            err = exc.response.get("Error", {})
            detail = f"{err.get('Code', 'Unknown')}: {err.get('Message', str(exc))}"
            log(f"invoke failed - {detail}")
            if not is_notification:
                write_message(error_reply(request_id, detail))
            continue

        except Exception as exc:  # keep the bridge alive on unexpected failures
            log(f"unexpected error: {exc!r}")
            if not is_notification:
                write_message(error_reply(request_id, str(exc)))
            continue

        if is_notification:
            continue

        if decoded is None:
            write_message(error_reply(request_id, "empty or unparsable response from runtime"))
        else:
            write_message(decoded)

    log("stdin closed, exiting")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
