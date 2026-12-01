#!/usr/bin/env bash

set -euo pipefail

APP_DIR="${RECORD_IT_APP_DIR:-$HOME/Applications/Record It.app}"
APP_BIN="$APP_DIR/Contents/MacOS/record-it-swift"
# Record It treats SIGTERM as Quit, so a take in progress finishes its files
# before the app exits. Wait for that, and only force quit an app that is
# still running after this many seconds.
TIMEOUT_SECONDS="${RECORD_IT_STOP_TIMEOUT:-60}"
# pgrep and pkill read their pattern as an extended regex. Put each special
# character in brackets (or escape \ and ^) so the path matches literally.
APP_PATTERN="$(printf '%s' "$APP_BIN" | sed -e 's/[].*+?(){}|$[]/[&]/g' -e 's/\\/\\\\/g' -e 's/\^/\\^/g')"

is_running() {
  pgrep -f "$APP_PATTERN" >/dev/null 2>&1
}

if ! pkill -f "$APP_PATTERN" 2>/dev/null; then
  echo "No running Record It instance found."
  exit 0
fi

polls=0
while is_running; do
  if [[ $polls -ge $((TIMEOUT_SECONDS * 5)) ]]; then
    pkill -KILL -f "$APP_PATTERN" 2>/dev/null || true
    echo "Record It did not quit within $TIMEOUT_SECONDS seconds, so it was force quit." >&2
    polls=0
    while is_running && [[ $polls -lt 25 ]]; do
      sleep 0.2
      polls=$((polls + 1))
    done
    break
  fi
  if [[ $polls -eq 5 ]]; then
    echo "Waiting for Record It to finish its files..." >&2
  fi
  sleep 0.2
  polls=$((polls + 1))
done
if is_running; then
  echo "Record It is still running." >&2
  exit 1
fi
echo "Record It stopped."
