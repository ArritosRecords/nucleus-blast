"""Schema preview of Nucleus Blast for Linux hosts (the build listed on Glama).

Nucleus Blast drives Logic Pro through macOS Accessibility, so it only runs on a Mac. This small stdio server lets a
directory or an inspector running on Linux see the real tool definition and read the real help, and nothing more:

- `initialize`, `tools/list` and `resources/list` return what the Mac server returns;
- `logic` with `help` returns the Mac server's help (all commands, each command, the recipes);
- `logic://commands` and `logic://recipes` can be read;
- every other command or resource answers `success: false` and says a Mac with Logic Pro is needed.

It never claims `verified: true` and it controls nothing. The answers come from `glama_preview.json`, captured from
the Mac server of the same version. Python 3.9 or later, standard library only:

    python3 Tools/glama_preview.py
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(HERE, "glama_preview.json"), encoding="utf-8") as f:
    SNAP = json.load(f)

NEEDS_MAC = ("This is the schema preview of Nucleus Blast, running without macOS. Nucleus Blast drives Logic Pro on a Mac "
             "through macOS Accessibility: install it on a Mac with Logic Pro 13 or 12.3 to run this command. "
             "help {} works here.")


def text_result(payload, is_error):
    return {"content": [{"type": "text", "text": json.dumps(payload, sort_keys=True, separators=(",", ":"))}],
            "isError": is_error}


def help_key(params):
    if not params:
        return ""
    if set(params) == {"command"}:
        return "command:" + str(params["command"])
    if params.get("topic") == "recipes" and set(params) <= {"topic", "recipe"}:
        return "recipe:" + str(params["recipe"]) if "recipe" in params else "topic:recipes"
    return None


def call_tool(params):
    if params.get("name") != "logic":
        return None, {"code": -32602, "message": "Unknown tool: " + str(params.get("name"))}
    args = params.get("arguments") or {}
    command = args.get("command")
    sub = args.get("params") or {}
    if command == "help":
        key = help_key(sub)
        if key is not None and key in SNAP["help"]:
            return SNAP["help"][key], None
        return text_result({"command": "help", "error": "not_in_preview", "success": False, "tool": "logic",
                            "verified": False, "hint": "this preview answers help {}, help {command: '<name>'}, "
                            "help {topic: 'recipes'} and help {topic: 'recipes', recipe: '<id>'}"}, True), None
    return text_result({"command": command, "error": "needs_macos", "hint": NEEDS_MAC, "success": False,
                        "tool": "logic", "verified": False}, True), None


def handle(msg):
    method = msg.get("method")
    params = msg.get("params") or {}
    if method == "initialize":
        result = dict(SNAP["initialize"])
        asked = params.get("protocolVersion")
        if asked in ("2024-11-05", "2025-03-26", "2025-06-18"):
            result["protocolVersion"] = asked
        return result, None
    if method == "ping":
        return {}, None
    if method == "tools/list":
        return {"tools": SNAP["tools"]}, None
    if method == "tools/call":
        return call_tool(params)
    if method == "resources/list":
        return {"resources": SNAP["resources"]}, None
    if method == "resources/templates/list":
        return {"resourceTemplates": []}, None
    if method == "resources/read":
        uri = params.get("uri")
        if uri in SNAP["static_resources"]:
            return SNAP["static_resources"][uri], None
        return None, {"code": -32002, "message": "Resource needs a Mac with Logic Pro: " + str(uri)}
    return None, {"code": -32601, "message": "Method not found: " + str(method)}


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            reply = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}}
            sys.stdout.write(json.dumps(reply) + "\n")
            sys.stdout.flush()
            continue
        if "id" not in msg:
            continue
        result, error = handle(msg)
        reply = {"jsonrpc": "2.0", "id": msg["id"]}
        if error is not None:
            reply["error"] = error
        else:
            reply["result"] = result
        sys.stdout.write(json.dumps(reply) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
