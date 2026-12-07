#!/usr/bin/env bash
# pr-check.sh -- PR 의 모양을 본다(agent-dispatch 7단계 1항). 시험을 돌리기 전, 리뷰어를 띄우기 전에 돌린다.
# 시험 결과를 PR HEAD 의 증거로 받을 수 있는지, HEAD 의 CI 와 이력 다시 쓰기도 판정한다(7단계 3항, 걸림).
#
#   pr-check.sh --repo O/R --pr P --worktree W [--base B] [--sha S] [--closes N [--closes-body]] [--draft] [--forbid-trailer ERE]... [--forbid-path ERE]...
#               [--require-trailer ERE]... [--verdict LOG=TEXT]... [--carry SHA [--may-touch ERE]...]...
#               [--ci [--ci-expect NAME]... [--ci-wait]] [--no-rewrite SHA]
#
#   --worktree W        그 PR 브랜치의 worktree. HEAD 와 작업 트리를 본다
#   --base B            대상 브랜치(기본: 저장소의 기본 브랜치). stacked PR 의 위층이면 앞 층의 브랜치를 준다
#   --sha S             구현자가 보고한 시험 SHA. PR HEAD 와 같아야 한다
#   --closes N          base 이후 커밋 메시지 가운데 하나에 "Closes #N"(Fixes, Resolves 도)이 있어야 한다
#   --closes-body       --closes 의 "Closes #N" 을 커밋 메시지 대신 PR 본문에서 찾는다. --closes 와 함께 준다
#   --draft             PR 이 draft 여야 한다(검수 중인 PR 은 draft 다). 주지 않으면 draft 여부를 보지 않는다
#   --forbid-trailer E  base 이후 커밋 메시지에 E 에 맞는 줄이 있으면 안 된다(예: '^Co-Authored-By:')
#   --require-trailer E base 이후 merge 가 아닌 커밋마다 메시지의 어느 줄이든 E 에 맞아야 한다. 빠진 커밋마다
#                       "FAIL require-trailer: <SHA 12자> <제목> (/E/ 없음)". 틀린 ERE, 줄바꿈이 든 값, 빈 줄에도
#                       맞는 ERE 는 인자 오류다
#   --forbid-path E     base 이후 바뀐 파일 경로가 E 에 맞으면 안 된다(예: '^CHANGELOG\.md$')
#   --verdict LOG=TEXT  판정 줄(b): 로그 LOG 에 고정 문자열 TEXT 가 든 줄이 있어야 받는다. TEXT 의 {sha} 는
#                       PR HEAD 의 40자 SHA 로 바뀐다. {sha} 가 없거나 줄바꿈이 있으면 인자 오류다. 첫 '=' 에서 가른다
#   --carry SHA         이어 받기(c): git diff --no-renames --name-only SHA HEAD 가 비거나, 경로가 모두 뒤따르는
#                       --may-touch 가운데 하나에 맞으면 받는다. rename 은 옛 경로와 새 경로를 둘 다 본다.
#                       SHA 는 7~40자 소문자 16진수 커밋이어야 한다(대문자, HEAD, 브랜치, HEAD~1 은 인자 오류)
#   --may-touch E       바로 앞 --carry 의 이어 받기 허용 경로 ERE. 여러 번 줄 수 있다. 틀린 ERE, 줄바꿈이 든 값,
#                       빈 경로에도 맞는 ERE(예: '^a$|', '.*')는 인자 오류다
#   --ci                PR HEAD 40자 SHA 의 check(CheckRun, commit status)를 GraphQL 로 읽어 판정한다. 같은 (이름,
#                       workflow, event) 의 run 은 가장 늦게 시작한 하나, status 는 context 마다 하나만 본다
#   --ci-expect NAME    --ci 와 함께. 이름이 NAME 인 check 가 있어야 하고 모두 통과여야 한다. 없으면 WAIT(등록 전일
#                       수 있다), 건너뜀이면 RERUN, 실패면 EVIDENCE FAIL. 여러 번 줄 수 있다
#   --ci-wait           --ci 와 함께. ci 줄이 WAIT 이면 PR_CHECK_POLL 초 뒤 다시 읽어 WAIT 이 아닐 때 그 줄 하나를
#                       낸다. 그 사이 PR HEAD 가 바뀌면 "RERUN ci <SHA 12자>: HEAD 가 바뀌었다" 로 끝난다. 횟수 상한은 없다
#   --no-rewrite SHA    이력 다시 쓰기: SHA(리뷰한 SHA)가 PR HEAD 의 조상이어야 한다. SHA 는 --carry 와 같은
#                       7~40자 소문자 16진수 커밋이다
#
# CI 판정 표(CheckRun 은 끝났으면 conclusion, 아니면 status, commit status 는 state):
#   SUCCESS                                                         통과
#   SKIPPED, NEUTRAL                                                건너뜀
#   FAILURE, ERROR, TIMED_OUT, ACTION_REQUIRED, STARTUP_FAILURE     실패
#   CANCELLED, STALE                                                결과 없음
#   QUEUED, IN_PROGRESS, PENDING, WAITING, REQUESTED, EXPECTED      도는 중
#   그 밖의 값                                                      모름
# ci 줄: 실패가 있으면 "EVIDENCE FAIL ci <SHA 12자>: 실패 <이름(상태)>...", 아니고 결과 없음, 모름, check 없음, 건너뛴
# --ci-expect 가 있으면 "RERUN ci ...: <이유>", 아니고 도는 중이나 등록 전 --ci-expect 가 있으면 "WAIT ci ...: 도는 중
# <이름(상태)>...", 아니면 "EVIDENCE OK ci ...: 통과 <n>, 건너뜀 <n>". GitHub 에 없는 커밋, 읽기 실패도 RERUN 이다.
#
# 출력: 검사마다 "OK <검사>" 나 "FAIL <검사>: <근거>", 정보는 "INFO <내용>", 마지막 줄 "SHAPE OK" 나 "SHAPE FAIL".
# 증거 판정은 SHAPE 줄 바로 앞에 낸다. 어휘는 넷이다: "EVIDENCE OK <라벨>: <근거>"(받는다),
# "EVIDENCE FAIL <라벨>: <근거>"(반증: CI 실패, 이력 다시 씀), "RERUN <라벨>: <이유>"(쓸 결과가 없다),
# "WAIT <라벨>: <이름>"(아직 도는 중). 라벨은 "verdict#<k> <LOG>", "carry#<k> <SHA 12자>"(k 는 그 옵션을 준
# 순번, 1부터), "history <SHA 12자>", "ci <SHA 12자>" 다. history 는 "EVIDENCE OK history <SHA 12자>" 나
# "EVIDENCE FAIL history <SHA 12자>: HEAD 의 조상이 아니다" 다.
# 이 줄들은 SHAPE 와 exit 에 세지 않는다(증거 부족은 PR 결함이 아니라 "다시 돌려라"고, CI 실패는 base 와 견줘야 한다).
# exit 0 = 모두 맞다, 1 = 하나라도 틀렸다, 2 = 인자가 틀렸다.
# mergeable 이 UNKNOWN 이면 PR_CHECK_POLL 초(기본 10) 간격으로 PR_CHECK_TRIES 번(기본 12) 다시 본다.
# 헤더 규칙: 도움말(-h)은 2행부터 첫 비주석 줄 직전까지 낸다.
# 필요한 것: bash, git, gh.
set -uo pipefail

die() { echo "pr-check: $*" >&2; exit 2; }
usage() { awk 'NR >= 2 { if ($0 !~ /^#/) exit; print }' "$0" | sed 's/^# \{0,1\}//'; }
value() { [ -n "${2:-}" ] || die "$1 에 값을 줘라"; }
line_ere() { # <옵션> <ERE> <빈 글에 맞을 때의 뜻> -- 한 줄짜리 올바른 ERE 이고 빈 글에는 맞지 않아야 한다
  case $2 in *"$nl"*|*"$cr"*) die "$1 에 줄바꿈이 있으면 안 된다" ;; esac
  grep -E -e "$2" <<<x >/dev/null 2>&1; [ $? -le 1 ] || die "$1 의 ERE 가 틀렸다: '$2'"
  ! grep -qE -e "$2" <<<'' 2>/dev/null || die "$1 가 $3: '$2'"
}

repo='' pr='' wt='' base='' sha='' closes='' closes_body=0 draft=0 ci=0 ci_wait=0 reviewed=''
trailers=() required=() paths=() verdicts=() carries=() expects=() nl=$'\n' cr=$'\r'
while [ $# -gt 0 ]; do
  case $1 in
    --repo) value "$@"; repo=$2; shift 2 ;;
    --pr) value "$@"; pr=$2; shift 2 ;;
    --worktree) value "$@"; wt=$2; shift 2 ;;
    --base) value "$@"; base=$2; shift 2 ;;
    --sha) value "$@"; sha=$2; shift 2 ;;
    --closes) value "$@"; closes=$2; shift 2 ;;
    --closes-body) closes_body=1; shift ;;
    --draft) draft=1; shift ;;
    --forbid-trailer) value "$@"; trailers+=("$2"); shift 2 ;;
    --require-trailer) value "$@"; line_ere --require-trailer "$2" "빈 줄에도 맞아 모든 커밋이 통과한다"
      required+=("$2"); shift 2 ;;
    --forbid-path) value "$@"; paths+=("$2"); shift 2 ;;
    --ci) ci=1; shift ;;
    --ci-expect) value "$@"; case $2 in *"$nl"*|*"$cr"*) die "--ci-expect 에 줄바꿈이 있으면 안 된다" ;; esac
      expects+=("$2"); shift 2 ;;
    --ci-wait) ci_wait=1; shift ;;
    --verdict) value "$@"; want=${2#*=}
      case $2 in ?*=*) ;; *) die "--verdict 는 <로그>=<글자> 다: '$2'" ;; esac
      case $want in *'{sha}'*) ;; *) die "--verdict 의 <글자> 에 {sha} 가 있어야 한다: '$2'" ;; esac
      case $want in *"$nl"*|*"$cr"*) die "--verdict 의 <글자> 에 줄바꿈이 있으면 안 된다" ;; esac
      verdicts+=("$2"); shift 2 ;;
    --carry) value "$@"; [[ $2 =~ ^[0-9a-f]{7,40}$ ]] || die "--carry 는 7~40자 커밋 SHA 다: '$2'"
      carries+=("$2"); shift 2 ;;
    --no-rewrite) value "$@"; [[ $2 =~ ^[0-9a-f]{7,40}$ ]] || die "--no-rewrite 는 7~40자 커밋 SHA 다: '$2'"
      reviewed=$2; shift 2 ;;
    --may-touch) value "$@"; [ ${#carries[@]} -gt 0 ] || die "--may-touch 는 --carry 뒤에 둔다"
      line_ere --may-touch "$2" "빈 경로에도 맞아 모든 경로를 허용한다"
      i=$((${#carries[@]} - 1)); carries[$i]=${carries[$i]}$nl$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "모르는 인자: $1" ;;
  esac
done
[[ $repo =~ ^([^/]+/)?[^/]+/[^/]+$ ]] || die "--repo 는 [HOST/]OWNER/REPO 다: '$repo'"
[[ $pr =~ ^[0-9]+$ ]] || die "--pr 에 PR 번호를 줘라"
[ -d "$wt" ] || die "--worktree 가 없다: '$wt'"
[ -z "$closes" ] || [[ $closes =~ ^[0-9]+$ ]] || die "--closes 는 번호다: $closes"
[ "$closes_body" = 0 ] || [ -n "$closes" ] || die "--closes-body 는 --closes 와 함께 준다"
[ "$ci" = 1 ] || [ ${#expects[@]} = 0 ] || die "--ci-expect 는 --ci 와 함께 준다"
[ "$ci" = 1 ] || [ "$ci_wait" = 0 ] || die "--ci-wait 는 --ci 와 함께 준다"
for c in ${carries[@]+"${carries[@]}"}; do
  git -C "$wt" rev-parse -q --verify "${c%%"$nl"*}^{commit}" >/dev/null || die "--carry 가 커밋이 아니다: ${c%%"$nl"*}"
done
if [ -n "$reviewed" ]; then
  full=$(git -C "$wt" rev-parse -q --verify "$reviewed^{commit}") || die "--no-rewrite 가 커밋이 아니다: $reviewed"
  reviewed=$full
fi
POLL=${PR_CHECK_POLL:-10} TRIES=${PR_CHECK_TRIES:-12}

fails=0
ok() { echo "OK $1"; }
fail() { echo "FAIL $1: $2"; fails=$((fails + 1)); }
check_closes() { # <찾은 곳> <글>
  printf '%s\n' "$2" | grep -qiE "(close[sd]?|fix(e[sd])?|resolve[sd]?) +#$closes\b" \
    && ok "Closes #$closes" || fail "Closes" "$1에 'Closes #$closes' 가 없다"
}

view() { gh pr view "$pr" --repo "$repo" --json "$1" --jq "$2"; }
info=$(view state,headRefOid,baseRefName,mergeable '[.state, .headRefOid, .baseRefName, .mergeable] | join(" ")') \
  || { echo "FAIL gh: PR #$pr 를 읽지 못했다"; echo "SHAPE FAIL"; exit 1; }
read -r state head prbase mergeable <<<"$info"
if [ -z "$base" ]; then
  base=$(gh repo view "$repo" --json defaultBranchRef --jq .defaultBranchRef.name) || die "기본 브랜치를 읽지 못했다"
fi

[ "$state" = OPEN ] && ok "열림" || fail "열림" "PR 이 $state 다"
if [ "$draft" = 1 ]; then
  isdraft=$(view isDraft .isDraft) || isdraft='?'
  [ "$isdraft" = true ] && ok "draft" || fail "draft" "PR 이 draft 가 아니다(isDraft=$isdraft)"
fi
[ "$prbase" = "$base" ] && ok "대상 $base" || fail "대상" "PR 의 대상이 $prbase 인데 $base 여야 한다"
local_head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || local_head=''
[ "$local_head" = "$head" ] && ok "HEAD ${head:0:12}" || fail "HEAD" "PR HEAD ${head:0:12} 와 worktree HEAD ${local_head:0:12} 가 다르다"
if [ -n "$sha" ]; then
  case $head in "$sha"*) ok "보고한 SHA" ;; *) fail "보고한 SHA" "보고 $sha, PR HEAD ${head:0:12}" ;; esac
fi
dirty=$(git -C "$wt" status --porcelain 2>/dev/null | head -5)
[ -z "$dirty" ] && ok "작업 트리 깨끗함" || fail "작업 트리" "$(printf '%s' "$dirty" | tr '\n' ' ')"

for _ in $(seq 1 "$TRIES"); do
  [ "$mergeable" = UNKNOWN ] || break
  sleep "$POLL" # GitHub 가 mergeable 을 계산하는 중이다
  mergeable=$(view mergeable .mergeable) || mergeable=UNKNOWN
done
case $mergeable in
  MERGEABLE) ok "충돌 없음" ;;
  *) fail "충돌" "mergeable=$mergeable" ;;
esac

# --forbid-path 와 carry 의 diff: rename 을 옛 경로와 새 경로로 가르고(--no-renames), 비ASCII 경로를 글자 그대로 낸다
cdiff() { git -C "$wt" -c core.quotePath=false diff --no-renames "$@"; }

# base 이후의 범위: 원격의 대상 브랜치가 있으면 그것과의 merge-base
remote_base=''
for r in $(git -C "$wt" remote); do
  if git -C "$wt" rev-parse -q --verify "refs/remotes/$r/$base" >/dev/null; then remote_base=$r/$base; break; fi
done
if [ -z "$remote_base" ]; then
  fail "범위" "원격 추적 브랜치 */$base 가 없다(git fetch 를 먼저)"
else
  mb=$(git -C "$wt" merge-base "$remote_base" HEAD)
  behind=$(git -C "$wt" rev-list --count "HEAD..$remote_base")
  echo "INFO 커밋 $(git -C "$wt" rev-list --count "$mb..HEAD")개, $remote_base 보다 ${behind}개 뒤"
  msgs=$(git -C "$wt" log --format=%B "$mb..HEAD")
  if [ -n "$closes" ] && [ "$closes_body" = 0 ]; then check_closes '커밋 메시지' "$msgs"; fi
  for e in ${trailers[@]+"${trailers[@]}"}; do
    hit=$(printf '%s\n' "$msgs" | grep -E "$e" | head -1)
    [ -z "$hit" ] && ok "커밋 메시지에 /$e/ 없음" || fail "커밋 메시지" "/$e/ 에 맞는 줄: $hit"
  done
  for e in ${required[@]+"${required[@]}"}; do
    miss=0
    while read -r c subject; do
      [ -n "$c" ] || continue
      grep -qE -e "$e" <<<"$(git -C "$wt" log -1 --format=%B "$c")" && continue
      fail "require-trailer" "${c:0:12} $subject (/$e/ 없음)"; miss=1
    done <<<"$(git -C "$wt" log --no-merges --format='%H %s' "$mb..HEAD")"
    [ $miss = 1 ] || ok "커밋마다 /$e/ 있음"
  done
  if [ ${#paths[@]} -gt 0 ]; then
    changed=$(cdiff --name-only "$mb" HEAD)
    for e in ${paths[@]+"${paths[@]}"}; do
      hit=$(printf '%s\n' "$changed" | grep -E "$e" | head -3 | tr '\n' ' ')
      [ -z "$hit" ] && ok "바뀐 파일에 /$e/ 없음" || fail "바뀐 파일" "/$e/ 에 맞는 파일: $hit"
    done
  fi
fi

if [ -n "$closes" ] && [ "$closes_body" = 1 ]; then
  if body=$(view body .body); then check_closes 'PR 본문' "$body"; else fail "Closes" "PR 본문을 읽지 못했다"; fi
fi

# 증거 판정: 시험 결과를 PR HEAD 의 것으로 받을 수 있나. PR 결함이 아니므로 fails 에 세지 않는다
k=0
for v in ${verdicts[@]+"${verdicts[@]}"}; do
  k=$((k + 1)); log=${v%%=*} want=${v#*=}; want=${want//\{sha\}/$head}; label="verdict#$k $log"
  if [ ! -r "$log" ]; then echo "RERUN $label: 로그를 읽지 못했다"; continue; fi
  hit=$(grep -F -m1 -- "$want" "$log")
  [ -n "$hit" ] && echo "EVIDENCE OK $label: $hit" || echo "RERUN $label: '$want' 가 든 줄이 없다"
done
k=0
for c in ${carries[@]+"${carries[@]}"}; do
  k=$((k + 1)); from=$(git -C "$wt" rev-parse "${c%%"$nl"*}^{commit}"); label="carry#$k ${from:0:12}"
  eres=()
  case $c in *"$nl"*) while IFS= read -r e; do eres+=(-e "$e"); done <<<"${c#*"$nl"}" ;; esac
  changed=$(cdiff --name-only "$from" HEAD)
  if [ -z "$changed" ]; then echo "EVIDENCE OK $label: tree 가 같다"; continue; fi
  if [ ${#eres[@]} -gt 0 ]; then
    out=$(printf '%s\n' "$changed" | grep -vE ${eres[@]+"${eres[@]}"})
    # 인자 검사가 틀린 ERE 를 이미 막으므로 시험으로는 닿지 않는다. grep 구현 차이에 대비한 방어다
    [ $? -le 1 ] || { echo "RERUN $label: --may-touch 를 대조하지 못했다"; continue; }
  else out=$changed; fi
  if [ -z "$out" ]; then
    stat=$(cdiff --stat "$from" HEAD | tail -1 | sed 's/^ *//')
    echo "EVIDENCE OK $label: $stat"
  else
    n=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
    more=''; [ "$n" -le 5 ] || more=" 외 $((n - 5))개"
    list=$(printf '%s\n' "$out" | head -5 | tr '\n' ' ')
    echo "RERUN $label: --may-touch 밖 경로 ${list% }$more"
  fi
done
if [ -n "$reviewed" ]; then
  git -C "$wt" merge-base --is-ancestor "$reviewed" "$head" 2>/dev/null; rc=$?
  case $rc in
    0) echo "EVIDENCE OK history ${reviewed:0:12}" ;;
    1) echo "EVIDENCE FAIL history ${reviewed:0:12}: HEAD 의 조상이 아니다" ;;
    *) echo "RERUN history ${reviewed:0:12}: PR HEAD ${head:0:12} 가 worktree 에 없다(git fetch 를 먼저)" ;;
  esac
fi

# CI: 커밋 하나의 check 를 GraphQL 로 SHA 에 고정해 읽는다. gh pr checks 는 SHA 에 고정되지 않고 상태를 다르게 묶어 쓰지 않는다.
# --jq 는 gh 의 gojq 와 jq 의 공통 문법만 쓴다. 줄마다 "<뜻>\t<상태>\t<이름>", 아니면 한 줄 NOOBJ(커밋 없음), NONE(check 없음), MORE
CI_QUERY='query($owner:String!,$name:String!,$oid:GitObjectID!){repository(owner:$owner,name:$name){object(oid:$oid){
  ... on Commit{statusCheckRollup{contexts(first:100){pageInfo{hasNextPage} nodes{__typename
    ... on CheckRun{name status conclusion startedAt checkSuite{workflowRun{event workflow{name}}}}
    ... on StatusContext{context state createdAt}}}}}}}}'
CI_JQ='def meaning: {SUCCESS: "pass", SKIPPED: "skip", NEUTRAL: "skip",
    FAILURE: "fail", ERROR: "fail", TIMED_OUT: "fail", ACTION_REQUIRED: "fail", STARTUP_FAILURE: "fail",
    CANCELLED: "none", STALE: "none",
    QUEUED: "wait", IN_PROGRESS: "wait", PENDING: "wait", WAITING: "wait", REQUESTED: "wait", EXPECTED: "wait"}[.] // "unknown";
  .data.repository.object
  | if . == null then "NOOBJ"
    elif .statusCheckRollup == null then "NONE"
    else .statusCheckRollup.contexts
      | (if .pageInfo.hasNextPage then "MORE" else empty end),
        (.nodes
         | map(if .__typename == "StatusContext" then {k: ["s", .context], n: .context, t: .createdAt, s: .state}
               else {k: ["c", .name, .checkSuite.workflowRun.workflow.name, .checkSuite.workflowRun.event],
                     n: (.name // .__typename), t: .startedAt,
                     s: (if .status == "COMPLETED" then .conclusion else .status end)} end)
         | group_by(.k) | map(max_by(.t)) | .[]
         | [(.s // "" | meaning), (.s // "-"), (.n // "?")] | join("\t"))
    end'
gh_host=() owner=${repo%/*} rname=${repo##*/}
case $owner in */*) gh_host=(--hostname "${owner%%/*}"); owner=${owner#*/} ;; esac
ci_line() { # <라벨> <sha40> -- 그 커밋의 CI 판정 한 줄. 우선순위: 실패 > 결과 없음, 모름 > 도는 중 > 통과
  local label=$1 rows m s n e i hit fail='' rerun='' wait='' pass=0 skip=0 ms=() ss=() ns=()
  rows=$(gh api graphql ${gh_host[@]+"${gh_host[@]}"} -f query="$CI_QUERY" -f owner="$owner" -f name="$rname" -f oid="$2" \
    --jq "$CI_JQ" 2>/dev/null) || { echo "RERUN $label: CI 를 읽지 못했다"; return; }
  [ "$rows" != NOOBJ ] || { echo "RERUN $label: GitHub 에 이 커밋이 없다"; return; }
  while IFS=$'\t' read -r m s n; do
    case $m in
      NONE|'') ;;
      MORE) rerun="$rerun, check 가 100개를 넘는다" ;;
      *) ms+=("$m"); ss+=("$s"); ns+=("$n") ;;
    esac
  done <<<"$rows"
  [ ${#ms[@]} -gt 0 ] || [ ${#expects[@]} -gt 0 ] || rerun="$rerun, check 가 없다"
  i=0
  while [ $i -lt ${#ms[@]} ]; do
    case ${ms[$i]} in
      pass) pass=$((pass + 1)) ;;
      skip) skip=$((skip + 1)) ;;
      fail) fail="$fail ${ns[$i]}(${ss[$i]})" ;;
      wait) wait="$wait ${ns[$i]}(${ss[$i]})" ;;
      none) rerun="$rerun, 결과 없음 ${ns[$i]}(${ss[$i]})" ;;
      *) rerun="$rerun, 모르는 상태 ${ns[$i]}(${ss[$i]})" ;;
    esac
    i=$((i + 1))
  done
  for e in ${expects[@]+"${expects[@]}"}; do
    hit=0 i=0
    while [ $i -lt ${#ns[@]} ]; do
      if [ "${ns[$i]}" = "$e" ]; then
        hit=1; [ "${ms[$i]}" != skip ] || rerun="$rerun, 건너뛴 필수 check $e(${ss[$i]})"
      fi
      i=$((i + 1))
    done
    [ $hit = 1 ] || wait="$wait $e(등록 전)"
  done
  if [ -n "$fail" ]; then echo "EVIDENCE FAIL $label: 실패$fail"
  elif [ -n "$rerun" ]; then echo "RERUN $label: ${rerun#, }"
  elif [ -n "$wait" ]; then echo "WAIT $label: 도는 중$wait"
  else echo "EVIDENCE OK $label: 통과 $pass, 건너뜀 $skip"; fi
}
if [ "$ci" = 1 ]; then
  line=$(ci_line "ci ${head:0:12}" "$head")
  while [ "$ci_wait" = 1 ] && [ "${line%% *}" = WAIT ]; do
    sleep "$POLL"
    if ! now=$(view headRefOid .headRefOid); then line="RERUN ci ${head:0:12}: PR HEAD 를 읽지 못했다"; break; fi
    if [ "$now" != "$head" ]; then line="RERUN ci ${head:0:12}: HEAD 가 바뀌었다(${now:0:12})"; break; fi
    line=$(ci_line "ci ${head:0:12}" "$head")
  done
  echo "$line"
fi

if [ "$fails" = 0 ]; then echo "SHAPE OK"; exit 0; fi
echo "SHAPE FAIL"; exit 1
