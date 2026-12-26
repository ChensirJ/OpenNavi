#!/usr/bin/env python3
"""Exercise the opted-in desktop window and its disposable PostgreSQL fixture."""

import json
from pathlib import Path
import subprocess
import sys


def verify(client):
    serial = 0

    def rpc(method, params=None):
        nonlocal serial
        serial += 1
        message = {"jsonrpc": "2.0", "id": serial, "method": method, "params": params or {}}
        client.stdin.write(json.dumps(message) + "\n")
        client.stdin.flush()
        reply = json.loads(client.stdout.readline())
        assert reply["id"] == serial, reply
        return reply["result"]

    def call(name, expected_error=False, **args):
        result = rpc("tools/call", {"name": name, "arguments": args})
        body = json.loads(result["content"][0]["text"])
        assert result["isError"] == expected_error, body
        return body

    table = "opennavi_gui_acceptance.gui_grid_workflow"
    query = f"SELECT title FROM {table} WHERE (tenant,id) IN ((0,0),(1,0)) ORDER BY tenant,id"

    def sql(statement):
        return subprocess.check_output([
            "docker", "exec", "opennavi-postgres-test", "psql", "-X", "-At", "-U", "postgres", "-d", "postgres",
            "-v", "ON_ERROR_STOP=1", "-c", statement,
        ], text=True).strip()

    assert rpc("initialize", {"protocolVersion": "2025-11-25"})["serverInfo"]["name"] == "opennavi"
    assert len(rpc("tools/list")["tools"]) == 8
    assert call("open_fixture")["state"]["rowCount"] == 100
    for direction, first in [("asc", ["0", "0"]), ("desc", ["0", "2"])]:
        assert call("sort", column="rank", direction=direction)["state"]["samples"][0]["values"][:2] == first
    for _ in range(3):
        state = call("page", direction="next")["state"]
    assert state["page"] == 4 and all(sample["values"][2] is None for sample in state["samples"]), state
    print("PASS MCP sorting: ASC/DESC and NULL-last in the live OpenNavi window", flush=True)

    assert call("filter", text="gui-", rankOrNull=True)["state"]["samples"][0]["values"][:2] == ["0", "6"]
    state = call("page", direction="next")["state"]
    assert state["samples"][0]["values"][:2] == ["0", "11"] and not state["next"], state
    assert call("page", direction="previous")["state"]["conditions"] == 2
    print("PASS MCP grouped filtering: expected first rows and both page directions", flush=True)

    assert sql(query) == "gui-0\ngui-100", "The fixture must start from the documented baseline"
    call("open_fixture")
    call("stage", row=1, value="mcp-saved-a")
    call("page", direction="next")
    call("stage", row=1, value="mcp-saved-b")
    assert call("page", direction="previous")["state"]["samples"][0]["draftTitle"] == "mcp-saved-a"
    assert call("page", direction="next")["state"]["samples"][0]["draftTitle"] == "mcp-saved-b"
    assert sql(query) == "gui-0\ngui-100"
    call("commit")
    assert sql(query) == "mcp-saved-a\nmcp-saved-b"
    print("PASS MCP cross-page commit: both drafts restored during navigation and then saved", flush=True)

    call("stage", row=1, value="mcp-draft-a")
    call("page", direction="next")
    call("stage", row=1, value="mcp-draft-b")
    sql(f"UPDATE {table} SET title = 'mcp-peer' WHERE tenant=1 AND id=0")
    conflict = call("commit", expected_error=True)
    assert "发生冲突" in conflict["error"] and conflict["state"]["draftRows"] == 2, conflict
    assert conflict["state"]["samples"][0]["draftTitle"] == "mcp-draft-b"
    assert call("page", direction="previous")["state"]["samples"][0]["draftTitle"] == "mcp-draft-a"
    assert sql(query) == "mcp-saved-a\nmcp-peer"
    print("PASS MCP conflict rollback: first row unchanged, concurrent peer value preserved, both drafts retained", flush=True)

    call("discard")
    call("open_fixture")
    call("stage", row=1, value="gui-0")
    call("page", direction="next")
    call("stage", row=1, value="gui-100")
    call("commit")
    assert sql(query) == "gui-0\ngui-100"
    print("PASS MCP conflict recovery: fresh transaction committed and restored fixture baseline", flush=True)


if __name__ == "__main__":
    adapter = Path(__file__).with_name("opennavi-mcp.py")
    with subprocess.Popen([sys.executable, str(adapter), *sys.argv[1:]], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as process:
        try:
            verify(process)
        finally:
            process.stdin.close()
