#!/usr/bin/env bash
# Shared config, transport, and ingest primitives for the direct Slack relay
# (fm-slack-poll.sh and fm-slack-reply.sh).
#
# The Slack relay is a DIRECT client: it talks to the Slack Web API from this
# home against a Slack app the captain owns, with no external relay, no Socket
# Mode, no inbound webhook, and no public endpoint. It is deliberately NOT a
# platform of the myfirstmate relay that X mode uses; the two share no request
# path, no credential, and no wire protocol.
#
# It reuses the transport-agnostic helpers in bin/fm-x-lib.sh - the .env reader
# and the private-artifact publication primitives (single-link, mode, and device
# validated writes under a 0700 directory). Those are filesystem and config
# primitives with no relay knowledge; duplicating that hardening here would give
# two copies of security-critical code that could drift.
#
# This file is sourced, never executed. It defines:
#   fms_load_config              - resolve FMS_TOKEN, FMS_CHANNEL, FMS_CAPTAIN,
#                                  FMS_API, FMS_DRY, FMS_LIMIT, FMS_PAGES,
#                                  FMS_BUDGET, FMS_MAX, FMS_THREAD_MAX,
#                                  FMS_THREAD_WATCH_SECS, FMS_THREAD_WATCH_MAX
#                                  (env wins over .env)
#   fms_active                   - 0 when this home has opted in
#   fms_channel_id_valid <id>    - Slack conversation-id shape gate
#   fms_user_id_valid <id>       - Slack user-id shape gate
#   fms_ts_valid <ts>            - Slack message-timestamp shape gate
#   fms_auth_header_file         - write the bearer header to a 0600 temp file
#   fms_cursor_read <state>      - read the durable delivery cursor
#   fms_cursor_write <state> <ts>- advance the durable delivery cursor
#   fms_ts_newer <a> <b>         - 0 when timestamp a is strictly newer than b
#   fms_budget_start             - start this cycle's ONE shared fetch clock
#   fms_budget_room <reserve>    - 0 while a <reserve>-second request still fits
#   fms_wake_line <ts> <extra>   - the one owner of the wake line's format
#   fms_thread_register <state> <thread-ts>   - watch a thread this relay replied in
#   fms_thread_record_read <state> <thread-ts>- per-thread cursor and activity
#   fms_thread_mark_polled <state> <thread-ts>- record a poll attempt (rotation)
#   fms_thread_retire <state> <thread-ts>     - stop watching one thread
#   fms_thread_list <state>      - prune, then list watched threads, fairest first
#   fms_transport_fetch <cursor> <out-file>            - TRANSPORT SEAM (see below)
#   fms_transport_fetch_thread <thread-ts> <cursor> <out-file>  - same seam, one thread
#   fms_ingest_document <state> <doc-file> [thread-ts] - identity gate, inbox, cursor, wake
#   fms_error_emit_once <state> <base> <msg>  - deduplicated diagnostic wake
#   fms_error_clear <state> <base>            - clear a deduplicated diagnostic
#   fms_poll_shim_content <home> <root>       - generated check-shim bytes
#   fms_poll_shim_valid <file> <home> <root>  - byte-static shim identity gate
#
# Callers must have FM_HOME set before calling fms_load_config.
#
# --- the transport seam -----------------------------------------------------
#
# Fetching is isolated from everything downstream of it. Polling is v1; a future
# Socket Mode websocket, an Events API forwarder, or any other source can fill
# the same inbox without touching the identity gate, the inbox, the wake, or the
# reply path.
#
# The seam is a single JSON document:
#
#   {"messages": [ <slack message object>, ... ]}
#
# ordered oldest-first, exactly as Slack's conversations.history returns message
# objects. fms_transport_fetch and fms_transport_fetch_thread are the only
# functions that know how that document is obtained (HTTP short-poll, bearer
# auth, backward pagination, Slack's ok/error envelope). fms_ingest_document is
# the only function that decides what a document MEANS: who is allowed to author
# a message, what gets stored, how the cursor advances, and when firstmate wakes.
#
# A replacement transport therefore has exactly one obligation: produce that
# document and call fms_ingest_document with it. It inherits the identity gate,
# the durable cursor, the once-per-message wake, and the reply path unchanged.
# Nothing below the seam may read FMS_TOKEN, FMS_API, or any Slack HTTP detail.
#
# --- why threads are polled too ---------------------------------------------
#
# The relay replies IN THREAD so the channel stays a readable list of the
# captain's asks. conversations.history does not return thread replies, so for
# as long as the channel was the only thing polled, a captain answering where
# the conversation actually is went unheard - an interaction that invited a
# reply into a dead end.
#
# So the relay also polls conversations.replies for the threads it created. Each
# watched thread carries its OWN durable cursor, because the channel cursor
# cannot order a reply that never appears in channel history. Every thread
# request draws on the SAME per-cycle fetch budget as the channel walk, so
# reading threads can never push a check past FM_CHECK_TIMEOUT.
#
# Reading our own threads makes the relay's own replies genuinely reachable by
# the poll for the first time, which would be a feedback loop. The identity gate
# below is what forecloses it: a bot post carries a bot_id, an app_id, and a
# bot_message subtype, and never the captain's own user id, so it is refused
# four separate ways.

# Reuses the private-artifact publication primitives and fmx_split_thread; see the
# header above for why these are shared rather than duplicated.
# shellcheck source=bin/fm-x-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-x-lib.sh"

# These name generated state; the outbox name is read by fm-slack-reply.sh after
# sourcing, which shellcheck cannot see from here.
#
# state/slack-relay/ holds the relay's own private bookkeeping - the delivery
# cursor and the deduplicated diagnostic markers. It is a relay-owned directory
# rather than a set of files directly under state/ because every one of these
# writes goes through fmx_private_artifact_publish_stdin, which requires its
# containing directory to be mode 0700; state/ itself is created at the ambient
# umask and is 0755 on a normal home, so a write landing there would fail. Like
# state/slack-inbox and state/slack-outbox, this directory is created at 0700 by
# fmx_private_artifact_dir_prepare under umask 077.
FM_SLACK_INBOX_DIRNAME=slack-inbox
# shellcheck disable=SC2034
FM_SLACK_OUTBOX_DIRNAME=slack-outbox
FM_SLACK_RELAY_DIRNAME=slack-relay
FM_SLACK_CURSOR_BASENAME=cursor
# One record per watched thread, named by the thread's own root timestamp. It
# nests inside the relay directory for the same 0700 reason, and the timestamp
# shape gate that validates the name doubles as the path-safety gate.
FM_SLACK_THREADS_DIRNAME=threads

# Seconds one conversations.replies request may take. Deliberately shorter than
# the channel walk's page timeout: the smallest resolved FMS_BUDGET is 5, and a
# thread request that reserved a full 5 could never fit inside it, which would
# silently turn thread polling off on a home that only tightened its budget.
FM_SLACK_THREAD_PAGE_TIMEOUT=3

# Read one KEY from a .env-style file the way a shell would read the same line:
# last assignment wins, a leading "export " and surrounding whitespace are
# tolerated, one layer of matching quotes is removed, and an UNQUOTED value ends
# at a whitespace-preceded "#" inline comment. Quote the value to keep a literal
# "#". Prints nothing (and succeeds) when the file or key is absent.
#
# This is deliberately stricter than fmx_env_get, which keeps everything after
# "=" because an X pairing token may legitimately contain "#". Slack settings are
# operator-written and routinely annotated, and every one of them is shape-gated
# below, so a trailing comment must not silently become part of a channel id.
fms_env_get() {
  local key=$1 file=$2 line val
  [ -f "$file" ] || return 0
  line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" "$file" 2>/dev/null | tail -n1) || return 0
  [ -n "$line" ] || return 0
  val=${line#*=}
  val=${val#"${val%%[![:space:]]*}"}
  case "$val" in
    \"*) val=${val#\"}; val=${val%%\"*} ;;
    \'*) val=${val#\'}; val=${val%%\'*} ;;
    *)
      case "$val" in
        *[[:space:]]#*) val=${val%%[[:space:]]#*} ;;
      esac
      val=${val%"${val##*[![:space:]]}"}
      ;;
  esac
  printf '%s' "$val"
}

# Resolve the Slack relay settings. An explicit environment variable always wins
# over the .env file, mirroring X mode, so a direct client invocation and a test
# can override any axis without editing captain-private state.
#
# Activation is the presence of a non-empty FMS_BOT_TOKEN *and* a non-empty
# FMS_CHANNEL. With either absent this home has not opted in and every Slack path
# is a hard no-op.
fms_load_config() {
  local env_file="${FMS_ENV_FILE:-$FM_HOME/.env}" dry raw

  if [ -n "${FMS_BOT_TOKEN+x}" ]; then
    FMS_TOKEN=${FMS_BOT_TOKEN-}
  else
    FMS_TOKEN=$(fms_env_get FMS_BOT_TOKEN "$env_file")
  fi
  if [ -n "${FMS_CHANNEL+x}" ]; then
    FMS_CHANNEL_ID=${FMS_CHANNEL-}
  else
    FMS_CHANNEL_ID=$(fms_env_get FMS_CHANNEL "$env_file")
  fi
  if [ -n "${FMS_CAPTAIN_USER+x}" ]; then
    FMS_CAPTAIN=${FMS_CAPTAIN_USER-}
  else
    FMS_CAPTAIN=$(fms_env_get FMS_CAPTAIN_USER "$env_file")
  fi
  if [ -n "${FMS_API_URL+x}" ]; then
    FMS_API=${FMS_API_URL-}
  else
    FMS_API=$(fms_env_get FMS_API_URL "$env_file")
  fi
  [ -n "$FMS_API" ] || FMS_API="https://slack.com/api"
  FMS_API=${FMS_API%/}

  if [ -n "${FMS_DRY_RUN+x}" ]; then
    dry=${FMS_DRY_RUN-}
  else
    dry=$(fms_env_get FMS_DRY_RUN "$env_file")
  fi
  # shellcheck disable=SC2034 # FMS_DRY is read by callers (fm-slack-reply.sh) after sourcing.
  case "$(printf '%s' "$dry" | tr '[:upper:]' '[:lower:]')" in
    ''|0|false|no|off) FMS_DRY="" ;;
    *) FMS_DRY=1 ;;
  esac

  # Messages requested per history page, and how many pages one fetch may walk
  # backwards before it stops. The product bounds how far behind a restarted or
  # long-offline home can catch up in a single poll.
  if [ -n "${FMS_HISTORY_LIMIT+x}" ]; then raw=${FMS_HISTORY_LIMIT-}; else raw=$(fms_env_get FMS_HISTORY_LIMIT "$env_file"); fi
  case "$raw" in ''|*[!0-9]*) raw=200 ;; esac
  [ "$raw" -ge 1 ] 2>/dev/null || raw=200
  [ "$raw" -le 1000 ] 2>/dev/null || raw=1000
  FMS_LIMIT=$raw

  if [ -n "${FMS_HISTORY_MAX_PAGES+x}" ]; then raw=${FMS_HISTORY_MAX_PAGES-}; else raw=$(fms_env_get FMS_HISTORY_MAX_PAGES "$env_file"); fi
  case "$raw" in ''|*[!0-9]*) raw=5 ;; esac
  [ "$raw" -ge 1 ] 2>/dev/null || raw=5
  [ "$raw" -le 20 ] 2>/dev/null || raw=20
  FMS_PAGES=$raw

  # Elapsed seconds one backward history walk may spend. Clamped well below the
  # watcher's 30s FM_CHECK_TIMEOUT: a walk allowed to outrun that timeout is
  # killed mid-write and starves the supervision loop, which is the exact
  # failure this budget exists to prevent, so an over-large value is capped
  # rather than honoured. The ceiling has to leave room for the page request
  # already in flight plus the jq accumulate and the ingest pass that follow the
  # walk, which is why it is 20 rather than something closer to the timeout.
  if [ -n "${FMS_FETCH_BUDGET+x}" ]; then raw=${FMS_FETCH_BUDGET-}; else raw=$(fms_env_get FMS_FETCH_BUDGET "$env_file"); fi
  case "$raw" in ''|*[!0-9]*) raw=20 ;; esac
  [ "$raw" -ge 5 ] 2>/dev/null || raw=20
  [ "$raw" -le 20 ] 2>/dev/null || raw=20
  FMS_BUDGET=$raw

  # Per-message reply budget and the cap on one auto-split in-thread reply.
  if [ -n "${FMS_REPLY_MAX_CHARS+x}" ]; then raw=${FMS_REPLY_MAX_CHARS-}; else raw=$(fms_env_get FMS_REPLY_MAX_CHARS "$env_file"); fi
  case "$raw" in ''|*[!0-9]*) raw=3800 ;; esac
  [ "$raw" -ge 50 ] 2>/dev/null || raw=50
  [ "$raw" -le 4000 ] 2>/dev/null || raw=3800
  # shellcheck disable=SC2034 # FMS_MAX is read by callers (fm-slack-reply.sh) after sourcing.
  FMS_MAX=$raw

  if [ -n "${FMS_THREAD_MAX+x}" ]; then raw=${FMS_THREAD_MAX-}; else raw=$(fms_env_get FMS_THREAD_MAX "$env_file"); fi
  case "$raw" in ''|*[!0-9]*) raw=10 ;; esac
  [ "$raw" -ge 1 ] 2>/dev/null || raw=10
  FMS_THREAD_MAX=$raw

  # The rolling window that decides which threads are still worth polling. A
  # thread is watched while it has been active - replied in, or read from -
  # within this many seconds, and is dropped from the watch set afterwards.
  # A day is long enough that a captain who answers a morning thread after lunch
  # is still heard, and short enough that a home's watch set stays small.
  if [ -n "${FMS_THREAD_WATCH_SECS+x}" ]; then raw=${FMS_THREAD_WATCH_SECS-}; else raw=$(fms_env_get FMS_THREAD_WATCH_SECS "$env_file"); fi
  case "$raw" in ''|*[!0-9]*) raw=86400 ;; esac
  [ "$raw" -ge 300 ] 2>/dev/null || raw=86400
  [ "$raw" -le 604800 ] 2>/dev/null || raw=604800
  FMS_THREAD_WATCH_SECS=$raw

  # A ceiling on the watch set, so a pathological home cannot accumulate an
  # unbounded number of polled threads inside one window. Reaching it retires
  # the least recently active threads. It also bounds the request rate this
  # relay can put on conversations.replies, which raising it gives away.
  if [ -n "${FMS_THREAD_WATCH_MAX+x}" ]; then raw=${FMS_THREAD_WATCH_MAX-}; else raw=$(fms_env_get FMS_THREAD_WATCH_MAX "$env_file"); fi
  case "$raw" in ''|*[!0-9]*) raw=20 ;; esac
  [ "$raw" -ge 1 ] 2>/dev/null || raw=20
  [ "$raw" -le 100 ] 2>/dev/null || raw=100
  FMS_THREAD_WATCH_MAX=$raw
}

# 0 only when this home has opted in. Requires fms_load_config first.
fms_active() {
  [ -n "${FMS_TOKEN:-}" ] && [ -n "${FMS_CHANNEL_ID:-}" ]
}

# Slack conversation ids are C/G/D followed by uppercase alphanumerics. Gating on
# the shape keeps a malformed or hostile value out of a URL query and refuses
# rather than guessing.
fms_channel_id_valid() {
  local id=${1-}
  local LC_ALL=C
  case "$id" in
    [CGD]) return 1 ;;
    [CGD]*[!A-Z0-9]*) return 1 ;;
    [CGD]*) [ "${#id}" -ge 3 ] && [ "${#id}" -le 32 ] ;;
    *) return 1 ;;
  esac
}

# Slack user ids are U (member) or W (Enterprise Grid member) followed by
# uppercase alphanumerics. Bot ids start with B and never match here.
fms_user_id_valid() {
  local id=${1-}
  local LC_ALL=C
  case "$id" in
    [UW]) return 1 ;;
    [UW]*[!A-Z0-9]*) return 1 ;;
    [UW]*) [ "${#id}" -ge 3 ] && [ "${#id}" -le 32 ] ;;
    *) return 1 ;;
  esac
}

# A Slack message timestamp is "<seconds>.<microseconds>". It is also the inbox
# filename stem, so the shape gate doubles as a path-safety gate.
fms_ts_valid() {
  local ts=${1-} secs frac
  local LC_ALL=C
  case "$ts" in
    *.*) ;;
    *) return 1 ;;
  esac
  secs=${ts%%.*}
  frac=${ts#*.}
  case "$secs" in ''|*[!0-9]*) return 1 ;; esac
  case "$frac" in ''|*[!0-9]*|*.*) return 1 ;; esac
  [ "${#secs}" -le 12 ] && [ "${#frac}" -le 12 ]
}

# 0 when timestamp a is strictly newer than b. Compares the two numeric halves
# independently so no arithmetic ever runs on the whole decimal string, and so a
# differing microsecond width cannot reorder two messages in the same second.
fms_ts_newer() {
  local a=${1-} b=${2-} a_secs a_frac b_secs b_frac
  fms_ts_valid "$a" || return 1
  fms_ts_valid "$b" || return 0
  a_secs=$((10#${a%%.*}))
  b_secs=$((10#${b%%.*}))
  [ "$a_secs" -gt "$b_secs" ] && return 0
  [ "$a_secs" -lt "$b_secs" ] && return 1
  a_frac=${a#*.}
  b_frac=${b#*.}
  while [ "${#a_frac}" -lt 6 ]; do a_frac="${a_frac}0"; done
  while [ "${#b_frac}" -lt 6 ]; do b_frac="${b_frac}0"; done
  [ "$((10#$a_frac))" -gt "$((10#$b_frac))" ]
}

# --- the one shared fetch budget --------------------------------------------
#
# One poll cycle now makes more than one request: the channel walk, then one per
# watched thread. They share a SINGLE clock rather than each getting FMS_BUDGET
# of their own, because the property being protected is the whole check's
# elapsed time - a check that outruns the watcher's 30s FM_CHECK_TIMEOUT is
# killed mid-write and starves the supervision loop.
#
# fms_budget_room reserves the time a request is about to spend rather than only
# testing the time already spent, so a cycle one second inside the budget cannot
# start a request that lands past it.
#
# $SECONDS is per-process and a poll is one process, so the clock cannot be
# inherited stale; callers that make any request start it explicitly.
fms_budget_start() {
  FMS_BUDGET_STARTED=$SECONDS
}

fms_budget_room() {
  local reserve=${1:-0}
  [ -n "${FMS_BUDGET_STARTED:-}" ] || return 0
  [ "$((SECONDS - FMS_BUDGET_STARTED + reserve))" -lt "${FMS_BUDGET:-20}" ]
}

# The single owner of the watcher wake line's format. The watcher forwards this
# verbatim, and it stays ONE bounded line however many messages arrived, across
# however many places they arrived from.
#
#   slack-message <ts>              one new message
#   slack-message <ts> +<n> more    the oldest new message, with n others behind
fms_wake_line() {
  local ts=$1 extra=${2:-0} line
  fms_ts_valid "$ts" || return 1
  line="slack-message $ts"
  [ "$extra" -le 0 ] 2>/dev/null || line="$line +$extra more"
  printf '%s\n' "$line"
}

fms_auth_header_file() {
  local file
  case "${FMS_TOKEN:-}" in
    ''|*$'\n'*|*$'\r'*) return 1 ;;
  esac
  file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-slack-auth.XXXXXX") || return 1
  chmod 600 "$file" 2>/dev/null || { rm -f "$file"; return 1; }
  printf 'Authorization: Bearer %s\n' "$FMS_TOKEN" > "$file" || { rm -f "$file"; return 1; }
  printf '%s\n' "$file"
}

# --- durable delivery cursor (state/slack-relay/cursor) ---------------------
#
# The cursor is the timestamp of the newest message this home has already
# accounted for. It is what makes delivery exactly-once across restarts: a
# message at or below the cursor is never fetched, stored, or woken on again.
# A malformed cursor is treated as absent, which re-seeds rather than replaying.

fms_cursor_read() {
  local state=$1 value
  value=$(cat "$state/$FM_SLACK_RELAY_DIRNAME/$FM_SLACK_CURSOR_BASENAME" 2>/dev/null) || return 0
  value=${value%%[[:space:]]*}
  fms_ts_valid "$value" || return 0
  printf '%s' "$value"
}

fms_cursor_write() {
  local state=$1 ts=$2
  fms_ts_valid "$ts" || return 1
  printf '%s\n' "$ts" \
    | fmx_private_artifact_publish_stdin "$state/$FM_SLACK_RELAY_DIRNAME" "$FM_SLACK_CURSOR_BASENAME" 600
}

# --- watched threads (state/slack-relay/threads/<thread-ts>) ----------------
#
# The relay watches exactly the threads it replied in, because those are the
# threads the captain was invited to answer in. One record per thread, named by
# the thread's root timestamp, holding three fields:
#
#   cursor=<ts>      the newest timestamp already accounted for IN THIS THREAD
#   active=<epoch>   when this thread was last replied in or read from
#   polled=<epoch>   when this thread was last attempted, for fair rotation
#
# The cursor is per thread and never shared with the channel cursor: a thread
# reply never appears in channel history, so the channel cursor cannot order it.
# It is the same exactly-once contract as the channel cursor, applied per thread
# - a restart replays nothing, and a message at or below a thread's cursor is
# never fetched, stored, or woken on again.
#
# `active` bounds the set: a thread outside FMS_THREAD_WATCH_SECS stops being
# polled. `polled` orders it: the least recently polled thread goes first, so no
# watched thread starves when the shared fetch budget can only reach some of
# them in one cycle.
#
# A record that cannot be read as all three fields is retired rather than
# re-seeded. Re-seeding a thread cursor would mean replaying that thread's
# history, which is the one outcome the cursor exists to prevent; the next reply
# posted into that thread registers it again from a safe position.

fms_thread_dir() {
  printf '%s' "$1/$FM_SLACK_RELAY_DIRNAME/$FM_SLACK_THREADS_DIRNAME"
}

# Read one thread's record into FMS_THREAD_CURSOR / FMS_THREAD_ACTIVE /
# FMS_THREAD_POLLED. Returns 1 when the record is absent or unusable.
# shellcheck disable=SC2034 # FMS_THREAD_ACTIVE/FMS_THREAD_POLLED are read by callers after this returns.
fms_thread_record_read() {
  local state=$1 ts=$2 file line key val
  FMS_THREAD_CURSOR=
  FMS_THREAD_ACTIVE=0
  FMS_THREAD_POLLED=0
  fms_ts_valid "$ts" || return 1
  file="$(fms_thread_dir "$state")/$ts"
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS= read -r line; do
    key=${line%%=*}
    val=${line#*=}
    case "$key" in
      cursor) fms_ts_valid "$val" && FMS_THREAD_CURSOR=$val ;;
      active) case "$val" in ''|*[!0-9]*) ;; *) FMS_THREAD_ACTIVE=$val ;; esac ;;
      polled) case "$val" in ''|*[!0-9]*) ;; *) FMS_THREAD_POLLED=$val ;; esac ;;
    esac
  done < "$file"
  [ -n "$FMS_THREAD_CURSOR" ]
}

fms_thread_write() {  # <state> <thread-ts> <cursor> <active> <polled>
  local state=$1 ts=$2 cursor=$3 active=$4 polled=$5
  fms_ts_valid "$ts" || return 1
  fms_ts_valid "$cursor" || return 1
  case "$active$polled" in ''|*[!0-9]*) return 1 ;; esac
  printf 'cursor=%s\nactive=%s\npolled=%s\n' "$cursor" "$active" "$polled" \
    | fmx_private_artifact_publish_stdin "$(fms_thread_dir "$state")" "$ts" 600
}

fms_thread_retire() {
  local state=$1 ts=$2 dir
  fms_ts_valid "$ts" || return 0
  dir=$(fms_thread_dir "$state")
  [ -d "$dir" ] || return 0
  rm -f "$dir/$ts" 2>/dev/null || true
}

fms_thread_now() {
  local now
  now=$(date +%s 2>/dev/null) || return 1
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$now"
}

# Start watching a thread, or refresh an already-watched one. Called for every
# reply this relay actually posts.
#
# Registration NEVER rewinds an existing cursor - that is what keeps a second
# reply into a live thread from replaying everything the captain already said in
# it. A newly watched thread starts at its own root, which the channel poll
# already delivered, so it begins with nothing outstanding.
fms_thread_register() {
  local state=$1 ts=$2 now cursor polled
  fms_ts_valid "$ts" || return 1
  now=$(fms_thread_now) || return 1
  if fms_thread_record_read "$state" "$ts"; then
    cursor=$FMS_THREAD_CURSOR
    polled=$FMS_THREAD_POLLED
  else
    cursor=$ts
    polled=0
  fi
  fms_thread_write "$state" "$ts" "$cursor" "$now" "$polled"
}

# Record that this cycle is attempting the thread, BEFORE the request is made.
# A thread whose fetch fails must still take its turn at the back of the queue,
# or one unreachable thread would hold the front of the rotation forever.
fms_thread_mark_polled() {
  local state=$1 ts=$2 now
  fms_thread_record_read "$state" "$ts" || return 1
  now=$(fms_thread_now) || return 1
  fms_thread_write "$state" "$ts" "$FMS_THREAD_CURSOR" "$FMS_THREAD_ACTIVE" "$now"
}

# Prune the watch set, then print the threads still worth polling, least
# recently polled first. Both bounds are applied here, so no caller has to
# remember them: records outside FMS_THREAD_WATCH_SECS and records beyond
# FMS_THREAD_WATCH_MAX (least recently active first) are removed.
fms_thread_list() {
  local state=$1 dir now entry name rows='' ranked keep
  dir=$(fms_thread_dir "$state")
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  now=$(fms_thread_now) || return 0
  for entry in "$dir"/*; do
    [ -e "$entry" ] || continue
    name=${entry##*/}
    if ! fms_ts_valid "$name" || ! fms_thread_record_read "$state" "$name"; then
      rm -f "$entry" 2>/dev/null || true
      continue
    fi
    if [ "$((now - FMS_THREAD_ACTIVE))" -gt "$FMS_THREAD_WATCH_SECS" ]; then
      rm -f "$entry" 2>/dev/null || true
      continue
    fi
    rows="$rows$FMS_THREAD_ACTIVE $FMS_THREAD_POLLED $name
"
  done
  [ -n "$rows" ] || return 0
  # Most recently active first, then newest thread, so which threads the ceiling
  # retires is deterministic even when two were last active in the same second.
  ranked=$(printf '%s' "$rows" | sort -rn -k1,1 -k3,3)
  printf '%s\n' "$ranked" | tail -n +"$((FMS_THREAD_WATCH_MAX + 1))" \
    | while read -r _ _ name; do
        [ -n "$name" ] || continue
        rm -f "$dir/$name" 2>/dev/null || true
      done
  keep=$(printf '%s\n' "$ranked" | head -n "$FMS_THREAD_WATCH_MAX")
  [ -n "$keep" ] || return 0
  printf '%s\n' "$keep" | sort -n -k2,2 -k3,3 | while read -r _ _ name; do
    [ -n "$name" ] || continue
    printf '%s\n' "$name"
  done
}

# --- deduplicated diagnostics (state/slack-relay/<base>) --------------------
#
# An auth or configuration failure is reported once and stays quiet until the
# condition changes or clears, so a misconfigured home does not wake firstmate
# every cycle. Same contract as X mode's x-mode-error.
#
# The marker shares the relay's 0700 directory with the cursor: a marker that
# cannot be persisted silently degrades this into emit-every-time, which is the
# unbounded wake the once-only contract exists to prevent.

fms_error_emit_once() {
  local dir="$1/$FM_SLACK_RELAY_DIRNAME" base=$2 msg=$3
  if fmx_private_artifact_file_valid "$dir" "$base" 600 \
    && [ "$(cat "$dir/$base" 2>/dev/null)" = "$msg" ]; then
    return 0
  fi
  printf '%s\n' "$msg" \
    | fmx_private_artifact_publish_stdin "$dir" "$base" 600 2>/dev/null || true
  printf 'slack-mode-error %s\n' "$msg"
}

fms_error_clear() {
  local dir="$1/$FM_SLACK_RELAY_DIRNAME" base=$2
  fmx_private_artifact_dir_device "$dir" >/dev/null 2>&1 || return 0
  rm -f "$dir/$base" 2>/dev/null || true
}

# --- transport seam ---------------------------------------------------------
#
# fms_transport_fetch <cursor> <out-file>
#
# The ONLY Slack-wire-aware step. Writes {"messages":[...]}, oldest-first, to
# <out-file> and prints nothing. Requires fms_load_config, curl, and jq.
#
# Returns 0 on a usable document, 1 on a transport or API failure with a
# human-readable reason in FMS_FETCH_ERROR. FMS_FETCH_TRUNCATED is set to 1 when
# the page budget ran out with older unseen messages still behind it.
#
# Slack returns history newest-first, so a range wider than one page is walked
# BACKWARDS with `latest`: each request asks for the newest page below what has
# already been collected, until Slack reports no more, the page budget is spent,
# or the elapsed-time budget is spent. That keeps the collected set contiguous
# down from the newest message, which is what lets the cursor advance safely.
#
# The whole walk stays inside the resolved FMS_BUDGET seconds (FMS_FETCH_BUDGET,
# default 20, clamped by fms_load_config to 5-20) - the ONE per-cycle clock it
# shares with every watched-thread request - and the loop reserves one page
# timeout for the request it is about to make, so the walk finishes inside the
# budget rather than one page past it and leaves the ingest pass real room under
# the watcher's 30s FM_CHECK_TIMEOUT. A check that outruns that timeout is
# killed mid-write and starves the supervision loop. Stopping early is safe:
# the newest messages are already collected, and the unwalked tail is reported as
# truncated rather than silently dropped.
# shellcheck disable=SC2034 # FMS_FETCH_ERROR/FMS_FETCH_TRUNCATED are read by callers after this returns.
fms_transport_fetch() {
  local cursor=$1 out=$2
  local auth_header_file page_file url code ok error page_count latest
  local accum_file oldest_in_page has_more rc
  local page_timeout=5

  FMS_FETCH_ERROR=
  FMS_FETCH_TRUNCATED=
  # A caller that polls only the channel gets today's behavior; the poll starts
  # the shared clock itself so threads draw on the same one.
  [ -n "${FMS_BUDGET_STARTED:-}" ] || fms_budget_start

  command -v curl >/dev/null 2>&1 || { FMS_FETCH_ERROR="missing curl"; return 1; }
  command -v jq >/dev/null 2>&1 || { FMS_FETCH_ERROR="missing jq"; return 1; }

  auth_header_file=$(fms_auth_header_file) || { FMS_FETCH_ERROR="invalid bot token"; return 1; }
  page_file=$(mktemp "${TMPDIR:-/tmp}/fm-slack-page.XXXXXX") || {
    rm -f "$auth_header_file"
    FMS_FETCH_ERROR="cannot buffer the Slack response"
    return 1
  }
  accum_file=$(mktemp "${TMPDIR:-/tmp}/fm-slack-accum.XXXXXX") || {
    rm -f "$auth_header_file" "$page_file"
    FMS_FETCH_ERROR="cannot buffer the Slack response"
    return 1
  }
  printf '[]\n' > "$accum_file"

  page_count=0
  latest=
  rc=0
  while [ "$page_count" -lt "$FMS_PAGES" ]; do
    # Reserve the page timeout for the request about to be made. Testing only
    # the elapsed time would let a walk one second inside the budget start a
    # full page and land past the budget, which is what the budget forbids.
    if [ "$page_count" -gt 0 ] && ! fms_budget_room "$page_timeout"; then
      FMS_FETCH_TRUNCATED=1
      break
    fi
    page_count=$((page_count + 1))
    url="$FMS_API/conversations.history?channel=$FMS_CHANNEL_ID&limit=$FMS_LIMIT&inclusive=false"
    [ -z "$cursor" ] || url="$url&oldest=$cursor"
    [ -z "$latest" ] || url="$url&latest=$latest"

    # One shared page_timeout keeps this request bound and the loop guard's
    # reservation above honest; they must never drift apart.
    code=$(curl -m "$page_timeout" -s -o "$page_file" -w '%{http_code}' \
      -H "@$auth_header_file" \
      -H 'Accept: application/json' \
      "$url" 2>/dev/null) || { FMS_FETCH_ERROR="cannot reach Slack"; rc=1; break; }
    case "$code" in
      200) ;;
      401|403) FMS_FETCH_ERROR="Slack returned HTTP $code"; rc=1; break ;;
      429) FMS_FETCH_ERROR="Slack rate-limited the history poll"; rc=1; break ;;
      *) FMS_FETCH_ERROR="Slack returned HTTP $code"; rc=1; break ;;
    esac

    # Slack answers an application-level failure with HTTP 200 and ok:false, so
    # the envelope is authoritative, not the status code.
    ok=$(jq -r 'if .ok == true then "1" else "" end' "$page_file" 2>/dev/null) || ok=
    if [ -z "$ok" ]; then
      error=$(jq -r '.error // "unreadable response"' "$page_file" 2>/dev/null) || error="unreadable response"
      case "$error" in ''|*[!A-Za-z0-9_.-]*) error="unreadable response" ;; esac
      FMS_FETCH_ERROR="Slack rejected the history poll: $error"
      rc=1
      break
    fi

    if ! jq -c --slurpfile prev "$accum_file" \
      '($prev[0] // []) + (.messages // []) | unique_by(.ts // "") | sort_by(.ts // "")' \
      "$page_file" > "$accum_file.next" 2>/dev/null; then
      FMS_FETCH_ERROR="cannot read the Slack response"
      rc=1
      break
    fi
    mv -f "$accum_file.next" "$accum_file" || { FMS_FETCH_ERROR="cannot buffer the Slack response"; rc=1; break; }

    has_more=$(jq -r 'if .has_more == true then "1" else "" end' "$page_file" 2>/dev/null) || has_more=
    [ -n "$has_more" ] || break

    oldest_in_page=$(jq -r '[(.messages // [])[].ts // empty] | sort | first // ""' "$page_file" 2>/dev/null) || oldest_in_page=
    # No usable lower bound means the next request would repeat this one; stop
    # rather than loop. Anything still behind is reported as truncated below.
    if [ -z "$oldest_in_page" ] || ! fms_ts_valid "$oldest_in_page"; then
      FMS_FETCH_TRUNCATED=1
      break
    fi
    latest=$oldest_in_page
    if [ "$page_count" -ge "$FMS_PAGES" ]; then
      FMS_FETCH_TRUNCATED=1
    fi
  done

  rm -f "$auth_header_file" "$page_file" "$accum_file.next"
  if [ "$rc" -ne 0 ]; then
    rm -f "$accum_file"
    return 1
  fi
  if ! jq -c '{messages: .}' "$accum_file" > "$out" 2>/dev/null; then
    rm -f "$accum_file"
    FMS_FETCH_ERROR="cannot read the Slack response"
    return 1
  fi
  rm -f "$accum_file"
}

# fms_transport_fetch_thread <thread-ts> <cursor> <out-file>
#
# The same seam document, for ONE thread, through conversations.replies. Writes
# {"messages":[...]}, oldest-first, to <out-file> and prints nothing.
#
# Returns 0 on a usable document, 1 on a transport or API failure with a
# human-readable reason in FMS_FETCH_ERROR. FMS_FETCH_THREAD_GONE is set to 1
# when Slack says the thread no longer exists, which is the caller's signal to
# stop watching it rather than retry it every cycle forever.
#
# Deliberately ONE page. Unlike channel history, replies come back oldest-first
# from `oldest`, so the page holds the OLDEST unseen replies and anything left
# behind is NEWER than the cursor this fetch advances to. The remainder is
# therefore picked up by the next cycle from the advanced position rather than
# skipped, so a single page drops nothing and needs no backward walk.
#
# FMS_FETCH_THREAD_MORE is set to 1 when Slack still had replies behind that
# page. With the default limit that needs hundreds of new replies inside one
# cycle, so it should never fire - which is exactly why the caller reports it
# rather than trusting the reasoning above to hold silently forever.
#
# Slack may also return the thread's parent message alongside the replies. Its
# timestamp is the thread root, which is at or below every watched thread's
# cursor, so ingest discards it and the cursor advance ignores it.
# shellcheck disable=SC2034 # FMS_FETCH_ERROR/FMS_FETCH_THREAD_GONE/FMS_FETCH_THREAD_MORE are read by callers after this returns.
fms_transport_fetch_thread() {
  local thread=$1 cursor=$2 out=$3
  local auth_header_file page_file url code ok error rc=0

  FMS_FETCH_ERROR=
  FMS_FETCH_THREAD_GONE=
  FMS_FETCH_THREAD_MORE=

  command -v curl >/dev/null 2>&1 || { FMS_FETCH_ERROR="missing curl"; return 1; }
  command -v jq >/dev/null 2>&1 || { FMS_FETCH_ERROR="missing jq"; return 1; }
  fms_ts_valid "$thread" || { FMS_FETCH_ERROR="invalid thread timestamp"; return 1; }

  auth_header_file=$(fms_auth_header_file) || { FMS_FETCH_ERROR="invalid bot token"; return 1; }
  page_file=$(mktemp "${TMPDIR:-/tmp}/fm-slack-thread.XXXXXX") || {
    rm -f "$auth_header_file"
    FMS_FETCH_ERROR="cannot buffer the Slack response"
    return 1
  }

  url="$FMS_API/conversations.replies?channel=$FMS_CHANNEL_ID&ts=$thread&limit=$FMS_LIMIT&inclusive=false"
  [ -z "$cursor" ] || url="$url&oldest=$cursor"

  # The same timeout the caller reserved against the shared budget; they must
  # never drift apart, or a thread request could land past FMS_BUDGET.
  code=$(curl -m "$FM_SLACK_THREAD_PAGE_TIMEOUT" -s -o "$page_file" -w '%{http_code}' \
    -H "@$auth_header_file" \
    -H 'Accept: application/json' \
    "$url" 2>/dev/null) || { FMS_FETCH_ERROR="cannot reach Slack"; rc=1; }

  if [ "$rc" -eq 0 ]; then
    case "$code" in
      200) ;;
      429) FMS_FETCH_ERROR="Slack rate-limited the thread poll"; rc=1 ;;
      *) FMS_FETCH_ERROR="Slack returned HTTP $code"; rc=1 ;;
    esac
  fi

  if [ "$rc" -eq 0 ]; then
    # Slack answers an application-level failure with HTTP 200 and ok:false, so
    # the envelope is authoritative, not the status code.
    ok=$(jq -r 'if .ok == true then "1" else "" end' "$page_file" 2>/dev/null) || ok=
    if [ -z "$ok" ]; then
      error=$(jq -r '.error // "unreadable response"' "$page_file" 2>/dev/null) || error="unreadable response"
      case "$error" in ''|*[!A-Za-z0-9_.-]*) error="unreadable response" ;; esac
      case "$error" in thread_not_found|message_not_found) FMS_FETCH_THREAD_GONE=1 ;; esac
      FMS_FETCH_ERROR="Slack rejected the thread poll: $error"
      rc=1
    else
      case "$(jq -r 'if .has_more == true then "1" else "" end' "$page_file" 2>/dev/null)" in
        1) FMS_FETCH_THREAD_MORE=1 ;;
      esac
    fi
  fi

  if [ "$rc" -eq 0 ] \
    && ! jq -c '{messages: ((.messages // []) | sort_by(.ts // ""))}' "$page_file" > "$out" 2>/dev/null; then
    FMS_FETCH_ERROR="cannot read the Slack response"
    rc=1
  fi

  rm -f "$auth_header_file" "$page_file"
  return "$rc"
}

# --- transport-independent ingest -------------------------------------------
#
# fms_ingest_document <state> <doc-file> [thread-ts]
#
# Everything that decides what a fetched document MEANS lives here, above the
# transport seam: the identity gate, the durable inbox, the cursor advance, and
# the single wake line. Any transport that can produce the seam document gets all
# of it unchanged.
#
# With <thread-ts>, the document is one watched thread's replies and the durable
# position advanced is THAT THREAD's cursor rather than the channel's. Nothing
# else changes: the identity gate, the inbox, the exactly-once guarantee, and
# the wake are the same ones, which is why a thread reply reaches firstmate the
# same way a channel message does.
#
# Identity gate - security-critical. A message is eligible ONLY when it is a
# plain message authored by the captain's own resolved Slack user id. Channel
# membership is not identity: any other member, any bot, and any app is ignored,
# never stored, and never wakes firstmate. The gate is exact-match and
# fail-closed - an unset captain id, a message with no author, a subtype, a
# bot_id, or an app_id all drop the message. That is also what forecloses the
# feedback loop now that the relay reads threads it posted into: its own replies
# carry a bot_id, an app_id, and a bot_message subtype, and never the captain's
# user id.
#
# Prints at most ONE wake line (see fms_wake_line), and only when a new eligible
# message was stored. Returns 0 whenever the document was processed, including
# when nothing was new.
#
# FMS_INGEST_STORED and FMS_INGEST_OLDEST report the same result to a caller
# that ingests SEVERAL documents in one cycle - the poll ingests the channel and
# each watched thread - and must fold them into the single bounded wake line the
# watcher's contract expects instead of printing one line per document.
# shellcheck disable=SC2034 # FMS_INGEST_STORED/FMS_INGEST_OLDEST are read by callers after this returns.
fms_ingest_document() {
  local state=$1 doc=$2 thread=${3-}
  local cursor newest eligible ts message line
  local stored=0 first='' extra=0 accounted='' tab=$'\t'

  FMS_INGEST_STORED=0
  FMS_INGEST_OLDEST=

  command -v jq >/dev/null 2>&1 || return 1
  [ -r "$doc" ] || return 1
  fms_user_id_valid "${FMS_CAPTAIN:-}" || return 1

  if [ -n "$thread" ]; then
    # A watched thread is registered with a cursor before it is ever polled, so
    # there is no first-activation branch below for it and a thread can never
    # replay its own history.
    fms_thread_record_read "$state" "$thread" || return 1
    cursor=$FMS_THREAD_CURSOR
  else
    cursor=$(fms_cursor_read "$state")
  fi

  # The newest timestamp in the whole document, eligible or not: the cursor must
  # clear messages this home deliberately ignored too, or every later poll would
  # keep re-reading them.
  newest=$(jq -r '[(.messages // [])[].ts // empty] | sort | last // ""' "$doc" 2>/dev/null) || newest=
  [ -z "$newest" ] || fms_ts_valid "$newest" || newest=

  # First activation, which only the channel can reach: adopt its current
  # position and deliver nothing. Replaying an existing channel on opt-in would
  # be both noisy and unsafe, so the relay starts listening from now rather than
  # from the channel's history.
  if [ -z "$cursor" ]; then
    if [ -n "$newest" ]; then
      fms_cursor_advance "$state" "$thread" "$newest" || return 1
    else
      fms_cursor_advance "$state" "$thread" "0.000000" || return 1
    fi
    return 0
  fi

  # The gate runs ONCE, and this pass emits the gated message objects themselves
  # (as "<ts><TAB><compact json>") rather than their timestamps. Re-selecting an
  # object by ts afterwards would match on ts alone, so a document that carried
  # two objects sharing one ts - which the seam contract permits, even though the
  # HTTP transport dedupes by ts - could store the ungated one under an eligible
  # timestamp. jq escapes control characters inside strings, so one message can
  # never span two lines here.
  eligible=$(jq -r --arg captain "$FMS_CAPTAIN" '
    [ (.messages // [])[]
      | select((.type // "message") == "message")
      | select(has("subtype") | not)
      | select(has("bot_id") | not)
      | select(has("app_id") | not)
      | select((.user // "") == $captain)
      | select(((.text // "") | gsub("[[:space:]]+"; "") | length) > 0)
      | select((.ts // "") != "")
    ] | sort_by(.ts) | .[] | (.ts + "\t" + tojson)
  ' "$doc" 2>/dev/null) || eligible=

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    ts=${line%%"$tab"*}
    message=${line#*"$tab"}
    fms_ts_valid "$ts" || continue
    fms_ts_newer "$ts" "$cursor" || continue
    printf '%s\n' "$message" \
      | fmx_private_artifact_publish_stdin_once "$state/$FM_SLACK_INBOX_DIRNAME" "$ts.json" 600
    case $? in
      0) ;;
      1) accounted=$ts; continue ;;   # already stored and still pending: never wake twice
      # A mid-loop publish failure leaves everything before this message already
      # committed to the inbox. Advancing the cursor to that point before
      # reporting the failure keeps it bounded: fms-respond legitimately drains
      # and deletes those entries, and without the advance the next poll would
      # refetch and redeliver them.
      *)
        [ -z "$accounted" ] || fms_cursor_advance "$state" "$thread" "$accounted" || true
        # Report what DID land before the failure, so a caller folding several
        # documents still announces the messages already committed to the inbox.
        FMS_INGEST_STORED=$stored
        FMS_INGEST_OLDEST=$first
        return 1
        ;;
    esac
    accounted=$ts
    stored=$((stored + 1))
    if [ -z "$first" ]; then first=$ts; else extra=$((extra + 1)); fi
  done <<EOF
$eligible
EOF

  if [ -n "$newest" ] && fms_ts_newer "$newest" "$cursor"; then
    fms_cursor_advance "$state" "$thread" "$newest" || return 1
  fi

  FMS_INGEST_STORED=$stored
  FMS_INGEST_OLDEST=$first
  [ "$stored" -gt 0 ] || return 0
  fms_wake_line "$first" "$extra"
}

# Advance the durable position this document was read against: the channel
# cursor, or one watched thread's cursor when <thread-ts> is given. Reading a
# thread also counts as thread activity, which is what keeps a thread the
# captain is still using inside the rolling watch window.
fms_cursor_advance() {  # <state> <thread-ts|""> <ts>
  local state=$1 thread=$2 ts=$3 now
  [ -n "$thread" ] || { fms_cursor_write "$state" "$ts"; return; }
  now=$(fms_thread_now) || now=$FMS_THREAD_ACTIVE
  fms_thread_write "$state" "$thread" "$ts" "$now" "$FMS_THREAD_POLLED"
}

# --- generated watcher check shim -------------------------------------------
#
# An ordinary single-link mode-0700 byte-static shim. bin/fm-check-register.sh
# binds these exact bytes, and the watcher runs a hash-validated private snapshot
# of them; the shim itself only sets this home and execs the trusted repository
# poll script.
fms_poll_shim_content() {
  local home=$1 root=$2
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    '# Auto-generated by fm-bootstrap.sh - Slack relay poll shim.' \
    '# Registered with fm-check-register.sh; the watcher runs a hash-validated copy.' \
    "export FM_HOME=$(printf '%q' "$home")" \
    "exec $(printf '%q' "$root/bin/fm-slack-poll.sh")"
}

fms_poll_shim_valid() {
  local file=$1 home=$2 root=$3
  fmx_single_link_file_mode_valid "$file" 700 || return 1
  cmp -s "$file" <(fms_poll_shim_content "$home" "$root")
}
