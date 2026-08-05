#!/usr/bin/env bash
# Post firstmate's reply to a captain Slack message, in that message's thread.
#
# Usage: fm-slack-reply.sh <ts> <text>
#        fm-slack-reply.sh <ts> --text-file <path>
#        fm-slack-reply.sh <ts> -
#
# <ts> is the originating message's Slack timestamp - the same value that named
# its state/slack-inbox/<ts>.json entry and rode the "slack-message <ts>" wake.
#
# The reply always lands IN THREAD. The thread root comes from the stashed
# message (its thread_ts when the captain wrote inside an existing thread, its
# own ts otherwise), so the captain's channel stays a readable list of asks
# rather than an interleaved transcript. With the inbox entry already drained,
# <ts> itself is used, which starts a thread on that message.
#
# A posted reply also REGISTERS its thread for watching, under
# state/slack-relay/threads/<thread_ts>. That is what closes the loop the thread
# opens: the captain can answer where the conversation is, and fm-slack-poll.sh
# reads that thread back. Registration never rewinds an already-watched thread's
# cursor, so replying into a live thread cannot replay it.
#
# Only a reply that actually landed registers a thread. A dry-run posts nothing,
# so there is no thread to read back and none is registered.
#
# The --text-file and stdin forms exist so a caller never has to inline reply
# text into a shell command, where expansion or quote-breakage could bite; the
# positional <text> form is kept for short replies and tests.
#
# A reply longer than FMS_REPLY_MAX_CHARS is split into a numbered sequence of
# in-thread messages, at most FMS_THREAD_MAX of them, posted in order.
#
# Live post config (home .env, FMS_ENV_FILE, or env): FMS_BOT_TOKEN and
# FMS_CHANNEL (required), FMS_API_URL (default https://slack.com/api). Auth:
# Authorization: Bearer <token>, sent from a private file so the token never
# appears in the process arguments.
#
# On success it echoes ONLY the originating <ts>; a non-2xx, a Slack ok:false, or
# a transport failure exits non-zero so the caller knows the reply did not land.
#
# Preview / dry-run: with FMS_DRY_RUN set (truthy), nothing is posted. The
# would-be request ({channel, thread_ts, texts, endpoint, dry_run}) is recorded
# to state/slack-outbox/<ts>.json, a "DRY RUN" summary is printed to stderr,
# stdout still echoes <ts>, and the exit is 0. Dry-run needs neither a token nor
# the network, so every path is testable with no credential.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-slack-lib.sh
. "$SCRIPT_DIR/fm-slack-lib.sh"

usage() {
  echo "usage: fm-slack-reply.sh <ts> <text>|--text-file <path>|-" >&2
  exit 2
}

[ "$#" -ge 2 ] || usage
TS=$1
shift
fms_ts_valid "$TS" || { echo "error: invalid Slack message timestamp" >&2; exit 2; }

TEXT=
case "$1" in
  --text-file)
    [ "$#" -eq 2 ] || usage
    [ -r "$2" ] || { echo "error: cannot read reply text file" >&2; exit 2; }
    TEXT=$(cat "$2")
    ;;
  -)
    [ "$#" -eq 1 ] || usage
    TEXT=$(cat)
    ;;
  *)
    [ "$#" -eq 1 ] || usage
    TEXT=$1
    ;;
esac
[ -n "$(printf '%s' "$TEXT" | tr -d '[:space:]')" ] || { echo "error: reply text is empty" >&2; exit 2; }

command -v jq >/dev/null 2>&1 || { echo "error: jq is required to build the Slack payload" >&2; exit 1; }

fms_load_config
[ -n "${FMS_CHANNEL_ID:-}" ] || { echo "error: FMS_CHANNEL is not configured" >&2; exit 1; }
fms_channel_id_valid "$FMS_CHANNEL_ID" \
  || { echo "error: FMS_CHANNEL is not a Slack channel id" >&2; exit 1; }

# Thread root: the stashed message when it is still in the inbox, otherwise the
# originating timestamp itself. Both are valid thread roots for chat.postMessage.
THREAD_TS=$TS
INBOX_FILE="$STATE/$FM_SLACK_INBOX_DIRNAME/$TS.json"
if [ -f "$INBOX_FILE" ] && [ ! -L "$INBOX_FILE" ]; then
  CANDIDATE=$(jq -r '.thread_ts // empty' "$INBOX_FILE" 2>/dev/null) || CANDIDATE=
  if [ -n "$CANDIDATE" ] && fms_ts_valid "$CANDIDATE"; then
    THREAD_TS=$CANDIDATE
  fi
fi

CHUNKS=$(printf '%s' "$TEXT" | fmx_split_thread "$FMS_MAX" "$FMS_THREAD_MAX") \
  || { echo "error: cannot split the reply" >&2; exit 1; }
COUNT=$(printf '%s' "$CHUNKS" | jq 'length' 2>/dev/null) || COUNT=0
[ "$COUNT" -gt 0 ] 2>/dev/null || { echo "error: reply text is empty" >&2; exit 2; }

if [ -n "$FMS_DRY" ]; then
  if ! printf '%s' "$CHUNKS" | jq -c \
      --arg ts "$TS" --arg thread "$THREAD_TS" --arg channel "$FMS_CHANNEL_ID" \
      '{ts:$ts, channel:$channel, thread_ts:$thread, endpoint:"chat.postMessage", dry_run:true, texts:.}' \
    | fmx_private_artifact_publish_stdin "$STATE/$FM_SLACK_OUTBOX_DIRNAME" "$TS.json" 600; then
    echo "error: cannot record the dry-run reply" >&2
    exit 1
  fi
  printf 'DRY RUN: %s message(s) recorded to state/%s/%s.json (thread %s), not posted\n' \
    "$COUNT" "$FM_SLACK_OUTBOX_DIRNAME" "$TS" "$THREAD_TS" >&2
  printf '%s\n' "$TS"
  exit 0
fi

[ -n "${FMS_TOKEN:-}" ] || { echo "error: FMS_BOT_TOKEN is not configured" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "error: curl is required to post to Slack" >&2; exit 1; }

AUTH_HEADER_FILE=$(fms_auth_header_file) || { echo "error: invalid bot token" >&2; exit 1; }
PAYLOAD_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-slack-payload.XXXXXX") || {
  rm -f "$AUTH_HEADER_FILE"
  exit 1
}
BODY_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-slack-body.XXXXXX") || {
  rm -f "$AUTH_HEADER_FILE" "$PAYLOAD_FILE"
  exit 1
}
trap 'rm -f "$AUTH_HEADER_FILE" "$PAYLOAD_FILE" "$BODY_FILE"' EXIT

i=0
while [ "$i" -lt "$COUNT" ]; do
  if ! printf '%s' "$CHUNKS" | jq -c \
      --arg channel "$FMS_CHANNEL_ID" --arg thread "$THREAD_TS" --argjson i "$i" \
      '{channel:$channel, thread_ts:$thread, text:.[$i]}' > "$PAYLOAD_FILE"; then
    echo "error: cannot build the Slack payload" >&2
    exit 1
  fi
  CODE=$(curl -m 10 -s -o "$BODY_FILE" -w '%{http_code}' \
    -X POST \
    -H "@$AUTH_HEADER_FILE" \
    -H 'Content-Type: application/json; charset=utf-8' \
    --data-binary "@$PAYLOAD_FILE" \
    "$FMS_API/chat.postMessage" 2>/dev/null) || {
      printf 'error: cannot reach Slack (message %s of %s)\n' "$((i + 1))" "$COUNT" >&2
      exit 1
    }
  case "$CODE" in
    2*) ;;
    *) printf 'error: Slack returned HTTP %s (message %s of %s)\n' "$CODE" "$((i + 1))" "$COUNT" >&2; exit 1 ;;
  esac
  # Slack answers an application-level failure with HTTP 200 and ok:false, so
  # the envelope decides, not the status code.
  if [ "$(jq -r 'if .ok == true then "1" else "" end' "$BODY_FILE" 2>/dev/null)" != 1 ]; then
    printf 'error: Slack rejected the reply: %s (message %s of %s)\n' \
      "$(jq -r '.error // "unreadable response"' "$BODY_FILE" 2>/dev/null)" "$((i + 1))" "$COUNT" >&2
    exit 1
  fi
  i=$((i + 1))
done

# The reply landed, so the captain now has somewhere to answer that is not the
# channel. Watch that thread. A failure here is not worth failing a delivered
# reply over, but it does mean an in-thread answer would go unheard, so say so.
if ! fms_thread_register "$STATE" "$THREAD_TS"; then
  printf 'warning: the reply landed but its thread could not be watched; an in-thread answer may go unread\n' >&2
fi

printf '%s\n' "$TS"
