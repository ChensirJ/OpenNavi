#!/usr/bin/env python3
"""Local MCP stdio adapter for the opt-in OpenNavi acceptance window."""

import json
import os
from pathlib import Path
import stat
import sys
import time
import uuid


def tool(name, description, properties=None, required=()):
    return {
        "name": name,
        "description": description,
        "inputSchema": {
            "type": "object", "properties": properties or {},
            "required": list(required), "additionalProperties": False,
        },
    }


STRING = {"type": "string"}
TOOLS = {item["name"]: item for item in [
    tool("open_fixture", "Open the local PostgreSQL acceptance table in OpenNavi; reset its view."),
    tool("state", "Read the designated OpenNavi window's fixture page, sort, filter and draft summary."),
    tool("sort", "Sort the fixture by one column.", {"column": STRING, "direction": {"enum": ["asc", "desc"]}}, ("column", "direction")),
    tool("filter", "Apply whole-table text search and optionally (rank = 2 OR rank IS NULL).",
         {"text": STRING, "rankOrNull": {"type": "boolean"}}),
    tool("page", "Navigate to an adjacent cursor page.", {"direction": {"enum": ["next", "previous"]}}, ("direction",)),
    tool("stage", "Stage a title change for a 1-based row on the current fixture page.",
         {"row": {"type": "integer", "minimum": 1}, "value": STRING}, ("row", "value")),
    tool("commit", "Commit all staged fixture edits as one transaction."),
    tool("discard", "Discard the current fixture edit drafts."),
]}


def call_app(directory, name, arguments):
    if not isinstance(arguments, dict):
        raise ValueError("arguments must be an object")
    schema = TOOLS[name]["inputSchema"]
    if set(arguments) - schema["properties"].keys() or set(schema["required"]) - arguments.keys():
        raise ValueError("Unexpected or missing tool argument")
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o700 or info.st_uid != os.getuid():
        raise ValueError("The automation directory must be private to the current user (0700)")
    data = json.dumps({**arguments, "action": name}).encode()
    if len(data) > 16_384:
        raise ValueError("Tool request exceeds 16 KiB")
    stem = directory / str(uuid.uuid4())
    temporary = stem.with_suffix(".tmp")
    request = stem.with_suffix(".request")
    response = stem.with_suffix(".response")
    try:
        temporary.write_bytes(data)
        temporary.rename(request)
        until = time.monotonic() + 10
        while time.monotonic() < until:
            try:
                return json.loads(response.read_bytes())
            except FileNotFoundError:
                time.sleep(0.05)
        raise TimeoutError("OpenNavi did not reply. Check the opted-in window; inspect state before retrying a write.")
    finally:
        for path in (temporary, request, response):
            path.unlink(missing_ok=True)


def dispatch(request, directory):
    method = request.get("method")
    params = request.get("params") or {}
    if method == "initialize":
        supported = ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25")
        version = params.get("protocolVersion")
        return {"protocolVersion": version if version in supported else supported[-1],
                "capabilities": {"tools": {}}, "serverInfo": {"name": "opennavi", "version": "0.1.0"}}
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": list(TOOLS.values())}
    if method == "tools/call":
        try:
            name = params.get("name")
            if name not in TOOLS:
                raise ValueError("Unknown OpenNavi tool")
            result = call_app(directory, name, params.get("arguments", {}))
        except (OSError, ValueError) as error:
            result = {"error": str(error)}
        return {"content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}], "isError": "error" in result}
    raise LookupError("Method not found")


def main():
    if len(sys.argv) != 2 or not Path(sys.argv[1]).is_absolute():
        sys.exit("Usage: python3 Scripts/opennavi-mcp.py /absolute/private/automation-directory")
    directory = Path(sys.argv[1])
    for line in sys.stdin:
        response = {"jsonrpc": "2.0", "id": None}
        try:
            request = json.loads(line)
            if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
                raise ValueError("Invalid JSON-RPC request")
            if "id" not in request:
                continue
            response["id"] = request["id"]
            response["result"] = dispatch(request, directory)
        except json.JSONDecodeError:
            response["error"] = {"code": -32700, "message": "Parse error"}
        except (TypeError, ValueError, AttributeError):
            response["error"] = {"code": -32602, "message": "Invalid request or parameters"}
        except LookupError:
            response["error"] = {"code": -32601, "message": "Method not found"}
        print(json.dumps(response, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
