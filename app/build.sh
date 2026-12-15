#!/bin/zsh
# build.sh — build, bundle, sign, and install Kept.app.
#
# Signs with the first "Developer ID Application" identity in the keychain,
# so a local build carries the same identity as a release: its permissions
# and the keychain item that seals the backup folder carry over between the
# two, and nothing has to be granted again when you switch. A local build is
# never notarized and doesn't need to be: macOS only checks notarization on
# files downloaded from the internet.
#
# Without a Developer ID it falls back to the self-signed "Kept Dev" identity,
# which keeps TCC grants stable across rebuilds (ad-hoc signing would change
# every build and force a re-grant). Create it once with:
#   ./make-cert.sh
#
# KEPT_SIGN_IDENTITY picks an identity by name and never falls back; "-" signs
# ad-hoc on purpose, which is what CI does. release.sh
# sets it, sets KEPT_RELEASE=1 for Apple's secure timestamp and to leave out the
# review tools, sets KEPT_REQUIRE_PROFILE=1, and passes --no-install.
#
# With a Developer ID, put its provisioning profile at app/Kept.provisionprofile
# (or name one in KEPT_PROVISIONING_PROFILE). It's what lets Kept keep the key
# that seals the backup folder setting in the data-protection keychain, where
# nothing but Kept's team can plant or read it (see SettingsSeal.swift).
# Without one, a Developer ID build refuses, since releases don't trust a key
# in the login keychain; KEPT_ALLOW_NO_PROFILE=1 builds one anyway. Kept Dev and
# ad-hoc builds use the login keychain.
#
# KEPT_APP_STORE=1 makes the Mac App Store flavor instead: compiled with
# KEPT_APP_STORE, signed with the App Sandbox entitlements
# (app-store-entitlements.plist), and left at .build/app-store/Kept.app. It is
# never installed by this script, so it can't replace the Kept you use.
#
# It also gets an identifier of its own, com.chipcressman.Kept.StoreTest, so
# opening it doesn't quit the installed Kept (SingleInstance) or share its
# permissions, daily check, or keychain key. That identifier has no
# provisioning profile, so the test build seals the backup folder with a key in
# the login keychain. KEPT_APP_STORE_ID names another, such as the real one for
# a submission.
#
# Options:
#   --force       install even while a backup is running
#   --no-install  build and sign .build/Kept.app, leave /Applications alone
#   --debug       a debug build a debugger can attach to (see below)
#
# KEPT_INSTALL_TO installs somewhere other than /Applications/Kept.app, such as
# ~/Applications/Kept.app, so a build of your own doesn't replace the Kept you
# use for your backups. Only one Kept runs at a time, though: opening either
# copy quits the other (SingleInstance), and they share settings and state.
set -euo pipefail

APP_DIR="${0:A:h}"
DEVELOPER_ID="$(security find-identity -v -p codesigning \
    | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)"
IDENTITY="${KEPT_SIGN_IDENTITY:-${DEVELOPER_ID:-Kept Dev}}"
BUNDLE="$APP_DIR/.build/Kept.app"
INSTALL_TO="${KEPT_INSTALL_TO:-/Applications/Kept.app}"
LOCK_FILE="$HOME/Library/Application Support/Kept/.backup.pid"

FORCE=0
INSTALL=1
CONFIG=release
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=1 ;;
        --no-install) INSTALL=0 ;;
        --debug) CONFIG=debug ;;
        *) echo "!!  Unknown option: $arg"; exit 2 ;;
    esac
done
APP_STORE="${KEPT_APP_STORE:-0}"
if [[ $APP_STORE == 1 ]]; then
    BUNDLE="$APP_DIR/.build/app-store/Kept.app"
    INSTALL=0
fi
STORE_ID="${KEPT_APP_STORE_ID:-com.chipcressman.Kept.StoreTest}"
USE_PROFILE=1
if [[ $APP_STORE == 1 && "$STORE_ID" != "com.chipcressman.Kept" ]]; then
    USE_PROFILE=0
fi
if [[ $CONFIG == debug && "${KEPT_RELEASE:-0}" == 1 ]]; then
    echo "!!  A release can't be a debug build."
    exit 2
fi

# The install step deletes whatever is at INSTALL_TO before copying, so a
# mistyped KEPT_INSTALL_TO must never name something that isn't a Kept.
if [[ $INSTALL -eq 1 ]]; then
    if [[ "$INSTALL_TO" != /*.app || "$INSTALL_TO" == *"/../"* ]]; then
        echo "!!  KEPT_INSTALL_TO must be an absolute path to a .app: $INSTALL_TO"
        exit 2
    fi
    if [[ -e "$INSTALL_TO" ]]; then
        EXISTING_ID="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' \
            "$INSTALL_TO/Contents/Info.plist" 2>/dev/null || true)"
        if [[ "$EXISTING_ID" != "com.chipcressman.Kept" ]]; then
            echo "!!  $INSTALL_TO isn't a Kept app; not replacing it."
            exit 2
        fi
    fi
fi

cd "$APP_DIR"

# Installing quits the running copy, which orphans the osxphotos child; it then
# dies on its next write to the closed pipe. The run is lost partway through and
# leaves no record in runs.json, because a record is only appended when a run
# finishes. Checked before the build so this fails in a second, not after two
# minutes of signing, and again just before Kept is quit: a backup can start
# during the build (production review W7).
backup_running() {
    [[ -f "$LOCK_FILE" ]] || return 1
    # A backup holds an exclusive flock on the file (BackupLock). lockf exits
    # 75 when it can't take it at once; -k keeps the file and -n never makes
    # one, so a backup starting meanwhile locks the same file.
    local held=0
    lockf -k -n -s -t 0 "$LOCK_FILE" true || held=$?
    [[ $held -eq 75 ]] && return 0
    # Kept 1.3 and earlier wrote only the pid. It must still be Kept: a lock
    # left by a crash names a pid an unrelated process may since have been
    # given.
    local pid comm
    pid="$(cat "$LOCK_FILE" 2>/dev/null || true)"
    [[ -n "$pid" ]] || return 1
    comm="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
    [[ "${comm:t}" == "Kept" ]]
}

refuse_if_backing_up() {
    if [[ $FORCE -eq 0 ]] && backup_running; then
        echo "!!  A backup is running right now."
        echo "!!  Installing would quit Kept and kill it mid-export."
        echo "!!  Wait for it to finish, or re-run with --force to install anyway.$1"
        exit 1
    fi
}

if [[ $INSTALL -eq 1 ]]; then
    refuse_if_backing_up ""
fi

# The review tools in Settings → Advanced (forced panel states, sample alerts
# and notifications) are for whoever is working on Kept: in every local
# build, never in a release.
SWIFT_FLAGS=()
if [[ "${KEPT_RELEASE:-0}" != 1 ]]; then
    SWIFT_FLAGS=(-Xswiftc -DKEPT_REVIEW_TOOLS)
fi
if [[ $APP_STORE == 1 ]]; then
    SWIFT_FLAGS+=(-Xswiftc -DKEPT_APP_STORE)
fi
echo "==> swift build -c $CONFIG ${SWIFT_FLAGS[*]}"
swift build -c "$CONFIG" "${SWIFT_FLAGS[@]}"

# Apple silicon only. macOS 26, the minimum, still runs on Intel Macs, but the
# bundled Python is arm64 — so a build that came out any other way is a broken
# build, and should stop here rather than ship.
ARCHS="$(lipo -archs "$APP_DIR/.build/$CONFIG/Kept")"
if [[ "$ARCHS" != "arm64" ]]; then
    echo "!!  Expected an arm64-only binary, got: $ARCHS"
    exit 1
fi

echo "==> Ensuring bundled python env"
"$APP_DIR/bundle-python.sh"

# Regenerated from the env that ships, with the env's own interpreter, so the
# notices in the app always match the packages in it.
echo "==> Regenerating third-party licenses"
"$APP_DIR/.build/python-env/bin/python3" "$APP_DIR/gen-licenses.py"

echo "==> Ensuring app icon"
"$APP_DIR/make-icon.sh"

echo "==> Assembling $BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "${BUNDLE:h}"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
cp "$APP_DIR/.build/$CONFIG/Kept" "$BUNDLE/Contents/MacOS/Kept"
cp "$APP_DIR/Info.plist" "$BUNDLE/Contents/Info.plist"
# Settings → Advanced says which build this is. Every build that isn't a
# release is marked a development build, with the commit it was made from and
# a "+" when the app's files had changes that commit doesn't have.
if [[ "${KEPT_RELEASE:-0}" != 1 ]]; then
    BUILT_FROM="$(git -C "$APP_DIR" rev-parse --short HEAD 2>/dev/null || true)"
    if [[ -n "$BUILT_FROM" && -n "$(git -C "$APP_DIR" status --porcelain -- . 2>/dev/null)" ]]; then
        BUILT_FROM+="+"
    fi
    /usr/libexec/PlistBuddy -c "Add :KeptDevelopmentBuild string $BUILT_FROM" \
        "$BUNDLE/Contents/Info.plist"
fi
if [[ $APP_STORE == 1 ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $STORE_ID" "$BUNDLE/Contents/Info.plist"
    # The daily check, where SMAppService looks for it. The sandbox refuses
    # a plist written to ~/Library/LaunchAgents.
    mkdir -p "$BUNDLE/Contents/Library/LaunchAgents"
    sed "s/@BUNDLE_ID@/$STORE_ID/g" "$APP_DIR/AppStore/staleness.plist" \
        > "$BUNDLE/Contents/Library/LaunchAgents/$STORE_ID.daily-check.plist"
    plutil -lint -s "$BUNDLE/Contents/Library/LaunchAgents/$STORE_ID.daily-check.plist"
    # What App Store Connect asks every Mac app to declare. Kept's only
    # encryption is the system's own (the keychain, SMB).
    /usr/libexec/PlistBuddy -c "Add :LSApplicationCategoryType string public.app-category.utilities" \
        -c "Add :ITSAppUsesNonExemptEncryption bool false" "$BUNDLE/Contents/Info.plist"
    # Carries the direct download's state into the sandbox container on first
    # launch. Only under the real identifier: with it in a test build, opening
    # that build would move the installed Kept's export.db away from it.
    if [[ "$STORE_ID" == "com.chipcressman.Kept" ]]; then
        cp "$APP_DIR/AppStore/container-migration.plist" \
            "$BUNDLE/Contents/Resources/container-migration.plist"
    fi
fi
cp "$APP_DIR/.build/Kept.icns" "$BUNDLE/Contents/Resources/Kept.icns"
ditto "$APP_DIR/.build/python-env" "$BUNDLE/Contents/Resources/python"
# PyObjC's wheels ship debug symbols (.dSYM bundles) and its own test suite
# (PyObjCTest). Nothing imports either. App Store Connect refuses a build that
# holds them: each .dSYM carries a com.apple.xcode.dsym.* bundle identifier
# (errors 90277 and 90278).
find "$BUNDLE/Contents/Resources/python" \( -name 'PyObjCTest' -o -name '*.dSYM' \) -type d -prune -exec rm -rf {} +
# Kept's launcher for osxphotos: the export never follows a link in the
# backup folder. Sealed into the bundle with everything else.
cp "$APP_DIR/Python/kept_export.py" "$BUNDLE/Contents/Resources/kept_export.py"
# Python, osxphotos and their dependencies ask for their notices to travel
# with any copy that is distributed.
cp "$APP_DIR/LICENSES.txt" "$BUNDLE/Contents/Resources/LICENSES.txt"

# Bytecode is compiled here, before signing, so it is sealed into the bundle
# with everything else. The app runs Python with -B and never writes any.
# Left to run time, Python wrote ~150 __pycache__ folders into the installed
# app, which then failed `codesign --verify` ("a sealed resource is missing or
# invalid"). unchecked-hash: the .pyc is trusted without comparing source
# mtimes, which a zip or a copy can change; the bundle seal is what keeps the
# sources and the bytecode honest.
#
# A debug build skips it: it only makes osxphotos start faster.
find "$BUNDLE/Contents/Resources/python" -name '__pycache__' -type d -prune -exec rm -rf {} +
if [[ $CONFIG == release ]]; then
    echo "==> Precompiling bytecode"
    "$BUNDLE/Contents/Resources/python/bin/python3" -I -W ignore::SyntaxWarning -m compileall -q -f -j 0 \
        --invalidation-mode unchecked-hash "$BUNDLE/Contents/Resources/python/lib" >/dev/null \
        || echo "    (some modules didn't compile; Python reads those from source)"
fi

SIGN_ID="-"
if [[ "$IDENTITY" == "-" ]]; then
    # Asked for: CI has no signing identity, and its build is thrown away.
    echo "==> Signing ad-hoc"
elif security find-identity -v -p codesigning | grep -qF "\"$IDENTITY\""; then
    SIGN_ID="$IDENTITY"
    echo "==> Signing with '$IDENTITY'"
elif [[ -n "${KEPT_SIGN_IDENTITY:-}" ]]; then
    # Asked for by name — a release must never quietly fall back to ad-hoc.
    echo "!!  Signing identity '$IDENTITY' not found in the keychain."
    exit 1
else
    echo "!!  '$IDENTITY' identity not found — signing ad-hoc."
    echo "!!  TCC grants will need re-consent after every rebuild until you run make-cert.sh."
fi

# Identities from Apple carry a Team ID: Developer ID for the direct download,
# Apple Distribution for the Mac App Store.
TEAM_SIGNED=0
case "$SIGN_ID" in
    "Developer ID Application:"*|"Apple Distribution:"*|"3rd Party Mac Developer Application:"*)
        TEAM_SIGNED=1 ;;
esac

# The keychain entitlement. A Developer ID app may only claim its application
# identifier when a provisioning profile that grants it is embedded; claimed
# without one, macOS refuses to launch the app. So the profile's own values are
# used, after checking they're for this app and this team, and the build
# fails rather than ship an app that won't open.
PROFILE="${KEPT_PROVISIONING_PROFILE:-$APP_DIR/Kept.provisionprofile}"
SIGN_TMP="$(mktemp -d -t kept-sign)"
trap 'rm -rf "$SIGN_TMP"' EXIT
APP_ENTITLEMENTS="$SIGN_TMP/app-entitlements.plist"
if [[ $APP_STORE == 1 ]]; then
    # The sandboxed interpreter can't carry the library-validation exemption
    # a certificate with no Team ID needs, so this flavor needs a real one.
    if [[ "$SIGN_ID" == "-" || "$SIGN_ID" == "Kept Dev" ]]; then
        echo "!!  The App Store flavor needs a Developer ID or Apple Distribution identity."
        exit 1
    fi
    cp "$APP_DIR/app-store-entitlements.plist" "$APP_ENTITLEMENTS"
else
    cp "$APP_DIR/app-entitlements.plist" "$APP_ENTITLEMENTS"
fi
rm -f "$BUNDLE/Contents/embedded.provisionprofile"
if [[ $USE_PROFILE == 0 ]]; then
    echo "==> Keychain: login (test identifier $STORE_ID has no provisioning profile)"
elif [[ $TEAM_SIGNED == 1 && -f "$PROFILE" ]]; then
    PROFILE_PLIST="$SIGN_TMP/profile.plist"
    security cms -D -i "$PROFILE" > "$PROFILE_PLIST"
    APP_ID="$(plutil -extract 'Entitlements.com\.apple\.application-identifier' raw -o - "$PROFILE_PLIST")"
    TEAM_ID="$(plutil -extract 'Entitlements.com\.apple\.developer\.team-identifier' raw -o - "$PROFILE_PLIST")"
    EXPIRES="$(plutil -extract ExpirationDate raw -o - "$PROFILE_PLIST")"
    BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$BUNDLE/Contents/Info.plist")"
    if [[ "$APP_ID" != "$TEAM_ID.$BUNDLE_ID" ]]; then
        echo "!!  $PROFILE is for $APP_ID, not $TEAM_ID.$BUNDLE_ID."
        exit 1
    fi
    if [[ "$SIGN_ID" != *"($TEAM_ID)" ]]; then
        echo "!!  $PROFILE is for team $TEAM_ID, but the signing identity is '$SIGN_ID'."
        exit 1
    fi
    if [[ "$EXPIRES" < "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]]; then
        echo "!!  $PROFILE expired on $EXPIRES. Download a new one."
        exit 1
    fi
    # A downloaded profile carries com.apple.quarantine, and macOS's cp copies
    # extended attributes. App Store Connect refuses a package with a
    # quarantined file in it (error 91109), so the copy is made without them.
    cp -X "$PROFILE" "$BUNDLE/Contents/embedded.provisionprofile"
    xattr -c "$BUNDLE/Contents/embedded.provisionprofile"
    plutil -insert 'com\.apple\.application-identifier' -string "$APP_ID" "$APP_ENTITLEMENTS"
    plutil -insert 'com\.apple\.developer\.team-identifier' -string "$TEAM_ID" "$APP_ENTITLEMENTS"
    echo "==> Keychain: data protection ($APP_ID, profile expires ${EXPIRES%%T*})"
elif [[ "${KEPT_REQUIRE_PROFILE:-0}" == 1 ]]; then
    echo "!!  No provisioning profile at $PROFILE. A release needs one: without it,"
    echo "!!  the key that seals the backup folder stays in the login keychain."
    exit 1
elif [[ $TEAM_SIGNED == 1 ]]; then
    # Releases trust only the data-protection key, so a Developer ID build
    # without the profile seals the backup folder with a key the next release
    # ignores, and that release asks for the folder again. The profile went
    # missing from a checkout once, the only sign was one "Keychain: login"
    # line, and the next release asked for the folder.
    echo
    echo "!!  ================================================================"
    echo "!!  No provisioning profile at $PROFILE."
    echo "!!"
    echo "!!  Without it, this build seals the backup folder with a key in the"
    echo "!!  login keychain. Releases don't trust that key, so the next release"
    echo "!!  you install asks for the backup folder once."
    echo "!!"
    # Xcode keeps a copy, named by UUID, once it has downloaded the profile.
    BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$BUNDLE/Contents/Info.plist")"
    XCODE_PROFILE=""
    for candidate in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/"*.provisionprofile(N); do
        if security cms -D -i "$candidate" 2>/dev/null \
            | plutil -extract 'Entitlements.com\.apple\.application-identifier' raw -o - - 2>/dev/null \
            | grep -qx "[A-Z0-9]*\.$BUNDLE_ID"; then
            XCODE_PROFILE="$candidate"
            break
        fi
    done
    if [[ -n "$XCODE_PROFILE" ]]; then
        echo "!!  To fix it, copy the one Xcode keeps:"
        echo "!!    cp \"$XCODE_PROFILE\" \"$PROFILE\""
    else
        echo "!!  To fix it, copy the \"Kept Default Profile\" from"
        echo "!!  ~/Library/Developer/Xcode/UserData/Provisioning Profiles/ to"
        echo "!!  app/Kept.provisionprofile, or download it as RELEASING.md says."
    fi
    echo "!!  ================================================================"
    if [[ "${KEPT_ALLOW_NO_PROFILE:-0}" != 1 ]]; then
        echo "!!  To build without it anyway, set KEPT_ALLOW_NO_PROFILE=1."
        exit 1
    fi
    echo "==> Keychain: login (KEPT_ALLOW_NO_PROFILE=1)"
else
    echo "==> Keychain: login (no provisioning profile)"
fi

# The hardened runtime refuses a debugger unless the app allows one. A debug
# build does, so Xcode's Debug → Attach to Process and lldb can reach it; the
# profile is kept, so it reads the same keychain item as the Kept you use and
# doesn't ask for the backup folder again (which would break that copy's seal).
if [[ $CONFIG == debug ]]; then
    plutil -insert 'com\.apple\.security\.get-task-allow' -bool true "$APP_ENTITLEMENTS"
    echo "==> Debug build: a debugger can attach"
fi

# Notarization requires a secure timestamp from Apple on every signature.
# Local builds skip it, Developer ID ones included: it is a network round trip
# per file, the bundled Python has hundreds of them, and a build that isn't
# being notarized gains nothing from it. release.sh asks for it.
TIMESTAMP=(--timestamp=none)
if [[ "${KEPT_RELEASE:-0}" == 1 ]]; then
    TIMESTAMP=(--timestamp)
fi

# Everything is signed with the hardened runtime, innermost first. It blocks
# DYLD_* injection into the app, stops other processes attaching a debugger to
# it, and is a prerequisite for notarization.
#
# Entitlements are a process attribute, not a property of loaded libraries, so
# the library-validation relaxation goes ONLY on the interpreter that dlopens
# the bundled modules (see python-entitlements.plist). The Swift app links
# nothing outside /System and /usr/lib, so its own entitlements stay minimal
# (see app-entitlements.plist) and it keeps library validation fully enforced.
find "$BUNDLE/Contents/Resources/python" -type f \
    \( -name '*.so' -o -name '*.dylib' \) -print0 \
    | xargs -0 codesign --force --options runtime "${TIMESTAMP[@]}" --sign "$SIGN_ID"
# The interpreter's disable-library-validation exemption exists only because a
# self-signed certificate has no Team ID for library validation to match. A
# Developer ID signature gives every bundled library the interpreter's Team ID,
# so a release drops the exemption and keeps library validation on throughout.
PY_ENTITLEMENTS=(--entitlements "$APP_DIR/python-entitlements.plist")
if [[ $TEAM_SIGNED == 1 ]]; then
    PY_ENTITLEMENTS=()
fi
find "$BUNDLE/Contents/Resources/python/bin" -type f -perm +111 -print0 \
    | xargs -0 codesign --force --options runtime "${TIMESTAMP[@]}" \
        "${PY_ENTITLEMENTS[@]}" --sign "$SIGN_ID"
codesign --force --options runtime "${TIMESTAMP[@]}" \
    --entitlements "$APP_ENTITLEMENTS" --sign "$SIGN_ID" "$BUNDLE"

echo "==> Verifying signature and hardened-runtime flag"
codesign --verify --deep --strict "$BUNDLE"
# Captured rather than piped to grep: `grep -q` exits on first match, SIGPIPEs
# codesign, and `set -o pipefail` then reports the whole check as failed.
# An ad-hoc signature reports flags=0x10002(adhoc,runtime), so the match is on
# "runtime" among the flags rather than on one exact value.
SIG_INFO="$(codesign -d --verbose=2 "$BUNDLE" 2>&1)"
if [[ ! "$SIG_INFO" =~ 'flags=0x[0-9a-f]+\([^)]*runtime' ]]; then
    echo "!!  Hardened runtime flag missing on $BUNDLE"
    exit 1
fi

# Runs the interpreter exactly as the app does, hardened and isolated. Placed
# before the install so a library-validation failure stops the build instead of
# surfacing during the unattended run at 2 AM.
echo "==> Smoke test: bundled osxphotos under the hardened runtime"
# Captured, then trimmed to its first line, rather than piped to `head -1`:
# osxphotos prints four lines, head exits after one, and osxphotos then got
# SIGPIPE writing the rest, which pipefail reported as a failed build. Only
# sometimes, depending on timing; CI hit it on 2026-10-10.
SMOKE="$("$BUNDLE/Contents/Resources/python/bin/python3" -I -B \
    "$BUNDLE/Contents/Resources/kept_export.py" "$BUNDLE" --version)"
echo "${SMOKE%%$'\n'*}"
# The smoke test runs the signed interpreter, so it is also the check that
# running it leaves the seal intact.
codesign --verify --deep --strict "$BUNDLE"

# The App Sandbox, last. An interpreter signed to inherit a sandbox is killed
# when anything but a sandboxed app starts it (measured 2026-11-18: SIGTRAP
# from a shell), so the smoke test above had to run first. Only the Mach-O
# programs in bin get the entitlements: they are what Kept starts, and the
# libraries they load take the process's sandbox with them.
if [[ $APP_STORE == 1 ]]; then
    echo "==> App Sandbox: the bundled interpreter inherits Kept's"
    for tool in "$BUNDLE/Contents/Resources/python/bin"/*(.x); do
        if [[ "$(file -b "$tool")" == *Mach-O* ]]; then
            codesign --force --options runtime "${TIMESTAMP[@]}" \
                --entitlements "$APP_DIR/python-app-store-entitlements.plist" \
                --sign "$SIGN_ID" "$tool"
        fi
    done
    codesign --force --options runtime "${TIMESTAMP[@]}" \
        --entitlements "$APP_ENTITLEMENTS" --sign "$SIGN_ID" "$BUNDLE"
    codesign --verify --deep --strict "$BUNDLE"
fi

if [[ $INSTALL -eq 0 ]]; then
    echo "==> Built and signed $BUNDLE (not installed)"
    exit 0
fi

echo "==> Installing to $INSTALL_TO"
# Quit every running copy so the binary can be replaced cleanly. Every copy:
# the AppleScript quit can fail silently (it needs Automation permission for
# whatever runs this script), and on 2026-10-07 it did — the old copy kept
# running the previous code from memory beside the new one, and would have run
# that night's backup itself. So wait for them to go, and insist if they don't.
KEPT_EXE="$INSTALL_TO/Contents/MacOS/Kept"
refuse_if_backing_up "
!!  The new build is at $BUNDLE; nothing was installed."
osascript -e 'tell application "Kept" to quit' 2>/dev/null || true
for _ in {1..10}; do
    pgrep -f "$KEPT_EXE" >/dev/null 2>&1 || break
    sleep 1
done
if pgrep -f "$KEPT_EXE" >/dev/null 2>&1; then
    echo "==> Kept didn't quit when asked; terminating pid(s) $(pgrep -f "$KEPT_EXE" | tr '\n' ' ')"
    pkill -TERM -f "$KEPT_EXE" || true
    for _ in {1..10}; do
        pgrep -f "$KEPT_EXE" >/dev/null 2>&1 || break
        sleep 1
    done
fi
if pgrep -f "$KEPT_EXE" >/dev/null 2>&1; then
    echo "!!  Kept is still running (pid $(pgrep -f "$KEPT_EXE" | tr '\n' ' ')). Quit it, then re-run."
    exit 1
fi
# Copy beside the old copy, then swap by rename, so the installed path is never
# a half-copied app. The copy takes seconds (the bundled Python), and macOS
# checks the daily check's program whenever the app changes: on 2026-10-13 it
# read the binary mid-copy, found no Team ID, dropped the agent's link to
# Kept.app, and posted "Software from <developer> can run in the background".
INSTALL_DIR="$(dirname "$INSTALL_TO")"
STAGED="$INSTALL_DIR/.Kept-installing-$$.app"
REPLACED="$INSTALL_DIR/.Kept-replaced-$$.app"
rm -rf "$STAGED" "$REPLACED"
ditto "$BUNDLE" "$STAGED"
if [[ -e "$INSTALL_TO" ]]; then
    mv "$INSTALL_TO" "$REPLACED"
fi
mv "$STAGED" "$INSTALL_TO"
rm -rf "$REPLACED"

# Relaunch. This script quit a running copy to replace the binary, so leaving it
# down is this script's bug, not the user's to remember. Left down after an
# install on 2026-07-28, Kept missed that night's backup entirely and nothing
# said so — the panel can't report a failure when the app isn't running.
echo "==> Relaunching"
open "$INSTALL_TO"

# Verify it actually came up, rather than trusting `open`.
for _ in {1..10}; do
    sleep 1
    if pgrep -f "$INSTALL_TO/Contents/MacOS/Kept" >/dev/null 2>&1; then
        echo "==> Running (pid $(pgrep -f "$INSTALL_TO/Contents/MacOS/Kept" | head -1))"
        break
    fi
done
if ! pgrep -f "$INSTALL_TO/Contents/MacOS/Kept" >/dev/null 2>&1; then
    echo "!!  Kept did not start — launch it manually: open $INSTALL_TO"
    exit 1
fi
if [[ "$(pgrep -f "$INSTALL_TO/Contents/MacOS/Kept" | wc -l | tr -d ' ')" != "1" ]]; then
    echo "!!  More than one Kept is running: $(pgrep -f "$INSTALL_TO/Contents/MacOS/Kept" | tr '\n' ' ')"
    exit 1
fi

echo "==> Done. Use Settings → Advanced → Test Library Access to flush app-data re-consent."
echo "    A missed scheduled time will start a catch-up backup within seconds."
