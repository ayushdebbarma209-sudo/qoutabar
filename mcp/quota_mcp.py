#!/usr/bin/env python3
"""Zero-dependency MCP stdio server exposing Quota Bar N data to coding agents."""

import json
import os
import pathlib
import subprocess
import sys
import time

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
QUOTA_BINS = [
    REPO_ROOT / "build" / "Quota Bar N.app" / "Contents" / "MacOS" / "QuotaBarN",
    pathlib.Path("/Applications/Quota Bar N.app/Contents/MacOS/QuotaBarN"),
    REPO_ROOT / "build" / "Quota Glass.app" / "Contents" / "MacOS" / "QuotaGlass",
    REPO_ROOT / "Quota" / "Quota Glass.app" / "Contents" / "MacOS" / "QuotaGlass",
    pathlib.Path("/Applications/Quota Glass.app/Contents/MacOS/QuotaGlass"),
]
CACHE_FILE = pathlib.Path.home() / "Library" / "Application Support" / "QuotaGlass" / "snapshot.json"


def find_quota_bin():
    for candidate in QUOTA_BINS:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return None


def load_snapshot(refresh=False):
    if not refresh and CACHE_FILE.is_file():
        age = time.time() - CACHE_FILE.stat().st_mtime
        if age < 60:
            try:
                return json.loads(CACHE_FILE.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                pass

    binary = find_quota_bin()
    if binary:
        proc = subprocess.run(
            [binary, "--json"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=10,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            return json.loads(proc.stdout.decode("utf-8"))

    if CACHE_FILE.is_file():
        return json.loads(CACHE_FILE.read_text(encoding="utf-8"))
    raise RuntimeError("Quota Bar N binary and snapshot cache were not found.")


def evaluate_agent_availability(snapshot, agent_query=""):
    providers = {p["id"].lower(): p for p in snapshot.get("providers", [])}
    agents = snapshot.get("agents", [])
    query = agent_query.strip().lower()

    summary = []
    for agent in agents:
        name = agent["name"]
        key = name.lower()
        kind = agent.get("kind", "")
        entry = {"name": name, "detail": agent.get("detail", ""), "kind": kind}

        if "codex" in key and "codex" in providers:
            limits = providers["codex"].get("limits", [])
            entry["limits"] = limits
            entry["available"] = all(l.get("leftPercent", 0) > 0 for l in limits) if limits else True
        elif "copilot" in key and "copilot" in providers:
            limits = providers["copilot"].get("limits", [])
            entry["limits"] = limits
            entry["available"] = any(l.get("unlimited") or l.get("leftPercent", 0) > 0 for l in limits) if limits else True
        elif "claude" in key and "claude" in providers:
            limits = providers["claude"].get("limits", [])
            entry["limits"] = limits
            entry["available"] = all(l.get("leftPercent", 0) > 0 for l in limits) if limits else True
        elif kind == "local-usage":
            entry["available"] = True
            entry["unlimited"] = True
        else:
            entry["available"] = True

        if not query or query in key:
            summary.append(entry)

    return {
        "generatedAt": snapshot.get("generatedAt"),
        "matches": summary,
        "providers": snapshot.get("providers", []),
    }


TOOLS = [
    {
        "name": "get_quota_status",
        "description": "Get live remaining quota percentages, reset countdowns, and detected coding agents across Codex, GitHub Copilot, Claude, Antigravity, OpenCode, oMLX, and DeepSeek Harness.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "refresh": {
                    "type": "boolean",
                    "description": "Force a live refresh from local logs and GitHub Copilot API instead of reading the recent 60s cache.",
                    "default": False,
                }
            },
        },
    },
    {
        "name": "check_agent_quota",
        "description": "Check remaining quota and availability for a specific coding agent (e.g. codex, copilot, claude, opencode, omlx, antigravity) or list all agents with their quota status.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "agent": {
                    "type": "string",
                    "description": "Optional agent name filter (e.g. 'codex', 'copilot', 'claude', 'opencode', 'omlx', 'antigravity'). Leave empty for all.",
                    "default": "",
                },
                "refresh": {
                    "type": "boolean",
                    "description": "Force a live refresh before checking.",
                    "default": False,
                },
            },
        },
    },
]


def handle_request(req):
    method = req.get("method")
    req_id = req.get("id")
    params = req.get("params") or {}

    if method == "initialize":
        proto = params.get("protocolVersion") or "2024-11-05"
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": proto,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "quota", "version": "1.1.0"},
            },
        }

    if method == "notifications/initialized":
        return None

    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}

    if method == "tools/call":
        name = params.get("name")
        args = params.get("arguments") or {}
        try:
            refresh = bool(args.get("refresh", False))
            snapshot = load_snapshot(refresh=refresh)
            if name == "get_quota_status":
                payload = snapshot
            elif name == "check_agent_quota":
                payload = evaluate_agent_availability(snapshot, str(args.get("agent", "")))
            else:
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32601, "message": f"Unknown tool: {name}"},
                }
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": json.dumps(payload, indent=2)}],
                    "isError": False,
                },
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "content": [{"type": "text", "text": f"Error: {exc}"}],
                    "isError": True,
                },
            }

    if req_id is None:
        return None
    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def main():
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as exc:
            resp = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": str(exc)}}
            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()
            continue

        resp = handle_request(req)
        if resp is not None:
            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
