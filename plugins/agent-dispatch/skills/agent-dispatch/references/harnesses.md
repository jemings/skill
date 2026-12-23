# 하네스 대응 -- Claude Code 밖에서 돌릴 때

SKILL.md 머리의 가리킴 문장대로, 스크립트 경로에 `CLAUDE_SKILL_DIR` 변수가 그대로 보이는 하네스에서 읽는다. 지금 대응을 적은
하네스는 OpenCode 와 OMP 다. 스킬 본문과 references 는 Claude Code 의 이름을 그대로 쓰니, 그 이름을 만나면 "대응 표" 의 그 하네스 칸대로
바꿔 읽는다. 서브에이전트에게 그대로 넘기는 지시문 줄(세 지시문의 `**Waiting**` 줄과 `**OMP only**` 줄, implement-brief 의 사용 한도 뒤 이어
하기 줄)은 세 하네스를 함께 적었으니 고치지 않고 넘긴다.

## 대응 표

| 무엇 | Claude Code(본문의 이름) | OpenCode | OMP |
|---|---|---|---|
| 질문 도구 | `AskUserQuestion` | `question` 도구 | `ask` 도구. `No answer before the timeout` 으로 시작하는 결과는 미리 고른 값이 제출된 것이지 사람의 답이 아니다 |
| 서브에이전트 | Agent 도구로 띄운 agent 와 그 agent id | `subagent` 도구로 띄운 자식 세션. agent id(`in-flight.sh --agent`, 진행 목록)는 그 세션 id(`ses_...`)다 | `task` 도구로 띄운 agent. agent id 는 `Spawned agent` 줄이 알린 이름(`Implement122`)이다 |
| 메시지 | `SendMessage` | `opencode api POST /api/session/<id>/prompt`("다른 세션에 보내는 메시지") | `write` 도구로 `agent://<id>` 에 쓴다. 일하는 중이거나, 끝났거나, 멈춘 agent 모두 받는다 |
| task 멈춤 | `TaskStop <task id>` | 셸 도구가 그 명령을 띄울 때 알린 `PID` 만 `kill` 한다. 진행 목록의 `감시 <task id>` 에는 셸 id(`sh_...`)와 그 `PID` 를 함께 적는다 | `write` 도구로 `proc://<job id>/kill` 에 빈 `content` 를 쓴다 |
| agent 멈춤 | `TaskStop <agent id>` | `opencode api POST /api/session/<id>/interrupt`(그 세션만 멈춘다). 정체한 agent 는 `references/waking.md` 의 "OpenCode 에서 옛 agent 를 바꾼다" 대로 바꾼다 | `write` 도구로 `proc://<agent id>/kill` 에 빈 `content` 를 쓴다 |
| 백그라운드 명령 | Bash 도구의 `run_in_background` | `shell` 도구의 `background: true` | bash 도구 명령 끝의 `&`. 턴 안에서 그 끝을 기다릴 때는 `wait` 도구를 쓴다. 끝나면 너를 깨워야 하는 명령(감시, 지켜보기)은 `{ sleep 2; <명령>; } &` 로 건다(1초 안에 성공으로 끝난 job 은 알림이 오지 않는다) |
| 스킬 디렉터리 | `${CLAUDE_SKILL_DIR}` | 스킬 본문의 "Base directory for this skill: <경로>" 줄의 경로 | 본문 끝의 `[Skill directory: <경로>]` 줄의 경로. `read` 도구로 `skill://<이름>` 을 읽었으면 첫 줄 `[Skill file: <경로>/SKILL.md]` 의 디렉터리 |
| 알림 본문 | `references/waking.md` 의 본문 글 | "알림" 절 | "OMP 의 알림" 절 |
| 모델 | 등급 표의 `model`/`effort` | "모델" 절 | "모델" 절 |

## 다른 세션에 보내는 메시지

본문이 `SendMessage` 로 보내라는 것(MAYBE 질문, 도구 공용화 알림, 깨우기, 끝난 자식 세션에 보내는 이어 하기)은
`opencode api POST /api/session/<id>/prompt` 로 보낸다. OpenCode 세션의 이름(판정과 `--peers` 의 근거)은 세션 id 이고,
마지막 idle 이 있으면 뒤에 `(마지막 idle ...)` 이 붙으니 `(` 앞의 세션 id 로 보낸다. 답은 그 세션의 화면으로만 간다(한 방향이다). 보낸 것과 답이
그 세션의 화면에 있다는 것을 보고에 적는다.

`opencode api` 는 상태를 읽는 데 쓰지 않는다. 판정과 감시는 `in-flight.sh` 가 OpenCode DB 를 읽기 전용으로 읽어 하고,
`opencode api` 는 prompt 쓰기와 interrupt 에만 쓴다.

## 알림

Claude Code 는 `references/waking.md` 의 알림 본문 글(`has not reported yet`, `report was delivered`)로 가른다. OpenCode 에는
그 글이 오지 않으니 그 글로 가르지 않고, 서브에이전트의 `<subagent>` 알림의 `state`, 백그라운드 셸의
`<shell id state="completed">` 알림, 감시(`in-flight.sh --agent`)의 판정 줄로 가른다.

`state="completed"` 알림은 리포트 도착이고, 본문이 곧 그 agent 의 리포트다(Claude Code 의 리포트 메시지에 해당하며, 따로
메시지로 오지 않는다). `state="running"` 알림은 리포트 전이고 SKILL.md 의 백그라운드 대기 알림으로 읽는다(Claude Code 의
`has not reported yet` 에 해당한다). 그 본문 뒤에는 `Background work still running:` 블록이 붙는다. `running` 본문이 최종
보고처럼 보여도 `state` 와 블록으로는 중간 보고와 가를 수 없으니 본문은 정보로만 읽고, 리포트는 그 agent 의 다음
`completed` 알림으로 받는다.

`completed` 알림을 받고 한 "한 번 판정"(`references/waking.md`)에 `셸 PID <pid> (<shell id>) 살아 있음` 줄이 있으면, 그것이 Claude Code 의
`report was delivered` 와 `still running` 이니 그 줄마다 `references/waking.md` 의 "OpenCode 에서 옛 agent 를 바꾼다" 2 대로(같은
`kill_tree`, 같은 제외) 리포트마다 한 번 멈춘다. 그 리포트 뒤에 이어 하기 없이 오는 그 agent 의 알림은 `state` 와 상관없이
정보로만 읽는다(판정하지도 깨우지도 않는다). 리포트 뒤에 그 agent 에 일을 더 시키려고 보낸 메시지는 모두 이어 하기다(Fix,
따라잡기, Next PR, 계약의 빈틈을 메운 재전송 등). 이어 하기를 보내면 그 agent 는 다시 리포트 전이고, 그다음에 온 `completed`
알림이 새 리포트이며 거기서 이 규칙(셸 PID 멈춤, 뒤의 알림은 정보)이 새로 시작된다(`references/waking.md` 의 "리포트 뒤의 알림"
과 같다).
`state="cancelled"` 는 interrupt 로 멈춘 agent 의 알림이라 정보로만 읽는다. 이 값들의 출처는 OpenCode v2.3.2 관측(#130)이고,
`cancelled` 는 #122 관측이다.

리포트 전의 `running` 알림과 리포트인 `completed` 알림이 오면 `references/waking.md` 의 "한 번 판정" 을 해
그 판정 줄을 보고의 근거로 쓴다. `running` 알림의 판정이 `STALLED` 면 `references/waking.md` 의 "깨운다" 대로 한다.
`completed` 알림의 판정은 `셸 PID ... 살아 있음` 줄을 보려는 것이라 `STALLED` 여도 깨우지 않고, SKILL.md 대로 그 agent 의
감시 task 를 멈춘다. `<shell id state="completed">` 알림이 감시 셸의 것이면 그 출력의 판정 줄로
`references/waking.md` 의 "감시가 끝났다" 대로 한다.

## OMP 의 알림

OMP 는 job 이 끝나면 `Background job <job id> has completed` 로 시작하는 알림을 보낸다. 아래 값은 19.8.9 의 실제 실행과 소스에서 확인했다.

- **첫 리포트**: `<task-result id="<agent id>" status="..." ...>` 이 들어 있다. **이어 하기 뒤의 리포트**에는 그 표식이 없고, job id 가
  `<agent id>-<k>` 이며 끝에 `Agent: agent://<agent id>` 줄이 있다.
- 리포트가 오면(`status="completed"`, 또는 이어 하기 뒤의 리포트) `references/waking.md` 의 "한 번 판정" 을 한다. 강제 중단도 `completed` 로 오므로
  알림만으로는 가를 수 없다. 어느 쪽이든 그 agent 의 감시 job 은 멈춘다.
  - 근거 줄에 `OMP budget stop` 이 있으면 리포트가 아니라 부분 보고이니 `references/waking.md` 의 "OMP 의 예산과 파일 감시 불가" 대로 한다.
  - 그 줄이 `(--after 앞)` 으로 끝나면 이어 하기 전에 이미 처리한 중단이니 온전한 리포트다.
  - 판정이 `UNKNOWN` 이면 그 줄이 나올 수 없으니 아래 "OMP 의 세션 파일, claim, 비 영구 세션" 대로 `history://<agent id>` 를 읽어 가른다.
- `status="cancelled"` 가 네가 멈춘 agent 의 것이면 정보로만 읽는다. 네가 멈추지 않은 `cancelled` 와 `failed (exit <n>)` 는 리포트가 아니니, "한 번
  판정" 을 해 `references/waking.md` 의 "감시가 끝났다" 표대로 한다. 단 알림 본문에 `Soft request budget exceeded` 가 있으면 예산의 강제 중단이니
  `OMP budget stop` 줄이 있을 때와 같게 한다.
- `<handed-off-jobs>` 의 job 은 이제 네 것이다. 리포트의 근거가 될 실행이면 `wait` 로 끝을 받고, 아니면 `proc://<job id>/kill` 로 멈춘다.
- 알림의 job 이 감시면 그 본문이 감시의 출력이다. `references/waking.md` 의 "감시가 끝났다" 대로 한다.

## 모델

Claude Code 밖의 하네스는 0단계에 등급 표의 칸마다 쓸 `provider/model` 을 정해 상태 블록에 적는다. 모르면 4단계 라운드에서 묻고
답을 메모리에 남긴다. effort 칸은 버린다. OpenCode 에서는 모델의 variant 가 effort 역할을 한다.

그 줄은 상태 블록의 `판단 위임` 줄 앞에 `모델 <등급>/<칸> <provider/model>, ...` 꼴로 둔다. `subagent` 도구의 `model` 에 그 값을
`providerID/modelID` 로 준다(effort 인자는 없다). OMP 의 `task` 도구에는 `model` 인자가 보일 때만 준다. 보이지 않으면 고를 모델이
하나뿐이니 `모델` 줄의 모든 칸에 같은 값을 적는다.

## 모델이 같을 때

상태 블록의 `모델` 줄에서 다음 등급의 그 칸(grilling, 리뷰, 구현) 모델이 지금 보낸 것과 같으면, 등급을 올려도 같은 모델이 같은 계약을 다시 받을 뿐이다.
스킬 본문과 references 가 한 칸 올리라고 하는 자리마다 올리는 대신 **계약을 더 좁은 조각으로 나눠** 새 agent 에 보낸다.
1. 남은 할 일을 완료 기준 하나나 시험 하나로 끝을 가를 수 있는 조각으로 나눈다. 앞 시도가 막힌 판단이 있으면 네가 정해 그 조각에 적는다.
2. 조각 하나를 새 agent 에 보낸다. 이어 하기 줄의 `Your request` 에는 그 조각만, `Failed premise` 에는 실패한 전제를 적는다. worktree, 브랜치,
   PR 은 그대로 잇는다.
3. 그 조각의 리포트를 받은 뒤 다음 조각을 보낸다. 조각이 모두 끝나면 7단계로 간다.

나눠 보낸 것은 `올림` 한 번으로 센다. 모든 등급의 모델이 같은 하네스에서 "가장 높은 등급이다" 는 나눠 보낸 뒤에만 참이다: 아직 나누지 않았으면
사람에게 넘기기 전에 먼저 나눠 보낸다.

## OMP 의 세션 파일, claim, 비 영구 세션

`in-flight.sh` 는 명령 환경의 `PI_SESSION_FILE`, `PI_SESSION_ID`, `PI_TOOL_CALL_ID` 로 OMP 를 판별한다. `IN_FLIGHT_HARNESS=omp` 로
선택하되 Claude 또는 OpenCode 기록으로 대체 탐색하지 않는다. 현재 부모 파일의 절대경로와 header 의 session id 를 확인하고, 하위 기록은
부모 기록에서 `.jsonl` 을 뗀 이름의 디렉터리에 있는 `<agent id>.jsonl` 을 읽는다. 그것이 없을 때만 부모 기록 옆의 `<agent id>.jsonl` 을 본다.
자식은 부모 파일을 가리키는 header 가 있어야 하며 slash/path traversal 이름은 거절한다. 하위 기록은 끝까지 읽는다. 쓰는 중인 끝 줄(개행이
없고 JSON 으로 읽히지 않는 마지막 줄)만 건너뛰고, 그 밖의 깨진 줄이 있으면 `UNKNOWN` 이다. 하위 기록이 아직 없거나 header 줄을 쓰는 중이면
`--wait` 는 감시를 건 때부터 `--idle-min` 분까지 기다린 뒤 `UNKNOWN` 으로 끝난다(`--wait` 없이는 바로 `UNKNOWN`). OpenCode 의 sqlite와 겹치지 않는다. `IN_FLIGHT_HARNESS=claude` 는 상위 OMP 조상보다 우선하는 override 이다.

메시지와 멈춤은 "대응 표" 의 OMP 칸대로 한다. `in-flight.sh` 는 어떤 판정에서도 agent 를 멈추지 않는다. 멈출지는 `references/waking.md` 의
"1시간 확인" 을 한 네가 정한다. 멈추기 전에 `proc://` 를 읽어 그 이름이 진행 목록의 agent id 와 같은지 확인한다.

`omp session lease --json -- <PI_SESSION_ID>` 와 살아 있는 OMP native PID/procStart 로 자기 claim 을 쓴다. 남의 OMP 세션은 이 claim 에 대해서만
sessionFile 과 lease를 읽는다. held 가 확인되면 BUSY, 확인할 수 없거나 없으면 MAYBE다. `--peers` 에도 claim 근거로 보이며
조회 실패 뜻을 함께 쓴다. 전체 세션 directory를 뒤지거나 claim 없는 오래된 PID 만으로 작업을 추정하지는 않는다.

`PI_SESSION_FILE` 이 비었으면 파일 감시를 지원하지 않는다고 `UNKNOWN` 과 사유를 낸다. 플러그인이 live provider 요청 수, agent 상태나 독립적인
원격 registry를 추정하지 않는다. 0단계와 9단계에서 claim/파일 감시를 하지 못하는 이유를 적고, orchestrator 의 `proc://<task id>` 상태와 완료
알림, `history://<task id>` 리포트를 대체 근거로 직접 읽는다. 이들은 orchestrator 내장 도구이지 별도 OMP registry는 아니다. 독립 셸이
`omp read` 로 registry에 접근한다고 가정하지 말고 확장/RPC 서버를 띄우거나 설치하지 않는다. 세션 파일이 다시 나타나기 전 `--wait` 를
영구 반복하지 않는다. `completed` 를 온전한 리포트로 받기 전에 `history://<agent id>` 에서 `Request budget crossed` 를 찾는다. 마지막 `[irc]` 줄(네가
보낸 메시지) 뒤에 있거나, `[irc]` 줄 없이 있으면 강제 중단이니 부분 보고로 다룬다(`references/waking.md` 의 "OMP 의 예산과 파일 감시 불가").
감시 대신 `sleep 3600 &` 을 걸어 그 끝을 1시간 확인의 깨울 사건으로 쓴다.

## OpenCode 에서 in-flight.sh 판정을 읽는다

0단계 `--where` 는 스킬 루트(`~/.claude/skills`, `~/.config/opencode/skills`, `~/.agents/skills`)의 `agent-dispatch` symlink
대상을 설치본으로 보고, 그 대상에서 돌면 `VERDICT PLUGIN` 을 낸다.

`OPENCODE_SESSION_ID` 가 없는 OpenCode(v2.2.5 등)에서는 `in-flight.sh` 가 자기 세션을 가리지 못해, 자기 claim 은 `BUSY`(근거
`claim: 세션 - 이 맡았다`)로, 자기 세션의 사람 지시는 `MAYBE` 로 판정을 올리고 자기 세션이 `--peers` 에 남는다. 그래서
`OPENCODE_SESSION_ID` 가 없으면 0단계에 늘 `AskUserQuestion` 으로 사람에게 이 세션(오케스트레이터)의 id 를 묻는다(`--peers` 가 낸
세션 이름을 후보로 보여도 된다). 답은 상태 블록 `위치` 줄 끝에 `, 세션 <id>` 로 적고, 그 뒤의 `in-flight.sh` 는 모두
`OPENCODE_SESSION_ID=<그 id>` 를 앞에 붙여 돌린다.

아는 type(`user`, `assistant`, `idle`, `synthetic`, `system`, `compaction`, `shell`)이 하나도 없는 OpenCode 세션이 하나라도 살아
있으면 모든 이슈의 판정이 `MAYBE`(근거 `세션 <이름> 의 OpenCode 기록을 판정하지 못했다(<이유>) -- 그 세션에 물어 확인`)로 오르고,
그 세션이 보관(archive)되면 풀린다. 그때는 사람에게 그 세션을 보관해 달라고 묻는다(`opencode api` 는 prompt 쓰기와 interrupt 에만
쓰니 네가 보관하지 않는다). 메시지 행이 없는 세션은 건너뛰니 그 세션의 claim 은 `--peers` 에 나오지 않지만, 판정은
claim 파일로 `BUSY`(근거 `claim: 세션 - 이 맡았다`)를 낸다.

감시(`--agent <ses_...>`)의 task 출력은 그 세션의 백그라운드 셸 도구 항목에서 `state.metadata.shellID` 가 가리키는
`.../opencode/shell/<키>/<shell id>.out` 이다. v2.3.0 기록(#127)에서 그 항목은 `state.metadata.pid` 도 갖고 `state.title` 은
갖지 않는다. 시작 알림 글 `state.content[0].text` 에도 `.out` 경로가 있지만 자유 글이라 판정에 쓰지 않는다. 감시는 그 항목의
`state.metadata.pid`(1 보다 큰 정수만)마다 `셸 PID <pid> (<shell id>) <상태>` 근거 줄을 낸다. 상태는 그 pid 의 프로세스가 없으면
`끝남`, 다른 사용자의 것이면 `판정 불가(다른 사용자)`, 그 밖에는 `살아 있음` 이나 `판정 불가(재사용 가능)` 이다. `살아 있음` 은 그
프로세스가 그 기록의 메시지 시각 뒤에 떴고 `ps` 의 args 에 그 항목의 `state.input.command` 앞 40자가 그대로 들어 있을 때만이고, 둘 중
하나라도 아니면 `판정 불가(재사용 가능)` 다. `판정 불가` 는 이 세션의 셸이라고 가릴 수 없다는 뜻이라 그 pid 를 멈추지 않는다.
