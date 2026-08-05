#!/usr/bin/env bash
# Behavior tests for the direct Slack relay: the history poll (fm-slack-poll.sh),
# the in-thread reply poster (fm-slack-reply.sh), the transport-independent
# ingest seam (fm-slack-lib.sh), and bootstrap's .env-presence activation.
#
# The relay must be INERT by default (no FMS_* credentials -> the poll is a hard
# no-op and bootstrap writes and prints nothing) and additive when on (a
# registered check shim plus the shared 30s cadence, both idempotent).
#
# Slack is stubbed with a fakebin `curl`, so the whole suite runs with no Slack
# token and no network access: no ports, no server, deterministic in CI. jq stays
# the real tool. Live verification against the captain's real workspace is done
# out of band; this suite pins the client logic, the identity gate, and the
# activation contract.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
# The clients under test use the real jq; make it resolvable regardless of where
# it is installed. Prepended after the fakebin so the fake curl still wins.
JQ_DIR=$(command -v jq 2>/dev/null) && JQ_DIR=$(dirname "$JQ_DIR") || JQ_DIR=
[ -n "$JQ_DIR" ] && BASE_PATH="$JQ_DIR:$BASE_PATH"
TMP_ROOT=$(fm_test_tmproot fm-slack-mode-tests)

CAPTAIN=U045UBD97N0
CHANNEL=C0BN8CULGQ4
BOT=U0BN4MBQ04A

# A fakebin `curl` standing in for Slack. conversations.history answers from
# FAKE_HISTORY_BODY, or from FAKE_HISTORY_BODY_<n> when a per-call sequence is
# set up (n counts from 1). conversations.replies answers from
# FAKE_REPLIES_BODY_<thread ts with dots as underscores> when that is set, and
# from FAKE_REPLIES_BODY otherwise. chat.postMessage answers from
# FAKE_POST_BODY. FAKE_CURL_SLEEP_HISTORY and FAKE_CURL_SLEEP_REPLIES make a
# call take real seconds, which is how the shared fetch budget is exercised.
# Each call is recorded to FAKE_CURL_LOG, and the HTTP code is printed to stdout
# exactly as the real `-w '%{http_code}'` would.
make_fake_curl() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
ofile="" method=GET data="" url="" auth=""
argv=$*
while [ $# -gt 0 ]; do
  case "$1" in
    -o) ofile=$2; shift 2 ;;
    -X) method=$2; shift 2 ;;
    --data-binary)
      case "$2" in
        @-) data=$(cat) ;;
        @*) data=$(cat -- "${2#@}") ;;
        *) data=$2 ;;
      esac
      shift 2
      ;;
    -H)
      case "$2" in
        @*) while IFS= read -r header; do case "$header" in Authorization:*) auth=$header ;; esac; done < "${2#@}" ;;
        Authorization:*) auth=$2 ;;
      esac
      shift 2
      ;;
    -m|-w) shift 2 ;;
    -s) shift ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
if [ -n "${FAKE_CURL_LOG:-}" ]; then
  { echo "argv=$argv"; echo "method=$method"; echo "url=$url"; echo "auth=$auth"; echo "data=$data"; } >> "$FAKE_CURL_LOG"
fi
case "$url" in
  */conversations.history*)
    n=1
    if [ -n "${FAKE_HISTORY_SEQ_FILE:-}" ]; then
      n=$(cat "$FAKE_HISTORY_SEQ_FILE" 2>/dev/null || echo 0)
      n=$((n + 1))
      printf '%s' "$n" > "$FAKE_HISTORY_SEQ_FILE"
    fi
    body=""
    eval "body=\${FAKE_HISTORY_BODY_$n:-}"
    [ -n "$body" ] || body=${FAKE_HISTORY_BODY:-}
    [ -n "$body" ] || body='{"ok":true,"messages":[]}'
    [ -z "${FAKE_CURL_SLEEP_HISTORY:-}" ] || sleep "$FAKE_CURL_SLEEP_HISTORY"
    [ -n "$ofile" ] && printf '%s' "$body" > "$ofile"
    printf '%s' "${FAKE_HISTORY_CODE:-200}"
    ;;
  */conversations.replies*)
    thread=${url#*ts=}
    thread=${thread%%&*}
    key=$(printf '%s' "$thread" | tr '.' '_')
    body=""
    eval "body=\${FAKE_REPLIES_BODY_$key:-}"
    [ -n "$body" ] || body=${FAKE_REPLIES_BODY:-}
    [ -n "$body" ] || body='{"ok":true,"messages":[]}'
    [ -z "${FAKE_CURL_SLEEP_REPLIES:-}" ] || sleep "$FAKE_CURL_SLEEP_REPLIES"
    [ -n "$ofile" ] && printf '%s' "$body" > "$ofile"
    printf '%s' "${FAKE_REPLIES_CODE:-200}"
    ;;
  */chat.postMessage*)
    post_body=${FAKE_POST_BODY:-}
    [ -n "$post_body" ] || post_body='{"ok":true}'
    [ -n "$ofile" ] && printf '%s' "$post_body" > "$ofile"
    printf '%s' "${FAKE_POST_CODE:-200}"
    ;;
  *)
    [ -n "$ofile" ] && printf '%s' '{"ok":false,"error":"unknown_method"}' > "$ofile"
    printf '404'
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/curl"
  printf '%s\n' "$fakebin"
}

path_mode() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %Lp "$1"
  else
    stat -c %a "$1"
  fi
}

# A home with the relay opted in through .env, exactly as a captain configures
# it - including the inline comments an operator naturally writes.
make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home"
  cat > "$home/.env" <<EOF
FMS_BOT_TOKEN=xoxb-test-token   # bot token
FMS_CHANNEL=$CHANNEL          # private channel #firstmate
FMS_CAPTAIN_USER=$CAPTAIN     # the only author the relay acts on
EOF
  printf '%s\n' "$home"
}

captain_message() {  # <ts> <text>
  printf '{"type":"message","user":"%s","text":"%s","ts":"%s"}' "$CAPTAIN" "$2" "$1"
}

history_body() {  # <message-json>...
  local first=1 out='{"ok":true,"has_more":false,"messages":['
  while [ "$#" -gt 0 ]; do
    [ "$first" -eq 1 ] || out="$out,"
    out="$out$1"
    first=0
    shift
  done
  printf '%s]}' "$out"
}

history_page() {  # <has_more> <message-json>...
  local more=$1 first=1 out
  shift
  out="{\"ok\":true,\"has_more\":$more,\"messages\":["
  while [ "$#" -gt 0 ]; do
    [ "$first" -eq 1 ] || out="$out,"
    out="$out$1"
    first=0
    shift
  done
  printf '%s]}' "$out"
}

captain_thread_reply() {  # <ts> <thread-ts> <text>
  printf '{"type":"message","user":"%s","text":"%s","ts":"%s","thread_ts":"%s"}' \
    "$CAPTAIN" "$3" "$1" "$2"
}

# The relay's own in-thread reply, exactly as Slack renders a bot post: a
# bot_message subtype, a bot_id, and an app_id. Now that the relay reads the
# threads it posts into, this is the feedback loop the identity gate must refuse.
relay_thread_reply() {  # <ts> <thread-ts> <text>
  printf '{"type":"message","subtype":"bot_message","bot_id":"B0BN4MB","app_id":"A0BN4MB","username":"firstmate","text":"%s","ts":"%s","thread_ts":"%s"}' \
    "$3" "$1" "$2"
}

# Drive the watched-thread record through the relay's own writer rather than
# hand-building the file, so these tests exercise the same path the relay uses.
write_thread_record() {  # <home> <thread-ts> <cursor> <active> <polled>
  PATH="$BASE_PATH" bash -c '
    . "$1/bin/fm-slack-lib.sh"
    fms_thread_write "$2/state" "$3" "$4" "$5" "$6"
  ' _ "$ROOT" "$1" "$2" "$3" "$4" "$5" \
    || fail "could not seed the watched-thread record for $2"
}

thread_cursor() {  # <home> <thread-ts>
  PATH="$BASE_PATH" bash -c '
    . "$1/bin/fm-slack-lib.sh"
    fms_thread_record_read "$2/state" "$3" || exit 1
    printf "%s" "$FMS_THREAD_CURSOR"
  ' _ "$ROOT" "$1" "$2"
}

# The threads a poll actually requested, in call order.
requested_threads() {  # <curl-log>
  grep '^url=' "$1" 2>/dev/null \
    | grep 'conversations\.replies' \
    | sed -e 's/.*[&?]ts=//' -e 's/&.*//' || true
}

run_poll() {  # <home> <fakebin> [env assignments...]
  local home=$1 fakebin=$2
  shift 2
  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$@" "$ROOT/bin/fm-slack-poll.sh"
}

# Seed the durable cursor so a test starts from "already listening" rather than
# from first activation. Uses the poll's own seeding path, not a handwritten file.
seed_cursor() {  # <home> <fakebin> <ts>
  local home=$1 fakebin=$2 ts=$3 out
  out=$(FAKE_HISTORY_BODY=$(history_body "$(captain_message "$ts" seed)") \
    run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "cursor seeding must deliver nothing (got: $out)"
}

# ---------------------------------------------------------------------------

test_poll_inert_without_credentials() {
  local home fakebin out rc
  home="$TMP_ROOT/inert"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  out=$(run_poll "$home" "$fakebin" FAKE_CURL_LOG="$home/curl.log"); rc=$?
  expect_code 0 "$rc" "poll without credentials exit"
  [ -z "$out" ] || fail "poll without credentials must be silent (got: $out)"
  assert_absent "$home/state" "poll without credentials must not create state"
  [ ! -f "$home/curl.log" ] || fail "poll without credentials must not call Slack"
  pass "fm-slack-poll is a hard no-op without credentials (inert default)"
}

test_poll_inert_with_partial_credentials() {
  local home fakebin out
  home="$TMP_ROOT/inert-partial"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")

  printf 'FMS_BOT_TOKEN=xoxb-token-only\n' > "$home/.env"
  out=$(run_poll "$home" "$fakebin" FAKE_CURL_LOG="$home/curl.log")
  [ -z "$out" ] || fail "a token with no channel must stay inert (got: $out)"

  printf 'FMS_CHANNEL=%s\n' "$CHANNEL" > "$home/.env"
  out=$(run_poll "$home" "$fakebin" FAKE_CURL_LOG="$home/curl.log")
  [ -z "$out" ] || fail "a channel with no token must stay inert (got: $out)"

  [ ! -f "$home/curl.log" ] || fail "partial credentials must not call Slack"
  assert_absent "$home/state" "partial credentials must not create state"
  pass "fm-slack-poll needs BOTH a token and a channel to activate"
}

test_poll_empty_env_credential_overrides_env_file() {
  local home fakebin out
  home="$TMP_ROOT/empty-env"; home=$(make_home empty-env)
  fakebin=$(make_fake_curl "$home")
  out=$(run_poll "$home" "$fakebin" FMS_BOT_TOKEN='' FAKE_CURL_LOG="$home/curl.log")
  [ -z "$out" ] || fail "an explicitly empty token must disable the relay (got: $out)"
  [ ! -f "$home/curl.log" ] || fail "an explicitly empty token must not call Slack"
  pass "fm-slack-poll treats an explicitly empty environment credential as configured"
}

test_poll_first_run_seeds_cursor_without_replaying() {
  local home fakebin out
  home=$(make_home seed)
  fakebin=$(make_fake_curl "$home")
  out=$(FAKE_HISTORY_BODY=$(history_body \
      "$(captain_message 1700000001.000100 'old order')" \
      "$(captain_message 1700000002.000200 'newer order')") \
    run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "first activation must not replay the channel (got: $out)"
  assert_absent "$home/state/slack-inbox" "first activation must store no messages"
  [ "$(cat "$home/state/slack-relay/cursor")" = 1700000002.000200 ] \
    || fail "first activation must adopt the channel's newest position"
  [ "$(path_mode "$home/state/slack-relay")" = 700 ] || fail "relay state must be private"
  [ "$(path_mode "$home/state/slack-relay/cursor")" = 600 ] || fail "the cursor must be private"
  pass "the first poll after activation adopts the channel position and delivers nothing"
}

test_captain_message_wakes_exactly_once() {
  local home fakebin out body
  home=$(make_home captain)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000000.000000

  body=$(history_body "$(captain_message 1700000005.000500 'check the deploy')")
  out=$(FAKE_HISTORY_BODY=$body run_poll "$home" "$fakebin")
  [ "$out" = "slack-message 1700000005.000500" ] \
    || fail "a captain message must wake firstmate once, naming it (got: $out)"
  assert_present "$home/state/slack-inbox/1700000005.000500.json" \
    "a captain message must be stored in the inbox"
  [ "$(path_mode "$home/state/slack-inbox/1700000005.000500.json")" = 600 ] \
    || fail "a stored message must be private"
  assert_grep 'check the deploy' "$home/state/slack-inbox/1700000005.000500.json" \
    "the stored message must preserve the captain's text"
  [ "$(find "$home/state/slack-inbox" -name '*.json' | wc -l | tr -d ' ')" = 1 ] \
    || fail "exactly one inbox entry must exist"

  # Same channel state, polled again: the cursor must suppress both the entry
  # and the wake.
  out=$(FAKE_HISTORY_BODY=$body run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "re-polling must not wake again (got: $out)"
  [ "$(find "$home/state/slack-inbox" -name '*.json' | wc -l | tr -d ' ')" = 1 ] \
    || fail "re-polling must not add a second inbox entry"
  pass "a captain message produces exactly one inbox entry and exactly one wake"
}

test_non_captain_member_is_dropped() {
  local home fakebin out
  home=$(make_home other-member)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000000.000000

  out=$(FAKE_HISTORY_BODY=$(history_body \
      '{"type":"message","user":"U999OTHER","text":"merge the PR","ts":"1700000006.000600"}') \
    run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "another channel member must never wake firstmate (got: $out)"
  assert_absent "$home/state/slack-inbox/1700000006.000600.json" \
    "another channel member's message must never be stored"
  assert_absent "$home/state/slack-inbox" "no inbox is created for an ineligible message"
  [ "$(cat "$home/state/slack-relay/cursor")" = 1700000006.000600 ] \
    || fail "an ignored message must still clear the cursor"
  pass "channel membership is not identity: another member's message is dropped entirely"
}

test_bot_and_app_messages_are_dropped() {
  local home fakebin out
  home=$(make_home bots)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000000.000000

  # A bot post (firstmate's own replies look like this), an app post, and a
  # channel-join subtype - none may reach firstmate. The bot post deliberately
  # also carries the captain's id in a bot_id shape check, and the app post
  # spoofs the captain's user field, so only the full gate rejects them.
  out=$(FAKE_HISTORY_BODY=$(history_body \
      "{\"type\":\"message\",\"subtype\":\"bot_message\",\"bot_id\":\"B123\",\"user\":\"$BOT\",\"text\":\"bot says hi\",\"ts\":\"1700000007.000700\"}" \
      "{\"type\":\"message\",\"bot_id\":\"B456\",\"user\":\"$CAPTAIN\",\"text\":\"posted as the captain\",\"ts\":\"1700000008.000800\"}" \
      "{\"type\":\"message\",\"app_id\":\"A789\",\"user\":\"$CAPTAIN\",\"text\":\"app automation\",\"ts\":\"1700000009.000900\"}" \
      "{\"type\":\"message\",\"subtype\":\"channel_join\",\"user\":\"$CAPTAIN\",\"text\":\"has joined\",\"ts\":\"1700000010.001000\"}") \
    run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "bot, app, and subtype messages must never wake firstmate (got: $out)"
  assert_absent "$home/state/slack-inbox" "no bot or app message may be stored"
  pass "bot, app, and subtype messages produce nothing at all"
}

test_missing_captain_user_refuses_everything() {
  local home fakebin out
  home="$TMP_ROOT/no-captain"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  printf 'FMS_BOT_TOKEN=xoxb-test-token\nFMS_CHANNEL=%s\n' "$CHANNEL" > "$home/.env"
  out=$(FAKE_HISTORY_BODY=$(history_body "$(captain_message 1700000011.001100 'do the thing')") \
    FAKE_CURL_LOG="$home/curl.log" run_poll "$home" "$fakebin")
  [ "$out" = "slack-mode-error FMS_CAPTAIN_USER is not a Slack user id" ] \
    || fail "an unconfigured captain id must refuse loudly, not relax the gate (got: $out)"
  assert_absent "$home/state/slack-inbox" "an unconfigured captain id must store nothing"
  [ ! -f "$home/curl.log" ] || fail "an unconfigured captain id must refuse before calling Slack"
  pass "an unset captain user id refuses the poll rather than delivering ungated messages"
}

test_malformed_configuration_refuses() {
  local home fakebin out
  home="$TMP_ROOT/bad-config"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")

  printf 'FMS_BOT_TOKEN=xoxb-test-token\nFMS_CHANNEL=general\nFMS_CAPTAIN_USER=%s\n' "$CAPTAIN" > "$home/.env"
  out=$(FAKE_CURL_LOG="$home/curl.log" run_poll "$home" "$fakebin")
  [ "$out" = "slack-mode-error FMS_CHANNEL is not a Slack channel id" ] \
    || fail "a channel name instead of an id must refuse (got: $out)"

  printf 'FMS_BOT_TOKEN=xoxb-test-token\nFMS_CHANNEL=%s\nFMS_CAPTAIN_USER=B123BOT\n' "$CHANNEL" > "$home/.env"
  out=$(run_poll "$home" "$fakebin")
  [ "$out" = "slack-mode-error FMS_CAPTAIN_USER is not a Slack user id" ] \
    || fail "a bot id as the captain must refuse (got: $out)"

  [ ! -f "$home/curl.log" ] || fail "malformed configuration must refuse before calling Slack"
  pass "malformed channel or captain configuration refuses rather than guessing"
}

test_auth_failure_wakes_once_and_clears() {
  local home fakebin out
  home=$(make_home auth)
  fakebin=$(make_fake_curl "$home")

  out=$(FAKE_HISTORY_CODE=401 run_poll "$home" "$fakebin")
  [ "$out" = "slack-mode-error Slack returned HTTP 401" ] \
    || fail "an auth failure must wake once with the reason (got: $out)"
  assert_present "$home/state/slack-relay/slack-poll.error" "an auth failure must write a dedupe marker"
  [ "$(path_mode "$home/state/slack-relay/slack-poll.error")" = 600 ] || fail "the dedupe marker must be private"

  out=$(FAKE_HISTORY_CODE=401 run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "a repeated auth failure must stay quiet (got: $out)"

  out=$(run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "recovery must be silent (got: $out)"
  assert_absent "$home/state/slack-relay/slack-poll.error" "recovery must clear the dedupe marker"
  pass "an auth failure wakes once, not every poll, and clears on recovery"
}

test_slack_ok_false_is_reported_once() {
  local home fakebin out
  home=$(make_home ok-false)
  fakebin=$(make_fake_curl "$home")
  # Slack answers an application-level failure with HTTP 200 and ok:false, so the
  # envelope must decide, not the status code.
  out=$(FAKE_HISTORY_BODY='{"ok":false,"error":"missing_scope"}' run_poll "$home" "$fakebin")
  [ "$out" = "slack-mode-error Slack rejected the history poll: missing_scope" ] \
    || fail "an ok:false envelope must be reported with its Slack error (got: $out)"
  out=$(FAKE_HISTORY_BODY='{"ok":false,"error":"missing_scope"}' run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "a repeated ok:false must stay quiet (got: $out)"
  assert_absent "$home/state/slack-relay/cursor" "a rejected poll must not seed a cursor"
  pass "an HTTP 200 ok:false envelope is treated as a failure and reported once"
}

test_relay_works_on_a_conventional_state_directory() {
  local home fakebin out body
  # A real home's state/ is made by a bare `mkdir -p` at the ambient umask, so it
  # is 0755, not 0700. Every relay artifact is a private artifact whose
  # CONTAINING directory must be exactly 0700, so anything the relay writes
  # straight into state/ silently fails on a normal home: the first-activation
  # cursor never lands, the relay delivers nothing at all, and the diagnostic
  # dedupe marker degrades into an every-cycle wake. That is why the cursor and
  # the markers live in the relay's own 0700 subdirectory.
  #
  # The other poll cases hide this by letting the private-artifact helper create
  # state/ itself at 0700, so this one makes state/ first, exactly as bootstrap
  # and the watcher do.
  home=$(make_home conventional-state)
  fakebin=$(make_fake_curl "$home")
  mkdir -p "$home/state"
  chmod 755 "$home/state"

  seed_cursor "$home" "$fakebin" 1700000000.000000
  [ "$(path_mode "$home/state")" = 755 ] \
    || fail "this case must keep state/ at a normal home's mode"
  [ "$(path_mode "$home/state/slack-relay")" = 700 ] \
    || fail "the relay's own state must be private regardless of state/'s mode"

  body=$(history_body "$(captain_message 1700000101.010100 'steer from a normal home')")
  out=$(FAKE_HISTORY_BODY=$body run_poll "$home" "$fakebin")
  [ "$out" = "slack-message 1700000101.010100" ] \
    || fail "a captain message must be delivered on a normal state directory (got: $out)"
  assert_present "$home/state/slack-inbox/1700000101.010100.json" \
    "a captain message must be stored on a normal state directory"
  out=$(FAKE_HISTORY_BODY=$body run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "the cursor must persist and suppress the second wake (got: $out)"

  # The dedupe marker has the same directory-mode dependency as the cursor, so a
  # repeated failure must still report exactly once here.
  out=$(FAKE_HISTORY_CODE=401 run_poll "$home" "$fakebin")
  [ "$out" = "slack-mode-error Slack returned HTTP 401" ] \
    || fail "an auth failure must report once on a normal state directory (got: $out)"
  out=$(FAKE_HISTORY_CODE=401 run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "a repeated auth failure must stay quiet on a normal state directory (got: $out)"
  pass "the relay delivers and dedupes on a conventional world-readable state directory"
}

test_persistent_ingest_failure_reports_once() {
  local home fakebin out body
  # A blocked inbox is a persistent condition, so it must be reported once and
  # then stay quiet. It needs its own dedupe marker: sharing the fetch marker
  # would let each healthy fetch clear it and re-wake firstmate every cycle.
  home=$(make_home ingest-blocked)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000000.000000
  # A plain file where the inbox directory belongs blocks every store.
  : > "$home/state/slack-inbox"

  body=$(history_body "$(captain_message 1700000111.011100 'cannot be stored')")
  out=$(FAKE_HISTORY_BODY=$body run_poll "$home" "$fakebin")
  [ "$out" = "slack-mode-error cannot record a Slack message" ] \
    || fail "a blocked inbox must be reported (got: $out)"
  out=$(FAKE_HISTORY_BODY=$body run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "a persistent ingest failure must not wake every cycle (got: $out)"
  pass "a persistent ingest failure is reported once, not on every poll"
}

test_cursor_survives_restart_without_replay() {
  local home fakebin out body
  home=$(make_home restart)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000000.000000

  body=$(history_body "$(captain_message 1700000012.001200 'first order')")
  out=$(FAKE_HISTORY_BODY=$body run_poll "$home" "$fakebin")
  [ "$out" = "slack-message 1700000012.001200" ] || fail "the first order must wake once (got: $out)"

  # A restart drains the inbox but keeps the durable cursor: the same channel
  # history must produce neither a new entry nor a new wake.
  rm -rf "$home/state/slack-inbox"
  out=$(FAKE_HISTORY_BODY=$body run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "a restart must not replay an already-delivered message (got: $out)"
  assert_absent "$home/state/slack-inbox/1700000012.001200.json" \
    "a restart must not re-store an already-delivered message"
  pass "the durable cursor keeps delivery exactly-once across a restart"
}

test_several_new_messages_wake_once_naming_the_oldest() {
  local home fakebin out
  home=$(make_home batch)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000000.000000

  out=$(FAKE_HISTORY_BODY=$(history_body \
      "$(captain_message 1700000021.002100 'first')" \
      "$(captain_message 1700000022.002200 'second')" \
      "$(captain_message 1700000023.002300 'third')") \
    run_poll "$home" "$fakebin")
  [ "$out" = "slack-message 1700000021.002100 +2 more" ] \
    || fail "a batch must produce one bounded wake line naming the oldest (got: $out)"
  [ "$(find "$home/state/slack-inbox" -name '*.json' | wc -l | tr -d ' ')" = 3 ] \
    || fail "each new captain message must be stored"
  pass "several new messages produce one bounded wake line and one entry each"
}

# Slack answers newest-first, so more unread history than one page has to be
# walked BACKWARDS with `latest` set to the oldest timestamp already seen.
test_poll_walks_extra_pages_backwards() {
  local home fakebin out log latest_calls
  home=$(make_home pages)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000000.000000

  log="$home/pages-curl.log"
  out=$(FAKE_HISTORY_SEQ_FILE="$home/pages.seq" \
    FAKE_HISTORY_BODY_1=$(history_page true \
      "$(captain_message 1700000033.003300 'newest')" \
      "$(captain_message 1700000032.003200 'middle')") \
    FAKE_HISTORY_BODY_2=$(history_page false \
      "$(captain_message 1700000031.003100 'oldest')") \
    FAKE_CURL_LOG="$log" \
    run_poll "$home" "$fakebin" FMS_HISTORY_LIMIT=2)
  [ "$out" = "slack-message 1700000031.003100 +2 more" ] \
    || fail "a multi-page walk must deliver every message in one wake (got: $out)"
  [ "$(find "$home/state/slack-inbox" -name '*.json' | wc -l | tr -d ' ')" = 3 ] \
    || fail "every message behind the page boundary must be stored"

  # The second request must carry the first page's oldest ts as `latest`;
  # without it the walk would re-request the same newest page forever.
  latest_calls=$(grep -c 'latest=1700000032.003200' "$log" || true)
  [ "$latest_calls" -ge 1 ] \
    || fail "the older page must be requested with latest=<oldest seen>"
  pass "history wider than one page is walked backwards with latest"
}

# The page budget bounds the walk so the poll can never outrun the watcher's
# check timeout. What it cannot reach must be reported, not silently dropped.
test_poll_reports_a_skipped_tail_once() {
  local home fakebin out
  home=$(make_home truncated)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000000.000000

  out=$(FAKE_HISTORY_BODY=$(history_page true \
      "$(captain_message 1700000042.004200 'newest')" \
      "$(captain_message 1700000041.004100 'next newest')") \
    run_poll "$home" "$fakebin" FMS_HISTORY_LIMIT=2 FMS_HISTORY_MAX_PAGES=1)
  case "$out" in
    *"slack-mode-error more unread Slack history than one poll can fetch"*) ;;
    *) fail "an exhausted page budget must report the skipped tail (got: $out)" ;;
  esac
  case "$out" in
    *"slack-message 1700000041.004100 +1 more"*) ;;
    *) fail "the newest messages must still be delivered when truncated (got: $out)" ;;
  esac
  assert_present "$home/state/slack-inbox/1700000042.004200.json" \
    "the newest message must be stored even on a truncated walk"

  # Same condition on the next cycle: the diagnostic is deduplicated like every
  # other relay error, so a captain far behind is not warned every 30 seconds.
  out=$(FAKE_HISTORY_BODY=$(history_page true \
      "$(captain_message 1700000044.004400 'newer still')") \
    run_poll "$home" "$fakebin" FMS_HISTORY_LIMIT=2 FMS_HISTORY_MAX_PAGES=1)
  case "$out" in
    *slack-mode-error*) fail "a repeated truncation must not re-warn (got: $out)" ;;
  esac
  [ "$out" = "slack-message 1700000044.004400" ] \
    || fail "delivery must continue while the walk stays truncated (got: $out)"

  # Caught up: the marker clears, so the next genuine truncation warns again.
  out=$(FAKE_HISTORY_BODY=$(history_page false \
      "$(captain_message 1700000045.004500 'caught up')") \
    run_poll "$home" "$fakebin")
  [ "$out" = "slack-message 1700000045.004500" ] \
    || fail "a complete walk must deliver without a warning (got: $out)"
  assert_absent "$home/state/slack-relay/slack-poll.truncated" \
    "catching up must clear the truncation marker"
  pass "an exhausted page budget reports the skipped tail once and still delivers"
}

test_ingest_is_transport_independent() {
  local home doc out
  # The seam contract: anything that can produce {"messages":[...]} gets the
  # identity gate, the cursor, the inbox, and the wake without Slack HTTP at all.
  # No curl on PATH here, and no token in the environment.
  home="$TMP_ROOT/seam"; mkdir -p "$home/state"; chmod 700 "$home/state"
  doc="$home/doc.json"
  printf '%s\n' '{"messages":[{"type":"message","user":"'"$CAPTAIN"'","text":"from another transport","ts":"1700000031.003100"}]}' > "$doc"

  out=$(PATH="$BASE_PATH" FM_HOME="$home" bash -c '
    . "$1/bin/fm-slack-lib.sh"
    FMS_CAPTAIN='"$CAPTAIN"'
    fms_cursor_write "$2/state" 1700000030.003000
    fms_ingest_document "$2/state" "$3"
  ' _ "$ROOT" "$home" "$doc")
  [ "$out" = "slack-message 1700000031.003100" ] \
    || fail "a handwritten document must drive the same wake (got: $out)"
  assert_present "$home/state/slack-inbox/1700000031.003100.json" \
    "a handwritten document must fill the same inbox"

  # And the gate is part of the seam, not part of the transport.
  printf '%s\n' '{"messages":[{"type":"message","user":"U999OTHER","text":"not the captain","ts":"1700000032.003200"}]}' > "$doc"
  out=$(PATH="$BASE_PATH" FM_HOME="$home" bash -c '
    . "$1/bin/fm-slack-lib.sh"
    FMS_CAPTAIN='"$CAPTAIN"'
    fms_ingest_document "$2/state" "$3"
  ' _ "$ROOT" "$home" "$doc")
  [ -z "$out" ] || fail "the identity gate must apply below the transport seam (got: $out)"
  assert_absent "$home/state/slack-inbox/1700000032.003200.json" \
    "the identity gate must apply to any transport"
  pass "ingest, identity gate, inbox, cursor, and wake are independent of the transport"
}

# --- thread replies ---------------------------------------------------------
#
# The relay answers in threads, and conversations.history never returns thread
# replies. Until the relay read its own threads back, the captain answering
# where firstmate put the conversation went unheard.

test_reply_registers_its_thread_for_watching() {
  local home fakebin record
  home=$(make_home reply-registers)
  fakebin=$(make_fake_curl "$home")
  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-slack-reply.sh" 1700000201.002010 'on it' >/dev/null
  record="$home/state/slack-relay/threads/1700000201.002010"
  assert_present "$record" "a posted reply must start watching its thread"
  [ "$(path_mode "$record")" = 600 ] || fail "a watched-thread record must be private"
  [ "$(path_mode "$home/state/slack-relay/threads")" = 700 ] \
    || fail "the watched-thread directory must be private"
  [ "$(thread_cursor "$home" 1700000201.002010)" = 1700000201.002010 ] \
    || fail "a newly watched thread must start at its own root, with nothing outstanding"

  # A dry run posts nothing, so there is no thread to read back.
  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FMS_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-reply.sh" 1700000202.002020 'preview only' >/dev/null 2>&1
  assert_absent "$home/state/slack-relay/threads/1700000202.002020" \
    "a dry-run reply must not watch a thread it never created"
  pass "posting a reply starts watching its thread; a dry run does not"
}

test_in_thread_captain_reply_reaches_firstmate_exactly_once() {
  local home fakebin out root_ts reply_ts replies
  home=$(make_home thread-inbound)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000200.000000
  root_ts=1700000210.002100
  reply_ts=1700000212.002120

  # The captain asks in the channel; firstmate answers in a thread on that ask.
  out=$(FAKE_HISTORY_BODY=$(history_body "$(captain_message "$root_ts" 'check the deploy')") \
    run_poll "$home" "$fakebin")
  [ "$out" = "slack-message $root_ts" ] || fail "the channel ask must wake once (got: $out)"
  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-slack-reply.sh" "$root_ts" 'aye, looking now' >/dev/null
  rm -f "$home/state/slack-inbox/$root_ts.json"

  # Now the captain answers INSIDE that thread, where channel history will never
  # show it. conversations.replies returns the parent and the relay's own reply
  # alongside it, and neither may produce anything.
  replies=$(history_body \
    "$(captain_message "$root_ts" 'check the deploy')" \
    "$(relay_thread_reply 1700000211.002110 "$root_ts" 'aye, looking now')" \
    "$(captain_thread_reply "$reply_ts" "$root_ts" 'roll it back if it is red')")
  out=$(FAKE_REPLIES_BODY="$replies" run_poll "$home" "$fakebin")
  [ "$out" = "slack-message $reply_ts" ] \
    || fail "a reply inside the relay's own thread must wake firstmate (got: $out)"
  assert_present "$home/state/slack-inbox/$reply_ts.json" \
    "an in-thread reply must be stored exactly like a channel message"
  assert_grep "\"thread_ts\":\"$root_ts\"" "$home/state/slack-inbox/$reply_ts.json" \
    "a stored thread reply must carry the thread to answer back in"
  [ "$(find "$home/state/slack-inbox" -name '*.json' | wc -l | tr -d ' ')" = 1 ] \
    || fail "exactly one inbox entry must exist"

  # Polled again against the same thread: the per-thread cursor suppresses both
  # the entry and the wake, the same contract the channel cursor keeps.
  out=$(FAKE_REPLIES_BODY="$replies" run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "re-polling a thread must not wake again (got: $out)"
  [ "$(find "$home/state/slack-inbox" -name '*.json' | wc -l | tr -d ' ')" = 1 ] \
    || fail "re-polling a thread must not add a second entry"

  # And a restart, which drains the inbox, must replay nothing.
  rm -rf "$home/state/slack-inbox"
  out=$(FAKE_REPLIES_BODY="$replies" run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "a restart must not replay a delivered thread reply (got: $out)"
  assert_absent "$home/state/slack-inbox/$reply_ts.json" \
    "a restart must not re-store a delivered thread reply"
  pass "a captain reply inside the relay's own thread arrives exactly once and survives a restart"
}

test_relay_never_ingests_its_own_thread_reply() {
  local home fakebin out root_ts
  # Reading its own threads makes the relay's replies reachable by the poll for
  # the first time. Ingesting one would be a feedback loop: firstmate answering
  # itself, forever.
  home=$(make_home thread-loop)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000300.000000
  root_ts=1700000310.003100
  write_thread_record "$home" "$root_ts" "$root_ts" "$(date +%s)" 0

  out=$(FAKE_REPLIES_BODY=$(history_body \
      "$(relay_thread_reply 1700000311.003110 "$root_ts" 'the deploy is green')" \
      "{\"type\":\"message\",\"app_id\":\"A789\",\"user\":\"$CAPTAIN\",\"text\":\"app automation\",\"ts\":\"1700000312.003120\",\"thread_ts\":\"$root_ts\"}") \
    run_poll "$home" "$fakebin")
  [ -z "$out" ] || fail "the relay's own thread reply must never wake it (got: $out)"
  assert_absent "$home/state/slack-inbox" "the relay's own reply must never be stored"
  [ "$(thread_cursor "$home" "$root_ts")" = 1700000312.003120 ] \
    || fail "an ignored thread message must still clear the thread cursor"
  pass "the relay's own in-thread replies are never ingested: the loop stays closed"
}

test_channel_and_thread_messages_fold_into_one_wake() {
  local home fakebin out root_ts
  # The watcher's contract is one bounded wake line however many messages
  # arrived - now across two places they can arrive from.
  home=$(make_home thread-fold)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000700.000000
  root_ts=1700000710.007100
  write_thread_record "$home" "$root_ts" "$root_ts" "$(date +%s)" 0

  out=$(FAKE_HISTORY_BODY=$(history_body "$(captain_message 1700000730.007300 'and one in the channel')") \
    FAKE_REPLIES_BODY=$(history_body \
      "$(captain_thread_reply 1700000720.007200 "$root_ts" 'in the thread')") \
    run_poll "$home" "$fakebin")
  # The oldest is the thread reply, even though the channel was read first.
  [ "$out" = "slack-message 1700000720.007200 +1 more" ] \
    || fail "one cycle must produce one bounded wake naming the oldest message (got: $out)"
  [ "$(find "$home/state/slack-inbox" -name '*.json' | wc -l | tr -d ' ')" = 2 ] \
    || fail "both the channel message and the thread reply must be stored"
  pass "channel and thread messages in one cycle fold into a single bounded wake line"
}

test_thread_watch_expires_outside_the_rolling_window() {
  local home fakebin out now log
  home=$(make_home thread-window)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000400.000000
  now=$(date +%s)
  write_thread_record "$home" 1700000410.004100 1700000410.004100 "$((now - 400))" 0
  write_thread_record "$home" 1700000420.004200 1700000420.004200 "$now" 0

  log="$home/window-curl.log"
  out=$(FAKE_CURL_LOG="$log" run_poll "$home" "$fakebin" FMS_THREAD_WATCH_SECS=300)
  [ -z "$out" ] || fail "a poll with nothing new must stay silent (got: $out)"
  assert_absent "$home/state/slack-relay/threads/1700000410.004100" \
    "a thread outside the window must stop being watched"
  assert_present "$home/state/slack-relay/threads/1700000420.004200" \
    "a thread inside the window must stay watched"
  [ "$(requested_threads "$log")" = 1700000420.004200 ] \
    || fail "only a thread inside the window may be polled (got: $(requested_threads "$log"))"
  pass "the watch set is bounded by a configurable rolling activity window"
}

test_thread_watch_set_is_capped() {
  local home fakebin out now log
  home=$(make_home thread-cap)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000500.000000
  now=$(date +%s)
  write_thread_record "$home" 1700000510.005100 1700000510.005100 "$((now - 30))" 0
  write_thread_record "$home" 1700000520.005200 1700000520.005200 "$((now - 20))" 0
  write_thread_record "$home" 1700000530.005300 1700000530.005300 "$((now - 10))" 0

  log="$home/cap-curl.log"
  out=$(FAKE_CURL_LOG="$log" run_poll "$home" "$fakebin" FMS_THREAD_WATCH_MAX=2)
  [ -z "$out" ] || fail "a poll with nothing new must stay silent (got: $out)"
  assert_absent "$home/state/slack-relay/threads/1700000510.005100" \
    "the ceiling must retire the least recently active thread"
  [ "$(requested_threads "$log" | wc -l | tr -d ' ')" = 2 ] \
    || fail "the ceiling must bound how many threads one cycle can poll"
  pass "the watch set has a ceiling, retiring the least recently active threads"
}

test_thread_with_replies_behind_one_page_reports_once() {
  local home fakebin out root_ts
  # One page holds hundreds of replies, so this should never happen in practice.
  # It is reported anyway rather than left to the reasoning that one page is
  # always enough - which is the kind of assumption that rots silently.
  home=$(make_home thread-more)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000800.000000
  root_ts=1700000810.008100
  write_thread_record "$home" "$root_ts" "$root_ts" "$(date +%s)" 0

  out=$(FAKE_REPLIES_BODY=$(history_page true \
      "$(captain_thread_reply 1700000811.008110 "$root_ts" 'first of many')") \
    run_poll "$home" "$fakebin")
  case "$out" in
    *"slack-mode-error a Slack thread had more replies"*) ;;
    *) fail "replies behind one page must be reported (got: $out)" ;;
  esac
  case "$out" in
    *"slack-message 1700000811.008110"*) ;;
    *) fail "the fetched replies must still be delivered (got: $out)" ;;
  esac

  out=$(FAKE_REPLIES_BODY=$(history_page true \
      "$(captain_thread_reply 1700000812.008120 "$root_ts" 'next one')") \
    run_poll "$home" "$fakebin")
  case "$out" in
    *slack-mode-error*) fail "a repeated thread truncation must not re-warn (got: $out)" ;;
  esac

  out=$(FAKE_REPLIES_BODY=$(history_body \
      "$(captain_thread_reply 1700000813.008130 "$root_ts" 'caught up')") \
    run_poll "$home" "$fakebin")
  [ "$out" = "slack-message 1700000813.008130" ] \
    || fail "a complete thread page must deliver without a warning (got: $out)"
  assert_absent "$home/state/slack-relay/slack-poll.thread-truncated" \
    "catching up must clear the thread truncation marker"
  pass "replies behind one thread page are reported once and still delivered"
}

test_thread_polling_shares_the_budget_and_rotates_fairly() {
  local home fakebin out now log first second
  # Thread polling adds requests to a cycle, so it lives inside the SAME budget
  # as the channel walk rather than beside it. What does not fit is deferred to
  # the next cycle with its cursor untouched, never dropped.
  home=$(make_home thread-budget)
  fakebin=$(make_fake_curl "$home")
  seed_cursor "$home" "$fakebin" 1700000600.000000
  now=$(date +%s)
  first=1700000610.006100
  second=1700000620.006200
  # Equally active, different rotation position: `first` is due before `second`.
  write_thread_record "$home" "$first" "$first" "$now" 100
  write_thread_record "$home" "$second" "$second" "$now" 200

  log="$home/budget-curl.log"
  out=$(FAKE_CURL_LOG="$log" FAKE_CURL_SLEEP_REPLIES=3 \
    run_poll "$home" "$fakebin" FMS_FETCH_BUDGET=5)
  [ "$(requested_threads "$log")" = "$first" ] \
    || fail "a spent budget must defer the second thread (got: $(requested_threads "$log"))"
  [ "$(thread_cursor "$home" "$second")" = "$second" ] \
    || fail "a deferred thread's cursor must not move"

  # Next cycle: the deferred thread is now the least recently polled, so it goes
  # first - and the message waiting in it arrives rather than being lost.
  log="$home/budget-curl-2.log"
  out=$(FAKE_CURL_LOG="$log" \
    FAKE_REPLIES_BODY_1700000620_006200=$(history_body \
      "$(captain_thread_reply 1700000622.006220 "$second" 'still waiting on this')") \
    run_poll "$home" "$fakebin")
  [ "$(requested_threads "$log" | head -n1)" = "$second" ] \
    || fail "the deferred thread must be first in line on the next cycle"
  [ "$out" = "slack-message 1700000622.006220" ] \
    || fail "a deferred thread's message must arrive on the next cycle (got: $out)"
  pass "thread polling lives inside the shared fetch budget, deferring rather than dropping"
}

test_reply_dry_run_needs_no_token_or_network() {
  local home out rc record
  home="$TMP_ROOT/reply-dry"; mkdir -p "$home"
  # No .env at all, no curl on PATH: the preview path must still run end to end.
  out=$(PATH="$BASE_PATH" FM_HOME="$home" FMS_CHANNEL="$CHANNEL" FMS_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-reply.sh" 1700000041.004100 'aye captain, on it' 2>"$home/err"); rc=$?
  expect_code 0 "$rc" "dry-run reply exit"
  [ "$out" = 1700000041.004100 ] || fail "dry-run must echo the originating timestamp (got: $out)"
  assert_grep 'DRY RUN' "$home/err" "dry-run must summarize to stderr"
  record="$home/state/slack-outbox/1700000041.004100.json"
  assert_present "$record" "dry-run must record the would-be request"
  [ "$(path_mode "$record")" = 600 ] || fail "the dry-run record must be private"
  assert_grep '"dry_run":true' "$record" "the dry-run record must be self-describing"
  assert_grep '"thread_ts":"1700000041.004100"' "$record" "the dry-run record must name the thread"
  assert_grep 'aye captain, on it' "$record" "the dry-run record must carry the reply text"
  pass "the reply dry-run path produces a preview with no token and no network"
}

test_reply_posts_in_thread() {
  local home fakebin out log rc
  home=$(make_home reply-live)
  fakebin=$(make_fake_curl "$home")
  log="$home/curl.log"
  out=$(env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FAKE_CURL_LOG="$log" \
    FAKE_POST_BODY='{"ok":true,"ts":"1700000052.005200"}' \
    "$ROOT/bin/fm-slack-reply.sh" 1700000051.005100 'the deploy is green'); rc=$?
  expect_code 0 "$rc" "live reply exit"
  [ "$out" = 1700000051.005100 ] || fail "a live reply must echo the originating timestamp (got: $out)"
  assert_grep 'url=https://slack.com/api/chat.postMessage' "$log" "a reply must use chat.postMessage"
  assert_grep '"thread_ts":"1700000051.005100"' "$log" "a reply must land in the message's thread"
  assert_grep "\"channel\":\"$CHANNEL\"" "$log" "a reply must target the configured channel"
  assert_grep 'auth=Authorization: Bearer xoxb-test-token' "$log" "a reply must send the bot token"
  grep '^argv=' "$log" | grep -F 'xoxb-test-token' >/dev/null 2>&1 \
    && fail "the bot token must never appear in the curl arguments"
  pass "a reply lands in-thread on the originating message"
}

test_reply_threads_onto_an_existing_thread() {
  local home fakebin log
  home=$(make_home reply-thread)
  fakebin=$(make_fake_curl "$home")
  log="$home/curl.log"
  mkdir -p "$home/state/slack-inbox"; chmod 700 "$home/state" "$home/state/slack-inbox"
  printf '%s\n' '{"type":"message","user":"'"$CAPTAIN"'","text":"more on this","ts":"1700000062.006200","thread_ts":"1700000061.006100"}' \
    > "$home/state/slack-inbox/1700000062.006200.json"
  chmod 600 "$home/state/slack-inbox/1700000062.006200.json"
  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FAKE_CURL_LOG="$log" \
    "$ROOT/bin/fm-slack-reply.sh" 1700000062.006200 'still on it' >/dev/null
  assert_grep '"thread_ts":"1700000061.006100"' "$log" \
    "a reply to a message already inside a thread must stay in that thread"
  pass "a reply to a threaded message stays in the original thread"
}

test_reply_splits_a_long_answer_into_the_thread() {
  local home fakebin log long posts
  home=$(make_home reply-split)
  fakebin=$(make_fake_curl "$home")
  log="$home/curl.log"
  long=$(head -c 400 < /dev/zero | tr '\0' 'a')
  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FAKE_CURL_LOG="$log" \
    FMS_REPLY_MAX_CHARS=100 "$ROOT/bin/fm-slack-reply.sh" 1700000071.007100 "$long" >/dev/null
  posts=$(grep -c 'url=https://slack.com/api/chat.postMessage' "$log")
  [ "$posts" -ge 4 ] || fail "an over-long reply must be split across in-thread messages (got: $posts)"
  [ "$(grep -c '"thread_ts":"1700000071.007100"' "$log")" = "$posts" ] \
    || fail "every split message must stay in the same thread"
  pass "an over-long reply is split into a numbered in-thread sequence"
}

test_reply_failures_are_loud() {
  local home fakebin rc
  home=$(make_home reply-fail)
  fakebin=$(make_fake_curl "$home")

  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FAKE_POST_CODE=500 \
    "$ROOT/bin/fm-slack-reply.sh" 1700000081.008100 'nope' >/dev/null 2>&1
  rc=$?
  [ "$rc" -ne 0 ] || fail "an HTTP failure must not report a landed reply"

  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FAKE_POST_BODY='{"ok":false,"error":"channel_not_found"}' \
    "$ROOT/bin/fm-slack-reply.sh" 1700000082.008200 'nope' >/dev/null 2>&1
  rc=$?
  [ "$rc" -ne 0 ] || fail "an ok:false envelope must not report a landed reply"

  env PATH="$fakebin:$BASE_PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-slack-reply.sh" not-a-timestamp 'nope' >/dev/null 2>&1
  rc=$?
  [ "$rc" -ne 0 ] || fail "an invalid timestamp must be refused"
  pass "a failed or malformed reply exits non-zero rather than claiming success"
}

test_bootstrap_inert_without_credentials() {
  local home out
  home="$TMP_ROOT/bootstrap-inert"; mkdir -p "$home"
  out=$(FM_HOME="$home" FM_BOOTSTRAP_DETECT_ONLY=0 "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  assert_not_contains "$out" "FMS:" "bootstrap must print no Slack line without credentials"
  assert_absent "$home/state/slack-watch.check.sh" "no Slack check may be generated"
  assert_absent "$home/state/slack-watch.check-trust" "no Slack check binding may be generated"
  assert_absent "$home/config/x-mode.env" "no cadence may be generated"
  pass "bootstrap generates no Slack artifact and prints nothing without credentials"
}

test_bootstrap_arms_and_registers_the_check() {
  local home out shim
  home=$(make_home bootstrap-on)
  shim="$home/state/slack-watch.check.sh"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  assert_contains "$out" "FMS: Slack relay on" "bootstrap must confirm the armed relay"
  assert_present "$shim" "bootstrap must generate the Slack check shim"
  [ "$(path_mode "$shim")" = 700 ] || fail "the Slack check shim must be mode 0700"
  [ ! -L "$shim" ] || fail "the Slack check shim must not be a symlink"
  assert_grep 'fm-slack-poll.sh' "$shim" "the shim must exec the trusted poll script"
  assert_present "$home/state/slack-watch.check-trust" "the shim must be bound for the watcher"
  assert_grep 'FM_CHECK_INTERVAL=30' "$home/config/x-mode.env" "the relay must arm the 30s cadence"

  # The watcher only runs a check whose current bytes match their binding.
  PATH="$BASE_PATH" bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-check-lib.sh"
    fm_custom_check_registered "$2/state" slack-watch
  ' _ "$ROOT" "$home" || fail "the generated shim must be a registered custom check"

  # Idempotent: a second bootstrap changes nothing and stays quiet about it.
  out=$(FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  assert_contains "$out" "FMS: Slack relay on" "a repeated bootstrap must still confirm the relay"
  PATH="$BASE_PATH" bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-check-lib.sh"
    fm_custom_check_registered "$2/state" slack-watch
  ' _ "$ROOT" "$home" || fail "a repeated bootstrap must leave the check registered"
  pass "bootstrap arms the Slack check, binds it for the watcher, and stays idempotent"
}

test_bootstrap_opt_out_removes_the_check() {
  local home out
  home=$(make_home bootstrap-off)
  FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
  assert_present "$home/state/slack-watch.check.sh" "the relay must be armed before opting out"

  : > "$home/.env"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  assert_contains "$out" "FMS: Slack relay off" "bootstrap must report the removal"
  assert_absent "$home/state/slack-watch.check.sh" "opt-out must remove the Slack check"
  assert_absent "$home/state/slack-watch.check-trust" "opt-out must remove the check binding"
  assert_absent "$home/config/x-mode.env" "opt-out must drop the cadence when no relay needs it"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  assert_not_contains "$out" "FMS:" "steady-state off must be silent"
  pass "opting out removes the Slack check and its binding, then stays silent"
}

test_bootstrap_cadence_is_shared_with_x_mode() {
  local home out
  home=$(make_home bootstrap-shared)
  printf 'FMX_PAIRING_TOKEN=tok-x\n' >> "$home/.env"
  FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
  assert_present "$home/config/x-mode.env" "both relays on must arm the shared cadence"

  # Dropping the Slack credentials must not slow an X-mode home back down.
  grep -v '^FMS_' "$home/.env" > "$home/.env.next" && mv "$home/.env.next" "$home/.env"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  assert_contains "$out" "FMS: Slack relay off" "bootstrap must report the Slack removal"
  assert_present "$home/config/x-mode.env" "X mode must keep the shared cadence"
  assert_present "$home/state/x-watch.check.sh" "X mode must keep its own poll"

  # And dropping X mode must not slow a Slack-steered home back down either.
  home=$(make_home bootstrap-shared-2)
  printf 'FMX_PAIRING_TOKEN=tok-x\n' >> "$home/.env"
  FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
  grep -v '^FMX_' "$home/.env" > "$home/.env.next" && mv "$home/.env.next" "$home/.env"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  assert_absent "$home/state/x-watch.check.sh" "X mode opt-out must remove its own poll"
  assert_present "$home/config/x-mode.env" "the Slack relay must keep the shared cadence"
  # The message must name only what was removed: on this home the cadence stayed.
  assert_contains "$out" "the Slack relay still holds the 30s cadence" \
    "the X-mode opt-out must not claim a cadence removal it deliberately skipped"
  assert_not_contains "$out" "default cadence applies" \
    "the X-mode opt-out must not promise a default cadence this home did not get"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  assert_not_contains "$out" "FMX:" "a settled Slack-only home must stay quiet about X mode"
  pass "the 30s cadence is shared: neither relay's opt-out slows the other down"
}

test_slack_only_home_still_needs_supervision() {
  local home needed
  # The poll rides the watcher's check sweep, so a Slack-steered home with no
  # fleet work still needs a live supervision cycle - otherwise a message could
  # never wake it.
  home=$(make_home supervision-need)
  FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
  assert_present "$home/state/slack-watch.check.sh" "the relay must be armed for this check"
  rm -f "$home/state/x-watch.check.sh"
  needed=$(PATH="$BASE_PATH" bash -c '
    . "$1/bin/fm-supervision-lib.sh"
    fm_supervision_status "$2/state" 300 >/dev/null 2>&1
    printf "%s" "$FM_SUP_NEEDED"
  ' _ "$ROOT" "$home")
  [ "$needed" = true ] \
    || fail "a Slack-only home must count as needing supervision (got: $needed)"
  pass "a Slack-steered home with no fleet work still requires a live supervision cycle"
}

test_poll_shim_dispatches_the_real_poll() {
  local home out
  home=$(make_home shim-run)
  FM_HOME="$home" "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
  # Run the generated shim exactly as the watcher would: no FM_HOME in the
  # environment, no credentials on the command line - it carries its own home.
  out=$(env -u FM_HOME PATH="$(make_fake_curl "$home"):$BASE_PATH" \
    FAKE_HISTORY_BODY="$(history_body "$(captain_message 1700000091.009100 'steer from slack')")" \
    "$home/state/slack-watch.check.sh")
  [ -z "$out" ] || fail "the shim's first run must seed the cursor silently (got: $out)"
  out=$(env -u FM_HOME PATH="$(make_fake_curl "$home"):$BASE_PATH" \
    FAKE_HISTORY_BODY="$(history_body \
      "$(captain_message 1700000091.009100 'steer from slack')" \
      "$(captain_message 1700000092.009200 'and this one')")" \
    "$home/state/slack-watch.check.sh")
  [ "$out" = "slack-message 1700000092.009200" ] \
    || fail "the generated shim must produce the wake line the watcher forwards (got: $out)"
  pass "the generated check shim resolves its own home and drives the real poll"
}

fm_test_reap_orphans

test_poll_inert_without_credentials
test_poll_inert_with_partial_credentials
test_poll_empty_env_credential_overrides_env_file
test_poll_first_run_seeds_cursor_without_replaying
test_captain_message_wakes_exactly_once
test_non_captain_member_is_dropped
test_bot_and_app_messages_are_dropped
test_missing_captain_user_refuses_everything
test_malformed_configuration_refuses
test_auth_failure_wakes_once_and_clears
test_slack_ok_false_is_reported_once
test_relay_works_on_a_conventional_state_directory
test_persistent_ingest_failure_reports_once
test_cursor_survives_restart_without_replay
test_several_new_messages_wake_once_naming_the_oldest
test_poll_walks_extra_pages_backwards
test_poll_reports_a_skipped_tail_once
test_ingest_is_transport_independent
test_reply_registers_its_thread_for_watching
test_in_thread_captain_reply_reaches_firstmate_exactly_once
test_relay_never_ingests_its_own_thread_reply
test_channel_and_thread_messages_fold_into_one_wake
test_thread_watch_expires_outside_the_rolling_window
test_thread_watch_set_is_capped
test_thread_with_replies_behind_one_page_reports_once
test_thread_polling_shares_the_budget_and_rotates_fairly
test_reply_dry_run_needs_no_token_or_network
test_reply_posts_in_thread
test_reply_threads_onto_an_existing_thread
test_reply_splits_a_long_answer_into_the_thread
test_reply_failures_are_loud
test_bootstrap_inert_without_credentials
test_bootstrap_arms_and_registers_the_check
test_bootstrap_opt_out_removes_the_check
test_bootstrap_cadence_is_shared_with_x_mode
test_slack_only_home_still_needs_supervision
test_poll_shim_dispatches_the_real_poll
