#!/usr/bin/env bash
# Exercise installation and launcher dispatch without touching the installed app.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DIR="$(mktemp -d)"
STAND_IN_PID=""
cleanup() {
  if [[ -n "$STAND_IN_PID" ]]; then
    kill -9 "$STAND_IN_PID" 2>/dev/null || true
  fi
  rm -rf "$TEST_DIR"
}
trap cleanup EXIT
FIXTURE_DIR="$TEST_DIR/repo with spaces"
BIN_DIR="$TEST_DIR/bin with spaces"
mkdir -p "$FIXTURE_DIR" "$BIN_DIR"
cp "$REPO_DIR/install.sh" "$REPO_DIR/record-it" "$FIXTURE_DIR/"
for command in setup_mac restart kill; do
  printf '#!/usr/bin/env bash\necho "%s"\n' "$command" > "$FIXTURE_DIR/$command.sh"
done

assert_equal() {
  if [[ "$1" != "$2" ]]; then
    printf 'Expected <%s>, got <%s>\n' "$2" "$1" >&2
    exit 1
  fi
}

cd "$TEST_DIR"
bash "$FIXTURE_DIR/install.sh" "$BIN_DIR" >/dev/null
bash "$FIXTURE_DIR/install.sh" "$BIN_DIR" >/dev/null
assert_equal "$(readlink "$BIN_DIR/record-it")" "$FIXTURE_DIR/record-it"
assert_equal "$("$BIN_DIR/record-it" setup)" "setup_mac"
assert_equal "$("$BIN_DIR/record-it" install)" "setup_mac"
assert_equal "$("$BIN_DIR/record-it" restart)" "restart"
assert_equal "$("$BIN_DIR/record-it" stop)" "kill"
assert_equal "$("$BIN_DIR/record-it" kill)" "kill"

# Cover relative links and a second symlink in the chain too.
ln -s "repo with spaces/record-it" "$TEST_DIR/relative-launcher"
ln -s "$TEST_DIR/relative-launcher" "$TEST_DIR/chained-launcher"
assert_equal "$("$TEST_DIR/chained-launcher" setup)" "setup_mac"

mkdir -p "$TEST_DIR/mock-bin" "$TEST_DIR/Record It.app"
printf '#!/usr/bin/env bash\nprintf "opened:%%s\\n" "$1"\n' > "$TEST_DIR/mock-bin/open"
chmod +x "$TEST_DIR/mock-bin/open"
export PATH="$TEST_DIR/mock-bin:$PATH"
export RECORD_IT_APP_DIR="$TEST_DIR/Record It.app"
assert_equal "$("$BIN_DIR/record-it")" "opened:$RECORD_IT_APP_DIR"
rm -rf "$RECORD_IT_APP_DIR"
assert_equal "$("$BIN_DIR/record-it" start)" "$(printf 'setup_mac\nopened:%s' "$RECORD_IT_APP_DIR")"

if "$BIN_DIR/record-it" unknown >/dev/null 2>&1; then
  echo "An unknown launcher command should fail." >&2
  exit 1
else
  assert_equal "$?" "2"
fi
bash "$FIXTURE_DIR/install.sh" --help >/dev/null
if bash "$FIXTURE_DIR/install.sh" --unknown >/dev/null 2>&1; then
  exit 1
else
  assert_equal "$?" "2"
fi
mkdir -p "$TEST_DIR/directory-conflict/record-it"
if bash "$FIXTURE_DIR/install.sh" "$TEST_DIR/directory-conflict" >/dev/null 2>&1; then
  exit 1
fi
# kill.sh must give Record It time to finish a take's files: SIGTERM is its
# Quit, so kill.sh waits for the app to exit and only force quits one that
# hangs. A stand-in app plays the part, so no real Record It is ever touched.
# Its path has regex characters, which kill.sh must match literally.
STAND_IN_APP="$TEST_DIR/Stand In (dev)+[1].app"
STAND_IN_BIN="$STAND_IN_APP/Contents/MacOS/record-it-swift"
MARKS="$TEST_DIR/marks"
mkdir -p "$(dirname "$STAND_IN_BIN")"
cat > "$STAND_IN_BIN" <<'STAND_IN'
#!/usr/bin/env bash
# $1 is what to do on SIGTERM: "finish" takes a second to exit, "hang" ignores it.
if [[ "$1" == hang ]]; then
  trap '' TERM
else
  trap 'sleep 1; touch "$2/finished"; exit 0' TERM
fi
touch "$2/running"
while :; do sleep 0.1; done
STAND_IN
chmod +x "$STAND_IN_BIN"

start_stand_in() {
  local tries=0
  rm -rf "$MARKS"
  mkdir -p "$MARKS"
  "$STAND_IN_BIN" "$1" "$MARKS" &
  STAND_IN_PID=$!
  # Keep bash from reporting the hung stand-in's SIGKILL as a job message.
  disown "$STAND_IN_PID"
  while [[ ! -e "$MARKS/running" ]]; do
    tries=$((tries + 1))
    if [[ $tries -gt 200 ]]; then
      echo "The stand-in app did not start." >&2
      exit 1
    fi
    sleep 0.05
  done
}

stand_in_is_running() {
  local state
  state="$(ps -p "$STAND_IN_PID" -o stat= 2>/dev/null || true)"
  state="${state// /}"
  [[ -n "$state" && "$state" != Z* ]]
}

start_stand_in finish
output="$(RECORD_IT_APP_DIR="$STAND_IN_APP" bash "$REPO_DIR/kill.sh" 2>/dev/null)"
assert_equal "$output" "Record It stopped."
if [[ ! -e "$MARKS/finished" ]] || stand_in_is_running; then
  echo "kill.sh returned before Record It had finished quitting." >&2
  exit 1
fi

start_stand_in hang
status=0
output="$(RECORD_IT_APP_DIR="$STAND_IN_APP" RECORD_IT_STOP_TIMEOUT=1 bash "$REPO_DIR/kill.sh" 2>&1)" || status=$?
assert_equal "$status" "0"
if stand_in_is_running; then
  echo "kill.sh left a Record It that ignored SIGTERM running." >&2
  exit 1
fi
if [[ "$output" != *"force quit"* ]]; then
  printf 'Expected kill.sh to say it force quit Record It, got <%s>\n' "$output" >&2
  exit 1
fi
STAND_IN_PID=""
assert_equal "$(RECORD_IT_APP_DIR="$STAND_IN_APP" bash "$REPO_DIR/kill.sh")" "No running Record It instance found."

echo "Installer and launcher checks passed."
