#!/bin/sh
# Builds Claude Buddy, installs the Claude Code hooks, and (optionally) starts it at login.
#   ./install.sh            build + hooks + launch
#   ./install.sh --login    also start Claude Buddy automatically when you log in
#   ./install.sh --peer 100.x.y.z   also accept events and permission requests from that Mac (its Tailscale IP)
#   ./install.sh --uninstall
# Other Macs whose sessions should show up on this Touch Bar: see install-remote.sh.
set -e
cd "$(dirname "$0")"
HOOK_DIR="$HOME/.claude/claudebar"
SETTINGS="$HOME/.claude/settings.json"
AGENT="$HOME/Library/LaunchAgents/com.touchbarclaude.app.plist"

if [ "$1" = "--uninstall" ]; then
  python3 - "$SETTINGS" remove <<'PY'
import json, sys
p = sys.argv[1]
s = json.load(open(p))
hooks = s.get("hooks", {})
for ev in list(hooks):
    hooks[ev] = [g for g in hooks[ev] if not any(k in h.get("command", "") for h in g.get("hooks", []) for k in ("claudebar-hook", "tbc-bridge"))]
    if not hooks[ev]: del hooks[ev]
if not hooks: s.pop("hooks", None)
if "claudebar" in s.get("statusLine", {}).get("command", ""): s.pop("statusLine")
json.dump(s, open(p, "w"), indent=2)
PY
  launchctl unload "$AGENT" 2>/dev/null || true
  rm -f "$AGENT"; pkill -x ClaudeBuddy || true; pkill -x TouchbarClaude || true
  rm -rf "$HOOK_DIR" "$HOME/.claude/tbc"
  [ -f build/installed-path ] && rm -rf "$(cat build/installed-path)"
  rm -rf "/Applications/Touchbar Claude.app" "$HOME/Applications/Touchbar Claude.app"
  echo "Claude Buddy removed."
  exit 0
fi

LOGIN=0; PEERS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --login) LOGIN=1 ;;
    --peer) shift; PEERS="${PEERS:+$PEERS,}$1" ;;
  esac
  shift
done

./build.sh
APP_PATH="$(cat build/installed-path)"
mkdir -p "$HOOK_DIR"
cp hooks/tbc-bridge.sh "$HOOK_DIR/tbc-bridge.sh"
chmod +x "$HOOK_DIR/tbc-bridge.sh"

# Bridge: a random token (shared with your other Macs, never in the repo) and who may connect.
TBC="$HOME/.claude/tbc"
mkdir -p "$TBC"; chmod 700 "$TBC"
if [ ! -f "$TBC/header" ]; then
  ( umask 077; printf 'Authorization: Bearer %s\n' "$(openssl rand -hex 24)" > "$TBC/header" )
fi
OLD_PEERS=$(sed -n 's/^TBC_PEERS=//p' "$TBC/config" 2>/dev/null)  || true
OTHER=$(grep -v -E '^TBC_(URL|PEERS)=' "$TBC/config" 2>/dev/null || true)   # keep e.g. TBC_WEBHOOK lines
( umask 077; printf 'TBC_URL=http://127.0.0.1:47820\nTBC_PEERS=%s\n%s\n' "${PEERS:-$OLD_PEERS}" "$OTHER" | grep -v '^$' > "$TBC/config" )
cp hooks/claudebar-hook.sh "$HOOK_DIR/claudebar-hook.sh"
chmod +x "$HOOK_DIR/claudebar-hook.sh"
cp hooks/claudebar-statusline.sh "$HOOK_DIR/claudebar-statusline.sh"
chmod +x "$HOOK_DIR/claudebar-statusline.sh"

[ -f "$SETTINGS" ] && [ ! -f "$SETTINGS.claudebar-backup" ] && cp "$SETTINGS" "$SETTINGS.claudebar-backup"   # first run only
python3 - "$SETTINGS" <<'PY'
import json, os, sys
p = sys.argv[1]
s = json.load(open(p)) if os.path.exists(p) else {}
cmd = lambda st: '"$HOME/.claude/claudebar/claudebar-hook.sh" ' + st
wanted = [
    ("SessionStart", None, "idle"),
    ("UserPromptSubmit", None, "working"),
    ("PreToolUse", "*", "working"),
    ("PostToolUse", "*", "working"),
    ("Notification", "permission_prompt", "waiting"),
    ("PermissionRequest", "*", "waiting"),
    ("PostToolUseFailure", "*", "working"),
    ("Stop", None, "done"),
    ("SessionEnd", None, "end"),
]
# Permission requests go to the Touch Bar too (they wait for a tap; Claude's own dialog shows meanwhile).
bridge = '"$HOME/.claude/claudebar/tbc-bridge.sh" permission'
groups = [g for g in s.setdefault("hooks", {}).get("PermissionRequest", []) if not any("tbc-bridge" in h.get("command", "") for h in g.get("hooks", []))]
groups.append({"matcher": "*", "hooks": [{"type": "command", "command": bridge, "timeout": 600}]})
s["hooks"]["PermissionRequest"] = groups
# Subagents starting and stopping (shown as tiny Claudes next to their session).
for ev, arg in (("SubagentStart", "sub+"), ("SubagentStop", "sub-")):
    g = [x for x in s["hooks"].get(ev, []) if not any("tbc-bridge" in h.get("command", "") for h in x.get("hooks", []))]
    g.append({"hooks": [{"type": "command", "command": '"$HOME/.claude/claudebar/tbc-bridge.sh" event ' + arg, "timeout": 5}]})
    s["hooks"][ev] = g
hooks = s.setdefault("hooks", {})
for ev, matcher, st in wanted:
    groups = [g for g in hooks.get(ev, []) if not any("claudebar-hook" in h.get("command", "") for h in g.get("hooks", []))]
    g = {"hooks": [{"type": "command", "command": cmd(st), "timeout": 5}]}
    if matcher: g = {"matcher": matcher, **g}
    groups.append(g)
    hooks[ev] = groups
# Status line: only claim it if you don't already have one (it prints nothing).
if "statusLine" not in s:
    s["statusLine"] = {"type": "command", "command": '"$HOME/.claude/claudebar/claudebar-statusline.sh"'}
elif "claudebar" not in s["statusLine"].get("command", ""):
    print("You already have a statusLine, so plan usage % won't be shown on the Touch Bar.")
json.dump(s, open(p, "w"), indent=2)
print("Hooks installed in", p)
PY

if [ "$LOGIN" = 1 ]; then
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.touchbarclaude.app</string>
  <key>ProgramArguments</key><array><string>$APP_PATH/Contents/MacOS/ClaudeBuddy</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
</dict></plist>
PLIST
  launchctl unload "$AGENT" 2>/dev/null || true
  launchctl load "$AGENT"
  echo "Claude Buddy will start at login."
fi

pkill -x ClaudeBuddy 2>/dev/null || true
pkill -x TouchbarClaude 2>/dev/null || true   # the old name
sleep 0.5
open "$APP_PATH"
echo "Claude Buddy is running. Look at your Touch Bar, or the top of your screen."
