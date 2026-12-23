---
name: agent-dispatch
license: Apache-2.0
description: >-
  여러 이슈로 쪼개진 큰 작업의 지도 이슈(umbrella, map, sub-issue 트리)나 조건(라벨,
  작성자 등)으로 준 이슈 집합에서 착수 가능한 needs-triage 이슈를 grilling 해
  ready-for-agent 계약서로 만들고, 서브에이전트 구현, 적대적 리뷰, 병합까지 frontier 를
  범위 끝까지 돌린다.
  사용자가 "#N 에서 착수 가능한 이슈 전부 grilling 해서 ready-for-agent 로", "지도
  이슈의 frontier 를 돌려", "착수 가능한 이슈 다 진행해", "지도 끝까지 진행해",
  "<조건> 인 이슈 전부 진행해" 를 암시하면 트리거.
---

# agent-dispatch -- 범위가 끝날 때까지 grilling, 계약, 구현, 검수, 착륙

너는 **오케스트레이터**다. **실행 범위**(지도 이슈의 sub-issue, 또는 조건 하나에 맞는 이슈 집합) 가운데 지금 착수할 수
있는 이슈 묶음(**frontier**)을 끝까지 가져간다.

1. frontier 를 고른다.
2. 이슈마다 서브에이전트가 스스로 grilling 해 설계 트리를 가져온다.
3. 근거가 답하는 것은 네가 정하고, 사람의 판단이 필요한 것만 한 라운드로 묻는다.
4. 이슈를 계약서로 다시 쓰고 `ready-for-agent` 로 옮긴다.
5. 구현 서브에이전트가 TDD 로 구현해 draft PR 을 넘긴다.
6. 적대적 리뷰어를 띄우고 그동안 기계 검사를 직접 한다.
7. **깨끗하면 네가 바로 넣는다**(`land.sh`). 사람의 병합을 기다리지 않는다.
8. 넣을 때마다 1로 돌아간다. 고를 것도, 진행 중인 것도 없으면 마지막 보고를 하고 멈춘다.

필요한 스킬(mattpocock-skills): `grilling`, `domain-modeling`, `tdd`, `diagnosing-bugs`. 목록에 플러그인 접두어가
붙어 있으면 그 이름(`mattpocock-skills:tdd`)으로 부른다. 서브에이전트가 직접 부른다.

Claude Code 밖의 하네스(스크립트 경로에 `CLAUDE_SKILL_DIR` 변수가 그대로 보이면)는 그 변수를 "Base directory for this skill" 줄(OMP 는
`[Skill directory: <경로>]` 줄)의 경로로 바꾸고 `references/harnesses.md` 대로 읽는다.

**스크립트**(`${CLAUDE_SKILL_DIR}/scripts/`). 확정적인 일은 손으로 하지 말고 이것으로 한다. 각 스크립트의 `-h` 가
인자와 출력의 정본이다.

| 스크립트 | 하는 일 | 단계 |
|---|---|---|
| `frontier.sh` | 범위 질의 + 담당 필터. 이슈마다 READY/BLOCKED/OTHERS. 막힘은 blocked_by 링크와 본문 맨 앞의 선행 줄 둘 다(본문이면 5열에 사유) | 1, 9 |
| `preflight.sh` | 준비 | 0 |
| `in-flight.sh` | 다른 세션이 쥐었는지 판정(BUSY/MAYBE/HELD/FREE), claim/release, `--where`, `--peers`, `--agent`(서브에이전트 판정 WORKING/STALLED/NONCONVERGENT/UNKNOWN, `--wait` 로 감시) | 0, 1, 5, 6, 7 |
| `pr-check.sh` | PR 모양: 열림, draft(`--draft`), 대상, HEAD 일치, 깨끗한 트리, 충돌, `Closes #N`, 금지, 필수 trailer, 금지 경로. 증거 판정: 판정 줄(`--verdict`), 이어 받기(`--carry`/`--may-touch`), CI(HEAD), 이력 -> EVIDENCE OK/FAIL, RERUN, WAIT | 7 |
| `temp-tree.sh` | 던져 둘 사본(detached worktree) 만들기와 지우기, `relocate`(정체한 agent 의 worktree 옮기기). 의존성 symlink, 사본 venv(uv), 복사, 표식 파일 | 7, 리뷰어, 구현자 |
| `mutate.sh` | 변이 하나를 걸고 시험을 돌린 뒤 되돌린다. KILLED/SURVIVED | 7, 리뷰어 |
| `land.sh` | 기록을 이슈에 남기고, ready, 대상 변경, 병합(저장소 착륙 명령 또는 gh), 스택 앞 층 닫기, 뒷정리. 저장소 명령(검사, 병합 전)이 있으면 착륙 tip(커밋 보존은 rebase 와 커밋 패치 판정, squash 는 base 를 merge 로 합치고 고유 diff 판정), 검사, 병합 전 커밋, base 이동 시 재시도 | 8 |
| `wait-prs.sh` | 사람이 넣어야 하는 PR, 남의 PR 을 지켜본다 | 9 |

## 실행 전반의 원칙

- **한 번에 이슈 하나**(기본): 한 이슈를 착륙까지 가져간 뒤 다음 이슈의 구현을 보낸다. 사람이 병렬을 허락하면 계약서가 바꾸는 파일이 겹치지
  않는 이슈만 함께 보낸다. grilling(읽기만 한다)은 frontier 전체를 함께 보내도 된다.
- **놀지 않는다**: 서브에이전트를 기다리는 동안 그 결과에 기대지 않는 일(다음 이슈의 계약, 이슈 등록, 정리)을 한다.
  "결과가 오면 알리겠다"로 턴을 끝내는 것은 남은 일이 정말 전부 그 결과에 걸려 있을 때뿐이고, 무엇이 걸렸는지 한 줄로
  밝힌다.
- **서브에이전트의 알림과 감시**: "자기 백그라운드 일을 기다린다"(백그라운드 대기)는 알림도, 살아 있는 프로세스도 일하는
  증거가 아니다(참이 될 수 없는 폴링 루프일 수 있다). 판정은 흔적(그 agent 의 기록, 기록에 나온 task 출력, worktree 와
  scratch 아래 파일)으로 한다.
  - **감시를 건다**: 서브에이전트를 띄우거나 이어 하기를 보내면 알림을 기다리지 않고 바로 아래를 `run_in_background` 로 걸고
    진행 목록 그 줄에 `감시 <task id>, 확인 <걸기 직전 epoch>` 을 적는다. 이어 하기면 `references/waking.md` 의 "이어 하기의 감시"
    대로 `--after` 를 붙인다. 감시는 agent 마다 하나다.
    `--path` 에는 그 agent 가 쓰는 곳만 준다: 구현자는 그 이슈의 worktree 와 scratch, grilling, 리뷰어, 재실행 서브에이전트는
    자기 scratch 만 준다. 같은 때 도는 agent 는 scratch 를 나눈다(`<N>`, `<N>-rv`, `<N>-run`).
    ```sh
    bash "${CLAUDE_SKILL_DIR}/scripts/in-flight.sh" --agent <id> --path <그 agent 가 쓰는 곳>... --wait --check-min 60
    ```
    알림을 받으면 `references/waking.md` 의 "한 번 판정" 을 해 그 판정 줄을 보고의 근거로 쓴다(알림만 보고
    "기다리는 중"이라고 쓰지 않는다. `STALLED` 면 곧바로 같은 파일의 "깨운다"로 간다).
    감시가 끝나면 `references/waking.md` 의 "감시가 끝났다" 대로 한다.
    서브에이전트의 리포트가 오면 그 agent 의 감시 task 를 `TaskStop` 하고 `감시 없음` 으로 적는다. 멈춘 task 의 알림은 무시한다.
  - **1시간 확인**: 1시간 이상 보고가 없거나, 판정이 `NONCONVERGENT` 거나, `(진전 없음)` 인 agent 의 답이 오면
    `references/waking.md` 의 "1시간 확인" 대로 확인하고, 판단과 근거를 보고에 적는다. 멈출지는 네가 정한다.
  - **리포트 뒤의 알림**: 리포트를 받은 agent 의 알림이 오면 [`references/waking.md`](references/waking.md) 의 "리포트 뒤의 알림" 대로 한다.
  - **사용 한도, API 오류**: 판정의 근거 줄에 `API 오류` 가 있거나 사용 한도나 API 오류로 멈추면 [`references/waking.md`](references/waking.md) 의 "사용 한도, API 오류"
    대로 한다. 너도 시험, diff, 서브에이전트 로그는 파일로 받아 판정 줄과 요약만 읽는다(7단계 3항 (a) 와 같다).
    네 파일(지시문, 판정 로그, 네가 돌린 시험 로그, 착륙 기록, `temp-tree.sh` 사본)은 `<세션 scratchpad>/orch/` 에 두고, 어느 agent 의
    worktree 나 scratch 에도 두지 않는다(감시가 네 파일을 그 agent 의 흔적으로 센다).
  - 사람이 쉬게 하라면 `references/waking.md` 의 "쉬게 하라면" 대로 한다.
- **PR 에는 쓰지 않는다**: 너와 서브에이전트는 PR 에 댓글, 리뷰, 답글을 달지 않고 thread 를 resolve 하지 않는다.
  push, draft 전환, 본문 수정, `land.sh` 의 스택 닫기 댓글은 된다. 검증 기록과 결정은 이슈에 남긴다.
- **확정적인 일은 스크립트로**: 같은 손 절차를 두 번째 하려 하면 이 스킬의 스크립트에 있는지 먼저 보고, 없으면 `references/run-issues.md` 의
  "저장소 도구를 공용화한다"를 따른다.
- **lifecycle 은 이 스킬이 가진다**: 다른 오케스트레이션 모드, 스킬, 모델 규칙이 같은 세션에 있으면 `references/disciplines.md` 의
  "lifecycle" 대로 한다.
- **규율 카드**: 일하는 방법(가장 작은 변경, 자료 모양 먼저, 경계 검사, 근본 원인, 검사로 끝나는 단위, 수치 검증)은
  [`references/disciplines.md`](references/disciplines.md) 의 카드 여섯 장이다. 2, 5, 6, 7단계가 쓴다.

## 서브에이전트의 크기 -- model/effort

띄울 때마다 일의 난이도를 매겨 `model`/`effort` 를 넣는다. 기준은 **완료 기준을 한 번에 채우는 가장 낮은 등급**이다.
신호: 범위(파일, 모듈, PR 수), 불확실성(열린 결정, 원인 모를 결함, 동시성, 프로세스 경계), 위험(공개 계약, 저장
데이터, 맞물린 이슈).

| 등급 | 이런 일 | grilling | 적대적 리뷰 | 구현 |
|---|---|---|---|---|
| 가벼움 | 판단할 거리가 거의 없다: 의존성 한 줄, 문구, 이름 바꾸기 | `sonnet`/`medium` | 없음(기계 검사만) | `haiku`/`max` |
| 보통 | 한 모듈 안의 정해진 변경, 원인이 밝혀진 결함, 시험 더하기, 의미를 살려야 하는 충돌 해소 | `sonnet`/`high` | `sonnet`/`high` | `sonnet`/`medium` |
| 무거움 | 여러 모듈의 구조 변경, 여러 PR, 원인 모를 결함, 동시성, 상태, 프로세스 경계, 맞물린 계약 | `opus`/`xhigh` | `opus`/`high` | `opus`/`high` |
| 아주 무거움 | 무거움에 더해 되돌리기 어렵거나(저장 데이터, 공개 계약) 근거끼리 어긋난다 | `opus`/`max` | `opus`/`xhigh` | `opus`/`xhigh` |

- **가벼움 구현은 `haiku`/`max` 다.** 지시문에 바꿀 자리와 완료 기준을 빠짐없이 적고 "계약서에 없는 판단이 필요하면
  멈추고 보고하라"를 넣는다. 멈추면 한 칸 올려(보통) 다시 보낸다.
- 가벼움 구현 밖에서 판단이 드는 일의 하한은 `sonnet`/`medium` 이다. 이 스킬이나 서브에이전트 크기를 직접 가리키는 사용자, 저장소 규칙이
  정하면 그것을 따른다(pstack 모델 rules 파일은 들지 않는다).
- **한 칸 올려 다시 보낸다**: 난이도로 멈췄다, 리포트에 틀린 주장이 여럿이다, 완료 기준을 못 채웠다, 검수에서
  되돌려도 같은 지적이 풀리지 않는다고 판단했다. `SendMessage` 로는 등급을 바꿀 수 없으니 새로 띄우고 이어 하기 줄(6단계)을 채운다. 그 줄의
  `Failed premise` 칸에(grilling 이면 grill-brief 의 한 칸 올린 grilling 줄에) **실패한 전제**(앞 시도가 기댄 가정과 그것이 틀렸다는
  증거)를 적는다. 같은 전제로 다시 시작하지 않게.
  - 상태 블록의 `모델` 줄에서 다음 등급의 모델이 지금과 같으면, 이 스킬 어디서든 올리는 대신 `references/harnesses.md` 의
    "모델이 같을 때" 대로 계약을 더 좁은 조각으로 나눠 새 agent 에 보낸다.
  - Fix 결과에 그 Fix 를 보내던 때의 PR HEAD 에 없던 `blocker`/`major` 가 나오거나, 이 실행에서 넣은 결함 수정이 새 결함을 들였다고
    밝혀지면 [`references/regression.md`](references/regression.md) 대로 한다.
- **사람에게 넘긴다**: 올려 보낸 뒤에도 같은 이유로 막혔거나 이미 가장 높은 등급이다. `ready-for-human` 으로 옮기고
  해 본 것과 막힌 곳을 이슈 댓글로 남기고 `--release` 한다. 열린 draft PR 은 그대로 두고 보고에 적는다.
  회귀 계기와 검수에서 풀리지 않는 지적은 `references/inspection.md` 의 판단 절이 사람에게 넘기기를 골랐을 때만 넘긴다.

## 0. 준비

먼저 실행 위치를 본다. 접두어 없는 `/agent-dispatch` 는 낡은 사본일 수 있다.

```sh
bash "${CLAUDE_SKILL_DIR}/scripts/in-flight.sh" --where
```

마지막 줄 `VERDICT` 가 `PLUGIN` 이면 진행, `SAME`/`NONE` 이면 사본으로 돈다고 한 줄 알리고 진행한다. `STALE`,
`UNKNOWN`, 실패면 `AskUserQuestion` 으로 묻는다(멈춘다(권고) / 플러그인 이름으로 다시 부른다 / 사본으로 진행). 답이
오기 전에는 쓰기를 하지 않는다(이슈, PR, claim, worktree, 서브에이전트).

저장소 규칙(`CLAUDE.md`/`AGENTS.md`), 이슈 트래커와 triage 라벨 문서, 용어집, ADR, 사용자의 상시 선호(메모리)를 읽고
이 실행의 값을 정해 상태 블록에 적는다.

- **라벨**: `needs-triage`/`ready-for-agent`/`ready-for-human` 의 실제 문자열. `references/setup.md` 의
  "라벨과 범위 질의 준비" 대로 확인하고, 없는 라벨은 쓰기 전에 묻는다.
- **범위**: `지도 #<M>`, 또는 조건 하나(상태 라벨은 넣지 않는다 -- 1단계 규칙이 상태를 가른다).
- **담당**: `gh api user --jq .login`. 범위는 이 사용자의 이슈로 좁힌다. 사람이 조건에 담당을 정하면
  `frontier.sh --anyone` 을 쓰고 조건에 담는다.
- **base**: 규칙이 정한 브랜치, 아니면 기본 브랜치.
- **착륙**, **병합**: [`references/landing.md`](references/landing.md) 의 "착륙, 병합 값" 대로 정한다.
- **모양 규칙**, **사본 준비**: [`references/setup.md`](references/setup.md) 대로 정한다.
- **원칙**: 서브에이전트에게 넘길 상시 선호(기각한 안을 다시 권하지 않는다, 땜질보다 구조 등).
- **판단 위임**: 사람이 묻지 말고 정하라고 판단을 맡겼으면 그 말을 인용하고 날짜를 적는다. 없으면 `없음`.
- **멈춤**: [`references/setup.md`](references/setup.md) 의 "멈춤" 대로 정한다.

## 1. frontier 를 고르고 나눈다

```sh
bash "${CLAUDE_SKILL_DIR}/scripts/frontier.sh" --repo <owner>/<repo> (--map <M> | --query '<조건>') [--me <login>]
```

`READY` 가운데 `needs-triage` 인 것과, `ready-for-agent` 인데 열린 PR 이 없는 것이 이번 frontier 다(`멈춤 계약` 이면 `references/contract.md` 의 "인계" 대로 거른다).
진행 목록에 있는 이슈, 사람이 범위에서 뺀 이슈, 이 실행이 인계한 이슈는 뺀다. `OTHERS` 는 넣지 않는다.

`BLOCKED` 는 보고의 막힘에 적는다. 5열에 `선행 #K(본문)` 이 있으면 그것을 적고, 링크를 자동으로 걸지 않는다.

**누가 쥐었는지 본다**: `bash "${CLAUDE_SKILL_DIR}/scripts/in-flight.sh" --repo <owner>/<repo> <N>...`

| 판정 | 처리 |
|---|---|
| BUSY | 다른 세션이 일한다. 건드리지 않고 보고에 적는다 |
| MAYBE | 근거 줄의 세션에 `SendMessage` 로 묻는다("#N 을 진행 중인가요? 어디까지 했는지 한 줄로"). 답이 올 때까지 빼 둔다 |
| HELD | 남은 worktree, 브랜치에 `origin/<base>` 에 없는 쓸 만한 커밋이 있으면 계약서에 넣고(바로 계약), 없으면 FREE |
| FREE | 갈래를 나눈다 |

근거 줄의 worktree, PR 이 진행 목록에 적힌 것이면 이 실행 자신이니 FREE 로 읽는다.

| 갈래 | 기준 | 처리 |
|---|---|---|
| grilling | 결정이 남았거나 본문이 코드와 어긋났을 수 있다. 계약서도 초안 댓글도 없는 `ready-for-agent` | 2단계 |
| 바로 계약 | 남은 일이 다 정해졌다. 계약서는 없고 초안 댓글이 있는 `ready-for-agent` | 5단계 |
| 바로 구현 | `ready-for-agent` 이고 계약서(`references/contract.md` 의 "계약서의 자리")의 사실 절이 지금 base 와 맞다(SHA 만 고친다) | 6단계 |
| 사람 몫 | 사내망, 실기기, 계정, 사람의 판단이 있어야 끝난다(`판단 위임` 중에는 사람의 판단만으로는 사람 몫이 아니다(환경, 정책, 권한은 남는다), `references/judgment-delegation.md`) | `ready-for-human`, 구현하지 않는다 |

맡는 이슈는 **진행 목록**에 넣고 `in-flight.sh --claim` 한다. 진행 목록은 이 실행이 손대는 이슈마다 단계(`grilling`,
`사람 답`, `사람 답(모아 둠)`, `구현 대기`, `구현`, `검수`, `수정`, `따라잡기`, `다음 PR 대기`, `사람 병합 대기`), agent id, worktree, PR 을
적는다. 닫히거나 사람에게 넘기거나 범위에서 빼면 진행 목록에서 빼고 `--release` 한다.

**기다림에는 깨울 사건이 있어야 한다**: 이슈 X 가 열린 이슈 K 를 기다리면, K 가 진행 목록에 있을 때만 X 의 줄에 "#K 를
기다림"을 적고 남긴다. K 가 진행 목록 밖(사람 몫, 범위 밖, 남의 세션)이면 X 를 빼고 `--release` 하고 보고에
`blocked_by #K`(본문 선행이면 `선행 #K(본문)`)로 적는다. 서브에이전트를 기다릴 때 깨울 사건은
그 agent 의 감시(`in-flight.sh --agent --wait`)다.

어느 계약서에도 들지 않는 결함의 재현(명령과 출력)이 있으면 [`references/run-issues.md`](references/run-issues.md) 의 "실행 중에 낸 이슈를 넣는다" 대로 이슈를 낸다.
같은 손 절차를 두 번째 하려 하면 그 파일의 "저장소 도구를 공용화한다" 대로 한다.

## 2. grilling 서브에이전트를 보낸다

grilling 갈래의 이슈마다 읽기만 하는 서브에이전트를 백그라운드로 띄운다(한 메시지에서 함께 띄워도 된다). 지시문은
[`references/grill-brief.md`](references/grill-brief.md) 를 채운다. 설계 문서, ADR, 형제 이슈를 이름으로 짚을수록 좋다.
grilling 에도 `<세션 scratchpad>/<N>` 를 scratch 로 정해 지시문의 `<scratch>` 로 넘기고 진행 목록 그 줄에 `scratch <경로>` 로 적는다. 감시의 `--path` 는 "서브에이전트의 알림과 감시" 의 `--path` 문장대로 준다. 규율 칸에는 카드의 id 와 **언제** 칸을 넣는다. 두 모양 비교 줄은 무거움 이상일 때만 남긴다. 그동안 바로 계약 갈래의 남은 일을 확인하고, 리포트와 무관한 사람 질문을 먼저 묻는다.

## 3. 리포트를 검증하고 정하거나 묻는다

리포트는 주장이다. **결정이 기대는 주장(프레임워크 동작, 죽은 코드, 줄 번호, 옮겨 간 이름, 깨지는 시험 수)은 grep 이나
실행으로 직접 확인한다.** `[추론]` 표시가 붙은 주장부터 본다. 틀린 주장이 여럿이면 그 이슈만 한 칸 올려 다시 grilling 한다. 묶음 전체를 겹쳐 보아 같은
파일, 같은 계약을 바꾸는 이슈의 순서와 경계, 아무도 맡지 않은 일을 정한다.

열린 질문마다:
- **네가 정한다**: 기록된 결정(설계 문서, ADR, 지도의 결정, 앞선 답)이 답한다 / 코드, 도구의 사실이 강제한다 / 기록된
  원칙(저장소 규칙, 상시 선호, 용어집)을 그대로 적용한 결과다 / 되돌리기 쉽고 사용자에게 보이지 않는 구현 세부다.
- **사람에게 묻는다**: 기록된 결정을 바꾸거나 그와 어긋난다 / 사용자에게 보이는 동작, 범위, 제품 판단이 갈린다 /
  근거가 어느 쪽도 강제하지 않는 trade-off / 환경, 정책, 권한(hook, CI, 배포, 계정) / 예전에 기각된 안이 되살아난다.

정한 것은 근거를 한 줄로 남긴다.

## 4. 한 라운드로 묻는다

물을 것을 이슈와 상관없이 한 번에 모아 `AskUserQuestion` 으로 묻는다. 권고를 첫 선택지로 두고 단점과 근거가 답하지
못하는 이유, 실험(읽기 전용 실행)으로도 못 가르는 이유를 함께 적는다. 질문이 걸린 이슈는 `사람 답` 이고, 나머지는 계속 진행한다. 다음 실행에서도 지킬 답은
메모리에 남긴다.

`판단 위임` 이 `없음` 이 아니면 [`references/judgment-delegation.md`](references/judgment-delegation.md) 대로 한다.

## 5. 이슈를 계약서로 다시 쓴다

본문만 구현 서브에이전트의 **계약서**다(`references/contract.md` 의 "계약서의 자리"). 고치기 직전에 `in-flight.sh` 를 다시 돌려, 다른 세션이 집었으면
본문을 고치지 말고 그 세션에 메시지로 보낸다. 본문에 담는 항목은 [`references/contract.md`](references/contract.md) 의 "본문에 담는 것" 대로 적는다.

라벨을 `ready-for-agent`(사람 몫은 `ready-for-human`)로 옮기고 단계를 `구현 대기` 로 바꾼다. 경계는 기대는 쪽 이슈에
옮기고, 지도 실행이면 지도의 결정 표를 고친다(지도와 무관한 범위 밖 버그는 빼고).

`멈춤 계약` 이거나 본문을 고치지 못했으면 `references/contract.md` 의 "인계" 대로 하고 6단계로 가지 않는다.

## 6. 구현 서브에이전트를 보낸다

대상은 `구현 대기` 이슈다(기본은 하나씩 -- "실행 전반의 원칙"). 보내기 직전에 `in-flight.sh` 를 다시 돌린다. 지시문은
[`references/implement-brief.md`](references/implement-brief.md) 를 채운다: `bug` 라벨이면 `diagnosing-bugs`, 그 밖은
`tdd`. 등급은 계약서를 보고 다시 매긴다(원인이 밝혀지지 않은 결함은 무거움 이상). worktree 와 브랜치 이름에 이슈 번호를
넣는다. 계약서의 `규율:` 줄에 적힌 카드는 그 본문(언제, 규칙)을 지시문의 규율 칸에 그대로 옮긴다(구현자는 카드 파일을
모른다).

**scratch**: 이슈마다 scratch 디렉터리 `<세션 scratchpad>/<N>` 를 정해 지시문의 `<scratch>` 로 넘기고 진행 목록 그 줄에
`scratch <경로>` 로 적는다. 감시의 `--path` 는 "서브에이전트의 알림과 감시" 의
`--path` 문장대로 준다. 이어 하기로 새로 띄울 때도 같은 scratch 를 넘긴다.

**이어 하기**: 이미 PR, worktree 가 있는 이슈는 그 서브에이전트에게 `SendMessage` 로 후속 요청(Fix, 따라잡기, Next PR)을
보낸다. 새로 띄우는 것은 원래 서브에이전트가 없거나 등급을 올려야 할 때뿐이고, 그때 지시문의 이어 하기 줄을 채워 두 번째
worktree, PR 이 생기지 않게 한다.

리포트가 오면: 계약서의 빈틈으로 멈췄으면 3, 4단계로 메워 계약서를 고치고 다시 보낸다. 계약 밖 결함은 1단계대로 낸다.
"만든 도구"는 공용화 판단에 센다.

## 7. 검수한다

단계는 `검수` 다. 확인은 PR HEAD 그대로 한다. 다른 커밋을 돌릴 때는 `temp-tree.sh add` 로 사본을 만들고 끝나면
`remove` 한다. 서브에이전트의 worktree 는 HEAD 와 작업 트리를 그대로 둔다.

1. **모양**:
   ```sh
   bash "${CLAUDE_SKILL_DIR}/scripts/pr-check.sh" --repo <o>/<r> --pr <P> --worktree <wt> --sha <보고한 SHA> \
     --closes <N> [--closes-body] --draft [--base <앞 층 브랜치>] [--forbid-trailer '<ERE>']... [--forbid-path '<ERE>']... \
     [--require-trailer '<ERE>']... [--verdict '<로그>=<글자>']... [--carry <sha> [--may-touch '<ERE>']...]... \
     [--ci [--ci-expect <check>]...] [--ci-red <sha>:<check>]... [--ci-wait] [--no-rewrite <리뷰한 SHA>] [--revert-pair <M>:<R>]...
   ```
   옵션은 [`references/inspection.md`](references/inspection.md) 의 "1항 옵션" 대로 준다.
2. **리뷰어를 띄운다**(`SHAPE OK` 직후, 이 PR 에 아직 리뷰가 없을 때): [`references/review-brief.md`](references/review-brief.md)
   를 채워 백그라운드로. 스택이면 스택 전체를 한 리뷰로 본다. 진행 목록에 `리뷰한 SHA` 와 리뷰어 id 를 적는다.
   리뷰어에게는 `<세션 scratchpad>/<N>-rv` 를 scratch 로 정해 지시문의 `<scratch>` 로 넘기고 진행 목록 그 줄에 `리뷰어 scratch <경로>` 로 적는다. Fix,
   따라잡기 뒤의 재리뷰는 아래 "걸림" 문단대로 한다.
3. **시험을 다시 돌린다**(리뷰어와 나란히): 계약서의 시험마다 PR HEAD 의 증거가 다음 넷 가운데 하나여야 한다. 넷 다
   아니면 다시 돌린다. 리포트의 숫자를 옮겨 적지 않는다.
   - (a) **재실행**: 너나 네가 띄운 서브에이전트가 PR HEAD 에서 다시 돌린 결과.
     구현자의 좁힌 실행은 증거가 아니다.
     오래 걸리는 것을 맡기면 `references/inspection.md` 의 "재실행 맡기기" 대로 한다.
   - (b) **판정 줄**, (c) **이어 받기**: 1항에 `--verdict` 나 `--carry` 를 주면 [`references/inspection.md`](references/inspection.md) 의 "증거 (b), (c)" 대로 한다.
   - (d) **CI 전용**: 계약서에 `CI 전용: <check>` 시험이 있으면 `references/inspection.md` 의 "증거 (d)" 대로 한다.

   기존 시험이나 check 가 실패하면 [`references/inspection.md`](references/inspection.md) 의 "기존 시험, check 의 실패" 대로 한다.
4. **계약 대조**: [`references/inspection.md`](references/inspection.md) 의 "계약 대조, 계약과 다른 점" 대로 한다.
5. **주장을 재현한다**: 결과를 좌우하는 주장 하나 이상을 사본에서 직접 재현한다. "수정 전에는 빨강" -> 수정 전 커밋
   사본에서 그 시험을 돌린다. "이 시험이 이 결정을 지킨다" -> `mutate.sh` 로 그 결정을 깨 KILLED 인지 본다.
   재현과 변이는 그 주장에 닿는 시험만 돌려도 된다.
   CI 전용 시험의 빨강과 변이는 `references/inspection.md` 의 "CI 전용 시험의 증명" 대로 받는다.
6. **리뷰 결과를 판정한다**: 근거가 선 행은 받고 없는 행은 사유와 함께 기각한다. 계약 안의 `blocker`/`major` 는 Fix 에,
   `minor` 는 착륙 기록의 후속 메모로. 계약 밖으로 재현이 있는 것은 1단계대로 이슈를 내고 Fix 에 넣지 않는다. 단 이 PR 의 Fix 가 들인 회귀는 계약 밖 영역이라도 이 PR 의 Fix 에 넣는다(판정은 `references/regression.md`).
7. **계약과 다른 점**: `references/inspection.md` 의 "계약 대조, 계약과 다른 점" 대로 한다.

**깨끗하다**는 다음이 모두 참일 때다: `SHAPE OK` / 계약서의 시험이 PR HEAD 에서 초록(시험마다 3항의 증거 (a)~(d)
가운데 하나, base 에서도 지는 것은 이슈로 냄) / `CI 필수` 가 있으면 1항의 `EVIDENCE OK ci`(base 에서도 지는 check 는 이슈로 냄) /
받아들인 계약 안의 `blocker`/`major` 가 없다 / 완료 기준이 채워졌다(보정한 것은 댓글이 있다) / 계약 대조와 재현이
맞다. 단 `references/inspection.md` 의 판단 절이 **다음 PR 첫 할 일** 로 넘긴 지적은, 착륙 기록에 `판단:` 줄이 있으면 받아들인 `blocker`/`major` 로 치지 않는다. 깨끗하면 8단계로 간다.

**걸림**: 1~7의 걸린 것을 모두 모아 Fix 를 **한 번에** 보낸다(단계 `수정`). 고쳐 오면 1항부터 다시 한다. Fix 결과가 새 결함을 들였다고 판정되면 다음 Fix 는 `references/regression.md` 대로 보낸다. Fix 나 따라잡기
뒤에는 **기본이 재리뷰다**(사용자 결정 2026-11-24).
Fix 나 따라잡기가 돌아오면 [`references/inspection.md`](references/inspection.md) 의 "닫힌 예외와 재리뷰" 대로 재리뷰를 띄우거나 기계 재검사로 끝낸다.

리뷰를 거듭해도 같은 지적이 남거나 새 지적이 이어지면 [`references/inspection.md`](references/inspection.md) 의 "판단" 대로 다음 처리를 고른다.

## 8. 넣는다

1. **착륙 기록**을 `<세션 scratchpad>/orch/` 에 파일로 쓴다: 싣는 것은 [`references/landing.md`](references/landing.md) 의 "착륙 기록" 대로다.
2. 넣는다. 스택이면 마지막 층만 넣는다.
   ```sh
   bash "${CLAUDE_SKILL_DIR}/scripts/land.sh" --repo <o>/<r> --pr <P> --sha <검수한 PR HEAD> --issue <N> \
     --evidence <기록 파일> (--method <0단계 병합> | --via '<착륙 명령>') [--base <base> --close-stack <앞 층 PR,...>] [--keep] \
     [--check '<검사 명령>'] [--pre-merge '<병합 전 명령>'] [--push-env K=V]...
   ```
   인자는 [`references/landing.md`](references/landing.md) 의 "land.sh 인자" 대로 채운다.
3. 마지막 줄로 가른다. `LANDED` 는 아래 표대로, `BLOCKED`/`NEEDS_HUMAN` 은 [`references/landing-results.md`](references/landing-results.md) 에서 그 줄에 맞는 행대로 한다.
   권한 설정이 `land.sh` 를 막으면 `references/landing.md` 의 "land.sh 인자" 대로 한다.

| 결과 | 처리 |
|---|---|
| `LANDED #P <sha> ISSUE #N CLOSED` | 진행 목록에서 빼고 `--release`. 줄에 `범위 밖 버그` 표식이 있었으면 `처리한 착륙` 에 `#<PR>(#<이슈>, 범위 밖 버그)` 로 옮긴다. `유발` 표식이 있었으면 `유발 #<n>` 도 함께 옮긴다. 1단계로(이 병합으로 풀린 이슈가 들어온다) |
| `LANDED ... ISSUE #N OPEN` | 계약서에 다음 PR 이 남았으면 단계 `다음 PR 대기`, Next PR 요청. 남은 PR 이 없으면 완료 기준을 확인해 닫거나 이유를 적는다 |

넣은 뒤 진행 중인 다른 PR(병렬로 돌린 경우)이 같은 파일, 계약에 닿으면 사본에서 새 base 위로 올려 시험을 다시 돌리고,
깨지면 Fix 로 돌려보낸다.

## 9. 보고하고 이어 가거나 끝낸다

이슈를 넣을 때마다, 그리고 사람이 알아야 할 일이 생길 때마다 짧게 보고한다. 싣는 것과 범위 안에서 열려 있는 이슈를 적는
꼴은 [`references/reporting.md`](references/reporting.md) 대로다. 보고 직전에 `frontier.sh` 를 다시 돌려 그 꼴에 들지 않는 이슈가 있으면 1단계 갈래를 나눈다.

서브에이전트가 **일하는 중**이라고 쓰려면 그 직전에 `references/waking.md` 의 "한 번 판정"(`in-flight.sh --agent <id>`)을 해
그 판정 줄(`WORKING ...`)을 근거로 싣는다. 커밋, 로그 mtime, PR, 프로세스는 그
근거가 아니다. `STALLED` 면 보고 전에 `references/waking.md` 의 "깨운다" 대로 깨운다.

**지켜보기**는 사람이 넣어야 하는 PR(`NEEDS_HUMAN`)과, 범위 안의 이슈를 막는 남의 PR 이 있을 때만 건다. 방법과 일마다의
처리는 [`references/watching.md`](references/watching.md) 에 있다.

진행 목록에 `사람 답(모아 둠)` 줄과 그 줄을 기다리는 줄만 남고 고를 frontier 도 지켜볼 PR 도 없으면
[`references/judgment-delegation.md`](references/judgment-delegation.md) 대로 모아 둔 질문을 묻는다.

**끝낸다**: 진행 목록이 비었고, 지켜볼 PR 이 없고, `frontier.sh` 에 고를 frontier 가 없으면 마지막 보고를 하고 멈춘다.
마지막 보고에는 닫힌 이슈와 PR, 남은 이슈와 이유(사람이 풀어야 할 것 먼저), 지도 실행의 담당 밖 이슈, 함께 처리한 범위 밖 버그, `위임으로 정한 것`(줄마다 결정과 이슈 링크),
정리한 worktree 와 주인 없이 남은 것을 싣는다. 사람이 멈추라 하면 그 자리에서 서브에이전트와 지켜보기를 멈추고 보고한다.

**상태 블록**: 맥락이 요약되면 기억할 수 있는 것은 이것뿐이다. 보고 끝에 두고, 진행 목록이 바뀔 때마다 다시 낸다.

```
위치 <VERDICT>, <답|해당 없음>[, 세션 <id>]
범위 <지도 #M | 질의 "q">, 담당 <me|조건>, base <b>, 착륙 <--via '<명령>' | gh[ --check '<명령>'][ --pre-merge '<명령>'][ --push-env K=V]...>, 병합 <rebase|squash|merge>, 라벨 <셋>, 모양 <forbid, require 목록, 판정 무관 ERE, CI 필수 목록|없음>, 사본 <link/copy/venv 목록>, 원칙 <한 줄>
판단 위임 <없음 | "<사람의 말>" <YYYY-MM-DD>>
멈춤 <없음 | 계약>
처리한 착륙: #<PR>(#<이슈>[, 범위 밖 버그][, 유발 #<n>]) ...
범위 밖으로 낸 이슈(즉시 진행 불가 버그, 버그 아닌 이슈): #<n> <이유> | 없음
공용화 후보: <손 절차> x<횟수> -> <도구 이슈 #n | 기존 도구 확장 | 일회용> | 없음
범위에서 뺀 이슈: #<x>[(인계)] | 없음
지켜보기: task <id> -- #<PR> ... | 없음
진행 목록:
  #<x> grilling, agent <id>, scratch <경로>, 감시 <task id|없음>[, 확인 <epoch>[(진전 없음[, 재실패 <epoch>])]][, 깨움 <epoch>]
  #<y> 사람 답, Q<k>
  #<y> 사람 답(모아 둠), Q<k>
  #<z> 수정, agent <id>, <등급>(올림 0|1), 리뷰한 SHA <sha|없음>, 검수한 SHA <sha|없음>, 리뷰어 <id|없음>[, 리뷰어 scratch <경로>][, 재실행 scratch <경로>], worktree <경로>, scratch <경로>, 감시 <task id|없음>[, 확인 <epoch>[(진전 없음[, 재실패 <epoch>])]][, 깨움 <epoch>], PR #<d>[, 범위 밖 버그][, 유발 #<n>(PR #<p>)]
  #<w> 구현 대기[, #<K> 를 기다림][, 범위 밖 버그][, 유발 #<n>(PR #<p>)]
물어 둔 세션: #<n> -> <이름> | 없음
```
