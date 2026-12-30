#!/usr/bin/env bash
# in-flight.sh -- 이슈가 이미 누군가의 손에 있는지 본다(agent-dispatch 1, 5, 6단계). 저장소 체크아웃 안에서 돌린다.
# 판정과 --peers 는 --repo 를 가리키는 remote 가 이 체크아웃에 없으면(이름이 바뀐 저장소는 gh 로 확인한다) exit 2 다. remote 가 하나도 없는 체크아웃은 견주지 않는다.
# --peers 는 같은 저장소에서 일하는 다른 세션을 찾는다(`references/run-issues.md` 의 "저장소 도구를 공용화한다").
# --agent 는 서브에이전트가 정체했는지 본다(6, 7단계 감시). --where 처럼 git, gh, 체크아웃 없이 돈다.
#
#   in-flight.sh [--repo owner/repo] <N>...          판정
#   in-flight.sh --claim [--repo owner/repo] <N>...  이 세션이 맡았다고 표시한다(같은 PC 의 다른 agent-dispatch 가 본다)
#   in-flight.sh --release [--repo owner/repo] <N>... 표시를 거둔다
#   in-flight.sh --peers [--repo owner/repo]         같은 저장소에서 일하는 살아 있는 다른 세션
#   in-flight.sh --where                             이 스크립트가 플러그인에서 도는지, 낡은 사본에서 도는지(0단계)
#   in-flight.sh --agent <id> [--path <p>]... [--idle-min N] [--after T] [--wait [--interval S] [--check-min N]]
#                                                    그 서브에이전트가 일하는가, 정체했는가
#
# 판정(이슈마다 한 줄, 근거는 그 아래 들여 쓴 줄):
#   BUSY   살아 있는 다른 세션의 작업 디렉터리(cwd)가 그 이슈의 worktree 이거나, 그 세션이 맡았다고 표시했거나, 열린 PR 이 있다
#   MAYBE  다른 살아 있는 세션이 그 worktree 경로로 명령을 돌렸거나, 이 저장소에서 일한 세션의 사람 지시에 #N 이 나오거나, 다른 저장소의 세션의 사람 지시에 이 저장소를 밝힌 참조(owner/repo#N, 이슈 URL)가 나온다 -- 그 세션에 물어 확인한다
#   HELD   이슈 번호가 든 worktree, 브랜치가 남아 있는데 그 자리에서 일하는 세션은 없다 -- 남은 것을 들여다본다
#   FREE   위 어느 것도 없다
#
# --peers(세션마다 한 줄 "이름<TAB>근거", 없으면 "(없음)", exit 0. 자기 세션은 뺀다). 근거는 "; " 로 잇는다:
#   세션 파일 cwd <경로>   세션 파일의 cwd 가 git worktree list 의 경로와 같거나 그 아래다
#   기록 cwd <경로>        세션 기록의 cwd 가 그렇다(그 가운데 마지막 것)
#   claim #N              그 세션이 이 저장소의 #N 을 맡았다고 표시했다
#
# --where(읽기 전용. 인자를 받지 않고 git, gh, repo 없이 돈다. 언제나 exit 0, 인자를 주면 exit 2). 줄 단위로 낸다:
#   WHERE plugin|copy <경로>               이 스킬 디렉터리(심볼릭 링크를 푼 실제 경로)가 설치된 플러그인 안인가
#   INSTALLED <키> <version> <installPath>  $CFG/plugins/installed_plugins.json 의 agent-dispatch@* 항목마다
#   VERDICT <값>                           PLUGIN 플러그인 / SAME 사본이고 스킬 디렉터리 내용이 설치본과 같다 /
#                                          STALE 사본이고 스킬 디렉터리 내용이 설치본과 다르다 / NONE 사본이고 설치본이 없다 /
#                                          UNKNOWN JSON 이 깨졌거나 jq 가 없다
#
# --agent(한 줄 "<판정> <id> <분> <가장 늦은 흔적>", 근거는 그 아래 들여 쓴 줄. 판정은 exit 0, 인자 오류는 exit 2).
# 흔적은 셋이다: 그 agent 의 기록 $CFG/projects/<proj>/<세션 id>/subagents/agent-<id>.jsonl, 그 기록에
# "Output is being written to: <경로>.output" 으로 나온 task 출력 파일(그 agent 의 것만, 공용 tasks 디렉터리는 보지 않는다),
# --path 아래 파일(node_modules, .git 은 뺀다). 기록은 `subagents/` 바로 아래 기록만 본다(더 깊은 workflow 기록은 UNKNOWN).
# 경로 속 줄바꿈은 근거 줄에서 \n 두 글자로 보인다. 한계: 이름 속 줄바꿈 바로 뒤가 <숫자><공백><글자> 이면 따로 된 흔적 행으로 읽히고,
# 이름 속 빈 줄과 끝 줄바꿈은 근거 줄에서 사라진다(이름으로 흔적을 위조할 수 있다. 우연한 이름을 위한 처리이고 악의적 이름은 막지 않는다.
# 위조는 정체를 늦게 알릴 뿐 WORKING 을 STALLED 로 바꾸지 않는다).
# 분은 기준 시각에서 지금까지다. 기준 시각은 가장 늦은 흔적의 mtime 이고, --after T(epoch 초, 깨운 시각)가 그보다
# 늦으면 T 다. 그때 흔적 칸은 그대로 가장 늦은 흔적이고 근거 줄에 "기준 시각" 이 나온다.
# 시계 차이 허용 오차는 300초다: mtime 이 지금과 지금+300 사이인 흔적은 지금으로 깎아 쓰고, 그보다 늦은 흔적은 판정에서 뺀다.
#   WORKING  기준 시각이 --idle-min 분(기본 15) 안이다
#   STALLED  흔적이 모두 --idle-min 분 넘게 그대로다(정체. --after 를 주면 그 시각부터도). 살아 있는 프로세스나 기다림 루프가 있어도 정체다
#   UNKNOWN  그 id 의 기록이 없거나, 판정할 흔적이 없다(모두 지금+300 보다 미래). 분과 흔적 자리는 -, 이유는 근거 줄
#   근거 줄(판정을 바꾸지 않는다): 가장 늦은 흔적 <시각> <경로> / 기준 시각 <시각> (--after) / 기록 <경로> /
#     기록이 없다: <경로 꼴> / 판정할 흔적이 없다(...) /
#     출력 파일 <n>개, 가장 늦은 것 <시각> <경로> 또는 출력 파일을 찾지 못했다 / 경로가 없다: <--path> /
#     프로세스 <pid> <경과> <명령>(--path 를 인자에 담은 살아 있는 프로세스, 이 스크립트는 뺀다) /
#     셸 PID <pid> (<shell id>) 살아 있음|끝남|판정 불가(재사용 가능)|판정 불가(다른 사용자)(OpenCode 만. 기록의 background
#     셸 도구가 state.metadata.pid 에 적은 정수 pid. 살아 있음은 그 기록의 메시지 시각 뒤에 떴고 ps 의 args 에 그 항목의
#     state.input.command 앞 40자가 그대로 있는 프로세스, 그 밖의 살아 있는 것은 재사용 가능, kill -0 이 안 되는데 ps 에 있으면
#     다른 사용자) /
#     API 오류 <error> <첫 줄>(기록의 마지막 assistant 기록이 API 오류 표식 isApiErrorMessage 일 때) /
#     미래 시각 흔적 <시각> <경로>(지금+300 보다 늦어 판정에서 뺀 흔적) /
#     깨움 뒤 응답 <시각> / 깨움 뒤 응답 없음 / 깨움 뒤 응답 판정 불가(<이유>)(--after 를 줄 때만. 응답은 기록의 type
#     assistant 줄 가운데 timestamp 가 --after 이후인 마지막 것. timestamp 는 줄마다 해석한다. 응답이 없는데 timestamp 를
#     읽지 못한 assistant 기록(없음 포함)이 있거나 기록을 읽지 못하면 판정 불가다. 하네스는 SendMessage 도 기록에
#     type user 줄로 남기므로 기록 mtime 으로는 반응을 가리지 못한다)
#   --wait 는 --interval 초(기본 60)마다 다시 판정해 STALLED 나 UNKNOWN 이 되면 그 판정을 내고 끝난다. WORKING 동안은 내지 않는다.
#   --check-min 분을 주면 감시를 건 때부터 그 분이 지났을 때 WORKING 이어도 판정과 근거 줄 "보고 확인 <분>분 경과" 를 내고 끝난다.
#   --after 가 지금과 지금+300 사이면 지금으로 깎는다.
#   인자 오류: 숫자만인 id(이슈 번호 꼴), - 로 시작하는 id, 6자리 안의 양의 정수가 아닌 --idle-min, --interval, --check-min,
#     12자리 안의 양의 정수가 아닌 --after, 지금+300 보다 늦은 --after, --wait 없는 --interval, --check-min,
#     이슈 번호, --repo, --claim, --release, --peers, --where 와 섞기,
#     남은 인자(경로가 여럿이면 경로마다 --path 를 붙인다),
#     --agent 없는 --path, --idle-min, --after, --wait, --interval, --check-min
#
# 근거: ~/.claude/sessions/<pid>.json(살아 있는 세션 -- pid 와 procStart 로 확인), 그 세션 기록
# ~/.claude/projects/*/<sessionId>.jsonl 의 cwd, 사람 지시, git worktree, 브랜치, gh 의 열린 PR.
# 세션 파일의 cwd 는 기동 디렉터리라 worktree 로 옮겨 간 세션을 가리지 못한다 -- 그래서 기록의 cwd 를 본다.
# claim 은 ${AGENT_DISPATCH_STATE_DIR:-$CFG/agent-dispatch}/claims 에 둔다.
#
# OMP 는 PI_SESSION_FILE 의 절대경로 부모 header 와 PI_SESSION_ID 를 확인한 뒤 ${PI_SESSION_FILE%.jsonl}/<agent id>.jsonl 을 읽는다
# (없으면 부모 기록 옆의 <agent id>.jsonl). OMP 는 하위 agent 의 첫 응답 때 기록을 만드니, --wait 는 기록이 없거나 header 를 쓰는 중이면
# 감시를 건 때부터 --idle-min 분까지 기다리고 그래도 없으면 UNKNOWN 으로 끝난다.
# 값이 비거나 불일치하면 OMP UNKNOWN 이고 다른 하네스로 넘기지 않는다. 자기 claim 은 live PID/procStart 와
# `omp session lease --json -- <PI_SESSION_ID>` 로 확인하고, 다른 OMP 는 claim 과 lease 확인 가능한 범위만 본다.
# 되풀이는 호출별로 센다. 호출은 도구와 인자 전체(의도 i 와 timeout 은 뺀다)이고 그대로 견준다. 같은 실패(종류와 본문)가 세 번 이어지면
#   판정이 NONCONVERGENT 이고, 두 번이면 근거 줄 PREMISE_REQUIRED 다. 같은 호출의 성공이나 다른 실패, 재개만 횟수를 지운다. 백그라운드 job 의
#   결과는 띄운 호출에 더한다. OMP 가 돌리지 않은 호출은 세지 않되, 출력 한도로 잘린 호출은 실패로 센다.
#   본문에서는 실행마다 바뀌는 것(소요 시간, 시각, UUID, (pid N), local:// 류 주소, /tmp 와 /var/tmp 아래 경로의 무작위 이름)만 지우고
#   견준다. 나머지 경로와 통과/실패 개수는 남긴다.
#   edit 과 write 는 고치려는 파일마다 함께 센다. 내용과 실패 본문은 견주지 않고, 둘 가운데 하나라도 그 파일을 고치면(일부만
#   고쳐도) 횟수를 지운다. 한 호출이 여러 파일을 고치면 파일마다 가른다.
#   edit 의 input 에서 파일 머리줄을 읽지 못하면 인자 전체로 센다.
# 근거 줄 "요청 <n>, 실패 <도구> <실패>/<호출>, ..." 은 마지막 재개 뒤의 요청 수와, 결과가 난 호출 가운데 실패한 수다. 실패가 없는 도구는 뺀다.
#   백그라운드 job 의 결과는 띄운 도구에 더한다. 문턱이 없고 이 줄만으로 --wait 를 끝내지 않는다.
# NONCONVERGENT, API 오류, OMP budget notice(예산 알림), OMP budget stop(예산 강제 중단)이 있으면 --wait 는 판정과 근거를 내고 끝난다.
#   --after 를 주면 그 앞의 것은 "(--after 앞)" 을 붙인 근거 줄로만 남는다. agent 프로세스를 자동으로 죽이지 않는다.
# 하네스 판별: $$ 에서 조상으로 올라가며 먼저 나오는 것 -- 세션 파일 $CFG/sessions/<pid>.json 이 있는 pid 면 Claude Code,
# 실행 파일 이름(comm)이 opencode 인 pid 면 OpenCode 다. 둘 다 없으면 Claude Code 로 돈다(/proc 를 읽고, 없으면 ps).
# IN_FLIGHT_HARNESS=omp|claude|opencode 는 하네스를 고정한다(조상은 그 하네스의 것만 찾는다; claude 선택은 PI 변수보다 우선한다).
# Claude Code 로 판별되면 OpenCode 기록을 읽지 않는다. OpenCode 에서는 opencode-state.py 가
# ${XDG_DATA_HOME:-~/.local/share}/opencode/opencode.db 를 읽기 전용으로 읽는다:
#   판정, --peers 는 Claude Code 세션과 함께 살아 있는 최상위 OpenCode 세션(가장 오래된 opencode 프로세스가 뜬 뒤에
#   갱신됐고 보관되지 않은 것, $OPENCODE_SESSION_ID 는 뺀다)을 본다. 이름은 세션 id 에 마지막 idle 을 붙인 것이다.
#   --agent <ses_...> 의 기록은 그 세션이고(근거 줄 "기록 <db>#<id>", 흔적은 마지막 메시지 시각), task 출력은 그 기록의
#   background 셸 도구의 state.metadata/title 값 가운데 통째로 sh_ id 인 것의 .../opencode/shell/<키>/<id>.out 이다
#   (근거 줄 "출력 마지막 줄 <글>"). 그 셸 도구의 state.metadata.pid 가 1 보다 큰 정수면 pid 마다 근거 줄
#   "셸 PID <pid> (<shell id>) <상태>" 를 낸다(정체한 agent 를 바꿀 때 멈출 프로세스는 살아 있음뿐이다).
#   DB, 쓰는 열, python3 가 없으면 --agent 는 "UNKNOWN <id> - -" 와 "OpenCode 기록을 읽지 못했다(<이유>)", 판정과 --peers 는 exit 2
#   (ps 로 opencode 프로세스를 못 읽거나 ps 에 opencode 가 없어도 exit 2). 메시지 행이 없는 세션은 근거가 되지 않고(--agent 는 "기록 없음"), 아는 type 이
#   없거나 메시지를 읽지 못한(깊은 중첩 JSON 등) 세션은 그 세션만 판정 불가다(판정 MAYBE, --peers "기록 판정 불가",
#   --agent UNKNOWN).
#   --claim 은 가장 가까운 opencode 조상의 pid, procStart 에 sessionId $OPENCODE_SESSION_ID(없으면 -), name - 를 적고,
#   자기 claim 은 그 sessionId 로 가린다. --where 는 스킬 루트 ~/.claude/skills, ${XDG_CONFIG_HOME:-~/.config}/opencode/skills,
#   ~/.agents/skills 의 agent-dispatch symlink 대상을 설치본으로 본다(INSTALLED opencode:<루트> - <대상>, python3 없이 돈다).
# 헤더 규칙: 도움말(-h)은 2행부터 첫 비주석 줄 직전까지 낸다 -- 헤더 안에 빈 줄이나 비주석 줄을 두면 거기서 끊긴다.
# 필요한 것: bash 4+, jq, git, gh(--agent 는 jq 만). OpenCode 에서는 python3(sqlite3 모듈)도(--where 는 빼고).
[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0" "$@"
set -euo pipefail

die() { echo "in-flight: $*" >&2; exit 2; }
usage() { awk 'NR >= 2 { if ($0 !~ /^#/) exit; print }' "$0" | sed 's/^# \{0,1\}//'; }

CFG=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
SESS=$CFG/sessions
PROJ=$CFG/projects
CLAIMS=${AGENT_DISPATCH_STATE_DIR:-$CFG/agent-dispatch}/claims
TAIL=${IN_FLIGHT_TAIL:-600}   # 세션 기록에서 "최근"으로 볼 줄 수
OC_DATA=${XDG_DATA_HOME:-$HOME/.local/share}/opencode

# proc_info <pid> -- 그 프로세스의 ppid, comm, start(/proc 의 starttime, /proc 가 없으면 -)를 채운다
proc_info() {
  local s f
  if [ -r "/proc/$1/stat" ]; then
    read -r s < "/proc/$1/stat" && read -r comm < "/proc/$1/comm" || return 1
    read -r -a f <<<"${s##*') '}"
    ppid=${f[1]} start=${f[19]}
  else
    read -r ppid comm < <(ps -o ppid=,comm= -p "$1" 2>/dev/null) || return 1
    start=-
  fi
}
# 하네스 판별(머리 주석). HARNESS 와 그 하네스의 조상 pid 를 채운다: self_pid(Claude Code 세션), oc_pid/oc_start(opencode)
detect_harness() {
  local want=${IN_FLIGHT_HARNESS:-} p=$$ ppid comm start
  case $want in ''|claude|opencode|omp) ;; *) die "IN_FLIGHT_HARNESS 는 claude, opencode, omp 다: '$want'" ;; esac
  HARNESS=${want:-claude} self_pid= oc_pid= oc_start=- omp_pid= omp_start=- omp_error=
  if [ -n "${PI_SESSION_ID:-}${PI_SESSION_FILE:-}${PI_TOOL_CALL_ID:-}" ] && [ "$want" != claude ] && [ "$want" != opencode ]; then HARNESS=omp; fi
  while [ -n "$p" ] && [ "$p" -gt 1 ]; do
    if [ "$want" != opencode ] && [ "$want" != omp ] && [ -f "$SESS/$p.json" ]; then HARNESS=claude self_pid=$p; return 0; fi
    proc_info "$p" || return 0
    if [ "$want" != claude ] && [ "$want" != omp ] && [ "${comm##*/}" = opencode ]; then HARNESS=opencode oc_pid=$p oc_start=$start; return 0; fi
    if [ "$want" != claude ] && [ "$want" != opencode ] && [ "${comm##*/}" = omp ]; then HARNESS=omp omp_pid=$p omp_start=$start; return 0; fi
    p=$ppid
  done
}
oc_helper() { python3 -I "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)/opencode-state.py" "$@"; }
omp_helper() { python3 -I "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)/omp-state.py" "$@"; }
omp_identity() {
  if [ -z "${PI_SESSION_FILE:-}" ]; then omp_error='PI_SESSION_FILE 이 비어 파일 감시를 지원하지 않는다'; return 1; fi
  [ -n "${PI_SESSION_ID:-}" ] || { omp_error='PI_SESSION_ID 가 비어 있다'; return 1; }
  omp_session=$(omp_helper identity "$PI_SESSION_FILE" "$PI_SESSION_ID" 2>&1) || { omp_error=${omp_session:-세션 header 를 읽지 못했다}; return 1; }
  [ -n "$omp_pid" ] || { omp_error='이 프로세스의 omp 조상을 찾지 못했다'; return 1; }
}

mode=check repo=
has_agent=0 agent= paths=() idle_min=15 after=0 wait_mode=0 interval=60 interval_given=0 check_min=60 check_given=0 agent_only=
while [ $# -gt 0 ]; do
  case $1 in
    --repo) [ -n "${2:-}" ] || die "$1 에 값을 줘라"; repo=$2; shift 2 ;;
    --agent|--path|--idle-min|--after|--interval|--check-min)
      [ $# -ge 2 ] || die "$1 에 값을 줘라"
      case $1 in
        --agent) has_agent=1 agent=$2 ;;
        --path) paths+=("$2") agent_only=$1 ;;
        --idle-min) idle_min=$2 agent_only=$1 ;;
        --after) [[ $2 =~ ^[1-9][0-9]{0,11}$ ]] || die "--after 는 12자리 안의 양의 정수(epoch 초)다: '$2'"; after=$2 agent_only=$1 ;;
        --interval) interval=$2 interval_given=1 agent_only=$1 ;;
        --check-min) check_min=$2 check_given=1 agent_only=$1 ;;
      esac
      shift 2 ;;
    --wait) wait_mode=1 agent_only=$1; shift ;;
    --claim) mode=claim; shift ;;
    --release) mode=release; shift ;;
    --peers) mode=peers; shift ;;
    --where) mode=where; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) die "모르는 옵션: $1" ;;
    *) break ;;
  esac
done
detect_harness

# ---- --agent: 서브에이전트가 정체했는가. git, gh 없이 돈다 ----
# 흔적 행은 "<mtime 초> <경로>" 다. GNU stat 은 -c, BSD(macOS) stat 은 -f 를 쓴다
if stat -c %Y / >/dev/null 2>&1; then stat_opt=-c stat_fmt='%Y %n'; else stat_opt=-f stat_fmt='%m %N'; fi
CLOCK_SKEW=300   # 시계 차이 허용 오차(초)
latest_row() { sort -n -k1,1 | tail -n 1; }
stat_rows() { [ $# = 0 ] || stat "$stat_opt" "$stat_fmt" "$@" 2>/dev/null || true; }
# 흔적 행을 지금($1) 기준의 도메인 값으로 바꾼다: 허용 오차 안의 미래는 지금으로 깎고, 그보다 늦은 행은 앞에 "F " 를 단다
clamp_rows() {
  awk -v now="$1" -v skew="$CLOCK_SKEW" 'function flush() { if (have) print out; have = 0 }
    NF == 0 { next }
    !($1 ~ /^[0-9]+$/ && NF >= 2) { if (have) out = out "\\n" $0; next }
    { flush(); have = 1
      if ($1 > now + skew) out = "F " $0
      else if ($1 > now) out = now substr($0, length($1) + 1)
      else out = $0 }
    END { flush() }'
}
usable_rows() { awk 'NF && $1 != "F"'; }
fmt_time() { jq -rn --argjson t "$1" '$t | strflocaltime("%Y-%m-%d %H:%M")'; }
verdict_for_age() { if [ "$1" -lt $(( idle_min * 60 )) ]; then echo WORKING; else echo STALLED; fi; }

# 하네스는 백그라운드 실행마다 기록에 "Output is being written to: <task 출력>.output" 을 남긴다. 있는 파일만 낸다
task_outputs() {
  { grep -oE 'Output is being written to: [^"[:space:]\\]+\.output' "$1" || true; } \
    | sed 's/^Output is being written to: //' | sort -u \
    | while IFS= read -r o; do if [ -f "$o" ]; then printf '%s\n' "$o"; fi; done
}
# --path 아래 파일의 흔적 행(의존성, git 내부는 빼고)
path_rows() {
  local p q
  for p in ${paths[@]+"${paths[@]}"}; do
    [ -e "$p" ] || continue
    case $p in /*) q=$p ;; *) q=./$p ;; esac
    find "$q" \( -name node_modules -o -name .git \) -prune -o -type f -print0 2>/dev/null | xargs -0 stat "$stat_opt" "$stat_fmt" 2>/dev/null || true
  done
}
# --path 를 인자에 담은 살아 있는 프로세스. 감시(이 스크립트) 자신은 뺀다
procs_on_paths() {
  [ ${#paths[@]} -gt 0 ] || return 0
  ps -ax -o pid=,etime=,args= 2>/dev/null | IF_PATHS=$(printf '%s\n' ${paths[@]+"${paths[@]}"}) awk -v self="${0##*/}" '
    function names(s, p,   i, c) {
      while ((i = index(s, p)) > 0) {
        c = substr(s, i + length(p), 1)
        if (c !~ /[A-Za-z0-9._-]/) return 1
        s = substr(s, i + 1)
      }
      return 0
    }
    BEGIN { n = split(ENVIRON["IF_PATHS"], P, "\n") }
    index($0, self) { next }
    {
      for (i = 1; i <= n; i++) if (P[i] != "" && names($0, P[i])) {
        args = $0; sub(/^ *[0-9]+ +[^ ]+ +/, "", args)
        print "프로세스 " $1 " " $2 " " args; next
      }
    }' || true
}
# 기록 끝의 마지막 assistant 기록이 API 오류 표식(isApiErrorMessage)이면 "<error> <첫 줄>"
api_error() {
  tail -n 200 "$1" | jq -R -n -r '[inputs | fromjson? | select(.type == "assistant")] | last
    | select(. != null and .isApiErrorMessage == true)
    | "\(.error // "-") \(.message.content | if type == "array" then (map(.text? // empty) | join(" ")) else tostring end | split("\n")[0])"' \
    2>/dev/null || true
}
# 하네스는 SendMessage 도 그 agent 의 기록에 type user 줄로 남긴다. 그래서 깨운 뒤의 반응은 기록 mtime 이 아니라
# assistant 기록의 timestamp(ISO 8601 UTC, 밀리초가 붙을 수 있다)로 본다. timestamp 는 줄마다 해석한다.
# 출력 "<$2 이후인 마지막 assistant 기록의 epoch 초|-> <timestamp 를 읽지 못한 assistant 기록 수>". 기록을 못 읽으면 exit 0 이 아니다
reply_since() {
  jq -R -n -r --argjson since "$2" '[inputs | fromjson? | objects | select(.type == "assistant") | .timestamp
    | if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?Z$")
      then (sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) else null end] as $ts
    | "\([$ts[] | numbers | select(. >= $since)] | last // "-") \([$ts[] | nulls] | length)"' "$1"
}

# 기록에서 판정 재료를 모은다: rec(기록), rec_row(기록 자체의 흔적 행), outs(task 출력), err(API 오류),
# reply(깨움 뒤 응답 "<epoch 초|-> <시각을 못 읽은 assistant 수>", 못 읽으면 빈 값). 기록이 없거나 못 읽으면 UNKNOWN 을 내고 exit 1
claude_record() {
  local o
  rec=$(find "$PROJ" -mindepth 4 -maxdepth 4 -path "*/subagents/agent-$agent.jsonl" -print -quit 2>/dev/null || true)
  if [ -z "$rec" ]; then
    printf 'UNKNOWN %s - -\n    기록이 없다: %s\n' "$agent" "$PROJ/*/*/subagents/agent-$agent.jsonl"
    return 1
  fi
  while IFS= read -r o; do outs+=("$o"); done < <(task_outputs "$rec")
  rec_row=$(stat_rows "$rec") err=$(api_error "$rec")
  [ "$after" = 0 ] || reply=$(reply_since "$rec" "$after") || reply=
}
opencode_record() {
  local res rc=0 k v
  rec=$OC_DATA/opencode.db#$agent
  if command -v python3 >/dev/null 2>&1; then res=$(oc_helper agent "$OC_DATA" "$agent" "$after") || rc=$?
  else res='python3 가 없다' rc=3; fi
  case $rc in
    0) ;;
    4) printf 'UNKNOWN %s - -\n    기록이 없다: %s\n' "$agent" "$rec"; return 1 ;;
    *) printf 'UNKNOWN %s - -\n    OpenCode 기록을 읽지 못했다(%s)\n' "$agent" "${res:-opencode-state.py 가 exit $rc}"; return 1 ;;
  esac
  while IFS=$'\t' read -r k v; do
    case $k in
      empty) rec_note="기록 없음: $rec 에 메시지 행이 없다" ;; last) rec_row="$v $rec" ;; out) outs+=("$v") ;;
      error) err=$v ;; reply) reply=$v ;; pid) shell_pids+=("$v") ;;
    esac
  done <<<"$res"
}

# omp_record -- 못 읽으면 UNKNOWN 블록을 내고 실패한다. 아직 쓰지 않은 기록(기다리면 생길 수 있다)이면 5, 그 밖은 1 이다
omp_record() {
  local res rc=0 k v line
  [ -n "${PI_SESSION_FILE:-}" ] || { printf 'UNKNOWN %s - -\n    PI_SESSION_FILE 이 비어 파일 감시를 지원하지 않는다\n' "$agent"; return 1; }
  res=$(omp_helper agent "$PI_SESSION_FILE" "$agent" "$after" "${PI_SESSION_ID:-}" 2>&1) || rc=$?
  if [ "$rc" != 0 ]; then printf 'UNKNOWN %s - -\n    OMP 기록을 읽지 못했다(%s)\n' "$agent" "${res:-세션 파일 부재 또는 부모/session 불일치}"; [ "$rc" = 5 ] || rc=1; return $rc; fi
  rec="$PI_SESSION_FILE#$agent" rec_row="- $rec"
  while IFS= read -r line; do
    IFS=$'\t' read -r k v _ <<< "$line"
    case $k in
      rec) rec=$v ;;
      last) [ "$v" = - ] || rec_row="$v $rec" ;;
      reply) IFS=$'\t' read -r _ t n _ <<< "$line"; reply="$t $n" ;;
      api) err=$(printf '%s' "${line#*$'\t'}" | tr '\t' ' ') ;;
      premise) rec_note="PREMISE_REQUIRED ${line#*$'\t'}" ;;
      nonconvergent) rec_note="NONCONVERGENT ${line#*$'\t'}" ;;
      budget) omp_notice=${line#*$'\t'} ;;
      stop) omp_stop=${line#*$'\t'} ;;
      load) omp_load=${line#*$'\t'} ;;
      wake) wake=" $v " ;;
    esac
  done <<< "$res"
  case $rec_note in NONCONVERGENT*)
    case $wake in
      *' nonconvergent '*) rec_note+=" -- 같은 실패 두 번에 전제 점검, 이 판정에서 오케스트레이터가 확인; 중단하지 않음" ;;
      *) rec_note+=$omp_told ;;
    esac ;;
  esac
  case $wake in *' api '*) ;; *) err=${err:+$err$omp_told} ;; esac
  case $wake in *' budget '*) ;; *) omp_notice=${omp_notice:+$omp_notice$omp_told} ;; esac
  case $wake in *' stop '*) ;; *) omp_stop=${omp_stop:+$omp_stop$omp_told} ;; esac
}
# shell_pid_state <pid> <기록의 메시지 시각 epoch 초|-> [<기록된 명령>] -- 기록의 셸 pid 가 지금 어떤가. 그 시각 뒤에 떴고
# args 에 기록된 명령의 앞 40자가 그대로 있는 살아 있는 프로세스만 살아 있음이다(pid 는 재사용된다. 셸이 끝난 뒤 그 pid 를 받은
# 새 프로세스도 기록 뒤에 뜨니 명령으로 가린다). 뜬 시각은 ps 의 etime 을 읽은 뒤의 지금에서 빼고, etime 이 초 단위라 1초 늦게 잡는다
shell_pid_state() {
  local e s m=0
  if ! kill -0 "$1" 2>/dev/null; then
    if [ -n "$(ps -o pid= -p "$1" 2>/dev/null)" ]; then echo '판정 불가(다른 사용자)'; else echo 끝남; fi
    return 0
  fi
  e=$(ps -o etime= -p "$1" 2>/dev/null)
  [ -n "$e" ] || { echo 끝남; return 0; }
  s=$(awk -v e="$e" -v now="$(date +%s)" 'BEGIN { gsub(/ /, "", e); d = 0; if (index(e, "-")) { split(e, x, "-"); d = x[1]; e = x[2] }
    m = split(e, t, ":"); print now - (t[m] + 60 * t[m - 1] + (m == 3 ? 3600 * t[1] : 0) + 86400 * d) + 1 }')
  [ -z "${3-}" ] || case $(ps -ww -o args= -p "$1" 2>/dev/null) in *"${3:0:40}"*) m=1 ;; esac
  if [ "$m" = 1 ] && [ "$2" != - ] && [ "$s" -ge "$2" ]; then echo 살아 있음; else echo '판정 불가(재사용 가능)'; fi
}

# judge_agent -- 판정 블록을 낸다. --wait 를 끝낼 OMP 사건(되풀이, 예산, API 오류. --after 를 주면 그 뒤의 것만)이 있으면 10,
# 하위 OMP 기록을 아직 쓰지 않았으면 11 을 돌려준다
judge_agent() {
  local omp_notice= omp_stop= omp_load= wake= omp_told=' (--after 앞)'
  local rec rec_row= rec_note= err= reply= now out_rows rows row t latest base age verdict mins o p n c
  local -a outs=() ev=() shell_pids=()
  now=$(date +%s)
  case $HARNESS in opencode) opencode_record || return 0 ;; omp) omp_record || return $(( $? == 5 ? 11 : 0 )) ;; *) claude_record || return 0 ;; esac
  out_rows=$(stat_rows ${outs[@]+"${outs[@]}"} | clamp_rows "$now")
  rows=$({ printf '%s\n' "$rec_row"; path_rows; } | clamp_rows "$now"; printf '%s\n' "$out_rows")
  row=$(printf '%s\n' "$rows" | usable_rows | latest_row)
  if [ -z "$row" ]; then
    verdict=UNKNOWN mins=- latest=-
    ev+=("판정할 흔적이 없다(지금보다 ${CLOCK_SKEW}초 넘게 미래인 흔적은 뺀다)")
  else
    read -r t latest <<<"$row"
    base=$t
    [ "$after" -le "$t" ] || base=$after
    age=$(( now - base ))
    verdict=$(verdict_for_age "$age") mins=$(( age / 60 ))
    ev+=("가장 늦은 흔적 $(fmt_time "$t") $latest")
    [ "$base" = "$t" ] || ev+=("기준 시각 $(fmt_time "$base") (--after)")
  fi
  ev+=("기록 $rec")
  [ -z "$rec_note" ] || ev+=("$rec_note")
  [ -z "$omp_load" ] || ev+=("$omp_load")
  if [ ${#outs[@]} = 0 ]; then ev+=("출력 파일을 찾지 못했다")
  else
    row=$(printf '%s\n' "$out_rows" | usable_rows | latest_row)
    if [ -z "$row" ]; then ev+=("출력 파일 ${#outs[@]}개")
    else
      read -r t o <<<"$row"; ev+=("출력 파일 ${#outs[@]}개, 가장 늦은 것 $(fmt_time "$t") $o")
      [ "$HARNESS" != opencode ] || ev+=("출력 마지막 줄 $(tail -n 1 -- "$o" 2>/dev/null)")
    fi
  fi
  while read -r _ t o; do ev+=("미래 시각 흔적 $(fmt_time "$t") $o"); done < <(printf '%s\n' "$rows" | awk '$1 == "F"')
  for p in ${paths[@]+"${paths[@]}"}; do [ -e "$p" ] || ev+=("경로가 없다: $p"); done
  for p in ${shell_pids[@]+"${shell_pids[@]}"}; do
    read -r n o t c <<<"$p"
    ev+=("셸 PID $n ($o) $(shell_pid_state "$n" "$t" "$c")")
  done
  while IFS= read -r p; do ev+=("$p"); done < <(procs_on_paths)
  [ -z "$err" ] || ev+=("API 오류 $err")
  [ -z "$omp_notice" ] || ev+=("OMP budget notice $omp_notice")
  [ -z "$omp_stop" ] || ev+=("OMP budget stop $omp_stop")
  if [ "$after" != 0 ]; then
    read -r t n <<<"$reply"
    if [ -z "$t" ]; then ev+=("깨움 뒤 응답 판정 불가(기록을 읽지 못했다)")
    elif [ "$t" != - ]; then ev+=("깨움 뒤 응답 $(fmt_time "$t")")
    elif [ "$n" != 0 ]; then ev+=("깨움 뒤 응답 판정 불가(timestamp 를 읽지 못한 assistant 기록 ${n}개)")
    else ev+=("깨움 뒤 응답 없음"); fi
  fi

  case $wake in *' nonconvergent '*) verdict=NONCONVERGENT ;; esac
  printf '%s %s %s %s\n' "$verdict" "$agent" "$mins" "$latest"
  printf '    %s\n' ${ev[@]+"${ev[@]}"}
  [ -z "${wake// /}" ] || return 10
}

# stopped_at [인자...] -- 옵션 읽기가 멈춘 첫 인자를 짚는 글. 남은 인자가 없으면 비어 있다
stopped_at() { [ $# = 0 ] || printf " -- 남은 인자 '%s' 에서 옵션 읽기를 멈췄다(경로가 여럿이면 경로마다 --path 를 붙인다)" "$1"; }
if [ $has_agent = 1 ]; then
  [ $# = 0 ] || die "--agent 는 이슈 번호나 남은 인자를 받지 않는다$(stopped_at "$@")"
  [ "$mode" = check ] || die "--agent 는 --$mode 와 함께 쓰지 않는다"
  [ -z "$repo" ] || die "--agent 는 --repo 와 함께 쓰지 않는다"
  [[ $agent =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]] && ! [[ $agent =~ ^[0-9]+$ ]] \
    || die "--agent 에는 agent id 를 준다(이슈 번호 꼴도, - 로 시작하는 옵션도 아니다): '$agent'"
  for v in "$idle_min" "$interval"; do [[ $v =~ ^[1-9][0-9]{0,5}$ ]] || die "--idle-min, --interval 은 6자리 안의 양의 정수다: '$v'"; done
  [[ $check_min =~ ^[1-9][0-9]{0,5}$ ]] || die "--check-min 은 6자리 안의 양의 정수다: '$check_min'"
  now=$(date +%s)
  [ "$after" -le $(( now + CLOCK_SKEW )) ] || die "--after 가 지금보다 ${CLOCK_SKEW}초 넘게 늦다: $after"
  [ "$after" -le "$now" ] || after=$now
  [ $interval_given = 0 ] || [ $wait_mode = 1 ] || die "--interval 은 --wait 와 함께 쓴다"
  [ $check_given = 0 ] || [ $wait_mode = 1 ] || die "--check-min 은 --wait 와 함께 쓴다"
  command -v jq >/dev/null || die "jq 가 필요하다"
  check_at=$(( now + check_min * 60 ))
  record_by=$(( now + idle_min * 60 ))
  while :; do
    woken=0 pause=$interval
    block=$(judge_agent) || woken=$?
    if [ $woken = 11 ]; then left=$(( record_by - $(date +%s) )); [ $left -ge "$pause" ] || pause=$left; fi
    if [ $wait_mode = 0 ] || [ $woken = 10 ] || [ "$pause" -le 0 ] || { [ $woken != 11 ] && [ "${block%% *}" != WORKING ]; }; then
      printf '%s\n' "$block"; exit 0
    fi
    if [ $check_given = 1 ]; then
      left=$(( check_at - $(date +%s) ))
      if [ $left -le 0 ]; then printf '%s\n    보고 확인 %s분 경과\n' "$block" "$check_min"; exit 0; fi
      [ $left -ge "$pause" ] || pause=$left
    fi
    sleep "$pause"
  done
fi
[ -z "$agent_only" ] || die "$agent_only 는 --agent 와 함께 쓴다$(stopped_at "$@")"

# --where: 이슈, repo, gh, jq 에 기대지 않는 점검이라 다른 검사보다 앞에서 끝낸다
if [ "$mode" = where ]; then
  [ $# = 0 ] && [ -z "$repo" ] || die "--where 는 인자를 받지 않는다: $*"
  D=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
  shopt -s dotglob
  tree_files() { # <루트> [상대 디렉터리/] -- 루트 아래 항목을 "종류 상대경로" 로 줄마다 낸다(숨은 파일 포함). 디렉터리 링크, 깨진 링크는 이름만 낸다
    local f n
    for f in "$1/${2:-}"*; do
      [ -e "$f" ] || [ -L "$f" ] || continue
      n=${f#"$1/"}
      if [ -L "$f" ] && [ -d "$f" ]; then echo "dirlink $n"
      elif [ -d "$f" ]; then tree_files "$1" "$n/"
      elif [ -f "$f" ]; then echo "file $n"
      else echo "other $n"
      fi
    done
  }
  same_tree() { # <디렉터리> <디렉터리> -- 항목 목록이 같고 일반 파일마다 내용이 같다
    local list kind f; list=$(tree_files "$1")
    [ "$list" = "$(tree_files "$2")" ] || return 1
    while read -r kind f; do [ "$kind" != file ] || cmp -s "$1/$f" "$2/$f" || return 1; done <<<"$list"
  }
  if [ "$HARNESS" = opencode ] || [ "$HARNESS" = omp ]; then
    where=copy verdict=NONE installed=()
    for r in "$HOME/.claude/skills" "${XDG_CONFIG_HOME:-$HOME/.config}/opencode/skills" "$HOME/.agents/skills"; do
      [ -L "$r/agent-dispatch" ] || continue
      P=$(CDPATH= cd -- "$r/agent-dispatch" 2>/dev/null && pwd -P) || continue
      installed+=("INSTALLED $HARNESS:$r - $P")
      if [ "$P" = "$D" ]; then where=plugin verdict=PLUGIN
      else case $verdict in PLUGIN|SAME) ;; *) if same_tree "$D" "$P"; then verdict=SAME; else verdict=STALE; fi ;; esac
      fi
    done
    echo "WHERE $where $D"
    [ ${#installed[@]} = 0 ] || printf '%s\n' ${installed[@]+"${installed[@]}"}
    echo "VERDICT $verdict"
    exit 0
  fi
  entries= verdict=
  if [ ! -f "$CFG/plugins/installed_plugins.json" ]; then verdict=NONE
  elif ! command -v jq >/dev/null 2>&1; then verdict=UNKNOWN
  elif entries=$(jq -r '(.plugins // {}) | to_entries[] | select(.key | startswith("agent-dispatch@"))
                        | .key as $k | .value[] | "\($k)\u001f\(.version // "")\u001f\(.installPath // "")"' \
                      "$CFG/plugins/installed_plugins.json" 2>/dev/null); then
    [ -n "$entries" ] || verdict=NONE
  else entries= verdict=UNKNOWN
  fi
  where=copy
  if [ -z "$verdict" ]; then
    verdict=STALE
    # 구분자는 공백류가 아닌 \037 이라야 빈 version 이나 installPath 가 칸을 밀지 않는다
    while IFS=$'\037' read -r k v ip; do
      [ -n "$ip" ] || continue
      P=$(CDPATH= cd -- "$ip/skills/agent-dispatch" 2>/dev/null && pwd -P) || continue
      if [ "$P" = "$D" ]; then where=plugin verdict=PLUGIN; break; fi
      [ "$verdict" = SAME ] || ! same_tree "$D" "$P" || verdict=SAME
    done <<<"$entries"
  fi
  echo "WHERE $where $D"
  [ -z "$entries" ] || while IFS=$'\037' read -r k v ip; do echo "INSTALLED $k ${v:--} $ip"; done <<<"$entries"
  echo "VERDICT $verdict"
  exit 0
fi

if [ "$mode" = peers ]; then [ $# = 0 ] || die "--peers 는 이슈 번호를 받지 않는다: $*"
else [ $# -gt 0 ] || { usage >&2; exit 2; }; fi
for n; do [[ $n =~ ^[0-9]+$ ]] || die "이슈 번호가 아니다: $n"; done
command -v jq >/dev/null || die "jq 가 필요하다"
named=$repo
[ -n "$repo" ] || repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner) || die "--repo 를 줘라"
slug=$repo; [[ $repo == */*/* ]] && slug=${repo#*/}
slug=$(printf '%s' "$slug" | tr 'A-Z' 'a-z')
key=${slug//\//_}

# 프로세스가 살아 있고, 세션 파일을 쓴 그 프로세스인가(pid 재사용 배제 -- /proc 가 있을 때만 starttime 대조)
alive() {
  kill -0 "$1" 2>/dev/null || return 1
  [ "$2" != - ] && [ -r "/proc/$1/stat" ] || return 0
  [ "$(sed 's/.*) //' "/proc/$1/stat" | awk '{print $20}')" = "$2" ]
}
# saved OMP claim must still belong to the same live executable, not only a live pid
omp_alive() {
  local ppid="" comm="" start=""
  alive "$1" "$2" && proc_info "$1" && [ "${comm##*/}" = omp ]
}

# 이 세션(detect_harness 가 찾은 조상): Claude Code 는 self_pid, OpenCode 는 자기 세션 id(claim 의 sessionId)로 가린다
self_sid=
omp_has_lease() {
  local sid=$2 leases file
  file=$(jq -er .sessionFile "$1" 2>/dev/null) || return 1
  omp_helper identity "$file" "$sid" >/dev/null 2>&1 || return 1
  leases=$(omp session lease --json -- "$sid" 2>/dev/null) || return 1
  jq -e --arg sid "$sid" '.held | type == "array" and index($sid) != null' <<< "$leases" >/dev/null
}
case $HARNESS in opencode) self_sid=${OPENCODE_SESSION_ID:-} ;; omp) self_sid=${PI_SESSION_ID:-} ;; esac
[ "$HARNESS" != omp ] || omp_identity || {
  case $mode in claim|release) die "$omp_error" ;; esac
}

if [ "$mode" = claim ] || [ "$mode" = release ]; then
  if [ "$HARNESS" = omp ]; then [ -n "$omp_pid" ] || die "$omp_error"
  elif [ "$HARNESS" = opencode ]; then [ -n "$oc_pid" ] || die "이 프로세스의 opencode 조상을 찾지 못했다"
  else [ -n "$self_pid" ] || die "이 프로세스의 Claude Code 세션을 찾지 못했다"; fi
  mkdir -p "$CLAIMS"
  for n; do
    f="$CLAIMS/${key}_$n.json"
    if [ "$mode" = claim ]; then
      # 같은 디렉터리의 임시 파일에 쓴 뒤 rename -- 읽는 쪽이 0바이트나 쓰다 만 파일을 보지 않는다.
      # 점으로 시작해 --peers 의 "${key}_*.json" 과 판정의 "${key}_$n.json" 어느 쪽에도 걸리지 않는다.
      [ ! -d "$f" ] || die "표시 자리가 디렉터리다: $f"
      t=$(mktemp "$CLAIMS/.${key}_$n.XXXXXX")
      if [ "$HARNESS" = omp ]; then
        leases=$(omp session lease --json -- "$PI_SESSION_ID") || { rm -f "$t"; die "omp session lease 조회 실패"; }
        jq -e --arg sid "$PI_SESSION_ID" '.held | type == "array" and index($sid) != null' <<< "$leases" >/dev/null || { rm -f "$t"; die "OMP session lease 가 이 세션을 held 로 보지 않는다"; }
        jq -n --argjson pid "$omp_pid" --arg ps "$omp_start" --arg sid "$PI_SESSION_ID" --arg sf "$PI_SESSION_FILE" \
          '{pid: $pid, procStart: $ps, name: ("omp:" + $sid), sessionId: $sid, sessionFile: $sf}' > "$t"
      elif [ "$HARNESS" = opencode ]; then
        jq -n --argjson pid "$oc_pid" --arg ps "$oc_start" --arg sid "${OPENCODE_SESSION_ID:--}" \
          '{pid: $pid, procStart: $ps, name: "-", sessionId: $sid}' > "$t"
      else
        # .pid 가 없는 세션 파일(0바이트, {})은 jq 가 exit 0 으로 빈 claim 이나 pid null 을 낸다 -- -e 와 select 로 막는다
        jq -e 'select(.pid != null) | {pid, procStart: (.procStart // "-"), name, sessionId}' "$SESS/$self_pid.json" > "$t" || { rm -f "$t"; die "세션 파일을 읽지 못해 #$n 을 표시하지 못했다: $SESS/$self_pid.json"; }
      fi
      mv -f "$t" "$f"
      echo "claimed #$n"
    else
      rm -f "$f"; echo "released #$n"
    fi
  done
  exit 0
fi

command -v git >/dev/null || die "git 이 필요하다"
# --repo 가 이 체크아웃의 저장소인가: URL 의 경로 끝이 OWNER/REPO 인 remote 의 이름을 낸다. 없으면 이름이 바뀐 저장소일 수 있어
# remote 마다 URL 의 OWNER/REPO 를 gh 정식 이름으로 풀어 --repo 의 정식 이름과 같은 그 remote 를 낸다. 하나도 없으면 exit 1
repo_remote() {
  local r path want got host=''
  r=$(git remote -v 2>/dev/null | awk -v want="$slug" '{
    u = tolower($2); sub(/\/+$/, "", u); sub(/\.git$/, "", u); i = length(u) - length(want)
    if (i > 0 && substr(u, i + 1) == want && substr(u, i, 1) ~ /[\/:]/ && !f) { f = 1; print $1 }
  }')
  [ -z "$r" ] || { printf '%s\n' "$r"; return 0; }
  want=$(gh repo view "$repo" --json nameWithOwner --jq .nameWithOwner 2>/dev/null) && [ -n "$want" ] || return 1
  [[ $repo != */*/* ]] || host=${repo%%/*}/
  while read -r r path; do
    got=$(gh repo view "$host$path" --json nameWithOwner --jq .nameWithOwner 2>/dev/null </dev/null) || continue
    [ "$got" != "$want" ] || { printf '%s\n' "$r"; return 0; }
  done < <(git remote -v 2>/dev/null | awk '{
    u = $2; sub(/\/+$/, "", u); sub(/\.git$/, "", u)
    if (match(u, /[^\/:@]+\/[^\/:@]+$/) && !seen[$1, u]++) print $1, substr(u, RSTART)
  }')
  return 1
}
if [ -n "$named" ] && [ -n "$(git remote 2>/dev/null || true)" ]; then
  repo_remote >/dev/null || die "--repo $repo 를 가리키는 remote 가 이 체크아웃($PWD)에 없다. $repo 의 체크아웃에서 다시 돌려라(맞는 체크아웃이면 git remote add 로 더한다)"
fi
[ "$mode" = peers ] || git fetch -q --prune origin 2>/dev/null || true

# 살아 있는 다른 세션: 이름, pid, 최근 cwd 목록(세션 파일 .scwd, 기록 .tcwd, 둘을 합친 .cwd), 최근 기록 원문, 사람 지시
# -- 임시 파일에 한 번만 뽑아 둔다
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
names=() pids=() sids=()   # sids: OpenCode 세션의 id(claim 의 sessionId 로 견준다). Claude Code 세션은 빈 값이고 pid 로 견준다
unk=()                     # unk[i]: 기록을 판정하지 못한 OpenCode 세션의 이유(아는 type 이 없다)
for f in "$SESS"/*.json; do
  [ -e "$f" ] || continue
  IFS=$'\t' read -r pid pstart name sid < <(jq -r '[.pid, .procStart, .name, .sessionId] | map(if . == null or . == "" then "-" else . end) | @tsv' "$f") || continue
  [ "$pid" = "$self_pid" ] && continue
  alive "$pid" "$pstart" || continue
  i=${#names[@]}; names+=("$name"); pids+=("$pid"); sids+=("")
  jq -r '.cwd // empty' "$f" > "$tmp/$i.scwd"
  : > "$tmp/$i.tcwd"
  t=$(find "$PROJ" -maxdepth 2 -name "$sid.jsonl" -print -quit 2>/dev/null)
  : > "$tmp/$i.cmd"; : > "$tmp/$i.ask"
  if [ -n "$t" ]; then
    tail -n "$TAIL" "$t" > "$tmp/$i.tail"
    jq -R -r 'fromjson? | .cwd // empty' "$tmp/$i.tail" > "$tmp/$i.tcwd"
    # 그 세션이 돌린 도구 입력(명령, 경로). 도구 결과는 넣지 않는다 -- `git worktree list` 같은 출력이 모든 경로를 담는다
    jq -R -r 'fromjson? | select(.type == "assistant") | .message.content[]? | select(.type == "tool_use") | .input | tostring' \
      "$tmp/$i.tail" > "$tmp/$i.cmd" 2>/dev/null || true
    # 사람이 친 지시만: 사이드체인, 도구 결과, 다른 세션의 메시지, 시스템 알림은 뺀다
    jq -R -r 'fromjson? | select(.type == "user" and (.isSidechain | not))
      | .message.content
      | if type == "string" then . else ([.[]? | select(.type == "text") | .text] | join(" ")) end
      | select(length > 0 and (startswith("<") | not)
               and (test("^(Another Claude session|\\[SYSTEM NOTIFICATION|\\[Subagent hand-back)") | not))' \
      "$t" > "$tmp/$i.ask" 2>/dev/null || true
  fi
  sort -u "$tmp/$i.scwd" "$tmp/$i.tcwd" > "$tmp/$i.cwd"
done
# 살아 있는 opencode 프로세스 가운데 가장 오래된 것이 뜬 시각(epoch 초, etime 의 초 단위를 넉넉히 1초 앞으로). 없으면 빈 값
opencode_since() {
  ps -A -o etime=,comm= 2>/dev/null | awk -v now="$(date +%s)" '{ n = split($2, c, "/") } c[n] == "opencode" {
      e = $1; d = 0; if (index(e, "-")) { split(e, x, "-"); d = x[1]; e = x[2] }
      m = split(e, t, ":"); s = t[m] + 60 * t[m - 1] + (m == 3 ? 3600 * t[1] : 0) + 86400 * d
      if (s > max) max = s; found = 1 }
    END { if (found) print now - max - 1 }'
}
# OpenCode 에서는 살아 있는 최상위 OpenCode 세션도 같은 중간 파일로 더한다(판정 로직은 위와 같다)
# OMP 는 저장된 claim 한정으로만 본다. 전체 세션 directory scan 은 하지 않는다.
for cf in "$CLAIMS/${key}"_*.json; do
  [ -f "$cf" ] || continue
  IFS=$'\t' read -r cpid cstart cname csid cfile < <(jq -r '[.pid, .procStart, .name, (.sessionId | strings // null), .sessionFile] | map(if . == null or . == "" then "-" else . end) | @tsv' "$cf" 2>/dev/null) || continue
  [[ $cname == omp:* ]] || continue
  [ -n "$cpid" ] && [ "$cpid" != - ] && [ "$csid" != "$self_sid" ] || continue
  alive "$cpid" "$cstart" || continue
  omp_alive "$cpid" "$cstart" || continue
  i=${#names[@]}; names+=("$cname"); pids+=("$cpid"); sids+=("$csid")
  : > "$tmp/$i.scwd"; : > "$tmp/$i.tcwd"; : > "$tmp/$i.cwd"; : > "$tmp/$i.cmd"; : > "$tmp/$i.ask"
  omp_has_lease "$cf" "$csid" || unk[i]='OMP session lease 확인 불가'
done
if [ "$HARNESS" = opencode ]; then
  command -v python3 >/dev/null 2>&1 || die "OpenCode 기록을 읽지 못했다(python3 가 없다)"
  since=$(opencode_since) || die "살아 있는 opencode 프로세스를 읽지 못했다(ps -A -o etime=,comm= 가 실패했다)"
  [ -n "$since" ] || die "살아 있는 opencode 프로세스를 읽지 못했다(ps -A -o etime=,comm= 에 opencode 가 없다)"
  oc=$(oc_helper sessions "$OC_DATA" "$tmp" "${#names[@]}" "${since:--}" "$TAIL" "${self_sid:--}") \
    || die "OpenCode 기록을 읽지 못했다(${oc:-opencode-state.py 가 실패했다})"
  while IFS=$'\t' read -r name sid why; do
    [ -n "$sid" ] || continue
    i=${#names[@]}; names+=("$name"); pids+=(-); sids+=("$sid"); unk[i]=$why
    sort -u "$tmp/$i.scwd" "$tmp/$i.tcwd" > "$tmp/$i.cwd"
  done <<<"$oc"
fi

# $1 파일에 경로 $2 와 같거나 그 아래인 줄이 있나(1193-deps 와 1193-deps-main 을 가른다)
has_path() { awk -v p="$2" '$0 == p || index($0, p "/") == 1 { f = 1 } END { exit !f }' "$1"; }
# $1 파일에 경로 $2 가 이름이 끝나는 자리에서 나오나(뒤가 이름 글자가 아니다)
mentions_path() {
  awk -v p="$2" '{
    s = $0
    while ((i = index(s, p)) > 0) {
      c = substr(s, i + length(p), 1)
      if (c !~ /[A-Za-z0-9._-]/) { f = 1; exit }
      s = substr(s, i + 1)
    }
  } END { exit !f }' "$1"
}

# set -e 아래에서 파이프로 바로 받으면 git 의 실패(128)로 메시지 없이 끝난다 -- 먼저 받아 이유를 낸다
wt=$(git worktree list --porcelain 2>/dev/null) || die "git 저장소 안에서 돌려라"
printf '%s\n' "$wt" | awk '/^worktree /{print substr($0,10)}' > "$tmp/wt"
[ -s "$tmp/wt" ] || die "git 저장소 안에서 돌려라"
# 경로 파일 $1 에서 worktree 의 경로와 같거나 그 아래인 마지막 줄(없으면 exit 1)
last_in_repo() {
  awk 'NR == FNR { w[$0]; next } { for (p in w) if ($0 == p || index($0, p "/") == 1) m = $0 }
       END { if (m == "") exit 1; print m }' "$tmp/wt" "$1"
}
# $1 파일(소문자로 견준다)에 $2 가 나오고 앞이 이름 글자가 아니며 뒤가 숫자가 아닌가
has_ref() {
  awk -v r="$(printf '%s' "$2" | tr 'A-Z' 'a-z')" '{
    s = tolower($0); off = 0
    while ((i = index(s, r)) > 0) {
      pre = (off + i > 1) ? substr(s, i - 1, 1) : ""
      post = substr(s, i + length(r), 1)
      if (pre !~ /[a-z0-9._-]/ && post !~ /[0-9]/) { f = 1; exit }
      s = substr(s, i + 1); off += i
    }
  } END { exit !f }' "$1"
}

# ---- --peers: 같은 저장소의 다른 세션 ----
if [ "$mode" = peers ]; then
  # 이 저장소의 claim: "pid<TAB>procStart<TAB>N" (다른 저장소 o/r_x 의 o_r_x_9.json 은 N 이 숫자가 아니라 빠진다)
  : > "$tmp/claims"
  for cf in "$CLAIMS/${key}"_*.json; do
    [ -e "$cf" ] || continue
    cn=${cf##*/}; cn=${cn#"${key}"_}; cn=${cn%.json}
    [[ $cn =~ ^[0-9]+$ ]] || continue
    jq -r --arg n "$cn" '[.pid, .procStart, $n, (.sessionId | strings // null)] | map(if . == null or . == "" then "-" else . end) | @tsv' "$cf" >> "$tmp/claims" || true
  done
  sort -t $'\t' -k3,3n -o "$tmp/claims" "$tmp/claims"
  found=0
  for i in "${!names[@]}"; do
    ev=()
    if c=$(last_in_repo "$tmp/$i.scwd"); then ev+=("세션 파일 cwd $c"); fi
    if c=$(last_in_repo "$tmp/$i.tcwd"); then ev+=("기록 cwd $c"); fi
    while IFS=$'\t' read -r cpid cstart cn csid; do
      if [ -n "${sids[$i]}" ]; then [ "$csid" = "${sids[$i]}" ]; else [ "$cpid" = "${pids[$i]}" ]; fi \
        && alive "$cpid" "$cstart" && ev+=("claim #$cn")
    done < "$tmp/claims"
    [ -z "${unk[i]-}" ] || ev+=("기록 판정 불가(${unk[i]})")
    [ ${#ev[@]} -gt 0 ] || continue
    found=1 line=
    for e in ${ev[@]+"${ev[@]}"}; do line+=${line:+; }$e; done
    printf '%s\t%s\n' "${names[$i]}" "$line"
  done
  [ $found = 1 ] || echo '(없음)'
  exit 0
fi

verdict=FREE
up() { case "$verdict:$1" in FREE:*|HELD:MAYBE|HELD:BUSY|MAYBE:BUSY) verdict=$1 ;; esac; }

wt_lines=$(printf '%s\n' "$wt" | awk '/^worktree /{p=substr($0,10)} /^branch /{print p "\t" substr($0,19)} /^detached/{print p "\t-"}')

for n in "$@"; do
  re="(^|[^0-9])$n([^0-9]|\$)"
  verdict=FREE ev=() skip_refs=()

  # 다른 agent-dispatch 세션의 표시
  cf="$CLAIMS/${key}_$n.json"
  if [ -f "$cf" ]; then
    # 0바이트나 깨진 JSON 이면 읽을 줄이 없다 -- 표시를 읽을 수 없다고 적고 판정은 올리지 않는다(파일은 쓰는 중일 수 있어 지우지 않는다)
    if ! IFS=$'\t' read -r cpid cstart cname csid < <(jq -r '[.pid, .procStart, .name, (.sessionId | strings // null)] | map(if . == null or . == "" then "-" else . end) | @tsv' "$cf" 2>/dev/null); then
      ev+=("claim: 읽을 수 없는 표시 $cf")
    elif [ "$cpid" = "$self_pid" ] || { [ -n "$self_sid" ] && [ "$csid" = "$self_sid" ]; }; then ev+=("claim: 이 세션");
    elif alive "$cpid" "$cstart"; then
      case $cname in
        omp:*)
          if ! omp_alive "$cpid" "$cstart"; then
            up MAYBE; ev+=("claim: $cname 의 조상이 실제 live OMP 프로세스가 아니다 -- 확인 필요")
          elif omp_has_lease "$cf" "$csid"; then
            up BUSY; ev+=("claim: 세션 $cname 이 맡았다(lease 확인)")
          else
            up MAYBE; ev+=("claim: 세션 $cname 의 OMP session lease 를 확인하지 못했다")
          fi ;;
        *) up BUSY; ev+=("claim: 세션 $cname 이 맡았다") ;;
      esac
    else rm -f "$cf"; ev+=("claim: 죽은 세션 $cname 의 표시를 지웠다"); fi
  fi

  # 열린 PR: 제목의 #N, 이슈 번호가 든 브랜치, 본문의 Closes/Fixes/Resolves #N 이면 그 이슈의 작업이다(BUSY).
  # 본문에 Refs #N 만 있으면 곁가지일 수 있다(그 이슈를 하다 찾은 다른 결함 등) -- MAYBE.
  while IFS=$'\t' read -r kind head line; do
    [ -n "$kind" ] || continue
    skip_refs+=("$head" "origin/$head")
    if [ "$kind" = own ]; then up BUSY; ev+=("$line"); else up MAYBE; ev+=("$line -- Refs 만 있다, 그 이슈의 작업인지 확인"); fi
  done < <(gh pr list --repo "$repo" --state open --limit 100 --search "$n" \
             --json number,title,headRefName,body 2>/dev/null \
           | jq -r --arg n "$n" '.[]
             | ((.title | test("#" + $n + "([^0-9]|$)"))
                or (.headRefName | test("(^|[^0-9])" + $n + "([^0-9]|$)"))
                or (.body // "" | test("(?i)(closes|fixes|resolves) #" + $n + "([^0-9]|$)"))) as $own
             | (.body // "" | test("(?i)refs #" + $n + "([^0-9]|$)")) as $refs
             | select($own or $refs)
             | [(if $own then "own" else "refs" end), .headRefName, "열린 PR #\(.number) [\(.headRefName)] \(.title)"] | @tsv')

  # 이슈 번호가 든 worktree -- 그 안에서 일하는 살아 있는 세션
  wts=()
  while IFS=$'\t' read -r path branch; do
    [ -n "$path" ] || continue
    if [[ $(basename "$path") =~ $re ]] || [[ $branch =~ $re ]]; then wts+=("$path"); skip_refs+=("$branch" "origin/$branch"); fi
  done <<< "$wt_lines"
  for path in ${wts[@]+"${wts[@]}"}; do
    held=1
    for i in "${!names[@]}"; do
      if has_path "$tmp/$i.cwd" "$path"; then
        up BUSY; held=0; ev+=("세션 ${names[$i]} 이 worktree $path 에서 일한다")
      elif mentions_path "$tmp/$i.cmd" "$path"; then
        up MAYBE; held=0; ev+=("세션 ${names[$i]} 이 worktree $path 로 명령을 돌렸다 -- 그 세션에 물어 확인")
      fi
    done
    if [ $held = 1 ]; then
      up HELD
      ev+=("worktree $path [$(git -C "$path" rev-parse --abbrev-ref HEAD 2>/dev/null)] 마지막 커밋 $(git -C "$path" log -1 --format=%cr 2>/dev/null) -- 일하는 세션 없음")
    fi
  done

  # 이슈 번호가 든 브랜치(worktree 에 걸리지 않은 것)
  while IFS='|' read -r ref when; do
    [ -n "$ref" ] || continue
    [[ ${ref#origin/} =~ $re ]] || continue
    [[ " ${skip_refs[*]+${skip_refs[*]}} " == *" $ref "* ]] && continue
    up HELD; ev+=("브랜치 $ref (마지막 커밋 $when)")
  done < <(git for-each-ref --format='%(refname:short)|%(committerdate:relative)' refs/heads refs/remotes/origin 2>/dev/null \
           | grep -v -E '^origin/HEAD\|' || true)

  # 다른 세션의 사람 지시에 #N
  for i in "${!names[@]}"; do
    if last_in_repo "$tmp/$i.cwd" >/dev/null; then
      if grep -q -E "#$n([^0-9]|\$)" "$tmp/$i.ask"; then
        up MAYBE; ev+=("세션 ${names[$i]} 의 사람 지시에 #$n 이 나온다(이 저장소에서 일한 세션) -- 그 세션에 물어 확인")
      fi
    elif has_ref "$tmp/$i.ask" "$repo#$n" || has_ref "$tmp/$i.ask" "github.com/$repo/issues/$n" \
         || has_ref "$tmp/$i.ask" "github.com/$repo/pull/$n"; then
      up MAYBE; ev+=("세션 ${names[$i]} 의 사람 지시에 $repo#$n 참조가 나온다(다른 저장소의 세션) -- 그 세션에 물어 확인")
    fi
  done

  # 기록을 판정하지 못한 OpenCode 세션은 이 이슈를 하는지 모른다
  for i in "${!names[@]}"; do
    [ -z "${unk[i]-}" ] || {
      up MAYBE
      case ${names[$i]} in
        omp:*) ev+=("세션 ${names[$i]} 의 ${unk[i]}") ;;
        *) ev+=("세션 ${names[$i]} 의 OpenCode 기록을 판정하지 못했다(${unk[i]}) -- 그 세션에 물어 확인") ;;
      esac
    }
  done

  printf '#%s %s\n' "$n" "$verdict"
  for e in ${ev[@]+"${ev[@]}"}; do printf '    %s\n' "$e"; done
done
