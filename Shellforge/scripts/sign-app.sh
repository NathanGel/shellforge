#!/bin/zsh
# Shellforge/scripts/sign-app.sh <app> <identity> — signs a built Shellforge.app as a release is
# signed: every piece of code with the hardened runtime, as iTerm2's Deployment configuration does
# (ENABLE_HARDENED_RUNTIME), and the app with iTerm2's entitlements. make-app.sh runs it; run it by
# hand only on a copy, never on the installed app. "-" signs ad hoc.
#
# The entitlements are iTerm2.entitlements, which iTerm2 ships under the hardened runtime:
# - camera, microphone, contacts, calendars, location and photos are there for the programs run in
#   the terminal. macOS asks on the terminal's behalf, and a hardened app without the entitlement
#   is refused outright, so without them `ffmpeg -f avfoundation`, `imagesnap` or a script
#   reading contacts would fail in Shellforge.
# - Apple Events, for the same reason: `osascript` in the terminal asks as the terminal.
# - JIT, kept as iTerm2 has it.
# Two are left out: the application group and keychain group name Apple's iTerm2 team, which no
# other certificate has.
#
# One is added: disable-library-validation. Library validation lets a hardened app load only code
# signed by its own team, and Shellforge's certificate has no team (it is not Apple-issued), so
# with it the app could not load its own frameworks. The hardened runtime still ignores
# DYLD_INSERT_LIBRARIES and the other DYLD_* variables, which is what keeps code out.
set -euo pipefail
APP="${1:?usage: sign-app.sh <app> <identity>}"
IDENTITY="${2:?usage: sign-app.sh <app> <identity>}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

die() { print -u2 "sign-app: $*"; exit 1; }
[[ -d "$APP/Contents" ]] || die "$APP is not an app bundle"

ENTITLEMENTS="$(mktemp -t shellforge-entitlements).plist"
trap 'rm -f "$ENTITLEMENTS"' EXIT
cp "$ROOT/iTerm2.entitlements" "$ENTITLEMENTS"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "$ENTITLEMENTS" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Delete :keychain-access-groups' "$ENTITLEMENTS" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.cs.disable-library-validation' "$ENTITLEMENTS" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Add :com.apple.security.cs.disable-library-validation bool true' "$ENTITLEMENTS"

# The nested code first, then the app itself with its entitlements. iTerm2's nested targets
# (pidinfo, iTermServer, the sandboxed worker) carry no entitlements of their own.
codesign --force --deep --options runtime --sign "$IDENTITY" "$APP" 2>/dev/null
codesign --force --options runtime --sign "$IDENTITY" --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP" || die "the signed app does not verify"
# Captured first: with pipefail, grep -q stopping early would fail codesign with SIGPIPE.
SIGNATURE="$(codesign -d --verbose=2 "$APP" 2>&1)"
grep -q 'flags=.*runtime' <<< "$SIGNATURE" || die "the app is not signed with the hardened runtime"
