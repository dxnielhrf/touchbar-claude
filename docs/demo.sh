#!/bin/sh
# Renders the screenshots and GIFs in docs/images from made-up sessions (no real sessions shown).
# Needs: Touchbar Claude running, ffmpeg. Usage: sh docs/demo.sh
set -e
cd "$(dirname "$0")/images"
U=http://127.0.0.1:47820
APP=com.touchbarclaude.app
post() { curl -s -o /dev/null -H @"$HOME/.claude/tbc/header" -H 'Content-Type: application/json' -d "$2" "$U/$1"; }
ev() { post event "$1"; }
ask() { ( post permission "$1" & ) ; }   # stays open until the scene is reset
ids="demo-shop demo-api demo-ui demo-seo demo-blog demo-mail demo-q demo-sub demo-x1 demo-x2 demo-x3 demo-x4 demo-x5 demo-x6 demo-x7 demo-x8 demo-off"
reset() {
  defaults write $APP demoOpen -bool NO; defaults write $APP demoPage -int 0; defaults write $APP demoMic -bool NO
  pkill -f "$U/permission" 2>/dev/null || true
  for i in $ids; do ev "{\"host\":\"Mac-mini\",\"session\":\"$i\",\"state\":\"end\"}"; ev "{\"host\":\"MacBook\",\"session\":\"$i\",\"state\":\"end\"}"; ev "{\"host\":\"offline-mini\",\"session\":\"$i\",\"state\":\"end\"}"; done
  sleep 1
}
png() { sleep "${2:-1.5}"; screencapture -b "$1.png"; }
gif() {   # name, seconds
  sleep 1.5; d=$(mktemp -d); n=$(( $2 * 10 ))
  i=0; while [ $i -lt $n ]; do screencapture -b "$d/f$(printf %03d $i).png"; i=$((i+1)); sleep 0.08; done
  ffmpeg -loglevel error -y -framerate 10 -i "$d/f%03d.png" -vf "scale=1004:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=64[p];[b][p]paletteuse" "$1.gif"
  cp "$d/f000.png" "$1.png"; rm -r "$d"
}

defaults write $APP demo -bool YES
sleep 1; reset

# 1 Overview: this Mac (orange) and the Mac mini (blue), hats per chat, context bars, a sub-chat
ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"working","tool":"Edit","ctx":82000}'
ev '{"host":"Mac-mini","session":"demo-seo","project":"SEO-Report","state":"working","tool":"Bash","ctx":171000}'
ev '{"host":"Mac-mini","session":"demo-api","project":"API-Migration","state":"working","tool":"Read","ctx":40000,"parent":"demo-seo"}'
ev '{"host":"MacBook","session":"demo-blog","project":"Blogartikel","state":"idle","ctx":12000}'
gif overview 3

# 2 Permission: red bubble, red "!" hopping
reset
ev '{"host":"Mac-mini","session":"demo-seo","project":"SEO-Report","state":"working","tool":"Bash"}'
ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"working","tool":"Edit"}'
ask '{"host":"Mac-mini","session":"demo-seo","project":"SEO-Report","tool":"Bash","detail":"npm install stripe","approvable":true,"destructive":false}'
gif permission 3

# 3 The request opened: Nein / Ja
defaults write $APP demoOpen -bool YES; png approval 2

# 4 A risky one: only Nein / In App, shown in red
reset
ev '{"host":"Mac-mini","session":"demo-seo","project":"SEO-Report","state":"working","tool":"Bash"}'
ask '{"host":"Mac-mini","session":"demo-seo","project":"SEO-Report","tool":"Bash","detail":"rm -rf build/ dist/","approvable":false,"destructive":true}'
sleep 1; defaults write $APP demoOpen -bool YES; png approval-risky 2

# 5 A question in the chat: blue bubble, blue "?"
reset
ev '{"host":"Mac-mini","session":"demo-q","project":"Blindspot-Pass Website","state":"asking"}'
ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"working","tool":"Edit"}'
gif question 3
# ...and after 30 s it steps back into the row
sleep 30; png question-quiet 0.5

# 6 Subagents: tiny Claudes at the feet of their session
reset
ev '{"host":"Mac-mini","session":"demo-sub","project":"Recherche","state":"working","tool":"Task","ctx":64000}'
ev '{"host":"Mac-mini","session":"demo-sub","state":"sub+"}'; ev '{"host":"Mac-mini","session":"demo-sub","state":"sub+"}'; ev '{"host":"Mac-mini","session":"demo-sub","state":"sub+"}'
ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"working","tool":"Edit"}'
ev '{"host":"MacBook","session":"demo-shop","state":"sub+"}'; ev '{"host":"MacBook","session":"demo-shop","state":"sub+"}'
gif subagents 3

# 7 Sub-chats behind their parent, a Mac that is offline (grey)
reset
ev '{"host":"Mac-mini","session":"demo-seo","project":"SEO-Report","state":"working","tool":"Bash"}'
ev '{"host":"Mac-mini","session":"demo-api","project":"Keywords","state":"working","tool":"Read","parent":"demo-seo"}'
ev '{"host":"Mac-mini","session":"demo-ui","project":"Backlinks","state":"working","tool":"WebFetch","parent":"demo-seo"}'
ev '{"host":"offline-mini","session":"demo-off","project":"Nachtlauf","state":"working","tool":"Bash"}'
ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"idle"}'
png subchats 2

# 8 Done: the flag waves for 45 s, then he just stands there
reset
ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"working","tool":"Edit"}'
sleep 1; ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"done"}'
gif done 4

# 9 Many sessions: the row ends in "+N" (tap pages on)
reset
for i in 1 2 3 4 5 6 7 8; do ev "{\"host\":\"Mac-mini\",\"session\":\"demo-x$i\",\"project\":\"Projekt $i\",\"state\":\"working\",\"tool\":\"Bash\"}"; done
ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"working","tool":"Edit"}'
ev '{"host":"MacBook","session":"demo-blog","project":"Blogartikel","state":"working","tool":"Read"}'
ev '{"host":"Mac-mini","session":"demo-mail","project":"Newsletter","state":"working","tool":"Write"}'
ev '{"host":"Mac-mini","session":"demo-ui","project":"Landingpage","state":"working","tool":"Edit"}'
png many 2

# 10 Dictation running: the mic key turns blue like Claude's own
reset
ev '{"host":"MacBook","session":"demo-shop","project":"Shop Relaunch","state":"idle"}'
defaults write $APP demoMic -bool YES; png dictation 1.5

# 11 Commands page (most used first) and the stats page behind the ring
defaults write $APP demoMic -bool NO
defaults write $APP demoPage -int 1; png page-commands 2
defaults write $APP demoPage -int 2; png page-stats 2

reset
defaults write $APP demo -bool NO
echo "Done: $(ls | wc -l | tr -d ' ') files in docs/images"
