#!/bin/zsh
# Ported from AiTerm (scripts/make-app.sh), GPLv3, Laurens D'Hondt.
# Shellforge/scripts/make-app.sh — builds build/Shellforge.app: iTerm2's Deployment configuration,
# for Apple silicon, signed with the "Shellforge Release" certificate when the keychain has it,
# else ad hoc. Run from anywhere; the build goes in <repo>/build/.
#
#   SHELLFORGE_RELEASE=1   a release: no ShellforgeDevBuild key, so Check for Updates… works
#   SHELLFORGE_VERSION=x.y.z, SHELLFORGE_BUILD=n   stamped into the bundle (release.sh sets them)
#   SIGN_IDENTITY=…        another certificate; "-" forces ad-hoc signing
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/build"
DERIVED="$OUT/DerivedData-release"
APP="$OUT/Shellforge.app"
LOG="$OUT/xcodebuild-release.log"
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    security find-identity -p codesigning | grep -q '"Shellforge Release"' && SIGN_IDENTITY="Shellforge Release" || SIGN_IDENTITY="-"
fi

die() { print -u2 "make-app: $*"; exit 1; }

mkdir -p "$OUT"
cd "$ROOT"
# Fresh from the template, as the Makefile's Development build does: an old local copy names the
# executable iTerm2, and an Info.plist naming an executable the bundle lacks will not launch.
cp plists/dev-iTerm2.plist plists/iTerm2.plist
if git submodule status | grep -q '^-'; then
    die "submodules are not checked out: git submodule update --init --recursive"
fi
# Xcode signs nothing: iTerm2's Deployment configuration asks for its own team's profile. The
# whole bundle is signed below, once, with Shellforge's certificate.
if ! xcodebuild -project iTerm2.xcodeproj -scheme iTerm2 -configuration Deployment -skipPackagePluginValidation \
        -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
        build >"$LOG" 2>&1; then
    tail -50 "$LOG" >&2
    die "the build failed; the whole log is $LOG"
fi
tail -1 "$LOG"

rm -rf "$APP"
ditto "$DERIVED/Build/Products/Deployment/iTerm2.app" "$APP"
[[ -x "$APP/Contents/MacOS/Shellforge" && "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")" == Shellforge ]] \
    || die "the app's executable is not Contents/MacOS/Shellforge"
# Bytecode caches are this machine's, not the source's.
find "$APP/Contents/Resources/daemon" -name __pycache__ -type d -prune -exec rm -rf {} +
PLIST="$APP/Contents/Info.plist"
if [[ -n "${SHELLFORGE_VERSION:-}" ]]; then
    # Digits and dots only: PlistBuddy parses its command line itself, so anything else could
    # change what it does.
    BUILD_NUMBER="${SHELLFORGE_BUILD:-1}"
    [[ "$SHELLFORGE_VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || die "SHELLFORGE_VERSION is not major.minor.patch: $SHELLFORGE_VERSION"
    [[ "$BUILD_NUMBER" =~ '^[0-9]+$' ]] || die "SHELLFORGE_BUILD is not a number: $BUILD_NUMBER"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $SHELLFORGE_VERSION" "$PLIST"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$PLIST"
fi
# Stamped here, not left to plists/iTerm2.plist: that file is a local, gitignored copy of
# dev-iTerm2.plist, and an old copy lacks the feed — a release without it could never update.
/usr/libexec/PlistBuddy -c 'Delete :ShellforgeUpdateFeed' "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Add :ShellforgeUpdateFeed string github:NathanGel/shellforge' "$PLIST"
/usr/libexec/PlistBuddy -c 'Delete :ShellforgeDevBuild' "$PLIST" 2>/dev/null || true
if [[ "${SHELLFORGE_RELEASE:-}" != 1 ]]; then
    /usr/libexec/PlistBuddy -c 'Add :ShellforgeDevBuild bool true' "$PLIST"
fi

# With the hardened runtime and iTerm2's entitlements: see sign-app.sh.
"$ROOT/Shellforge/scripts/sign-app.sh" "$APP" "$SIGN_IDENTITY"

[[ -d "$APP/Contents/Resources/daemon/shellforged" ]] || die "the bundle has no helper"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")" == io.github.nathangel.shellforge ]] || die "wrong bundle id"
print "built $APP ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST"), signed: $SIGN_IDENTITY$( [[ "${SHELLFORGE_RELEASE:-}" == 1 ]] || print ', dev build'))"
