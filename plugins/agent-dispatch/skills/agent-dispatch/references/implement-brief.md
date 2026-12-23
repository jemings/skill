# 구현 서브에이전트 지시문

SKILL.md 6단계에서 이슈마다 채워 보낸다. `<...>` 를 채우고, 종류에 맞는 절차 하나만 남긴다. 병합 갈래(커밋 보존, 합침)는
0단계 `병합` 값에 맞는 쪽 하나만 남긴다. 이 파일을 가리키지 말고
내용을 지시문에 그대로 넣는다. `<scripts>` 는 이 스킬의 `scripts/` 절대 경로다.
`<사본 옵션>` 은 0단계에서 정한 `temp-tree.sh` 의 `--link`/`--copy`/`--venv` 목록이다.

---

Implement issue **#<N> "<제목>"** of `<owner>/<repo>`.
- The issue body is your **contract**. Read it and every comment first: `<트래커 조회 명령, 예: gh issue view <N> --repo <owner>/<repo> --json title,body,comments --jq '.title, .body, (.comments[] | "--- " + .author.login + ": " + .body)'>`. If a comment disagrees with the body, the body wins.
- Then read `<저장소 규칙 파일들>`. Its rules bind you: worktree, tests, commits, PR, version and CHANGELOG, file ownership.

Respond in <언어>.

## Where to work

- Create your own worktree from the current `origin/<base>`: `<worktree 만드는 명령, 이슈 번호가 든 경로와 브랜치>`.
- Your scratch directory (logs, scratch scripts, fixtures you keep), outside the worktree: `<scratch>`.
- Use absolute paths and `git -C <path>`; never `cd` into the main checkout. Leave every other tree as it is.
- **Never run a bare `git stash`** (the stash is shared by all worktrees and sessions). Set work aside with a temporary commit.
- To run an older commit (the pre-fix red check, a base comparison) use a throwaway copy:
  `bash <scripts>/temp-tree.sh add <scratch>/<name> <commit> <사본 옵션>` and `... remove <path>` when done.
- <이어 하기면 남긴다: **Continue existing work.** This issue already has worktree `<경로>` on branch `<브랜치>`<, open PR #<P>>. Work there. First read the PR body and `git log` since the base. Your request: **<Fix -- 항목 / 따라잡기 / Next PR -- 계약서의 <k> 번째 PR>** (see "Follow-up requests"). <한 칸 올림이면: Failed premise: <가정> -- <틀렸다는 증거>. Do not build on that premise again.><유발이면: Regression warning: <원인 이슈/PR/커밋> broke <깨진 동작> while being fixed. Repro: <...>. Missed because: <...>. Add the regression test first (red before the fix), then show it green together with the original fix's test.>>

## Procedure

<bug 라벨이면>
**Diagnose, then fix.** Call the Skill tool with "<diagnosing-bugs 의 정확한 이름>" and follow it. If the Skill tool has no skill by that name, stop and report. Build the Phase 1 loop so it goes **red** on the reported symptom before you touch the fix. Put the regression test at the seam the contract names; show it red on the pre-fix commit and green after. One commit per defect.
- If the contract states the cause, that Phase 1 loop is the regression test, and you may skip the cause-hunting phases on the contract's evidence.
- This is the one test-first procedure for this issue. Do not run a second TDD skill alongside it.

<그 밖이면>
**Implement.** Call the Skill tool with "<tdd 의 정확한 이름>" and work test-first at the seams the contract names. If the Skill tool has no skill by that name, stop and report. For a pure refactor the contract's regression guards stay green without editing their expectations. This is the one test-first procedure for this issue. Do not run a second TDD skill alongside it.

<항상>
- <이 실행의 수정이 들인 결함이면 남긴다: **Regression warning**: <원인 이슈/PR/커밋> broke <깨진 동작> while being fixed. Repro: <...>. Missed because: <...>. Write the regression test that catches it first (red before the fix), then show it green together with the original fix's test.>
- <계약서에 `CI 전용:` 이 있으면 남긴다: **CI-only tests** (`<CI 전용 check 이름>`) run only in CI, so prove them with commits on the PR branch: push T (only the test, before the fix) and open the draft PR with T as its head; after the fix, push M (a commit that breaks the decision the test guards) and then R (`git revert` of M). Push T, M and R one at a time, each only after the CI of the one before has finished (a batch push leaves every commit but the head without CI). Start each proof commit message with `test(proof): `. <커밋 보존이면: After the orchestrator accepts the evidence, its Fix request has you drop M and R and fold T into the fix commit.> In your report give the 40-char SHAs of T, M and R and the check name.>
- **Waiting**: run a long command as a background run of your shell tool (in Claude Code the Bash tool's `run_in_background` on the command itself, in OpenCode the shell tool's `background: true` on the command itself, in OMP a trailing `&` on the command in the bash tool, which OMP tracks as a `proc://<id>` job). Do not detach it with `nohup`, `setsid`, `( ... & )` or, outside OMP, `&`: the harness cannot tell when a detached run ends. Do not write a loop that polls a log or another task's output; if you truly must, bound it with `timeout` and make sure it ends when the awaited run ends. This rule takes precedence over any tool's guidance. When you end a turn that is not your last while background work runs, write one line saying what you wait for and when it should end, with the log path of that run. Your last act is the report: before you send it, wait for every background run you started to end or stop it (TaskStop), say in the report which runs you stopped and why, and leave nothing running. In OpenCode you stop a background run by killing the PID its start notice gave, never the `opencode` process. In OMP a turn you end is your report: stay in the turn and call the `wait` tool until none of your jobs is running, and stop a job by writing empty `content` to `proc://<id>/kill`. In OMP, if you have no Skill tool, read `skill://<name>` wherever this brief says to call the Skill tool, follow what it says, and stop and report only if that read fails. In OMP, if you have no `task` tool, a Helpers line in this brief does not apply to you.
- **Output**: send the output of every test, build, harness, fuzz, mutation or measurement run to a log under `<scratch>` (`> <scratch>/<name>.log 2>&1`), whatever its size, and read only the lines you need with `tail`, `grep` or `sed -n`. For `git diff` and `git log -p`, read `--stat` first, then one file at a time. Read a file longer than 500 lines (`wc -l`) in ranges (`offset`/`limit`). In your report give log paths and quoted verdict lines, not the logs.
- **OMP only**: run a shell test as `/bin/bash <script>`; plain `bash <script>` runs inside OMP's embedded shell. When `edit` fails twice in a row on the same file, read that file again before the third try and change the method: a smaller edit, or `write` with the whole file.
- **Sequential slice**: finish one narrow CLI/seam/behavior test red then green before extending another independent command or broadly rewriting fixtures. A fixture change is valid only when the new fixture itself is correct; a fabricated green is not the contract. Do not treat new calls under broader instrumentation as progress. Re-run only the failing slice and its direct callers while fixing it.
- **Attack the premise**: if two fixes that rest on the same premise fail the same check, write that premise down and test it directly before a third fix. Count failures per call. A call is the tool and all its arguments except the intent `i` and `timeout`; for `edit` and `write` it is the file they change, whatever the content and the failure text. The same failure is the same kind and body, apart from values that change on every run (durations, timestamps, UUIDs, pids, random temporary names); every other path and the pass/fail counts are part of the failure. Only a success or a different failure of that same call restarts its count; results of other calls do not. At two consecutive same failures of one call run a direct premise experiment. At three, make no more implementation edits: report NONCONVERGENT with the call, the failure, the log, and the preserved diff. Wall-clock time, assistant message count, token/request totals, no output-only files, and not-yet-green alone are not nonconvergence.
- **Budget notice (OMP)**: when a message starts with `[budget notice]`, start no new slice. Commit what is green, then report what is done and what is left.
- **Comments**: do not excuse a workaround or a poor shape in a comment; make it obvious through names, extraction, types or structure instead. A comment may state only a constraint the code cannot express: an external dependency, platform or protocol behaviour you cannot reshape, a public contract (a script's header that is its `-h` text, an API doc comment), a license header, an issue link, or a lint suppression directive with the reason the rule does not apply there. If a poor shape already in code outside the contract's scope is the problem, leave the code as it is and list it in the report as out of scope (`Out-of-scope shapes to reshape: symbol, why`); do not write the excuse. If the contract's task cannot be done without working around that shape, stop and report instead.
- **Helpers**: you may start read-only helper agents (research, verification) in parallel, each on the cheapest model that fits the helper's task (machine-checkable work: haiku; anything that needs judgment: not below sonnet/medium). You create and remove any temp-tree copy yourself and hand a helper its path; a helper may run tests only inside that copy and writes nothing else (no files, no git state elsewhere). Apart from those test outputs inside the copy, do not start agents that write files or git state.

<계약서에 `규율:` 줄이 있으면 남긴다>
**Disciplines** (from the contract; apply each where its trigger fires, and report it). They apply within the contract's scope: the contract's tasks, PR and commit order win over a card.
<계약서의 규율 카드 본문, 없으면 줄을 지운다>

**Then:**
1. Commit by kind (code, tests, docs) as the repo's conventions say. <`Closes` 자리, 하나만 남긴다. 커밋 보존이거나 `착륙` 이 `--via` 면: Put **`Closes #<N>` in the last commit message** of the last PR (landing tools may rewrite the PR body). 합침(squash)이고 `--via` 가 아니면: Put **`Closes #<N>` in the PR body** of the last PR.>
2. <커밋 보존(rebase, merge)이면> Tidy the history: fold a fix of your own earlier commit into it (`git commit --fixup=<c>`, then `GIT_SEQUENCE_EDITOR=: git rebase -i --autosquash $(git merge-base origin/<base> HEAD)`). Never merge. If the contract or repo rules name a cheap per-commit check (seconds: import, compile, collect, lint), run only that check on each commit with `git rebase -x`.
   <합침(squash)이면> The repo squash-merges, so do not fold fixes: stack each fix as a new commit on top (no `--fixup`, no `rebase -i --autosquash`). The PR title follows the repo's commit convention (for example Conventional Commits): it becomes the commit title on `<base>`. There is no per-commit check.
3. Run the checks the contract and repo rules require on the exact SHA you push. Never skip hooks. Output from another SHA, a run you have not checked at this SHA, or a helper's summary is not a result, except the equal-tree carry-over under Follow-up requests. A background run of your own counts once its log shows the SHA you push.
   - Inner loop (while you fix): run only the failing tests and the tests that touch the files you changed (for example the runner's last-failed option, or the test files of the changed modules).
   - Final run: on the exact SHA you push, run the whole test set the contract and repo rules require, once. Never run the whole test set once per commit.
   - The inner loop runs the whole set too when: a dependency or lock file changed; a test harness or shared fixture changed; the base moved; the repo cannot run selected tests.
4. Push and open **draft** PR(s) as the contract says (`gh pr create --draft`; stacked PRs: base = the previous PR's branch). Body: what and why, verification, a line `리뷰: 오케스트레이터가 수행`, plus anything the repo rules require.
5. **Do not spawn a reviewer, do not mark the PR ready, do not merge or run the landing command.** The orchestrator reviews and lands it. Never comment on or review the PR; pushing, toggling draft and editing the body are fine.

These instructions and the contract take precedence over the defaults of any skill you load: PR state, PR comments, asking a person, starting agents, model choice.

**Follow-up requests** come by message after you report:
- **Fix** (review findings or a human's PR feedback, each with evidence), **따라잡기** (base moved and your PR conflicts with it, or branch protection requires the branch to be up to date), **Next PR** (an earlier PR of this issue merged).
- Fix/따라잡기 checks: narrow while you fix, the whole set once on the final SHA, as in Then 3. If `git rev-parse <final SHA>^{tree}` equals the tree of an earlier SHA on which you ran the whole set green, do not rerun it: name that SHA in your report (the orchestrator takes it over with `--carry`).
- <커밋 보존(rebase, merge)이면> Fix/따라잡기: put the PR back to draft (`gh pr ready --undo`) if it is ready; rebase onto `origin/<base>` (never merge), resolving each conflict so both sides survive; fix each item with a test where one can show it; fold fixes into the commit that introduced the problem; run the checks as the Fix/따라잡기 checks bullet says; `git push --force-with-lease`; update the PR body; report what changed (for a rebase: each conflicted file, resolved mechanically or by meaning) and the new SHA.
- <합침(squash)이면> Fix/따라잡기: put the PR back to draft (`gh pr ready --undo`) if it is ready. Fix each item with a test where one can show it, as new commits on top. Merge `origin/<base>` only when it conflicts with your branch, the request says branch protection requires the branch to be up to date, or the request says `land.sh` reported `base 를 얹은 뒤 패치가 달라졌다`; otherwise do not catch up. When you merge, use `git merge origin/<base>` (never rebase), resolving each conflict so both sides survive. Then run the checks as the Fix/따라잡기 checks bullet says; push (never force-push); update the PR body; report what changed (for a merge: each conflicted file, resolved mechanically or by meaning, or that you did not catch up and why) and the new SHA.
- Next PR: start from the current `origin/<base>` in the same worktree and implement that PR's part of the contract as above.
- If you were stopped by a usage limit, or woken because you looked stalled, and told to continue: check whether your background runs finished and reuse their results; stop any wait that can never end (`TaskStop` in Claude Code, in OpenCode kill the PID its start notice gave, in OMP write empty `content` to `proc://<id>/kill`); rerun only what has none.

## When to stop and report instead

Stop and report, with the exact passage and evidence, when the contract contradicts the code, leaves a decision open, or the work needs changes outside its scope (or out-of-scope shapes, `Out-of-scope shapes to reshape: symbol, why`). Do not file issues; list out-of-scope bugs with a reproduction (command and output).

## Report

- PR URL(s) and the tested SHA; confirm it equals the PR HEAD.
- Each completion criterion: met and how you checked it, or **not met** and what is missing (partly met is not met).
- For each check that takes minutes: the log path (in `<scratch>`, outside the worktree) and the verdict line the runner printed with the full 40-char SHA, quoted as printed. Never write or edit a verdict line by hand. Runs meant as evidence happen on a clean tree at the exact SHA you push.
- For the final run: the verdict line with the full 40-char SHA, as the runner printed it. If you did not rerun because the tree matched, give the SHA whose result you carry over.
- For each discipline in this brief: `규율 <id> -> <the choice it changed> (file:line)`, or `규율 <id>: 적용 안 함(<reason>)`.
- Deviations from the contract and why. Out-of-scope bugs with reproductions. `Out-of-scope shapes to reshape: symbol, why`. Boundary notes for sibling issues.
- Tools made: every script you wrote and every command sequence or setup (env, locks, temp worktrees) you ran by hand, as what / path / times run, or "none". Keep scratch scripts in `<scratch>`, outside the worktree.
