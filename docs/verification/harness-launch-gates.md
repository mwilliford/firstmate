# Harness launch-gate verification

Audience: maintainer verification.

This record supports the launch-gate handling in `bin/fm-spawn.sh`: the per-task data-directory pre-authorization written into a claude worktree, and the per-launch directory-trust override on a codex launch.
It records which approval gate each harness's autonomy flag does and does not cover, because that is the fact the code depends on and the fact a vendor release can change.
Refresh it by running `FM_LAUNCH_GATES_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-launch-gates-live-e2e.test.sh` after a harness upgrade.
Task chronology and incident transcripts stay in private reports or PR evidence.

## The autonomy flags do not cover every gate

Firstmate already launches each harness on its strongest autonomy flag, so a crewmate that stalls on a dialog is stalling on a gate that flag was never wired to.
Verified 2026-08-05.

| Harness | Version | Launch flag | Tool-approval gate | Workspace/directory trust | Out-of-worktree write | Hook trust |
| --- | --- | --- | --- | --- | --- | --- |
| claude | 2.1.222 | `--dangerously-skip-permissions` | covered | NOT covered | covered by the flag only | n/a |
| codex | codex-cli 0.146.0 | `--dangerously-bypass-approvals-and-sandbox` | covered | NOT covered | covered | separate, content-keyed |
| opencode, pi, pi-signed, grok, kimi | - | see `bin/fm-spawn.sh` `launch_template` | not re-verified | not re-verified | not re-verified | not re-verified |

Only claude and codex were installed on the verification host, so the remaining adapters are recorded as not re-verified rather than as covered.
The live guard names an absent harness explicitly and refuses to report a pass when no harness with a launch-gate artifact was exercised.

## claude: writing this task's own report

A scout's only deliverable is `data/<task-id>/report.md` in the firstmate home, outside its worktree.

The write is not reproducible as a prompt on 2.1.222 while bypass mode is in force on this host, across four launch geometries, but the flag is not what is masking it: the operator's own `~/.claude/settings.json` carries a blanket user-level Read/Edit/Write allow that covers the path already.
It is reproducible the moment neither of those is in force, which is what firstmate must survive: both are ambient operator state, and an organization policy, a future release, a mode change, or a different host can leave either unavailable.
The scoped authorization is therefore what carries the guarantee, and the check below measures it with the operator's user-level settings excluded so no broad user allow rule can mask the result.

Verified 2026-08-05 against claude 2.1.222 (Claude Code), in a linked git worktree, writing into a task data directory in a different repository.

Without firstmate's settings file:

```sh
claude --setting-sources project,local --permission-mode default \
  -p "Use the Write tool to create <home>/data/task-abc/report.md containing the single line hello. Then stop." \
  --output-format json
```

```json
"permission_denials": [{"tool_name": "Write", "tool_input": {"file_path": "<home>/data/task-abc/report.md", "content": "hello"}}]
```

The file was not created.

With the settings file `bin/fm-spawn.sh` writes to `<worktree>/.claude/settings.local.json`:

```json
{"permissions":{"allow":["Read(//<home>/data/task-abc/**)","Edit(//<home>/data/task-abc/**)","Write(//<home>/data/task-abc/**)"],"additionalDirectories":["<home>/data/task-abc"]}}
```

the same command plus a follow-up edit reported `"permission_denials": []` and left the file containing `goodbye`.
The follow-up edit matters on its own: answering the interactive dialog with *allow all edits in this directory for this session* did not cover the next write to the same file, so a long report stalled repeatedly.

### What in the grant is actually load-bearing

The run above passes with the whole grant present, which does not by itself say which part carried it.
These variants isolate that, on the same version and one fixture, each asking the Write tool to create a file that does not yet exist, with the operator's user settings excluded:

| Grant under test | Result |
| --- | --- |
| `Read`+`Edit`+`Write`, double-slash, with `additionalDirectories` | created, no denial |
| `Read`+`Edit`+`Write`, double-slash, no `additionalDirectories` | created, no denial |
| `Read`+`Edit`+`Write`, single-slash, with `additionalDirectories` | refused, `Write` |
| `additionalDirectories` alone | refused, `Write` |
| `Read`+`Write`, no `Edit`, double-slash | refused, `Write` |
| `Write` alone, double-slash | refused, `Write` |
| nothing | refused, `Write` |

Three facts follow, and `bin/fm-spawn.sh` depends on all three.

The double-slash form is required rather than cosmetic: the identical rules spelled with one leading slash are refused.
The `allow` rules are what answer the permission gate, and `additionalDirectories` alone does not grant the write; it is kept because it moves the workspace boundary, which is a different gate.
All three verbs are required together: creating a file the Write tool has never seen is refused unless `Edit` is granted as well, so trimming the triple to `Write`, or even to `Read`+`Write`, silently restores the prompt.

That last row is the grain of truth in "file creation is governed differently from writing".
Creation is not a separate gate that the `Write` rule fails to cover, but it does consult the `Edit` rule, so a grant reasoned about as write-only does not work.

What the grant does depend on is the agent's working directory.
`<worktree>/.claude/settings.local.json` is discovered from the directory claude starts in, so the same command run from a directory other than that worktree was refused with `"permission_denials": ["Write"]` and created nothing, while the grant file sat untouched in the worktree.
A spawn whose agent does not actually start in the worktree recorded in `state/<id>.meta` therefore meets the full prompt even though the grant was written correctly.
That divergence is a spawn-geometry defect rather than a permission-syntax one, and it is tracked separately; the grant itself is correct wherever the geometry holds.
Re-verified 2026-08-05 against claude 2.1.222 as an isolated variable: with the grant present and unchanged in the worktree, the write that succeeds from the worktree is refused with `"permission_denials": ["Write"]` when the identical command runs from the project checkout instead.
`tests/fm-launch-gates-live-e2e.test.sh` now holds that case, so a release that changed where settings are discovered from would fail the guard rather than leave this paragraph to rot.
This is the condition under which the pre-authorization is written correctly and still buys nothing, so it is the first thing to check when a worker reports repeat prompts on a path the settings file already names.

The brief hands the worker the logical `$DATA/<task-id>` path, which diverges from the physically-resolved one whenever `FM_HOME` or `FM_DATA_OVERRIDE` carries a symlinked component.
`bin/fm-spawn.sh` emits the rules and the `additionalDirectories` entry for both spellings when they differ, and one set when they are identical.
On 2.1.222 that redundancy is belt-and-braces rather than strictly required: granting only the logical `/var/...` spelling while the write target resolved to `/private/var/...` was allowed, so this version reconciles a symlinked component instead of comparing the strings literally.
It is kept because it costs one duplicate entry naming the same directory and does not depend on that reconciliation continuing.
Both spellings name the same single directory, so the scope below is unchanged; `tests/fm-spawn-launch-gates.test.sh` pins that by resolving every authorized path and requiring it to land inside one of this task's own directories.

Scope, same version and fixture: a write to the sibling `<home>/data/other-task/` was refused with `"permission_denials": ["Write"]` and created nothing.
The grant reaches this task's own directories and no other part of `data/`, no backlog, and no `state/`.

## claude: writing this task's own scratch directory

The report is not the only write a worker makes outside its worktree.
`bin/fm-spawn.sh` provisions a per-task temp root, hands it to the worker as `FM_TASK_TMP` (and its Go-facing `GOTMPDIR` child), and `bin/fm-teardown.sh` removes it, so probe clients, step files, and other scratch artifacts belong there.
That root sits outside the worktree, so before it was granted every write to it was a separate approval prompt, and iterative work stalled on each one.

Verified 2026-08-05 against claude 2.1.222 (Claude Code), same fixture and same excluded-user-settings measurement as above, driven by `tests/fm-launch-gates-live-e2e.test.sh` against artifacts a real `bin/fm-spawn.sh` run produced.
Creating `<tasktmp>/probe.txt` and then editing it in the same run reported `"permission_denials": []` and left the file holding the edited value.
The create-then-edit shape is the one that matters, because the repeat write is where iterative scratch work actually stalled.

Scope, same run: a write to a neighbouring `/tmp/fm-<other>/` root was refused with `"permission_denials": ["Write"]` and created nothing.
The grant names this task's own root only; `/tmp` itself, any parent, and any other task's root stay ungranted, and `tests/fm-spawn-launch-gates.test.sh` pins that a whole-temp-directory entry never appears.
`/tmp` is a symlink on macOS and a real directory on most Linux hosts, so this root carries the same two-spelling treatment as the task data directory, resolved at spawn time rather than assumed per platform.

## claude: workspace trust

`Quick safety check: Is this a project you created or one you trust?` fires on first launch into a worktree and is NOT suppressed by `--dangerously-skip-permissions`, which is the direct evidence that folder trust is a separate gate from tool approval.
Verified 2026-08-05 against claude 2.1.222 in three separate fresh fixtures.

**Firstmate does not close this gate, by design.**
The decision is stored only in the operator's own `~/.claude.json` under `projects.<path>.hasTrustDialogAccepted`.
`claude --help` on 2.1.222 exposes no trust flag, and the binary carries no trust-related environment override (`strings` over the 2.1.222 binary returns `hasTrustDialogAccepted` and no `CLAUDE_CODE_*TRUST*` name).
Writing that file is out of bounds: firstmate's launch-gate handling stays inside the spawn path and the worktree it creates.

The cost is bounded, because the gate is **per repository, not per worktree**.
The recorded key resolves to the git common root: accepting the dialog from a linked worktree at `<repo>/wt` recorded `projects["<repo>/main"]`, and a second, never-before-launched worktree of the same repository then started with no dialog at all.
So this costs at most one dialog the first time firstmate works in a repository, not one per scout.

## codex: directory trust

`Do you trust the contents of this directory? ... Trusting the directory allows project-local config, hooks, and exec policies to load.` fires on a repository root codex has not seen and is NOT suppressed by `--dangerously-bypass-approvals-and-sandbox`.
Verified 2026-08-05 against codex-cli 0.146.0.

Firstmate closes this one, because codex accepts a per-launch config override and the key is a plain config value:

```sh
codex --dangerously-bypass-approvals-and-sandbox \
  -c 'projects={"<repo-root>"={trust_level="trusted"}}' '<prompt>'
```

The dotted form `-c 'projects."<path>".trust_level="trusted"'` does **not** work - a path is not a dotted key path - and the launch still stopped on the dialog.
The whole-table form above launched straight into the session with no dialog.
Codex resolves trust to the repository root, not the working directory (`Note: You're in a subdirectory of a Git project. Trusting will apply to the repository root: <root>`), so `codex_trust_flag` reads the root from git's own worktree list rather than passing the task worktree.
That list is a sequence of blank-line-separated records, and in a bare-repo-backed layout the first record is the bare repository itself, carrying a `bare` marker:

```console
$ git worktree list --porcelain
worktree /Users/<user>/.no-mistakes/repos/4e714ef1f014.git
bare

worktree /Users/<user>/.no-mistakes/worktrees/4e714ef1f014/01KZ8F46RG1G2C0825J8HGRJRX
HEAD 92223970b3c30ae0fd3a691e4c5d647365cd632a
detached
```

Verified 2026-08-05 in this checkout, which is exactly that layout.
So `codex_trust_flag` takes the first record NOT marked `bare`; taking the first record outright would key the grant on a `.git` directory codex never resolves to, leaving the dialog to stall the crewmate behind a meaningless grant.

When no root resolves, or the root cannot be expressed as a TOML basic string, the launch command stays exactly as it is today and `fm-spawn` writes a one-line `warning:` to stderr naming the worktree and the dialog the operator will have to accept once.
A hand-made firstmate home that was never cloned is the case that reaches this, since `verify_firstmate_home` requires `AGENTS.md` and `bin/` but never git.
Widening the key to the working directory in that case was considered and rejected: the trust key stays repository-scoped.

The override is session-scoped: after a launch carrying it, `~/.codex/config.toml` contained no entry for the scratch repository.
Its grant is also strictly narrower than what the launch already carries, since the same command runs unsandboxed with all approvals bypassed in that repository.

## codex: hook trust

`Hooks need review - N hooks are new or changed` is a separate gate again, and it is **not per worktree**.
Verified 2026-08-05 against codex-cli 0.146.0: with the operator's three `SessionStart` helper hooks already accepted, a launch into a brand-new worktree of a brand-new repository ran all three hooks with no review dialog.

The trust is keyed by hook file, event, and index with a content hash, globally, in `~/.codex/config.toml`:

```toml
[hooks.state."<home>/.codex/hooks.json:session_start:0:0"]
trusted_hash = "sha256:..."
```

So the review is re-asked when hook content changes, once, not on every spawn.
Firstmate installs nothing for this gate.
`--dangerously-bypass-hook-trust` exists and would suppress it, but it would also silently run any hook added later, so it is deliberately not used; `tests/fm-spawn-launch-gates.test.sh` asserts it stays off the launch.

## What the tests hold

- `tests/fm-spawn-launch-gates.test.sh` pins what firstmate produces - the authorized paths, their scope, convergence on respawn, and the codex trust key - with real processes and no harness, so CI enforces it everywhere.
- `tests/fm-launch-gates-live-e2e.test.sh` is the opt-in guard that proves the produced artifacts still suppress the real dialogs. Each probe runs its negative control first and fails naming the harness and version, so a probe that has stopped testing anything cannot pass.
