# 감시가 끝난 뒤 -- 깨우기, 리포트 뒤의 알림, 사용 한도, 쉬기

SKILL.md "실행 전반의 원칙" 의 "서브에이전트의 알림과 감시" 에서 감시가 끝나거나, 리포트 뒤에 알림이 오거나, 사용 한도나 API 오류로
멈췄거나, 사람이 쉬게 하라고 할 때 읽는다. 감시 명령과 `--path` 는 SKILL.md 의 "감시를 건다" 대로다.

## 감시가 끝났다

먼저 판정 줄의 agent id 를 본다. 그 agent 의 리포트를 이미 받았고 그 뒤에 일을 더 시키는 메시지(Fix, 계약의 빈틈을 메운 재전송
등)를 보내지 않았거나, 그 agent 를 새 agent 로 바꿔 띄웠으면, 판정이 무엇이든 정보로만 읽고 깨우지도 다시 걸지도 않는다. 아니면
끝난 감시의 명령에서 `--wait` 만 빼고 한 번 더 판정해 그 판정으로 아래대로 한다(이어 하기 전에 건 옛 감시의 알림일 수 있다). 그
판정이 `WORKING` 이면 깨우지 않고, 그 agent 의 다른 감시가 돌고 있지 않을 때만 끝난 감시의 명령 그대로 다시 건다.

감시는 흔적이 모두 15분(`--idle-min`) 넘게 그대로면 `STALLED`, 그 id 의 기록이 없거나 판정할 흔적이 없으면(모두
지금보다 300초 넘게 미래) `UNKNOWN` 을 내고 끝난다. 그래서 하네스가 너를 깨운다. `UNKNOWN` 이면 근거 줄의 이유를
본다. `기록이 없다` 면 id 를 확인해 고쳐 다시 건다. `판정할 흔적이 없다` 면 감시를 다시 걸지 않고 진행 목록에
`감시 없음(판정할 흔적 없음)` 으로 적는다(다시 걸면 곧바로 `UNKNOWN` 으로 끝나 되풀이된다). 그 agent 는 알림으로
기다리고, 다음 알림과 보고 때마다 `--wait` 없이 한 번 판정해 판정이 나오면 그때 다시 건다. `STALLED` 면 아래
"깨운다"의 차례대로 다시 건다.

## OMP의 비수렴, API 오류와 파일 감시 불가

`PI_SESSION_FILE` 이 비거나 header/session 불일치, 하위 기록 누락이면 그 사유를 포함한 `UNKNOWN` 으로 처리한다. 다른 하네스 파일로 넘기지 않고, harnesses.md 의 대체 보고를 한다. 독립적인 요청 수 registry 를 발명하지 않는다.

`NONCONVERGENT <id> <family>`와 `PREMISE_REQUIRED <family>`는 실제 `toolResult` 실패 반복의 근거다. agent 를 즉시 죽이지 않고 좁은 실패 명령, family, log 경로, 보존한 worktree/diff를 확인한 뒤 구현 변경을 멈추고 보고를 받는다. 두 번째에는 premise를 직접 확인하고, NONCONVERGENT 판정에서는 그 변경을 멈춘다. 관련 시험의 성공과 다른 실패는 연속 streak를 reset한다.

`OMP budget notice ... soft budget: N ...`은 tool-call soft budget 안내다. API 오류 429는 provider 사용 한도 후보고 503 등은 응답 오류다. 셋을 합치지 않고 사용 한도를 올리는 식으로 정리하지 않는다. 새 polling 루프를 영구 반복하지 말고 근거를 보고하며, 이미 끝난 명령은 다시 돌리지 않는다.

## 깨운다

감시가 `STALLED` 로 끝나면 이 차례로 한다.
1. `SendMessage` 를 보내기 **직전에** `date +%s` 로 깨움 시각을 재어 진행 목록 그 줄에 `깨움 <epoch>` 으로 적는다.
   보낸 뒤에 재면 그사이에 온 응답을 놓친다.
2. `SendMessage` 로 깨운다. 메시지에 근거(기다리는 task 명령, 판정 줄의 가장 늦은 흔적)를 싣고 셋을 시킨다:
   조건이 참이 될 수 없는 기다림은 `TaskStop` 한다, 끝난 결과는 다시 돌리지 않는다, 아직 돌고 있으면 무엇을
   기다리고 언제 끝날지 한 줄로 쓴다.
3. 감시를 `--after <깨움 epoch>` 로 다시 건다. 정체 나이를 그 시각부터 세므로 이미 낡은 흔적으로 곧바로 끝나지
   않고, 근거 줄에 깨움 뒤의 응답이 나온다.
   ```sh
   bash "${CLAUDE_SKILL_DIR}/scripts/in-flight.sh" --agent <id> --path <그 agent 가 쓰는 곳>... --after <깨움 epoch> --wait
   ```
4. 그 감시가 다시 `STALLED` 로 끝나면 근거 줄의 깨움 뒤 응답을 본다. 하네스는 깨우는 메시지도 그 agent 의 기록에
   남기므로 기록이 바뀐 것은 반응이 아니다.
   - `깨움 뒤 응답 없음` 이면(깨워도 반응 없이 정체가 두 번 이어졌다) 옛 agent 를 `TaskStop` 한다(같은 worktree
     에서 둘이 일하면 안 된다). 그다음 6단계의 "원래 서브에이전트가 없다"로 보고 **같은 등급**으로 이어 하기 줄을
     채워 새로 띄우고, 그 줄의 agent id 를 바꾸고 `감시 없음` 으로 적는다. 정체는 `references/regression.md` 의 올림 계기가 아니다.
     사람에게도 넘기지 않는다(실패 복구는 에이전트 몫). 하네스가 OpenCode 면 `TaskStop` 과 새로 띄우기 대신 아래
     "OpenCode 에서 옛 agent 를 바꾼다" 의 차례대로 한다.
   - `깨움 뒤 응답 <시각>` 이면 반응한 것이니 1부터 다시 깨운다(상한 없음, `깨움` 을 새 시각으로 고친다).
   - `깨움 뒤 응답 판정 불가(...)` 이면 반응했는지 모르는 것이니 `TaskStop` 하지 않고 1부터 다시 깨운다(모름을
     옛 agent 를 멈출 근거로 쓰지 않는다).

## OpenCode 에서 옛 agent 를 바꾼다

하네스가 OpenCode 면 "깨운다" 4의 `깨움 뒤 응답 없음` 에서 옛 agent 를 `TaskStop` 하고 새로 띄우는 대신 이 차례로 한다.
Claude Code 의 `TaskStop` 과 worktree 규칙은 그대로다.
1. `opencode api POST /api/session/<id>/interrupt` 로 그 세션만 멈춘다. interrupt 는 그 세션이 띄운 셸을 죽이지 않는다.
2. 감시 명령을 `--wait` 없이 한 번 돌려 나온 `셸 PID <pid> (<shell id>) 살아 있음` 줄마다 `kill_tree <pid>` 로 그 pid 의 자손을
   깊은 것부터 멈추고 그 pid 를 멈춘다. 되는 만큼만 하고, 멈췄는지 기다리지 않는다.

   ```bash
   kill_tree() { local c; for c in $(pgrep -P "$1"); do kill_tree "$c"; done; kill "$1" 2>/dev/null; }
   ```

   `opencode` 서비스 pid(comm 이 `opencode` 인 프로세스)는 죽이지 않는다. `판정 불가` 로 나온 pid 는 죽이지 않는다.
   `프로세스 <pid>` 줄은 `--path` 를 인자에 담은 모든 프로세스라 죽이지 않는다.
3. 2 바로 뒤에 기다리지 않고 `temp-tree.sh relocate <옛 worktree>` 를 돌려, 그것이 만든 새 worktree(마지막 줄
   `RELOCATED <새 경로> <브랜치> <sha>`)에서 **같은 등급**으로 이어 하기 줄을 채워 새로 띄운다. relocate 뒤의 옛 worktree 는
   detached 라 브랜치를 잡지 않으니 옛 agent 와 worktree 를 나눠 쓰지 않는다. worktree 가 없는 agent(grilling, 리뷰어, 재실행)는
   relocate 없이 새로 띄운다. 진행 목록 그 줄의 agent id 와 worktree 를 바꾸고 `감시 없음` 으로 적는다.
4. 옛 worktree 는 `--agent <옛 agent id> --path <옛 worktree>` 판정을 `--wait` 없이 새로 돌려 `셸 PID` 줄이 모두 `끝남` 이고
   `프로세스 <pid>` 줄이 없을 때만 `temp-tree.sh remove <옛 worktree>` 로 치운다. 아니면(`판정 불가` 줄이 있어도) 그대로 두고 리포트의
   "주인 없이 남은 worktree" 에 적는다.

## 리포트 뒤의 알림

알림 본문으로 가른다. 본문이 `has not reported yet` 이면 위 감시와 판정 규칙을 따른다.
리포트를 받은 뒤 그 agent 의 본문이 `report was delivered` 이고 `still running` 이면, 판정 없이
**그 agent id 로 `TaskStop`** 을 리포트마다 한 번 한다(감시 task 의 `TaskStop` 과 다르다).
`No task found` 는 이미 끝난 것이니 무시한다. 그 리포트 뒤에도 오는 알림은 정보로만 읽는다.
이어 하기(Fix 등)는 `SendMessage` 가 agent 를 다시 깨우고, 깨어난 agent 의 다음 리포트에서 이 규칙이 새로 시작된다.
근거: 하네스 알림 본문은 리포트 전이면 `This agent has not reported yet: it is waiting on its own background work`,
리포트 뒤면 `This agent's report was delivered to you as a message from "<id>"` 에 `stopped with background work of
its own still running` 이 붙는다.

## 사용 한도, API 오류

판정의 근거 줄에 `API 오류` 가 있거나 사용 한도나 API 오류로 멈추면 새로 띄우지 말고,
풀린 뒤 `SendMessage` 로 "멈춘 자리에서 이어 하라, 끝난 백그라운드 실행의 결과는 다시 돌리지 말라, 지시문의 Output 줄대로 출력은 로그 파일로 받고 필요한 줄만 읽어라, 확인한 것만으로 먼저 보고해도 된다(못 본 것은 미확인으로 적는다)"
고 보낸다.

## 쉬게 하라면

사람이 쉬게 하라면 서브에이전트와 그 감시를 `TaskStop` 한다. 커밋은 worktree 에 남으니 나중에 `SendMessage` 로 이어 하게 한다.
