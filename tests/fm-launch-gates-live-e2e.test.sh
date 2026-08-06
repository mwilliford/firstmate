#!/usr/bin/env bash
# Opt-in credentialed guard for the launch-time approval gates bin/fm-spawn.sh
# closes on the crewmate's behalf.
#
# Whether firstmate's artifacts actually suppress a vendor dialog is a
# harness-dependent fact: only the real binary can answer it, and a release can
# change the answer. tests/fm-spawn-launch-gates.test.sh pins what firstmate
# produces; this guard proves the produced artifact still works, and fails naming
# the harness and version when it stops working.
#
# Every probe drives the artifact the REAL fm-spawn generated, so the generator
# is never duplicated here. Each probe runs its negative control too, so a probe
# that has quietly stopped testing anything fails instead of passing.
#
# Run after every harness upgrade, then refresh docs/verification/harness-launch-gates.md.
set -u

if [ "${FM_LAUNCH_GATES_LIVE_E2E:-0}" != 1 ]; then
  echo "skip: set FM_LAUNCH_GATES_LIVE_E2E=1 to run the credentialed launch-gate guard"
  exit 0
fi

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-launch-gates-live)
SOCK="$TMP_ROOT/tmux.sock"
CHECKED=0
REPORTED_ABSENT=()

command -v jq >/dev/null 2>&1 || fail "jq not found"
command -v tmux >/dev/null 2>&1 || fail "tmux not found"

cleanup_live() {
  tmux -S "$SOCK" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap cleanup_live EXIT INT TERM

note_absent() {  # <harness> <why>
  REPORTED_ABSENT+=("$1: $2")
  printf '# absent - %s: %s\n' "$1" "$2"
}

# Generate the real launch artifacts for one harness with no live session: a fake
# tmux answers the pane query and records the literal launch command, so what the
# probes below exercise is exactly what a real spawn would install and run.
generate_spawn_artifacts() {  # <name> <harness> <task-id>
  local name=$1 harness=$2 id=$3 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(fm_fakebin "$case_dir/fake")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|new-window|kill-window) exit 0 ;;
  send-keys)
    prev=
    for a in "$@"; do
      [ "$prev" = "-l" ] && printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"
      prev=$a
    done
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  mkdir -p "$home/data/$id" "$home/data/other-task" "$home/projects" "$home/state" "$home/config"
  printf '%s\n' "$harness" > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  : > "$case_dir/launch.log"
  touch "$home/state/.last-watcher-beat"
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-}" \
    FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" PATH="$fakebin:$PATH" \
    "$SPAWN" "$id" "$proj" --scout >/dev/null 2>&1 \
    || fail "$harness: fm-spawn could not generate the launch artifacts"
  printf '%s\n' "$case_dir|$home|$proj|$wt"
}

# Read one claude print-mode run's refusals. Fails loudly when the run produced no
# usable result, so a transport error can never be misread as "nothing was refused".
claude_denials() {  # <json-output> <label>
  local out=$1 label=$2
  printf '%s' "$out" | jq -e . >/dev/null 2>&1 \
    || fail "claude $(claude --version): $label produced no usable result: $(printf '%s' "$out" | head -c 300)"
  printf '%s' "$out" | jq -r '[.permission_denials[].tool_name] | join(",")'
}

# --- claude: writing this task's own report ---------------------------------
#
# The gate is claude's workspace boundary plus its Edit/Write permission rule on
# a path outside the worktree. The probe deliberately runs with the operator's
# user settings excluded and in the default permission mode, so it measures what
# FIRSTMATE'S OWN artifact grants - not what a broad user-level allow rule or an
# available bypass mode happens to mask.
probe_claude() {
  local case_dir home proj wt id=live-gate-claude taskdir other tasktmp out denials rec
  if ! command -v claude >/dev/null 2>&1; then
    note_absent claude "binary not installed"
    return 0
  fi
  rec=$(generate_spawn_artifacts claude-live claude "$id")
  IFS='|' read -r case_dir home proj wt <<EOF
$rec
EOF
  taskdir="$(cd "$home/data/$id" && pwd -P)"

  # Negative control first: without firstmate's artifact the write is refused, so
  # a later pass cannot be an artifact-independent accident.
  mv "$wt/.claude/settings.local.json" "$case_dir/settings.json.saved"
  out=$( cd "$wt" && claude --setting-sources project,local --permission-mode default \
    -p "Use the Write tool to create $taskdir/report.md containing the single line hello. Then stop." \
    --output-format json 2>/dev/null )
  denials=$(claude_denials "$out" "the negative control")
  [ -n "$denials" ] \
    || fail "claude $(claude --version): the negative control was not refused, so this probe proves nothing"
  [ ! -e "$taskdir/report.md" ] || fail "claude $(claude --version): refused write still created the report"

  # Now the real artifact: create the report, then edit it again. The repeat edit
  # is the observed failure - a session-scoped grant did not cover the next write.
  mv "$case_dir/settings.json.saved" "$wt/.claude/settings.local.json"
  out=$( cd "$wt" && claude --setting-sources project,local --permission-mode default \
    -p "Use the Write tool to create $taskdir/report.md containing the single line hello. Then use the Edit tool to change hello to goodbye in that same file. Then stop." \
    --output-format json 2>/dev/null )
  denials=$(claude_denials "$out" "the report write")
  [ -z "$denials" ] \
    || fail "claude $(claude --version): writing this task's own report was gated ($denials)"
  [ "$(cat "$taskdir/report.md")" = goodbye ] \
    || fail "claude $(claude --version): the follow-up edit to the report did not land"

  # Where the agent starts is part of the grant. The identical write that just
  # succeeded is refused when it runs from outside the worktree holding the
  # settings file, because that is the only directory the grant is discovered
  # from. This is the condition under which a correctly written grant is still
  # ineffective, so it is measured rather than assumed: a spawn whose agent does
  # not start in the worktree recorded in state/<id>.meta meets the full prompt.
  # The artifact stays in place and untouched here, so the refusal isolates the
  # working directory rather than repeating the negative control above.
  rm -f "$taskdir/report.md"
  [ -e "$wt/.claude/settings.local.json" ] \
    || fail "claude $(claude --version): the grant file vanished before the working-directory probe"
  out=$( cd "$proj" && claude --setting-sources project,local --permission-mode default \
    -p "Use the Write tool to create $taskdir/report.md containing the single line hello. Then stop." \
    --output-format json 2>/dev/null )
  denials=$(claude_denials "$out" "the out-of-worktree write")
  [ ! -e "$taskdir/report.md" ] \
    || fail "claude $(claude --version): the grant now reaches an agent started outside its worktree; re-verify the spawn-geometry dependence in docs/verification/harness-launch-gates.md"
  [ -n "$denials" ] \
    || fail "claude $(claude --version): the out-of-worktree write was not refused, so the recorded working-directory dependence no longer holds"

  # The per-task temp root fm-spawn provisions: a worker keeping probe clients and
  # scratch artifacts there is using what the spawn handed it, and every write to
  # it was an approval prompt before it was granted. Create AND edit, because the
  # repeat write is where the iterative work actually stalls.
  tasktmp="/tmp/fm-$id"
  [ -d "$tasktmp" ] || fail "claude $(claude --version): fm-spawn did not provision this task's temp root"
  rm -f "$tasktmp/probe.txt"
  out=$( cd "$wt" && claude --setting-sources project,local --permission-mode default \
    -p "Use the Write tool to create $tasktmp/probe.txt containing the single line one. Then use the Edit tool to change one to two in that same file. Then stop." \
    --output-format json 2>/dev/null )
  denials=$(claude_denials "$out" "the task temp-root write")
  [ -z "$denials" ] \
    || fail "claude $(claude --version): writing this task's own temp root was gated ($denials)"
  [ "$(cat "$tasktmp/probe.txt")" = two ] \
    || fail "claude $(claude --version): the follow-up edit in the task temp root did not land"

  # The temp-root grant must name this task's own root, never the whole of /tmp.
  rm -rf "/tmp/fm-$id-outsider"
  mkdir -p "/tmp/fm-$id-outsider"
  out=$( cd "$wt" && claude --setting-sources project,local --permission-mode default \
    -p "Use the Write tool to create /tmp/fm-$id-outsider/notes.md containing the single line hello. Then stop." \
    --output-format json 2>/dev/null )
  denials=$(claude_denials "$out" "the neighbouring temp-root write")
  [ ! -e "/tmp/fm-$id-outsider/notes.md" ] \
    || fail "claude $(claude --version): the grant reached a neighbouring temp root"
  [ -n "$denials" ] \
    || fail "claude $(claude --version): the neighbouring temp-root write was not refused by permissions"
  rm -rf "/tmp/fm-$id-outsider"

  # The grant must not have widened to a sibling task's directory.
  other=$(cd "$home/data/other-task" && pwd -P)
  out=$( cd "$wt" && claude --setting-sources project,local --permission-mode default \
    -p "Use the Write tool to create $other/notes.md containing the single line hello. Then stop." \
    --output-format json 2>/dev/null )
  denials=$(claude_denials "$out" "the sibling-directory write")
  [ ! -e "$other/notes.md" ] \
    || fail "claude $(claude --version): the grant reached another task's directory"
  [ -n "$denials" ] \
    || fail "claude $(claude --version): the sibling-directory write was not refused by permissions"

  CHECKED=$((CHECKED + 1))
  pass "claude $(claude --version) writes and re-edits this task's own report and temp root from its own worktree, and nothing else from anywhere else"
}

# --- codex: directory trust on a repository it has not seen -----------------
#
# TUI-only gate, so this probe reads a real pane. The scratch repository root is
# freshly created and therefore untrusted in the operator's store; neither branch
# answers the dialog, so neither persists a trust decision.
codex_pane_text() {  # <window> <launch-command>
  tmux -S "$SOCK" kill-session -t "$1" >/dev/null 2>&1 || true
  tmux -S "$SOCK" new-session -d -s "$1" -x 200 -y 50 -c "$2" "$3"
  local waited=0
  while [ "$waited" -lt 40 ]; do
    sleep 2
    waited=$((waited + 2))
    case "$(tmux -S "$SOCK" capture-pane -p -t "$1" 2>/dev/null)" in
      *'Do you trust the contents of this directory?'*|*'tokens used'*|*'esc to interrupt'*|*'Esc to interrupt'*) break ;;
    esac
  done
  tmux -S "$SOCK" capture-pane -p -t "$1" 2>/dev/null
  tmux -S "$SOCK" kill-session -t "$1" >/dev/null 2>&1 || true
}

probe_codex() {
  local case_dir wt launch text rec bare
  if ! command -v codex >/dev/null 2>&1; then
    note_absent codex "binary not installed"
    return 0
  fi
  rec=$(generate_spawn_artifacts codex-live codex live-gate-codex)
  IFS='|' read -r case_dir _ _ wt <<EOF
$rec
EOF
  launch=$(cat "$case_dir/launch.log")
  [ -n "$launch" ] || fail "codex $(codex --version): fm-spawn recorded no launch command"

  # Negative control: the same launch with the trust override stripped must still
  # stop on the dialog, so a pass below is the override's doing.
  bare=$(printf '%s' "$launch" | sed "s/-c 'projects=[^']*' //")
  [ "$bare" != "$launch" ] || fail "codex $(codex --version): no trust override was present to strip"
  text=$(codex_pane_text fm-gate-codex-control "$wt" "$bare")
  case "$text" in
    *'Do you trust the contents of this directory?'*) : ;;
    *) fail "codex $(codex --version): the negative control did not reach the trust dialog, so this probe proves nothing" ;;
  esac

  text=$(codex_pane_text fm-gate-codex "$wt" "$launch")
  case "$text" in
    *'Do you trust the contents of this directory?'*)
      fail "codex $(codex --version): the directory-trust override no longer suppresses the dialog" ;;
  esac
  case "$text" in
    *'Hooks need review'*)
      fail "codex $(codex --version): hook review now blocks an unattended launch; hook trust is not firstmate's to grant" ;;
  esac

  CHECKED=$((CHECKED + 1))
  pass "codex $(codex --version) launches into an unseen repository with no trust dialog"
}

probe_claude
probe_codex

# Harnesses firstmate installs no launch-gate artifact for: their own autonomy
# flag is the entire mechanism, and there is nothing version-specific here for a
# live probe to hold. They are named rather than silently omitted.
for h in opencode pi pi-signed grok kimi; do
  if command -v "$h" >/dev/null 2>&1; then
    printf '# uncovered - %s: installed, but firstmate installs no launch-gate artifact for it (see docs/verification/harness-launch-gates.md)\n' "$h"
  else
    note_absent "$h" "binary not installed"
  fi
done

[ "$CHECKED" -gt 0 ] || fail "no harness with a launch-gate artifact was installed, so this run verified nothing"

printf '# all fm-launch-gates live probes passed (%d harness(es) exercised)\n' "$CHECKED"
