# 착륙 상세 -- 착륙, 병합 값, 착륙 기록, land.sh 인자

SKILL.md 0단계에서 착륙, 병합 값을 정할 때와 8단계에서 착륙 기록을 쓰고 `land.sh` 를 부를 때 읽는다.

## 착륙, 병합 값

SKILL.md 0단계의 값이다.

- **착륙**: 규칙이 정한 착륙 명령이 하나로 묶여 있으면 그것(`land.sh --via '<명령>'`), 검사와 병합 전 단계로 나뉘어 있으면
  저장소 명령(`--check '<검사 명령>'`, `--pre-merge '<병합 전 명령>'`, push 에만 줄 env 가 있으면 `--push-env K=V`)으로 준다.
  저장소 명령이 있으면 `land.sh` 가 base 를 얹은 착륙 tip 을 만들고(아래 **병합** 이 커밋 보존이면 base 위로 rebase 하고,
  squash 면 base 를 merge 로 합친다) base 가 움직이면 다시 한다. 둘 다 없으면 gh 병합(아래 **병합**
  방식. `Base branch was modified` 로 지면 `LAND_ROUNDS` 번까지 같은 HEAD 로 다시 한다). 착륙 명령이 PR 본문을 고쳐 쓰는지, draft 를 거부하는지, 커밋 메시지에서 `Closes` 를 모으는지 읽어 둔다.
- **병합**: `rebase`, `squash`, `merge` 가운데 하나. 출처 우선순위는 실행 인자 > 저장소 규칙(`CLAUDE.md`/`AGENTS.md`) >
  사용자 상시 선호(전역 `CLAUDE.md`, 메모리) > GitHub 설정(허용된 것 가운데 rebase > squash > merge)이다. 설정은
  `gh repo view <o>/<r> --json rebaseMergeAllowed,squashMergeAllowed,mergeCommitAllowed` 로 읽는다. 정한 방식을 설정이
  허용하지 않으면 쓰기 전에 `AskUserQuestion` 으로 묻는다(조용히 바꾸지 않는다). `--via` 면 방식은 규칙이 정하고, 없으면
  rebase 로 본다. 방식은 둘로 가른다. **커밋 보존**(rebase, merge)은 커밋을 정리해 다시 쓰고 rebase 로 따라잡는다(지금까지의
  동작). **합침**(squash)은 커밋을 위에 쌓고, base 와 충돌하거나 보호 규칙이 최신을 요구하거나 `land.sh` 가 패치가 달라졌다고
  알릴 때만 `git merge origin/<base>` 로 따라잡고 force-push 하지 않는다. 이 값 하나를 구현 지시문(6단계), 리뷰 지시문과
  재리뷰(7단계), `pr-check.sh --closes-body` (7단계 1항), `land.sh --method`(8단계)가 읽는다.

## 착륙 기록

SKILL.md 8단계 1항의 착륙 기록 파일에 싣는다.

시험마다 증거 종류(7단계 3항의 a/b/c/d)와 근거 -- (a) 명령과 결과, (b) 로그 경로와
**판정 줄 원문 인용**, 실행기에서 SHA 를 계산하는 `file:line`, (c) 이어 받은 SHA 와 `EVIDENCE OK` 줄(diff --stat),
(d) `EVIDENCE OK ci` 줄과 증명 커밋의 `ci-red`, `revert-pair` 의 `EVIDENCE OK` 줄(`--ci-red <R>:<check>` 는 `EVIDENCE FAIL` 줄).
그리고 재현한 주장, 계기가 있었으면 계기(이슈 안 / 이슈 사이)와 올린 등급, 리뷰 요지(받은 것, 기각한 것과 사유), `minor` 후속 메모, 계약과 다른 점, 리뷰하지 못한 범위, `references/inspection.md` 의 판단 절에서 고른 처리가 있었으면 `판단:` 한 줄. PR 본문이 착륙 명령에 고쳐 써져도 이슈에 남는다.
계약서에 `규율:` 줄이 있었으면 규율 한 줄(어느 카드가 어떤 선택을 바꿨나)도 싣는다.

## land.sh 인자

SKILL.md 8단계 2항의 명령을 채울 때 따른다.

`--via` 와 저장소 명령(`--check`, `--pre-merge`, `--push-env`)은 함께 주지 않는다. 0단계 `착륙` 에 적은 쪽을 준다.
`--method` 는 언제나 0단계 `병합` 값을 준다(`land.sh` 의 기본인 설정 순서에 맡기지 않는다). `--via` 면 빼고 착륙 명령이 넣는다.
`<검수한 PR HEAD>` 는 7단계를 마지막으로 1항부터 돌았을 때 확인한 PR HEAD 다(리뷰가 없었던 가벼움 PR, 예외로 끝낸 Fix
포함). 진행 목록의 `검수한 SHA` 다.
`--keep` 은 계약서에 다음 PR 이 남았을 때다. 권한 설정이 이 명령을 막으면 사람에게 허용 규칙(예:
`Bash(bash *agent-dispatch/scripts/land.sh*)`)을 더해 달라고 하고 기다린다.

`land.sh` 의 stderr 에 `남긴다` 나 `떠 두었다` 가 든 `land: #P ...` 줄이 있으면 뒷정리가 남긴 브랜치, worktree 나 떠 둔 변경이다. 그 줄을 보고에 그대로 싣고 손으로 지우지 않는다. `--cleanup 으로 다시 부른다` 고 적힌 줄이면 그 명령으로 한 번 더 부른다.
