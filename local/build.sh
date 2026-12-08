#!/bin/zsh
# Build NextcloudDev.app from the current checkout, install it into /Applications and restart it.
#
# Usage:
#   local/build.sh [name]     # log goes to ../logs/build-<name>.log (default: timestamp)
#
# Why the restart matters: installing replaces the File Provider extension right away (macOS starts the new
# binary), but a running NextcloudDev app keeps the old code. If the two speak different XPC protocols the app
# drops the connection about once a second, and server changes stop reaching Finder.
# So this script quits the app BEFORE installing (that also avoids a half-done install while it runs)
# and starts the new one afterwards.
#
# After an install macOS re-registers the extension many times a second for a few seconds. Starting the app
# during that made fileproviderd start the domains several times at once: SQLITE_BUSY, a domain disabled, the
# extension crashed in Apple's domain setup and stayed down for ~36 min. So the
# script waits until fileproviderd has been quiet before starting the app, then checks the extension came up.
set -uo pipefail

REPO="${0:A:h:h}"
ROOT="${REPO:h}"          # The folder that holds this checkout; build/ and logs/ go next to it
BUILD_DIR="$ROOT/build"
LOG_DIR="$ROOT/logs"
APP="/Applications/NextcloudDev.app"
EXE="$APP/Contents/MacOS/NextcloudDev"
EXT_PATH="$APP/Contents/PlugIns/FileProviderExt.appex"
LOG="$LOG_DIR/build-${1:-$(date +%Y%m%d-%H%M%S)}.log"

mkdir -p "$LOG_DIR"

app_running() { pgrep -x NextcloudDev >/dev/null; }

# 1. Quit the running app through its own single-instance "--quit" message (clean shutdown, no kill).
if app_running; then
  echo "==> Quitting the running NextcloudDev"
  "$EXE" --quit >/dev/null 2>&1 &
  for _ in {1..30}; do app_running || break; sleep 1; done
  if app_running; then
    echo "NextcloudDev did not quit within 30 s. Quit it from the tray menu, then run this again." >&2
    exit 1
  fi
fi

# Record fileproviderd's messages about our extension from now on: step 2c waits on them, step 4 checks them.
FPD_LOG=$(mktemp -t nextcloud-fpd)
/usr/bin/log stream --style compact --predicate 'process == "fileproviderd" AND (eventMessage CONTAINS "Loading dev.nextcloud.desktopclient.FileProviderExt" OR (category BEGINSWITH "dev.nextcloud.desktopclient" AND (eventMessage CONTAINS "initialization failed" OR eventMessage CONTAINS "Fatal I/O")))' \
  >"$FPD_LOG" 2>/dev/null &
FPD_STREAM=$!
trap 'kill $FPD_STREAM 2>/dev/null; rm -f "$FPD_LOG"' EXIT

# 2. Build, sign and install.
echo "==> Building (log: $LOG)"
INSTALL_START=$(date +%s)
( cd "$REPO/admin/osx/mac-crafter" && swift run mac-crafter \
    --build-path="$BUILD_DIR" \
    --product-path="/Applications" \
    --build-type="RelWithDebInfo" \
    --dev \
    --disable-auto-updater \
    --build-file-provider-module \
    --code-sign-identity="Apple Development" \
    "$REPO" ) >"$LOG" 2>&1
BUILD_STATUS=$?

FAILED=0
if (( BUILD_STATUS != 0 )); then
  echo "Build FAILED (exit $BUILD_STATUS). Last lines of $LOG:" >&2
  tail -20 "$LOG" >&2
  FAILED=1
elif ! grep -q "Placing Nextcloud Desktop Client in /Applications" "$LOG"; then
  # mac-crafter can exit 0 without signing/installing (early return when the extension dSYM folder is missing).
  echo "Build exited 0 but never installed into /Applications. See $LOG" >&2
  FAILED=1
elif ! codesign --verify --deep --strict "$APP" 2>>"$LOG"; then
  echo "codesign --verify --deep --strict failed on $APP. See $LOG" >&2
  FAILED=1
else
  echo "==> Installed and verified: $(tail -6 "$LOG" | grep -E 'Total' | xargs)"
fi

# 2b. An install can leave macOS without the extension registered: then the whole CloudStorage folder times out
#     and no file opens. Register it before the app starts, so the app connects to it.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if (( FAILED == 0 )) && ! pluginkit -m -i dev.nextcloud.desktopclient.FileProviderExt 2>/dev/null | grep -q FileProviderExt; then
  echo "==> FileProviderExt was not registered with macOS; registering it"
  "$LSREGISTER" -f "$APP"
  pluginkit -a "$EXT_PATH"
  if ! pluginkit -m -i dev.nextcloud.desktopclient.FileProviderExt 2>/dev/null | grep -q FileProviderExt; then
    echo "WARNING: FileProviderExt is still not registered (pluginkit -m -i dev.nextcloud.desktopclient.FileProviderExt)." >&2
    FAILED=1
  fi
fi

# 2c. Wait until macOS has stopped re-registering the extension: no new "Loading dev.nextcloud…FileProviderExt"
#     from fileproviderd for 10 s in a row (at most 2 min).
echo "==> Waiting for macOS to finish registering the extension"
quiet=0; last=-1; waited=0
while (( quiet < 10 && waited < 120 )); do
  n=$(grep -c "^20.*Loading dev.nextcloud" "$FPD_LOG")  # skip the "Filtering…" header line
  if (( n == last )); then (( quiet++ )); else quiet=0; last=$n; fi
  sleep 1; (( waited++ ))
done
if (( quiet < 10 )); then
  echo "WARNING: macOS was still re-registering the extension after 2 min; starting the app anyway." >&2
else
  echo "    settled after ${waited} s ($last registrations seen)"
fi
INSTALL_OK=$(( FAILED == 0 ))
FPD_LINES_BEFORE_START=$(wc -l <"$FPD_LOG")

# 3. Start the app again, even after a failed build, so the user isn't left without it.
#    (A failed install can leave a broken bundle in /Applications.)
echo "==> Starting NextcloudDev"
open -a "$APP" || echo "Could not start $APP" >&2

# 4. Check that app and extension now match. The extension restarts on its own after an install; warn if an
#    extension process older than the install is still running, or the app still rejects XPC messages.
sleep 20
STALE=0
for pid in $(pgrep -f "$EXT_PATH/Contents/MacOS/FileProviderExt"); do
  started=$(date -j -f "%a %b %d %T %Y" "$(ps -o lstart= -p "$pid" | xargs)" +%s 2>/dev/null || echo 0)
  if (( FAILED == 0 && started < INSTALL_START )); then STALE=1; fi
done
if (( STALE )); then
  echo "WARNING: a FileProviderExt process from before the install is still running (old code)." >&2
  echo "         It normally restarts by itself within a few minutes; check again with:" >&2
  echo "         ps -o pid,lstart -p \$(pgrep -f '$EXT_PATH')" >&2
fi
MISMATCH=$(/usr/bin/log show --last 20s --style compact --predicate 'process == "NextcloudDev"' 2>/dev/null \
  | grep -c "Exception caught during decoding")
if (( MISMATCH > 0 )); then
  echo "WARNING: the app rejected $MISMATCH XPC messages from the extension in the last 20 s (version mismatch)." >&2
  echo "         Server changes will not reach Finder until app and extension run the same build." >&2
  FAILED=1
fi

# 5. Check the extension actually came up (it can crash during domain setup and stay down).
EXT_PROBLEM=0
NEW_CRASHES=()
for f in ~/Library/Logs/DiagnosticReports/FileProviderExt-*.ips(N); do
  (( $(stat -f %m "$f") >= INSTALL_START )) && head -1 "$f" | grep -q '"bundleID":"dev.nextcloud' && NEW_CRASHES+=("$f")
done
if (( ${#NEW_CRASHES} > 0 )); then
  echo "WARNING: FileProviderExt crashed since the install: ${NEW_CRASHES[*]}" >&2
  EXT_PROBLEM=1
fi
DOMAIN_ERRORS=$(tail -n +$((FPD_LINES_BEFORE_START + 1)) "$FPD_LOG" | grep -c -E "initialization failed|Fatal I/O")
if (( DOMAIN_ERRORS > 0 )); then
  echo "WARNING: fileproviderd failed to start a NextcloudDev domain $DOMAIN_ERRORS times after the app started." >&2
  EXT_PROBLEM=1
fi
if (( INSTALL_OK )) && ! pgrep -f "$EXT_PATH/Contents/MacOS/FileProviderExt" >/dev/null; then
  echo "WARNING: no FileProviderExt process 20 s after starting the app; the tray will likely turn yellow." >&2
  EXT_PROBLEM=1
fi
if (( EXT_PROBLEM )); then
  FAILED=1
  echo "         Try: quit NextcloudDev, wait 15 s, start it again." >&2
fi
exit $FAILED
