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

# Does Claude wait for your answer in the chat? A question dialog (AskUserQuestion) now, or the turn
# that just ended asks you something (its last text ends with "?", or a wrap-up with a question).
asks() {
  [ "$tool" = AskUserQuestion ] && { echo 1; return; }
  t=$(j '.transcript_path // ""')
  [ -f "$t" ] || { echo 0; return; }
  tail -n 60 "$t" | "$JQ" -rs '
    . as $all
    | ([range(length)] | map(select($all[.].type == "user" and (($all[.].message.content | type) == "string"
        or ([$all[.].message.content[]? | select(.type? == "text")] | length > 0)))) | last // -1) as $i
    | [ $all[($i + 1):][] | select(.type == "assistant") ] as $a
    | ($a | map(.message.content[]?) ) as $blocks
    | ([$blocks[] | select(.type? == "tool_use" and ((.name == "AskUserQuestion") or ((.name | endswith("wrap_up")) and (.input.ask? // "") != "")))] | length > 0) as $tool
    | ([$blocks[] | select(.type? == "text") | .text] | last // "" | split("\n") | map(select(test("\\S"))) | last // ""
       | test("\\?(\\s|\\*|$)")) as $q
    | if $tool or $q then 1 else 0 end' 2>/dev/null || echo 0
}

# Background tasks of a session still running (Bash run_in_background, background agents): started ids
# ("backgroundTaskId") minus finished ones ("<task-id>…</task-id>" notifications). The turn may be over.
bgcount() {
  [ -f "$1" ] || { echo 0; return; }
  grep -o '"backgroundTaskId":"[A-Za-z0-9_-]*"' "$1" | sed 's/.*:"//; s/"$//' | sort -u > "${TMPDIR:-/tmp}/tbc-bg-s.$$"
  grep -o '<task-id>[A-Za-z0-9_-]*</task-id>' "$1" | sed 's/<[^>]*>//g' | sort -u > "${TMPDIR:-/tmp}/tbc-bg-d.$$"
  comm -23 "${TMPDIR:-/tmp}/tbc-bg-s.$$" "${TMPDIR:-/tmp}/tbc-bg-d.$$" | wc -l | tr -d ' '
  rm -f "${TMPDIR:-/tmp}/tbc-bg-s.$$" "${TMPDIR:-/tmp}/tbc-bg-d.$$"
}

# Fallback notification (n8n -> Telegram), only from a Mac whose Touch Bar app can't be reached.
# Needs TBC_WEBHOOK (https) in config and ~/.claude/tbc/webhook-header ("X-TBC-Secret: ..."). Never sends command text.
webhook() {
  url=$(sed -n 's/^TBC_WEBHOOK=//p' "$dir/config" 2>/dev/null | head -1)
  case "$url" in https://*) ;; *) return 0 ;; esac
  [ -f "$dir/webhook-header" ] || return 0
  kind=$1; mins=null
  case "$kind" in waiting) kind=permission ;; asking) kind=question ;; esac
  if [ "$kind" = done ]; then
    # Minutes since your last prompt; short turns aren't worth a message.
    start=$(tail -n 400 "$transcript" 2>/dev/null | "$JQ" -rs '[.[] | select(.type == "user" and ((.message.content | type) == "string")) | .timestamp] | last // empty' 2>/dev/null)
    [ -n "$start" ] || return 0
    s=$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "${start%%.*}" +%s 2>/dev/null) || return 0
    mins=$(( ($(date +%s) - s) / 60 ))
    [ "$mins" -ge 2 ] || return 0
  fi
  "$JQ" -nc --arg k "$kind" --arg p "$project" --arg h "$host" --argjson m "$mins" \
    '{kind:$k, project:$p, host:$h} + (if $m == null then {} else {minutes:$m} end)' |
    curl -s -o /dev/null -m 8 -H @"$dir/webhook-header" -H 'Content-Type: application/json' --data-binary @- "$url"
}

mode="$1"
if [ "$mode" = bg ]; then bgcount "$(j '.transcript_path // ""')"; exit 0; fi
if [ "$mode" = classify ]; then classify; echo "$approvable $destructive"; exit 0; fi
if [ "$mode" = asks ]; then asks; exit 0; fi

[ -f "$dir/config" ] && [ -f "$dir/header" ] || exit 0
TBC_URL=$(sed -n 's/^TBC_URL=//p' "$dir/config" | head -1)
[ -n "$TBC_URL" ] || exit 0

cwd=$(j '.cwd // ""')
top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)
project=$(basename "${top:-${cwd:-?}}")
# The chat's own title (as in the Claude app's sidebar) beats the folder name ("scratch-2026-…").
tp=$(j '.transcript_path // ""')
if [ -f "$tp" ]; then
  title=$(grep -F '"custom-title"' "$tp" | tail -n 1 | "$JQ" -r '.customTitle // empty' 2>/dev/null)
  [ -n "$title" ] && project=$title
fi
sid=$(j '.session_id // ""')
host=$(hostname -s)

if [ "$mode" = event ]; then
  state="$2"
  # Waiting for your answer in the chat (not a permission): its own state on the bar.
  if [ "$state" = done ] || { [ "$state" = working ] && [ "$tool" = AskUserQuestion ]; }; then
    [ "$(asks)" = 1 ] && state=asking
  fi
  ctx=null
  transcript=$(j '.transcript_path // ""')
  if [ "$state" != end ] && [ -f "$transcript" ]; then
    # Context in use = the last reply's input incl. cache (same number Claude Code shows).
    ctx=$(tail -n 60 "$transcript" | "$JQ" -s '[.[] | .message.usage? // empty] | last
      | if . == null then null else ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)) end' 2>/dev/null)
    [ -n "$ctx" ] || ctx=null
  fi
  # A sub-chat (started by another session) names its parent in the transcript's first line.
  parent=""
  [ -f "$transcript" ] && parent=$(head -n 1 "$transcript" | "$JQ" -r 'select(.type == "derived-from") | .sessions[0].id // empty' 2>/dev/null)
  bg=0; [ "$state" != end ] && bg=$(bgcount "$transcript")
  body=$("$JQ" -nc --arg h "$host" --arg s "$sid" --arg p "$project" --arg st "$state" --arg t "$tool" --argjson c "$ctx" --arg pa "$parent" \
    --argjson bg "${bg:-0}" '{host:$h, session:$s, project:$p, state:$st, tool:$t, ctx:$c, parent:$pa, bg:$bg}')
  (
    if ! printf '%s' "$body" | curl -sf -o /dev/null --connect-timeout 1 -m 3 -H @"$dir/header" -H 'Content-Type: application/json' -H 'Expect:' \
        --data-binary @- "$TBC_URL/event"; then
      # The Touch Bar Mac can't be reached (asleep, away): tell the phone directly, if a webhook is set up.
      case "$state" in waiting|asking|done) webhook "$state" ;; esac
    fi
  ) >/dev/null 2>&1 &
  exit 0
fi

if [ "$mode" = permission ]; then
  exec 2>/dev/null   # no job-control noise when we hang up on curl
  # Files inside the project are shown relative to it (the bar names the project), so they fit.
  case "$tool" in Edit|Write|MultiEdit|NotebookEdit)
    base=${top:-$cwd}
    if [ -n "$base" ]; then case "$detail" in "$base"/*) detail=${detail#"$base"/} ;; esac; fi ;;
  esac
  classify
  body=$("$JQ" -nc --arg h "$host" --arg s "$sid" --arg p "$project" --arg t "$tool" --arg d "$detail" \
    --argjson a "$approvable" --argjson x "$destructive" \
    '{host:$h, session:$s, project:$p, tool:$t, detail:$d, approvable:($a == 1), destructive:($x == 1)}')
  # Claude's own dialog shows at the same time. Once it is answered there (allowed and run, or denied),
  # the tool's result lands in the transcript: then we hang up, the bar drops the request, and a late
  # tap on the bar can't change anything. The hook gets no tool id, so find the pending tool_use by
  # name + input (the newest one without a result yet).
  transcript=$(j '.transcript_path // ""')
  inp=$(printf '%s' "$input" | "$JQ" -c '.tool_input // {}' 2>/dev/null)
  find_id() {
    [ -f "$transcript" ] || return 0
    tail -n 200 "$transcript" | "$JQ" -rs --arg n "$tool" --argjson i "${inp:-null}" '
      ([.[] | select(.type == "user") | .message.content[]? | select(.type? == "tool_result") | .tool_use_id]) as $done
      | [.[] | select(.type == "assistant") | .message.content[]? | select(.type? == "tool_use" and .name == $n and .input == $i)
         | .id | select(. as $x | $done | index($x) | not)] | last // empty' 2>/dev/null
  }
  answered() { tail -n 60 "$transcript" 2>/dev/null | grep -F "\"tool_use_id\":\"$1\"" | grep -q '"tool_result"'; }
  out=$(mktemp -t tbc) || exit 0
  # Unreachable (lid closed, away, app quit): fails within ~1 s and Claude's own dialog carries on.
  printf '%s' "$body" | curl -s --connect-timeout 1 -m 590 -H @"$dir/header" -H 'Content-Type: application/json' -H 'Expect:' \
    --data-binary @- "$TBC_URL/permission" > "$out" 2>/dev/null &
  cpid=$!
  tuid=""
  while kill -0 "$cpid" 2>/dev/null; do
    sleep 1
    [ -n "$tuid" ] || tuid=$(find_id)
    if [ -n "$tuid" ] && answered "$tuid"; then
      kill "$cpid" 2>/dev/null; rm -f "$out"
      # Denied in the dialog: Claude stops the turn without a Stop hook, so say it here.
      if tail -n 60 "$transcript" 2>/dev/null | grep -F "\"tool_use_id\":\"$tuid\"" | grep -q '"is_error":true'; then
        printf '%s' "$input" | sh "$0" event idle
        [ -x "$HOME/.claude/claudebar/claudebar-hook.sh" ] && printf '%s' "$input" | "$HOME/.claude/claudebar/claudebar-hook.sh" idle
      fi
      exit 0
    fi
  done
  wait "$cpid" 2>/dev/null
  answer=$(cat "$out"); rm -f "$out"
  # The bar answered, but the dialog may have been answered in the same second: the dialog wins.
  [ -n "$tuid" ] || tuid=$(find_id)
  [ -n "$tuid" ] && answered "$tuid" && exit 0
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
