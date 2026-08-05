#!/usr/bin/env bash
# One short-poll of the captain's private Slack channel - and of the threads
# this relay replied in - for new steering messages.
#
# Inert by default: a HARD no-op (exit 0, no output) unless this home has opted
# in with a non-empty FMS_BOT_TOKEN and FMS_CHANNEL (from the home's .env or the
# environment). The watcher runs this only through the registered, byte-bound
# state/slack-watch.check.sh shim, whose contract is "output => wake firstmate,
# silence => keep sleeping", so the no-op keeps a non-Slack home behaving exactly
# as it does today.
#
# This is a DIRECT Slack Web API client against a Slack app the captain owns. It
# does not use the myfirstmate relay, Socket Mode, an inbound webhook, or any
# public endpoint; the captain's fleet traffic never transits a third party.
#
# Behavior when the Slack relay is on:
#   nothing new                        -> print nothing, exit 0 (no wake)
#   auth/config errors                 -> print one deduplicated diagnostic
#   new captain messages               -> store each at
#       state/slack-inbox/<ts>.json and print one line
#       "slack-message <ts>" (plus "+<n> more" when several arrived), which
#       becomes the watcher wake payload
#
# It reads TWO places, because the relay replies in thread and Slack's channel
# history does not return thread replies: the channel itself, then each thread
# this relay posted a reply into. Without the second pass the captain answering
# inside the thread firstmate started would go unheard, which is a dead end the
# relay itself created. Both produce the same inbox entry and the same wake, and
# a stored thread reply carries its thread_ts so the answer goes back to the
# right thread.
#
# Only messages authored by the captain's own resolved Slack user id are
# eligible, in a thread exactly as in the channel. Membership is not identity:
# any other member, any bot, and any app is ignored, never stored, and never
# wakes firstmate - which is also what keeps the relay's own in-thread replies
# from feeding back in now that it reads its own threads. An unset or malformed
# FMS_CAPTAIN_USER refuses the whole poll rather than relaxing the gate.
#
# Delivery is exactly-once across restarts: state/slack-relay/cursor records the
# newest timestamp already accounted for in the channel, and each watched thread
# carries its own cursor under state/slack-relay/threads/, because a thread reply
# never appears in channel history and so cannot be ordered by the channel
# cursor. The first poll after activation adopts the channel's current position
# without delivering its history. The relay's own bookkeeping - those cursors,
# the watched-thread records, and the diagnostic dedupe markers - lives under
# state/slack-relay/ because these are private artifacts whose containing
# directory must be mode 0700, which state/ itself is not.
#
# Every request in one poll - the channel walk and each thread - draws on ONE
# shared FMS_FETCH_BUDGET, so reading threads cannot push a check past
# FM_CHECK_TIMEOUT. Threads that do not fit keep their cursors untouched and are
# first in line next cycle, so a spent budget delays a message rather than
# dropping one.
#
# Config (home .env, FMS_ENV_FILE, or env): FMS_BOT_TOKEN and FMS_CHANNEL
# (required), FMS_CAPTAIN_USER (required to deliver anything), FMS_API_URL
# (default https://slack.com/api), FMS_HISTORY_LIMIT, FMS_HISTORY_MAX_PAGES,
# FMS_FETCH_BUDGET, FMS_THREAD_WATCH_SECS, FMS_THREAD_WATCH_MAX.
# Auth: Authorization: Bearer <token>, sent from a private file so the token
# never appears in the process arguments.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-slack-lib.sh
. "$SCRIPT_DIR/fm-slack-lib.sh"

# Each condition owns its own dedupe marker. Sharing one base between the fetch
# and the ingest failure would let a clear on a healthy fetch reset the ingest
# marker every cycle, so a persistent ingest failure would wake firstmate every
# 30 seconds instead of once.
ERROR_BASE=slack-poll.error
INGEST_ERROR_BASE=slack-poll.ingest-error

fms_load_config
# Hard no-op when the Slack relay is off: this is what keeps the check inert.
fms_active || exit 0

command -v curl >/dev/null 2>&1 || { fms_error_emit_once "$STATE" "$ERROR_BASE" "missing curl"; exit 0; }
command -v jq   >/dev/null 2>&1 || { fms_error_emit_once "$STATE" "$ERROR_BASE" "missing jq"; exit 0; }

# Fail closed on configuration that cannot be enforced safely. A bad channel id
# must never reach a URL, and without a valid captain user id there is no
# identity gate at all, so nothing may be delivered.
fms_channel_id_valid "$FMS_CHANNEL_ID" \
  || { fms_error_emit_once "$STATE" "$ERROR_BASE" "FMS_CHANNEL is not a Slack channel id"; exit 0; }
fms_user_id_valid "${FMS_CAPTAIN:-}" \
  || { fms_error_emit_once "$STATE" "$ERROR_BASE" "FMS_CAPTAIN_USER is not a Slack user id"; exit 0; }

DOC_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-slack-poll.XXXXXX") || exit 0
THREAD_DOC_FILE=
trap 'rm -f "$DOC_FILE"; [ -z "$THREAD_DOC_FILE" ] || rm -f "$THREAD_DOC_FILE"' EXIT
THREAD_DOC_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-slack-poll-thread.XXXXXX") || exit 0

# One clock for the whole cycle, started before the first request.
fms_budget_start

# The watcher's contract is one bounded wake line however many messages arrived,
# and this poll ingests several documents - the channel, then each watched
# thread. Each ingest would print its own line, so they are suppressed and their
# results folded into a single line at the end.
WAKE_OLDEST=
WAKE_COUNT=0
INGEST_FAILED=
THREADS_TRUNCATED=

absorb_ingest() {
  [ "${FMS_INGEST_STORED:-0}" -gt 0 ] || return 0
  WAKE_COUNT=$((WAKE_COUNT + FMS_INGEST_STORED))
  if [ -z "$WAKE_OLDEST" ] || fms_ts_newer "$WAKE_OLDEST" "$FMS_INGEST_OLDEST"; then
    WAKE_OLDEST=$FMS_INGEST_OLDEST
  fi
}

CURSOR=$(fms_cursor_read "$STATE")

if ! fms_transport_fetch "$CURSOR" "$DOC_FILE"; then
  fms_error_emit_once "$STATE" "$ERROR_BASE" "${FMS_FETCH_ERROR:-cannot read Slack}"
  exit 0
fi
fms_error_clear "$STATE" "$ERROR_BASE"

if [ -n "${FMS_FETCH_TRUNCATED:-}" ]; then
  # More unseen history than one poll's page budget can walk. The newest
  # messages are still delivered below; say so once rather than silently
  # dropping the older tail on the cursor advance.
  fms_error_emit_once "$STATE" slack-poll.truncated \
    "more unread Slack history than one poll can fetch; older messages were skipped"
else
  fms_error_clear "$STATE" slack-poll.truncated
fi

fms_ingest_document "$STATE" "$DOC_FILE" >/dev/null || INGEST_FAILED=1
absorb_ingest

# Thread replies. fms_thread_list prunes the watch set to the rolling window and
# the ceiling, then orders it least recently polled first, so no watched thread
# starves behind a busier one when the budget can only reach some of them.
while IFS= read -r THREAD; do
  [ -n "$THREAD" ] || continue
  # Strict shared budget: a thread request only starts when it can also FINISH
  # inside FMS_FETCH_BUDGET. A thread that does not fit keeps its cursor exactly
  # where it was and simply waits - it is at the front of the queue next cycle,
  # so a spent budget defers a message by a cycle and never drops one.
  fms_budget_room "$FM_SLACK_THREAD_PAGE_TIMEOUT" || break
  # Recorded before the request, so an unreachable thread takes its turn at the
  # back of the rotation instead of holding the front of it forever.
  fms_thread_mark_polled "$STATE" "$THREAD" || continue
  # Read the record back rather than trusting what the write above left behind,
  # so the cursor this request is made against is the one actually on disk.
  fms_thread_record_read "$STATE" "$THREAD" || continue
  if ! fms_transport_fetch_thread "$THREAD" "$FMS_THREAD_CURSOR" "$THREAD_DOC_FILE"; then
    # A thread Slack says is gone is retired rather than retried every cycle.
    # Every other failure is transient and left alone: the cursor did not move,
    # and the conditions worth reporting - auth, rate limiting, an unreachable
    # Slack - already failed the channel fetch above and were reported there.
    [ -z "${FMS_FETCH_THREAD_GONE:-}" ] || fms_thread_retire "$STATE" "$THREAD"
    continue
  fi
  [ -z "${FMS_FETCH_THREAD_MORE:-}" ] || THREADS_TRUNCATED=1
  fms_ingest_document "$STATE" "$THREAD_DOC_FILE" "$THREAD" >/dev/null || INGEST_FAILED=1
  absorb_ingest
done <<EOF
$(fms_thread_list "$STATE")
EOF

if [ -n "$THREADS_TRUNCATED" ]; then
  # One page holds hundreds of replies, so this should never happen. Say so once
  # if it does, rather than leaving the reasoning that one page is always enough
  # to hold silently. The remaining replies are newer than the cursor this cycle
  # advanced to, so they arrive on the next one.
  fms_error_emit_once "$STATE" slack-poll.thread-truncated \
    "a Slack thread had more replies than one poll can fetch; the rest arrive next cycle"
else
  fms_error_clear "$STATE" slack-poll.thread-truncated
fi

if [ -n "$INGEST_FAILED" ]; then
  fms_error_emit_once "$STATE" "$INGEST_ERROR_BASE" "cannot record a Slack message"
else
  fms_error_clear "$STATE" "$INGEST_ERROR_BASE"
fi

[ "$WAKE_COUNT" -eq 0 ] || fms_wake_line "$WAKE_OLDEST" "$((WAKE_COUNT - 1))"

# The check's contract is output, not exit status: a wake is the printed line,
# and everything worth reporting was already printed as a diagnostic above.
exit 0
