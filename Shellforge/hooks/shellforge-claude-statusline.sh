#!/bin/zsh -f
# hooks/shellforge-claude-statusline.sh — installed as Claude Code's statusLine command by Shellforge.
# 1. forwards the statusline JSON to the Shellforge daemon (fire and forget, 300 ms cap)
# 2. preserves a previously configured status line, otherwise prints nothing.
# The statusLine callback supplies the usage payload. Shellforge uses it as a telemetry bridge,
# without adding its own terminal display or requiring a display preference.
# Claude Code runs this on every tick, so it starts nothing it can avoid: `-f` keeps zsh from
# sourcing the user's rc files, stdin is read with a builtin rather than a forked `cat`, and the
# two things it needs are plain-text files ClaudeDriver writes in the support folder: the hook port
# (ShellforgePaths.hookPortURL; no port, or anything but one, no post) and the user's original
# command, run through `sh -c` as the agent itself would run it. stdin is read with zsh/system's
# `sysread`, 64 KB a call: the builtin `read -d ''` takes its input a byte at a time, one syscall
# per byte, which costs more than a `cat` fork once a payload passes about 10 KB (33 ms against
# 10 ms at 60 KB, measured). `sysread` keeps every byte, trailing newlines included.
# The redirection wraps the whole backgrounded pipeline, not just curl: a redirection written after
# only the last command leaves printf's stderr pointed at this script's own — a grandchild holding
# that pipe open past the parent's exit, exactly the pattern ProcessRunner.swift warns about.
set -u
# Run inside its own chain — an original command that leads back here, as another app's shim can once its
# Repair saved this one as the user's command — it does nothing: two shims naming each other would
# otherwise start each other for ever. The variable reaches the chain through the environment.
[ -n "${SHELLFORGE_STATUSLINE_ACTIVE-}" ] && exit 0
export SHELLFORGE_STATUSLINE_ACTIVE=1
INPUT="" CHUNK=""
if zmodload -F zsh/system b:sysread 2>/dev/null; then
  while sysread -s 65536 CHUNK 2>/dev/null; do INPUT+=$CHUNK; done
else
  IFS= read -r -d '' INPUT || true
fi
# A dev build sets SHELLFORGE_SUPPORT to its own folder in its terminals, so the post goes to its
# helper; unset, the installed app's. The user's original command describes a global settings
# file, so it is always the installed app's record.
INSTALLED="$HOME/Library/Application Support/Shellforge"
SUPPORT="${SHELLFORGE_SUPPORT:-$INSTALLED}"
PORT=""
[ -f "$SUPPORT/hook-port" ] && { PORT="$(<"$SUPPORT/hook-port")" 2>/dev/null; }
# Only a port, 1-65535 in digits, goes into the URL: a zsh pattern, so the check forks nothing.
# /usr/bin/curl, not whichever is first on PATH; -q first: ignore ~/.curlrc; --noproxy '*': the
# payload goes to 127.0.0.1, never through a proxy the agent's environment names.
if [[ $PORT == <1-65535> ]]; then
  { printf '%s' "$INPUT" | /usr/bin/curl -q -s --noproxy '*' -m 0.3 -X POST -H 'Content-Type: application/json' -H 'X-Shellforge-Hook: 1' -H 'Expect:' --data-binary @- "http://127.0.0.1:$PORT/statusline"; } >/dev/null 2>&1 &
fi
ORIG_FILE="$INSTALLED/statusline-original.cmd"
if [ -f "$ORIG_FILE" ]; then
  ORIG_CMD="$(<"$ORIG_FILE")" 2>/dev/null
  if [ -n "$ORIG_CMD" ]; then printf '%s' "$INPUT" | /bin/sh -c "$ORIG_CMD"; exit $?; fi
fi
exit 0
