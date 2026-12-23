# 하네스 대응 -- Claude Code 밖에서 돌릴 때

SKILL.md 머리의 가리킴 문장대로, 스크립트 경로에 `CLAUDE_SKILL_DIR` 변수가 그대로 보이는 하네스에서 읽는다. 지금 대응을 적은
하네스는 OpenCode 다. 스킬 본문과 references 는 Claude Code 의 이름을 그대로 쓰니, 그 이름을 만나면 "대응 표" 의 OpenCode 칸대로
바꿔 읽는다. 서브에이전트에게 그대로 넘기는 지시문 줄(세 지시문의 `**Waiting**` 줄, implement-brief 의 사용 한도 뒤 이어 하기 줄)은
두 하네스를 함께 적었으니 고치지 않고 넘긴다.

## 대응 표

| 무엇 | Claude Code(본문의 이름) | OpenCode |
|---|---|---|
| 질문 도구 | `AskUserQuestion` | `question` 도구 |
| 서브에이전트 | Agent 도구로 띄운 agent 와 그 agent id | `subagent` 도구로 띄운 자식 세션. agent id(`in-flight.sh --agent`, 진행 목록)는 그 세션 id(`ses_...`)다 |
| 메시지 | `SendMessage` | `opencode api POST /api/session/<id>/prompt`("다른 세션에 보내는 메시지") |
| task 멈춤 | `TaskStop <task id>` | 셸 도구가 그 명령을 띄울 때 알린 `PID` 만 `kill` 한다. 진행 목록의 `감시 <task id>` 에는 셸 id(`sh_...`)와 그 `PID` 를 함께 적는다 |
| agent 멈춤 | `TaskStop <agent id>` | `opencode api POST /api/session/<id>/interrupt`(그 세션만 멈춘다). 정체한 agent 는 `references/waking.md` 의 "OpenCode 에서 옛 agent 를 바꾼다" 대로 바꾼다 |
| 백그라운드 명령 | Bash 도구의 `run_in_background` | `shell` 도구의 `background: true` |
| 스킬 디렉터리 | `${CLAUDE_SKILL_DIR}` | 스킬 본문의 "Base directory for this skill: <경로>" 줄의 경로 |
| 알림 본문 | `references/waking.md` 의 본문 글 | "알림" 절 |
| 모델 | 등급 표의 `model`/`effort` | "모델" 절 |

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

`completed` 알림을 받고 `--wait` 없이 한 번 한 판정에 `셸 PID <pid> (<shell id>) 살아 있음` 줄이 있으면, 그것이 Claude Code 의
`report was delivered` 와 `still running` 이니 그 줄마다 `references/waking.md` 의 "OpenCode 에서 옛 agent 를 바꾼다" 2 대로(같은
`kill_tree`, 같은 제외) 리포트마다 한 번 멈춘다. 그 리포트 뒤에 이어 하기 없이 오는 그 agent 의 알림은 `state` 와 상관없이
정보로만 읽는다(판정하지도 깨우지도 않는다). 리포트 뒤에 그 agent 에 일을 더 시키려고 보낸 메시지는 모두 이어 하기다(Fix,
따라잡기, Next PR, 계약의 빈틈을 메운 재전송 등). 이어 하기를 보내면 그 agent 는 다시 리포트 전이고, 그다음에 온 `completed`
알림이 새 리포트이며 거기서 이 규칙(셸 PID 멈춤, 뒤의 알림은 정보)이 새로 시작된다(`references/waking.md` 의 "리포트 뒤의 알림"
과 같다).
`state="cancelled"` 는 interrupt 로 멈춘 agent 의 알림이라 정보로만 읽는다. 이 값들의 출처는 OpenCode v2.3.2 관측(#130)이고,
`cancelled` 는 #122 관측이다.

리포트 전의 `running` 알림과 리포트인 `completed` 알림이 오면 그 agent 를 감시와 같은 `--path` 로 `--wait` 없이 한 번 판정해
그 판정 줄을 보고의 근거로 쓴다. `running` 알림의 판정이 `STALLED` 면 `references/waking.md` 의 "깨운다" 대로 한다.
`completed` 알림의 판정은 `셸 PID ... 살아 있음` 줄을 보려는 것이라 `STALLED` 여도 깨우지 않고, SKILL.md 대로 그 agent 의
감시 task 를 멈춘다. `<shell id state="completed">` 알림이 감시 셸의 것이면 그 출력의 판정 줄로
`references/waking.md` 의 "감시가 끝났다" 대로 한다.

## 모델

Claude Code 밖의 하네스는 0단계에 등급 표의 칸마다 쓸 `provider/model` 을 정해 상태 블록에 적는다. 모르면 4단계 라운드에서 묻고
답을 메모리에 남긴다. effort 칸은 버린다. OpenCode 에서는 모델의 variant 가 effort 역할을 한다.

그 줄은 상태 블록의 `판단 위임` 줄 앞에 `모델 <등급>/<칸> <provider/model>, ...` 꼴로 둔다. `subagent` 도구의 `model` 에 그 값을
`providerID/modelID` 로 준다(effort 인자는 없다).

## OMP 의 세션 파일, claim, 비 영구 세션

`in-flight.sh` 는 명령 환경의 `PI_SESSION_FILE`, `PI_SESSION_ID`, `PI_TOOL_CALL_ID` 로 OMP 를 판별한다. `IN_FLIGHT_HARNESS=omp` 로
선택하되 Claude 또는 OpenCode 기록으로 대체 탐색하지 않는다. 현재 부모 파일의 절대경로와 header 의 session id 를 확인하고, 하위 기록은
부모 기록에서 `.jsonl` 을 뗀 이름의 디렉터리에 있는 `<agent id>.jsonl` 을 읽는다. 그것이 없을 때만 부모 기록 옆의 `<agent id>.jsonl` 을 본다.
자식은 부모 파일을 가리키는 header 가 있어야 하며 slash/path traversal 이름은 거절한다. 하위 기록은 끝까지 읽는다. 쓰는 중인 끝 줄(개행이
없고 JSON 으로 읽히지 않는 마지막 줄)만 건너뛰고, 그 밖의 깨진 줄이 있으면 `UNKNOWN` 이다. 하위 기록이 아직 없거나 header 줄을 쓰는 중이면
`--wait` 는 감시를 건 때부터 `--idle-min` 분까지 기다린 뒤 `UNKNOWN` 으로 끝난다(`--wait` 없이는 바로 `UNKNOWN`). OpenCode 의 sqlite와 겹치지 않는다. `IN_FLIGHT_HARNESS=claude` 는 상위 OMP 조상보다 우선하는 override 이다.

`OMP` 의 대체 도구는 `write agent://<id>` 메시지와 `write proc://<id>/kill` 이며, 소유 상태는 본문의 `proc://` 상태로 직접 읽는다.
죽이는 건 NONCONVERGENT 탐지 자체의 자동 동작이 아니니 사람이 실제 중단을 허락했을 때만 사용한다. task 이름은 그 세션에 부여한 이름과
등록한 진행 목록이 대응하는지 먼저 확인한다.

`omp session lease --json -- <PI_SESSION_ID>` 와 살아 있는 OMP native PID/procStart 로 자기 claim 을 쓴다. 남의 OMP 세션은 이 claim 에 대해서만
sessionFile 과 lease를 읽는다. held 가 확인되면 BUSY, 확인할 수 없거나 없으면 MAYBE다. `--peers` 에도 claim 근거로 보이며
조회 실패 뜻을 함께 쓴다. 전체 세션 directory를 뒤지거나 claim 없는 오래된 PID 만으로 작업을 추정하지는 않는다.

`PI_SESSION_FILE` 이 비었으면 파일 감시를 지원하지 않는다고 `UNKNOWN` 과 사유를 낸다. 플러그인이 live provider 요청 수, agent 상태나 독립적인
원격 registry를 추정하지 않는다. 0단계와 9단계에서 claim/파일 감시를 하지 못하는 이유를 적고, orchestrator 의 `proc://<task id>` 상태와 완료
알림, `history://<task id>` 리포트를 대체 근거로 직접 읽는다. 이들은 orchestrator 내장 도구이지 별도 OMP registry는 아니다. 독립 셸이
`omp read` 로 registry에 접근한다고 가정하지 말고 확장/RPC 서버를 띄우거나 설치하지 않는다. 세션 파일이 다시 나타나기 전 `--wait` 를
영구 반복하지 않는다.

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
