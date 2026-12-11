# skill

A Claude Code **plugin marketplace** of independently installable skills.
Each skill in the table below is its own plugin — install only the ones you
want, each as its own `plugins/<name>/`.

| Skill               | Plugin            | What it does                                                                 |
| ------------------- | ------------------ | ---------------------------------------------------------------------------- |
| **gh-pr-reply**      | `gh-pr-reply`      | Fetch a PR's review comments (humans + bots), apply valid fixes, reply to every thread. |
| **gh-pr-approve**    | `gh-pr-approve`    | Review a colleague's PR, then approve or request changes and file follow-up issues. |
| **statusline-kit**   | `statusline-kit`   | Install the statusline (model, cwd/branch, context usage, session token totals) into a fresh environment, identical to wherever it was set up originally. |
| **skill-optimizer**  | `skill-optimizer`  | Slim and restructure a SKILL.md without losing behavior, trigger coverage, anchors, or facts: measure → invariants → plan → five levers (description slim, prose compression, reference split, shell externalization, hook absorption) → verify. Also detects duplicated skill copies and unifies them. |
| **agent-clinic**     | `agent-clinic`     | Diagnose and treat a repo's context/doc health: trim bloated CLAUDE.md/AGENTS.md, resync public docs with the current code, untrack leaked editor config, and clear out finished planning artifacts. |
| **agent-update**     | `agent-update`     | Install the latest native release directly, skipping `claude update`'s fixed download deadline that fails on a slow proxy: manifest lookup, resumable checksum-verified download, atomic symlink swap. |
| **agent-delegation**  | `agent-delegation`  | Delegate a GitHub issue to Claude Code CLI end to end: implement → open PR → adversarial review by the delegating agent → re-delegation loop until every review comment is resolved and independently verified. |
| **agent-dispatch**    | `agent-dispatch`    | Advance a map issue's frontier (or that of a condition-defined issue set, e.g. by label or author) to the end: subagents self-grill every startable `needs-triage` issue → the orchestrator decides what the evidence settles and asks the human only the contested rest → each issue is rewritten as an agent contract and moved to `ready-for-agent` → implement / diagnosing-bugs subagents open draft PRs (one issue at a time by default) → the orchestrator reviews each PR with an adversarial reviewer plus its own mechanical checks (PR shape, test reruns in throwaway worktrees, mutation runs) → **when clean it lands the PR itself** (the repo's own landing command or `gh pr merge`, pinned to the reviewed head) and cleans up → next frontier, until the scope is done. Deterministic steps are shared scripts (`frontier.sh`, `in-flight.sh`, `pr-check.sh`, `temp-tree.sh`, `mutate.sh`, `land.sh`, `wait-prs.sh`); light-grade implementation runs on `haiku`·`max`. |

All eight plugins are fully independent — no shared files, no install ordering,
no cross-plugin requirements. `agent-dispatch` drives skills from the external
[mattpocock-skills](https://github.com/mattpocock/skills) plugin (see Prerequisites).
It does not need pstack: its discipline cards are condensed from pstack (MIT) and
ship inside the plugin.

## Prerequisites

- **[GitHub CLI](https://cli.github.com)** authenticated (`gh auth login`).
  Needed by `gh-pr-reply`, `gh-pr-approve`, and `agent-delegation`.
- **`jq`**, **`git`**, **`bash` 4+**.
- `perl` for the maintainer guards under `scripts/` (`check-ascii.sh`, `check-quotes.sh`, `check-scan.sh`).
- For maintainers: the in-house skill scanner `cisco-ai-skill-scanner==2.3.2` (Python 3.11-3.14), used by `scripts/check-scan.sh`. Install it once (only the install needs network): `uv venv <dir> && uv pip install --python <dir>/bin/python cisco-ai-skill-scanner==2.3.2`, then `SKILL_SCANNER=<dir>/bin/skill-scanner`.
- Optional: `shellcheck` (lint of any shell scripts), `actionlint` (workflow lint).
- `statusline-kit`, `skill-optimizer`, and `agent-clinic` have no external dependencies
  beyond `bash`.
- `agent-update` needs `curl` and `sha256sum` (or macOS's `shasum`), no `jq`.
- `agent-delegation` needs the **Claude Code CLI** (`claude` on PATH,
  authenticated — `claude auth status` to check) in addition to `gh`.
- `agent-dispatch` needs `gh` and the **mattpocock-skills** plugin
  (`/plugin install mattpocock-skills@claude-plugins-official`), whose
  `grilling`, `domain-modeling`, `tdd`, and `diagnosing-bugs` skills it hands to
  its subagents. It merges the PRs it has reviewed as clean itself; when branch
  protection requires a human approval it marks the PR ready and polls it (and
  other sessions' PRs that block the map) with `gh` in a background shell. Before
  taking an issue it reads the local Claude Code session records
  (`~/.claude/sessions`, `~/.claude/projects`) with `jq` and skips issues another
  live session already holds. The repo should have its triage labels
  (`needs-triage`, `ready-for-agent`, `ready-for-human` or their mapped names)
  and a map issue whose sub-issues use GitHub's native blocked-by dependencies.
  pstack is not required: the six discipline cards in
  `references/disciplines.md` are condensed from pstack's (MIT) principle skills,
  each card naming its source.

## Install

In Claude Code:

```text
/plugin marketplace add jemings/skill
/plugin install gh-pr-reply@skill
/plugin install gh-pr-approve@skill
/plugin install statusline-kit@skill
/plugin install skill-optimizer@skill
/plugin install agent-clinic@skill
/plugin install agent-update@skill
/plugin install agent-delegation@skill
/plugin install agent-dispatch@skill
```

Install only the plugins you want — each is independent. Then reload plugins
(`/reload-plugins`) if prompted. The skills are invoked as
`/gh-pr-reply:gh-pr-reply`, `/gh-pr-approve:gh-pr-approve`,
`/statusline-kit:statusline-kit`, `/skill-optimizer:skill-optimizer`,
`/agent-clinic:agent-clinic`, `/agent-update:agent-update`,
`/agent-delegation:agent-delegation`, `/agent-dispatch:agent-dispatch` — or
auto-trigger from natural-language requests (see each skill's description).

A copy made with `npx skills add` is never updated, and the unprefixed
`/<name>` can invoke that stale copy instead of the plugin (`/<name>:<name>`).
If you use a plugin, delete the copy (`~/.claude/skills/<name>` and whatever it
links to).

## agent-dispatch in OpenCode

`agent-dispatch` also runs in OpenCode. Install it by symlinking its skill
directory from a clone of this repository into an OpenCode skill root
(`~/.config/opencode/skills`, `~/.agents/skills` or `~/.claude/skills`):

```sh
git clone https://github.com/jemings/skill.git ~/src/skill
mkdir -p ~/.config/opencode/skills
ln -s ~/src/skill/plugins/agent-dispatch/skills/agent-dispatch ~/.config/opencode/skills/agent-dispatch
```

Update it with `git -C ~/src/skill pull`. Step 0 of the skill
(`in-flight.sh --where`) reports `VERDICT PLUGIN` when it runs from the link
target. Prefer `~/.config/opencode/skills`: Claude Code also reads
`~/.claude/skills`, where the link is an unprefixed copy (see above). The skill
still needs `gh`, `jq`, `python3` (to read OpenCode session records) and the
mattpocock-skills skills in a skill root. How the skill maps Claude Code tool
names to OpenCode is in
[`references/harnesses.md`](plugins/agent-dispatch/skills/agent-dispatch/references/harnesses.md).

## statusline-kit — statusline setup

Installs the statusline (model · cwd/branch · context usage · session token
totals) into `~/.claude/`, so a new machine or container gets the exact same
setup in one shot:

```text
/statusline-kit:statusline-kit
```

or just ask "새 환경에 statusline 셋업해줘" / "set up the statusline here". See
[`plugins/statusline-kit/skills/statusline-kit/SKILL.md`](plugins/statusline-kit/skills/statusline-kit/SKILL.md)
for what it installs and how.

## Repository layout

This is a **multi-plugin marketplace**: `.claude-plugin/marketplace.json`
lists one plugin per skill, each rooted at `plugins/<name>/` with its own
`.claude-plugin/plugin.json`. Installing one plugin never pulls in another's
files — each is a self-contained, independently installable unit.

```
.claude-plugin/
└── marketplace.json                          # catalog: one entry per plugin below
.github/workflows/
└── checks.yml                                # CI: the guards and harnesses below on every PR and main push (not a required check)
scripts/
├── check-ascii.sh                            # maintainer guard: non-ASCII (besides Hangul) under a path; not shipped with plugins
├── check-quotes.sh                           # maintainer guard: shell files whose quotes stay open to EOF (what the in-house scanner misreads, #38)
├── test-check-quotes.sh                      # harness for check-quotes.sh (optional SCANNER_PY differential)
├── check-scan.sh                             # maintainer guard: runs the in-house skill scanner over a path, fails on is_safe: false (exit 3 = scanner unusable)
├── test-check-scan.sh                        # harness for check-scan.sh (stub scanner; optional SCANNER_BIN differential)
├── check-version.sh                          # maintainer guard: a change under plugins/<name>/ must raise that plugin.json version vs the merge-base (exit 3 = cannot judge, e.g. shallow clone)
└── test-check-version.sh                     # harness for check-version.sh (temp git repos, no network)
plugins/
├── gh-pr-reply/   (plugin.json + skills/gh-pr-reply/{SKILL.md, references/})
├── gh-pr-approve/ (plugin.json + skills/gh-pr-approve/{SKILL.md, references/})
├── statusline-kit/ (plugin.json + skills/statusline-kit/{SKILL.md, scripts/})
├── skill-optimizer/ (plugin.json + skills/skill-optimizer/SKILL.md)
├── agent-clinic/  (plugin.json + skills/agent-clinic/{SKILL.md, references/})
├── agent-update/ (plugin.json + skills/agent-update/{SKILL.md, scripts/})
├── agent-delegation/ (plugin.json + skills/agent-delegation/SKILL.md)
└── agent-dispatch/ (plugin.json + skills/agent-dispatch/{SKILL.md, references/, scripts/})
```

New skills land here the same way — add `plugins/<name>/.claude-plugin/plugin.json`
+ `plugins/<name>/skills/<name>/SKILL.md`, then list it in `marketplace.json`.

`marketplace.json`'s `renames` map records plugins that were renamed
(`"old": "new"`) or removed (`"old": null`), so existing installs migrate or get
cleaned up on the next marketplace sync instead of failing to load.

## Develop / test

```bash
bash plugins/statusline-kit/skills/statusline-kit/scripts/test-install.sh   # statusline-kit install script (isolated tmp HOME)
bash plugins/agent-dispatch/skills/agent-dispatch/scripts/test-scripts.sh   # agent-dispatch wait-prs.sh · in-flight.sh incl. --where (gh stub that runs host jq, bash:3.2 if docker image exists), plus static checks of SKILL.md, references/ (briefs, discipline cards)
bash plugins/agent-dispatch/skills/agent-dispatch/scripts/test-tools.sh     # agent-dispatch land.sh · pr-check.sh · temp-tree.sh · mutate.sh · frontier.sh (gh stub, real git, temp bare remote)
bash scripts/check-ascii.sh plugins/agent-dispatch                              # agent-dispatch must stay ASCII punctuation (exit 1 lists offenders)
bash scripts/check-quotes.sh plugins/agent-dispatch                             # unbalanced quotes the in-house scanner would misread (exit 1 lists file:line:state)
bash scripts/test-check-quotes.sh                                               # check-quotes.sh harness (SCANNER_PY=<scanner python> adds a differential run)
bash scripts/check-scan.sh plugins                                              # whole in-house skill scanner, is_safe gate (exit 1 lists file:line:rule severity, exit 3 = scanner missing)
bash scripts/test-check-scan.sh                                                 # check-scan.sh harness (stub scanner; SCANNER_BIN=<skill-scanner> adds a real-scanner differential)
bash scripts/check-version.sh                                                   # plugins/<name>/ changed without raising its plugin.json version vs merge-base with origin/main (exit 1 lists them; git fetch origin main first)
bash scripts/test-check-version.sh                                              # check-version.sh harness (temp git repos)
```

CI (`.github/workflows/checks.yml`) runs all of the above plus `actionlint` on every pull request and every push to `main`.

## License

[Apache-2.0](LICENSE).
