#!/usr/bin/env python3
"""Connectivity check for an MCP server hosted on AgentCore Runtime.

Sends MCP JSON-RPC messages through InvokeAgentRuntime and prints the tools the
server advertises. boto3 signs the request with SigV4, so no bearer token is
involved -- this is the IAM inbound-authorization path.

Usage:
    python scripts/verify_runtime.py --arn <agent-runtime-arn>
    python scripts/verify_runtime.py --from-terraform            # reads tf outputs
    python scripts/verify_runtime.py --from-terraform --service aws-doc

Exit code is 0 only when the server returns a non-empty tool list.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import uuid

try:
    import boto3
    from botocore.exceptions import ClientError
except ImportError:
    sys.exit("ERROR: boto3 is required. Install it with: pip install boto3")

DEFAULT_REGION = "cn-northwest-1"
# MCP protocol revision advertised during initialize.
PROTOCOL_VERSION = "2025-06-18"


def read_terraform_outputs(service: str, tf_dir: str) -> tuple[str, str]:
    """Pull the runtime ARN and region straight out of terraform output -json."""
    try:
        raw = subprocess.run(
            ["terraform", "output", "-json"],
            cwd=tf_dir,
            capture_output=True,
            text=True,
            check=True,
        ).stdout
    except FileNotFoundError:
        sys.exit("ERROR: terraform not found in PATH. Pass --arn instead.")
    except subprocess.CalledProcessError as exc:
        sys.exit(f"ERROR: terraform output failed:\n{exc.stderr.strip()}")

    outputs = json.loads(raw)
    arns = outputs.get("runtime_arns", {}).get("value") or {}
    if service not in arns:
        available = ", ".join(sorted(arns)) or "<none>"
        sys.exit(f"ERROR: no runtime named '{service}'. Available: {available}")

    arn = arns[service]
    # arn:aws-cn:bedrock-agentcore:<region>:<account>:runtime/<id>
    region = arn.split(":")[3]
    return arn, region


def decode_payload(body: bytes) -> dict | None:
    """Decode an MCP reply, which may arrive as plain JSON or as an SSE stream."""
    text = body.decode("utf-8", errors="replace").strip()
    if not text:
        return None

    if text.startswith("{"):
        try:
            return json.loads(text)
        except json.JSONDecodeError:
            pass

    # streamable-http can wrap the JSON-RPC response in server-sent events.
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("data:"):
            chunk = line[len("data:"):].strip()
            if chunk and chunk != "[DONE]":
                try:
                    return json.loads(chunk)
                except json.JSONDecodeError:
                    continue

    print(f"  (unparsed response body)\n{text[:800]}", file=sys.stderr)
    return None


def call(client, arn: str, session_id: str, message: dict) -> dict | None:
    response = client.invoke_agent_runtime(
        agentRuntimeArn=arn,
        qualifier="DEFAULT",
        runtimeSessionId=session_id,
        contentType="application/json",
        accept="application/json, text/event-stream",
        payload=json.dumps(message).encode("utf-8"),
    )
    return decode_payload(response["response"].read())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arn", help="AgentCore Runtime ARN")
    parser.add_argument(
        "--from-terraform",
        action="store_true",
        help="Read the ARN from terraform output instead of --arn",
    )
    parser.add_argument("--service", default="aws-api", help="Service key (default: aws-api)")
    parser.add_argument("--tf-dir", default="terraform", help="Terraform directory")
    parser.add_argument("--region", help="Override the region")
    args = parser.parse_args()

    if args.from_terraform:
        arn, region = read_terraform_outputs(args.service, args.tf_dir)
    elif args.arn:
        arn = args.arn
        region = args.region or (arn.split(":")[3] if arn.count(":") >= 4 else DEFAULT_REGION)
    else:
        parser.error("pass either --arn or --from-terraform")

    region = args.region or region

    # runtimeSessionId must be at least 33 characters.
    session_id = uuid.uuid4().hex + uuid.uuid4().hex

    print(f"Runtime : {arn}")
    print(f"Region  : {region}")
    print(f"Session : {session_id[:16]}... (new microVM)")
    print()

    client = boto3.client("bedrock-agentcore", region_name=region)

    try:
        print("[1/2] initialize ...")
        init = call(client, arn, session_id, {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "verify_runtime", "version": "1.0"},
            },
        })
        if init and "result" in init:
            info = init["result"].get("serverInfo", {})
            print(f"      ok - {info.get('name', '?')} {info.get('version', '')}".rstrip())
        elif init and "error" in init:
            print(f"      server error: {init['error']}", file=sys.stderr)
            return 1
        else:
            print("      no parsable initialize result (continuing)", file=sys.stderr)

        print("[2/2] tools/list ...")
        listed = call(client, arn, session_id, {
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
            "params": {},
        })

    except ClientError as exc:
        code = exc.response.get("Error", {}).get("Code", "Unknown")
        print(f"\nFAILED ({code}): {exc.response.get('Error', {}).get('Message', exc)}", file=sys.stderr)
        if code in ("AccessDeniedException", "UnrecognizedClientException"):
            print(
                "Hint: IAM inbound auth requires bedrock-agentcore:InvokeAgentRuntime "
                "on this runtime ARN for your caller identity.",
                file=sys.stderr,
            )
        return 1

    if not listed or "result" not in listed:
        print(f"\nFAILED: unexpected tools/list reply: {listed}", file=sys.stderr)
        return 1

    tools = listed["result"].get("tools", [])
    if not tools:
        print("\nFAILED: server returned an empty tool list.", file=sys.stderr)
        return 1

    print(f"      ok - {len(tools)} tool(s)\n")
    for tool in tools:
        desc = (tool.get("description") or "").strip().splitlines()
        summary = desc[0] if desc else ""
        print(f"  - {tool['name']}: {summary[:90]}")

    print("\nPASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
