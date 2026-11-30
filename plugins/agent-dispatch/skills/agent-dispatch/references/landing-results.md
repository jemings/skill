# 착륙 결과 -- BLOCKED, NEEDS_HUMAN

SKILL.md 8단계 3항에서 `land.sh` 의 마지막 줄이 `LANDED` 가 아닐 때 읽는다. 그 줄에 맞는 행대로 한다.

| 결과 | 처리 |
|---|---|
| `BLOCKED ... PR HEAD 가 검수한 SHA 와 다르다` | 검수 뒤 누가 push 했다. 7단계 1항부터 새 HEAD 로. 단 그 HEAD 가 앞 `land.sh` 실행의 stderr 에 `land: 올린 tip <그 HEAD 40자>` 로 나온 것이면(복원 실패, kill 로 죽은 실행) 그 실행의 `--push-env` 를 함께 주어 `env K=V... git push --force-with-lease=refs/heads/<branch>:<그 HEAD> <remote> <검수한 SHA>:refs/heads/<branch>` 로 되돌리고 같은 `--sha` 로 다시 부른다 |
| `BLOCKED ... PR 이 열려 있지 않다(MERGED)` | 병합 뒤 정리 전에 끝났다. `land.sh --cleanup --repo <o>/<r> --pr <P> --issue <N>` 으로 뒷정리하고 `LANDED` 처리를 한다. `(CLOSED)` 면 누가 닫았으니 사람에게 넘긴다 |
| `BLOCKED ... 저장소가 <방식> 병합을 허용하지 않는다` | `--method` 로 준 방식을 저장소 설정이 막았다. 기록, 대상 변경, push, ready 전에 멈췄으니 PR 은 draft 그대로다. 0단계 `병합` 방식을 고치거나(규칙과 설정을 다시 읽는다) `AskUserQuestion` 으로 사람에게 묻고, 정한 방식으로 다시 부른다 |
| `BLOCKED ... base 와 충돌한다 -- 따라잡기가 필요하다` | 따라잡기 요청(단계 `따라잡기`). 충돌 파일은 stderr 에 있다. 돌아오면 7단계 |
| `BLOCKED ... base 를 합치지 못했다: <오류>` | 고리 모드(커밋 보존, squash 모두)에서 충돌 파일 없이 base 를 얹는 rebase 나 merge 가 졌다(PR 탓이 아니다). 오류 줄과 stderr 를 읽고 저장소 설정, 훅, 디스크처럼 환경 탓이면 고쳐 같은 명령으로 다시 부르고, 네가 풀 수 없으면 사람에게 넘긴다 |
| `BLOCKED ... base 를 얹은 뒤 패치가 달라졌다` | 따라잡기 요청(단계 `따라잡기`). 0단계 `병합` 이 squash 면 요청에 이 판정 줄을 적는다(구현자는 그때 `git merge origin/<base>` 로 따라잡는다). 돌아오면 7단계(재리뷰가 기본) |
| `BLOCKED ... 검사 실패: <cmd>` | stderr 의 출력을 읽고 Fix(단계 `수정`). PR 은 draft 로 남아 있다 |
| `BLOCKED ... 병합 전 명령이 실패했다: <cmd>` | stderr 의 출력을 읽는다. 저장소 쪽 일시 오류면 한 번 더, PR 탓이면 Fix(단계 `수정`) |
| `BLOCKED ... base 가 움직여 <N>번 다시 했다` | 저장소 명령으로 넣을 때도, gh 로 넣을 때도 나온다. 한 번 더 부른다. 또 그러면 사람에게 넘긴다 |
| `BLOCKED ... PR HEAD 가 병합 직전에 바뀌었다` | 검수 뒤 HEAD 가 바뀌었다(사람 승인이 아니다). 7단계 1항부터 새 HEAD 로 검수한다. 저장소 명령으로 넣었는데 stderr 에 `되돌리지 못했다` 가 있으면, 남이 올린 HEAD 를 덮지 않은 것이다 |
| `BLOCKED ... PR 브랜치에 push 하지 못했다` | PR HEAD 를 본다. 검수한 SHA 도, stderr 의 `land: 올린 tip` 도 아니면 lease 가 막은 것(검수 뒤 남이 push 했다)이니 `검수한 SHA 와 다르다` 와 같이 한다. 그대로면 원격 오류이니 한 번 더 부르고, 또 그러면 stderr 를 읽고 처리한다 |
| `BLOCKED ... PR HEAD 가 올린 tip <sha> 이 되지 않았다` | GitHub 반영이 늦었거나 남이 push 했다. 한 번 더 부르고, `검수한 SHA 와 다르다` 가 나오면 그 행대로 한다 |
| `BLOCKED ... PR 을 읽지 못했다`, `검증 기록을 #<N> 에 남기지 못했다`, `대상 브랜치를 <b> 로 바꾸지 못했다`, `base <b> 를 받지 못했다`, `임시 worktree 를 만들지 못했다`, `임시 디렉터리를 만들지 못했다`, `mergeable 이 끝내 UNKNOWN 이다`, `ready 로 바꾸지 못했다`, `저장소의 병합 방식을 읽지 못했다`, `gh pr merge 실패: <오류>` | 일시 오류이거나 GitHub 반영이 늦을 수 있다. PR 브랜치는 검수한 SHA 다(저장소 명령으로 넣었으면 `land.sh` 가 올린 tip 을 되돌렸다. 되돌리지 못했으면 stderr 에 그렇게 나오고 다음 실행이 `검수한 SHA 와 다르다` 로 멈춘다). 같은 명령으로 한 번 더 부르고, 또 그러면 stderr 와 오류 줄을 읽는다: PR 탓이면 Fix(단계 `수정`)나 따라잡기, 네트워크, 디스크, 권한, 저장소 설정처럼 네가 풀 수 없으면 사람에게 넘긴다 |
| `BLOCKED ... gh pr merge 뒤에도 <state> 다`, `착륙 명령은 끝났는데 PR 이 <state> 다` | 병합 호출(착륙 명령)은 끝났는데 아직 MERGED 가 아니다(병합 큐, 반영 지연). `land.sh` 를 같은 `--sha` 로 다시 부르거나 PR 브랜치를 되돌리지 않는다(저장소 명령으로 넣어 push 했으면, 곧 stderr 에 `land: 올린 tip` 줄이 있으면 PR HEAD 는 그 tip 이고, 그 줄이 없으면 검수한 SHA 그대로다). 착륙 명령이면 그 출력을 읽는다. `NEEDS_HUMAN` 처럼 9단계로 지켜보고, MERGED 가 되면 `land.sh --cleanup --repo <o>/<r> --pr <P> --issue <N>`, 닫히거나 큐에서 빠지면 사람에게 넘긴다 |
| `BLOCKED ... --via 를 돌릴 <branch> 의 worktree 가 없다` | PR 브랜치를 체크아웃한 worktree 가 없다. `git worktree add <경로> <branch>` 로 만들고 같은 명령으로 다시 부른다 |
| `BLOCKED ... 병합되지 않았다(<state>) -- 정리하지 않는다` | `--cleanup` 을 병합 전에 불렀다. 9단계 지켜보기를 이어 가 MERGED 가 된 뒤 다시 부른다 |
| `BLOCKED ... 착륙 명령이 실패했다` | 그 출력을 읽는다. 저장소 검사 실패면 Fix, 충돌이면 따라잡기, base 가 움직여 다시 하면 되는 것이면 한 번 더 |
| `NEEDS_HUMAN #P ...` | 보호 규칙이 사람의 승인을 요구한다. 단계 `사람 병합 대기`, 9단계로 지켜본다. 저장소 명령으로 넣어 push 했으면(stderr 에 `land: 올린 tip` 줄이 있으면) PR HEAD 는 검수한 SHA 가 아니라 그 tip(사람이 넣을 착륙 tip 과 병합 전 커밋)으로 남는다. 그때는 옛 `--sha` 로 `land.sh` 를 다시 부르지 않는다(`검수한 SHA 와 다르다` 로 멈추고, 그 행의 손 복원이 사람이 넣을 판을 지운다). 그 줄이 없으면(base 가 이미 조상이고 병합 전 커밋이 없었으면) 올린 것이 없어 PR HEAD 는 검수한 SHA 그대로다. 사람이 넣으면 `land.sh --cleanup --repo <o>/<r> --pr <P> --issue <N>` 으로 뒷정리한다 |
