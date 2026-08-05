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

# How many spellings of one task directory the settings file must carry: the
# physically-resolved one always, plus the logical one the brief hands the worker
# whenever a symlinked path component makes the two differ (macOS resolves both
# /tmp and /var, so which case a host lands in is not a constant).
task_dir_spellings() {  # <logical-data-dir> <task-id>
  local data=$1 id=$2
  if [ "$data/$id" = "$(real_path "$data")/$id" ]; then
    printf '1\n'
  else
    printf '2\n'
  fi
}

# The per-task temp root fm-spawn provisions, and how many spellings of it the
# settings file must carry. /tmp is a symlink on macOS and a real directory on
# most Linux hosts, so whether the logical and physical names differ is a host
# fact, not a constant.
task_tmp_dir() {  # <task-id>
  printf '/tmp/fm-%s\n' "$1"
}

task_tmp_spellings() {  # <task-id>
  local t
  t=$(task_tmp_dir "$1")
  if [ "$t" = "$(real_path "$t" 2>/dev/null || printf '%s\n' "$t")" ]; then
    printf '1\n'
  else
    printf '2\n'
  fi
}

# Every path a settings file authorizes, one per line: the additionalDirectories
# entries plus the directory prefix of each permission rule.
authorized_paths() {  # <settings-file>
  jq -r '
    (.permissions.additionalDirectories // [])[],
    ((.permissions.allow // [])[] | sub("^[A-Za-z]+\\(//"; "/") | sub("/\\*\\*\\)$"; ""))
  ' "$1"
}

# The scope proof: every authorized path, resolved physically so the check is
# independent of which spelling it was written in, must land inside one of this
# task's own directories. Callers count the paths first, so this can never pass
# by inspecting nothing.
assert_authorization_scope() {  # <settings-file> <allowed-root>...
  local settings=$1 p r ok
  shift
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    p=$(real_path "$p" 2>/dev/null || printf '%s\n' "$p")
    ok=0
    for r in "$@"; do
      case "$p" in
        "$r"|"$r"/*) ok=1 ;;
      esac
    done
    [ "$ok" = 1 ] || fail "authorization escapes this task's own directories: '$p'"
  done <<EOF
$(authorized_paths "$settings")
EOF
}

test_claude_preauthorizes_only_this_tasks_own_data_directory() {
  local rec id=gate-cl-1 out settings taskdir tmpdir count spellings tmpspellings roots
  rec=$(make_spawn_case claude-scope claude "$id" gate-cl-1-sibling)
  read_case_record "$rec"

  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "claude scout spawn should succeed: $out"

  settings="$WT_DIR/.claude/settings.local.json"
  assert_present "$settings" "claude spawn did not write the worktree settings file"
  jq -e . "$settings" >/dev/null || fail "claude settings file is not valid JSON"

  taskdir="$(real_path "$HOME_DIR/data")/$id"
  tmpdir=$(real_path "$(task_tmp_dir "$id")")
  spellings=$(task_dir_spellings "$HOME_DIR/data" "$id")
  tmpspellings=$(task_tmp_spellings "$id")
  roots=$((spellings + tmpspellings))
  [ "$(jq -r '.permissions.additionalDirectories | length' "$settings")" = "$roots" ] \
    || fail "expected $roots additional directory entries"
  jq -e --arg d "$taskdir" '.permissions.additionalDirectories | index($d)' "$settings" >/dev/null \
    || fail "additional directories do not name this task's own data directory"

  # Read, Edit, and Write together are what a report costs: create it, then keep
  # editing the same file. A missing Edit rule is the observed repeat-prompt.
  count=$(jq -r '[.permissions.allow[] | select(startswith("Read(") or startswith("Edit(") or startswith("Write("))] | length' "$settings")
  [ "$count" = "$((roots * 3))" ] || fail "expected Read, Edit, and Write rules per spelling, got $count"

  # Nothing authorized may reach outside this task's own data directory and temp
  # root, so no sibling task's material, no other part of data/, and no fleet
  # state. Count first, so the scope walk can never pass by inspecting nothing.
  count=$(authorized_paths "$settings" | grep -c .)
  [ "$count" = "$((roots * 4))" ] || fail "expected $((roots * 4)) authorized paths to inspect, got $count"
  assert_authorization_scope "$settings" "$taskdir" "$tmpdir"
  pass "claude pre-authorizes this task's own data directory and temp root, and nothing wider"
}

test_claude_preauthorizes_this_tasks_own_temp_root() {
  local rec id=gate-cl-6 other=gate-cl-6-sibling out settings tmpdir
  rec=$(make_spawn_case claude-tasktmp claude "$id" "$other")
  read_case_record "$rec"

  out=$(run_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "claude scout spawn should succeed: $out"

  settings="$WT_DIR/.claude/settings.local.json"
  tmpdir=$(task_tmp_dir "$id")

  # The temp root fm-spawn provisions is where a worker naturally keeps probe
  # clients and scratch artifacts, and it sits outside the worktree: ungranted,
  # every write to it costs an approval the captain has to clear by hand.
  jq -e --arg d "$tmpdir" '.permissions.additionalDirectories | index($d)' "$settings" >/dev/null \
    || fail "this task's own temp root is not authorized"
  jq -e --arg g "Write(//${tmpdir#/}/**)" '.permissions.allow | index($g)' "$settings" >/dev/null \
    || fail "no Write rule for this task's own temp root"
  jq -e --arg g "Edit(//${tmpdir#/}/**)" '.permissions.allow | index($g)' "$settings" >/dev/null \
    || fail "no Edit rule for this task's own temp root"

  # Widening to a parent is the failure this grant must not become: /tmp itself
  # would reach every other task's scratch and every unrelated program's temp.
  jq -e '[.permissions.additionalDirectories[] | select(. == "/tmp" or . == "/private/tmp")] | length == 0' \
    "$settings" >/dev/null || fail "the grant widened to the whole temp directory"
  assert_not_contains "$(cat "$settings")" "fm-$other" \
    "another task's temp root must stay unreachable"
  pass "the temp root grant names exactly this task's own directory"
}

test_claude_authorizes_both_spellings_of_one_task_directory() {
  local rec id=gate-cl-5 sibling=gate-cl-5-sibling out settings link logical physical count tmpdir tmpspellings
  rec=$(make_spawn_case claude-symlinked-data claude "$id" "$sibling")
  read_case_record "$rec"

  # A symlinked path component is what makes the logical path the brief hands the
  # worker ($DATA/<task-id>) differ from the physically-resolved one; claude
  # matches its rules by path string, so only authorizing one spelling leaves the
  # write the worker actually attempts ungranted.
  link="$CASE_DIR/home-link"
  ln -s "$HOME_DIR" "$link" || fail "could not build the symlinked home fixture"
  logical="$link/data/$id"
  physical="$(real_path "$HOME_DIR/data")/$id"
  [ "$logical" != "$physical" ] || fail "fixture did not produce two distinct spellings"

  out=$(run_scout_spawn "$link" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "claude scout spawn through a symlinked home should succeed: $out"

  settings="$WT_DIR/.claude/settings.local.json"
  assert_present "$settings" "claude spawn did not write the worktree settings file"
  jq -e . "$settings" >/dev/null || fail "claude settings file is not valid JSON"

  jq -e --arg d "$physical" '.permissions.additionalDirectories | index($d)' "$settings" >/dev/null \
    || fail "the physical spelling of the task directory is not authorized"
  jq -e --arg d "$logical" '.permissions.additionalDirectories | index($d)' "$settings" >/dev/null \
    || fail "the logical spelling the brief hands the worker is not authorized"
  jq -e --arg g "Write(//${physical#/}/**)" '.permissions.allow | index($g)' "$settings" >/dev/null \
    || fail "no Write rule for the physical spelling"
  jq -e --arg g "Write(//${logical#/}/**)" '.permissions.allow | index($g)' "$settings" >/dev/null \
    || fail "no Write rule for the logical spelling"

  # Two spellings of one directory is not a wider grant: every authorized path
  # must still resolve inside that single task directory or this task's own temp
  # root, and the sibling task must stay unreachable through either name.
  tmpdir=$(real_path "$(task_tmp_dir "$id")")
  tmpspellings=$(task_tmp_spellings "$id")
  count=$(authorized_paths "$settings" | grep -c .)
  [ "$count" = "$(((2 + tmpspellings) * 4))" ] \
    || fail "expected $(((2 + tmpspellings) * 4)) authorized paths to inspect, got $count"
  assert_authorization_scope "$settings" "$physical" "$tmpdir"
  assert_not_contains "$(cat "$settings")" "/data/$sibling" \
    "a sibling task's directory must stay unreachable through either spelling"
  pass "both spellings of the one task directory are authorized and nothing wider"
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
  [ "$(jq -r '.permissions.allow | length' "$settings")" \
    = "$(( ($(task_dir_spellings "$HOME_DIR/data" "$id") + $(task_tmp_spellings "$id")) * 3 ))" ] \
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

# A bare-repo-backed layout: the repository itself is bare and every checkout is a
# linked worktree, which is how firstmate's own gate worktrees are laid out.
make_bare_backed_worktree() {  # <case-dir> <worktree> -> prints the bare dir
  local case_dir=$1 wt=$2 seed bare
  seed="$case_dir/bare-seed"
  bare="$case_dir/bare.git"
  fm_git_init_commit "$seed"
  git clone --quiet --bare "$seed" "$bare"
  git -C "$bare" worktree add --quiet -b bare-task "$wt"
  printf '%s\n' "$bare"
}

test_codex_trusts_the_real_checkout_of_a_bare_backed_layout() {
  local rec id=gate-cx-4 out launch bare wt
  rec=$(make_spawn_case codex-bare-root codex "$id")
  read_case_record "$rec"
  wt="$CASE_DIR/bare-wt"
  bare=$(make_bare_backed_worktree "$CASE_DIR" "$wt")

  out=$(run_scout_spawn "$HOME_DIR" "$wt" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  expect_code 0 $? "codex scout spawn into a bare-backed worktree should succeed: $out"

  launch=$(cat "$LAUNCH_LOG")
  # git lists the bare repository FIRST, so taking the first record outright keys
  # the grant on a .git directory codex never resolves to - the grant is then
  # meaningless and the trust dialog still stalls the crewmate.
  assert_not_contains "$launch" "\"$(real_path "$bare")\"={trust_level" \
    "codex trust must never key on the bare repository directory"
  assert_contains "$launch" "projects={\"$(real_path "$wt")\"={trust_level=\"trusted\"}}" \
    "codex launch did not pre-trust the real checkout of a bare-backed layout"
  pass "codex pre-trusts the real checkout, never the bare repository directory"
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

  # This home was made by hand rather than cloned, so it is not a git repository
  # and no repository root resolves. The launch must degrade to exactly today's
  # command rather than emit config codex would reject.
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  expect_code 0 $? "codex secondmate spawn should succeed: $out"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "trust_level" "no repository root resolves, so no trust override belongs on the launch"
  assert_not_contains "$launch" "__CODEXTRUST__" "an unreplaced placeholder reached the launch"
  assert_contains "$launch" "--dangerously-bypass-approvals-and-sandbox" "the codex launch itself was damaged"

  # Degrading is allowed; degrading SILENTLY is not, because the operator then
  # meets an unexplained dialog on a launch meant to run unattended.
  assert_contains "$out" "warning:" "the degrade must announce itself"
  assert_contains "$out" "$(real_path "$sm")" "the warning must name the worktree it could not resolve a root for"
  assert_contains "$out" "Do you trust the contents of this directory?" \
    "the warning must name the dialog the operator will have to accept"
  pass "an unresolvable repository root leaves the codex launch as it was and says so"
}

test_claude_preauthorizes_only_this_tasks_own_data_directory
test_claude_preauthorizes_this_tasks_own_temp_root
test_claude_authorizes_both_spellings_of_one_task_directory
test_claude_preauthorization_keeps_the_busy_state_hooks
test_claude_preauthorization_converges_on_respawn
test_claude_launch_carries_no_codex_trust_override
test_codex_launch_trusts_the_repository_root_not_the_task_worktree
test_codex_trusts_the_real_checkout_of_a_bare_backed_layout
test_codex_ship_launch_keeps_its_turn_end_notification
test_codex_launch_without_a_repository_root_stays_unchanged

echo "# all fm-spawn-launch-gates tests passed"
