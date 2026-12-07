#!/usr/bin/env python3
"""Nucleus Blast · read-only check against an open Logic Pro project.

Usage: check.py <binary> [tool name]
Starts the server, calls every read command and checks the shape of each reply. It changes nothing in the PROJECT.
Two reads open and close one of Logic's list windows (markers, tempos), and `library {}` shows the Library for a moment
when it is hidden: do not run it while someone is working in Logic. Exit code 0 when every check passes. Run it again
after each change of the code, on each Mac and each version of Logic."""
import json, os, select, subprocess, sys, time

binary = sys.argv[1]
tool = sys.argv[2] if len(sys.argv) > 2 else "logic"
p = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, cwd="/tmp")
n = [0]

def rpc(method, params=None, timeout=90):
    n[0] += 1
    p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": n[0], "method": method, "params": params or {}}) + "\n").encode())
    p.stdin.flush()
    end = time.time() + timeout
    while time.time() < end:
        if p.poll() is not None:
            return {"dead": p.returncode}
        r, _, _ = select.select([p.stdout], [], [], 0.5)
        if r:
            line = p.stdout.readline()
            if line.strip():
                o = json.loads(line)
                if o.get("id") == n[0]:
                    return o
    return {"timeout": True}

def call(command, params=None):
    o = rpc("tools/call", {"name": tool, "arguments": {"command": command, "params": params or {}}})
    if "dead" in o:
        print(f"💀 the server stopped (code {o['dead']}) during '{command}': check interrupted")
        sys.exit(2)
    r = o.get("result", {})
    text = " ".join((c.get("text") or "") for c in (r.get("content") or []))
    try:
        return json.loads(text), bool(r.get("isError"))
    except Exception:
        return {"raw": text or json.dumps(o)[:300]}, True

init = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "nucleus-check", "version": "1"}})
p.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n'); p.stdin.flush()
info = init.get("result", {}).get("serverInfo", {})
tools = rpc("tools/list").get("result", {}).get("tools", [])
print(f"server: {info.get('name')} {info.get('version')} · tools: {[t['name'] for t in tools]} · description: {sum(len(t.get('description') or '') for t in tools)} characters")

# (commande, paramètres, clés attendues dans la réponse, erreur acceptée à la place d'un succès)
# Plusieurs erreurs acceptées se séparent par « | » : la réponse dépend alors de ce que Logic affiche (volet masqué…).
CHECKS = [
    ("health", {}, ["ready", "logic_version", "accessibility_permission"], None),
    ("project", {}, ["name", "tempo", "tracks_visible"], None),
    ("tracks", {}, ["count", "tracks"], None),
    ("select", {}, ["regions"], None),
    ("marker", {"action": "list"}, ["markers", "count"], None),
    ("tempo_event", {}, ["events"], None),
    ("cycle", {}, ["cycle_on"], None),
    ("tempo", {}, ["bpm"], None),
    ("undo", {}, ["next"], "undo_state_unknown"),
    ("find", {"query": "bounce in place", "limit": 2}, ["results"], None),
    ("menu_list", {}, ["entries"], None),
    ("menu_list", {"path": "File > Export"}, ["entries"], None),
    ("dialog", {}, ["open"], None),
    ("panel", {"name": "Mixer"}, ["shown"], None),
    ("region_get", {}, ["params"], "no_region_selected|inspector_not_found"),  # Logic 13 gives the second one: Inspector hidden, or no region selected
    ("sends", {"track": 0}, ["sends"], "mixer_not_visible"),
    ("output", {"track": 0}, ["output"], "mixer_not_visible"),
    ("fader", {"track": 0}, ["db"], "mixer_not_visible"),
    ("automation_mode", {"track": 0}, ["mode"], "mixer_not_visible"),
    ("mute", {"track": 0}, ["on"], "strip_not_found"),
    ("key_command", {"name": "Go to Position…"}, ["command"], None),
    ("help", {}, ["domains", "count"], None),
    ("help", {"command": "bounce"}, ["usage"], None),
    ("help", {"command": "presets"}, ["usage"], None),            # ancien nom d'une commande : l'alias répond
    ("control_bar", {}, ["controls"], None),
    ("record", {}, ["recording", "armed_tracks"], None),
    ("arm", {"track": 0}, ["on"], "strip_not_found"),
    ("set", {"track": 0, "slot": 0, "param": "x", "value": 1}, [], "confirmation_required"),
    ("mute", {"track": 0, "on": True}, [], "confirmation_required"),
    ("track_delete", {"index": 0}, [], "confirmation_required"),
    ("fadr", {}, [], "unknown_command"),
    # Ajouts du 11/11 (vue d'ensemble, analyse, audit, bibliothèque, recettes)
    ("transport", {}, ["playing", "position"], None),
    ("mixer", {}, ["strips", "count"], "mixer_not_visible"),
    ("control_bar", {"name": "Autopunch"}, ["on"], "state_unreadable"),
    ("midi", {}, ["our_port", "destinations"], None),
    ("project_audit", {"markers": False}, ["status", "findings", "cleanup"], None),
    ("project_cleanup", {"markers": False}, ["steps", "count"], None),
    ("project_cleanup", {"action": "apply", "step": "clear_solo"}, [], "confirmation_required"),
    ("export_tracks", {"folder": "/tmp", "dry_run": True}, ["tracks", "ready", "warnings"], None),
    # Logic 12 : la Bibliothèque en colonnes (columns) ; Logic 13 : le Browser à étiquettes (tags). « a|b » = l'une ou l'autre.
    ("library", {}, ["columns|tags"], "no_track_selected"),
    ("library", {"scan": "disk"}, ["patches_on_disk", "roots"], None),
    ("audio_analyze", {"path": "/tmp/nucleus-check-absent.wav"}, [], "file_not_found"),
    ("arm", {"track": 0, "only": True}, [], "confirmation_required"),
    ("help", {"topic": "recipes"}, ["recipes", "count"], None),
    ("help", {"topic": "recipes", "recipe": "bounce_ready"}, ["steps"], None),
    ("help", {"topic": "recipes", "recipe": "suno_to_logic"}, ["steps"], None),
    ("help", {"topic": "operations"}, ["count", "domains", "rule"], None),
    ("help", {"command": "import_stems"}, ["usage"], None),
    ("region_notes", {"region": "nucleus-check-absent-region"}, [], "region_not_found|user_busy"),
    ("audio_analyze", {"path": "/tmp/nucleus-check-absent.wav", "reference": "/tmp/nucleus-check-absent-2.wav"}, [], "file_not_found"),
    ("import_stems", {"path": "/tmp/nucleus-check-absent-stems", "dry_run": True}, [], "file_not_found"),
    ("trace", {"limit": 3}, ["calls"], None),
]
failed = 0
for command, params, keys, accepted in CHECKS:
    t0 = time.time()
    o, is_error = call(command, params)
    dt = time.time() - t0
    if is_error or o.get("success") is False:
        ok = accepted is not None and o.get("error") in accepted.split("|")
        note = f"error {o.get('error')}" + ("" if ok else f": {str(o.get('hint') or o.get('raw'))[:110]}")
    else:
        missing = [k for k in keys if not any(alt in o for alt in k.split("|"))]
        ok = not missing and accepted != "unknown_command"
        note = "ok" if ok else f"missing keys: {missing}"
    failed += 0 if ok else 1
    print(f"{'✅' if ok else '❌'} {command:<18} {json.dumps(params, ensure_ascii=False)[:42]:<44} {dt:5.1f} s  {note}")
# Ressources MCP : listées, et l'une d'elles lue.
res = rpc("resources/list").get("result", {}).get("resources", [])
read = rpc("resources/read", {"uri": "logic://transport"}).get("result", {}).get("contents", [{}])
try:
    read_ok = "playing" in json.loads(read[0].get("text") or "{}")
except Exception:
    read_ok = False
for label, good in [(f"resources/list ({len(res)})", len(res) >= 17), ("resources/read logic://transport", read_ok)]:
    failed += 0 if good else 1
    print(f"{'✅' if good else '❌'} {label}")
p.terminate()
total = len(CHECKS) + 2
print(f"{total - failed} / {total} checks passed")
sys.exit(1 if failed else 0)
