#!/bin/zsh -f
# hooks/shellforge-grok-statusline.sh — installed as Grok Build's [ui.status_line] command by Shellforge.
# 1. forwards the status-line JSON to the Shellforge daemon (300 ms cap): Grok's status line is the
#    only place it reports how full a session's context window is;
# 2. runs the status line the user had before, otherwise prints nothing (Grok then hides the row).
# Same recipe as shellforge-claude-statusline.sh, including why the redirection wraps the whole
# backgrounded pipeline and what it reads from the support folder (GrokDriver writes both files),
# with one difference: Grok kills whatever a status-line script leaves running once it exits
# (25-status-line.md, "Background work does not survive"), so the post runs beside the original
# command but is waited for on every path. curl's -m 0.3 still bounds it, well inside Grok's 10 s
# timeout. ${ITERM_SESSION_ID-} keeps `set -u` from aborting outside iTerm2.
# (The no-`${` rule is for Grok hook commands, which Grok parses; this script is only run by it.)
set -u
# Run inside its own chain — an original command that leads back here, as another app's shim can once its
# Repair saved this one as the user's command — it does nothing: two shims naming each other would
# otherwise start each other for ever. The variable reaches the chain through the environment.
[ -n "${SHELLFORGE_STATUSLINE_ACTIVE-}" ] && exit 0
export SHELLFORGE_STATUSLINE_ACTIVE=1
# Read 64 KB a call with zsh/system's `sysread`, as the Claude shim does, not a byte at a time.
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
# The session id goes into a header: anything but a plain id (a CR/LF could add a header) is sent as
# empty, as shellforge-status does.
SID="${ITERM_SESSION_ID-}"
[[ $SID =~ '^[A-Za-z0-9:._-]{0,128}$' ]] || SID=""
# /usr/bin/curl, not whichever is first on PATH; -q first: ignore ~/.curlrc; --noproxy '*': the
# payload goes to 127.0.0.1, never through a proxy the agent's environment names.
if [[ $PORT == <1-65535> ]]; then
  { printf '%s' "$INPUT" | /usr/bin/curl -q -s --noproxy '*' -m 0.3 -X POST -H 'Content-Type: application/json' -H 'X-Shellforge-Hook: 1' -H "X-Shellforge-iTerm-Session: $SID" -H 'Expect:' --data-binary @- "http://127.0.0.1:$PORT/statusline/grok"; } >/dev/null 2>&1 &
fi
ORIG_FILE="$INSTALLED/grok-statusline-original.cmd"
if [ -f "$ORIG_FILE" ]; then
  ORIG_CMD="$(<"$ORIG_FILE")" 2>/dev/null
  if [ -n "$ORIG_CMD" ]; then printf '%s' "$INPUT" | /bin/sh -c "$ORIG_CMD"; STATUS=$?; wait; exit $STATUS; fi
fi
wait
exit 0
