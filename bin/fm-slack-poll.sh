#!/usr/bin/env bash
# One short-poll of the captain's private Slack channel for new steering messages.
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
# Only messages authored by the captain's own resolved Slack user id are
# eligible. Membership in the channel is not identity: any other member, any bot,
# and any app is ignored, never stored, and never wakes firstmate. An unset or
# malformed FMS_CAPTAIN_USER refuses the whole poll rather than relaxing the gate.
#
# Delivery is exactly-once across restarts: state/slack-relay/cursor records the
# newest timestamp already accounted for, and the first poll after activation
# adopts the channel's current position without delivering its history. The
# relay's own bookkeeping - that cursor and the diagnostic dedupe markers - lives
# under state/slack-relay/ because these are private artifacts whose containing
# directory must be mode 0700, which state/ itself is not.
#
# Config (home .env, FMS_ENV_FILE, or env): FMS_BOT_TOKEN and FMS_CHANNEL
# (required), FMS_CAPTAIN_USER (required to deliver anything), FMS_API_URL
# (default https://slack.com/api), FMS_HISTORY_LIMIT, FMS_HISTORY_MAX_PAGES,
# FMS_FETCH_BUDGET.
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
trap 'rm -f "$DOC_FILE"' EXIT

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

if fms_ingest_document "$STATE" "$DOC_FILE"; then
  fms_error_clear "$STATE" "$INGEST_ERROR_BASE"
else
  fms_error_emit_once "$STATE" "$INGEST_ERROR_BASE" "cannot record a Slack message"
fi
