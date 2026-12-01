#!/bin/sh
# Touchbar Claude bridge hook: sends session events and permission requests to the Touch Bar app,
# on this Mac or on another one over Tailscale.
#   tbc-bridge.sh event <idle|working|waiting|done|end>   fire and forget (for sessions on other Macs)
#   tbc-bridge.sh permission                               PermissionRequest hook: waits for a tap
#   tbc-bridge.sh classify                                 prints "<approvable> <destructive>" (tests)
# Config (written by the installer, never in the repo):
#   ~/.claude/tbc/config   TBC_URL=http://<macbook>:47820
#   ~/.claude/tbc/header   Authorization: Bearer <token>   (a file, so the token never shows in `ps`)
# Prints nothing unless the Touch Bar answered, so Claude's own dialog always stays the fallback.

dir="$HOME/.claude/tbc"
JQ=$(command -v jq) || exit 0
input=$(cat)
j() { printf '%s' "$input" | "$JQ" -r "$1" 2>/dev/null; }

tool=$(j '.tool_name // ""')
case "$tool" in
  Bash) detail=$(j '.tool_input.command // ""') ;;
  Edit|Write|MultiEdit) detail=$(j '.tool_input.file_path // ""') ;;
  NotebookEdit) detail=$(j '.tool_input.notebook_path // ""') ;;
  *) detail="" ;;
esac

# Only what the bar can show in full may be approved there. Anything risky goes to the Claude app.
classify() {
  destructive=0; approvable=0
  if [ "$tool" = Bash ] && printf '%s' "$detail" | grep -Eiq \
    '(^|[;&|(`"'\''=[:space:]/])(sudo|rm|rmdir|mv|dd|mkfs|shred|truncate|chmod|chown|kill|killall|pkill|launchctl|diskutil|security|defaults|crontab|osascript|eval|exec|ssh|scp|rsync|xargs|sh|bash|zsh)([[:space:]"'\'';|&)]|$)|git[[:space:]]+(push|reset|clean|rebase|filter-branch|branch[[:space:]]+-D|checkout[[:space:]]+--|restore)|--force|--hard|--delete|(^|[[:space:]])-[a-zA-Z]*f[a-zA-Z]*([[:space:]]|$)|drop[[:space:]]+(table|database|schema)|delete|destroy|terminate|deploy|publish|release|kubectl|terraform|aws[[:space:]]|gcloud|az[[:space:]]|gh[[:space:]]|npm[[:space:]]+publish|curl[^|]*\|[[:space:]]*(sh|bash|zsh)|>[[:space:]]*/'; then
    destructive=1
  fi
  complex=0
  case "$detail" in *"
"*|*";"*|*"&&"*|*"||"*|*'$('*|*'`'*) complex=1 ;; esac
  case "$tool" in Bash|Edit|Write|MultiEdit|NotebookEdit) known=1 ;; *) known=0 ;; esac
  [ "$known" = 1 ] && [ -n "$detail" ] && [ "$destructive" = 0 ] && [ "$complex" = 0 ] && approvable=1
}

mode="$1"
if [ "$mode" = classify ]; then classify; echo "$approvable $destructive"; exit 0; fi

[ -f "$dir/config" ] && [ -f "$dir/header" ] || exit 0
TBC_URL=$(sed -n 's/^TBC_URL=//p' "$dir/config" | head -1)
[ -n "$TBC_URL" ] || exit 0

cwd=$(j '.cwd // ""')
top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)
project=$(basename "${top:-${cwd:-?}}")
sid=$(j '.session_id // ""')
host=$(hostname -s)

if [ "$mode" = event ]; then
  state="$2"
  ctx=null
  transcript=$(j '.transcript_path // ""')
  if [ "$state" != end ] && [ -f "$transcript" ]; then
    # Context in use = the last reply's input incl. cache (same number Claude Code shows).
    ctx=$(tail -n 60 "$transcript" | "$JQ" -s '[.[] | .message.usage? // empty] | last
      | if . == null then null else ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)) end' 2>/dev/null)
    [ -n "$ctx" ] || ctx=null
  fi
  body=$("$JQ" -nc --arg h "$host" --arg s "$sid" --arg p "$project" --arg st "$state" --arg t "$tool" --argjson c "$ctx" \
    '{host:$h, session:$s, project:$p, state:$st, tool:$t, ctx:$c}')
  ( printf '%s' "$body" | curl -s --connect-timeout 1 -m 3 -H @"$dir/header" -H 'Content-Type: application/json' -H 'Expect:' \
      --data-binary @- "$TBC_URL/event" ) >/dev/null 2>&1 &
  exit 0
fi

if [ "$mode" = permission ]; then
  # Files inside the project are shown relative to it (the bar names the project), so they fit.
  case "$tool" in Edit|Write|MultiEdit|NotebookEdit)
    if [ -n "$top" ]; then case "$detail" in "$top"/*) detail=${detail#"$top"/} ;; esac; fi ;;
  esac
  classify
  body=$("$JQ" -nc --arg h "$host" --arg s "$sid" --arg p "$project" --arg t "$tool" --arg d "$detail" \
    --argjson a "$approvable" --argjson x "$destructive" \
    '{host:$h, session:$s, project:$p, tool:$t, detail:$d, approvable:($a == 1), destructive:($x == 1)}')
  # Unreachable (lid closed, away, app quit): fails within ~1 s and Claude's own dialog carries on.
  answer=$(printf '%s' "$body" | curl -s --connect-timeout 1 -m 590 -H @"$dir/header" -H 'Content-Type: application/json' -H 'Expect:' \
    --data-binary @- "$TBC_URL/permission" 2>/dev/null)
  case "$answer" in
    allow)
      # Checked again here: the bar can never approve what this Mac considers risky.
      [ "$approvable" = 1 ] && echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}' ;;
    deny)
      echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Abgelehnt über die Touchbar"}}}' ;;
  esac
  exit 0
fi
exit 0
