#!/usr/bin/env bash
# Behavior tests for the launch-time approval gates bin/fm-spawn.sh closes on the
# crewmate's behalf: claude's pre-authorization of this task's own data/<task-id>/
# directory, and codex's per-launch directory-trust override.
#
# These are the portable half of the contract. They run the REAL fm-spawn against
# a fake tmux pane and a real isolated git worktree, then assert the artifacts
# firstmate produced - the worktree settings file and the literal launch command -
# without starting any harness. Whether those artifacts actually suppress the
# vendor dialogs is a harness-dependent fact and is pinned separately by
# tests/fm-launch-gates-live-e2e.test.sh against installed harnesses.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-launch-gates)

make_spawn_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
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
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      prev=
      for a in "$@"; do
        if [ "$prev" = "-l" ]; then
          printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"
        fi
        prev=$a
      done
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse claude codex
  printf '%s\n' "$fakebin"
}

make_spawn_case() {  # <name> <harness> <task-id>...
  local name=$1 harness=$2 case_dir home proj wt fakebin launchlog id
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf '%s\n' "$harness" > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  touch "$home/state/.last-watcher-beat"
  for id in "$@"; do
    mkdir -p "$home/data/$id"
    printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  done
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog"
}

read_case_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

run_spawn() {  # <home> <wt> <fakebin> <launchlog> <spawn-args...>
  local home=$1 wt=$2 fakebin=$3 launchlog=$4
  shift 4
  : > "$launchlog"
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR='' \
    FM_FAKE_LAUNCH_LOG="$launchlog" GROK_HOME="$home/grok-home" PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

# Scout spawns are the case that motivated this contract: the only deliverable a
# scout writes lives in data/<task-id>/, outside its worktree.
run_scout_spawn() {
  run_spawn "$@" --scout
}

run_ship_spawn() {
  run_spawn "$@" --mode no-mistakes --yolo off
}

real_path() {
  (cd "$1" && pwd -P)
}

# Every path a settings file authorizes, one per line: the additionalDirectories
# entries plus the directory prefix of each permission rule.
authorized_paths() {  # <settings-file>
  jq -r '
    (.permissions.additionalDirectories // [])[],
    ((.permissions.allow // [])[] | sub("^[A-Za-z]+\\(//"; "/") | sub("/\\*\\*\\)$"; ""))
  ' "$1"
}

test_claude_preauthorizes_only_this_tasks_own_data_directory() {
  local rec id=gate-cl-1 out settings taskdir p count
  rec=$(make_spawn_case claude-scope claude "$id" gate-cl-1-sibling)
  read_case_record "$rec"

  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "claude scout spawn should succeed: $out"

  settings="$WT_DIR/.claude/settings.local.json"
  assert_present "$settings" "claude spawn did not write the worktree settings file"
  jq -e . "$settings" >/dev/null || fail "claude settings file is not valid JSON"

  taskdir="$(real_path "$HOME_DIR/data")/$id"
  [ "$(jq -r '.permissions.additionalDirectories | length' "$settings")" = 1 ] \
    || fail "expected exactly one additional directory"
  [ "$(jq -r '.permissions.additionalDirectories[0]' "$settings")" = "$taskdir" ] \
    || fail "additional directory is not this task's own data directory"

  # Read, Edit, and Write together are what a report costs: create it, then keep
  # editing the same file. A missing Edit rule is the observed repeat-prompt.
  count=$(jq -r '[.permissions.allow[] | select(startswith("Read(") or startswith("Edit(") or startswith("Write("))] | length' "$settings")
  [ "$count" = 3 ] || fail "expected Read, Edit, and Write rules, got $count"

  # The scope proof: nothing authorized may reach outside this task's directory,
  # so no sibling task's material, no other part of data/, and no fleet state.
  # Count first, so the loop below can never pass by inspecting nothing.
  count=$(authorized_paths "$settings" | grep -c .)
  [ "$count" = 4 ] || fail "expected 4 authorized paths to inspect, got $count"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$p" in
      "$taskdir"|"$taskdir"/*) : ;;
      *) fail "authorization escapes this task's directory: '$p'" ;;
    esac
  done <<EOF
$(authorized_paths "$settings")
EOF
  pass "claude pre-authorizes this task's own data directory and nothing wider"
}

test_claude_preauthorization_keeps_the_busy_state_hooks() {
  local rec id=gate-cl-2 out settings ev
  rec=$(make_spawn_case claude-hooks-intact claude "$id")
  read_case_record "$rec"
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "claude scout spawn should succeed: $out"

  settings="$WT_DIR/.claude/settings.local.json"
  for ev in UserPromptSubmit Stop StopFailure SessionEnd; do
    jq -e ".hooks[\"$ev\"][0].hooks[0].command" "$settings" >/dev/null \
      || fail "adding permissions dropped the $ev hook"
  done
  pass "the permissions block and the busy-state hooks share one settings file"
}

test_claude_preauthorization_converges_on_respawn() {
  local rec id=gate-cl-3 out settings first second
  rec=$(make_spawn_case claude-respawn claude "$id")
  read_case_record "$rec"
  settings="$WT_DIR/.claude/settings.local.json"

  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "first claude scout spawn should succeed: $out"
  first=$(jq -cS .permissions "$settings")

  # A recovery relaunch reuses the same worktree, so the authorization must
  # converge rather than accumulate duplicate rules.
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "respawn into the same worktree should succeed: $out"
  second=$(jq -cS .permissions "$settings")

  [ "$first" = "$second" ] || fail "respawn changed the authorization"$'\n'"first:  $first"$'\n'"second: $second"
  [ "$(jq -r '.permissions.allow | length' "$settings")" = 3 ] \
    || fail "respawn accumulated duplicate permission rules"
  pass "a respawn into the same worktree converges on the same authorization"
}

test_claude_launch_carries_no_codex_trust_override() {
  local rec id=gate-cl-4 out launch
  rec=$(make_spawn_case claude-no-trust claude "$id")
  read_case_record "$rec"
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "claude scout spawn should succeed: $out"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "trust_level" "a claude launch must not carry codex's trust override"
  assert_not_contains "$launch" "__CODEXTRUST__" "an unreplaced placeholder reached the claude launch"
  pass "the codex trust override stays off every other harness's launch"
}

test_codex_launch_trusts_the_repository_root_not_the_task_worktree() {
  local rec id=gate-cx-1 out launch root
  rec=$(make_spawn_case codex-trust codex "$id")
  read_case_record "$rec"
  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "codex scout spawn should succeed: $out"

  launch=$(cat "$LAUNCH_LOG")
  root=$(real_path "$PROJ_DIR")
  # codex trusts by repository root, so a per-worktree key would silently never
  # match and the dialog would return on the next spawn.
  assert_contains "$launch" "projects={\"$root\"={trust_level=\"trusted\"}}" \
    "codex launch did not pre-trust the repository root"
  assert_not_contains "$launch" "\"$(real_path "$WT_DIR")\"={trust_level" \
    "codex trust must key on the repository root, not the disposable task worktree"
  assert_not_contains "$launch" "__CODEXTRUST__" "an unreplaced placeholder reached the codex launch"
  assert_not_contains "$launch" "bypass-hook-trust" \
    "hook trust must stay under review rather than being blanket-bypassed"
  pass "codex pre-trusts exactly the repository root this spawn works in"
}

test_codex_ship_launch_keeps_its_turn_end_notification() {
  local rec id=gate-cx-2 out launch
  rec=$(make_spawn_case codex-shipwiring codex "$id")
  read_case_record "$rec"
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "codex ship spawn should succeed: $out"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "trust_level=\"trusted\"" "codex ship launch lost the trust override"
  assert_contains "$launch" "$(real_path "$HOME_DIR/state")/$id.turn-ended" \
    "the trust override displaced the codex turn-end notification"
  pass "the trust override composes with codex's existing launch wiring"
}

test_codex_launch_without_a_repository_root_stays_unchanged() {
  local rec id=gate-cx-3 sm out launch
  rec=$(make_spawn_case codex-no-repo codex "$id")
  read_case_record "$rec"
  sm="$CASE_DIR/secondmate-home"
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$sm/data/charter.md"

  # A secondmate home is not a git repository, so no repository root resolves.
  # The launch must degrade to exactly today's command rather than emit config
  # codex would reject.
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  expect_code 0 $? "codex secondmate spawn should succeed: $out"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "trust_level" "no repository root resolves, so no trust override belongs on the launch"
  assert_not_contains "$launch" "__CODEXTRUST__" "an unreplaced placeholder reached the launch"
  assert_contains "$launch" "--dangerously-bypass-approvals-and-sandbox" "the codex launch itself was damaged"
  pass "an unresolvable repository root leaves the codex launch exactly as it was"
}

test_claude_preauthorizes_only_this_tasks_own_data_directory
test_claude_preauthorization_keeps_the_busy_state_hooks
test_claude_preauthorization_converges_on_respawn
test_claude_launch_carries_no_codex_trust_override
test_codex_launch_trusts_the_repository_root_not_the_task_worktree
test_codex_ship_launch_keeps_its_turn_end_notification
test_codex_launch_without_a_repository_root_stays_unchanged

echo "# all fm-spawn-launch-gates tests passed"
