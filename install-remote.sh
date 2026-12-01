#!/bin/sh
# For another Mac (e.g. a Mac mini running long sessions): shows its Claude Code sessions on the
# Touch Bar of your MacBook over Tailscale, and lets you answer its permission requests there.
# Needs only jq and curl (no build, no python).
#   ./install-remote.sh http://<macbook-tailscale-ip>:47820 <header-file>
#       <header-file>: a copy of the MacBook's ~/.claude/tbc/header (holds the shared token)
#   Optional, for Telegram etc. while the MacBook can't be reached:
#     TBC_WEBHOOK=https://… TBC_WEBHOOK_HEADER=<copy of the MacBook's ~/.claude/tbc/webhook-header> ./install-remote.sh …
#   ./install-remote.sh --uninstall
# On the MacBook, allow this Mac once:  ./install.sh --peer <this Mac's Tailscale IP>
set -e
cd "$(dirname "$0")"
SETTINGS="$HOME/.claude/settings.json"
HOOK_DIR="$HOME/.claude/claudebar"
TBC="$HOME/.claude/tbc"
command -v jq >/dev/null && command -v curl >/dev/null || { echo "Needs jq and curl."; exit 1; }

# Removes our hook groups (and nothing else) from settings.json.
strip='.hooks |= (if . == null then null else with_entries(.value |= [ .[] | select(any(.hooks[]?; (.command // "") | contains("tbc-bridge")) | not) ]) | with_entries(select(.value | length > 0)) end)
       | if .hooks == {} then del(.hooks) else . end'

if [ "$1" = "--uninstall" ]; then
  if [ -f "$SETTINGS" ]; then
    jq "$strip" "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
  fi
  rm -f "$HOOK_DIR/tbc-bridge.sh"; rmdir "$HOOK_DIR" 2>/dev/null || true
  rm -rf "$TBC"
  echo "Touchbar Claude bridge removed from this Mac."
  exit 0
fi

URL="$1"; HEADER="$2"
case "$URL" in http://*:*) ;; *) echo "Usage: $0 http://<macbook-tailscale-ip>:47820 <header-file>"; exit 1 ;; esac
grep -q '^Authorization: Bearer [0-9a-f]\{16,\}$' "$HEADER" 2>/dev/null || { echo "Header file missing or not a token: $HEADER"; exit 1; }

mkdir -p "$HOOK_DIR" "$TBC"; chmod 700 "$TBC"
cp hooks/tbc-bridge.sh "$HOOK_DIR/tbc-bridge.sh"; chmod +x "$HOOK_DIR/tbc-bridge.sh"
OLD_HOOK=$(sed -n 's/^TBC_WEBHOOK=//p' "$TBC/config" 2>/dev/null || true)
WH="${TBC_WEBHOOK:-$OLD_HOOK}"
case "$WH" in ""|https://*) ;; *) echo "TBC_WEBHOOK must be https://"; exit 1 ;; esac
( umask 077
  [ "$HEADER" -ef "$TBC/header" ] || cp "$HEADER" "$TBC/header"   # re-running with the installed copy
  { printf 'TBC_URL=%s\n' "$URL"; [ -n "$WH" ] && printf 'TBC_WEBHOOK=%s\n' "$WH"; } > "$TBC/config"
  if [ -n "${TBC_WEBHOOK_HEADER:-}" ]; then
    grep -q '^X-TBC-Secret: [0-9a-f]\{32,\}$' "$TBC_WEBHOOK_HEADER" || { echo "Not a webhook header file: $TBC_WEBHOOK_HEADER"; exit 1; }
    [ "$TBC_WEBHOOK_HEADER" -ef "$TBC/webhook-header" ] || cp "$TBC_WEBHOOK_HEADER" "$TBC/webhook-header"
  fi )
chmod 600 "$TBC/header" "$TBC/config"; [ -f "$TBC/webhook-header" ] && chmod 600 "$TBC/webhook-header"

[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
# Only the first run backs up: later runs would overwrite the original with an already-installed version.
[ -f "$SETTINGS.tbc-backup" ] || cp "$SETTINGS" "$SETTINGS.tbc-backup"
jq "$strip"'
  | def add(ev; m; arg; to):
      .hooks[ev] = ((.hooks[ev] // []) + [ {hooks: [{type: "command", command: ("\"$HOME/.claude/claudebar/tbc-bridge.sh\" " + arg), timeout: to}]}
                                           + (if m == null then {} else {matcher: m} end) ]);
    add("SessionStart"; null; "event idle"; 5)
  | add("UserPromptSubmit"; null; "event working"; 5)
  | add("PreToolUse"; "*"; "event working"; 5)
  | add("PostToolUse"; "*"; "event working"; 5)
  | add("Notification"; "permission_prompt"; "event waiting"; 5)
  | add("Stop"; null; "event done"; 5)
  | add("SessionEnd"; null; "event end"; 5)
  | add("PermissionRequest"; "*"; "permission"; 600)
  | add("SubagentStart"; null; "event sub+"; 5)
  | add("SubagentStop"; null; "event sub-"; 5)' "$SETTINGS" > "$SETTINGS.tmp"
mv "$SETTINGS.tmp" "$SETTINGS"
echo "Hooks installed in $SETTINGS (backup: $SETTINGS.tbc-backup)"

# Can we reach the MacBook? (An "end" event for a made-up session changes nothing there.)
code=$(printf '{"host":"%s","session":"install-check","state":"end"}' "$(hostname -s)" |
  curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 -m 5 -H @"$TBC/header" -H 'Content-Type: application/json' \
  --data-binary @- "$URL/event" || true)
case "$code" in
  200) echo "MacBook reached: OK" ;;
  401) echo "MacBook reached, but the token doesn't match its ~/.claude/tbc/header." ;;
  000) echo "MacBook not reachable right now (asleep, Tailscale off, firewall, or this Mac not allowed with --peer). Sessions still work as before." ;;
  *) echo "MacBook answered HTTP $code" ;;
esac
