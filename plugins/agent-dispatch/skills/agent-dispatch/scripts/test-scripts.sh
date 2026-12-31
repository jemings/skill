#!/usr/bin/env bash
# wait-prs.sh, in-flight.sh 의 시험 하네스. 네트워크를 쓰지 않고, gh 는 PATH 의 스텁으로 갈음한다.
# SKILL.md 와 references/ 의 정적 검사(스크립트 호출, 지시문의 정책 문장, 규율 카드, 조회 예시, land.sh 판정 줄의 착륙 결과 표 행)도 여기서 돈다.
# 그래서 SKILL.md, references/ 만 고쳐도 이 하네스를 돌린다.
#
# 실행:
#   bash plugins/agent-dispatch/skills/agent-dispatch/scripts/test-scripts.sh
#   ONLY='in-flight --peers' bash .../test-scripts.sh    라벨(PASS/FAIL 줄의 글)이 ERE 에 맞는 경우만 돈다. 맞는 것이 없으면 exit 1(MUTATE 와 함께면 exit 2), ERE 가 틀리면 exit 2
#   MUTATE='in-flight.sh:s/exit 2/exit 1/' ONLY='git 밖' bash .../test-scripts.sh
#                                                        $TMP 의 사본에 perl 변이를 걸고 돈다(원본은 그대로). FAIL 이 있으면
#                                                        MUTANT KILLED(exit 0), 없으면 MUTANT SURVIVED(exit 1), 변이 오류, 무변경, 돈 경우 없음은 exit 2
#                                                        대상은 wait-prs.sh, in-flight.sh, opencode-state.py, omp-state.py, preflight.sh 와 정적 검사가 읽는 문서
#                                                        (SKILL.md, references/<이름>.md)다. 식은 줄마다 걸린다
#   JOBS=8 bash .../test-scripts.sh                      경우를 8개 프로세스로 나눠 동시에 돈다(1 이상의 정수, 기본 1). ONLY, MUTATE 와 함께 쓴다
#
# 경우를 더하는 법:
#   1. case_<이름>() 함수를 쓴다. 안에서 run_script 로 스크립트를 돌리고 OUT/ERR/RC 를 expect_* 로 대조한다.
#   2. 아래 CASES 목록에 이름을 적는다.
#   gh 스텁 응답은 $STUB_DATA 아래 파일로 정한다(set_pr <PR> <state> <mergeable> [<리뷰>] [<댓글>], set_pr_list '<json>').
#   in-flight 의 세션 fixture(가짜 세션 파일, 세션 기록, claim)는 peers_setup 과 fake_session/fake_transcript/fake_claim 으로 둔다.
#   OpenCode fixture DB 는 oc_setup 과 oc_session/oc_msg/oc_build 로 둔다(python3 로 만들고, 없으면 그 경우만 SKIP).
#   bash:3.2 컨테이너에서도 돌릴 경우는 CASES_32 에 적는다 -- run_script 가 알아서 docker 로 돌린다.
# shellcheck disable=SC2016  # 정적 검사의 시험 입력이 작은따옴표 안의 ${...} 를 담는다
[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0" "$@"
set -uo pipefail

SCRIPTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WAIT=$SCRIPTS/wait-prs.sh
FLIGHT=$SCRIPTS/in-flight.sh
DOCS=$SCRIPTS/..

# in-flight.sh 는 조상 프로세스로 하네스를 가린다. 이 하네스를 OpenCode 안에서 돌려도 기존 경우가 Claude Code 경로를 타도록
# 기본값 claude 를 내보낸다(IN_FLIGHT_HARNESS= 로 비워 돌리면 판별에 맡긴다). 판별을 보는 경우는 경우 안에서 따로 정한다.
export IN_FLIGHT_HARNESS=${IN_FLIGHT_HARNESS-claude}

TMP=$(mktemp -d)
trap 'kill ${PEER_PIDS[@]+"${PEER_PIDS[@]}"} 2>/dev/null; rm -rf "$TMP"' EXIT
STUB_BIN=$TMP/bin
STUB_DATA=$TMP/data
mkdir -p "$STUB_BIN" "$STUB_DATA"

JOBS_N=${JOBS:-1}
case $JOBS_N in *[!0-9]*) JOBS_N=0 ;; esac
JOBS_N=$((10#$JOBS_N))
[ "$JOBS_N" -ge 1 ] || { echo "JOBS 는 1 이상의 정수여야 한다: '$JOBS'" >&2; exit 2; }
SHARD_I='' SHARD_N=1 SHARD_TALLY='' SHARD_SEQ=0 SHARD_RAN=0 SHARD_PIDS=()
# 조각 번호는 띄운 부모가 적은 것만 읽는다(밖에서 새어 든 값이면 합계 없이 끝나 거짓 초록이 된다)
case ${HARNESS_SHARD:-} in "$PPID "*) read -r _ SHARD_I SHARD_N SHARD_TALLY <<<"$HARNESS_SHARD" ;; esac
unset HARNESS_SHARD

# MUTATE='<스크립트 이름>:<perl 식>' -- 스크립트와 문서를 $TMP 로 복사하고 대상 사본에만 perl 식을 건다. 원본은 건드리지 않는다.
# 정적 검사와 docker 경로도 WAIT/FLIGHT 를 거치므로 사본을 본다($TMP 는 컨테이너에 마운트된다).
if [ -n "${MUTATE:-}" ]; then
  case $MUTATE in
    *:*) m_target=${MUTATE%%:*}; m_expr=${MUTATE#*:} ;;
    *) echo "MUTATE 는 '<스크립트 이름>:<perl 식>' 꼴이어야 한다: '$MUTATE'" >&2; exit 2 ;;
  esac
  case $m_target in
    wait-prs.sh|in-flight.sh|opencode-state.py|omp-state.py|preflight.sh) m_orig=$SCRIPTS/$m_target ;;
    SKILL.md|references/[a-z]*.md) m_orig=$SCRIPTS/../$m_target ;;
    *) echo "MUTATE 의 대상은 알려진 하네스 스크립트, SKILL.md, references/<이름>.md 여야 한다" >&2; exit 2 ;;
  esac
  mkdir -p "$TMP/mutant"
  cp "$WAIT" "$FLIGHT" "$SCRIPTS/opencode-state.py" "$SCRIPTS/omp-state.py" "$SCRIPTS/preflight.sh" "$SCRIPTS/frontier.sh" "$SCRIPTS/test-omp-state.py" "$SCRIPTS/test-omp-monitor.py" "$SCRIPTS/../SKILL.md" "$TMP/mutant/"
  cp -R "$SCRIPTS/../references" "$TMP/mutant/references"
  timeout 30 perl -pi -e "$m_expr" "$TMP/mutant/$m_target" || { echo "MUTATE 의 perl 식이 실패했거나 30초를 넘겼다: '$m_expr'" >&2; exit 2; }
  if cmp -s "$m_orig" "$TMP/mutant/$m_target"; then echo "변이가 아무것도 바꾸지 않았다: '$MUTATE'" >&2; exit 2; fi
  WAIT=$TMP/mutant/wait-prs.sh
  FLIGHT=$TMP/mutant/in-flight.sh
  DOCS=$TMP/mutant
fi

# gh 스텁: 함수가 아니라 실행 파일이다(컨테이너의 busybox timeout 도 실행 파일만 부른다).
# api graphql 은 fixture(GraphQL 응답 JSON)에 wait-prs.sh 가 넘긴 --jq 프로그램을 실제 jq 로 적용해 낸다.
# jq 가 없는 bash:3.2 컨테이너에서는 미리 정한 "--jq 적용 뒤 출력"(pr_<PR>.out)으로 갈음한다.
# 호스트에서 pr_<PR>.out 이 있으면 jq 결과와 대조하고, 다르면 $STUB_DATA/mismatch 에 적는다(run_script 가 실패로 센다).
# 질의 변수는 gh 처럼 다룬다: number/feedback 을 -f(문자열)로 넘기면 형 오류로 1 로 끝나고, 질의가 $feedback 을
# 선언했는데 -F feedback 이 없으면 1 로 끝난다. -F feedback=true 도 아니고 $feedback 없는 질의(--show)도 아니면
# fixture 의 reviews/comments 를 지운 뒤 적용한다(@include(if: $feedback) 흉내). 출력은 gh 처럼 한 줄 JSON 이다.
# 받은 인자(query 밖)는 argv_<PR>, 질의는 query_<PR>, --jq 프로그램은 jq_<PR> 에 남긴다.
cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
d=${STUB_DATA:?}
case "$1 $2" in
  "api graphql")
    shift 2
    n='' prog='' q='' fb='' argv=''
    while [ $# -gt 0 ]; do
      case $1 in
        --jq) prog=$2; shift 2 ;;
        --hostname) argv+="$1 $2"$'\n'; shift 2 ;;
        -f|-F)
          case $1=$2 in
            -F=number=*) n=${2#number=} ;;
            -F=feedback=*) fb=${2#feedback=} ;;
            -f=number=*|-f=feedback=*) echo "gh: Variable \$${2%%=*} was provided invalid value" >&2; exit 1 ;;
            *=query=*) q=${2#query=} ;;
          esac
          case $2 in query=*) ;; *) argv+="$1 $2"$'\n' ;; esac
          shift 2 ;;
        *) echo "gh stub: 모르는 인자: $1" >&2; exit 1 ;;
      esac
    done
    f=$d/pr_$n.json
    [ -f "$f" ] || { echo "no stub for PR $n" >&2; exit 1; }
    printf '%s\n' "$prog" > "$d/jq_$n"; printf '%s\n' "$q" > "$d/query_$n"; printf '%s' "$argv" > "$d/argv_$n"
    if ! command -v jq >/dev/null; then
      [ -f "$d/pr_$n.out" ] || { echo "gh stub: jq 가 없고 pr_$n.out 도 없다" >&2; exit 1; }
      cat "$d/pr_$n.out"; exit 0
    fi
    # gh 처럼: 응답에 errors 가 있으면 본문을 내고 첫 message 를 stderr 로 내며 1 로 끝난다.
    if jq -e 'has("errors")' "$f" >/dev/null 2>&1; then
      cat "$f"; echo "gh: $(jq -r '.errors[0].message' "$f")" >&2; exit 1
    fi
    case $fb:$q in
      :*'$feedback'*) echo "gh: Variable \$feedback of required type Boolean! was not provided." >&2; exit 1 ;;
    esac
    strip=.; [ "$fb" = true ] || [ -z "$fb" ] || strip='if .data.repository.pullRequest | type == "object"
      then del(.data.repository.pullRequest.reviews, .data.repository.pullRequest.comments) else . end'
    out=$(jq "$strip" "$f" | jq -rc "$prog") || exit 1
    if [ -f "$d/pr_$n.out" ]; then
      echo "$n" >> "$d/checked"
      [ "$out" = "$(cat "$d/pr_$n.out")" ] || echo "PR $n: 미리 정한 출력 '$(cat "$d/pr_$n.out")' 이 jq 결과 '$out' 와 다르다" >> "$d/mismatch"
    fi
    printf '%s\n' "$out" ;;
  "pr list") if [ -f "$d/pr_list" ]; then cat "$d/pr_list"; else echo '[]'; fi ;;
  "repo view")
    case ${3:-} in -*|'') echo owner/repo; exit 0 ;; esac
    [ ! -f "$d/fail_name" ] || { echo "gh: could not resolve to a Repository" >&2; exit 1; }
    n=$(awk -v a="$3" '$1 == a { print $2 }' "$d/names" 2>/dev/null)   # names: <물은 이름> <정식 이름|FAIL(진다)|EMPTY(빈 답)>
    case $n in FAIL) echo "gh: could not resolve to a Repository" >&2; exit 1 ;; EMPTY) exit 0 ;; esac
    echo "${n:-$3}" ;;
  *) echo "gh stub: 모르는 호출: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$STUB_BIN/gh"

# set_pr <PR> <state> <mergeable> [<리뷰 nodes JSON> [<대화 댓글 nodes JSON>]] -- 그 PR 의 GraphQL 응답 fixture 를 둔다.
# 리뷰, 댓글이 없는 fixture 는 bash:3.2 용 미리 정한 출력을 "<state> <mergeable>" 로 둔다. 있는 fixture 를 bash:3.2 에서
# 쓰려면 set_pr_out 으로 정한다(호스트에서 실제 jq 결과와 대조한다).
set_pr() {
  printf '{"data":{"repository":{"pullRequest":{"state":"%s","mergeable":"%s","reviews":{"nodes":%s},"comments":{"nodes":%s}}}}}\n' \
    "$2" "$3" "${4:-[]}" "${5:-[]}" > "$STUB_DATA/pr_$1.json"
  rm -f "$STUB_DATA/pr_$1.out"
  case ${4:-[]}${5:-[]} in '[][]') printf '%s %s\n' "$2" "$3" > "$STUB_DATA/pr_$1.out" ;; esac
}
set_pr_raw() { printf '%s\n' "$2" > "$STUB_DATA/pr_$1.json"; rm -f "$STUB_DATA/pr_$1.out"; }  # <PR> <응답 JSON 그대로>
set_pr_out() { printf '%s\n' "$2" > "$STUB_DATA/pr_$1.out"; }  # <PR> <bash:3.2 에서 낼 --jq 적용 뒤 출력>
set_pr_list() { printf '%s\n' "$1" > "$STUB_DATA/pr_list"; }
# review <state> <submittedAt|null> [<author __typename|null>], comment <createdAt> [<isMinimized>] [<author __typename|null>]
# -- fixture 의 nodes 한 칸. author 를 null 로 주면 지운 계정이다.
author_json() { if [ "$1" = null ]; then printf null; else printf '{"__typename":"%s"}' "$1"; fi; }
review() {
  local at=null; [ "$2" = null ] || at="\"$2\""
  printf '{"state":"%s","submittedAt":%s,"author":%s}' "$1" "$at" "$(author_json "${3:-User}")"
}
comment() { printf '{"createdAt":"%s","isMinimized":%s,"author":%s}' "$1" "${2:-false}" "$(author_json "${3:-User}")"; }

PASS=0 FAIL=0 SKIP=0
OUT='' ERR='' RC=0
CASE=''
BAD=0

# 경우마다 첫 실패만, 사유의 줄바꿈을 공백으로 펴서 한 줄로 낸다(바이트로 자르지 않는다 -- 멀티바이트가 깨진다)
bad() { local r=${1//$'\n'/ }; [ $BAD = 1 ] || printf 'FAIL %s: %s\n' "$CASE" "$r"; BAD=1; }
expect_rc() { [ "$RC" = "$1" ] || bad "exit $1 이어야 하는데 $RC (stderr: $ERR)"; }
expect_out() { [ "$OUT" = "$1" ] || bad "stdout 이 '$1' 이어야 하는데 '$OUT' (stderr: $ERR)"; }
expect_out_has() { case $OUT in *"$1"*) ;; *) bad "stdout 에 '$1' 이 없다: '$OUT'" ;; esac; }
expect_err_empty() { [ -z "$ERR" ] || bad "stderr 가 비어 있어야 한다: '$ERR'"; }
expect_out_empty() { [ -z "$OUT" ] || bad "stdout 이 비어 있어야 한다: '$OUT'"; }


# run_script <native|docker> <스크립트> [인자...] -- OUT/ERR/RC 를 채운다. 제한 시간 20초.
run_script() {
  local via=$1 script=$2; shift 2
  local so=$TMP/so se=$TMP/se
  if [ "$via" = docker ]; then
    timeout -k 5 60 docker run --rm --init --network none -v "$TMP:$TMP" -v "$SCRIPTS:$SCRIPTS:ro" -w "$TMP" \
      -e STUB_DATA -e WAIT_PRS_INTERVAL -e WAIT_PRS_MAX_FAIL \
      -e PATH="$STUB_BIN:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
      bash:3.2 bash "$script" "$@" >"$so" 2>"$se"
  else
    ( cd "$TMP" && PATH="$STUB_BIN:$PATH" STUB_DATA=$STUB_DATA timeout 20 bash "$script" "$@" ) >"$so" 2>"$se"
  fi
  RC=$?
  OUT=$(cat "$so"); ERR=$(cat "$se")
  if [ -f "$STUB_DATA/mismatch" ]; then bad "$(cat "$STUB_DATA/mismatch")"; fi
}
export STUB_DATA WAIT_PRS_INTERVAL=1 WAIT_PRS_MAX_FAIL=10

# ---- wait-prs.sh ----
case_wait_other_merged() { # via
  set_pr 5 MERGED UNKNOWN
  run_script "$1" "$WAIT" --repo o/r --other 5
  expect_rc 0; expect_out 'MERGED 5'
}
case_wait_mine_conflicting() {
  set_pr 7 OPEN CONFLICTING
  run_script "$1" "$WAIT" --repo o/r 7
  expect_rc 0; expect_out 'CONFLICTING 7'
}
case_wait_mine_merged() {
  set_pr 7 MERGED UNKNOWN
  run_script "$1" "$WAIT" --repo o/r 7
  expect_rc 0; expect_out 'MERGED 7'
}
case_wait_mine_closed() {
  set_pr 7 CLOSED UNKNOWN
  run_script "$1" "$WAIT" --repo o/r 7
  expect_rc 0; expect_out 'CLOSED 7'
}
case_wait_other_conflict_ignored() { # 남의 PR 의 충돌은 일이 아니다 -- 아무 일 없이 --timeout 이 지난다
  set_pr 5 OPEN CONFLICTING
  run_script "$1" "$WAIT" --repo o/r --timeout 1 --other 5
  expect_rc 3; expect_out 'TIMEOUT'
}
case_wait_together() { # 한 차례 조회에 생긴 일을 모두 낸다
  set_pr 7 OPEN CONFLICTING
  set_pr 5 MERGED UNKNOWN
  run_script "$1" "$WAIT" --repo o/r --other 5 7
  expect_rc 0; expect_out $'CONFLICTING 7\nMERGED 5'
}
case_wait_gh_failing() { # 조회가 잇달아 실패하면 gh 의 마지막 오류 한 줄을 이유로 낸다
  WAIT_PRS_MAX_FAIL=1 run_script "$1" "$WAIT" --repo o/r 6
  expect_rc 0; expect_out 'GH_FAILING 6 no stub for PR 6'
}
# ---- wait-prs.sh: PR 피드백(FEEDBACK) ----
C=2026-10-30T10:00:00Z   # 경우들이 쓰는 피드백 커서
case_fb_after_cursor() { # 커서 뒤의 것만 세고, 리뷰, 대화 댓글 가운데 가장 늦은 시각을 낸다
  set_pr 7 OPEN MERGEABLE \
    "[$(review COMMENTED 2026-10-30T09:59:59Z),$(review COMMENTED 2026-10-30T10:30:00Z)]" \
    "[$(comment 2026-10-30T10:45:00Z),$(comment 2026-10-30T10:00:01Z)]"
  run_script "$1" "$WAIT" --repo o/r --since "7=$C" 7
  expect_rc 0; expect_out 'FEEDBACK 7 2026-10-30T10:45:00Z'
}
case_fb_review_latest() { # 리뷰가 가장 늦으면 그 시각이다
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T11:00:00Z)]" "[$(comment 2026-10-30T10:30:00Z)]"
  run_script "$1" "$WAIT" --repo o/r --since "7=$C" 7
  expect_rc 0; expect_out 'FEEDBACK 7 2026-10-30T11:00:00Z'
}
case_fb_cursor_equal() { # 커서와 같은 시각과 그 앞의 것은 세지 않는다(엄격한 >)
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED "$C"),$(review CHANGES_REQUESTED 2026-10-30T09:00:00Z)]" "[$(comment "$C")]"
  run_script "$1" "$WAIT" --repo o/r --timeout 1 --since "7=$C" 7
  expect_rc 3; expect_out 'TIMEOUT'
}
case_fb_no_cursor() { # --since 를 주지 않은 PR 은 모든 피드백을 센다
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED 2020-01-02T03:04:05Z)]"
  run_script "$1" "$WAIT" --repo o/r --timeout 2 7
  expect_rc 0; expect_out 'FEEDBACK 7 2020-01-02T03:04:05Z'
}
case_fb_excluded() { # 보류 리뷰(submittedAt null), Bot 의 리뷰, 댓글, 숨긴 댓글은 세지 않는다
  set_pr 7 OPEN MERGEABLE \
    "[$(review PENDING null),$(review COMMENTED 2026-10-30T11:00:00Z Bot)]" \
    "[$(comment 2026-10-30T11:00:00Z false Bot),$(comment 2026-10-30T11:00:00Z true)]"
  run_script "$1" "$WAIT" --repo o/r --timeout 1 --since "7=$C" 7
  expect_rc 3; expect_out 'TIMEOUT'
}
case_fb_deleted_author() { # author 가 null 인 지운 계정의 리뷰, 댓글은 센다
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T11:00:00Z null)]"
  set_pr 8 OPEN MERGEABLE '[]' "[$(comment 2026-10-30T12:00:00Z false null)]"
  run_script "$1" "$WAIT" --repo o/r --since "7=$C" --since "8=$C" 7 8
  expect_rc 0; expect_out $'FEEDBACK 7 2026-10-30T11:00:00Z\nFEEDBACK 8 2026-10-30T12:00:00Z'
}
case_fb_approved() { # APPROVED 리뷰도 센다 -- 수정 요청인지는 오케스트레이터가 가른다
  set_pr 7 OPEN MERGEABLE "[$(review APPROVED 2026-10-30T11:00:00Z)]"
  run_script "$1" "$WAIT" --repo o/r --since "7=$C" 7
  expect_rc 0; expect_out 'FEEDBACK 7 2026-10-30T11:00:00Z'
}
case_fb_other_ignored() { # 남의 PR 의 피드백은 보지 않는다(같은 피드백이 달린 이 실행의 PR 은 낸다)
  set_pr 5 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T11:00:00Z)]" "[$(comment 2026-10-30T11:00:00Z)]"
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T11:00:00Z)]" "[$(comment 2026-10-30T11:00:00Z)]"
  run_script "$1" "$WAIT" --repo o/r --timeout 2 --other 5 7
  expect_rc 0; expect_out 'FEEDBACK 7 2026-10-30T11:00:00Z'
}
case_fb_merged_closed() { # 병합되거나 닫힌 PR 은 피드백이 있어도 FEEDBACK 을 내지 않는다
  set_pr 7 MERGED UNKNOWN "[$(review COMMENTED 2026-10-30T11:00:00Z)]"
  set_pr 8 CLOSED UNKNOWN '[]' "[$(comment 2026-10-30T11:00:00Z)]"
  set_pr 9 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T11:00:00Z)]"
  run_script "$1" "$WAIT" --repo o/r 7 8 9
  expect_rc 0; expect_out $'MERGED 7\nCLOSED 8\nFEEDBACK 9 2026-10-30T11:00:00Z'
}
case_fb_with_conflict() { # 열린 PR 이면 CONFLICTING 과 FEEDBACK 을 같은 차례에 함께 낸다
  set_pr 7 OPEN CONFLICTING "[$(review COMMENTED 2026-10-30T11:00:00Z)]"
  run_script "$1" "$WAIT" --repo o/r --since "7=$C" 7
  expect_rc 0; expect_out $'CONFLICTING 7\nFEEDBACK 7 2026-10-30T11:00:00Z'
}
case_fb_since_32() { # bash:3.2 대리 시험에서도 도는 --since 호출(남의 PR 과 함께)
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T10:30:00Z)]"
  set_pr_out 7 'OPEN MERGEABLE 2026-10-30T10:30:00Z'
  set_pr 5 OPEN MERGEABLE
  run_script "$1" "$WAIT" --repo o/r --since "7=$C" --other 5 7
  expect_rc 0; expect_out 'FEEDBACK 7 2026-10-30T10:30:00Z'; expect_err_empty
  # 컨테이너의 스텁은 프로그램을 적용하지 않으므로, 받은 프로그램을 직접 본다
  grep -qF "> \"$C\"" "$STUB_DATA/jq_7" 2>/dev/null || bad "PR 7 의 --jq 에 커서가 박히지 않았다: $(cat "$STUB_DATA/jq_7" 2>/dev/null)"
  ! grep -q reviews "$STUB_DATA/jq_5" 2>/dev/null || bad "남의 PR 5 의 --jq 가 피드백을 본다: $(cat "$STUB_DATA/jq_5")"
}
case_fb_bad_since() { # --since 의 꼴이 틀리거나, 그 PR 이 위치 인자에 없거나, 같은 PR 을 두 번 주면 exit 2
  local a
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T11:00:00Z)]"; set_pr 5 OPEN MERGEABLE
  run_script native "$WAIT" --repo o/r --timeout 2 --since "7=$C" --other 5 7   # 맞는 꼴은 받는다
  expect_rc 0; expect_out 'FEEDBACK 7 2026-10-30T11:00:00Z'
  for a in '7=2026-10-30 10:00:00Z' '7=2026-10-30T10:00:00+09:00' '7=2026-10-30T10:00:00' '7=2026-10-30' '7=' \
           "=$C" "x=$C" "7:$C" "$C" "7=$C " "#7=$C" "PR7=$C" \
           '7=2026-10-30T1:00:00Z' '7=2026-1-30T10:00:00Z' '7=26-10-30T10:00:00Z' '7=12026-10-30T10:00:00Z'; do
    run_script native "$WAIT" --repo o/r --timeout 1 --since "$a" 7
    expect_rc 2; expect_out_empty
  done
  run_script native "$WAIT" --repo o/r --timeout 1 --since; expect_rc 2; expect_out_empty
  run_script native "$WAIT" --repo o/r --timeout 1 --since "8=$C" 7; expect_rc 2; expect_out_empty
  run_script native "$WAIT" --repo o/r --timeout 1 --since "5=$C" --other 5 7; expect_rc 2; expect_out_empty
  run_script native "$WAIT" --repo o/r --timeout 1 --since "7=$C" --since "7=$C" 7; expect_rc 2; expect_out_empty
}
case_wait_bad_repo() { # --repo 가 [HOST/]OWNER/REPO 꼴이 아니면 exit 2
  local r
  set_pr 7 OPEN MERGEABLE
  for r in foo /r o/ a/b/c/d; do
    run_script native "$WAIT" --repo "$r" --timeout 1 7
    expect_rc 2; expect_out_empty
  done
}
case_fb_broken() { # 응답, --jq 가 깨지면 실패로 센다(GH_FAILING)
  set_pr_raw 7 '{"data":{"repository":{"pullRequest":{"state":"OPEN","mergeable":"MERGEABLE","reviews":null,"comments":{"nodes":[]}}}}}'
  set_pr_raw 8 '{"data":{"repository":{"pullRequest":null}},"errors":[{"type":"NOT_FOUND","message":"Could not resolve to a PullRequest with the number of 8."}]}'
  set_pr 9 OPEN MERGEABLE "[$(review COMMENTED yesterday)]"
  set_pr 6 WEIRD MERGEABLE
  WAIT_PRS_MAX_FAIL=1 run_script "$1" "$WAIT" --repo o/r 6 7 8 9
  expect_rc 0
  [ "$(printf '%s\n' "$OUT" | wc -l)" = 4 ] || bad "GH_FAILING 네 줄이어야 하는데: '$OUT'"
  expect_out_has 'GH_FAILING 6 알 수 없는 응답: WEIRD MERGEABLE'
  expect_out_has 'GH_FAILING 7 '
  expect_out_has 'GH_FAILING 8 gh: Could not resolve to a PullRequest with the number of 8.'
  expect_out_has 'GH_FAILING 9 알 수 없는 응답: OPEN MERGEABLE yesterday'
}
case_fb_query_fields() { # 질의가 --jq 프로그램이 읽는 필드를 받는다(스텁은 질의를 보지 않고 fixture 전체에 프로그램을 적용한다)
  local f
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T11:00:00Z)]"
  run_script native "$WAIT" --repo o/r --timeout 1 7
  for f in state mergeable reviews submittedAt author __typename comments createdAt isMinimized; do
    grep -qw "$f" "$STUB_DATA/query_7" 2>/dev/null || bad "질의에 $f 가 없다: $(cat "$STUB_DATA/query_7" 2>/dev/null)"
  done
  for f in 'reviews(last: 100) @include(if: $feedback)' 'comments(last: 100) @include(if: $feedback)'; do
    grep -qF "$f" "$STUB_DATA/query_7" 2>/dev/null || bad "질의에 '$f' 가 없다"
  done
}
case_fb_query_args() { # 이 실행의 PR 은 -F feedback=true, 남의 PR 은 -F feedback=false. number 는 -F, owner/name/hostname 은 --repo 에서
  local a
  set_pr 7 OPEN MERGEABLE; set_pr 5 OPEN MERGEABLE
  run_script native "$WAIT" --repo https://ghe.example/o/r.git --timeout 1 --other 5 7
  expect_rc 3; expect_out 'TIMEOUT'
  for a in '-F feedback=true' '-F number=7' '-f owner=o' '-f name=r' '--hostname ghe.example'; do
    grep -qxF -- "$a" "$STUB_DATA/argv_7" 2>/dev/null || bad "PR 7 조회에 '$a' 가 없다: $(tr '\n' ' ' < "$STUB_DATA/argv_7" 2>/dev/null)"
  done
  grep -qxF -- '-F feedback=false' "$STUB_DATA/argv_5" 2>/dev/null || bad "남의 PR 5 조회가 -F feedback=false 가 아니다"
}
# ---- wait-prs.sh --show ----
# show_fixture -- 커서 C 앞뒤의 리뷰, 댓글과 빼야 할 것(보류, Bot, 숨김)을 고루 둔 PR 7 응답
show_fixture() {
  set_pr_raw 7 '{"data":{"repository":{"pullRequest":{"state":"OPEN","mergeable":"MERGEABLE",
    "reviews":{"nodes":[
      {"state":"COMMENTED","submittedAt":"2026-10-30T09:00:00Z","url":"u/r1","body":"old","author":{"login":"h","__typename":"User"},"comments":{"nodes":[]}},
      {"state":"CHANGES_REQUESTED","submittedAt":"2026-10-30T11:00:00Z","url":"u/r2","body":"fix","author":{"login":"h","__typename":"User"},
       "comments":{"nodes":[{"path":"a.sh","line":3,"originalLine":2,"url":"u/i1","body":"here"},{"path":"b.md","line":null,"originalLine":5,"url":"u/i2","body":"gone"}]}},
      {"state":"PENDING","submittedAt":null,"url":"u/r3","body":"draft","author":{"login":"h","__typename":"User"},"comments":{"nodes":[]}},
      {"state":"COMMENTED","submittedAt":"2026-10-30T12:00:00Z","url":"u/r4","body":"bot","author":{"login":"b","__typename":"Bot"},"comments":{"nodes":[]}}]},
    "comments":{"nodes":[
      {"createdAt":"2026-10-30T09:30:00Z","isMinimized":false,"url":"u/c1","body":"early","author":{"login":"h","__typename":"User"}},
      {"createdAt":"2026-10-30T12:30:00Z","isMinimized":false,"url":"u/c2","body":"q?","author":null},
      {"createdAt":"2026-10-30T12:40:00Z","isMinimized":true,"url":"u/c3","body":"hidden","author":{"login":"h","__typename":"User"}},
      {"createdAt":"2026-10-30T12:50:00Z","isMinimized":false,"url":"u/c4","body":"botc","author":{"login":"b","__typename":"Bot"}}]}}}}}'
}
case_show_after_cursor() { # 커서 뒤의 리뷰(인라인 자리는 line, 없으면 originalLine), 댓글만 한 줄 JSON 으로 낸다
  show_fixture
  run_script native "$WAIT" --show --repo o/r --since "7=$C" 7
  expect_rc 0; expect_err_empty
  expect_out '{"at":"2026-10-30T11:00:00Z","state":"CHANGES_REQUESTED","url":"u/r2","body":"fix","inline":[{"where":"a.sh:3","url":"u/i1","body":"here"},{"where":"b.md:5","url":"u/i2","body":"gone"}]}
{"at":"2026-10-30T12:30:00Z","url":"u/c2","body":"q?"}'
}
case_show_no_cursor() { # --since 가 없으면 빼야 할 것 말고는 모두 낸다. 커서와 같은 시각은 뺀다
  show_fixture
  run_script native "$WAIT" --show --repo o/r 7
  expect_rc 0
  [ "$(printf '%s\n' "$OUT" | wc -l)" = 4 ] || bad "네 줄이어야 하는데: '$OUT'"
  expect_out_has '"url":"u/r1"'; expect_out_has '"url":"u/c1"'
  run_script native "$WAIT" --show --repo o/r --since 7=2026-10-30T11:00:00Z 7
  expect_rc 0; expect_out '{"at":"2026-10-30T12:30:00Z","url":"u/c2","body":"q?"}'
  run_script native "$WAIT" --show --repo o/r --since 7=2026-10-30T12:30:00Z 7
  expect_rc 0; expect_out_empty
}
case_show_empty() { # 피드백이 없으면 아무것도 내지 않고 0
  set_pr 7 OPEN MERGEABLE; rm -f "$STUB_DATA/pr_7.out"   # 미리 정한 출력은 지켜보기의 것이다
  run_script native "$WAIT" --show --repo o/r 7
  expect_rc 0; expect_out_empty; expect_err_empty
}
case_show_query() { # $feedback 없는 질의로, 본문, URL, 인라인 자리를 받는다. number 는 -F, hostname 은 --repo 에서
  local f
  set_pr 7 OPEN MERGEABLE; rm -f "$STUB_DATA/pr_7.out"   # 미리 정한 출력은 지켜보기의 것이다
  run_script native "$WAIT" --show --repo ghe.example/o/r 7
  expect_rc 0
  for f in reviews submittedAt url body path line originalLine comments createdAt isMinimized __typename; do
    grep -qw "$f" "$STUB_DATA/query_7" 2>/dev/null || bad "질의에 $f 가 없다"
  done
  ! grep -q feedback "$STUB_DATA/query_7" "$STUB_DATA/argv_7" 2>/dev/null || bad "--show 가 feedback 변수를 쓴다"
  for f in '-F number=7' '-f owner=o' '-f name=r' '--hostname ghe.example'; do
    grep -qxF -- "$f" "$STUB_DATA/argv_7" 2>/dev/null || bad "조회에 '$f' 가 없다"
  done
}
case_show_gh_fail() { # 조회가 실패하면 gh 의 오류를 stderr 로 내고 1 (기다리거나 되풀이하지 않는다)
  run_script native "$WAIT" --show --repo o/r 6
  expect_rc 1; expect_out_empty
  case $ERR in *'no stub for PR 6'*) ;; *) bad "stderr 에 gh 의 오류가 없다: '$ERR'" ;; esac
}
case_show_bad_args() { # --show 에 지켜보기 옵션, PR 0개나 2개, 위치 인자에 없는 --since 를 주면 exit 2
  local a
  set_pr 7 OPEN MERGEABLE; set_pr 8 OPEN MERGEABLE
  for a in '--other 8 7' '--interval 5 7' '--timeout 5 7' '7 8' '' "--since 8=$C 7"; do
    # shellcheck disable=SC2086
    run_script native "$WAIT" --show --repo o/r $a
    expect_rc 2; expect_out_empty
  done
}
case_precomputed_vs_jq() { # PR 응답 fixture 를 쓰는 bash:3.2 경우의 미리 정한 출력이 같은 fixture 에 실제 jq 를 적용한 결과와 같다
  local c fn
  for c in "${CASES_32[@]}"; do
    fn=case_${c#*:case_}
    rm -rf "$STUB_DATA"; mkdir -p "$STUB_DATA"
    "$fn" native   # 다르면 run_script 가 mismatch 로 실패를 적는다
    compgen -G "$STUB_DATA/pr_*.json" >/dev/null || continue
    [ -s "$STUB_DATA/checked" ] || bad "$fn: 미리 정한 출력을 대조하지 못했다"
  done
  # 대조 자체의 시험: 틀린 미리 정한 출력은 잡힌다
  rm -rf "$STUB_DATA"; mkdir -p "$STUB_DATA"
  set_pr 7 OPEN MERGEABLE "[$(review COMMENTED 2026-10-30T11:00:00Z)]"
  set_pr_out 7 'OPEN MERGEABLE'
  ( cd "$TMP" && PATH="$STUB_BIN:$PATH" timeout 20 bash "$WAIT" --repo o/r 7 ) >/dev/null 2>&1   # run_script 는 mismatch 를 실패로 센다
  [ -s "$STUB_DATA/mismatch" ] || bad "틀린 미리 정한 출력('OPEN MERGEABLE')을 잡지 못했다"
}

case_wait_help() {
  run_script "$1" "$WAIT" -h
  expect_rc 0; expect_err_empty
  expect_out_has '--interval'
  case $(printf '%s\n' "$OUT" | tail -n 1) in '필요한 것: '*) ;; *) bad "마지막 줄이 '필요한 것' 이 아니다: '$(printf '%s\n' "$OUT" | tail -n 1)'" ;; esac
}
case_wait_no_args() {
  run_script "$1" "$WAIT"
  expect_rc 2; expect_out_empty
  [ -n "$ERR" ] || bad "인자 오류의 도움말은 stderr 로 나와야 한다"
}

# ---- in-flight.sh ----
case_flight_free() {
  local cfg=$TMP/cfg repo=$TMP/repo
  rm -rf "$cfg" "$repo"; mkdir -p "$cfg" "$repo"
  git -C "$repo" init -q -b main && git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  RC=0
  OUT=$(cd "$repo" && PATH="$STUB_BIN:$PATH" CLAUDE_CONFIG_DIR=$cfg timeout 20 bash "$FLIGHT" --repo o/r 77 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
  expect_rc 0; expect_out '#77 FREE'
}
case_flight_help() {
  run_script "$1" "$FLIGHT" -h
  expect_rc 0; expect_err_empty
  expect_out_has 'FREE'; expect_out_has 'in-flight.sh --peers [--repo owner/repo]'
  expect_out_has '스킬 디렉터리 내용이 설치본과 같다'
  case $(printf '%s\n' "$OUT" | tail -n 1) in '필요한 것: '*) ;; *) bad "마지막 줄이 '필요한 것' 이 아니다: '$(printf '%s\n' "$OUT" | tail -n 1)'" ;; esac
}
case_flight_no_args() {
  run_script "$1" "$FLIGHT"
  expect_rc 2; expect_out_empty
  [ -n "$ERR" ] || bad "인자 오류의 도움말은 stderr 로 나와야 한다"
}

# ---- in-flight.sh --peers: 세션 fixture ----
# 가짜 설정 디렉터리 $PCFG 아래에 세션 파일, 세션 기록, claim 을 둔다. 진짜 ~/.claude 는 건드리지 않는다.
# 저장소 $PREPO 에는 worktree $PWT 가 하나 걸려 있다. 살아 있는 pid 는 sleep 으로 세운다(procStart "-" 라 alive 가 pid 만 본다).
PEER_PIDS=()
peers_setup() {
  PCFG=$TMP/cfg PREPO=$TMP/repo PWT=$TMP/wt-5
  rm -rf "$PCFG" "$PREPO" "$PWT"; mkdir -p "$PCFG/sessions" "$PCFG/projects/x" "$PCFG/agent-dispatch/claims" "$PREPO"
  git -C "$PREPO" init -q -b main && git -C "$PREPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  git -C "$PREPO" worktree add -q -b feat/5 "$PWT"
}
live_pid() { sleep 60 >/dev/null 2>&1 & PEER_PIDS+=("$!"); LIVE=$!; }   # LIVE 에 살아 있는 pid
dead_pid() { sleep 0 & DEAD=$!; wait "$DEAD"; }                         # DEAD 에 끝난 pid
peers_teardown() { kill ${PEER_PIDS[@]+"${PEER_PIDS[@]}"} 2>/dev/null; PEER_PIDS=(); }
# fake_session <pid> <이름> <sessionId> <cwd>
fake_session() {
  printf '{"pid":%s,"procStart":"-","name":"%s","sessionId":"%s","cwd":"%s"}\n' "$1" "$2" "$3" "$4" > "$PCFG/sessions/$1.json"
}
# fake_transcript <sessionId> <cwd>... -- 세션 기록에 cwd 를 단 줄을 차례로 더한다
fake_transcript() {
  local sid=$1 c; shift
  for c; do printf '{"type":"user","cwd":"%s","message":{"content":"hi"}}\n' "$c"; done >> "$PCFG/projects/x/$sid.jsonl"
}
# fake_ask <sessionId> <cwd> <글> -- 세션 기록에 그 cwd 에서 사람이 친 지시 한 줄을 더한다
fake_ask() {
  printf '{"type":"user","cwd":"%s","message":{"content":"%s"}}\n' "$2" "$3" >> "$PCFG/projects/x/$1.jsonl"
}
# fake_claim <파일 이름> <pid> <이름> -- claims/<파일 이름> 에 그 세션이 맡았다는 표시
fake_claim() {
  printf '{"pid":%s,"procStart":"-","name":"%s","sessionId":"s-%s"}\n' "$2" "$3" "$2" > "$PCFG/agent-dispatch/claims/$1"
}
# fake_session_raw <pid> <JSON> -- 세션 파일에 JSON 을 그대로 쓴다(procStart 가 null 인 꼴 등)
fake_session_raw() { printf '%s\n' "$2" > "$PCFG/sessions/$1.json"; }
# fake_claim_ps <파일 이름> <pid> <이름> <procStart> -- fake_claim 의 procStart 를 정하는 변형(빈 문자열도 쓴다)
fake_claim_ps() {
  printf '{"pid":%s,"procStart":"%s","name":"%s","sessionId":"s-%s"}\n' "$2" "$4" "$3" "$2" > "$PCFG/agent-dispatch/claims/$1"
}
# run_flight_at <디렉터리> [인자...] -- 그 디렉터리 안에서 in-flight.sh 를 가짜 설정 디렉터리 $PCFG 로 돌린다
# GIT_CEILING_DIRECTORIES 를 $TMP 로 두어, TMPDIR 이 git 체크아웃 안이어도 $TMP 아래는 git 밖이다
run_flight_at() {
  local dir=$1; shift
  RC=0
  OUT=$(cd "$dir" && PATH="$STUB_BIN:$PATH" CLAUDE_CONFIG_DIR=$PCFG GIT_CEILING_DIRECTORIES=$TMP timeout 20 bash "$FLIGHT" "$@" 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
}
# run_peers [인자...] -- $PREPO 안에서 in-flight.sh --peers --repo o/r 를 돌린다
run_peers() { run_flight_at "$PREPO" --peers --repo o/r "$@"; }
case_peers_session_cwd() { # 세션 파일의 cwd 가 worktree 아래면 그 세션을 낸다
  peers_setup; live_pid
  fake_session "$LIVE" peer-a sa "$PWT/src"
  run_peers
  expect_rc 0; expect_out "peer-a"$'\t'"세션 파일 cwd $PWT/src"; expect_err_empty
  peers_teardown
}
case_peers_transcript_cwd() { # 세션 파일 cwd 는 밖이어도 기록의 cwd 가 worktree 면 낸다(이름이 이어 붙은 형제 경로는 아니다)
  peers_setup; live_pid
  fake_session "$LIVE" peer-b sb "$TMP/elsewhere"
  fake_transcript sb "$TMP/elsewhere" "$PWT" "$PWT/a/b" "$PWT/a" "$PWT-other"
  run_peers
  expect_rc 0; expect_out "peer-b"$'\t'"기록 cwd $PWT/a"; expect_err_empty   # 저장소 안의 마지막 것(첫 것, 최단, 최장이 아니다)
  peers_teardown
}
case_peers_claim() { # 이 저장소에 대한 claim 이 있으면 낸다(다른 저장소의 claim 은 보지 않는다)
  peers_setup; live_pid
  fake_session "$LIVE" peer-c sc "$TMP/elsewhere"
  fake_claim o_r_5.json "$LIVE" peer-c
  fake_claim o_r_x_9.json "$LIVE" peer-c
  run_peers
  expect_rc 0; expect_out "peer-c"$'\t'"claim #5"; expect_err_empty
  peers_teardown
}
case_peers_excluded() { # 죽은 세션, 자기 세션, 저장소 밖의 세션은 내지 않는다 -- 아무도 없으면 (없음), exit 0
  peers_setup; live_pid; dead_pid
  fake_session "$DEAD" peer-dead sd "$PREPO"; fake_transcript sd "$PWT"; fake_claim o_r_5.json "$DEAD" peer-dead
  fake_session $$ peer-self ss "$PREPO"; fake_transcript ss "$PWT"; fake_claim o_r_6.json $$ peer-self   # 하네스가 in-flight 의 조상이다
  fake_session "$LIVE" peer-far sf "$TMP/elsewhere"
  run_peers
  expect_rc 0; expect_out '(없음)'; expect_err_empty
  peers_teardown
}
case_peers_main_checkout() { # 세션 파일 cwd 가 주 체크아웃(git worktree list 의 첫 줄)이어도 낸다
  peers_setup; live_pid
  fake_session "$LIVE" peer-m sm "$PREPO"
  run_peers
  expect_rc 0; expect_out "peer-m"$'\t'"세션 파일 cwd $PREPO"; expect_err_empty
  peers_teardown
}
case_peers_rejects_number() { # --peers 는 이슈 번호를 받지 않는다
  peers_setup
  run_peers 5
  expect_rc 2; expect_out_empty
  [ -n "$ERR" ] || bad "stderr 에 이유가 없다"
}
case_peers_outside_git() { # 체크아웃 밖에서 돌리면 이유를 stderr 에 내고 exit 2(TMPDIR 이 git 안이어도 맞다)
  peers_setup; rm -rf "$TMP/nogit"; mkdir -p "$TMP/nogit"
  run_flight_at "$TMP/nogit" --peers --repo o/r
  expect_rc 2; expect_out_empty
  case $ERR in *'git 저장소 안에서 돌려라'*) ;; *) bad "stderr 에 이유가 없다: '$ERR'" ;; esac
}
# 사람 지시의 #N: 이 저장소에서 일한 세션은 맨 #N, 다른 저장소의 세션은 이 저장소를 밝힌 참조만 MAYBE
ask_case() { # <세션 cwd> <지시 글> <기대 출력(일부, 빈 값이면 FREE 만)> [--repo 값, 기본 o/r]
  peers_setup; live_pid
  fake_session "$LIVE" peer-q sq "$1"; fake_ask sq "$1" "$2"
  run_flight_at "$PREPO" --repo "${4:-o/r}" 7
  expect_rc 0
  if [ -n "$3" ]; then expect_out_has "$3"; else expect_out '#7 FREE'; fi
  peers_teardown
}
case_flight_ask_other_repo_bare() { ask_case "$TMP/other-repo" 'work on #7 now' ''; }
case_flight_ask_main_checkout_bare() { ask_case "$TMP/repo" 'work on #7 now' '세션 peer-q 의 사람 지시에 #7 이 나온다(이 저장소에서 일한 세션) -- 그 세션에 물어 확인'; }
case_flight_ask_other_worktree_bare() {
  peers_setup; git -C "$PREPO" worktree add -q -b feat/9 "$TMP/wt-9"
  live_pid; fake_session "$LIVE" peer-q sq "$TMP/wt-9"; fake_ask sq "$TMP/wt-9" 'see #7'
  run_flight_at "$PREPO" --repo o/r 7
  expect_rc 0; expect_out_has '#7 MAYBE'; expect_out_has '세션 peer-q 의 사람 지시에 #7 이 나온다(이 저장소에서 일한 세션) -- 그 세션에 물어 확인'
  peers_teardown; git -C "$PREPO" worktree remove --force "$TMP/wt-9"
}
case_flight_ask_other_repo_qualified() { ask_case "$TMP/other-repo" 'see O/R#7.' '세션 peer-q 의 사람 지시에 o/r#7 참조가 나온다(다른 저장소의 세션) -- 그 세션에 물어 확인'; }
case_flight_ask_other_repo_url() { ask_case "$TMP/other-repo" 'see https://github.com/o/r/pull/7' '세션 peer-q 의 사람 지시에 o/r#7 참조가 나온다(다른 저장소의 세션) -- 그 세션에 물어 확인'; }
case_flight_ask_other_repo_x_prefix() { ask_case "$TMP/other-repo" 'see xo/r#7' ''; }
case_flight_ask_other_repo_foo_prefix() { ask_case "$TMP/other-repo" 'see foo/r#7' ''; }
case_flight_ask_other_repo_digit_prefix() { ask_case "$TMP/other-repo" 'see 2o/r#7' ''; }
case_flight_ask_other_repo_dash_suffix() { ask_case "$TMP/other-repo" 'see o/r-x#7' ''; }
case_flight_ask_other_repo_underscore_suffix() { ask_case "$TMP/other-repo" 'see o/r_x#7' ''; }
case_flight_ask_other_repo_dot_prefix() { ask_case "$TMP/other-repo" 'see .o/r#7' ''; }
case_flight_ask_other_repo_dash_prefix() { ask_case "$TMP/other-repo" 'see -o/r#7' ''; }
case_flight_ask_other_repo_other_name() { ask_case "$TMP/other-repo" 'see o/x#7' ''; }
case_flight_ask_other_repo_longer_number() { ask_case "$TMP/other-repo" 'see o/r#77' ''; }
case_flight_ask_other_repo_longer_url_number() { ask_case "$TMP/other-repo" 'see https://github.com/o/r/issues/77' ''; }
case_flight_ask_other_repo_second_occurrence() { ask_case "$TMP/other-repo" 'see xo/r#7 then o/r#7' '세션 peer-q 의 사람 지시에 o/r#7 참조가 나온다(다른 저장소의 세션) -- 그 세션에 물어 확인'; }
case_flight_ask_other_repo_issue_url() { ask_case "$TMP/other-repo" 'https://github.com/o/r/issues/7#issuecomment-1' '세션 peer-q 의 사람 지시에 o/r#7 참조가 나온다(다른 저장소의 세션) -- 그 세션에 물어 확인'; }
case_flight_ask_repo_case_insensitive() { ask_case "$TMP/other-repo" 'see o/r#7' '#7 MAYBE' O/R; }
case_flight_ask_same_repo_longer_number() { ask_case "$TMP/repo" 'work on #75 now' ''; }
case_flight_ask_dot_in_repo() { # repo 의 . 은 아무 글자가 아니다
  peers_setup; live_pid
  fake_session "$LIVE" peer-q sq "$TMP/other-repo"; fake_ask sq "$TMP/other-repo" 'see oXr#7'
  run_flight_at "$PREPO" --repo o.r 7
  expect_rc 0; expect_out '#7 FREE'
  peers_teardown
}
# 판정 모드와 --release 도 --peers 가 고친 세션 수집(.cwd 조립)과 모드 분기를 쓴다 -- 그 회귀를 지킨다
case_flight_busy_transcript_cwd() { # 기록 cwd 가 그 이슈의 worktree 면 BUSY
  peers_setup; live_pid
  fake_session "$LIVE" peer-b sb "$TMP/elsewhere"; fake_transcript sb "$PWT"
  run_flight_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has "세션 peer-b 이 worktree $PWT 에서 일한다"
  peers_teardown
}
case_flight_maybe_then_busy() { # 앞선 근거가 MAYBE 여도 뒤의 BUSY 근거가 판정이 된다: Refs 만 있는 PR + 그 worktree 의 세션, Closes 가 있는 PR
  peers_setup; live_pid
  fake_session "$LIVE" peer-m sm "$PWT"
  echo '[{"number":9,"title":"t","headRefName":"b9","body":"Refs #5\nRefs #6"},{"number":10,"title":"t","headRefName":"b10","body":"Closes #6"}]' > "$STUB_DATA/pr_list"
  run_flight_at "$PREPO" --repo o/r 5 6
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has "세션 peer-m 이 worktree $PWT 에서 일한다"; expect_out_has '#6 BUSY'
  rm -f "$STUB_DATA/pr_list"; peers_teardown
}
case_flight_held_then_maybe() { # HELD 뒤의 MAYBE 근거는 판정을 올리고, MAYBE 뒤의 HELD 근거는 내리지 않는다
  peers_setup; live_pid
  git -C "$PREPO" worktree add -q -b feat/6 "$TMP/wt-6"
  fake_session "$LIVE" peer-q sq "$TMP/repo"; fake_ask sq "$TMP/repo" 'work on #5 now'
  echo '[{"number":9,"title":"t","headRefName":"b9","body":"Refs #6"}]' > "$STUB_DATA/pr_list"
  run_flight_at "$PREPO" --repo o/r 5 6
  expect_rc 0; expect_out_has '#5 MAYBE'; expect_out_has "worktree $PWT [feat/5]"; expect_out_has '세션 peer-q 의 사람 지시에 #5 이 나온다'
  expect_out_has '#6 MAYBE'; expect_out_has "worktree $TMP/wt-6 [feat/6]"
  rm -f "$STUB_DATA/pr_list"; peers_teardown; git -C "$PREPO" worktree remove --force "$TMP/wt-6"
}
case_flight_busy_session_cwd() { # 세션 파일 cwd 가 그 이슈의 worktree 면 BUSY
  peers_setup; live_pid
  fake_session "$LIVE" peer-s ss2 "$PWT"
  run_flight_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has "세션 peer-s 이 worktree $PWT 에서 일한다"
  peers_teardown
}
case_flight_release() { # --release 는 판정으로 새지 않고 표시를 지운다
  peers_setup
  fake_session $$ me sme "$PREPO"; fake_claim o_r_5.json $$ me   # 하네스가 in-flight 의 조상이다
  run_flight_at "$PREPO" --release --repo o/r 5
  expect_rc 0; expect_out 'released #5'; expect_err_empty
  [ ! -e "$PCFG/agent-dispatch/claims/o_r_5.json" ] || bad "claim 파일이 남았다"
}

# ---- in-flight.sh: --repo 와 체크아웃의 저장소 대조
# mm_setup [origin URL] -- peers_setup 에 origin 을 더한다. gh 는 물은 이름을 그대로 정식 이름으로 답한다(mm_names 로 바꾼다)
mm_setup() {
  peers_setup
  git -C "$PREPO" remote add origin "${1:-https://github.com/me/other.git}"
  rm -f "$STUB_DATA/names" "$STUB_DATA/fail_name"
}
mm_names() { printf '%s\n' "$@" > "$STUB_DATA/names"; }  # '<물은 이름> <정식 이름>'...
# 가짜 github URL 을 origin 으로 두므로 git fetch 가 네트워크로 나가지 않게 막고, 사용자 설정의 URL 바꿔 쓰기도 끊는다
mm_run() { GIT_ALLOW_PROTOCOL=file GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 run_flight_at "$PREPO" "$@"; }
mm_reject() { # <--repo 값> <in-flight 인자...>
  local repo=$1; shift
  mm_run --repo "$repo" "$@"
  expect_rc 2; expect_out_empty
  local want="in-flight: --repo $repo 를 가리키는 remote 가 이 체크아웃($PREPO)에 없다. $repo 의 체크아웃에서 다시 돌려라(맞는 체크아웃이면 git remote add 로 더한다)"
  [ "$ERR" = "$want" ] || bad "stderr 가 '$want' 이어야 하는데 '$ERR'"
}
mm_pass() { # <in-flight 인자...> -- gh 가 져도 통과한다(URL 만으로 맞는다)
  : > "$STUB_DATA/fail_name"
  mm_pass_gh "$@"
}
mm_pass_gh() {
  mm_run "$@" 77
  expect_rc 0; expect_out '#77 FREE'; expect_err_empty
}
case_flight_repo_false_held() {
  mm_setup; git -C "$PREPO" branch feat/77-x
  mm_reject o/r 77
}
case_flight_repo_false_free() {
  mm_setup
  mm_reject o/r 77
  mm_reject o/r --peers
}
case_flight_repo_hides_token() {
  mm_setup 'https://u:SECRET@github.com/me/other.git'
  mm_reject o/r 77
}
case_flight_repo_similar_tail() {
  mm_setup https://github.com/xo/r.git;  mm_reject o/r 77
  mm_setup https://github.com/o/r2.git;  mm_reject o/r 77
  mm_setup https://github.com/o/axb.git; mm_reject o/a.b 77
}
case_flight_repo_scp() { # ssh 별칭 호스트도 scp 꼴이다
  mm_setup git@github.com:o/r.git; mm_pass --repo o/r
  mm_setup gh-work:o/r.git;        mm_pass --repo o/r
}
case_flight_repo_ssh_port() { mm_setup ssh://git@ssh.github.com:443/o/r.git/; mm_pass --repo o/r; }
case_flight_repo_case() {
  mm_setup https://github.com/o/r.git; mm_pass --repo O/R
  mm_setup https://github.com/O/R.git; mm_pass --repo o/r
}
case_flight_repo_host() { # scp 꼴이라 HOST 를 떼지 않으면 경로 끝이 맞지 않는다
  mm_setup git@github.com:o/r.git; mm_pass --repo github.com/o/r
}
case_flight_repo_upstream() {
  mm_setup https://github.com/me/r.git
  git -C "$PREPO" remote add upstream https://github.com/o/r.git
  mm_pass --repo o/r
}
case_flight_repo_no_remote() {
  mm_setup; git -C "$PREPO" remote remove origin
  mm_pass --repo o/r
}
case_flight_repo_omitted() { mm_setup; mm_pass; }
case_flight_repo_claim_release() {
  mm_setup; fake_session $$ me sme "$PREPO"
  mm_run --claim --repo o/r 77; expect_rc 0; expect_out 'claimed #77'; expect_err_empty
  mm_run --release --repo o/r 77; expect_rc 0; expect_out 'released #77'; expect_err_empty
}
case_flight_repo_renamed() {
  mm_setup https://github.com/o/old.git
  mm_reject o/r 77
  mm_names 'o/old o/r'; mm_pass_gh --repo o/r
  mm_names 'github.com/o/old o/r' 'github.com/o/r o/r'; mm_pass_gh --repo github.com/o/r
  mm_names 'github.com/o/r o/r'; mm_reject github.com/o/r 77
}
case_flight_repo_gh_fails() { # 정식 이름을 못 읽으면 같다고 보지 않는다
  mm_setup; : > "$STUB_DATA/fail_name"
  mm_reject o/r 77
}
case_flight_repo_remote_gh_fails() { # --repo 는 풀렸는데 remote 의 이름을 못 읽으면 그 remote 를 같다고 보지 않는다
  mm_setup; mm_names 'me/other FAIL'
  mm_reject o/r 77
}
case_flight_repo_gh_empty() {
  mm_setup; mm_names 'o/r EMPTY' 'me/other EMPTY'
  mm_reject o/r 77
}
case_flight_repo_renamed_urls() { # 이름이 바뀐 저장소의 remote 가 scp 꼴이거나 / 로 끝나도 OWNER/REPO 를 뽑는다
  mm_setup git@github.com:o/old.git; mm_names 'o/old o/r'; mm_pass_gh --repo o/r
  mm_setup https://github.com/o/old.git/; mm_names 'o/old o/r'; mm_pass_gh --repo o/r
}
case_flight_repo_renamed_host() { # --repo 가 옛 이름이면 그 HOST 에 묻는다
  mm_setup https://ghe.x/o/new.git; mm_names 'ghe.x/o/old o/new' 'ghe.x/o/new o/new'
  mm_pass_gh --repo ghe.x/o/old
}
case_flight_repo_before_fetch() {
  mm_setup; git init -q --bare "$PREPO.other.git"; git -C "$PREPO" remote set-url origin "$PREPO.other.git"
  git -C "$PREPO" push -q origin HEAD:refs/heads/new; git -C "$PREPO" update-ref -d refs/remotes/origin/new
  mm_reject o/r 77
  ! git -C "$PREPO" show-ref --verify -q refs/remotes/origin/new || bad "거부하기 전에 fetch 했다"
}
case_flight_repo_keeps_claim() { # 검사가 죽은 claim 지우기보다 앞이다
  mm_setup; dead_pid; fake_claim o_r_77.json "$DEAD" peer-dead
  mm_reject o/r 77
  [ -e "$PCFG/agent-dispatch/claims/o_r_77.json" ] || bad "죽은 세션의 claim 파일이 지워졌다"
}
case_flight_repo_claim_key() {
  peers_setup; fake_session $$ me sme "$PREPO"
  run_flight_at "$PREPO" --claim --repo O/R 77; expect_rc 0; expect_out 'claimed #77'
  rm "$PCFG/sessions/$$.json"   # 이제 다른 세션의 눈으로 본다
  run_flight_at "$PREPO" --repo o/r 77; expect_rc 0; expect_out_has '#77 BUSY'; expect_out_has 'claim: 세션 me 이 맡았다'
}

# repo_remote_body <스크립트> -- repo_remote 함수의 글
repo_remote_body() { awk '/^repo_remote\(\) \{$/{f=1} f; f && /^\}$/{exit}' "$1"; }
case_static_repo_remote() { # 두 스크립트는 단독으로 돌아 함수를 각각 갖는다 -- 같은 글이어야 한다
  local a b; a=$(repo_remote_body "$FLIGHT"); b=$(repo_remote_body "$SCRIPTS/land.sh")
  [ -n "$a" ] || bad "in-flight.sh 에 repo_remote 가 없다"
  [ "$a" = "$b" ] || bad "in-flight.sh 와 land.sh 의 repo_remote 가 다르다"
}

# ---- in-flight.sh: 빈 문자열, null 필드가 값을 밀지 않는다 ----
case_flight_empty_name_busy() { # "name":"" 세션이 기록 cwd 로 worktree 에 있으면 BUSY(이름 자리는 -)
  peers_setup; live_pid
  fake_session "$LIVE" "" sb "$TMP/elsewhere"; fake_transcript sb "$PWT"
  run_flight_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has "세션 - 이 worktree $PWT 에서 일한다"
  peers_teardown
}
case_peers_empty_name_transcript() { # "name":"" 세션은 --peers 에서 이름이 - 이고 기록 cwd 로 나온다
  peers_setup; live_pid
  fake_session "$LIVE" "" sb "$TMP/elsewhere"; fake_transcript sb "$PWT"
  run_peers
  expect_rc 0; expect_out "-"$'\t'"기록 cwd $PWT"; expect_err_empty
  peers_teardown
}
case_peers_empty_name_session_cwd() { # "name":"" 세션은 sessionId 를 이름으로 달지 않는다
  peers_setup; live_pid
  fake_session "$LIVE" "" sid-xyz "$PWT/src"
  run_peers
  expect_rc 0; expect_out "-"$'\t'"세션 파일 cwd $PWT/src"; expect_err_empty
  peers_teardown
}
# claim_alive_check <claim JSON> -- 살아 있는 pid 의 claim: 판정 BUSY, 파일 유지, --peers 에 claim #5
claim_alive_check() {
  peers_setup; live_pid
  fake_session "$LIVE" peer-x sx "$TMP/elsewhere"
  printf "$1\n" "$LIVE" > "$PCFG/agent-dispatch/claims/o_r_5.json"
  run_flight_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has 'claim: 세션 peer-x 이 맡았다'
  [ -e "$PCFG/agent-dispatch/claims/o_r_5.json" ] || bad "살아 있는 세션의 claim 파일이 지워졌다"
  run_peers
  expect_rc 0; expect_out "peer-x"$'\t'"claim #5"; expect_err_empty
  peers_teardown
}
case_flight_empty_procstart_claim() { claim_alive_check '{"pid":%s,"procStart":"","name":"peer-x"}'; }
case_flight_null_procstart_claim() { claim_alive_check '{"pid":%s,"procStart":null,"name":"peer-x"}'; }
case_flight_missing_procstart_claim() { claim_alive_check '{"pid":%s,"name":"peer-x"}'; }
case_peers_empty_procstart_session() { # 세션 파일의 procStart 가 빈 문자열이어도 이름이 밀리지 않는다
  peers_setup; live_pid
  fake_session_raw "$LIVE" "{\"pid\":$LIVE,\"procStart\":\"\",\"name\":\"peer-p\",\"sessionId\":\"sp\",\"cwd\":\"$PWT/src\"}"
  run_peers
  expect_rc 0; expect_out "peer-p"$'\t'"세션 파일 cwd $PWT/src"; expect_err_empty
  peers_teardown
}
case_peers_null_procstart_session() { # procStart 가 null 이어도 같다
  peers_setup; live_pid
  fake_session_raw "$LIVE" "{\"pid\":$LIVE,\"procStart\":null,\"name\":\"peer-p\",\"sessionId\":\"sp\",\"cwd\":\"$PWT/src\"}"
  run_peers
  expect_rc 0; expect_out "peer-p"$'\t'"세션 파일 cwd $PWT/src"; expect_err_empty
  peers_teardown
}
case_flight_outside_git() { # 판정 모드를 체크아웃 밖에서 돌리면 이유를 stderr 에 내고 exit 2
  peers_setup; rm -rf "$TMP/nogit"; mkdir -p "$TMP/nogit"
  run_flight_at "$TMP/nogit" --repo o/r 5
  expect_rc 2; expect_out_empty
  case $ERR in *'git 저장소 안에서 돌려라'*) ;; *) bad "stderr 에 이유가 없다: '$ERR'" ;; esac
}

# unreadable_claim_check <claim 파일에 쓸 내용> -- 읽을 수 없는 claim 이 판정을 막지 않는다
# (이슈 7 은 worktree 가 없어 원래 FREE 다 -- 판정을 올리는 변이가 보인다)
unreadable_claim_check() {
  peers_setup
  printf '%s' "$1" > "$PCFG/agent-dispatch/claims/o_r_7.json"
  run_flight_at "$PREPO" --repo o/r 7 6
  expect_rc 0
  printf '%s\n' "$OUT" | grep -x '#7 FREE' >/dev/null || bad "'#7 FREE' 줄이 없다: $OUT"
  printf '%s\n' "$OUT" | grep -x '#6 FREE' >/dev/null || bad "'#6 FREE' 줄이 없다: $OUT"
  expect_out_has "claim: 읽을 수 없는 표시 $PCFG/agent-dispatch/claims/o_r_7.json"
  [ -e "$PCFG/agent-dispatch/claims/o_r_7.json" ] || bad "읽을 수 없는 claim 파일이 지워졌다"
}
case_flight_empty_claim_file() { unreadable_claim_check ''; }
case_flight_broken_claim_file() { unreadable_claim_check '{"pid":12'; }
case_flight_claim_atomic() { # --claim 뒤에 임시 파일이 남지 않고 claim 은 JSON 이며, 다시 쓰면 새 파일(inode)이다
  peers_setup
  fake_session $$ me sme "$PREPO"
  run_flight_at "$PREPO" --claim --repo o/r 5
  expect_rc 0; expect_out 'claimed #5'
  local cf="$PCFG/agent-dispatch/claims/o_r_5.json" i1 i2
  jq -e .pid "$cf" >/dev/null || bad "claim 파일이 JSON 이 아니다"
  i1=$(ls -i "$cf" | awk '{print $1}')
  run_flight_at "$PREPO" --claim --repo o/r 5
  expect_rc 0
  i2=$(ls -i "$cf" | awk '{print $1}')
  [ "$i1" != "$i2" ] || bad "claim 파일의 inode 가 그대로다(직접 썼다): $i1"
  local left; left=$(ls -A "$PCFG/agent-dispatch/claims")
  [ "$left" = o_r_5.json ] || bad "claims 에 다른 파일이 남았다: $left"
}
# claim_bad_self_check <세션 파일에 쓸 내용> -- 자기 세션 파일을 못 읽으면 --claim 은 실패하고 claim 도 임시 파일도 남기지 않는다
claim_bad_self_check() {
  peers_setup
  printf '%s' "$1" > "$PCFG/sessions/$$.json"
  run_flight_at "$PREPO" --claim --repo o/r 5
  [ "$RC" -ne 0 ] || bad "exit 0 으로 끝났다: $OUT"
  case $ERR in *'세션 파일을 읽지 못해'*) ;; *) bad "stderr 에 이유가 없다: '$ERR'" ;; esac
  local left; left=$(ls -A "$PCFG/agent-dispatch/claims")
  [ -z "$left" ] || bad "claims 에 파일이 남았다: $left"
}
case_flight_claim_broken_self() { claim_bad_self_check '{"pid":'; }
case_flight_claim_empty_self() { claim_bad_self_check ''; }
case_flight_claim_nopid_self() { claim_bad_self_check '{}'; }
case_flight_claim_dir_slot() { # 표시 자리가 디렉터리면 --claim 은 실패하고 아무것도 더하지 않는다
  peers_setup
  fake_session $$ me sme "$PREPO"
  mkdir "$PCFG/agent-dispatch/claims/o_r_5.json"
  run_flight_at "$PREPO" --claim --repo o/r 5
  [ "$RC" -ne 0 ] || bad "exit 0 으로 끝났다: $OUT"
  case $ERR in *'표시 자리가 디렉터리다'*) ;; *) bad "stderr 에 이유가 없다: '$ERR'" ;; esac
  [ -z "$(ls -A "$PCFG/agent-dispatch/claims/o_r_5.json")" ] || bad "디렉터리 안에 파일이 생겼다"
  [ "$(ls -A "$PCFG/agent-dispatch/claims")" = o_r_5.json ] || bad "claims 에 다른 파일이 생겼다"
}

# public monitor CLI에 대한 OMP 유닛/통합 fixture: mock 프로세스, header, lease, JSONL만 사용한다.
case_omp_monitor_protocol() {
  python3 -B "$(dirname "$FLIGHT")/test-omp-monitor.py" MonitorTests || bad "내부 OMP unittest 실패(exit $?)"
}

# ---- in-flight --agent: 서브에이전트의 정체 판정(흔적: 기록, 기록에 나온 task 출력, --path 아래 파일) ----
# $PCFG/projects/x/<세션 id>/subagents/agent-<id>.jsonl 이 그 agent 의 기록이다(하네스의 배치). 이슈의 scratch 는 $AS,
# 하네스의 공용 task 출력 디렉터리는 $AT 다. 낡은 흔적은 touch -t 202601010000 으로 만든다.
agent_setup() {
  PCFG=$TMP/cfg AS=$TMP/scratch-65 AT=$TMP/tasks
  rm -rf "$PCFG" "$AS" "$AT" "$TMP/nogit"; mkdir -p "$PCFG/projects/x/sid1/subagents" "$AS" "$AT" "$TMP/nogit"
  AGENT_LOG=$PCFG/projects/x/sid1/subagents/agent-a65.jsonl
}
# fake_agent_log [<task 출력 경로>...] -- 기록 a65 를 쓴다. 출력 경로마다 하네스가 백그라운드 실행에 다는 문구의 줄을 더한다
fake_agent_log() {
  local o
  printf '{"type":"user","isSidechain":true,"agentId":"a65","message":{"role":"user","content":"go"}}\n' > "$AGENT_LOG"
  for o; do
    printf '{"type":"user","isSidechain":true,"agentId":"a65","message":{"role":"user","content":[{"type":"tool_result","content":"Command running in background with ID: b1. Output is being written to: %s. You will be notified when it completes \\u2014 do not poll that file.\\nSession cwd remains /x","is_error":false}]}}\n' "$o" >> "$AGENT_LOG"
  done
}
stale() { touch -t 202601010000 "$@"; }
age_secs() { perl -e '$t = time - $ARGV[0]; utime $t, $t, @ARGV[1..$#ARGV]' -- "$@"; }   # <초> <파일>... -- mtime 을 그만큼 앞으로
at_epoch() { perl -e 'utime $ARGV[0], $ARGV[0], @ARGV[1..$#ARGV]' -- "$@"; }   # <epoch> <파일>... -- mtime 을 그 시각으로
fmt_epoch() { perl -MPOSIX -e 'print strftime("%Y-%m-%d %H:%M", localtime($ARGV[0]))' "$1"; }   # 근거 줄의 시각 꼴
run_agent() { run_flight_at "$TMP/nogit" --agent "$@"; }
# run_agent_now <epoch> [인자...] -- PATH 앞의 가짜 date 가 `date +%s` 에 그 epoch 를 낸다(시계를 고정해 경계를 본다)
run_agent_now() {
  local now=$1; shift
  mkdir -p "$TMP/datestub"
  printf '#!/bin/sh\nif [ "$1" = +%%s ]; then echo %s; else exec %s "$@"; fi\n' "$now" "$(command -v date)" > "$TMP/datestub/date"
  chmod +x "$TMP/datestub/date"
  RC=0
  OUT=$(cd "$TMP/nogit" && PATH="$TMP/datestub:$PATH" CLAUDE_CONFIG_DIR=$PCFG timeout 20 bash "$FLIGHT" --agent "$@" 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
}
first_line() { printf '%s\n' "$OUT" | head -n 1; }
case_agent_fresh_log() { # 기록이 새것이면 WORKING, 분은 0, 가장 늦은 흔적은 기록. 출력 문구가 없으면 근거 줄로 남긴다
  agent_setup; fake_agent_log
  run_agent a65
  expect_rc 0; expect_err_empty
  [ "$(first_line)" = "WORKING a65 0 $AGENT_LOG" ] || bad "첫 줄이 'WORKING a65 0 $AGENT_LOG' 가 아니다: '$OUT'"
  expect_out_has '    출력 파일을 찾지 못했다'
}
case_agent_unknown() { # 그 id 의 기록이 없으면 UNKNOWN, exit 0 (다른 agent 의 기록은 보지 않는다)
  agent_setup; fake_agent_log
  run_agent b77
  expect_rc 0
  [ "$(first_line)" = 'UNKNOWN b77 - -' ] || bad "첫 줄이 'UNKNOWN b77 - -' 가 아니다: '$OUT'"
}
case_agent_fresh_output() { # 기록은 낡았어도 기록에 나온 task 출력이 새것이면 WORKING, 가장 늦은 흔적은 그 출력
  agent_setup
  stale_out=$AT/bold.output; : > "$stale_out"; : > "$AT/bnew.output"
  fake_agent_log "$stale_out" "$AT/bnew.output"; stale "$AGENT_LOG" "$stale_out"
  run_agent a65
  expect_rc 0
  [ "$(first_line)" = "WORKING a65 0 $AT/bnew.output" ] || bad "첫 줄이 'WORKING a65 0 $AT/bnew.output' 가 아니다: '$OUT'"
  expect_out_has "    출력 파일 2개, 가장 늦은 것 "
  case $OUT in *'출력 파일을 찾지 못했다'*) bad "출력 파일을 찾았는데 못 찾았다고 했다: '$OUT'" ;; esac
}
case_agent_fresh_path() { # 기록, 출력은 낡았어도 --path 아래 파일이 새것이면 WORKING
  agent_setup; fake_agent_log; stale "$AGENT_LOG"
  mkdir -p "$AS/sub"; : > "$AS/sub/run.log"
  run_agent a65 --path "$TMP/no-such-wt" --path "$AS"
  expect_rc 0
  [ "$(first_line)" = "WORKING a65 0 $AS/sub/run.log" ] || bad "첫 줄이 'WORKING a65 0 $AS/sub/run.log' 가 아니다: '$OUT'"
  expect_out_has "    경로가 없다: $TMP/no-such-wt"
}
case_agent_incident() { # 사고 재연: 흔적이 모두 낡았고 scratch 의 로그를 기다리는 루프가 살아 있다 -> STALLED, 근거 줄에 그 pid
  agent_setup; : > "$AT/b1.output"; fake_agent_log "$AT/b1.output"
  : > "$AS/ctl3.log"; mkdir -p "$AS/node_modules/x" "$AS/.git"; : > "$AS/node_modules/x/new.js"; : > "$AS/.git/index"
  stale "$AGENT_LOG" "$AT/b1.output"; touch -t 202601011200 "$AS/ctl3.log"
  bash -c 'until grep -q "^never$" "$1"; do sleep 1; done' loop "$AS/ctl3.log" >/dev/null 2>&1 &
  PEER_PIDS+=("$!"); local loop_pid=$!
  bash -c 'sleep 60; :' sib "$AS-other/x.log" >/dev/null 2>&1 &
  PEER_PIDS+=("$!"); local sib_pid=$!
  run_agent a65 --path "$AS"
  expect_rc 0
  case $(first_line) in "STALLED a65 "*" $AS/ctl3.log") ;; *) bad "첫 줄이 'STALLED a65 <분> $AS/ctl3.log' 가 아니다: '$OUT'" ;; esac
  expect_out_has "    프로세스 $loop_pid "
  expect_out_has "    가장 늦은 흔적 2026-01-01 12:00 $AS/ctl3.log"
  case $OUT in *"프로세스 $sib_pid "*) bad "이름이 이어 붙은 형제 경로($AS-other)의 프로세스를 냈다: '$OUT'" ;; esac
  case $OUT in *in-flight.sh*) bad "감시(in-flight.sh) 자신을 프로세스로 냈다: '$OUT'" ;; esac
  peers_teardown
}
case_agent_incident2() { # 두 번째 사례(#2988): 프로세스 없음, worktree 에 커밋하지 않은 수정, 흔적이 모두 15분 넘게 그대로 -> 기본값으로 STALLED
  agent_setup; fake_agent_log
  local wt=$TMP/wt-2988
  rm -rf "$wt"; mkdir -p "$wt"
  git -C "$wt" init -q -b main && printf 'a\n' > "$wt/ci.yml" && git -C "$wt" add ci.yml \
    && git -C "$wt" -c user.name=t -c user.email=t@t commit -q -m 'fix(ci): draft'
  printf 'b\n' >> "$wt/ci.yml"
  [ -n "$(git -C "$wt" status --porcelain)" ] || bad "fixture: worktree 에 커밋하지 않은 수정이 없다"
  age_secs 1200 "$AGENT_LOG"; age_secs 950 "$wt/ci.yml"
  run_agent a65 --path "$wt" --path "$AS"
  expect_rc 0
  [ "$(first_line)" = "STALLED a65 15 $wt/ci.yml" ] || bad "첫 줄이 'STALLED a65 15 $wt/ci.yml' 가 아니다: '$OUT'"
  case $OUT in *'    프로세스 '*) bad "프로세스가 없는데 프로세스 근거 줄을 냈다: '$OUT'" ;; esac
  rm -rf "$wt"
}
case_agent_foreign_output() { # 기록에 나오지 않은 task 출력(남의 것)만 새것이면 STALLED
  agent_setup; : > "$AT/mine.output"; fake_agent_log "$AT/mine.output"
  stale "$AGENT_LOG" "$AT/mine.output"; : > "$AT/theirs.output"
  run_agent a65
  expect_rc 0
  case $(first_line) in "STALLED a65 "*" $AT/mine.output") ;; *) bad "첫 줄이 'STALLED a65 <분> $AT/mine.output' 가 아니다: '$OUT'" ;; esac
}
case_agent_idle_boundary() { # --idle-min 은 분이다: 90초 전 흔적은 2분 안(WORKING 1분), 150초 전은 2분 넘음(STALLED 2분)
  agent_setup; fake_agent_log
  age_secs 90 "$AGENT_LOG"
  run_agent a65 --idle-min 2
  [ "$(first_line)" = "WORKING a65 1 $AGENT_LOG" ] || bad "90초: 첫 줄이 'WORKING a65 1 ...' 가 아니다: '$OUT'"
  age_secs 150 "$AGENT_LOG"
  run_agent a65 --idle-min 2
  [ "$(first_line)" = "STALLED a65 2 $AGENT_LOG" ] || bad "150초: 첫 줄이 'STALLED a65 2 ...' 가 아니다: '$OUT'"
  age_secs 120 "$AGENT_LOG"
  run_agent a65 --idle-min 2
  [ "$(first_line)" = "STALLED a65 2 $AGENT_LOG" ] || bad "꼭 2분(120초): 'STALLED a65 2 ...' 여야 한다: '$OUT'"
  age_secs 890 "$AGENT_LOG"
  run_agent a65
  [ "$(first_line)" = "WORKING a65 14 $AGENT_LOG" ] || bad "기본값 15분: 890초 전은 'WORKING a65 14 ...' 여야 한다: '$OUT'"
  age_secs 901 "$AGENT_LOG"
  run_agent a65
  [ "$(first_line)" = "STALLED a65 15 $AGENT_LOG" ] || bad "기본값 15분: 901초 전은 'STALLED a65 15 ...' 여야 한다: '$OUT'"
}
case_agent_wait_stalled() { # --wait: 흔적이 모두 낡았으면 STALLED 를 내고 끝난다(UNKNOWN 도 끝난다)
  agent_setup; fake_agent_log; stale "$AGENT_LOG"
  run_agent a65 --wait --interval 1
  expect_rc 0
  case $(first_line) in "STALLED a65 "*) ;; *) bad "STALLED 로 끝나야 한다: '$OUT'" ;; esac
  run_agent zz9 --wait --interval 1
  expect_rc 0
  [ "$(first_line)" = 'UNKNOWN zz9 - -' ] || bad "UNKNOWN 으로 끝나야 한다: '$OUT'"
}
case_agent_wait_working() { # --wait: 흔적을 계속 갱신하는 프로세스가 있으면 끝나지 않는다(timeout 의 rc 124)
  agent_setup; fake_agent_log; stale "$AGENT_LOG"; : > "$AS/run.log"
  bash -c 'while :; do touch "$1"; sleep 1; done' tick "$AS/run.log" >/dev/null 2>&1 &
  PEER_PIDS+=("$!")
  RC=0
  OUT=$(cd "$TMP/nogit" && CLAUDE_CONFIG_DIR=$PCFG timeout 4 bash "$FLIGHT" --agent a65 --path "$AS" --idle-min 1 --wait --interval 1 2>"$TMP/se") || RC=$?
  expect_rc 124; expect_out_empty
  peers_teardown
}
case_agent_api_error() { # 기록 끝의 마지막 assistant 기록이 API 오류 표식이면 근거 줄. 판정은 바꾸지 않는다
  agent_setup; fake_agent_log
  printf '%s\n' '{"type":"assistant","isApiErrorMessage":true,"error":"rate_limit","message":{"role":"assistant","content":[{"type":"text","text":"API Error: usage limit reached\nmore"}]}}' \
    '{"type":"system","subtype":"hook"}' >> "$AGENT_LOG"
  run_agent a65
  expect_rc 0
  [ "$(first_line)" = "WORKING a65 0 $AGENT_LOG" ] || bad "판정이 바뀌었다: '$OUT'"
  expect_out_has '    API 오류 rate_limit API Error: usage limit reached'
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"resumed"}]}}' >> "$AGENT_LOG"
  run_agent a65
  case $OUT in *'API 오류'*) bad "오류 뒤에 이어 했는데 API 오류 줄이 남았다: '$OUT'" ;; esac
}
# stopped_tail <남은 인자> -- in-flight.sh 가 남은 인자를 짚어 오류 끝에 붙이는 글
stopped_tail() { printf " -- 남은 인자 '%s' 에서 옵션 읽기를 멈췄다(경로가 여럿이면 경로마다 --path 를 붙인다)" "$1"; }
# expect_rejected <이유> <인자>... -- exit 2, stdout 없음, stderr 는 "in-flight: <이유>" 뿐이다
expect_rejected() {
  local why=$1; shift
  run_flight_at "$TMP/nogit" "$@"
  expect_rc 2; expect_out_empty
  [ "$ERR" = "in-flight: $why" ] || bad "'$*' 의 stderr 가 '$why' 가 아니다: '$ERR'"
}
case_agent_bad_args() { # 인자 오류는 exit 2: 이슈 번호 꼴의 id, 양의 정수가 아닌 --idle-min/--interval, 다른 모드와 섞기, --agent 없는 감시 옵션
  agent_setup; fake_agent_log
  local a
  for a in '65' '' 'a/b' '--wait' '-x' '--after 0' '--after x' "--after $(( $(date +%s) + 3600 ))" '--after' '--idle-min 0' '--idle-min x' '--idle-min -3' '--interval 0 --wait' '--interval 1.5 --wait' '--interval 5' \
           '--repo o/r' '--claim' '--release' '--peers' '--where' '7' '--idle-min'; do
    case $a in ''|65|a/b|--wait|-x) run_flight_at "$TMP/nogit" --agent "$a" ;; *) # shellcheck disable=SC2086
      run_flight_at "$TMP/nogit" --agent a65 $a ;; esac
    [ "$RC" = 2 ] || bad "'--agent ... $a' 는 exit 2 여야 하는데 $RC: '$OUT'"
    [ -z "$OUT" ] || bad "'--agent ... $a' 가 stdout 에 냈다: '$OUT'"
  done
  local rest why
  for a in '--path /x' '--idle-min 5' '--wait' '--interval 5' '--after 5' '--check-min 5'; do
    why="${a%% *} 는 --agent 와 함께 쓴다"
    # shellcheck disable=SC2086
    expect_rejected "$why" --peers $a
    for rest in B ''; do
      # shellcheck disable=SC2086
      expect_rejected "$why$(stopped_tail "$rest")" $a "$rest" --agent a65
    done
  done
  why='--agent 는 이슈 번호나 남은 인자를 받지 않는다'
  expect_rejected "$why$(stopped_tail B)" --agent a65 --path A B
  expect_rejected "$why$(stopped_tail B)" --agent a65 --path A B --wait
  for rest in ' --path' ''; do
    expect_rejected "$why$(stopped_tail "$rest")" --agent a65 "$rest" A
  done
  # 섞인 모드는 그것 하나만 짚는다
  for a in '--claim' '--release' '--peers' '--where' '--repo o/r'; do
    # shellcheck disable=SC2086
    run_flight_at "$TMP/nogit" --agent a65 $a
    expect_rc 2; expect_out_empty
    [ "$ERR" = "in-flight: --agent 는 ${a%% *} 와 함께 쓰지 않는다" ] || bad "'$a' 의 stderr 가 그것만 짚지 않는다: '$ERR'"
  done
  for a in '--agent a65 --path A --path B' '--path A --path B --agent a65'; do
    # shellcheck disable=SC2086
    run_flight_at "$TMP/nogit" $a
    expect_rc 0
  done
  if grep -F -- '--path <그 agent 가 쓰는 곳>...' "$DOCS/SKILL.md" "$DOCS"/references/*.md >/dev/null; then
    bad "괄호 없는 '--path <그 agent 가 쓰는 곳>...' 틀이 문서에 남아 있다"
  fi
}
# run_agent_sleep_stub [인자...] -- PATH 앞의 가짜 sleep 이 받은 인자를 $TMP/slept 에 적고 exit 1 한다(감시는 거기서 끝난다)
run_agent_sleep_stub() {
  mkdir -p "$TMP/sleepstub"; rm -f "$TMP/slept"
  printf '#!/bin/sh\necho "$*" >> "%s"\nexit 1\n' "$TMP/slept" > "$TMP/sleepstub/sleep"; chmod +x "$TMP/sleepstub/sleep"
  RC=0
  OUT=$(cd "$TMP/nogit" && PATH="$TMP/sleepstub:$PATH" CLAUDE_CONFIG_DIR=$PCFG timeout 20 bash "$FLIGHT" --agent a65 "$@" 2>"$TMP/se") || RC=$?
}
# run_agent_clock <잠의 상한> [인자...] -- 기록의 mtime 에서 시작해 가짜 sleep 만 앞으로 돌리는 시계로 돈다.
# 받은 초를 $TMP/slept 에 적고, 상한 번째 잠에서 exit 1 한다(감시는 거기서 끝난다)
run_agent_clock() {
  local most=$1; shift
  mkdir -p "$TMP/clock"; rm -f "$TMP/slept"
  perl -e 'print((stat $ARGV[0])[9])' "$AGENT_LOG" > "$TMP/clock/now"
  printf '#!/bin/sh\nif [ "$1" = +%%s ]; then cat "%s"; else exec %s "$@"; fi\n' "$TMP/clock/now" "$(command -v date)" > "$TMP/clock/date"
  printf '#!/bin/sh\necho "$1" >> "%s"\n[ "$(wc -l < "%s")" -lt %s ] || exit 1\nn=$(cat "%s"); echo $((n + $1)) > "%s"\n' \
    "$TMP/slept" "$TMP/slept" "$most" "$TMP/clock/now" "$TMP/clock/now" > "$TMP/clock/sleep"
  chmod +x "$TMP/clock/date" "$TMP/clock/sleep"
  RC=0
  OUT=$(cd "$TMP/nogit" && PATH="$TMP/clock:$PATH" CLAUDE_CONFIG_DIR=$PCFG timeout 20 bash "$FLIGHT" --agent a65 "$@" 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se") SLEPT=$(cat "$TMP/slept" 2>/dev/null | tr '\n' ' ')
}
case_agent_check_min() { # --check-min 분이 지나면 WORKING 이어도 판정 블록과 근거 줄을 내고 exit 0. 안 주면 끝나지 않는다
  agent_setup; fake_agent_log
  run_agent_clock 9 --idle-min 999 --wait --interval 50 --check-min 2
  expect_rc 0; expect_err_empty
  [ "$(first_line)" = "WORKING a65 2 $AGENT_LOG" ] || bad "첫 줄이 'WORKING a65 2 $AGENT_LOG' 가 아니다: '$OUT'"
  [ "$(printf '%s\n' "$OUT" | tail -n 1)" = '    보고 확인 2분 경과' ] || bad "끝 줄이 '보고 확인 2분 경과' 가 아니다: '$OUT'"
  [ "$SLEPT" = '50 50 20 ' ] || bad "50, 50 초를 자고 남은 20 초만 자야 하는데 '$SLEPT'"
  run_agent_clock 9 --idle-min 999 --wait --interval 999999 --check-min 60
  expect_rc 0; expect_out_has '보고 확인 60분 경과'
  [ "$SLEPT" = '3600 ' ] || bad "간격이 더 길면 남은 3600 초만 자야 하는데 '$SLEPT'"
  run_agent_clock 5 --idle-min 999 --wait --interval 3600
  expect_out_empty
  [ "$SLEPT" = '3600 3600 3600 3600 3600 ' ] || bad "--check-min 이 없으면 간격마다 계속 봐야 하는데 '$SLEPT'"
}
case_agent_check_min_stalled_first() { # 그 분이 되기 전에 정체하면 정체 판정만 내고 끝난다
  agent_setup; fake_agent_log
  run_agent_clock 99 --idle-min 15 --wait --interval 300 --check-min 60
  expect_rc 0
  [ "$(first_line)" = "STALLED a65 15 $AGENT_LOG" ] || bad "첫 줄이 'STALLED a65 15 $AGENT_LOG' 가 아니다: '$OUT'"
  case $OUT in *'보고 확인'*) bad "먼저 정체했는데 보고 확인 줄이 있다: '$OUT'" ;; esac
}
case_agent_check_min_bad_args() { # 값은 6자리 안의 양의 정수, --wait 와만, --agent 와만
  agent_setup; fake_agent_log
  local a
  for a in 0 x -3 1.5 1000000 153722867280912931 ''; do
    run_agent a65 --wait --check-min "$a"
    [ "$RC" = 2 ] || bad "--check-min '$a' 는 exit 2 여야 하는데 $RC: '$OUT'"
    case $ERR in *"--check-min 은 6자리 안의 양의 정수다: '$a'"*) ;; *) bad "--check-min '$a' 의 이유가 없다: '$ERR'" ;; esac
  done
  run_agent a65 --check-min 60
  expect_rc 2; expect_out_empty
  case $ERR in *'--check-min 은 --wait 와 함께 쓴다'*) ;; *) bad "--wait 없는 --check-min 의 이유가 없다: '$ERR'" ;; esac
  run_agent a65 --wait --check-min
  expect_rc 2
  run_flight_at "$TMP/nogit" --peers --check-min 5
  expect_rc 2
  case $ERR in *'--check-min 는 --agent 와 함께 쓴다'*) ;; *) bad "--agent 없는 --check-min 의 이유가 없다: '$ERR'" ;; esac
}
case_agent_wait_default_interval() { # --wait 는 WORKING 이면 --interval 초(기본 60) 잔 뒤 다시 본다
  agent_setup; fake_agent_log
  run_agent_sleep_stub --wait
  [ "$(cat "$TMP/slept" 2>/dev/null)" = 60 ] || bad "기본 간격으로 sleep 60 을 불러야 하는데 '$(cat "$TMP/slept" 2>/dev/null)'"
  expect_out_empty
  run_agent_sleep_stub --wait --interval 7
  [ "$(cat "$TMP/slept" 2>/dev/null)" = 7 ] || bad "--interval 7 이면 sleep 7 이어야 하는데 '$(cat "$TMP/slept" 2>/dev/null)'"
}
case_agent_digit_bounds() { # --idle-min, --interval 은 6자리 안의 양의 정수다. 7자리 이상은 bash 산술 오류 없이 exit 2(넘침으로 새 흔적이 STALLED 가 되지 않게)
  agent_setup; fake_agent_log
  local a
  run_agent a65 --idle-min 999999
  expect_rc 0
  [ "$(first_line)" = "WORKING a65 0 $AGENT_LOG" ] || bad "--idle-min 999999 는 받아 WORKING 이어야 한다: '$OUT'"
  run_agent_sleep_stub --wait --interval 999999
  [ "$(cat "$TMP/slept" 2>/dev/null)" = 999999 ] || bad "--interval 999999 는 받아 sleep 999999 여야 하는데 '$(cat "$TMP/slept" 2>/dev/null)'"
  for a in '--idle-min 1000000' '--idle-min 153722867280912931' '--interval 1000000 --wait' '--interval 153722867280912931 --wait'; do
    # shellcheck disable=SC2086
    run_agent a65 $a
    [ "$RC" = 2 ] || bad "'$a' 는 exit 2 여야 하는데 $RC: '$OUT'"
    expect_out_empty
    case $ERR in *'6자리'*) ;; *) bad "'$a' 의 stderr 에 자릿수 이유가 없다: '$ERR'" ;; esac
    case $ERR in *'in-flight.sh:'*|*'integer'*|*'정수 표현식'*|*'syntax error'*|*'구문 오류'*|*'value too great'*) bad "'$a' 가 bash 산술 오류를 냈다: '$ERR'" ;; esac
  done
}
case_agent_rearm_after_wake() { # 깨운 뒤 다시 건 감시는 그 시각부터 idle-min 을 기다린다
  agent_setup; fake_agent_log; stale "$AGENT_LOG"
  RC=0
  OUT=$(cd "$TMP/nogit" && CLAUDE_CONFIG_DIR=$PCFG timeout 4 bash "$FLIGHT" --agent a65 --idle-min 1 --wait --interval 1 --after "$(date +%s)" 2>"$TMP/se") || RC=$?
  expect_rc 124; expect_out_empty
}
case_agent_after_old() { # --after 가 가장 늦은 흔적보다 늦으면 나이는 그 시각부터다: 1시간 전이면 STALLED 60분, 흔적 칸은 그대로, 근거 줄에 기준 시각
  agent_setup; fake_agent_log; stale "$AGENT_LOG"
  run_agent a65 --after "$(( $(date +%s) - 3600 ))"
  expect_rc 0
  [ "$(first_line)" = "STALLED a65 60 $AGENT_LOG" ] || bad "첫 줄이 'STALLED a65 60 $AGENT_LOG' 가 아니다: '$OUT'"
  expect_out_has '    기준 시각 '
  run_agent a65 --after 1000000000
  case $(first_line) in "STALLED a65 60 "*) bad "흔적보다 이른 --after 가 나이를 바꿨다: '$OUT'" ;; "STALLED a65 "*) ;; *) bad "STALLED 여야 한다: '$OUT'" ;; esac
  case $OUT in *'기준 시각'*) bad "흔적보다 이른 --after 인데 기준 시각 줄을 냈다: '$OUT'" ;; esac
}
case_agent_future_mtime() { # 지금보다 미래인 흔적은 판정에서 빼고 근거 줄로만 낸다(나머지 흔적으로 판정)
  agent_setup; fake_agent_log; stale "$AGENT_LOG"; : > "$AS/clock.log"
  age_secs -3600 "$AS/clock.log"
  run_agent a65 --path "$AS"
  expect_rc 0
  case $(first_line) in "STALLED a65 "*" $AGENT_LOG") ;; *) bad "첫 줄이 'STALLED a65 <분> $AGENT_LOG' 가 아니다: '$OUT'" ;; esac
  expect_out_has "    미래 시각 흔적 "
  expect_out_has "$AS/clock.log"
}
case_agent_trace_newline() { # 줄바꿈 든 파일 이름은 한 흔적 행으로 이어 붙고(\n 두 글자), 그 파일의 mtime 이 판정을 따른다
  agent_setup; fake_agent_log; stale "$AGENT_LOG"; mkdir "$AS/d"
  local f="$AS/d/new
line.txt" want
  want="$AS/d/new\\nline.txt"
  : > "$f"
  run_agent a65 --path "$AS/d"
  expect_rc 0; expect_err_empty
  [ "$(first_line)" = "WORKING a65 0 $want" ] || bad "줄바꿈 이름: 첫 줄이 'WORKING a65 0 $want' 가 아니다: '$OUT'"
  case $OUT in *'미래 시각 흔적'*) bad "줄바꿈 이름이 미래 시각 흔적 줄을 냈다: '$OUT'" ;; esac
  stale "$f"
  run_agent a65 --path "$AS/d"
  expect_rc 0; expect_err_empty
  case $(first_line) in "STALLED a65 "*" $want") ;; *) bad "낡은 줄바꿈 이름: 첫 줄이 'STALLED a65 <분> $want' 가 아니다: '$OUT'" ;; esac
  age_secs -9999 "$f"
  run_agent a65 --path "$AS/d"
  expect_rc 0; expect_err_empty
  printf '%s\n' "$OUT" | grep -F '    미래 시각 흔적 ' | grep -F " $want" >/dev/null || bad "미래 줄바꿈 이름의 경로가 온전하지 않다: '$OUT'"
}
case_agent_trace_newline_joined() { # 이어진 줄이 숫자만이거나 숫자로 시작하지만 공백이 없거나 빈 줄이어도 한 흔적 행이다(빈 줄은 사라진다)
  agent_setup; fake_agent_log; stale "$AGENT_LOG"; mkdir "$AS/d"
  local n want f
  for n in 'x
99999999999999999999999|x\n99999999999999999999999' 'new
5x.txt|new\n5x.txt' 'new
5x line.txt|new\n5x line.txt' 'new

line.txt|new\nline.txt'; do
    f="$AS/d/${n%%|*}" want="$AS/d/${n##*|}"
    rm -rf "$AS/d"; mkdir "$AS/d"; : > "$f"
    run_agent a65 --path "$AS/d"
    expect_rc 0; expect_err_empty
    [ "$(first_line)" = "WORKING a65 0 $want" ] || bad "첫 줄이 'WORKING a65 0 $want' 가 아니다: '$OUT'"
    case $OUT in *'미래 시각 흔적'*) bad "'$want' 가 미래 시각 흔적 줄을 냈다: '$OUT'" ;; esac
  done
}
case_agent_trace_dash_path() { # - 로 시작하는 --path 는 find 의 표현식이 아니라 경로로 읽는다
  agent_setup; fake_agent_log; stale "$AGENT_LOG"
  : > "$TMP/nogit/-newer"
  run_agent a65 --path -newer
  expect_rc 0; expect_err_empty
  case $(first_line) in "WORKING a65 0 "*-newer) ;; *) bad "'-newer' --path: 첫 줄이 'WORKING a65 0 ...-newer' 가 아니다: '$OUT'" ;; esac
  printf '%s\n' "$OUT" | grep -F '    가장 늦은 흔적 ' | grep -- '-newer$' >/dev/null || bad "가장 늦은 흔적이 -newer 가 아니다: '$OUT'"
  rm -f "$TMP/nogit/-newer"
  : > "$TMP/nogit/!"
  run_agent a65 --path '!'
  expect_rc 0; expect_err_empty
  printf '%s\n' "$OUT" | grep -F '    가장 늦은 흔적 ' | grep -- '!$' >/dev/null || bad "가장 늦은 흔적이 ! 가 아니다: '$OUT'"
  rm -f "$TMP/nogit/!"
  : > "$TMP/nogit/("
  run_agent a65 --path '('
  expect_rc 0; expect_err_empty
  printf '%s\n' "$OUT" | grep -F '    가장 늦은 흔적 ' | grep -- '($' >/dev/null || bad "가장 늦은 흔적이 ( 가 아니다: '$OUT'"
  rm -f "$TMP/nogit/("
}
case_agent_future_skew() { # 흔적이 모두 몇 초 미래(시계 차이, 다른 파일 시스템)여도 허용 오차 안이면 지금으로 깎는다 -> WORKING 0
  agent_setup; fake_agent_log; age_secs -3 "$AGENT_LOG"
  run_agent a65
  expect_rc 0; expect_err_empty
  [ "$(first_line)" = "WORKING a65 0 $AGENT_LOG" ] || bad "첫 줄이 'WORKING a65 0 $AGENT_LOG' 가 아니다: '$OUT'"
  case $OUT in *'미래 시각 흔적'*) bad "허용 오차 안의 흔적을 미래 시각 흔적으로 냈다: '$OUT'" ;; esac
}
case_agent_future_all() { # 흔적이 모두 허용 오차보다 미래면 판정할 흔적이 없다 -> UNKNOWN, 근거 줄에 이유와 흔적마다 미래 시각 흔적
  agent_setup; : > "$AT/b1.output"; fake_agent_log "$AT/b1.output"; : > "$AS/run.log"
  age_secs -3600 "$AGENT_LOG" "$AT/b1.output" "$AS/run.log"
  run_agent a65 --path "$AS"
  expect_rc 0; expect_err_empty
  [ "$(first_line)" = 'UNKNOWN a65 - -' ] || bad "첫 줄이 'UNKNOWN a65 - -' 가 아니다: '$OUT'"
  expect_out_has '    판정할 흔적이 없다'
  printf '%s\n' "$OUT" | grep -x '    출력 파일 1개' >/dev/null || bad "판정에서 뺀 출력 파일을 가장 늦은 것으로 냈다: '$OUT'"
  local f
  for f in "$AGENT_LOG" "$AT/b1.output" "$AS/run.log"; do
    printf '%s\n' "$OUT" | grep -F '    미래 시각 흔적 ' | grep -F " $f" >/dev/null || bad "'$f' 의 미래 시각 흔적 줄이 없다: '$OUT'"
  done
}
case_agent_future_tolerance() { # 허용 오차는 300초: 지금+300 의 흔적은 지금으로 깎고(WORKING 0), 지금+301 은 판정에서 빼고 근거 줄로 낸다
  agent_setup; fake_agent_log; stale "$AGENT_LOG"; : > "$AS/edge.log"
  local now; now=$(date +%s)
  at_epoch $(( now + 300 )) "$AS/edge.log"
  run_agent_now "$now" a65 --path "$AS"
  expect_rc 0
  [ "$(first_line)" = "WORKING a65 0 $AS/edge.log" ] || bad "+300초: 첫 줄이 'WORKING a65 0 $AS/edge.log' 가 아니다: '$OUT'"
  expect_out_has "    가장 늦은 흔적 $(fmt_epoch "$now") $AS/edge.log"
  case $OUT in *'미래 시각 흔적'*) bad "+300초를 미래 시각 흔적으로 냈다: '$OUT'" ;; esac
  at_epoch $(( now + 301 )) "$AS/edge.log"
  run_agent_now "$now" a65 --path "$AS"
  expect_rc 0
  case $(first_line) in "STALLED a65 "*" $AGENT_LOG") ;; *) bad "+301초: 첫 줄이 'STALLED a65 <분> $AGENT_LOG' 가 아니다: '$OUT'" ;; esac
  expect_out_has "    미래 시각 흔적 $(fmt_epoch $(( now + 301 ))) $AS/edge.log"
}
case_agent_after_bounds() { # --after: 지금+300 까지는 지금으로 깎고, 그보다 늦으면 exit 2. 12자리를 넘으면 산술 오류 없이 exit 2
  agent_setup; fake_agent_log; stale "$AGENT_LOG"
  local now a; now=$(date +%s)
  run_agent_now "$now" a65 --after $(( now + 300 ))
  expect_rc 0
  [ "$(first_line)" = "WORKING a65 0 $AGENT_LOG" ] || bad "--after 지금+300: 첫 줄이 'WORKING a65 0 $AGENT_LOG' 가 아니다: '$OUT'"
  expect_out_has "    기준 시각 $(fmt_epoch "$now") (--after)"
  run_agent_now "$now" a65 --after $(( now + 301 ))
  [ "$RC" = 2 ] || bad "--after 지금+301 은 exit 2 여야 하는데 $RC: '$OUT'"
  expect_out_empty
  run_agent_now "$now" a65 --after 999999999999
  [ "$RC" = 2 ] || bad "--after 999999999999 는 exit 2 여야 하는데 $RC: '$OUT'"
  case $ERR in *'12자리'*) bad "12자리 --after 를 자릿수로 거부했다: '$ERR'" ;; *'늦다'*) ;; *) bad "12자리 --after 의 stderr 에 늦다는 이유가 없다: '$ERR'" ;; esac
  for a in 1234567890123 1234567890123456789012345; do
    run_agent_now "$now" a65 --after "$a"
    [ "$RC" = 2 ] || bad "--after $a 는 exit 2 여야 하는데 $RC: '$OUT'"
    case $ERR in *'12자리'*) ;; *) bad "--after $a 의 stderr 에 자릿수 이유가 없다: '$ERR'" ;; esac
    case $ERR in *'in-flight.sh:'*|*'integer'*|*'정수 표현식'*|*'syntax error'*|*'구문 오류'*|*'value too great'*) bad "--after $a 가 bash 산술 오류를 냈다: '$ERR'" ;; esac
  done
}
# log_entry <type> <epoch> [<밀리초>] -- 기록 a65 에 timestamp(ISO 8601 UTC, 밀리초)를 단 줄을 더한다(하네스의 꼴)
log_entry() {
  local ts; ts=$(perl -MPOSIX -e 'print strftime("%Y-%m-%dT%H:%M:%S", gmtime($ARGV[0]))' "$2").${3:-000}Z
  printf '{"type":"%s","isSidechain":true,"agentId":"a65","timestamp":"%s","message":{"role":"%s","content":[{"type":"text","text":"x"}]}}\n' "$1" "$ts" "$1" >> "$AGENT_LOG"
}
case_agent_wake_reply() { # --after 를 주면 근거 줄에 그 뒤 마지막 assistant 기록의 시각, 없으면 응답 없음. 하네스가 남긴 깨움(user)은 응답이 아니다
  agent_setup; fake_agent_log
  local w; w=$(( $(date +%s) - 600 ))
  log_entry assistant $(( w - 3000 )) 120
  log_entry user "$w" 573
  run_agent a65 --after "$w"
  expect_rc 0
  [ "$(first_line)" = "WORKING a65 0 $AGENT_LOG" ] || bad "깨움 뒤 응답이 판정을 바꿨다: '$OUT'"
  expect_out_has '    깨움 뒤 응답 없음'
  log_entry assistant $(( w + 1 )) 250
  log_entry assistant $(( w + 120 )) 999
  log_entry user $(( w + 200 ))
  printf '%s\n' '{"type":"assistant","timestamp":"garbage","message":{"role":"assistant","content":[]}}' \
    '{"type":"assistant","message":{"role":"assistant","content":[]}}' >> "$AGENT_LOG"
  run_agent a65 --after "$w"
  expect_rc 0
  expect_out_has "    깨움 뒤 응답 $(fmt_epoch $(( w + 120 )))"
  case $OUT in *'깨움 뒤 응답 없음'*) bad "응답이 있는데 응답 없음이라 했다: '$OUT'" ;; esac
  run_agent a65
  case $OUT in *'깨움 뒤 응답'*) bad "--after 없이 깨움 뒤 응답 줄을 냈다: '$OUT'" ;; esac
}
case_agent_wake_reply_boundary() { # timestamp 가 --after 와 같은 초면 응답이다(밀리초는 버린다). 한 초 앞(.999)은 아니다
  agent_setup; fake_agent_log
  local w; w=$(( $(date +%s) - 600 ))
  log_entry assistant $(( w - 1 )) 999
  run_agent a65 --after "$w"
  expect_out_has '    깨움 뒤 응답 없음'
  log_entry assistant "$w" 000
  run_agent a65 --after "$w"
  expect_out_has "    깨움 뒤 응답 $(fmt_epoch "$w")"
}
case_agent_wake_reply_unreadable() { # timestamp 는 줄마다 해석해 못 읽은 줄만 건너뛴다. 응답이 없고 못 읽은 assistant 기록이 있으면 판정 불가(응답 없음이 아니다)
  agent_setup; fake_agent_log
  local w bad='{"type":"assistant","timestamp":"2026-13-45T25:61:61Z","message":{"role":"assistant","content":[]}}'
  w=$(( $(date +%s) - 600 ))
  log_entry user "$w" 573; printf '%s\n' "$bad" >> "$AGENT_LOG"
  run_agent a65 --after "$w"
  expect_out_has '    깨움 뒤 응답 판정 불가(timestamp 를 읽지 못한 assistant 기록 1개)'
  case $OUT in *'깨움 뒤 응답 없음'*) bad "값이 틀린 timestamp 만 있는데 응답 없음이라 했다: '$OUT'" ;; esac
  fake_agent_log; log_entry user "$w" 573
  printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[]}}' >> "$AGENT_LOG"
  run_agent a65 --after "$w"
  expect_out_has '    깨움 뒤 응답 판정 불가(timestamp 를 읽지 못한 assistant 기록 1개)'
  fake_agent_log; log_entry user "$w" 573; log_entry assistant $(( w + 5 )) 100
  printf '%s\n' "$bad" 5 >> "$AGENT_LOG"
  run_agent a65 --after "$w"
  expect_out_has "    깨움 뒤 응답 $(fmt_epoch $(( w + 5 )))"
  case $OUT in *'판정 불가'*|*'응답 없음'*) bad "깨움 뒤 응답이 있는데 값이 틀린 줄 때문에 응답을 놓쳤다: '$OUT'" ;; esac
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$AGENT_LOG"; run_agent a65 --after "$w"; chmod 644 "$AGENT_LOG"
    expect_out_has '    깨움 뒤 응답 판정 불가(기록을 읽지 못했다)'
  fi
}
# 정체 감시와 기다림 규칙(#65): SKILL.md 의 감시, 깨우기, scratch, 상태 블록, 세 지시문의 기다림 규칙, watching.md, -h
ref_sec() { awk -v h="## $2" '$0 == h { f = 1; next } /^## / { f = 0 } f' "$1"; }  # <references 파일> <절 제목> -- 그 절 본문
case_agent_prose_static() {
  local dir=$DOCS sk ib wk f sec w
  sk=$dir/SKILL.md ib=$dir/references/implement-brief.md wk=$dir/references/waking.md
  sec=$(awk '/^- \*\*서브에이전트의 알림/ { f = 1; print; next } f && /^- \*\*/ { f = 0 } f' "$sk")
  [ -n "$sec" ] || bad "SKILL.md 에 '서브에이전트의 알림' 항목이 없다"
  for f in 'in-flight.sh" --agent' '--wait' '`run_in_background`' '감시 <task id>' 'agent 마다 하나' '`TaskStop`' \
           '`STALLED`' '--check-min 60' '참이 될 수 없는' '살아 있는 프로세스' '사용 한도'; do
    case $sec in *"$f"*) ;; *) bad "'서브에이전트의 알림' 항목에 '$f' 가 없다" ;; esac
  done
  # 감시가 끝난 뒤의 처리는 references/waking.md 로 옮겼다(#109): 가리킴 문장은 본문의 그 항목에, 옮긴 글은 본문에 다시 없다
  w=$(printf '%s\n' "$sec" | joined)
  for f in '감시가 끝나면 `references/waking.md` 의 "감시가 끝났다" 대로 한다.' \
    '"기다리는 중"이라고 쓰지 않는다. `STALLED` 면 곧바로 같은 파일의 "깨운다"로 간다).' \
    '- **리포트 뒤의 알림**: 리포트를 받은 agent 의 알림이 오면 [`references/waking.md`](references/waking.md) 의 "리포트 뒤의 알림" 대로 한다.' \
    '- **사용 한도, API 오류**: 판정의 근거 줄에 `API 오류` 가 있거나 사용 한도나 API 오류로 멈추면 [`references/waking.md`](references/waking.md) 의 "사용 한도, API 오류" 대로 한다.'; do
    case $w in *"$f"*) ;; *) bad "'서브에이전트의 알림' 항목에 waking.md 가리킴 '${f:0:40}...' 이 없다" ;; esac
  done
  w=$(tr '\n' ' ' < "$sk" | tr -s ' ')
  for f in '흔적이 모두 15분' '판정할 흔적이 없다' '`date +%s`' '깨움 뒤 응답 없음' 'has not reported yet' 'report was delivered' '멈춘 자리에서 이어 하라' '두 번 이어졌다' '`No task found`'; do
    case $w in *"$f"*) bad "SKILL.md 에 waking.md 로 옮긴 글 '$f' 가 다시 있다" ;; esac
  done
  [ -f "$wk" ] || bad "references/waking.md 가 없다"
  sec=$(ref_sec "$wk" '깨운다')
  for f in '`SendMessage` 로 깨운다' '--after <깨움 epoch>' '옛 agent 를 `TaskStop`' '다시 돌리지 않는다' '두 번 이어졌다' '같은 등급' '올림 계기가 아니다'; do
    case $sec in *"$f"*) ;; *) bad "waking.md '깨운다' 절에 '$f' 가 없다" ;; esac
  done
  case $sec in *'기다린다"는 정상이다'*) bad "'서브에이전트의 알림' 항목에 백그라운드 대기가 정상이라는 문장이 남았다" ;; esac
  w=$(awk '/^  - \*\*감시를 건다\*\*/ { f = 1; print; next } f && /^  - \*\*/ { exit } f' "$sk" | awk '/^ *```/ { c = !c; next } !c' | tr '\n' ' ' | tr -s ' ')
  case $w in *'알림을 받으면 `references/waking.md` 의 "한 번 판정" 을 해 그 판정 줄을 보고의 근거로 쓴다'*) ;;
    *) bad "감시를 건다: 알림을 받으면 waking.md 의 '한 번 판정' 을 해 보고의 근거로 쓴다는 문장이 없다" ;; esac
  w=$(ref_sec "$wk" '감시가 끝났다' | tr '\n' ' ' | tr -s ' ')
  case $w in *'흔적이 모두 15분(`--idle-min`) 넘게'*) ;; *) bad "감시를 건다: 기본 판정 기준 15분이 없다" ;; esac
  case $w in *'`판정할 흔적이 없다` 면 감시를 다시 걸지 않고 진행 목록에 `감시 없음(판정할 흔적 없음)` 으로 적는다'*) ;;
    *) bad "감시를 건다: 판정할 흔적이 없으면 감시를 다시 걸지 않고 '감시 없음(판정할 흔적 없음)' 으로 적는 문장이 없다" ;; esac
  case $w in *'다음 알림과 보고 때마다 "한 번 판정" 을 해 판정이 나오면 그때 다시 건다'*) ;;
    *) bad "감시를 건다: 판정할 흔적이 없을 때 다음 알림과 보고마다 한 번 판정해 다시 거는 문장이 없다" ;; esac
  # 깨운다(waking.md 의 그 절): 코드 블록을 뺀 글에서 번호 차례와 그 안의 bullet 을 한 줄씩(줄바꿈은 이어 붙인다) 보고 차례와 조건을 확인한다
  w=$(ref_sec "$wk" '깨운다' | awk '/^ *```/ { c = !c; next } !c' \
      | awk '/^[0-9]+\. |^   - / { if (s != "") print s; s = $0; next } s != "" { sub(/^ +/, " "); s = s $0 } END { if (s != "") print s }')
  local d m r
  d=$(printf '%s\n' "$w" | grep -n -F '`date +%s`' | head -n 1 | cut -d: -f1)
  m=$(printf '%s\n' "$w" | grep -n -F '`SendMessage` 로 깨운다' | head -n 1 | cut -d: -f1)
  r=$(printf '%s\n' "$w" | grep -n -F '`--after <깨움 epoch>` 로 다시 건다' | head -n 1 | cut -d: -f1)
  if [ -n "$d" ] && [ -n "$m" ] && [ "$d" -lt "$m" ]; then
    f=$(printf '%s\n' "$w" | sed -n "${d}p")
    case $f in *'직전'*'`date +%s`'*'`깨움 <epoch>`'*) ;; *) bad "깨운다: SendMessage 직전에 date +%s 로 재어 '깨움 <epoch>' 으로 적는 차례가 아니다: '$f'" ;; esac
  else bad "깨운다: date +%s 로 깨움 시각을 재는 차례가 '\`SendMessage\` 로 깨운다' 앞에 없다"; fi
  [ -n "$r" ] && [ -n "$m" ] && [ "$r" -gt "$m" ] || bad "깨운다: 깨운 뒤 '\`--after <깨움 epoch>\` 로 다시 건다' 는 글(코드 블록 밖)이 없다"
  f=$(printf '%s\n' "$w" | grep -F '`깨움 뒤 응답 없음` 이면' || true)
  case $f in *'옛 agent 를 `TaskStop`'*'**같은 등급**'*) ;; *) bad "깨운다: '깨움 뒤 응답 없음' 이면 옛 agent 를 TaskStop 하고 같은 등급으로 새로 띄우는 줄이 없다: '$f'" ;; esac
  f=$(printf '%s\n' "$w" | grep -F '`깨움 뒤 응답 <시각>` 이면' || true)
  case $f in *'다시 깨운다'*'상한 없음'*) ;; *) bad "깨운다: '깨움 뒤 응답 <시각>' 이면 상한 없이 다시 깨우는 줄이 없다: '$f'" ;; esac
  f=$(printf '%s\n' "$w" | grep -F '`깨움 뒤 응답 판정 불가(...)` 이면' || true)
  case $f in *'`TaskStop` 하지 않고'*'다시 깨운다'*) ;; *) bad "깨운다: '깨움 뒤 응답 판정 불가' 이면 TaskStop 하지 않고 다시 깨우는 줄이 없다: '$f'" ;; esac
  case $w in *'시각보다 앞이면'*|*'시각보다 뒤면'*) bad "깨운다: 흔적 시각으로 반응을 가르는 옛 기준이 남았다" ;; esac
  grep -E '^\| `in-flight\.sh` \|' "$sk" | grep -F -- '--agent' | grep -E '\| [0-9, ]*6, 7 \|$' >/dev/null || bad "스크립트 표의 in-flight.sh 행에 --agent 와 단계 6, 7 이 없다"
  awk '/^\*\*기다림에는 깨울 사건이 있어야 한다\*\*/ { f = 1 } f && /^$/ { exit } f' "$sk" | grep -F 'in-flight.sh --agent --wait' >/dev/null || bad "'기다림에는 깨울 사건' 문단에 감시가 없다"
  w=$(awk '/^## 6\./ { f = 1; next } /^## 7\./ { f = 0 } f' "$sk")
  for f in '<세션 scratchpad>/<N>' '`<scratch>`' '`scratch <경로>`'; do
    case $w in *"$f"*) ;; *) bad "6단계에 '$f' 가 없다" ;; esac
  done
  # 재실행 지시의 기다림 규칙은 references/inspection.md 로 옮겼다(#109). 맡기는 문장도 '재실행 맡기기' 절로 옮겼다(#107): 3항 (a) 에는 가리킴만
  w=$(awk '/^   - \(a\) \*\*재실행\*\*/ { f = 1; print; next } f && /^   - \(b\)/ { f = 0 } f' "$sk" | joined)
  case $w in *'오래 걸리는 것을 맡기면 `references/inspection.md` 의 "재실행 맡기기" 대로 한다.'*) ;; *) bad "7단계 3항 (a) 에 inspection.md 재실행 맡기기 가리킴이 없다" ;; esac
  case $(ref_sec "$dir/references/inspection.md" '재실행 맡기기' | joined) in *'그 지시에는 아래 "재실행 지시의 기다림 규칙" 을 넣는다.'*) ;;
    *) bad "inspection.md '재실행 맡기기' 절에 기다림 규칙 가리킴이 없다" ;; esac
  case $w in *'`nohup`'*|*'폴링하는 루프'*) bad "7단계 3항 (a) 에 inspection.md 로 옮긴 기다림 규칙이 다시 있다" ;; esac
  w=$(ref_sec "$dir/references/inspection.md" '재실행 지시의 기다림 규칙')
  for f in '`run_in_background`' '`( ... & )`' '`timeout`' '`**Waiting**`' '그 실행의 로그 경로' '마지막이' '기다리거나 `TaskStop` 하고' '멈춘 것을 리포트에 적어'; do
    case $w in *"$f"*) ;; *) bad "inspection.md '재실행 지시의 기다림 규칙' 절에 '$f' 가 없다" ;; esac
  done
  w=$(ref_sec "$wk" '리포트 뒤의 알림' | awk '/^근거:/ { exit } 1')
  for f in '`has not reported yet` 이면 위 감시와 판정 규칙을 따른다' '`report was delivered` 이고 `still running` 이면' \
           '**그 agent id 로 `TaskStop`** 을 리포트마다 한 번 한다' '`No task found` 는 이미 끝난 것이니 무시한다' '`SendMessage` 가 agent 를 다시 깨우고'; do
    case $w in *"$f"*) ;; *) bad "알림 절 규칙에 '$f' 가 없다" ;; esac
  done
  awk '/^## 9\./ { f = 1; next } f' "$sk" | grep -F '일하는 중' | grep -F -- '--agent' >/dev/null || bad "9단계에 '일하는 중' 의 --agent 판정 근거가 없다"
  awk '/^## 9\./ { f = 1; next } f' "$sk" | joined | grep -F '`STALLED` 면 보고 전에 `references/waking.md` 의 "깨운다" 대로 깨운다.' >/dev/null || bad "9단계가 STALLED 면 waking.md 의 깨운다를 가리키지 않는다"
  w=$(awk '/^\*\*상태 블록\*\*/ { f = 1 } f && /^진행 목록:/ { g = 1 } g && /^```$/ { exit } g' "$sk")
  for f in '#<x> grilling, agent <id>, scratch <경로>, 감시 <task id|없음>[, 확인 <epoch>[(진전 없음[, 재실패 <epoch>])]][, 깨움 <epoch>]' 'worktree <경로>, scratch <경로>, 감시 <task id|없음>[, 확인 <epoch>[(진전 없음[, 재실패 <epoch>])]][, 깨움 <epoch>]'; do
    case $w in *"$f"*) ;; *) bad "상태 블록 진행 목록에 '$f' 가 없다" ;; esac
  done
  for f in "$dir/references/grill-brief.md" "$ib" "$dir/references/review-brief.md"; do
    w=$(grep -F -- '- **Waiting**:' "$f" || true)
    [ -n "$w" ] || { bad "$(basename "$f") 에 Waiting 줄이 없다"; continue; }
    for sec in '`run_in_background` on the command itself' '`( ... & )`' 'polls a log' 'bound it with `timeout`' \
               'ends when the awaited run ends' 'takes precedence over any tool' 'what you wait for and when it should end, with the log path of that run' \
               'not your last' 'before you send it' 'leave nothing running'; do
      case $w in *"$sec"*) ;; *) bad "$(basename "$f") 의 Waiting 줄에 '$sec' 가 없다" ;; esac
    done
  done
  w=$(grep -F -- '- **Waiting**:' "$dir/references/grill-brief.md" || true)
  for f in "$ib" "$dir/references/review-brief.md"; do
    [ "$(grep -F -- '- **Waiting**:' "$f" || true)" = "$w" ] || bad "$(basename "$f") 의 Waiting 줄이 grill-brief 와 바이트 단위로 같지 않다"
  done
  case $w in *'Your last act is the report: before you send it, wait for every background run you started to end or stop it (TaskStop), say in the report which runs you stopped and why, and leave nothing running.'*) ;; *) bad "Waiting 줄에 마지막 문장이 통째로 없다" ;; esac
  local gb=$dir/references/grill-brief.md rb=$dir/references/review-brief.md
  for f in "$gb" "$ib" "$rb"; do
    w=$(grep -n -F -- '- **Waiting**:' "$f" | cut -d: -f1)
    [ -n "$w" ] && [ "$(sed -n "$((w + 1))p" "$f" | cut -c1-14)" = '- **Output**: ' ] || bad "$(basename "$f") 의 Output 줄이 Waiting 줄 바로 다음에 없다"
  done
  w=$(grep -F -- '- **Output**:' "$gb" || true)
  for f in "$ib" "$rb"; do
    [ "$(grep -F -- '- **Output**:' "$f" || true)" = "$w" ] || bad "$(basename "$f") 의 Output 줄이 grill-brief 와 바이트 단위로 같지 않다"
  done
  for sec in '`<scratch>`' 'whatever its size' '`--stat`' '`wc -l`' '`offset`/`limit`' 'quoted verdict lines'; do
    case $w in *"$sec"*) ;; *) bad "Output 줄에 '$sec' 가 없다" ;; esac
  done
  grep -F 'Do not edit files.' "$gb" | grep -F 'only files you write are logs' | grep -F '`<scratch>`' >/dev/null || bad "grill-brief 의 읽기 전용 규칙이 scratch 아래 로그만 허용하지 않는다"
  grep -F 'Your scratch directory' "$rb" | grep -F '`<scratch>`' >/dev/null || bad "review-brief 에 <scratch> 를 정하는 줄이 없다"
  w=$(tr '\n' ' ' < "$sk" | tr -s ' ')
  case $w in *'너도 시험, diff, 서브에이전트 로그는 파일로 받아 판정 줄과 요약만 읽는다(7단계 3항 (a) 와 같다).'*) ;; *) bad "SKILL.md 에 로그 규칙 문장이 통째로 없다" ;; esac
  case $(ref_sec "$wk" '사용 한도, API 오류' | tr '\n' ' ' | tr -s ' ') in *'"멈춘 자리에서 이어 하라, 끝난 백그라운드 실행의 결과는 다시 돌리지 말라, 지시문의 Output 줄대로 출력은 로그 파일로 받고 필요한 줄만 읽어라, 확인한 것만으로 먼저 보고해도 된다(못 본 것은 미확인으로 적는다)"'*) ;;
    *) bad "waking.md '사용 한도, API 오류' 절에 재개 메시지가 통째로 없다" ;; esac
  w=$(awk '/^## 2\./ { f = 1; next } /^## 3\./ { f = 0 } f' "$sk" | tr '\n' ' ' | tr -s ' ')
  case $w in *'grilling 에도 `<세션 scratchpad>/<N>` 를 scratch 로 정해 지시문의 `<scratch>` 로 넘기고 진행 목록 그 줄에 `scratch <경로>` 로 적는다.'*) ;; *) bad "2단계에 grilling 의 scratch 를 정하는 문장이 없다" ;; esac
  grep -F 'and told to continue' "$ib" | grep -F 'woken because you looked stalled' >/dev/null || bad "implement-brief 의 이어 하기 줄에 정체로 깨웠을 때가 없다"
  grep -F 'Your scratch directory' "$ib" | grep -F '`<scratch>`' >/dev/null || bad "implement-brief 에 <scratch> 를 정하는 줄이 없다"
  grep -F '감시' "$dir/references/watching.md" | grep -F 'wait-prs.sh' | grep -F '따로 센다' >/dev/null || bad "watching.md 에 감시는 따로 센다는 줄이 없다"
  w=$(awk '/^# ---- --agent/ { f = 1 } /^# --where:/ { f = 0 } f' "$FLIGHT")
  [ -n "$w" ] || bad "in-flight.sh 에 --agent 절이 없다"
  for f in '/proc' '-printf' 'date -d' 'date -r' 'readlink -f'; do
    case $w in *"$f"*) bad "in-flight.sh 의 --agent 절이 이식되지 않는 '$f' 를 쓴다" ;; esac
  done
  run_script native "$FLIGHT" -h
  for f in 'in-flight.sh --agent <id> [--path <p>]... [--idle-min N] [--after T] [--wait [--interval S] [--check-min N]]' '보고 확인 <분>분 경과' '기준 시각' '미래 시각 흔적' '허용 오차는 300초' '깨움 뒤 응답 없음' '12자리' '6자리 안의 양의 정수가 아닌 --idle-min, --interval' '깨움 뒤 응답 판정 불가(<이유>)' '경로 속 줄바꿈은 근거 줄에서' '<숫자><공백><글자>' '이름 속 빈 줄과 끝 줄바꿈은 근거 줄에서 사라진다' '이름으로 흔적을 위조할 수 있다' '우연한 이름을 위한 처리이고 악의적 이름은 막지 않는다.' '위조는 정체를 늦게 알릴 뿐 WORKING 을 STALLED 로 바꾸지 않는다' '`subagents/` 바로 아래 기록만 본다' 'WORKING' 'STALLED' 'UNKNOWN' 'Output is being written to:'; do
    expect_out_has "$f"
  done
}

# ---- in-flight --where: 실행 위치(플러그인인가, 낡은 사본인가) ----
# where_setup -- $WH 아래에 가짜 설정 디렉터리, 설치된 플러그인(inst), 사본(copy)을 둔다. 스크립트는 $FLIGHT(변이 사본일 수 있다)를 복사해 쓴다.
# 플러그인 SKILL.md 는 "plug", 사본은 "old" 로 다르게 둔다. installed_plugins.json 은 inst 를 가리킨다.
where_setup() {
  WH=$TMP/wh; rm -rf "$WH"; mkdir -p "$WH/cfg/plugins" "$TMP/nogit"
  WINST=$WH/inst/agent-dispatch/1.11.0
  mkdir -p "$WINST/skills/agent-dispatch/scripts" "$WH/copy/skills/agent-dispatch/scripts"
  cp "$FLIGHT" "$WINST/skills/agent-dispatch/scripts/in-flight.sh"
  cp "$FLIGHT" "$WH/copy/skills/agent-dispatch/scripts/in-flight.sh"
  echo plug > "$WINST/skills/agent-dispatch/SKILL.md"
  echo old > "$WH/copy/skills/agent-dispatch/SKILL.md"
  printf '{"plugins":{"agent-dispatch@skill":[{"scope":"user","installPath":"%s","version":"1.11.0"}],"other@skill":[{"installPath":"/x","version":"9"}]}}\n' "$WINST" > "$WH/cfg/plugins/installed_plugins.json"
}
# run_where <스크립트 디렉터리(scripts)> [인자...] -- git 밖에서 그 스크립트를 $WH/cfg 설정으로 돌린다. PATH 앞에 STUB_BIN(gh 스텁)이 있다
run_where() {
  local sd=$1; shift
  RC=0
  OUT=$(cd "$TMP/nogit" && PATH="$STUB_BIN:$PATH" CLAUDE_CONFIG_DIR=$WH/cfg GIT_CEILING_DIRECTORIES=$TMP timeout 20 bash "$sd/in-flight.sh" "$@" 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
}
WCOPY() { echo "$WH/copy/skills/agent-dispatch/scripts"; }
WPLUG() { echo "$WINST/skills/agent-dispatch/scripts"; }
case_where_plugin() { # installPath 안에서 돌면 PLUGIN
  where_setup
  run_where "$(WPLUG)" --where
  expect_rc 0; expect_err_empty
  expect_out "WHERE plugin $WINST/skills/agent-dispatch"$'\n'"INSTALLED agent-dispatch@skill 1.11.0 $WINST"$'\n'"VERDICT PLUGIN"
}
case_where_stale() { # 다른 디렉터리이고 SKILL.md 가 다르면 copy, STALE
  where_setup
  run_where "$(WCOPY)" --where
  expect_rc 0; expect_err_empty
  expect_out "WHERE copy $WH/copy/skills/agent-dispatch"$'\n'"INSTALLED agent-dispatch@skill 1.11.0 $WINST"$'\n'"VERDICT STALE"
}
case_where_same() { # 내용이 같은 사본은 SAME
  where_setup; cp "$WINST/skills/agent-dispatch/SKILL.md" "$WH/copy/skills/agent-dispatch/SKILL.md"
  run_where "$(WCOPY)" --where
  expect_rc 0; expect_out_has "WHERE copy "; expect_out_has "VERDICT SAME"
}
where_same_skill_md() { cp "$WINST/skills/agent-dispatch/SKILL.md" "$WH/copy/skills/agent-dispatch/SKILL.md"; }
case_where_stale_references() { # SKILL.md 는 같고 references 만 다르면 STALE
  where_setup; where_same_skill_md
  mkdir -p "$WINST/skills/agent-dispatch/references" "$WH/copy/skills/agent-dispatch/references"
  echo new > "$WINST/skills/agent-dispatch/references/waking.md"; echo old > "$WH/copy/skills/agent-dispatch/references/waking.md"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT STALE"
}
case_where_stale_only_in_copy() { # references 파일이 사본에만 있으면 STALE
  where_setup; where_same_skill_md
  mkdir -p "$WH/copy/skills/agent-dispatch/references"; echo x > "$WH/copy/skills/agent-dispatch/references/extra.md"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT STALE"
}
case_where_stale_only_in_installed() { # references 파일이 설치본에만 있으면 STALE
  where_setup; where_same_skill_md
  mkdir -p "$WINST/skills/agent-dispatch/references"; echo x > "$WINST/skills/agent-dispatch/references/extra.md"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT STALE"
}
case_where_stale_scripts_file() { # scripts/ 의 파일 하나만 다르면 STALE
  where_setup; where_same_skill_md
  echo new > "$WINST/skills/agent-dispatch/scripts/helper.sh"; echo old > "$WH/copy/skills/agent-dispatch/scripts/helper.sh"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT STALE"
}
case_where_stale_hidden_file() { # 숨은 파일 하나만 다르면 STALE
  where_setup; where_same_skill_md
  echo new > "$WINST/skills/agent-dispatch/.hidden"; echo old > "$WH/copy/skills/agent-dispatch/.hidden"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT STALE"
}
case_where_file_symlink_followed() { # 파일 링크는 따라간 내용으로 견준다: 같으면 SAME, 한쪽 대상이 달라지면 STALE
  where_setup; where_same_skill_md
  echo same > "$WH/t_inst"; echo same > "$WH/t_copy"
  ln -s "$WH/t_inst" "$WINST/skills/agent-dispatch/l"; ln -s "$WH/t_copy" "$WH/copy/skills/agent-dispatch/l"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT SAME"
  echo changed > "$WH/t_inst"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT STALE"
}
case_where_dir_symlink_loops() { # 자기를 가리키는 디렉터리 링크 둘이 양쪽에 있어도 멈추지 않고 SAME
  where_setup; where_same_skill_md
  local d; for d in "$WINST" "$WH/copy"; do ln -s . "$d/skills/agent-dispatch/loop1"; ln -s . "$d/skills/agent-dispatch/loop2"; done
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT SAME"
}
case_where_stale_dir_symlink_one_side() { # 디렉터리 링크가 한쪽에만 있으면 STALE
  where_setup; where_same_skill_md
  ln -s . "$WINST/skills/agent-dispatch/dl"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT STALE"
}
case_where_stale_broken_symlink_installed() { # 깨진 링크가 설치본에만 있으면 STALE
  where_setup; where_same_skill_md
  ln -s /nonexistent-114 "$WINST/skills/agent-dispatch/broken"
  run_where "$(WCOPY)" --where; expect_rc 0; expect_out_has "VERDICT STALE"
}
case_where_none_no_file() { # installed_plugins.json 이 없으면 NONE
  where_setup; rm "$WH/cfg/plugins/installed_plugins.json"
  run_where "$(WCOPY)" --where
  expect_rc 0; expect_out "WHERE copy $WH/copy/skills/agent-dispatch"$'\n'"VERDICT NONE"
}
case_where_none_no_entry() { # agent-dispatch 항목이 없으면 NONE (다른 플러그인만 있다)
  where_setup; echo '{"plugins":{"other@skill":[{"installPath":"/x","version":"9"}]}}' > "$WH/cfg/plugins/installed_plugins.json"
  run_where "$(WCOPY)" --where
  expect_rc 0; expect_out "WHERE copy $WH/copy/skills/agent-dispatch"$'\n'"VERDICT NONE"
}
case_where_broken_json() { # 깨진 JSON 이면 UNKNOWN, exit 0
  where_setup; echo '{"plugins": [' > "$WH/cfg/plugins/installed_plugins.json"
  run_where "$(WCOPY)" --where
  expect_rc 0; expect_out "WHERE copy $WH/copy/skills/agent-dispatch"$'\n'"VERDICT UNKNOWN"
}
case_where_no_jq() { # jq 가 없어도 죽지 않고 UNKNOWN (PATH 에는 dirname, cmp 만 둔다)
  where_setup; rm -rf "$WH/nojq"; mkdir "$WH/nojq"
  ln -s "$(command -v dirname)" "$WH/nojq/dirname"; ln -s "$(command -v cmp)" "$WH/nojq/cmp"
  RC=0
  OUT=$(cd "$TMP/nogit" && PATH="$WH/nojq" CLAUDE_CONFIG_DIR=$WH/cfg "$BASH" "$(WCOPY)/in-flight.sh" --where 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
  expect_rc 0; expect_out "WHERE copy $WH/copy/skills/agent-dispatch"$'\n'"VERDICT UNKNOWN"
}
case_where_symlink_to_plugin() { # skills/agent-dispatch 가 installPath 를 가리키는 링크면 실제 경로로 풀어 PLUGIN
  where_setup; rm -rf "$WH/copy/skills/agent-dispatch"
  ln -s "$WINST/skills/agent-dispatch" "$WH/copy/skills/agent-dispatch"
  run_where "$(WCOPY)" --where
  expect_rc 0; expect_out_has "WHERE plugin $WINST/skills/agent-dispatch"; expect_out_has "VERDICT PLUGIN"
}
case_where_symlink_to_copy() { # 링크 대상이 다른 곳(낡은 사본)이면 그 실제 경로로 STALE
  where_setup; mkdir -p "$WH/real"; mv "$WH/copy/skills/agent-dispatch" "$WH/real/agent-dispatch"
  ln -s "$WH/real/agent-dispatch" "$WH/copy/skills/agent-dispatch"
  run_where "$(WCOPY)" --where
  expect_rc 0; expect_out_has "WHERE copy $WH/real/agent-dispatch"$'\n'; expect_out_has "VERDICT STALE"
}
case_where_installpath_via_symlink() { # installPath 가 링크를 거치고 끝에 슬래시가 있어도 실제 경로로 풀어 PLUGIN
  where_setup
  ln -s "$WH/inst" "$WH/instlink"
  printf '{"plugins":{"agent-dispatch@skill":[{"scope":"user","installPath":"%s/agent-dispatch/1.11.0/","version":"1.11.0"}]}}\n' "$WH/instlink" > "$WH/cfg/plugins/installed_plugins.json"
  run_where "$(WPLUG)" --where
  expect_rc 0; expect_out_has "WHERE plugin $WINST/skills/agent-dispatch"; expect_out_has "VERDICT PLUGIN"
}
case_where_outside_git_no_gh() { # git 밖, gh 없이 돈다(PATH 에 dirname, cmp, jq 만 둔다)
  where_setup; rm -rf "$WH/min"; mkdir "$WH/min"
  local t; for t in dirname cmp jq; do ln -s "$(command -v $t)" "$WH/min/$t"; done
  RC=0
  OUT=$(cd "$TMP/nogit" && PATH="$WH/min" CLAUDE_CONFIG_DIR=$WH/cfg GIT_CEILING_DIRECTORIES=$TMP "$BASH" "$(WCOPY)/in-flight.sh" --where 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
  expect_rc 0; expect_err_empty; expect_out_has "VERDICT STALE"
}
case_where_empty_version() { # version 이 빈 문자열이어도 칸이 밀리지 않아 PLUGIN, INSTALLED 의 installPath 칸이 맞다
  where_setup
  printf '{"plugins":{"agent-dispatch@skill":[{"scope":"user","installPath":"%s","version":""}]}}\n' "$WINST" > "$WH/cfg/plugins/installed_plugins.json"
  run_where "$(WPLUG)" --where
  expect_rc 0; expect_err_empty
  expect_out "WHERE plugin $WINST/skills/agent-dispatch"$'\n'"INSTALLED agent-dispatch@skill - $WINST"$'\n'"VERDICT PLUGIN"
}
case_where_empty_installpath() { # installPath 가 빈 문자열인 항목은 건너뛰고 뒤 항목으로 PLUGIN, 칸은 밀리지 않는다
  where_setup
  printf '{"plugins":{"agent-dispatch@skill":[{"installPath":"","version":"2.0.0"},{"installPath":"%s","version":"1.11.0"}]}}\n' "$WINST" > "$WH/cfg/plugins/installed_plugins.json"
  run_where "$(WPLUG)" --where
  expect_rc 0; expect_err_empty
  expect_out "WHERE plugin $WINST/skills/agent-dispatch"$'\n'"INSTALLED agent-dispatch@skill 2.0.0 "$'\n'"INSTALLED agent-dispatch@skill 1.11.0 $WINST"$'\n'"VERDICT PLUGIN"
}
case_where_cdpath() { # CDPATH 아래에 scripts/ 가 있고 상대 $0 으로 불러도 D 는 한 줄이고 PLUGIN
  where_setup; mkdir -p "$WH/cdx/scripts"
  RC=0
  OUT=$(cd "$WINST/skills/agent-dispatch" && PATH="$STUB_BIN:$PATH" CDPATH=$WH/cdx CLAUDE_CONFIG_DIR=$WH/cfg GIT_CEILING_DIRECTORIES=$TMP timeout 20 bash scripts/in-flight.sh --where 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
  expect_rc 0; expect_err_empty
  expect_out "WHERE plugin $WINST/skills/agent-dispatch"$'\n'"INSTALLED agent-dispatch@skill 1.11.0 $WINST"$'\n'"VERDICT PLUGIN"
}
case_where_rejects_args() { # 인자를 주면 exit 2
  where_setup
  run_where "$(WCOPY)" --where 5
  expect_rc 2; expect_out_empty
  [ -n "$ERR" ] || bad "stderr 에 이유가 없다"
  run_where "$(WCOPY)" --where --repo o/r
  expect_rc 2; expect_out_empty
}
# ---- in-flight.sh: OpenCode 어댑터(#118) ----
# fixture DB 는 test-opencode-fixture.py 가 spec($OCX/spec)으로 $OCX/data/opencode/opencode.db 에 만든다(사내 v2.3.0 schema 의
# 쓰는 표와 열, 빈 part/session_part, 행은 WAL 에만). 살아 있는 opencode 프로세스는 PATH 앞의 가짜 ps 가 정한다(10분 전에 뜬 것 하나):
# 이 PC 에 진짜 opencode 서비스가 떠 있어도 판정이 같다. python3 가 없으면 이 절의 경우는 SKIP 이다.
oc_setup() {
  command -v python3 >/dev/null || { echo "SKIP python3 없음: $CASE"; SKIP=$((SKIP + 1)); return 1; }
  peers_setup
  OCX=$TMP/oc OC_NOW=$(( $(date +%s) * 1000 )) OC_SID=
  rm -rf "$OCX" "$TMP/nogit"; mkdir -p "$OCX/data/opencode/shell/k1" "$OCX/psbin" "$OCX/bin" "$OCX/home" "$TMP/nogit"
  : > "$OCX/spec"
  printf '#!/bin/sh\nif [ "$*" = "-A -o etime=,comm=" ]; then echo "  10:00 opencode"; else exec %s "$@"; fi\n' "$(command -v ps)" > "$OCX/psbin/ps"
  chmod +x "$OCX/psbin/ps"; ln -s "$BASH" "$OCX/bin/opencode"
  OC_DB=$OCX/data/opencode/opencode.db
}
oc_session() { # <id> <parent|-> <directory> [<time_updated ms, 기본 지금>] [<time_archived|->] [<time_idle|->] [<idle_outcome|->]
  printf 'session\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-$OC_NOW}" "${5:--}" "${6:--}" "${7:--}" >> "$OCX/spec"
}
oc_msg() { printf 'message\t%s\t%s\t%s\t%s\n' "$@" >> "$OCX/spec"; }   # <session> <type> <time_created ms> <data JSON>
# oc_shell <session> <time ms> <workdir> <command> [<output>] [<state.metadata JSON, 기본 {}>] [<background, 기본 true>]
# -- assistant 메시지 하나(content[] 안의 셸 도구 흔적)
oc_shell() {
  local meta='{}'; [ -z "${6:-}" ] || meta=$6
  oc_msg "$1" assistant "$2" "{\"time\":{\"created\":$2},\"content\":[{\"type\":\"tool\",\"name\":\"shell\",\"state\":{\"status\":\"completed\",\"input\":{\"command\":\"$4\",\"workdir\":\"$3\",\"background\":${7:-true}},\"output\":\"${5:-}\",\"metadata\":$meta}}]}"
}
oc_user() { oc_msg "$1" user "$2" "{\"time\":{\"created\":$2},\"text\":\"$3\"}"; }   # <session> <time ms> <글>
oc_build() { rm -f "$OC_DB" "$OC_DB-wal" "$OC_DB-shm"; python3 -I "$SCRIPTS/test-opencode-fixture.py" "$OCX/spec" "$OC_DB"; }
oc_env() { # <명령...> -- fixture 의 env 로 돌린다(IN_FLIGHT_HARNESS 는 부르는 쪽이 정한다)
  env PATH="$OCX/psbin:$STUB_BIN:$PATH" CLAUDE_CONFIG_DIR="$PCFG" XDG_DATA_HOME="$OCX/data" OPENCODE_SESSION_ID="$OC_SID" \
    GIT_CEILING_DIRECTORIES="$TMP" "$@"
}
oc_env_exec() { # oc_env 와 같되 이 셸을 그 명령으로 바꾼다(run_oc_parent 의 $! 가 가짜 opencode 의 pid 이게)
  exec env PATH="$OCX/psbin:$STUB_BIN:$PATH" CLAUDE_CONFIG_DIR="$PCFG" XDG_DATA_HOME="$OCX/data" OPENCODE_SESSION_ID="$OC_SID" \
    GIT_CEILING_DIRECTORIES="$TMP" "$@"; }
# run_oc_at <디렉터리> [인자...] -- IN_FLIGHT_HARNESS=opencode 로 돌린다
run_oc_at() {
  local dir=$1; shift
  RC=0
  OUT=$(cd "$dir" && IN_FLIGHT_HARNESS=opencode oc_env timeout 20 bash "$FLIGHT" "$@" 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
}
run_oc_agent() { run_oc_at "$TMP/nogit" --agent "$@"; }
# run_oc_parent <디렉터리> <스크립트> [인자...] -- IN_FLIGHT_HARNESS 를 비우고(판별에 맡긴다) 이름이 opencode 인 bash 를 부모로 두고
# 돌린다. 끝나면 그 bash 는 sleep 으로 바뀌어 살아 남는다(그 pid 로 남긴 claim 이 살아 있게). OCPID 에 그 pid
run_oc_parent() {
  local dir=$1; shift
  rm -f "$OCX/fifo"; mkfifo "$OCX/fifo"; exec 7<>"$OCX/fifo"
  ( cd "$dir" && IN_FLIGHT_HARNESS="${OC_HARNESS-}" OCX="$OCX" oc_env_exec "$OCX/bin/opencode" -c \
      'timeout 20 bash "$@" >"$OCX/so" 2>"$OCX/se"; echo $? >"$OCX/fifo"; exec sleep 60' opencode "$@" ) &
  OCPID=$!; PEER_PIDS+=("$!")
  RC=; read -r -t 25 RC <&7; exec 7<&-
  OUT=$(cat "$OCX/so" 2>/dev/null); ERR=$(cat "$OCX/se" 2>/dev/null)
}
oc_claim_field() { jq -r ".$1" "$PCFG/agent-dispatch/claims/o_r_5.json" 2>/dev/null; }

case_oc_detect_parent() { # IN_FLIGHT_HARNESS 없이: 가장 가까운 조상이 opencode 면 OpenCode(더 먼 조상의 Claude Code 세션 파일보다 앞선다)
  oc_setup || return 0
  fake_session $$ far sfar "$PREPO"
  run_oc_parent "$PREPO" "$FLIGHT" --claim --repo o/r 5
  expect_rc 0; expect_out 'claimed #5'
  [ "$(oc_claim_field pid)" = "$OCPID" ] && [ "$(oc_claim_field name)" = - ] || bad "opencode 조상($OCPID)의 claim 이 아니다: $(cat "$PCFG/agent-dispatch/claims/o_r_5.json")"
  peers_teardown
}
case_oc_detect_nearer_claude() { # 세션 파일이 있는 조상이 opencode 조상보다 가까우면 Claude Code 다
  oc_setup || return 0
  cat > "$OCX/near.sh" <<'SH'
#!/bin/bash
printf '{"pid":%s,"procStart":"-","name":"near","sessionId":"sn","cwd":"%s"}\n' "$$" "$PWD" > "$CLAUDE_CONFIG_DIR/sessions/$$.json"
bash "$@"; exit $?
SH
  run_oc_parent "$PREPO" "$OCX/near.sh" "$FLIGHT" --claim --repo o/r 5
  expect_rc 0
  [ "$(oc_claim_field name)" = near ] || bad "가까운 Claude Code 세션(near)의 claim 이 아니다: $(cat "$PCFG/agent-dispatch/claims/o_r_5.json")"
  peers_teardown
}
case_oc_detect_env_claude() { # IN_FLIGHT_HARNESS=claude 면 opencode 조상이 있어도 Claude Code 의 조상(세션 파일)을 찾는다
  oc_setup || return 0
  fake_session $$ far sfar "$PREPO"
  OC_HARNESS=claude run_oc_parent "$PREPO" "$FLIGHT" --claim --repo o/r 5
  expect_rc 0
  [ "$(oc_claim_field name)" = far ] || bad "IN_FLIGHT_HARNESS=claude 인데 Claude Code 세션(far)의 claim 이 아니다: $(cat "$PCFG/agent-dispatch/claims/o_r_5.json")"
  peers_teardown
}
case_oc_detect_neither() { # 조상에 세션 파일도 opencode 도 없으면 Claude Code 경로다(부모가 없어진 프로세스로 돌린다)
  oc_setup || return 0
  rm -f "$OCX/fifo"; mkfifo "$OCX/fifo"; exec 7<>"$OCX/fifo"
  ( ( cd "$TMP/nogit" && PI_SESSION_FILE= PI_SESSION_ID= PI_TOOL_CALL_ID= IN_FLIGHT_HARNESS= OCX="$OCX" oc_env bash -c \
      'timeout 20 bash "$@" >"$OCX/so" 2>"$OCX/se"; echo $? >"$OCX/fifo"' _ "$FLIGHT" --agent zz9 ) & )
  RC=; read -r -t 25 RC <&7; exec 7<&-
  OUT=$(cat "$OCX/so" 2>/dev/null)
  expect_rc 0
  expect_out "UNKNOWN zz9 - -"$'\n'"    기록이 없다: $PCFG/projects/*/*/subagents/agent-zz9.jsonl"
}
case_oc_detect_bad_env() { # IN_FLIGHT_HARNESS 가 claude, opencode 가 아니면 exit 2
  oc_setup || return 0
  RC=0; OUT=$(cd "$TMP/nogit" && IN_FLIGHT_HARNESS=codex oc_env bash "$FLIGHT" --agent zz9 2>"$TMP/se") || RC=$?; ERR=$(cat "$TMP/se")
  expect_rc 2; expect_out_empty
  case $ERR in *IN_FLIGHT_HARNESS*) ;; *) bad "stderr 에 이유가 없다: '$ERR'" ;; esac
}

# --agent <ses_...>: 기록은 session_v2 의 그 세션, 흔적은 마지막 메시지 시각, 기록에 나온 sh_ id 의 .out, --path
case_oc_agent_working() { # 새 메시지면 WORKING, 가장 늦은 흔적과 기록 칸은 <db>#<id>
  oc_setup || return 0
  oc_session ses_a - "$PWT"; oc_session ses_sub ses_a "$PWT"; oc_user ses_sub "$OC_NOW" go; oc_build
  run_oc_agent ses_sub
  expect_rc 0; expect_err_empty
  [ "$(first_line)" = "WORKING ses_sub 0 $OC_DB#ses_sub" ] || bad "첫 줄이 'WORKING ses_sub 0 $OC_DB#ses_sub' 가 아니다: '$OUT'"
  expect_out_has "    기록 $OC_DB#ses_sub"; expect_out_has '    출력 파일을 찾지 못했다'
}
case_oc_agent_stalled() { # 마지막 메시지가 20분 전이면 STALLED 20
  oc_setup || return 0
  oc_session ses_sub ses_a "$PWT"; oc_user ses_sub $(( OC_NOW - 1200000 )) go; oc_build
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "STALLED ses_sub 20 $OC_DB#ses_sub" ] || bad "첫 줄이 'STALLED ses_sub 20 $OC_DB#ses_sub' 가 아니다: '$OUT'"
}
case_oc_agent_unknown() { # 그 id 의 세션이 없으면 UNKNOWN, 근거 줄은 <db>#<id>
  oc_setup || return 0
  oc_session ses_sub ses_a "$PWT"; oc_user ses_sub "$OC_NOW" go; oc_build
  run_oc_agent ses_none
  expect_rc 0; expect_out "UNKNOWN ses_none - -"$'\n'"    기록이 없다: $OC_DB#ses_none"
}
case_oc_agent_shell_out() { # background 셸 도구의 state.metadata 값이 통째로 sh_ id 면 그 .out 이 흔적이다(mtime 과 마지막 줄). 기록에 없는 남의 .out, 포그라운드 셸의 id 는 아니다
  oc_setup || return 0
  local old=$(( OC_NOW - 1200000 )) k=$OCX/data/opencode/shell/k1
  local mine=$k/sh_mine1.out theirs=$k/sh_theirs.out fg=$k/sh_fg1.out
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$old" "$PWT" 'npm test' '' '{"shellID":"sh_mine1"}'
  oc_shell ses_sub "$old" "$PWT" 'make' '' '{"shellID":"sh_gone1"}'
  oc_shell ses_sub "$old" "$PWT" 'ls' '' '{"shellID":"sh_fg1"}' false
  oc_build
  printf 'step 1\nstep 2 ok\n' > "$mine"; : > "$theirs"; : > "$fg"
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "WORKING ses_sub 0 $mine" ] || bad "기록에 나온 .out 이 새것이면 'WORKING ses_sub 0 $mine' 여야 한다: '$OUT'"
  expect_out_has "    출력 파일 1개, 가장 늦은 것 "; expect_out_has '    출력 마지막 줄 step 2 ok'
  stale "$mine"
  run_oc_agent ses_sub
  [ "$(first_line)" = "STALLED ses_sub 20 $OC_DB#ses_sub" ] || bad "남의 .out($theirs)이나 포그라운드 셸의 .out($fg)만 새것이면 'STALLED ses_sub 20 $OC_DB#ses_sub' 여야 한다: '$OUT'"
  rm -f "$mine"
  run_oc_agent ses_sub
  expect_out_has '    출력 파일을 찾지 못했다'
}
case_oc_agent_api_error() { # 마지막 assistant 의 error 가 근거 줄(판정은 그대로). 뒤에 이어 한 assistant 가 있으면 없다
  oc_setup || return 0
  oc_session ses_sub ses_a "$PWT"
  oc_msg ses_sub assistant "$OC_NOW" "{\"time\":{\"created\":$OC_NOW},\"content\":[],\"error\":{\"name\":\"APIError\",\"data\":{\"message\":\"usage limit reached\\nmore\"}}}"
  oc_build
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "WORKING ses_sub 0 $OC_DB#ses_sub" ] || bad "판정이 바뀌었다: '$OUT'"
  expect_out_has '    API 오류 APIError usage limit reached'
  oc_msg ses_sub assistant "$OC_NOW" "{\"time\":{\"created\":$OC_NOW},\"content\":[]}"
  oc_build
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "WORKING ses_sub 0 $OC_DB#ses_sub" ] || bad "오류 뒤에 이어 한 기록의 판정이 'WORKING ses_sub 0 $OC_DB#ses_sub' 가 아니다: '$OUT'"
  case $OUT in *'API 오류'*) bad "오류 뒤에 이어 했는데 API 오류 줄이 남았다: '$OUT'" ;; esac
}
case_oc_agent_shell_listing() { # 셸 출력(state.output)에 나온 남의 sh_ id 는 흔적이 아니다
  oc_setup || return 0
  local old=$(( OC_NOW - 1200000 )) theirs=$OCX/data/opencode/shell/k1/sh_theirs.out
  oc_session ses_sub ses_a "$PWT"; oc_shell ses_sub "$old" "$PWT" 'ls ~/.local/share/opencode/shell/k1' 'sh_theirs.out'; oc_build
  echo busy > "$theirs"
  run_oc_agent ses_sub
  [ "$(first_line)" = "STALLED ses_sub 20 $OC_DB#ses_sub" ] || bad "남의 .out 이 흔적이 됐다: '$OUT'"
}
# oc_title_other <session> <time ms> -- background 셸의 title, metadata 글에 남의 sh_ id 가 든 항목(tail -f 로 남의 출력을 본다)
oc_title_other() {
  oc_msg "$1" assistant "$2" "{\"time\":{\"created\":$2},\"content\":[{\"type\":\"tool\",\"name\":\"shell\",\"state\":{\"title\":\"tail -f shell/k1/sh_theirs.out\",\"input\":{\"command\":\"tail -f shell/k1/sh_theirs.out\",\"background\":true},\"metadata\":{\"description\":\"watch sh_theirs\",\"output\":\"\"}}}]}"
}
case_oc_shell_id_title_text() { # background 셸의 title, metadata 글(통째로 id 가 아닌 값)에 든 남의 sh_ id 는 흔적이 아니다
  oc_setup || return 0
  local old=$(( OC_NOW - 1200000 ))
  oc_session ses_sub ses_a "$PWT"; oc_title_other ses_sub "$old"; oc_build
  echo busy > "$OCX/data/opencode/shell/k1/sh_theirs.out"
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "STALLED ses_sub 20 $OC_DB#ses_sub" ] || bad "남의 .out 이 흔적이 됐다: '$OUT'"
}
case_oc_shell_id_metadata_listing() { # background 셸의 metadata.output 목록에 든 남의 sh_ id 는 흔적이 아니다
  oc_setup || return 0
  local old=$(( OC_NOW - 1200000 ))
  oc_session ses_sub ses_a "$PWT"; oc_shell ses_sub "$old" "$PWT" 'ls shell/k1 &' '' '{"output":"sh_theirs.out\n"}'; oc_build
  echo busy > "$OCX/data/opencode/shell/k1/sh_theirs.out"
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "STALLED ses_sub 20 $OC_DB#ses_sub" ] || bad "남의 .out 이 흔적이 됐다: '$OUT'"
}
case_oc_agent_shell_pid() { # background 셸의 state.metadata.pid 마다 셸 PID 근거 줄(살아 있음/끝남). worktree 경로를 인자에 담은 남의 프로세스, 포그라운드 셸의 pid 는 아니다
  oc_setup || return 0
  local mine dead other
  live_pid; mine=$LIVE
  bash -c 'sleep 60; :' editor "$PWT" >/dev/null 2>&1 &
  PEER_PIDS+=("$!"); other=$!
  true & dead=$!; wait "$dead"
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'sleep 60' '' "{\"shellID\":\"sh_mine1\",\"pid\":$mine}"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'make' '' "{\"shellID\":\"sh_done1\",\"pid\":$dead}"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'ls' '' "{\"shellID\":\"sh_fg1\",\"pid\":$other}" false
  oc_build
  run_oc_agent ses_sub --path "$PWT"
  expect_rc 0
  expect_out_has "    셸 PID $mine (sh_mine1) 살아 있음"
  expect_out_has "    셸 PID $dead (sh_done1) 끝남"
  case $OUT in *"셸 PID $other "*) bad "worktree 경로를 인자에 담은 남의 프로세스나 포그라운드 셸의 pid($other)를 셸 PID 로 냈다: '$OUT'" ;; esac
  expect_out_has "    프로세스 $other "
  peers_teardown
}
case_oc_agent_shell_pid_not_int() { # state.metadata.pid 가 정수가 아니면(글, 참거짓, 소수) 셸 PID 근거 줄을 내지 않는다(정수인 옆 항목은 낸다)
  oc_setup || return 0
  live_pid
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'sleep 60' '' "{\"shellID\":\"sh_ok1\",\"pid\":$LIVE}"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'npm test' '' "{\"shellID\":\"sh_s1\",\"pid\":\"$LIVE\"}"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'make' '' '{"shellID":"sh_b1","pid":true}'
  oc_shell ses_sub "$OC_NOW" "$PWT" 'make' '' "{\"shellID\":\"sh_f1\",\"pid\":$LIVE.5}"
  oc_build
  run_oc_agent ses_sub
  expect_rc 0; expect_err_empty
  [ "$(first_line)" = "WORKING ses_sub 0 $OC_DB#ses_sub" ] || bad "첫 줄이 'WORKING ses_sub 0 $OC_DB#ses_sub' 가 아니다: '$OUT'"
  expect_out_has "    셸 PID $LIVE (sh_ok1) 살아 있음"
  [ "$(printf '%s\n' "$OUT" | grep -c '셸 PID')" = 1 ] || bad "정수가 아닌 pid 로 셸 PID 근거 줄을 냈다: '$OUT'"
  peers_teardown
}
case_oc_agent_shell_pid_guard() { # state.metadata.pid 가 1, 0, -5 면 셸 PID 근거 줄을 내지 않는다(1 보다 큰 옆 항목은 낸다)
  oc_setup || return 0
  live_pid
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'sleep 60' '' "{\"shellID\":\"sh_ok1\",\"pid\":$LIVE}"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'make' '' '{"shellID":"sh_p1","pid":1}'
  oc_shell ses_sub "$OC_NOW" "$PWT" 'make' '' '{"shellID":"sh_p0","pid":0}'
  oc_shell ses_sub "$OC_NOW" "$PWT" 'make' '' '{"shellID":"sh_pm5","pid":-5}'
  oc_build
  run_oc_agent ses_sub
  expect_rc 0; expect_err_empty
  expect_out_has "    셸 PID $LIVE (sh_ok1) 살아 있음"
  [ "$(printf '%s\n' "$OUT" | grep -c '셸 PID')" = 1 ] || bad "1 이하의 pid 로 셸 PID 근거 줄을 냈다: '$OUT'"
  peers_teardown
}
case_oc_agent_shell_pid_dedupe() { # 같은 셸(pid 와 sh_ id)이 기록에 두 번 나와도 근거 줄은 하나다. 시각은 먼저 나온 기록의 것이다
  oc_setup || return 0
  live_pid
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'sleep 60' '' "{\"shellID\":\"sh_d1\",\"pid\":$LIVE}"
  oc_shell ses_sub "$(( OC_NOW + 60000 ))" "$PWT" 'sleep 60' '' "{\"shellID\":\"sh_d1\",\"pid\":$LIVE}"
  oc_build
  run_oc_agent ses_sub
  expect_rc 0; expect_err_empty
  expect_out_has "    셸 PID $LIVE (sh_d1) 살아 있음"
  [ "$(printf '%s\n' "$OUT" | grep -c '셸 PID')" = 1 ] || bad "같은 셸의 근거 줄을 두 번 냈다: '$OUT'"
  peers_teardown
}
case_oc_agent_shell_pid_reuse() { # 그 기록의 메시지 시각보다 먼저 뜬 살아 있는 프로세스는 그 셸일 수 없다(pid 재사용). 살아 있음이 아니다
  oc_setup || return 0
  local mine
  live_pid; mine=$LIVE
  live_pid
  oc_session ses_sub ses_a "$PWT"
  # 기록은 LIVE 가 뜨고 2분 뒤다(시계 차이 허용 안이라 흔적은 지금으로 깎인다)
  oc_shell ses_sub "$(( OC_NOW + 120000 ))" "$PWT" 'make' '' "{\"shellID\":\"sh_old1\",\"pid\":$LIVE}"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'sleep 60' '' "{\"shellID\":\"sh_new1\",\"pid\":$mine}"
  oc_build
  run_oc_agent ses_sub
  expect_rc 0; expect_err_empty
  expect_out_has "    셸 PID $LIVE (sh_old1) 판정 불가(재사용 가능)"
  expect_out_has "    셸 PID $mine (sh_new1) 살아 있음"
  peers_teardown
}
case_oc_agent_shell_pid_other_user() { # 다른 사용자의 프로세스(kill -0 이 EPERM)는 끝남도 살아 있음도 아니다
  oc_setup || return 0
  local rp
  rp=$(ps -A -o pid=,uid= 2>/dev/null | awk -v me="$(id -u)" '$2 != me && $1 > 1 { print $1; exit }')
  if [ "$(id -u)" = 0 ] || [ -z "$rp" ]; then echo "SKIP 다른 사용자의 프로세스가 없다: $CASE"; SKIP=$((SKIP + 1)); return 0; fi
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'make' '' "{\"shellID\":\"sh_r1\",\"pid\":$rp}"
  oc_build
  run_oc_agent ses_sub
  expect_rc 0; expect_err_empty
  expect_out_has "    셸 PID $rp (sh_r1) 판정 불가(다른 사용자)"
}
case_oc_agent_shell_pid_reuse_old() { # 하루 전 기록의 pid 를 지금 뜬 남의 프로세스(sleep)가 쓴다. 기록 시각 뒤에 떴어도 args 에 기록된 명령이 없으면 살아 있음이 아니다
  oc_setup || return 0
  live_pid
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$(( OC_NOW - 86400000 ))" "$PWT" 'make' '' "{\"shellID\":\"sh_old1\",\"pid\":$LIVE}"
  oc_build
  run_oc_agent ses_sub --path "$PWT"
  expect_rc 0; expect_err_empty
  expect_out_has "    셸 PID $LIVE (sh_old1) 판정 불가(재사용 가능)"
  peers_teardown
}
case_oc_agent_shell_pid_command() { # 기록 시각 뒤에 뜨고 args 에 기록된 명령이 있는 프로세스는 살아 있음이다. 기록된 명령은 앞 40자만 맞으면 된다
  oc_setup || return 0
  local head='sleep 60; : 0123456789abcdefghijklmnopqrstuvwxyz' p i
  live_pid
  bash -c "$head first" >/dev/null 2>&1 & p=$!; PEER_PIDS+=("$p")
  for i in 1 2 3 4 5 6 7 8 9 10; do case $(ps -o args= -p "$p") in *"$head first"*) break ;; esac; sleep 0.1; done
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$OC_NOW" "$PWT" 'sleep 60' '' "{\"shellID\":\"sh_c1\",\"pid\":$LIVE}"
  # args 의 뒤는 기록과 다르다(앞 40자 'sleep 60; : 0123456789abcdefghijklmnopqr' 만 같다)
  oc_shell ses_sub "$OC_NOW" "$PWT" "$head second" '' "{\"shellID\":\"sh_c2\",\"pid\":$p}"
  oc_build
  run_oc_agent ses_sub
  expect_rc 0; expect_err_empty
  expect_out_has "    셸 PID $LIVE (sh_c1) 살아 있음"
  expect_out_has "    셸 PID $p (sh_c2) 살아 있음"
  pkill -P "$p" 2>/dev/null; peers_teardown
}
case_waking_kill_tree() { # waking.md 의 kill_tree 가 셸 pid 의 자손을 손자까지 멈춘다(pkill -P 와 kill 은 손자를 남긴다)
  command -v pgrep >/dev/null || { echo "SKIP pgrep 없음: $CASE"; SKIP=$((SKIP + 1)); return 0; }
  local fn p c g i left
  fn=$(ref_sec "$DOCS/references/waking.md" 'OpenCode 에서 옛 agent 를 바꾼다' | sed 's/^ *//' | grep '^kill_tree() {' || true)
  [ -n "$fn" ] || { bad "waking.md 의 OpenCode 절에 kill_tree 함수 줄이 없다"; return 0; }
  bash -c 'bash -c "sleep 60; :" & wait' >/dev/null 2>&1 & p=$!
  for i in 1 2 3 4 5 6 7 8 9 10; do
    c=$(pgrep -P "$p" | head -n 1); [ -z "$c" ] || g=$(pgrep -P "$c" | head -n 1)
    [ -z "${g:-}" ] || break; sleep 0.2
  done
  [ -n "${g:-}" ] || { bad "자식과 손자를 띄우지 못했다(p=$p c=${c:-})"; kill "$p" 2>/dev/null; return 0; }
  (eval "$fn"; kill_tree "$p")
  wait "$p" 2>/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10; do
    left=$(ps -o pid=,stat= -p "$c,$g" 2>/dev/null | awk '$2 !~ /^Z/ { print $1 }' | tr '\n' ' ')
    [ -n "$left" ] || break; sleep 0.2
  done
  [ -z "$left" ] || { bad "kill_tree 뒤에도 자손이 살아 있다: $left(c=$c g=$g)"; kill $left 2>/dev/null; }
}
case_oc_shell_id_title() { # background 셸의 title 이 통째로 sh_ id 면 그 .out 이 흔적이다(옆 항목 title 글의 남의 id 는 아니다)
  oc_setup || return 0
  local old=$(( OC_NOW - 1200000 )) k=$OCX/data/opencode/shell/k1
  oc_session ses_sub ses_a "$PWT"
  oc_msg ses_sub assistant "$old" "{\"time\":{\"created\":$old},\"content\":[{\"type\":\"tool\",\"name\":\"shell\",\"state\":{\"title\":\"sh_t1\",\"input\":{\"command\":\"make\",\"background\":true},\"output\":\"\"}}]}"
  oc_title_other ses_sub "$old"; oc_build
  echo busy > "$k/sh_theirs.out"; echo 'title ok' > "$k/sh_t1.out"
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "WORKING ses_sub 0 $k/sh_t1.out" ] || bad "첫 줄이 'WORKING ses_sub 0 $k/sh_t1.out' 가 아니다: '$OUT'"
  expect_out_has '    출력 파일 1개, 가장 늦은 것 '; expect_out_has '    출력 마지막 줄 title ok'
}
case_oc_shell_id_metadata_nested() { # background 셸의 metadata 안쪽(객체 안 목록) 값이 통째로 sh_ id 면 그 .out 이 흔적이다(옆 항목 목록 글의 남의 id 는 아니다)
  oc_setup || return 0
  local old=$(( OC_NOW - 1200000 )) k=$OCX/data/opencode/shell/k1
  oc_session ses_sub ses_a "$PWT"
  oc_shell ses_sub "$old" "$PWT" 'make' '' '{"shell":{"ids":["sh_n1"]}}'
  oc_shell ses_sub "$old" "$PWT" 'ls shell/k1 &' '' '{"output":"sh_theirs.out\n"}'; oc_build
  echo busy > "$k/sh_theirs.out"; echo 'nested ok' > "$k/sh_n1.out"
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "WORKING ses_sub 0 $k/sh_n1.out" ] || bad "첫 줄이 'WORKING ses_sub 0 $k/sh_n1.out' 가 아니다: '$OUT'"
  expect_out_has '    출력 파일 1개, 가장 늦은 것 '; expect_out_has '    출력 마지막 줄 nested ok'
}
case_oc_content_not_list() { # content 가 목록이 아닌 assistant 행은 셸 도구가 없는 것으로 본다(helper 가 멈추지 않는다)
  oc_setup || return 0
  oc_session ses_sub ses_a "$PWT"; oc_msg ses_sub assistant "$OC_NOW" "{\"time\":{\"created\":$OC_NOW},\"content\":5}"
  oc_session ses_wd - "$TMP/elsewhere"; oc_shell ses_wd "$OC_NOW" "$PWT" 'make'
  oc_msg ses_wd assistant "$OC_NOW" "{\"time\":{\"created\":$OC_NOW},\"content\":5}"; oc_build
  run_oc_agent ses_sub
  expect_rc 0
  [ "$(first_line)" = "WORKING ses_sub 0 $OC_DB#ses_sub" ] || bad "첫 줄이 'WORKING ses_sub 0 $OC_DB#ses_sub' 가 아니다: '$OUT'"
  run_oc_at "$PREPO" --peers --repo o/r
  expect_rc 0; expect_out "ses_wd"$'\t'"기록 cwd $PWT"
}
case_oc_agent_wake_reply() { # --after: 그 뒤 마지막 assistant time.created 면 응답, 없으면 응답 없음, time.created 를 못 읽은 assistant 가 있으면 판정 불가
  oc_setup || return 0
  local w=$(( OC_NOW / 1000 - 600 ))
  oc_session ses_sub ses_a "$PWT"
  oc_msg ses_sub assistant $(( (w - 60) * 1000 )) "{\"time\":{\"created\":$(( (w - 60) * 1000 ))},\"content\":[]}"
  oc_user ses_sub $(( w * 1000 )) wake; oc_build
  run_oc_agent ses_sub --after "$w"
  expect_rc 0; expect_out_has '    깨움 뒤 응답 없음'
  oc_msg ses_sub assistant $(( (w + 120) * 1000 + 5 )) "{\"time\":{\"created\":$(( (w + 120) * 1000 + 5 ))},\"content\":[]}"
  oc_build
  run_oc_agent ses_sub --after "$w"
  expect_out_has "    깨움 뒤 응답 $(fmt_epoch $(( w + 120 )))"
  : > "$OCX/spec"; oc_session ses_sub ses_a "$PWT"; oc_user ses_sub $(( w * 1000 )) wake
  oc_msg ses_sub assistant $(( (w + 5) * 1000 )) '{"content":[]}'
  oc_build
  run_oc_agent ses_sub --after "$w"
  expect_out_has '    깨움 뒤 응답 판정 불가(timestamp 를 읽지 못한 assistant 기록 1개)'
}

# 판정, --peers: 살아 있는 최상위 OpenCode 세션이 Claude Code 세션과 같은 판정 로직을 탄다(#112 의 같은 저장소, 다른 저장소 갈래 포함)
case_oc_peers() { # directory, 셸 workdir 이 worktree 면 낸다. 하위 세션, 보관된 세션, 낡은 세션, 자기 세션은 빼고 Claude Code 세션도 함께 낸다
  oc_setup || return 0; live_pid
  fake_session "$LIVE" peer-a sa "$PWT/src"
  oc_session ses_dir - "$PWT/src"; oc_user ses_dir "$OC_NOW" hi
  oc_session ses_wd - "$TMP/elsewhere" "$OC_NOW" - "$OC_NOW" succeeded; oc_shell ses_wd "$OC_NOW" "$PWT" 'make'
  oc_session ses_child ses_dir "$PWT"; oc_user ses_child "$OC_NOW" hi
  oc_session ses_arch - "$PWT" "$OC_NOW" "$OC_NOW"; oc_user ses_arch "$OC_NOW" hi
  oc_session ses_old - "$PWT" $(( OC_NOW - 1200000 )); oc_user ses_old "$OC_NOW" hi
  oc_session ses_me - "$PWT"; oc_user ses_me "$OC_NOW" hi
  oc_build; OC_SID=ses_me
  run_oc_at "$PREPO" --peers --repo o/r
  expect_rc 0; expect_err_empty
  expect_out "peer-a"$'\t'"세션 파일 cwd $PWT/src"$'\n'"ses_dir"$'\t'"세션 파일 cwd $PWT/src"$'\n'"ses_wd(마지막 idle $(fmt_epoch $(( OC_NOW / 1000 ))) succeeded)"$'\t'"기록 cwd $PWT"
  peers_teardown
}
case_oc_empty_session() { # 메시지 행이 없는 세션은 건너뛴다(근거가 되지 않는다). 옆 세션은 그대로 판정하고, --agent 는 기록 없음 근거를 낸다
  oc_setup || return 0
  oc_session ses_empty - "$PWT"
  oc_session ses_wd - "$TMP/elsewhere"; oc_shell ses_wd "$OC_NOW" "$PWT" 'make'; oc_build
  run_oc_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has "세션 ses_wd 이 worktree $PWT 에서 일한다"
  case $OUT in *ses_empty*) bad "메시지 없는 세션이 근거가 됐다: '$OUT'" ;; esac
  run_oc_at "$PREPO" --peers --repo o/r
  expect_rc 0; expect_out "ses_wd"$'\t'"기록 cwd $PWT"
  run_oc_agent ses_empty
  expect_rc 0
  [ "$(first_line)" = 'UNKNOWN ses_empty - -' ] || bad "첫 줄이 'UNKNOWN ses_empty - -' 가 아니다: '$OUT'"
  expect_out_has "    기록 없음: $OC_DB#ses_empty 에 메시지 행이 없다"
}
case_oc_unknown_types() { # 행은 있는데 아는 type 이 없는 세션은 그 세션만 판정 불가: 판정은 MAYBE 와 근거 줄, --peers 도 근거 줄, --agent 는 UNKNOWN. 옆 세션은 그대로
  oc_setup || return 0
  local why='세션 ses_odd 의 메시지에 아는 type 이 없다: frob'
  oc_session ses_odd - "$TMP/elsewhere"; oc_msg ses_odd frob "$OC_NOW" '{}'
  oc_session ses_wd - "$TMP/elsewhere"; oc_shell ses_wd "$OC_NOW" "$PWT" 'make'; oc_build
  run_oc_at "$PREPO" --repo o/r 5 6
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has "세션 ses_wd 이 worktree $PWT 에서 일한다"; expect_out_has '#6 MAYBE'
  expect_out_has "    세션 ses_odd 의 OpenCode 기록을 판정하지 못했다($why) -- 그 세션에 물어 확인"
  run_oc_at "$PREPO" --peers --repo o/r
  expect_rc 0; expect_out "ses_odd"$'\t'"기록 판정 불가($why)"$'\n'"ses_wd"$'\t'"기록 cwd $PWT"
  run_oc_agent ses_odd
  expect_rc 0; expect_out "UNKNOWN ses_odd - -"$'\n'"    OpenCode 기록을 읽지 못했다($why)"
}
case_oc_ps_unusable() { # ps -A -o etime=,comm= 가 실패하면(procps 없는 환경 등) 판정과 --peers 는 이유를 내고 exit 2(거짓 FREE 대신)
  oc_setup || return 0
  printf '#!/bin/sh\nif [ "$*" = "-A -o etime=,comm=" ]; then echo "ps: unrecognized option" >&2; exit 1; fi\nexec %s "$@"\n' "$(command -v ps)" > "$OCX/psbin/ps"
  oc_session ses_wd - "$TMP/elsewhere"; oc_shell ses_wd "$OC_NOW" "$PWT" 'make'; oc_build
  run_oc_at "$PREPO" --repo o/r 5
  expect_rc 2; expect_out_empty
  case $ERR in *'살아 있는 opencode 프로세스를 읽지 못했다'*) ;; *) bad "stderr 에 이유가 없다: '$ERR'" ;; esac
  run_oc_at "$PREPO" --peers --repo o/r
  expect_rc 2; expect_out_empty
}
case_oc_odd_rows() { # 이상한 행은 그 세션에서 끝난다: lone surrogate 는 바꿔 쓰고 읽으며, 깊은 중첩 JSON 은 그 세션만 판정 불가. 판정, --peers 는 exit 0, 옆 세션의 BUSY 는 그대로
  oc_setup || return 0
  local deep why='세션 ses_deep 의 메시지를 읽지 못했다: 메시지 JSON 의 중첩이 너무 깊다'
  deep=$(python3 -I -c 'print("[" * 200000 + "]" * 200000)')
  oc_session ses_deep - "$TMP/elsewhere"; oc_msg ses_deep assistant "$OC_NOW" "{\"content\":$deep}"
  oc_session ses_sur - "$TMP/repo"; oc_msg ses_sur user "$OC_NOW" '{"text":"work on #5 \ud83d now"}'
  oc_session ses_wd - "$TMP/elsewhere"; oc_shell ses_wd "$OC_NOW" "$PWT" 'make'; oc_build
  run_oc_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has "세션 ses_wd 이 worktree $PWT 에서 일한다"
  expect_out_has '세션 ses_sur 의 사람 지시에 #5 이 나온다'
  expect_out_has "    세션 ses_deep 의 OpenCode 기록을 판정하지 못했다($why) -- 그 세션에 물어 확인"
  case $OUT in *'ses_sur 의 OpenCode 기록을 판정하지 못했다'*) bad "surrogate 행 하나로 ses_sur 가 판정 불가가 됐다: '$OUT'" ;; esac
  run_oc_at "$PREPO" --peers --repo o/r
  expect_rc 0
  expect_out "ses_deep"$'\t'"기록 판정 불가($why)"$'\n'"ses_sur"$'\t'"세션 파일 cwd $TMP/repo"$'\n'"ses_wd"$'\t'"기록 cwd $PWT"
  run_oc_agent ses_deep
  expect_rc 0; expect_out "UNKNOWN ses_deep - -"$'\n'"    OpenCode 기록을 읽지 못했다($why)"
}
case_oc_ps_no_opencode() { # opencode 조상이 있는데 ps 가 exit 0 으로 끝나며 opencode 줄을 내지 않으면 세션을 말없이 버리지 않고 이유와 exit 2
  oc_setup || return 0
  printf '#!/bin/sh\nif [ "$*" = "-A -o etime=,comm=" ]; then echo "  10:00 node"; exit 0; fi\nexec %s "$@"\n' "$(command -v ps)" > "$OCX/psbin/ps"
  oc_session ses_wd - "$TMP/elsewhere"; oc_shell ses_wd "$OC_NOW" "$PWT" 'make'; oc_build
  run_oc_parent "$PREPO" "$FLIGHT" --repo o/r 5
  expect_rc 2; expect_out_empty
  case $ERR in *'살아 있는 opencode 프로세스를 읽지 못했다'*) ;; *) bad "stderr 에 이유가 없다: '$ERR'" ;; esac
  peers_teardown
}
case_oc_busy_maybe() { # 셸 workdir 이 그 worktree 면 BUSY, 셸 command 가 그 경로를 담으면 MAYBE
  oc_setup || return 0
  oc_session ses_wd - "$TMP/elsewhere"; oc_shell ses_wd "$OC_NOW" "$PWT" 'make'
  oc_build
  run_oc_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has "세션 ses_wd 이 worktree $PWT 에서 일한다"
  : > "$OCX/spec"; oc_session ses_cmd - "$TMP/elsewhere"; oc_shell ses_cmd "$OC_NOW" "$TMP/elsewhere" "ls $PWT/x"
  oc_build
  run_oc_at "$PREPO" --repo o/r 5
  expect_out_has '#5 MAYBE'; expect_out_has "세션 ses_cmd 이 worktree $PWT 로 명령을 돌렸다"
}
oc_ask_case() { # <세션 directory> <user 글> <기대 출력(일부)>
  oc_setup || return 0
  oc_session ses_q - "$1"; oc_user ses_q "$OC_NOW" "$2"; oc_build
  run_oc_at "$PREPO" --repo o/r 7
  expect_rc 0; expect_out_has '#7 MAYBE'; expect_out_has "$3"
}
case_oc_ask_same_repo() { oc_ask_case "$TMP/repo" 'work on #7 now' '세션 ses_q 의 사람 지시에 #7 이 나온다(이 저장소에서 일한 세션) -- 그 세션에 물어 확인'; }
case_oc_ask_other_repo_bare() { # 다른 저장소 세션의 맨 #7 은 짚지 않고, 같은 글을 친 이 저장소 세션만 MAYBE 로 짚는다
  oc_setup || return 0
  oc_session ses_q - "$TMP/other-repo"; oc_user ses_q "$OC_NOW" 'work on #7 now'
  oc_session ses_same - "$TMP/repo"; oc_user ses_same "$OC_NOW" 'work on #7 now'; oc_build
  run_oc_at "$PREPO" --repo o/r 7
  expect_rc 0; expect_out_has '#7 MAYBE'; expect_out_has '세션 ses_same 의 사람 지시에 #7 이 나온다'
  case $OUT in *'세션 ses_q '*) bad "다른 저장소 세션 ses_q 의 맨 #7 을 짚었다: '$OUT'" ;; esac
}
case_oc_ask_other_repo_qualified() { oc_ask_case "$TMP/other-repo" 'see o/r#7' '세션 ses_q 의 사람 지시에 o/r#7 참조가 나온다(다른 저장소의 세션) -- 그 세션에 물어 확인'; }

# --claim/--release: 가장 가까운 opencode 조상의 pid, procStart, sessionId(OPENCODE_SESSION_ID 또는 -), name -
case_oc_claim() { # OpenCode 판별에서 exit 0, Claude Code 경로가 그 claim 을 BUSY 로 읽고, OpenCode 경로는 같은 sessionId 면 자기 것으로 읽는다
  oc_setup || return 0; oc_build
  OC_SID=ses_me run_oc_parent "$PREPO" "$FLIGHT" --claim --repo o/r 5
  expect_rc 0; expect_out 'claimed #5'
  local st; st=$(sed 's/.*) //' "/proc/$OCPID/stat" 2>/dev/null | awk '{print $20}')
  [ "$(oc_claim_field pid) $(oc_claim_field procStart) $(oc_claim_field name) $(oc_claim_field sessionId)" = "$OCPID ${st:--} - ses_me" ] \
    || bad "claim 이 'pid procStart - ses_me' 가 아니다: $(cat "$PCFG/agent-dispatch/claims/o_r_5.json")"
  run_flight_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has 'claim: 세션 - 이 맡았다'
  OC_SID=ses_me; run_oc_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has 'claim: 이 세션'
  OC_SID=ses_other; run_oc_at "$PREPO" --repo o/r 5
  expect_out_has '#5 BUSY'; expect_out_has 'claim: 세션 - 이 맡았다'
  run_oc_parent "$PREPO" "$FLIGHT" --release --repo o/r 5
  expect_rc 0; expect_out 'released #5'
  [ ! -e "$PCFG/agent-dispatch/claims/o_r_5.json" ] || bad "--release 뒤에 claim 파일이 남았다"
  peers_teardown
}
case_oc_inherited_env_claude() { # Claude Code 경로가 OpenCode 셸의 OPENCODE_SESSION_ID 를 물려받아도 그 세션의 claim 은 BUSY 다
  oc_setup || return 0; oc_build
  OC_SID=ses_me run_oc_parent "$PREPO" "$FLIGHT" --claim --repo o/r 5
  expect_rc 0
  RC=0; OUT=$(cd "$PREPO" && OPENCODE_SESSION_ID=ses_me IN_FLIGHT_HARNESS=claude env PATH="$STUB_BIN:$PATH" CLAUDE_CONFIG_DIR="$PCFG" GIT_CEILING_DIRECTORIES="$TMP" timeout 20 bash "$FLIGHT" --repo o/r 5 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
  expect_rc 0; expect_out_has '#5 BUSY'
  peers_teardown
}
case_oc_claim_no_session_id() { # OPENCODE_SESSION_ID 가 없으면 sessionId 는 -
  oc_setup || return 0
  run_oc_parent "$PREPO" "$FLIGHT" --claim --repo o/r 5
  expect_rc 0; [ "$(oc_claim_field sessionId)" = - ] || bad "sessionId 가 - 가 아니다: $(cat "$PCFG/agent-dispatch/claims/o_r_5.json")"
  peers_teardown
}
case_oc_peers_claim_by_session() { # --peers 의 claim 은 OpenCode 세션끼리 sessionId 로 맞춘다(같은 서비스 pid 의 다른 세션에 붙이지 않는다)
  oc_setup || return 0; live_pid
  printf '{"pid":%s,"procStart":"-","name":"-","sessionId":"ses_p"}\n' "$LIVE" > "$PCFG/agent-dispatch/claims/o_r_5.json"
  oc_session ses_p - "$TMP/elsewhere"; oc_user ses_p "$OC_NOW" hi
  oc_session ses_q - "$PWT"; oc_user ses_q "$OC_NOW" hi
  oc_build
  run_oc_at "$PREPO" --peers --repo o/r
  expect_rc 0; expect_out "ses_p"$'\t'"claim #5"$'\n'"ses_q"$'\t'"세션 파일 cwd $PWT"
  peers_teardown
}
case_state_dir_env() { # AGENT_DISPATCH_STATE_DIR 를 주면 claim 을 그 아래 claims 에 두고, --claim/--release/판정/--peers 가 같다
  peers_setup; live_pid
  local sd=$TMP/state
  rm -rf "$sd"; fake_session $$ me sme "$PREPO"; fake_session "$LIVE" peer-c sc "$TMP/elsewhere"
  AGENT_DISPATCH_STATE_DIR=$sd run_flight_at "$PREPO" --claim --repo o/r 5
  expect_rc 0; expect_out 'claimed #5'
  [ -f "$sd/claims/o_r_5.json" ] && [ ! -e "$PCFG/agent-dispatch/claims/o_r_5.json" ] || bad "claim 이 $sd/claims 에 있지 않다"
  AGENT_DISPATCH_STATE_DIR=$sd run_flight_at "$PREPO" --repo o/r 5
  expect_out_has 'claim: 이 세션'
  printf '{"pid":%s,"procStart":"-","name":"peer-c","sessionId":"sc"}\n' "$LIVE" > "$sd/claims/o_r_6.json"
  AGENT_DISPATCH_STATE_DIR=$sd run_flight_at "$PREPO" --peers --repo o/r
  expect_out "peer-c"$'\t'"claim #6"
  AGENT_DISPATCH_STATE_DIR=$sd run_flight_at "$PREPO" --release --repo o/r 5
  expect_rc 0; [ ! -e "$sd/claims/o_r_5.json" ] || bad "--release 뒤에 claim 파일이 남았다"
  peers_teardown
}

case_claim_sessionid_not_string() { # claim 의 sessionId 가 문자열이 아니어도 Claude Code 경로는 전처럼 읽는다(판정 BUSY, --peers 의 claim)
  peers_setup; live_pid
  fake_session "$LIVE" peer-c sc "$TMP/elsewhere"
  printf '{"pid":%s,"procStart":"-","name":"peer-c","sessionId":{"x":1}}\n' "$LIVE" > "$PCFG/agent-dispatch/claims/o_r_5.json"
  run_flight_at "$PREPO" --repo o/r 5
  expect_rc 0; expect_out_has '#5 BUSY'; expect_out_has 'claim: 세션 peer-c 이 맡았다'
  run_peers
  expect_out "peer-c"$'\t'"claim #5"
  peers_teardown
}

# 읽지 못함: DB 없음, 쓰는 열 없음, python3 없음 -> --agent 는 UNKNOWN 과 이유, 판정과 --peers 는 exit 2(거짓 FREE 대신 판정 거부)
oc_unreadable_check() { # <이유 일부>
  run_oc_agent ses_sub
  expect_rc 0; [ "$(first_line)" = 'UNKNOWN ses_sub - -' ] || bad "첫 줄이 'UNKNOWN ses_sub - -' 가 아니다: '$OUT'"
  expect_out_has "    OpenCode 기록을 읽지 못했다($1"
  run_oc_at "$PREPO" --repo o/r 5
  expect_rc 2; expect_out_empty
  case $ERR in *"OpenCode 기록을 읽지 못했다($1"*) ;; *) bad "판정의 stderr 에 이유가 없다: '$ERR'" ;; esac
  run_oc_at "$PREPO" --peers --repo o/r
  expect_rc 2; expect_out_empty
}
case_oc_schema_column() { # 쓰는 열 하나(session_v2.time_idle)가 없으면 이유에 그 열과 migration
  oc_setup || return 0
  oc_session ses_sub ses_a "$PWT"; oc_user ses_sub "$OC_NOW" go; printf 'drop\tsession_v2\ttime_idle\n' >> "$OCX/spec"; oc_build
  oc_unreadable_check '쓰는 열이 없다: session_v2.time_idle (migration 20261201000000_fixture)'
}
case_oc_no_db() { # DB 가 없으면 이유에 그 경로
  oc_setup || return 0
  oc_unreadable_check "DB 가 없다: $OC_DB"
}
case_oc_no_python() { # python3 가 PATH 에 없으면 이유 python3 가 없다
  oc_setup || return 0
  oc_session ses_sub ses_a "$PWT"; oc_user ses_sub "$OC_NOW" go; oc_build
  local d n f; mkdir -p "$OCX/nopy"
  for d in ${PATH//:/ }; do for f in "$d"/*; do n=${f##*/}
    case $n in python*) continue ;; esac
    [ -f "$f" ] || continue; [ -x "$f" ] || continue
    [ -e "$OCX/nopy/$n" ] || ln -s "$f" "$OCX/nopy/$n" 2>/dev/null
  done; done
  local keep=$PATH; PATH=$OCX/nopy
  oc_unreadable_check 'python3 가 없다'
  PATH=$keep
}

# --where: 스킬 루트의 agent-dispatch symlink 대상이 설치본이다(Claude Code 의 installed_plugins.json 은 보지 않는다). PATH 에는 dirname, cmp 만
run_oc_where() { # <스크립트 디렉터리> [하네스]
  local d=$WH/ocmin; rm -rf "$d"; mkdir "$d"; ln -s "$(command -v dirname)" "$d/dirname"; ln -s "$(command -v cmp)" "$d/cmp"
  RC=0
  OUT=$(cd "$TMP/nogit" && PATH=$d HOME=$WH/home XDG_CONFIG_HOME=$WH/home/.config IN_FLIGHT_HARNESS=${2:-opencode} CLAUDE_CONFIG_DIR=$WH/cfg "$BASH" "$1/in-flight.sh" --where 2>"$TMP/se") || RC=$?
  ERR=$(cat "$TMP/se")
}
oc_where_link() { mkdir -p "$WH/home/$1"; ln -s "$2" "$WH/home/$1/agent-dispatch"; }   # <홈 아래 스킬 루트> <대상>
case_oc_where_plugin() { # ~/.agents/skills 의 symlink 가 이 스킬 디렉터리면 PLUGIN
  where_setup; oc_where_link .agents/skills "$WH/copy/skills/agent-dispatch"
  run_oc_where "$(WCOPY)"
  expect_rc 0; expect_err_empty
  expect_out "WHERE plugin $WH/copy/skills/agent-dispatch"$'\n'"INSTALLED opencode:$WH/home/.agents/skills - $WH/copy/skills/agent-dispatch"$'\n'"VERDICT PLUGIN"
}
case_oc_where_same() { # ~/.config/opencode/skills 의 symlink 대상이 내용이 같은 다른 디렉터리면 SAME
  where_setup; where_same_skill_md; oc_where_link .config/opencode/skills "$WINST/skills/agent-dispatch"
  run_oc_where "$(WCOPY)"
  expect_rc 0
  expect_out "WHERE copy $WH/copy/skills/agent-dispatch"$'\n'"INSTALLED opencode:$WH/home/.config/opencode/skills - $WINST/skills/agent-dispatch"$'\n'"VERDICT SAME"
}
case_oc_where_stale() { # ~/.claude/skills 의 symlink 대상과 내용이 다르면 STALE
  where_setup; oc_where_link .claude/skills "$WINST/skills/agent-dispatch"
  run_oc_where "$(WCOPY)"
  expect_rc 0
  expect_out "WHERE copy $WH/copy/skills/agent-dispatch"$'\n'"INSTALLED opencode:$WH/home/.claude/skills - $WINST/skills/agent-dispatch"$'\n'"VERDICT STALE"
}
case_oc_where_omp() { # OMP 도 ~/.agents/skills symlink 가 설치본이다
  where_setup; oc_where_link .agents/skills "$WH/copy/skills/agent-dispatch"
  run_oc_where "$(WCOPY)" omp
  expect_rc 0; expect_err_empty
  expect_out "WHERE plugin $WH/copy/skills/agent-dispatch"$'\n'"INSTALLED omp:$WH/home/.agents/skills - $WH/copy/skills/agent-dispatch"$'\n'"VERDICT PLUGIN"
}
case_oc_where_none() { # 스킬 루트에 symlink 가 없으면 NONE(Claude Code 의 플러그인 설치 기록이 있어도)
  where_setup; mkdir -p "$WH/home/.agents/skills/agent-dispatch"
  run_oc_where "$(WCOPY)"
  expect_rc 0; expect_out "WHERE copy $WH/copy/skills/agent-dispatch"$'\n'"VERDICT NONE"
}

case_where_skill_static() { # SKILL.md: CLAUDE_PLUGIN_ROOT 0건, 호출은 CLAUDE_SKILL_DIR, 0단계에 --where 와 쓰기 금지
  local sk=$DOCS/SKILL.md bad_calls n_calls step0
  [ -f "$sk" ] || { bad "SKILL.md 가 없다: $sk"; return; }
  ! grep -q 'CLAUDE_PLUGIN_ROOT' "$sk" || bad "SKILL.md 에 CLAUDE_PLUGIN_ROOT 가 남았다"
  bad_calls=$(grep -nE '(in-flight|wait-prs)\.sh' "$sk" | grep -E 'bash "' | grep -v 'bash "\${CLAUDE_SKILL_DIR}/scripts/' || true)
  [ -z "$bad_calls" ] || bad "스크립트 호출이 \${CLAUDE_SKILL_DIR}/scripts/ 로 시작하지 않는다: $bad_calls"
  n_calls=$(grep -c 'bash "${CLAUDE_SKILL_DIR}/scripts/' "$sk")
  [ "$n_calls" -ge 4 ] || bad "CLAUDE_SKILL_DIR 호출이 4곳 미만이다"
  step0=$(awk '/^## 0\./{f=1;next} /^## 1\./{f=0} f' "$sk")
  case $step0 in *'in-flight.sh" --where'*) ;; *) bad "0단계에 --where 호출이 없다" ;; esac
  case $step0 in *'쓰기를 하지 않는다'*) ;; *) bad "0단계에 쓰기 금지 문장이 없다" ;; esac
  case $step0 in *'AskUserQuestion'*) ;; *) bad "0단계에 AskUserQuestion 이 없다" ;; esac
}
case_dispatch_prose_static() { # 지시문, 규율 카드: 정책 문장, pstack 이름, 경로 없음, 카드 칸, 접두어 규칙, 조회 예시
  local dir=$DOCS plug=$SCRIPTS/../../.. sk ib dc f id card field lines hit
  sk=$dir/SKILL.md ib=$dir/references/implement-brief.md dc=$dir/references/disciplines.md
  local briefs=("$dir/references/grill-brief.md" "$ib" "$dir/references/review-brief.md")
  # (a) 구현 지시문의 정책: draft, ready 금지, 병합 금지, PR 댓글 금지, 불러온 스킬의 기본값보다 앞선다
  for f in '**draft**' 'do not mark the PR ready' 'do not merge' 'Never comment on' 'take precedence over the defaults of any skill you load'; do
    grep -qF -- "$f" "$ib" || bad "(a) implement-brief 에 '$f' 가 없다"
  done
  # (b) 지시문은 pstack 의 스킬, 에이전트, 작업자 문서를 부르지 않는다
  for f in "${briefs[@]}"; do
    hit=$(grep -nE 'pstack:|poteto-agent|poteto-mode|worker\.md' "$f" || true)
    [ -z "$hit" ] || bad "(b) $(basename "$f") 에 pstack 이름이 있다: $hit"
  done
  # (c) 규율 카드 여섯 장마다 언제, 규칙, 자리, 출처 칸이 있고 SKILL.md 가 카드 파일을 가리킨다
  if [ -f "$dc" ]; then
    for id in laziness foundational boundary root-cause sequence measure; do
      card=$(awk -v h="### $id" '$0 == h { f = 1; next } /^##/ { f = 0 } f' "$dc")
      [ -n "$card" ] || { bad "(c) disciplines.md 에 카드 $id 가 없다"; continue; }
      for field in 언제 규칙 자리 출처; do
        case $card in *"**$field**:"*) ;; *) bad "(c) 카드 $id 에 $field 칸이 없다" ;; esac
      done
    done
  else
    bad "(c) disciplines.md 가 없다: $dc"
  fi
  grep -qF 'references/disciplines.md' "$sk" || bad "(c) SKILL.md 가 references/disciplines.md 를 가리키지 않는다"
  # (d) 플러그인 접두어 규칙
  grep -qF 'mattpocock-skills:tdd' "$sk" || bad "(d) SKILL.md 에 플러그인 접두어 규칙(mattpocock-skills:tdd)이 없다"
  # (e) 버전에 묶인 pstack 설치 경로를 박지 않는다
  hit=$(grep -rnE 'cursor-plugins/pstack/[0-9]' "$plug" || true)
  [ -z "$hit" ] || bad "(e) pstack 버전 경로가 있다: $hit"
  # (f) 트래커 조회 예시는 본문을 낸다. --comments 단독은 TTY 가 아니면 본문을 빼고 댓글만 낸다
  for f in "${briefs[@]}"; do
    lines=$(grep -F 'gh issue view' "$f" || true)
    [ -n "$lines" ] || { bad "(f) $(basename "$f") 에 gh issue view 조회 예시가 없다"; continue; }
    case $lines in *--comments*) bad "(f) $(basename "$f") 의 조회 예시가 --comments 를 쓴다: $lines" ;; esac
    hit=$(printf '%s\n' "$lines" | grep -vE -- '--json ([a-z]+,)*body(,| )' || true)
    [ -z "$hit" ] || bad "(f) $(basename "$f") 의 조회 예시가 --json 으로 본문(body)을 받지 않는다: $hit"
  done
  # (g) 주석 규칙: 구현 지시문의 상시 줄(변명 금지, only 한정, 공개 계약 예외, 린트 억제, 범위 밖은 보고), 리뷰 지시문 축 6 의 줄, 표 정정
  local rb=$dir/references/review-brief.md ax6 cm exc
  exc=('external dependency' 'public contract' '`-h`' 'API doc comment' 'license header' 'issue link' 'lint suppression directive with the reason the rule does not apply there')
  cm=$(grep -F -- '- **Comments**:' "$ib" || true)
  [ -n "$cm" ] || bad "(g) implement-brief 에 Comments 줄이 없다"
  for f in 'excuse a workaround' 'may state only' 'leave the code as it is' 'list it in the report as out of scope' "cannot be done without working around that shape, stop and report instead" "${exc[@]}"; do
    case $cm in *"$f"*) ;; *) bad "(g) implement-brief 의 Comments 줄에 '$f' 가 없다" ;; esac
  done
  awk '/^## Report/ { f = 1; next } /^## / { f = 0 } f' "$ib" | grep -F 'Out-of-scope shapes to reshape' >/dev/null || bad "(g) implement-brief 의 Report 절에 'Out-of-scope shapes to reshape' 가 없다"
  ax6=$(grep -F '6. **Repo rules**' "$rb" || true)
  local ax5
  ax5=$(grep -F '5. **Regressions**' "$rb" || true)
  [ -n "$ax6" ] || bad "(g) review-brief 에 축 6 줄이 없다"
  for f in 'Flag comments' 'excuse a workaround' 'only allowed exceptions' 'name the symbol' 'report it as out of scope' "${exc[@]}"; do
    case $ax6 in *"$f"*) ;; *) bad "(g) review-brief 축 6 줄에 '$f' 가 없다" ;; esac
  done
  case $ax6 in *'implement-brief'*) bad "(g) review-brief 축 6 줄이 리뷰어가 받지 않는 implement-brief 를 가리킨다" ;; esac
  sec=$(awk '/^## 쓰지 않는 것/ { f = 1; next } /^##/ { f = 0 } f' "$dc")
  [ -n "$sec" ] || bad "(g) disciplines.md 에 '## 쓰지 않는 것' 절이 없거나 비었다"
  hit=$(printf '%s\n' "$sec" | grep -iE 'comment[-_ ]?sicko' || true)
  [ -z "$hit" ] || bad "(g) disciplines.md 의 쓰지 않는 것 표에 comment-sicko 가 있다: $hit"
  printf '%s\n' "$sec" | grep -F '`no-comments`' >/dev/null || bad "(g) disciplines.md 의 쓰지 않는 것 표에 no-comments 행이 없다"
  awk '/^## 이미 있는 것/ { f = 1; next } /^##/ { f = 0 } f' "$dc" | grep -E '^\| `comment-sicko`' >/dev/null || bad "(g) disciplines.md 의 이미 있는 것 표에 comment-sicko 행이 없다"
  # (h) 카드 보강: laziness 의 옛 API 삭제, foundational 의 수렴, measure 의 핵심 구절, 이미 있는 것 표의 행 셋
  local have
  have=$(awk '/^## 이미 있는 것/ { f = 1; next } /^##/ { f = 0 } f' "$dc")
  card=$(awk '$0 == "### laziness" { f = 1; next } /^##/ { f = 0 } f' "$dc")
  for f in '호환 껍데기' '옛 호출자가 남을 때' 'Out-of-scope shapes to reshape' '계약서가 허용할 때만' '공개 계약은 예외' '범위 밖 호출자가 남은 옛 API' 'principle-migrate-callers-then-delete-legacy-apis'; do
    case $card in *"$f"*) ;; *) bad "(h) laziness 카드에 '$f' 가 없다" ;; esac
  done
  card=$(awk '$0 == "### foundational" { f = 1; next } /^##/ { f = 0 } f' "$dc")
  for f in '같은 끝 상태' '중단 뒤 이어 하기' 'principle-make-operations-idempotent'; do
    case $card in *"$f"*) ;; *) bad "(h) foundational 카드에 '$f' 가 없다" ;; esac
  done
  card=$(awk '$0 == "### measure" { f = 1; next } /^##/ { f = 0 } f' "$dc")
  for f in '잡음 바닥' '원인(병목)' '수치에는 실행 횟수, 편차, 병목' '기본 5회는' '어림이면 1회' '로그 경로' '실 데이터로만 닫히는' '다시 돌려 확인한다' '불확실로 낸다' '수치로 대신하지 않는다' 'principle-explain-the-number' 'benchmark-checklist'; do
    case $card in *"$f"*) ;; *) bad "(h) measure 카드에 '$f' 가 없다" ;; esac
  done
  printf '%s\n' "$have" | grep -E '^\| `blast-radius`' | grep -F '축 5' >/dev/null || bad "(h) blast-radius 행이 축 5 를 가리키지 않는다"
  grep -qF '카드 여섯 장' "$sk" || bad "(h) SKILL.md 에 '카드 여섯 장' 이 없다"
  grep -qF '수치 검증' "$sk" || bad "(h) SKILL.md 에 '수치 검증' 이 없다"
  for f in '8단계' '착륙 기록'; do
    case $(awk '$0 == "### measure" { f = 1; next } /^##/ { f = 0 } f' "$dc") in *"$f"*) bad "(h) measure 카드에 '$f' 가 있다" ;; esac
  done
  case $(awk '$0 == "### foundational" { f = 1; next } /^##/ || /\*\*규칙\*\*/ { f = 0 } f' "$dc") in *'생애 단계'*) bad "(h) foundational 언제 칸에 '생애 단계' 가 있다" ;; esac
  printf '%s\n' "$have" | grep -E '^\| `principle-exhaust' | grep -F '약식' >/dev/null || bad "(h) exhaust 행에 '약식' 이 없다"
  printf '%s\n' "$have" | grep -E '^\| `principle-exhaust' | grep -F '프로토타입은 짓지 않는다' >/dev/null || bad "(h) exhaust 행에 '프로토타입은 짓지 않는다' 가 없다"
  for f in 'blast-radius' 'principle-exhaust-the-design-space' 'principle-test-behavior-not-implementation'; do
    printf '%s\n' "$have" | grep -E "^\| \`$f\`" >/dev/null || bad "(h) disciplines.md 의 이미 있는 것 표에 $f 행이 없다"
  done
  # (i) 실행 중에 낸 이슈: 즉시 진행 가능한 버그는 범위와 상관없이 진행 목록에 넣는다
  local ri
  ri=$(ref_sec "$dir/references/run-issues.md" '실행 중에 낸 이슈를 넣는다')
  # 1단계의 두 소절은 references/run-issues.md 로 옮겼다(#109): 1단계에는 가리킴만, 소절과 그 글은 본문에 다시 없다
  case $(awk '/^## 1\. / { f = 1; next } /^## / { f = 0 } f' "$sk" | joined) in
    *'어느 계약서에도 들지 않는 결함의 재현(명령과 출력)이 있으면 [`references/run-issues.md`](references/run-issues.md) 의 "실행 중에 낸 이슈를 넣는다" 대로 이슈를 낸다. 같은 손 절차를 두 번째 하려 하면 그 파일의 "저장소 도구를 공용화한다" 대로 한다.'*) ;;
    *) bad "(i) 1단계에 run-issues.md 가리킴 문장이 없다" ;; esac
  for f in '### 실행 중에 낸 이슈를 넣는다' '### 저장소 도구를 공용화한다' '즉시 진행 가능한 버그' '**손 절차**는' '낸 직후 차례로 한다.'; do
    grep -qF -- "$f" "$sk" && bad "(i) SKILL.md 에 run-issues.md 로 옮긴 글 '$f' 가 다시 있다"
  done
  ref_sec "$dir/references/run-issues.md" '저장소 도구를 공용화한다' | grep -F '**손 절차**는 스크립트를 만들었거나' >/dev/null || bad "(i) run-issues.md '저장소 도구를 공용화한다' 절에 손 절차 정의가 없다"
  awk 'NR > 1 && !/^#/ { exit } NR > 1' "$SCRIPTS/in-flight.sh" | grep -F -- '--peers 는 같은 저장소에서 일하는 다른 세션을 찾는다(`references/run-issues.md` 의 "저장소 도구를 공용화한다").' >/dev/null \
    || bad "(i) in-flight.sh 도움말의 --peers 줄이 run-issues.md 의 '저장소 도구를 공용화한다' 를 가리키지 않는다"
  for f in '범위 밖 버그' '범위 판정과 상관없이' '`bug` 라벨' '재현 있는 결함' '같은 저장소' '사람 몫이 아니고' 'in-flight.sh' '진행 목록 밖' 'FREE' '넷 다 참'; do
    case $ri in *"$f"*) ;; *) bad "(i) run-issues.md '실행 중에 낸 이슈를 넣는다' 절에 '$f' 가 없다" ;; esac
  done
  ref_sec "$dir/references/reporting.md" '마지막 보고' | grep -F '함께 처리한 범위 밖 버그' >/dev/null || bad "(i) reporting.md '마지막 보고' 절에 '함께 처리한 범위 밖 버그' 가 없다"
  grep -qF '처리한 착륙: #<PR>(#<이슈>[, 범위 밖 버그]' "$sk" || bad "(i) 상태 블록 착륙 줄에 '범위 밖 버그' 표식 꼴이 없다"
  grep -qF '범위 밖으로 낸 이슈(즉시 진행 불가 버그' "$sk" || bad "(i) 상태 블록에 좁아진 '범위 밖으로 낸 이슈' 문구가 없다"
  grep -qF 'PR #<d>[, 범위 밖 버그]' "$sk" || bad "(i) 상태 블록 진행 목록 줄 꼴에 '[, 범위 밖 버그]' 가 없다"
  grep -qF '#<w> 구현 대기[, #<K> 를 기다림][, 범위 밖 버그]' "$sk" || bad "(i) 상태 블록 구현 대기 줄 꼴에 '[, 범위 밖 버그]' 가 없다"
  local ts5 ts
  ts5=$(printf '%s\n' "$ri" | awk '/^5\. / { f = 1 } f')
  for f in '--claim' '7단계 7항'; do
    case $ts5 in *"$f"*) ;; *) bad "(i) 5항(5a-5e)에 '$f' 가 없다" ;; esac
  done
  grep -qF '`처리한 착륙` 에 `#<PR>(#<이슈>, 범위 밖 버그)` 로 옮긴다' "$sk" || bad "(i) 8단계 CLOSED 행에 표식 옮기기 구절이 없다"
  ts="$(dirname "$sk")/references/tool-sharing.md"
  [ -f "$ts" ] || bad "(i) tool-sharing.md 가 없다"
  joined < "$ts" | grep -F '도구 이슈는 위 소절 5항의 버그가 아니므로' >/dev/null || bad "(i) tool-sharing.md 에 근거 '도구 이슈는 위 소절 5항의 버그가 아니므로' 가 없다"
  grep -qF '"위 소절"은 `references/run-issues.md` 의 "실행 중에 낸 이슈를 넣는다"다.' "$ts" || bad "(i) tool-sharing.md 의 '위 소절' 이 run-issues.md 를 가리키지 않는다"
  grep -qF '범위 안이어야 하기 때문이다' "$ts" && bad "(i) tool-sharing.md 에 옛 근거 '범위 안이어야 하기 때문이다' 가 남아 있다"
  # (j) 수정이 새 결함을 들이면 한 칸 올리고 회귀 주의를 싣는다: 등급 절 계기와 판정, 1단계 5항, 7단계 걸림, 상태 블록, 8단계, 두 지시문
  local gr th line n
  gr=$(awk '/^- \*\*한 칸 올려 다시 보낸다\*\*/ { f = 1; print; next } /^- \*\*사람에게 넘긴다\*\*/ { f = 0 } f' "$sk")
  [ -n "$gr" ] || bad "(j) 등급 절에 '한 칸 올려 다시 보낸다' 항목이 없다"
  # 회귀 계기 상세는 references/regression.md 로 옮겼다(#109): 본문 항목에는 가리킴만, 상세는 그 파일의 절에
  case $(printf '%s\n' "$gr" | joined) in *'- Fix 결과에 그 Fix 를 보내던 때의 PR HEAD 에 없던 `blocker`/`major` 가 나오거나, 이 실행에서 넣은 결함 수정이 새 결함을 들였다고 밝혀지면 [`references/regression.md`](references/regression.md) 대로 한다.'*) ;;
    *) bad "(j) 등급 절 '한 칸 올려 다시 보낸다' 항목에 regression.md 가리킴이 없다" ;; esac
  for f in '계기 "수정이 새 결함을 들였다"' '이슈 안: ' '이슈 사이: ' '올림은 이슈당 한 번이다' '`Regression warning`' '판정은 짐작이 아니라 재현이다'; do
    case $(tr '\n' ' ' < "$sk" | tr -s ' ') in *"$f"*) bad "(j) SKILL.md 에 regression.md 로 옮긴 글 '$f' 가 다시 있다" ;; esac
  done
  gr=$(ref_sec "$dir/references/regression.md" '회귀 계기')
  for f in '수정이 새 결함을 들였다' '이슈 안: ' '이슈 사이: ' '거짓 시험, 범위 밖 변경, 규칙 위반은 계기가 아니다' '견주어 높은 쪽' '`blocker`/`major`' '`SendMessage` 가 아니라 한 칸 올려' '원인 PR 의 구현 등급보다 한 칸 위' '수정 전 사본에서 재현이 없고' '수정 사본에서 있다' '판정을 못 하면 계기로 치지 않는다' '`Regression warning`' '`올림` 으로 센다' '올림은 이슈당 한 번이다' '더 올리지 않고' '리뷰 등급은 그대로다' '그 Fix 를 보내던 때의 PR HEAD' '동작이 깨졌다고 재현되는' '결함을 고친 Fix 라운드가 든 PR' '`Failed premise` 대신' '원인 PR 등급이 가장 높으면' '모르면 계약서 기준 등급' '진행 목록에 `올림 1` 로 적고' '`올림 0` 이다' '원인 이슈와 PR 을 적는다' '같은 내용을 메시지에 넣는다'; do
    case $gr in *"$f"*) ;; *) bad "(j) regression.md '회귀 계기' 절에 '$f' 가 없다" ;; esac
  done
  case $ts5 in *'이슈 사이 계기대로 매긴다'*) ;; *) bad "(j) 1단계 5항에 등급 문구 '이슈 사이 계기대로 매긴다' 가 없다" ;; esac
  ref_sec "$dir/references/landing.md" '착륙 기록' | grep -F '계기가 있었으면 계기(이슈 안 / 이슈 사이)와 올린 등급' >/dev/null || bad "(j) landing.md '착륙 기록' 절에 계기 구절이 없다"
  grep -qF '처리한 착륙: #<PR>(#<이슈>[, 범위 밖 버그][, 유발 #<n>])' "$sk" || bad "(j) 상태 블록 처리한 착륙 꼴에 '[, 유발 #<n>]' 가 없다"
  grep -F 'LANDED #P <sha> ISSUE #N CLOSED' "$sk" | grep -F '`유발 #<n>` 도 함께 옮긴다' >/dev/null || bad "(j) 8단계 CLOSED 행에 유발 옮기기 구절이 없다"
  case $ts5 in *'`유발 #N(PR #P)`'*) ;; *) bad "(j) 1단계 5항에 '유발 #N(PR #P)' 표식이 없다" ;; esac
  case $(awk '/^6\. \*\*리뷰 결과를 판정한다\*\*/ { f = 1; print; next } /^7\. / { f = 0 } f' "$sk") in *'이 PR 의 Fix 가 들인 회귀'*'(판정은 `references/regression.md`)'*) ;; *) bad "(j) 7단계 6항에 '이 PR 의 Fix 가 들인 회귀' 구절이 없다" ;; esac
  th=$(awk '/^\*\*걸림\*\*/ { f = 1 } f && /^$/ { exit } f' "$sk")
  case $th in *'Fix 결과가 새 결함을 들였다고 판정되면 다음 Fix 는 `references/regression.md` 대로 보낸다.'*) ;; *) bad "(j) 7단계 걸림 문단에 새 결함 뒤의 Fix 를 regression.md 로 보내는 문장이 없다" ;; esac
  for f in '#<z> 수정, ' '#<w> 구현 대기'; do
    line=$(grep -F -- "$f" "$sk" | tail -n 1)
    case $line in *'[, 유발 #<n>(PR #<p>)]'*) ;; *) bad "(j) 상태 블록 '$f' 줄에 '[, 유발 #<n>(PR #<p>)]' 가 없다" ;; esac
  done
  n=$(grep -cF 'Regression warning' "$ib" || true)
  [ "$n" -ge 2 ] || bad "(j) implement-brief 에 Regression warning 칸이 둘(이어 하기 줄, 결함 절차) 아니다: $n"
  for line in "$(grep -F '**Continue existing work.**' "$ib")" "$(grep -F '**Regression warning**' "$ib")"; do
    for f in 'Regression warning' 'Repro:' 'Missed because:' 'red before the fix' 'original fix'; do
      case $line in *"$f"*) ;; *) bad "(j) implement-brief 의 Regression warning 칸에 '$f' 가 없다" ;; esac
    done
  done
  for f in '<이슈 사이 계기면 남긴다:' 'original fix' 'regression test' 'undo'; do
    case $ax5 in *"$f"*) ;; *) bad "(j) review-brief 축 5 줄에 '$f' 가 없다" ;; esac
  done
  # (k) 기계 등급은 없다. 가벼움 구현은 haiku/max 다
  grep -qE '^\| 기계 \|' "$sk" && bad "(k) 등급 표에 기계 행이 남아 있다"
  grep -qF '기계 등급' "$sk" && bad "(k) SKILL.md 에 '기계 등급' 이 남아 있다"
  grep -E '^\| 가벼움 \|' "$sk" | grep -E '\| `haiku`/`max` \|$' >/dev/null || bad "(k) 등급 표 가벼움 행의 구현 열이 haiku/max 가 아니다"
  grep -qF '**가벼움 구현은 `haiku`/`max` 다.**' "$sk" || bad "(k) 등급 절에 가벼움 구현 항목이 없다"
}

# 병합 방식은 0단계가 정하는 한 값이고, 2-8단계와 두 지시문은 그 값을 읽기만 한다. 줄바꿈을 한 칸으로 이어 구절을 찾는다.
joined() { sed 's/^ *//' | tr '\n' ' '; }
item_in() { # <파일> <절 머리 ERE> <항목 첫 줄 ERE> -- 그 절 안의 그 불릿 항목(다음 불릿이나 절 머리 앞까지)
  awk -v s="$2" -v i="$3" '/^## / { in_s = ($0 ~ s); f = 0 } in_s && !f && $0 ~ i { f = 1; print; next } f && /^- \*\*/ { f = 0 } f' "$1"
}
case_merge_method_static() { # 병합 방식: 0단계 우선순위, 상태 블록, 7단계 --closes-body, 재리뷰와 예외 (iii), 8단계 --method, BLOCKED 행, 두 지시문, 용어
  local dir=$DOCS sk ib rb wt dc lr f sec all
  sk=$dir/SKILL.md ib=$dir/references/implement-brief.md rb=$dir/references/review-brief.md
  wt=$dir/references/watching.md dc=$dir/references/disciplines.md lr=$dir/references/landing-results.md
  local land_item=(
    '- **착륙**: 규칙이 정한 착륙 명령이 하나로 묶여 있으면 그것(`land.sh --via '\''<명령>'\''`), 검사와 병합 전 단계로 나뉘어 있으면'
    '  저장소 명령(`--check '\''<검사 명령>'\''`, `--pre-merge '\''<병합 전 명령>'\''`, push 에만 줄 env 가 있으면 `--push-env K=V`)으로 준다.'
    '  저장소 명령이 있으면 `land.sh` 가 base 를 얹은 착륙 tip 을 만들고(아래 **병합** 이 커밋 보존이면 base 위로 rebase 하고,'
    '  squash 면 base 를 merge 로 합친다) base 가 움직이면 다시 한다. 둘 다 없으면 gh 병합(아래 **병합**'
    '  방식. `Base branch was modified` 로 지면 `LAND_ROUNDS` 번까지 같은 HEAD 로 다시 한다). 착륙 명령이 PR 본문을 고쳐 쓰는지, draft 를 거부하는지, 커밋 메시지에서 `Closes` 를 모으는지 읽어 둔다.'
  )
  local merge_item=(
    '- **병합**: `rebase`, `squash`, `merge` 가운데 하나. 출처 우선순위는 실행 인자 > 저장소 규칙(`CLAUDE.md`/`AGENTS.md`) >'
    '  사용자 상시 선호(전역 `CLAUDE.md`, 메모리) > GitHub 설정(허용된 것 가운데 rebase > squash > merge)이다. 설정은'
    '  `gh repo view <o>/<r> --json rebaseMergeAllowed,squashMergeAllowed,mergeCommitAllowed` 로 읽는다. 정한 방식을 설정이'
    '  허용하지 않으면 쓰기 전에 `AskUserQuestion` 으로 묻는다(조용히 바꾸지 않는다). `--via` 면 방식은 규칙이 정하고, 없으면'
    '  rebase 로 본다. 방식은 둘로 가른다. **커밋 보존**(rebase, merge)은 커밋을 정리해 다시 쓰고 rebase 로 따라잡는다(지금까지의'
    '  동작). **합침**(squash)은 커밋을 위에 쌓고, base 와 충돌하거나 보호 규칙이 최신을 요구하거나 `land.sh` 가 패치가 달라졌다고'
    '  알릴 때만 `git merge origin/<base>` 로 따라잡고 force-push 하지 않는다. 이 값 하나를 구현 지시문(6단계), 리뷰 지시문과'
    '  재리뷰(7단계), `pr-check.sh --closes-body` (7단계 1항), `land.sh --method`(8단계)가 읽는다.'
  )
  local keep_bullet=(
    '  - 커밋 보존: `git log -p -U0 --reverse <mb>..<리뷰한 SHA> | git patch-id --stable` 과'
    '    `git log -p -U0 --reverse <mb'\''>..HEAD | git patch-id --stable` 의 patch-id 열 목록(순서, 개수 포함)이 같다(`<mb>` 는'
    '    `git merge-base <리뷰한 SHA> origin/<base>`, `<mb'\''>` 는 `git merge-base HEAD origin/<base>`). 범위에 merge 커밋이 있거나'
    '    한쪽이 비면 예외가 아니다. `land.sh` 의 커밋 패치 판정과 같은 명령이다.'
  )
  local squash_bullet=(
    '  - 합침(squash): PR 고유 diff 의 patch-id 가 같다:'
    '    `git diff -U0 $(git merge-base <리뷰한 SHA> origin/<base>) <리뷰한 SHA> | git patch-id --stable` 과'
    '    `git diff -U0 $(git merge-base HEAD origin/<base>) HEAD | git patch-id --stable` 의 patch-id 열이 같다. 따라잡기 merge 커밋이'
    '    범위에 있어도 된다. 한쪽이 비면 예외가 아니다. `land.sh` 의 고유 diff 판정과 같은 명령이다.'
  )
  local patch_row='| `BLOCKED ... base 를 얹은 뒤 패치가 달라졌다` | 따라잡기 요청(단계 `따라잡기`). 0단계 `병합` 이 squash 면 요청에 이 판정 줄을 적는다(구현자는 그때 `git merge origin/<base>` 로 따라잡는다). 돌아오면 7단계(재리뷰가 기본) |'
  local squash_header=(
    '#   squash: rebase 하지 않고 git merge --no-ff <base> 로 base 를 합친 tip(rebase 처럼 commit-msg, pre-merge-commit 훅과'
    '#   서명 검사를 거치지 않는다). 고유 diff 판정: <rev> 마다'
    '#   git diff -U0 $(git merge-base <rev> <base>) <rev> | git patch-id --stable 의 patch-id 가 검수한 SHA 와 그 tip 에서 같아야 한다'
    '#   (tip 쪽이 비어도 바뀐 것이다. 범위의 merge 커밋은 괜찮다).'
  )
  local tool_row='| `land.sh` | 기록을 이슈에 남기고, ready, 대상 변경, 병합(저장소 착륙 명령 또는 gh), 스택 앞 층 닫기, 뒷정리. 저장소 명령(검사, 병합 전)이 있으면 착륙 tip(커밋 보존은 rebase 와 커밋 패치 판정, squash 는 base 를 merge 로 합치고 고유 diff 판정), 검사, 병합 전 커밋, base 이동 시 재시도 | 8 |'
  local needs_human_row='| `NEEDS_HUMAN #P ...` | 보호 규칙이 사람의 승인을 요구한다. 단계 `사람 병합 대기`, 9단계로 지켜본다. 저장소 명령으로 넣어 push 했으면(stderr 에 `land: 올린 tip` 줄이 있으면) PR HEAD 는 검수한 SHA 가 아니라 그 tip(사람이 넣을 착륙 tip 과 병합 전 커밋)으로 남는다. 그때는 옛 `--sha` 로 `land.sh` 를 다시 부르지 않는다(`검수한 SHA 와 다르다` 로 멈추고, 그 행의 손 복원이 사람이 넣을 판을 지운다). 그 줄이 없으면(base 가 이미 조상이고 병합 전 커밋이 없었으면) 올린 것이 없어 PR HEAD 는 검수한 SHA 그대로다. 사람이 넣으면 `land.sh --cleanup --repo <o>/<r> --pr <P> --issue <N>` 으로 뒷정리한다 |'
  local merge_fail_row='| `BLOCKED ... base 를 합치지 못했다: <오류>` | 고리 모드(커밋 보존, squash 모두)에서 충돌 파일 없이 base 를 얹는 rebase 나 merge 가 졌다(PR 탓이 아니다). 오류 줄과 stderr 를 읽고 저장소 설정, 훅, 디스크처럼 환경 탓이면 고쳐 같은 명령으로 다시 부르고, 네가 풀 수 없으면 사람에게 넘긴다 |'
  local merge_fail_head='#     | base 를 합치지 못했다: <git 오류 한 줄> (rebase 나 squash 의 merge 가 충돌 파일 없이 졌다. 출력은 stderr)'
  local land_head_line='# LAND_BASE_SHA(round 의 base) LAND_SHA(검수한 SHA, 40자) LAND_HEAD(착륙 tip).'
  # (a) 0단계 착륙, 병합 항목 전체: 고리 모드의 착륙 tip 두 갈래, 출처 우선순위, 허용하지 않으면 묻기, --via, 두 갈래와 합침의 따라잡기 조건
  # 착륙, 병합 값과 land.sh 인자는 references/landing.md 로 옮겼다(#109): 0단계, 8단계 2항에는 가리킴만
  local lg=$dir/references/landing.md
  exact_block '(a) landing.md 착륙 항목' "$(item_in "$lg" '^## 착륙, 병합 값' '^- [*][*]착륙[*][*]:')" "${land_item[@]}"
  exact_block '(a) landing.md 병합 항목' "$(item_in "$lg" '^## 착륙, 병합 값' '^- [*][*]병합[*][*]:')" "${merge_item[@]}"
  [ "$(item_in "$sk" '^## 0[.] ' '^- [*][*]착륙[*][*], ')" = '- **착륙**, **병합**: [`references/landing.md`](references/landing.md) 의 "착륙, 병합 값" 대로 정한다.' ] || bad "(a) 0단계에 착륙, 병합 값의 landing.md 가리킴이 없다"
  for f in '출처 우선순위는 실행 인자' '규칙이 정한 착륙 명령이 하나로 묶여 있으면' '`--method` 는 언제나' '`--keep` 은 계약서에' '시험마다 증거 종류'; do
    grep -qF -- "$f" "$sk" && bad "(a) SKILL.md 에 landing.md 로 옮긴 글 '$f' 가 다시 있다"
  done
  # (b) 상태 블록: 병합 칸이 따로 있고 착륙 칸은 실행 경로만 적는다
  grep -qF ', 병합 <rebase|squash|merge>, ' "$sk" || bad "(b) 상태 블록에 '병합 <rebase|squash|merge>' 칸이 없다"
  grep -F '착륙 <--via' "$sk" | grep -F 'gh <방식>' >/dev/null && bad "(b) 상태 블록 착륙 칸에 방식(gh <방식>)이 남아 있다"
  # (c) 7단계 1항: --closes-body 와 주는 조건
  sec=$(awk '/^1\. \*\*모양\*\*/ { f = 1 } /^2\. \*\*리뷰어를 띄운다\*\*/ { f = 0 } f' "$sk" | joined)
  # 1항 옵션 설명은 references/inspection.md 의 '1항 옵션' 절로 옮겼다(#109): 1항에는 가리킴만
  for f in '--closes <N> [--closes-body]' '옵션은 [`references/inspection.md`](references/inspection.md) 의 "1항 옵션" 대로 준다.'; do
    case $sec in *"$f"*) ;; *) bad "(c) 7단계 1항에 '$f' 가 없다" ;; esac
  done
  case $sec in *'`SHAPE FAIL` 이면'*|*'`--closes-body` 는 0단계'*) bad "(c) 7단계 1항에 inspection.md 로 옮긴 옵션 설명이 다시 있다" ;; esac
  for f in '`--closes-body` 는 0단계 `병합` 이 squash 이고 `착륙` 이 `--via` 가 아닐 때 준다' '`SHAPE FAIL` 이면 리뷰어를 띄우지 않고' '`gh pr ready --undo` 로 되돌리고 돈다'; do
    case $(ref_sec "$dir/references/inspection.md" '1항 옵션' | joined) in *"$f"*) ;; *) bad "(c) inspection.md '1항 옵션' 절에 '$f' 가 없다" ;; esac
  done
  # (d) 재리뷰 대상과 예외 (iii): 커밋 보존은 커밋 단위 목록, 합침은 PR 고유 diff 의 patch-id
  all=$(awk '/^\*\*걸림\*\*/ { f = 1 } f && /^$/ { exit } f' "$sk" | joined)
  for f in 'Fix 나 따라잡기 뒤에는 **기본이 재리뷰다**' \
    'Fix 나 따라잡기가 돌아오면 [`references/inspection.md`](references/inspection.md) 의 "닫힌 예외와 재리뷰" 대로 재리뷰를 띄우거나 기계 재검사로 끝낸다.'; do
    case $all in *"$f"*) ;; *) bad "(d) 7단계 걸림 문단에 '${f:0:40}...' 이 없다" ;; esac
  done
  for f in '(iii) 구현자가' 'patch-id' '재리뷰는 1항 `SHAPE OK` 직후'; do
    grep -qF -- "$f" "$sk" && bad "(d) SKILL.md 에 inspection.md 로 옮긴 글 '$f' 가 다시 있다"
  done
  # 닫힌 예외와 재리뷰 상세(references/inspection.md 의 그 절, #109)
  sec=$(ref_sec "$dir/references/inspection.md" '닫힌 예외와 재리뷰')
  all=$(printf '%s\n' "$sec" | joined)
  for f in '구현자가 충돌 없이, 또는 기계적으로 풀었다고 보고한 따라잡기로' \
    '`git diff -U0 $(git merge-base <리뷰한 SHA> origin/<base>) <리뷰한 SHA> | git patch-id --stable` 과 `git diff -U0 $(git merge-base HEAD origin/<base>) HEAD | git patch-id --stable`' \
    '합침(squash)이면 `git diff <리뷰한 SHA>..HEAD` 가 아니라' '다음 닫힌 예외에 들 때만 기계 재검사'; do
    case $all in *"$f"*) ;; *) bad "(d) inspection.md '닫힌 예외와 재리뷰' 절에 '$f' 가 없다" ;; esac
  done
  # 두 갈래 불릿 전체: 각 갈래가 land.sh 의 어느 판정(커밋 패치 판정, 고유 diff 판정)과 같은 명령인지
  exact_block '(d) 예외 (iii) 커밋 보존 갈래' "$(printf '%s\n' "$sec" | awk '/^  - 커밋 보존:/ { f = 1 } /^  - 합침\(squash\):/ { f = 0 } f')" "${keep_bullet[@]}"
  exact_block '(d) 예외 (iii) 합침 갈래' "$(printf '%s\n' "$sec" | awk '/^  - 합침\(squash\):/ { f = 1 } /^$/ { f = 0 } f')" "${squash_bullet[@]}"
  # (e) 8단계 호출 틀은 --method 를 늘 넘기고(--via 와 둘 중 하나), 새 BLOCKED 행이 있다
  sec=$(awk '/^2\. 넣는다/ { f = 1 } f && /^3\. / { exit } f' "$sk" | joined)
  for f in '--evidence <기록 파일> (--method <0단계 병합> | --via '\''<착륙 명령>'\'')' '인자는 [`references/landing.md`](references/landing.md) 의 "land.sh 인자" 대로 채운다.'; do
    case $sec in *"$f"*) ;; *) bad "(e) 8단계 2항에 '$f' 가 없다" ;; esac
  done
  case $(ref_sec "$lg" 'land.sh 인자' | joined) in *'`--method` 는 언제나 0단계 `병합` 값을 준다'*) ;; *) bad "(e) landing.md 'land.sh 인자' 절에 --method 규칙이 없다" ;; esac
  case $(ref_sec "$lg" 'land.sh 인자' | joined) in *'권한 설정이 이 명령을 막으면 사람에게 허용 규칙(예: `Bash(bash *agent-dispatch/scripts/land.sh*)`)을 더해 달라고 하고 기다린다.'*) ;;
    *) bad "(e) landing.md 'land.sh 인자' 절에 권한 문장이 없다" ;; esac
  sec=$(awk '/^## 8\./ { f = 1 } f && /^3\. / { g = 1 } g && /^$/ { exit } g' "$sk" | joined)
  case $sec in *'권한 설정이 `land.sh` 를 막으면 `references/landing.md` 의 "land.sh 인자" 대로 한다.'*) ;; *) bad "(e) 8단계 3항에 권한 거부의 landing.md 가리킴이 없다" ;; esac
  f=$(grep -E '^\| `BLOCKED \.\.\. 저장소가 <방식> 병합을 허용하지 않는다` \|' "$lr" || true)
  [ -n "$f" ] || bad "(e) 착륙 결과 표에 '저장소가 <방식> 병합을 허용하지 않는다' 행이 없다"
  case $f in *'0단계 `병합`'*'사람에게 묻'*) ;; *) bad "(e) 새 BLOCKED 행의 처리에 0단계 병합 방식 고치기나 사람에게 묻기가 없다: $f" ;; esac
  # 패치가 달라졌다 행은 착륙 결과 표에 하나이고 통째로 같다. 옛 문구와 squash 고리 모드를 사람에게 넘기던 문장은 어디에도 없다
  f=$(grep -F '| `BLOCKED ... base 를 얹은 뒤 패치가 달라졌다` |' "$lr" || true)
  [ "$f" = "$patch_row" ] || bad "(e) 착륙 결과 표의 '패치가 달라졌다' 행이 기대한 글 하나가 아니다: $f"
  all=$(cat "$sk" "$dir"/references/*.md "$SCRIPTS/land.sh")
  for f in 'rebase 가 패치를 바꿨다' '고리 모드의 squash 지원은 후속 이슈' 'rebase 된 tip'; do
    case $all in *"$f"*) bad "(e) '$f' 가 남아 있다" ;; esac
  done
  # 착륙 tip 두 갈래: 도구 표 land.sh 행, NEEDS_HUMAN 행, squash 의 합치지 못했다 행은 통째로, land.sh 헤더의 squash 갈래와 LAND_HEAD 줄도 통째로
  f=$(grep -F '| `land.sh` |' "$sk" || true); [ "$f" = "$tool_row" ] || bad "(e) 도구 표의 land.sh 행이 기대한 글 하나가 아니다: $f"
  f=$(grep -F '| `NEEDS_HUMAN #P ...` |' "$lr" || true)
  [ "$f" = "$needs_human_row" ] || bad "(e) 착륙 결과 표의 NEEDS_HUMAN 행이 기대한 글 하나가 아니다: $f"
  f=$(grep -F '| `BLOCKED ... base 를 합치지 못했다: <오류>` |' "$lr" || true)
  [ "$f" = "$merge_fail_row" ] || bad "(e) 착륙 결과 표의 '합치지 못했다' 행이 기대한 글 하나가 아니다: $f"
  exact_block '(e) land.sh 헤더 squash 갈래' "$(awk '/^#   squash: / { f = 1 } /^# 그다음 검사 명령/ { f = 0 } f' "$SCRIPTS/land.sh")" "${squash_header[@]}"
  [ "$(grep -cxF -- "$merge_fail_head" "$SCRIPTS/land.sh")" = 1 ] || bad "(e) land.sh 헤더 BLOCKED 목록에 합치지 못했다 줄이 하나가 아니다"
  grep -qxF -- "$land_head_line" "$SCRIPTS/land.sh" || bad "(e) land.sh 헤더에 LAND_HEAD 를 착륙 tip 으로 적은 줄이 없다"
  # (f) 구현 지시문: 갈래 두 벌(Then 2, Follow-up), 합침 갈래의 문장, 커밋 보존 갈래는 그대로
  [ "$(grep -cF '<커밋 보존(rebase, merge)이면>' "$ib")" = 2 ] || bad "(f) implement-brief 의 커밋 보존 갈래가 두 곳(Then, Follow-up)이 아니다"
  [ "$(grep -cF '<합침(squash)이면>' "$ib")" = 2 ] || bad "(f) implement-brief 의 합침 갈래가 두 곳(Then, Follow-up)이 아니다"
  all=$(joined < "$ib")
  for f in 'Put **`Closes #<N>` in the last commit message** of the last PR' 'Put **`Closes #<N>` in the PR body** of the last PR' \
    'no `--fixup`' 'The PR title follows the repo'\''s commit convention' 'it becomes the commit title on `<base>`' \
    'Merge `origin/<base>` only when it conflicts with your branch, the request says branch protection requires the branch to be up to date, or the request says `land.sh` reported `base 를 얹은 뒤 패치가 달라졌다`; otherwise do not catch up.' \
    'never force-push' 'rebase onto `origin/<base>` (never merge)' '`git push --force-with-lease`' '--autosquash' '**따라잡기**'; do
    case $all in *"$f"*) ;; *) bad "(f) implement-brief 에 '$f' 가 없다" ;; esac
  done
  # (g) 리뷰 지시문의 재리뷰 줄: 합침이면 PR 고유 diff 둘의 비교
  all=$(joined < "$rb")
  for f in '<합침(squash)이면:' 'git diff $(git merge-base <마지막으로 리뷰한 SHA> origin/<base>) <마지막으로 리뷰한 SHA>' 'git diff $(git merge-base HEAD origin/<base>) HEAD' '<커밋 보존(rebase, merge)이면:'; do
    case $all in *"$f"*) ;; *) bad "(g) review-brief 재리뷰 줄에 '$f' 가 없다" ;; esac
  done
  # (h) 용어: 요청 이름과 진행 목록 단계는 따라잡기다
  for f in "$sk" "$ib" "$wt"; do
    all=$(joined < "$f")
    for sec in 'Rebase 요청' '단계 `rebase`' 'Fix/Rebase' 'Fix, Rebase' 'Fix 나 Rebase' '**Rebase**' 'Rebase 를 보낸다' '/ Rebase /' '겹치는 PR 의 rebase' '`수정`, `rebase`'; do
      case $all in *"$sec"*) bad "(h) $(basename "$f") 에 '$sec' 가 남아 있다" ;; esac
    done
  done
  grep -qF '`수정`, `따라잡기`, `다음 PR 대기`' "$sk" || bad "(h) 진행 목록 단계에 '따라잡기' 가 없다"
  grep -qF 'squash 병합을 전제해' "$dc" && bad "(h) disciplines.md 에 'squash 병합을 전제해' 가 남아 있다"
  grep -qF '직접 병합해 `land.sh` 와 부딪힌다' "$dc" || bad "(h) disciplines.md 에 '직접 병합해 \`land.sh\` 와 부딪힌다' 가 없다"
}

# 리뷰 라운드, 되돌림에 숫자 상한이 없고 오케스트레이터가 다음 처리를 판단한다(#87). 구절은 절마다 가둬 찾는다.
case_judgment_static() { # 상한 문구 부재, 판단 문단의 규칙 문장, 등급 절 계기와 올림, 깨끗하다 예외, 착륙 기록
  local dir=$DOCS sk f sec all
  sk=$dir/SKILL.md
  # (a) 어디에도 숫자 상한이 없다
  all=$(cat "$sk" "$dir"/references/*.md | joined)
  for f in '되돌림 <n>/2' '리뷰 라운드 <n>/2' '두 라운드' '두 번까지다' '두 번 되돌려도' '보통 상한을' '상한을 넘으면' '되돌림과 리뷰 라운드를 0' '리뷰 라운드는 0 으로'; do
    case $all in *"$f"*) bad "(a) '$f' 가 남아 있다" ;; esac
  done
  for f in '세 (번|라운드)' '(리뷰|되돌림|라운드)[^.]{0,30}번까지' '라운드[^.]{0,20}까지' '<n>/[0-9]' '0 으로'; do
    printf '%s\n' "$all" | grep -E -- "$f" >/dev/null && bad "(a) 상한 꼴 '$f' 가 되살아났다"
  done
  # (b) 7단계 판단 문단: 규칙 문장을 통째로 찾는다
  # 판단 문단은 references/inspection.md 의 '판단' 절로 옮겼다(#109): 7단계에는 가리킴만
  grep -qxF '리뷰를 거듭해도 같은 지적이 남거나 새 지적이 이어지면 [`references/inspection.md`](references/inspection.md) 의 "판단" 대로 다음 처리를 고른다.' "$sk" || bad "(b) 7단계에 판단 절 가리킴이 없다"
  for f in '숫자 상한은 두지 않는다.' '고른 처리로 풀리지 않은 지적에는' '**기계 확인**:'; do
    grep -qF -- "$f" "$sk" && bad "(b) SKILL.md 에 inspection.md 로 옮긴 판단 글 '$f' 가 다시 있다"
  done
  sec=$(ref_sec "$dir/references/inspection.md" '판단' | joined)
  [ -n "$sec" ] || bad "(b) inspection.md 에 판단 절이 없다"
  for f in '리뷰를 거듭해도 같은 지적이 남거나 새 지적이 이어지면, 남은 지적의 크기와 성격을 보고 다음 중 하나를 네가 고른다. 숫자 상한은 두지 않는다.' \
    '- 재리뷰 한 번 더. - **기계 확인**: 남은 지적이 모두 판정 술어(이름 붙은 시험의 빨강->초록, `mutate.sh` 의 SURVIVED->KILLED, 고정 문자열 grep)로 가를 수 있고, 그 술어를 Fix 를 보내기 **전에** 정해 둘 수 있을 때. 이 처리는 위의 닫힌 예외 (i)~(iii) 규칙보다 앞선다. Fix 뒤 그 술어와 1, 3, 4항으로 끝내고, Fix diff 가 지적의 경로에만 닿는지 `pr-check.sh --carry <리뷰한 SHA> --may-touch '\''<지적 경로>'\''` 로 본다.' \
    '- **다음 PR 첫 할 일**: 같은 이슈에 다음 PR 이 있고 남은 지적이 완료 기준을 깨지 않을 때. 계약서의 그 PR 할 일 맨 앞에 재현, 기대, 출처 PR 과 SHA 를 적는다. 한 번 넘긴 지적은 다시 넘기지 않는다. - 한 칸 올림(등급 절, `references/regression.md` 의 올림 한 번 규칙, 올림을 아직 쓰지 않았을 때). - 사람에게 넘긴다(위 처리로 풀리지 않는다고 판단했을 때).' \
    '고른 처리로 풀리지 않은 지적에는 같은 처리를 다시 고르지 않는다.' \
    '착륙한다면 착륙 기록에 `판단:` 한 줄(고른 처리, 남은 지적, 근거 재현)과 `리뷰하지 못한 범위` 를 남긴다.'; do
    case $sec in *"$f"*) ;; *) bad "(b) inspection.md 판단 절에 '${f:0:50}...' 문장이 없다" ;; esac
  done
  sec=$(awk '/^\*\*걸림\*\*/ { f = 1 } /^리뷰를 거듭해도 같은 지적이/ { f = 0 } f' "$sk" | joined)
  case $sec in *'기본이 재리뷰다'*'"닫힌 예외와 재리뷰" 대로'*) ;; *) bad "(b) 걸림 문단에 재리뷰 기본과 닫힌 예외 가리킴이 없다" ;; esac
  ref_sec "$dir/references/inspection.md" '닫힌 예외와 재리뷰' | grep -F -- '- (iii) 구현자가' >/dev/null || bad "(b) inspection.md 에 예외 (iii) 가 없다"
  # (c) 등급 절: 계기와 올림 규칙(올림은 이슈당 한 번)
  sec=$(awk '/^- \*\*한 칸 올려 다시 보낸다\*\*/ { f = 1; print; next } /^- \*\*사람에게 넘긴다\*\*/ { f = 0 } f' "$sk" | joined)
  case $sec in *'완료 기준을 못 채웠다, 검수에서 되돌려도 같은 지적이 풀리지 않는다고 판단했다.'*) ;; *) bad "(c) 등급 절에 올려 보내는 계기 문장이 없다" ;; esac
  sec=$(ref_sec "$dir/references/regression.md" '회귀 계기' | joined)
  for f in '올림은 이슈당 한 번이다(`올림` 으로 센다). 이미 `올림 1` 이거나 가장 높은 등급이면 더 올리지 않고 `Regression warning` 만 싣고, `references/inspection.md` 의 판단 절에서 재리뷰, 기계 확인, 다음 PR 첫 할 일 가운데 고르며, 그것으로 풀리지 않는다고 판단할 때만 사람에게 넘긴다. 리뷰 등급은 그대로다.'; do
    case $sec in *"$f"*) ;; *) bad "(c) regression.md '회귀 계기' 절에 '${f:0:50}...' 문장이 없다" ;; esac
  done
  # (d) 깨끗하다의 예외
  sec=$(awk '/^\*\*깨끗하다\*\*/ { f = 1 } f && /^$/ { exit } f' "$sk" | joined)
  case $sec in *'맞다. 단 `references/inspection.md` 의 판단 절이 **다음 PR 첫 할 일** 로 넘긴 지적은, 착륙 기록에 `판단:` 줄이 있으면 받아들인 `blocker`/`major` 로 치지 않는다. 깨끗하면 8단계로 간다.'*) ;; *) bad "(d) 깨끗하다 정의에 다음 PR 첫 할 일 예외 문장이 없다" ;; esac
  # (e) 8단계 1항 착륙 기록
  awk '/^## 8\./ { f = 1 } f && /^1\. /' "$sk" | sed -n 1p | grep -xF '1. **착륙 기록**을 `<세션 scratchpad>/orch/` 에 파일로 쓴다: 싣는 것은 [`references/landing.md`](references/landing.md) 의 "착륙 기록" 대로다.' >/dev/null || bad "(e) 8단계 1항에 착륙 기록의 landing.md 가리킴이 없다"
  sec=$(ref_sec "$dir/references/landing.md" '착륙 기록' | joined)
  case $sec in *'리뷰하지 못한 범위, `references/inspection.md` 의 판단 절에서 고른 처리가 있었으면 `판단:` 한 줄.'*) ;; *) bad "(e) landing.md '착륙 기록' 절에 '판단:' 한 줄 문장이 없다" ;; esac
}

# 오케스트레이터 파일 자리와 agent 마다의 감시 경로, 판단 위임, 사람에게 넘기는 조건, 쓰이지 않는 셈의 부재(#109). 문장은 통째로, 그 절 안에서만 찾는다.
case_orch_delegation_static() {
  local dir=$DOCS sk f sec blk
  sk=$dir/SKILL.md
  # (a) 등급 절 '사람에게 넘긴다' 항목: 회귀 계기와 풀리지 않는 지적은 판단 문단이 고를 때만 넘긴다
  sec=$(item_in "$sk" '^## 서브에이전트의 크기' '^- [*][*]사람에게 넘긴다[*][*]:' | joined)
  case $sec in *'회귀 계기와 검수에서 풀리지 않는 지적은 `references/inspection.md` 의 판단 절이 사람에게 넘기기를 골랐을 때만 넘긴다.'*) ;;
    *) bad "(a) 등급 절 '사람에게 넘긴다' 항목에 판단 문단이 고를 때만 넘긴다는 문장이 없다" ;; esac
  # (b) 되돌림, 리뷰 라운드 셈은 없다: 상태 블록, 진행 목록 문단, watching.md
  blk=$(awk '/^\*\*상태 블록\*\*/ { f = 1 } f' "$sk")
  for f in '되돌' '라운드'; do
    case $blk in *"$f"*) bad "(b) 상태 블록에 '$f' 가 남아 있다" ;; esac
  done
  sec=$(awk '/^맡는 이슈는/ { f = 1 } f && /^$/ { exit } f' "$sk")
  case $sec in *'되돌림'*|*'리뷰 라운드'*) bad "(b) 진행 목록 문단에 되돌림, 리뷰 라운드 셈이 남아 있다" ;; esac
  grep -qE '되돌림|리뷰 라운드' "$dir/references/watching.md" && bad "(b) watching.md 에 되돌림, 리뷰 라운드 셈이 남아 있다"
  sec=$(cat "$sk" "$dir"/references/*.md | tr '\n' ' ' | tr -s ' ')
  for f in '되돌림 <n>' '리뷰 라운드 <n>'; do
    case $sec in *"$f"*) bad "(b) SKILL.md 나 references 에 '$f' 가 남아 있다" ;; esac
  done
  # (c) 오케스트레이터 파일은 orch/ 에: 로그 규칙 자리('사용 한도, API 오류' 항목)
  sec=$(awk '/^  - \*\*사용 한도, API 오류\*\*/ { f = 1; print; next } f && /^(  )?- / { exit } f' "$sk" | joined)
  case $sec in *'네 파일(지시문, 판정 로그, 네가 돌린 시험 로그, 착륙 기록, `temp-tree.sh` 사본)은 `<세션 scratchpad>/orch/` 에 두고, 어느 agent 의 worktree 나 scratch 에도 두지 않는다(감시가 네 파일을 그 agent 의 흔적으로 센다).'*) ;;
    *) bad "(c) '사용 한도, API 오류' 항목에 오케스트레이터 파일 자리 문장이 없다" ;; esac
  # (d) 감시를 건다: --path 에는 그 agent 가 쓰는 곳만. 옛 문장(공용 scratch, worktree 가 없으면)은 어디에도 없다
  sec=$(awk '/^  - \*\*감시를 건다\*\*/ { f = 1; print; next } f && /^  - \*\*/ { exit } f' "$sk" | awk '/^ *```/ { c = !c; next } !c' | joined)
  for f in '`--path` 에는 그 agent 가 쓰는 곳만 준다: 구현자는 그 이슈의 worktree 와 scratch, grilling, 리뷰어, 재실행 서브에이전트는 자기 scratch 만 준다.' \
    '같은 때 도는 agent 는 scratch 를 나눈다(`<N>`, `<N>-rv`, `<N>-run`).'; do
    case $sec in *"$f"*) ;; *) bad "(d) 감시를 건다에 '${f:0:40}...' 문장이 없다" ;; esac
  done
  sec=$(tr '\n' ' ' < "$sk" | tr -s ' ')
  for f in '공용 scratch' 'worktree 가 없으면 scratch 만' '그 이슈의 worktree 와 이 scratch' '--path <worktree>'; do
    case $sec in *"$f"*) bad "(d) SKILL.md 에 옛 감시 경로 문구 '$f' 가 남아 있다" ;; esac
  done
  # 감시를 건다, 깨운다 3항의 명령 틀은 그 agent 가 쓰는 곳만 받는다
  for f in "$sk:  - **감시를 건다**" "$dir/references/waking.md:## 깨운다"; do
    awk -v h="${f#*:}" 'index($0, h) == 1 { g = 1; next } g && (/^  - \*\*/ || /^## /) { exit } g && /^ *```/ { c = !c; next } g && c' "${f%%:*}" \
      | grep -F 'in-flight.sh" --agent <id>' | grep -F -- '--agent <id> (--path <그 agent 가 쓰는 곳>)... ' >/dev/null || bad "(d) '${f#*:}' 의 명령 틀이 '(--path <그 agent 가 쓰는 곳>)...' 이 아니다"
  done
  # (e) 2, 6단계는 감시 경로 문장을 가리키고, 9단계 판정도 감시와 같은 경로를 쓴다
  local ptr='감시의 `--path` 는 "서브에이전트의 알림과 감시" 의 `--path` 문장대로 준다.'
  for f in '2' '6'; do
    sec=$(awk -v h="^## $f\\\\. " '/^## / { f = ($0 ~ h) } f' "$sk" | joined)
    case $sec in *"$ptr"*) ;; *) bad "(e) ${f}단계에 감시 경로를 가리키는 문장이 없다" ;; esac
  done
  sec=$(awk '/^## 9\./ { f = 1; next } f' "$sk" | joined)
  case $sec in *'서브에이전트가 **일하는 중**이라고 쓰려면 그 직전에 `references/waking.md` 의 "한 번 판정"(`in-flight.sh --agent <id>`)을 해 그 판정 줄(`WORKING ...`)을 근거로 싣는다.'*) ;;
    *) bad "(e) 9단계 '일하는 중' 판정이 감시와 같은 --path 를 쓰지 않는다" ;; esac
  # (f) 7단계 2항 리뷰어 scratch, 3항 (a) 재실행 scratch, 8단계 1항 착륙 기록 자리, 상태 블록의 두 scratch 칸
  sec=$(awk '/^2\. \*\*리뷰어를 띄운다\*\*/ { f = 1 } /^3\. \*\*시험을 다시 돌린다\*\*/ { f = 0 } f' "$sk" | joined)
  case $sec in *'리뷰어에게는 `<세션 scratchpad>/<N>-rv` 를 scratch 로 정해 지시문의 `<scratch>` 로 넘기고 진행 목록 그 줄에 `리뷰어 scratch <경로>` 로 적는다.'*) ;;
    *) bad "(f) 7단계 2항에 리뷰어 scratch 를 정하는 문장이 없다" ;; esac
  sec=$(ref_sec "$dir/references/inspection.md" '재실행 맡기기' | joined)
  case $sec in *'오래 걸리는 것은 서브에이전트(`haiku`/`max`)에 맡기되 `<세션 scratchpad>/<N>-run` 을 scratch 로 정해 진행 목록 그 줄에 `재실행 scratch <경로>` 로 적고, 로그 파일을 그 안에 남기게 하고 판정 줄을 네가 직접 읽는다.'*) ;;
    *) bad "(f) inspection.md '재실행 맡기기' 절에 재실행 서브에이전트 scratch 를 정하는 문장이 없다" ;; esac
  awk '/^## 8\./ { f = 1 } f && /^1\. /' "$sk" | sed -n 1p | grep -F '1. **착륙 기록**을 `<세션 scratchpad>/orch/` 에 파일로 쓴다:' >/dev/null || bad "(f) 8단계 1항이 착륙 기록을 orch/ 에 두지 않는다"
  grep -F '#<z> 수정, ' "$sk" | tail -n 1 | grep -F ', 리뷰어 <id|없음>[, 리뷰어 scratch <경로>][, 재실행 scratch <경로>], ' >/dev/null || bad "(f) 상태 블록 '#<z> 수정' 줄에 리뷰어, 재실행 scratch 칸이 없다"
  # (g) 판단 위임: 0단계 값, 상태 블록 셋째 줄, 4단계 갈래, 9단계 마지막 보고
  [ "$(item_in "$sk" '^## 0[.] ' '^- [*][*]판단 위임[*][*]:')" = '- **판단 위임**: 사람이 묻지 말고 정하라고 판단을 맡겼으면 그 말을 인용하고 날짜를 적는다. 없으면 `없음`.' ] \
    || bad "(g) 0단계에 '판단 위임' 값 항목이 기대한 글로 없다"
  [ "$(printf '%s\n' "$blk" | awk '/^범위 </ { getline; print; exit }')" = '판단 위임 <없음 | "<사람의 말>" <YYYY-MM-DD>>' ] || bad "(g) 상태 블록 둘째 줄 다음이 '판단 위임' 줄이 아니다"
  # 위임 중의 묻기는 references/judgment-delegation.md 로 옮겼다(#109): 4단계에는 가리킴만
  sec=$(awk '/^## 4\. / { f = 1; next } /^## / { f = 0 } f' "$sk" | joined)
  case $sec in *'`판단 위임` 이 `없음` 이 아니면 [`references/judgment-delegation.md`](references/judgment-delegation.md) 대로 한다.'*) ;; *) bad "(g) 4단계에 judgment-delegation.md 가리킴이 없다" ;; esac
  sec=$(tr '\n' ' ' < "$sk" | tr -s ' ')
  for f in '`판단 위임` 이 있으면 묻지 않는다.' '기록된 결정을 바꾸거나 기각된 안을 되살리는 것이라도' '0단계 위치 질문, 8단계 권한 요청, 병렬 허락은' \
    '사람 답(모아 둠), Q<k>` 로 적고 기다린다' '진행 중인 일은 서브에이전트가 일하는' '모아 둔 질문을 한 라운드로 묻고'; do
    case $sec in *"$f"*) bad "(g) SKILL.md 에 judgment-delegation.md 로 옮긴 글 '${f:0:40}' 가 다시 있다" ;; esac
  done
  # 4: 머리에 4단계를 갈음한다는 새 문장을 두지 않는다(모아 둔 질문, 0단계 위치 질문 등은 여전히 4단계 꼴로 묻는다)
  grep -qF '4단계 대신 이 문서대로 한다.' "$dir/references/judgment-delegation.md" && bad "(g) judgment-delegation.md 에 '4단계 대신 이 문서대로 한다.' 가 있다"
  # 1: 9단계 끝낸다 바로 앞에 모아 둔 질문을 묻는 계기의 가리킴
  sec=$(awk '/^## 9\./ { f = 1; next } /^## / { f = 0 } f' "$sk" | joined | tr -s ' ')
  case $sec in *'진행 목록에 `사람 답(모아 둠)` 줄과 그 줄을 기다리는 줄만 남고 고를 frontier 도 지켜볼 PR 도 없으면 [`references/judgment-delegation.md`](references/judgment-delegation.md) 대로 모아 둔 질문을 묻는다. **끝낸다**:'*) ;;
    *) bad "(g) 9단계 끝낸다 바로 앞에 모아 둔 질문의 judgment-delegation.md 가리킴이 없다" ;; esac
  sec=$(ref_sec "$dir/references/judgment-delegation.md" '묻지 않고 정한다' | joined)
  for f in '`판단 위임` 이 있으면 묻지 않는다.' \
    '3단계의 "사람에게 묻는다" 질문 가운데 사내망, 실기기, 환경, 정책, 권한(hook, CI, 배포, 계정)이 있어야 끝나는 것 말고는 기록된 결정을 바꾸거나 기각된 안을 되살리는 것이라도 네가 정한다.' \
    '읽기 전용 실행으로 가를 수 있으면 그 결과로, 아니면 권고(첫 선택지)를 고른다.' \
    '정한 것은 계약서의 `오케스트레이터 결정(<날짜>)` 절에 결정, 근거, 버린 안으로 적는다.' \
    '0단계 위치 질문, 0단계의 없는 라벨 질문, 8단계 권한 요청, 병렬 허락은 위임과 무관하게 사람에게 묻는다.' \
    '사람에게 남는 질문이 걸린 이슈는 진행 목록에 `사람 답(모아 둠), Q<k>` 로 적고 기다린다(아직 묻지 않았다).' \
    '진행 중인 일은 서브에이전트가 일하는 진행 목록 줄(grilling, 구현, 검수, 수정, 따라잡기)과 지켜볼 PR 이고, `사람 답(모아 둠)` 줄과 그 줄을 기다리는 줄은 세지 않는다.' \
    '고를 frontier 도, 이 줄 말고 진행 중인 일도, 지켜볼 PR 도 없으면 모아 둔 질문을 한 라운드로 묻고 그 줄을 `사람 답, Q<k>` 로 바꾼다.'; do
    case $sec in *"$f"*) ;; *) bad "(g) judgment-delegation.md 에 '${f:0:40}...' 문장이 없다" ;; esac
  done
  case $sec in *'1단계 사람 몫'*) bad "(g) 위임 갈래가 아직 '1단계 사람 몫' 으로 가른다" ;; esac
  [ "$(awk '/^## 1\. / { f = 1; next } /^## / { f = 0 } f && /^\| 사람 몫 \|/' "$sk")" = '| 사람 몫 | 사내망, 실기기, 계정, 사람의 판단이 있어야 끝난다(`판단 위임` 중에는 사람의 판단만으로는 사람 몫이 아니다(환경, 정책, 권한은 남는다), `references/judgment-delegation.md`) | `ready-for-human`, 구현하지 않는다 |' ] \
    || bad "(g) 1단계 갈래 표의 사람 몫 행에 판단 위임 예외가 기대한 글로 없다"
  printf '%s\n' "$blk" | grep -xF '  #<y> 사람 답(모아 둠), Q<k>' >/dev/null || bad "(g) 상태 블록 진행 목록에 '#<y> 사람 답(모아 둠), Q<k>' 줄이 없다"
  sec=$(awk '/^맡는 이슈는/ { f = 1 } f && /^$/ { exit } f' "$sk" | joined)
  case $sec in *'단계(`grilling`, `사람 답`, `사람 답(모아 둠)`, `구현 대기`, `구현`, `검수`, `수정`, `따라잡기`, `다음 PR 대기`, `사람 병합 대기`)'*) ;;
    *) bad "(g) 1단계 진행 목록 문단의 단계 목록에 '사람 답(모아 둠)' 이 없다" ;; esac
  # 보고 항목과 범위 안 이슈의 꼴은 references/reporting.md 로 옮겼다(#109): 9단계에는 가리킴만
  sec=$(awk '/^## 9\./ { f = 1; next } f' "$sk" | joined)
  case $sec in *'짧게 보고한다. 싣는 것과 범위 안에서 열려 있는 이슈를 적는 꼴은 [`references/reporting.md`](references/reporting.md) 대로다. 보고 직전에 `frontier.sh` 를 다시 돌려'*) ;;
    *) bad "(g) 9단계에 reporting.md 가리킴이 없다" ;; esac
  case $sec in *'**범위 안에서 열려 있는 이슈**는'*|*'이슈마다 상태 한 줄'*) bad "(g) 9단계에 reporting.md 로 옮긴 글이 다시 있다" ;; esac
  sec=$(ref_sec "$dir/references/reporting.md" '범위 안에서 열려 있는 이슈' | joined)
  case $sec in *'**범위 안에서 열려 있는 이슈**는 보고에 진행 목록의 단계, 이름 붙은 막힘(`blocked_by #N` 또는 `선행 #N(본문)`, `깨울 사건 <사건>(본문)`, `사람 답`, `사람 답(모아 둠)`, `인계`, `ready-for-human`, BUSY 와 세션 이름, `사람 병합 대기 PR #N`), 범위 밖 이유 가운데 하나로만 적는다.'*) ;;
    *) bad "(g) reporting.md 이름 붙은 막힘 목록에 '사람 답(모아 둠)', '인계' 가 없다" ;; esac
  sec=$(ref_sec "$dir/references/reporting.md" '마지막 보고' | joined)
  case $sec in *'닫힌 이슈와 PR, 남은 이슈와 이유(사람이 풀어야 할 것 먼저), 지도 실행의 담당 밖 이슈, 함께 처리한 범위 밖 버그, `위임으로 정한 것`(줄마다 결정과 이슈 링크), `미룬 일`(줄마다 받는 이슈의 링크, 못 적은 것은 이유와 적으려던 글), 정리한 worktree 와 주인 없이 남은 것을 싣는다.'*) ;;
    *) bad "(g) reporting.md '마지막 보고' 에 '위임으로 정한 것' 이 없다" ;; esac
  sec=$(awk '/^## 9\./ { f = 1; next } /^## / { f = 0 } f' "$sk" | joined)
  case $sec in *'닫힌 이슈와 PR, 남은 이슈와 이유'*) bad "(g) 9단계에 reporting.md 로 옮긴 마지막 보고 항목이 다시 있다" ;; esac
}

# SKILL.md 의 frontmatter 뒤 본문 글자 수 상한(#109). 압축 때 스킬은 앞 19,900 글자만 남는다
# (Claude Code 2.1.337: content.slice(0, 5000*4 - 100 글자 마커), 2026-12-07 바이너리 상수). 머리 줄과 여유를 뺀 값이다.
SKILL_BODY_MAX=18500
body_chars() { perl -CSD -0777 -ne 's/\A---\n.*?\n---\n//s; print length' "$1"; }
case_body_size_static() {
  local n f
  # references/*.md 안의 링크는 그 디렉터리 기준이다: 대상이 references/ 로 시작하면 references/references/ 로 풀린다(#109)
  for f in "$DOCS"/references/*.md; do
    grep -qE '\]\(references/' "$f" && bad "$(basename "$f") 에 references/ 로 시작하는 링크 대상이 있다"
  done
  n=$(body_chars "$DOCS/SKILL.md")
  [ -n "$n" ] && [ "$n" -le "$SKILL_BODY_MAX" ] || bad "SKILL.md 본문이 $n 글자로 상한 $SKILL_BODY_MAX 를 넘는다(상세는 references 로 옮긴다)"
}

# 시험 범위: 내부 고리는 좁게, 최종 SHA 에서 전체 한 번, 커밋마다 전체는 없다(#80). 규칙이 든 블록은 통째로 같아야 한다(덧붙인 문장, 불릿이 있으면 진다).
exact_block() { # <이름> <실제 글> <기대하는 줄>... -- 같지 않으면 bad
  local what=$1 actual=$2 want
  shift 2
  want=$(printf '%s\n' "$@")
  [ "$actual" = "$want" ] || bad "$what 이 기대한 글과 같지 않다"
}
# 사본 venv(#108): 0단계 사본 준비 항목은 통째로, 두 지시문의 <사본 옵션> 정의는 문장 전체가 머리(첫 --- 앞)에 있다. 줄바꿈은 한 칸으로 잇는다.
case_copy_prep_static() { # 0단계 사본 준비 항목, 두 지시문 머리의 <사본 옵션> 정의, 도구 표 temp-tree 행, 상태 블록 사본 칸
  local dir=$DOCS sk ib f got
  sk=$dir/SKILL.md ib=$dir/references/implement-brief.md
  local prep='- **사본 준비**: 시험을 돌리려면 사본에 걸어야 하는 설치물(`node_modules` 등)을 `temp-tree.sh --link` 목록으로, 저장소 밖에서 가져와야 하는 것을 `--copy` 로, uv 프로젝트(`uv.lock` 이 있는 디렉터리)마다 사본 venv 를 `--venv <그 디렉터리>` 로 정한다. Python venv 는 `--link` 하지 않는다(링크한 venv 는 사본이 아니라 주 체크아웃의 코드를 돌린다).'
  local def='`<사본 옵션>` 은 0단계에서 정한 `temp-tree.sh` 의 `--link`/`--copy`/`--venv` 목록이다.'
  local row='| `temp-tree.sh` | 던져 둘 사본(detached worktree) 만들기와 지우기, `relocate`(정체한 agent 의 worktree 옮기기). 의존성 symlink, 사본 venv(uv), 복사, 표식 파일 | 7, 리뷰어, 구현자 |'
  # 모양 규칙, 사본 준비 값은 references/setup.md 로 옮겼다(#109): 0단계에는 가리킴만
  got=$(item_in "$dir/references/setup.md" '^## 모양 규칙, 사본 준비' '^- [*][*]사본 준비[*][*]:' | joined)
  [ "$got" = "$prep " ] || bad "setup.md 사본 준비 항목이 기대한 문장과 같지 않다: $got"
  [ "$(item_in "$sk" '^## 0[.] ' '^- [*][*]모양 규칙[*][*], ')" = '- **모양 규칙**, **사본 준비**: [`references/setup.md`](references/setup.md) 대로 정한다.' ] || bad "0단계에 모양 규칙, 사본 준비의 setup.md 가리킴이 없다"
  for f in '`temp-tree.sh --link` 목록으로' '**판정 무관 경로**(어떤 시험도'; do
    grep -qF -- "$f" "$sk" && bad "SKILL.md 에 setup.md 로 옮긴 글 '$f' 가 다시 있다"
  done
  item_in "$dir/references/setup.md" '^## 모양 규칙, 사본 준비' '^- [*][*]모양 규칙[*][*]:' | joined | grep -F '**판정 무관 경로**(어떤 시험도 읽지 않는 경로' >/dev/null || bad "setup.md 모양 규칙 항목에 판정 무관 경로 문장이 없다"
  for f in "$dir/references/review-brief.md" "$ib"; do
    got=$(awk '/^---$/ { exit } { print }' "$f" | joined)
    case $got in *"$def"*) ;; *) bad "$(basename "$f") 머리(첫 --- 앞)에 <사본 옵션> 정의가 없다" ;; esac
  done
  grep -qF '<--link/--copy 목록>' "$ib" && bad "implement-brief 에 옛 자리표시 <--link/--copy 목록> 이 남아 있다"
  f=$(awk '/^## / { exit } { print }' "$sk" | grep -F '| `temp-tree.sh` |' || true); [ "$f" = "$row" ] || bad "도구 표(첫 절 앞)의 temp-tree.sh 행이 기대한 글 하나가 아니다: $f"
  grep -qF ', 사본 <link/copy/venv 목록>, ' "$sk" || bad "상태 블록에 '사본 <link/copy/venv 목록>' 칸이 없다"
}
# pr-check 의 CI, 이력, 필수 trailer(#107): 새 문장은 문장 전체를 그 절 안에서만 본다. 7단계 3항, 4항, 7항의 상세는
# references/inspection.md 로 옮겼다(본문 크기 상한): 그 자리에는 가리킴만 있고, 옮긴 절은 통째로 같아야 한다.
case_pr_check_ci_static() {
  local dir=$DOCS sk sp ins f got sec s7
  sk=$dir/SKILL.md sp=$dir/references/setup.md ins=$dir/references/inspection.md
  local row='| `pr-check.sh` | PR 모양: 열림, draft(`--draft`), 대상, HEAD 일치, 깨끗한 트리, 충돌, `Closes #N`, 금지, 필수 trailer, 금지 경로. 증거 판정: 판정 줄(`--verdict`), 이어 받기(`--carry`/`--may-touch`), CI(HEAD), 이력 -> EVIDENCE OK/FAIL, RERUN, WAIT | 7 |'
  local ptr='[`references/inspection.md`](references/inspection.md)'
  f=$(grep -F '| `pr-check.sh` |' "$sk" || true); [ "$f" = "$row" ] || bad "도구 표의 pr-check.sh 행이 기대한 글 하나가 아니다: $f"
  s7=$(awk '/^## 7\. /{ f = 1; next } /^## /{ f = 0 } f' "$sk")
  # 7단계 1항: 명령 예의 새 옵션. 주는 조건은 inspection.md '1항 옵션' 에만 있다
  sec=$(printf '%s\n' "$s7" | awk '/^1\. \*\*모양\*\*/ { f = 1 } /^2\. / { f = 0 } f' | joined)
  for f in "[--require-trailer '<ERE>']... [--verdict" "[--ci [--ci-expect <check>]...] [--ci-red <sha>:<check>]... [--ci-wait] [--no-rewrite <리뷰한 SHA>] [--revert-pair <M>:<R>]..."; do
    case $sec in *"$f"*) ;; *) bad "7단계 1항 명령 예에 '$f' 가 없다" ;; esac
  done
  got=$(ref_sec "$ins" '1항 옵션' | joined)
  for f in '0단계 `모양` 에 `CI 필수` 가 있으면 `--ci` 와 그 check 마다 `--ci-expect <check>` 를 주고, ci 줄이 `WAIT` 이면 같은 명령에 `--ci-wait` 를 붙여 `run_in_background` 로 돌린다.' \
    '0단계 `병합` 이 squash 면 `--no-rewrite <리뷰한 SHA>`(첫 검수면 구현자가 처음 보고한 SHA)를 주고, `EVIDENCE FAIL history` 면 그 라운드는 "닫힌 예외와 재리뷰" 의 예외 (i)~(iii) 없이 재리뷰한다.'; do
    case $got in *"$f"*) ;; *) bad "inspection.md '1항 옵션' 절에 '${f:0:60}...' 이 없다" ;; esac
  done
  for f in '`--ci-wait` 를 붙여' 'EVIDENCE FAIL history' '같은 자리에서 같은 메시지로' '규율 보고는' '기준을 어떻게 보는지'; do
    grep -qF -- "$f" "$sk" && bad "SKILL.md 에 references 로 둔 글 '$f' 가 있다"
  done
  # 3항 끝 문단, 4항, 7항은 가리킴 한 줄뿐이다
  exact_block '7단계 3항 끝 문단' "$(printf '%s\n' "$s7" | awk '/^3\. / { f = 1 } /^4\. / { f = 0 } f && p { print } f && /^   - \(b\) / { p = 1 }')" \
    '   - (d) **CI 전용**: 계약서에 `CI 전용: <check>` 시험이 있으면 `references/inspection.md` 의 "증거 (d)" 대로 한다.' '' \
    "   기존 시험이나 check 가 실패하면 $ptr 의 \"기존 시험, check 의 실패\" 대로 한다."
  exact_block '7단계 4항' "$(printf '%s\n' "$s7" | awk '/^4\. / { f = 1 } /^5\. / { f = 0 } f')" \
    "4. **계약 대조**: $ptr 의 \"계약 대조, 계약과 다른 점\" 대로 한다."
  exact_block '7단계 7항' "$(printf '%s\n' "$s7" | awk '/^7\. / { f = 1 } /^$/ { f = 0 } f')" \
    '7. **계약과 다른 점**: `references/inspection.md` 의 "계약 대조, 계약과 다른 점" 대로 한다.'
  exact_block "inspection.md '기존 시험, check 의 실패' 절" "$(ref_sec "$ins" '기존 시험, check 의 실패')" '' \
    'PR 이 건드리지 않은 기존 시험이 실패하면 `origin/<base>` 사본에서 같은' \
    '시험을 돌려, 같은 자리에서 같은 메시지로 지면 이 PR 의 걸림이 아니다(1단계대로 이슈를 낸다). PR 이 더하거나 바꾼' \
    '시험, 계약서가 정한 시험의 실패는 언제나 걸림이다.' \
    '1항의 `EVIDENCE FAIL ci` 도 같다: 진 check 마다 `git fetch origin <base>` 뒤 1항에 `--ci-red <git rev-parse origin/<base> 의 SHA>:<check>` 를 더해' \
    '`EVIDENCE OK ci-red#<k>` 면(base 끝에서도 진다) 이 PR 의 걸림이 아니고 1단계대로 이슈를 낸다. `EVIDENCE FAIL` 이면 걸림이다.' \
    '`WAIT` 이면 `--ci-wait` 를 붙여 다시 가른다.' \
    '`RERUN ci-red#<k> ...: 결과 없음` 이면 `gh run list --repo <o>/<r> --commit <그 줄의 SHA>` 로 그 run 을 찾아 `gh run rerun <run id>` 로 다시 돌리고 1항을 `--ci-wait` 를 붙여 다시 돈다.' \
    '그 밖의 `RERUN ci-red#<k>` 면 base 끝에서도 진다는 증거가 없으니 그 check 의 실패를 이 PR 의 걸림으로 본다.' ''
  exact_block "inspection.md '계약 대조, 계약과 다른 점' 절" "$(ref_sec "$ins" '계약 대조, 계약과 다른 점')" '' \
    '- 4항 **계약 대조**: 할 일이 다 들어갔는가, 범위 밖 변경이 없는가, 막힌 파일을 건드리지 않았는가, 바뀐 기존 단언마다 이유가' \
    '  있는가. 구현자의 규율 보고가 계약서의 `규율:` 줄과 맞는가(보고한 바꾼 선택이 diff 의 그 자리에 있는가). 규율 보고는' \
    '  리뷰어에게 주지 않는다(리뷰어는 계약서와 코드만 본다).' \
    '- 7항 **계약과 다른 점**: 받아들인 것은 계약서에 반영한다. 범위 밖 회귀 때문에 완료 기준 하나를 채울 수 없으면 그 회귀를' \
    '  이슈로 내고, 기준을 어떻게 보는지(예: "base 와 견주어 새 실패가 없으면 충족")를 이슈 댓글로 남긴다.' ''
  # 깨끗하다의 CI 조건
  sec=$(awk '/^\*\*깨끗하다\*\*/ { f = 1 } f && /^$/ { exit } f' "$sk" | joined)
  case $sec in *'가운데 하나, base 에서도 지는 것은 이슈로 냄) / `CI 필수` 가 있으면 1항의 `EVIDENCE OK ci`(base 에서도 지는 check 는 이슈로 냄) / '*) ;;
    *) bad "깨끗하다 정의에 CI 필수 조건이 없다" ;; esac
  # 0단계 모양 규칙(setup.md)과 상태 블록의 모양 칸
  got=$(item_in "$sp" '^## 모양 규칙, 사본 준비' '^- [*][*]모양 규칙[*][*]:' | joined)
  for f in '`--forbid-trailer`/`--forbid-path` 로 옮긴다. 규칙이 요구하는 커밋 trailer 는 `--require-trailer` 로 옮긴다.' \
    '**CI 필수**: 대상이 0단계 base 인 PR 에 언제나 도는 check 의 이름 목록을 workflow 트리거와 job `if:` 를 읽어 정하고, 없으면 `없음` 이다(경로 필터로 안 도는 workflow, draft 에서 건너뛰는 job 은 넣지 않는다). 7단계 1항이 `--ci --ci-expect` 로 준다.'; do
    case $got in *"$f"*) ;; *) bad "setup.md 모양 규칙 항목에 '${f:0:60}...' 이 없다" ;; esac
  done
  grep -qF ', 모양 <forbid, require 목록, 판정 무관 ERE, CI 필수 목록|없음>, ' "$sk" || bad "상태 블록 모양 칸에 require 목록과 CI 필수가 없다"
}
# CI 전용 시험의 증명과 ci 줄의 RERUN, WAIT(#107 PR 2): 새 문장은 문장 전체를 그 절 안에서만 본다. 증명 절차와
# 증거 (d) 의 상세는 references/inspection.md 에만 있고 SKILL.md 3항, 5항에는 가리킴만 있다.
case_ci_proof_static() {
  local dir=$DOCS sk ins ib rb f got s7
  sk=$dir/SKILL.md ins=$dir/references/inspection.md ib=$dir/references/implement-brief.md rb=$dir/references/review-brief.md
  s7=$(awk '/^## 7\. /{ f = 1; next } /^## /{ f = 0 } f' "$sk")
  got=$(printf '%s\n' "$s7" | awk '/^3\. / { f = 1 } /^4\. / { f = 0 } f' | joined)
  case $got in *'계약서의 시험마다 PR HEAD 의 증거가 다음 넷 가운데 하나여야 한다. 넷 다 아니면 다시 돌린다.'*) ;; *) bad "7단계 3항에 증거 넷 문장이 없다" ;; esac
  printf '%s\n' "$s7" | awk '/^3\. / { f = 1 } /^4\. / { f = 0 } f' \
    | grep -xF '   - (d) **CI 전용**: 계약서에 `CI 전용: <check>` 시험이 있으면 `references/inspection.md` 의 "증거 (d)" 대로 한다.' >/dev/null \
    || bad "7단계 3항에 증거 (d) 가리킴 줄이 없다"
  got=$(awk '/^\*\*깨끗하다\*\*/ { f = 1 } f && /^$/ { exit } f' "$sk" | joined)
  case $got in *'계약서의 시험이 PR HEAD 에서 초록(시험마다 3항의 증거 (a)~(d) 가운데 하나, base 에서도 지는 것은 이슈로 냄)'*) ;; *) bad "깨끗하다에 증거 (a)~(d) 가 없다" ;; esac
  for f in 'test(proof)' '하나씩 push' '--revert-pair <M>:<R>`' 'unproven'; do
    grep -qF -- "$f" "$sk" && bad "SKILL.md 에 references 에 둔 증명 상세 '$f' 가 있다"
  done
  got=$(ref_sec "$ins" '1항 옵션' | joined)
  for f in 'ci 줄이 `RERUN` 이면 이유로 가른다. 결과 없음(취소, STALE)이면 `gh run list --repo <o>/<r> --commit <PR HEAD>` 로 그 run 을 찾아 `gh run rerun <run id>` 로 다시 돌리고 1항을 `--ci-wait` 를 붙여 다시 돈다.' \
    '건너뛴 필수 check 면 그 check 는 이 PR 에서 건너뛰어지니 0단계 `CI 필수` 에서 빼고 상태 블록을 고친 뒤 1항을 다시 돈다.' \
    '모르는 상태나 `check 가 100개를 넘는다` 면 `pr-check.sh` 가 가를 수 없으니 그 PR 을 SKILL.md 등급 절의 "사람에게 넘긴다" 대로 넘긴다.' \
    'ci 줄이 `WAIT` 이고 그 이름이 모두 `(등록 전)` 이면 `--ci-wait` 를 붙이기 전에 같은 명령을 `--ci-expect` 없이 한 번 돈다.' \
    '그 ci 줄이 `EVIDENCE OK` 나 `EVIDENCE FAIL` 이면 이 PR HEAD 에 생긴 check 가 모두 끝났는데도 그 check 가 없는 것이니 0단계 `CI 필수` 를 workflow 트리거로 다시 정해 상태 블록을 고친 뒤 1항을 다시 돈다.' \
    '`WAIT` 이나 `RERUN ...: check 가 없다` 면 `--ci-wait` 를 붙인다.' \
    '`--ci-wait` 가 도는 동안 이 PR 로 돌아올 때마다 같은 확인을 하고, `CI 필수` 를 다시 정하면 그 `--ci-wait` 를 `TaskStop` 한다.'; do
    case $got in *"$f"*) ;; *) bad "inspection.md '1항 옵션' 절에 '${f:0:60}...' 이 없다" ;; esac
  done
  exact_block "inspection.md '증거 (d)' 절" "$(ref_sec "$ins" '증거 (d)')" '' \
    '- (d) **CI 전용**: 계약서 시험 항목에 `CI 전용: <check>` 로 적힌 시험은 1항에 그 check 를 `CI 필수` 와 별도로' \
    '  `--ci-expect <check>` 로 더해 `EVIDENCE OK ci` 가 나오면 받는다. 그 시험의 수정 전 빨강과 변이는 "CI 전용 시험의 증명" 대로' \
    '  받는다.' ''
  exact_block "inspection.md 'CI 전용 시험의 증명' 절" "$(ref_sec "$ins" 'CI 전용 시험의 증명')" '' \
    'SKILL.md 7단계 5항에서 이어진다. 로컬에서 못 도는 CI 전용 시험의 "수정 전 빨강" 은 증명 커밋 T(시험만 넣음)로, 변이는' \
    'M(그 시험이 지키는 결정을 깨는 커밋)과 R(M 을 되돌린 커밋)로 받는다. 구현자가 PR 브랜치에 하나씩 push 하고 리포트에 T, M,' \
    'R 의 40자 SHA 와 check 이름을 적는다. 1항에 `--ci-red <T>:<check>`, `--revert-pair <M>:<R>`, `--ci-red <M>:<check>`,' \
    '`--ci-red <R>:<check>` 를 더해 앞의 셋이 `EVIDENCE OK` 이고 `--ci-red <R>:<check>` 가 `EVIDENCE FAIL`(R 에서 통과하고' \
    'tree(R) == tree(M^) 이니 M^ 이 초록이다)이면 받는다. `--ci-red` 는 빨강의 이유를 보지 않으니 T 가 시험만 넣었는지는' \
    '`바뀐 경로` 와 T 의 내용을 네가 읽고 판정한다.' \
    '- 0단계 `병합` 이 커밋 보존이면 증거를 받은 뒤 Fix 로 M, R 을 빼고 T 를 고친 커밋에 접게 한다. 최종 tree 가 같으니 "닫힌' \
    '  예외와 재리뷰" 의 예외 (i) 에 든다. 증거는 착륙 기록의 `EVIDENCE` 줄로 남기고 뒤 라운드에서 같은 옵션을 다시 주지 않는다.' \
    '- 0단계 `병합` 이 squash 면 M, R 을 그대로 둔다. 그 메시지가 squash 커밋 본문에 남으므로 증명 커밋 메시지 첫 줄은' \
    '  `test(proof): ` 로 시작한다.' ''
  got=$(ref_sec "$dir/references/landing.md" '착륙 기록' | joined)
  case $got in *'시험마다 증거 종류(7단계 3항의 a/b/c/d)와 근거 -- '*'(d) `EVIDENCE OK ci` 줄과 증명 커밋의 `ci-red`, `revert-pair` 의 `EVIDENCE OK` 줄(`--ci-red <R>:<check>` 는 `EVIDENCE FAIL` 줄).'*) ;;
    *) bad "landing.md 착륙 기록에 증거 (d) 가 없다" ;; esac
  awk '/^## Procedure/ { f = 1 } /^\*\*Then:\*\*/ { f = 0 } f' "$ib" \
    | grep -xF -- '- <계약서에 `CI 전용:` 이 있으면 남긴다: **CI-only tests** (`<CI 전용 check 이름>`) run only in CI, so prove them with commits on the PR branch: push T (only the test, before the fix) and open the draft PR with T as its head; after the fix, push M (a commit that breaks the decision the test guards) and then R (`git revert` of M). Push T, M and R one at a time, each only after the CI of the one before has finished (a batch push leaves every commit but the head without CI). Start each proof commit message with `test(proof): `. <커밋 보존이면: After the orchestrator accepts the evidence, its Fix request has you drop M and R and fold T into the fix commit.> In your report give the 40-char SHAs of T, M and R and the check name.>' >/dev/null \
    || bad "implement-brief Procedure 에 CI 전용 증명 줄이 없다"
  awk '/^1\. \*\*Mutation\*\*/ { f = 1 } /^2\. / { f = 0 } f' "$rb" | joined \
    | grep -F -- 'Code that only CI can run (the contract'"'"'s `CI 전용:` tests) cannot be mutated in your copy: list its mutation as `unproven`; the orchestrator judges it with `pr-check.sh --revert-pair`.' >/dev/null \
    || bad "review-brief 변이 축에 CI 전용 코드의 unproven 문장이 없다"
}
case_test_scope_static() { # implement-brief Then 2, 3, Follow-up, Report 블록, review-brief 변이 문단, SKILL.md 7단계 3(a), 5항, 5단계 시험 항목, sequence 카드
  local dir=$DOCS sk ib rb dc all rest f
  sk=$dir/SKILL.md ib=$dir/references/implement-brief.md rb=$dir/references/review-brief.md dc=$dir/references/disciplines.md
  local then_block=(
    '2. <커밋 보존(rebase, merge)이면> Tidy the history: fold a fix of your own earlier commit into it (`git commit --fixup=<c>`, then `GIT_SEQUENCE_EDITOR=: git rebase -i --autosquash $(git merge-base origin/<base> HEAD)`). Never merge. If the contract or repo rules name a cheap per-commit check (seconds: import, compile, collect, lint), run only that check on each commit with `git rebase -x`.'
    '   <합침(squash)이면> The repo squash-merges, so do not fold fixes: stack each fix as a new commit on top (no `--fixup`, no `rebase -i --autosquash`). The PR title follows the repo'\''s commit convention (for example Conventional Commits): it becomes the commit title on `<base>`. There is no per-commit check.'
    '3. Run the checks the contract and repo rules require on the exact SHA you push. Never skip hooks. Output from another SHA, a run you have not checked at this SHA, or a helper'\''s summary is not a result, except the equal-tree carry-over under Follow-up requests. A background run of your own counts once its log shows the SHA you push.'
    '   - Inner loop (while you fix): run only the failing tests and the tests that touch the files you changed (for example the runner'\''s last-failed option, or the test files of the changed modules).'
    '   - Final run: on the exact SHA you push, run the whole test set the contract and repo rules require, once. Never run the whole test set once per commit.'
    '   - The inner loop runs the whole set too when: a dependency or lock file changed; a test harness or shared fixture changed; the base moved; the repo cannot run selected tests.'
  )
  local follow_block=(
    '**Follow-up requests** come by message after you report:'
    '- **Fix** (review findings or a human'\''s PR feedback, each with evidence), **따라잡기** (base moved and your PR conflicts with it, or branch protection requires the branch to be up to date), **Next PR** (an earlier PR of this issue merged).'
    '- Fix/따라잡기 checks: narrow while you fix, the whole set once on the final SHA, as in Then 3. If `git rev-parse <final SHA>^{tree}` equals the tree of an earlier SHA on which you ran the whole set green, do not rerun it: name that SHA in your report (the orchestrator takes it over with `--carry`).'
    '- <커밋 보존(rebase, merge)이면> Fix/따라잡기: put the PR back to draft (`gh pr ready --undo`) if it is ready; rebase onto `origin/<base>` (never merge), resolving each conflict so both sides survive; fix each item with a test where one can show it; fold fixes into the commit that introduced the problem; run the checks as the Fix/따라잡기 checks bullet says; `git push --force-with-lease`; update the PR body; report what changed (for a rebase: each conflicted file, resolved mechanically or by meaning) and the new SHA.'
    '- <합침(squash)이면> Fix/따라잡기: put the PR back to draft (`gh pr ready --undo`) if it is ready. Fix each item with a test where one can show it, as new commits on top. Merge `origin/<base>` only when it conflicts with your branch, the request says branch protection requires the branch to be up to date, or the request says `land.sh` reported `base 를 얹은 뒤 패치가 달라졌다`; otherwise do not catch up. When you merge, use `git merge origin/<base>` (never rebase), resolving each conflict so both sides survive. Then run the checks as the Fix/따라잡기 checks bullet says; push (never force-push); update the PR body; report what changed (for a merge: each conflicted file, resolved mechanically or by meaning, or that you did not catch up and why) and the new SHA.'
    '- Next PR: start from the current `origin/<base>` in the same worktree and implement that PR'\''s part of the contract as above.'
    '- If you were stopped by a usage limit, or woken because you looked stalled, and told to continue: check whether your background runs finished and reuse their results; stop any wait that can never end (`TaskStop` in Claude Code, in OpenCode kill the PID its start notice gave, in OMP write empty `content` to `proc://<id>/kill`); rerun only what has none.'
  )
  local report_block=(
    '## Report'
    ''
    '- PR URL(s) and the tested SHA; confirm it equals the PR HEAD.'
    '- Each completion criterion: met and how you checked it, or **not met** and what is missing (partly met is not met).'
    '- For each check that takes minutes: the log path (in `<scratch>`, outside the worktree) and the verdict line the runner printed with the full 40-char SHA, quoted as printed. Never write or edit a verdict line by hand. Runs meant as evidence happen on a clean tree at the exact SHA you push.'
    '- For the final run: the verdict line with the full 40-char SHA, as the runner printed it. If you did not rerun because the tree matched, give the SHA whose result you carry over.'
    '- For each discipline in this brief: `규율 <id> -> <the choice it changed> (file:line)`, or `규율 <id>: 적용 안 함(<reason>)`.'
    '- Deviations from the contract and why. Out-of-scope bugs with reproductions. `Out-of-scope shapes to reshape: symbol, why`. Boundary notes for sibling issues.'
    '- Tools made: every script you wrote and every command sequence or setup (env, locks, temp worktrees) you ran by hand, as what / path / times run, or "none". Keep scratch scripts in `<scratch>`, outside the worktree.'
  )
  local contract_test=(
    '- **시험**: 결함은 수정 전 빨강, 수정 후 초록. 구조 변경은 회귀를 무엇이 지키는지. 오래 걸리는 시험마다 **이어 받기'
    '  허용 경로**(ERE, 7단계 3항 (c))를 적을 수 있다. diff 를 보기 **전에**, 여기서 정한다. 시험이 읽는 집합을 열거하지 말고'
    '  diff 가 건드려도 결과가 바뀌지 않는 경로를 적는다(과소 선언이 거짓 승인이 되지 않게). 적지 않으면 tree 가 같을 때만'
    '  이어 받는다. 시험 항목 끝에 `커밋별 싼 검사: <명령> 또는 없음` 을 적는다(초 단위 검사만: import, 컴파일, 수집, lint). 안 적으면 계약서는 없음이다(저장소 규칙이 정한 싼 검사는 그대로 따른다).'
    '  로컬에서 못 도는 시험(툴체인이 CI 에만 있다: Android, iPad, 실제 ffmpeg 등)은 `CI 전용: <check 이름>` 으로 적는다. 7단계 1항이 그 check 를 `CI 필수` 와 별도로 `--ci-expect` 에 넣는다.'
  )
  local review_a=(
    '   - (a) **재실행**: 너나 네가 띄운 서브에이전트가 PR HEAD 에서 다시 돌린 결과.'
    '     구현자의 좁힌 실행은 증거가 아니다.'
    '     오래 걸리는 것을 맡기면 `references/inspection.md` 의 "재실행 맡기기" 대로 한다.'
  )
  local review_a_ref=(
    ''
    'SKILL.md 7단계 3항 (a) 에서 이어진다.'
    '오래 걸리는 것은 서브에이전트(`haiku`/`max`)에 맡기되'
    '`<세션 scratchpad>/<N>-run` 을 scratch 로 정해 진행 목록 그 줄에 `재실행 scratch <경로>` 로 적고, 로그 파일을 그 안에 남기게 하고'
    '판정 줄을 네가 직접 읽는다. 하위 에이전트의 "통과" 요약만으로 받지 않는다.'
    '그 지시에는 아래 "재실행 지시의 기다림 규칙" 을 넣는다.'
    ''
  )
  local review_wait=(
    '그 지시에는 기다림 규칙을 넣는다(implement-brief 의 `**Waiting**` 줄을 그대로 옮긴다): 긴 실행은 그 실행 자체를'
    '`run_in_background` 로(OMP 는 bash 도구 명령 끝의 `&` 로) 띄우고, `nohup`, `setsid`, `( ... & )` 나 OMP 밖의 `&` 로 떼어'
    '띄우지 않는다. 로그나 다른 task 출력을'
    '폴링하는 루프를 쓰지 않는다(꼭 써야 하면 `timeout` 으로 묶고 기다리는 실행이 끝나면 루프도 끝나게 한다). 마지막이'
    '아닌 턴을 끝내며 기다릴 때는 무엇을 기다리고 언제 끝날지 그 실행의 로그 경로와 함께 한 줄로 쓴다. 리포트 전에는 띄운'
    '백그라운드 실행이 끝나기를 기다리거나 `TaskStop` 하고, 멈춘 것을 리포트에 적어 아무것도 남기지 않는다.'
  )
  local review_5=(
    '5. **주장을 재현한다**: 결과를 좌우하는 주장 하나 이상을 사본에서 직접 재현한다. "수정 전에는 빨강" -> 수정 전 커밋'
    '   사본에서 그 시험을 돌린다. "이 시험이 이 결정을 지킨다" -> `mutate.sh` 로 그 결정을 깨 KILLED 인지 본다.'
    '   재현과 변이는 그 주장에 닿는 시험만 돌려도 된다.'
    '   CI 전용 시험의 빨강과 변이는 `references/inspection.md` 의 "CI 전용 시험의 증명" 대로 받는다.'
  )
  local seq_card=(
    ''
    '- **언제**: 여러 PR, sweep, 이주, 비슷한 편집의 반복.'
    '- **규칙**: 일을 검사로 끝나는 작은 단위로 나눈다. 단위마다 알려진 초록 -> 변경 하나 -> 검사 -> 다음이고, 도구가'
    '  편집해도 단위 검사를 돌린다. 증명하는 순서로 낸다: 지는 시험 먼저, 빼기 먼저, 기준선 먼저. 커밋 보존 병합이면 커밋마다 싼 검사가 초록이고, 최종 SHA 에서 전체가 초록이다.'
    '- **자리**: 5단계 PR 나누기와 할 일 순서, 6단계 구현 지시문.'
    '- **출처**: pstack `principle-sequence-verifiable-units`.'
  )
  local mutate_para=(
    '`mutate.sh` checks the text occurs exactly once, runs the test green first, applies the mutant, runs it again and restores the file: `KILLED rc=N` (exit 0) or `SURVIVED` (exit 1). A test exit code of 124 to 127, or 128 and up, is no verdict (exit 2). Keep each mutant syntactically valid, or a syntax error kills it for the wrong reason. Confirm a test runner actually ran tests (count passes), since a runner missing its dependencies can exit quietly. The test command of a mutation may be narrowed to the tests that guard that decision; if you narrow it, name those tests in your report. Write any counterexample test out as text in your report; the implementer runs it.'
    ''
    'With two or more mutants, write them to one file and run them in one call. Each mutant is a block; the text between the marker lines is literal, with no escaping, and an empty `@@to` deletes:'
    ''
    '```'
    '@@mutant <name, unique, no slash>'
    '@@file <path relative to the copy>'
    '@@from'
    '<exact text>'
    '@@to'
    '<mutant>'
    '@@end'
    '```'
    ''
    '```sh'
    'bash <scripts>/mutate.sh --list <scratch>/mutants --dir <scratch>/rv<N> --dir <scratch>/rv<N>b --fail '"'"'<ERE of a failed-test line>'"'"' -- <test command>'
    '```'
    ''
    'The mutants are shared out over the `--dir` copies, which run at the same time: make several with `temp-tree.sh add` unless the tests share a port, a name or another machine-wide resource, then give one. The command runs inside each copy, so write its paths relative to the copy. The output is one line per mutant, `<name><TAB>KILLED rc=N`, `SURVIVED` or `ERROR <reason>` (no verdict: fix the mutant and run it again), then `killed=K survived=S error=E`; each test log is in `<scratch>/mutants.logs/`.'
  )
  # (a) implement-brief: Then 2(커밋 보존의 싼 검사, 합침의 없음)와 Then 3(내부 고리, 최종 실행, 강제 전체 목록)
  exact_block '(a) implement-brief Then 2, 3' "$(awk '/^2\. <커밋 보존/ { f = 1 } /^4\. Push/ { f = 0 } f' "$ib")" "${then_block[@]}"
  # (b) Follow-up 목록 전체
  exact_block '(b) implement-brief Follow-up' "$(awk '/^\*\*Follow-up requests\*\*/ { f = 1 } /^## When to stop/ { f = 0 } f' "$ib")" "${follow_block[@]}"
  # (c) Report 절 전체
  exact_block '(c) implement-brief Report' "$(awk '/^## Report/ { f = 1 } f' "$ib")" "${report_block[@]}"
  # (d) 커밋마다 전체 시험을 요구하는 꼴이 어느 지시문, SKILL.md 에도 없다. rebase -x 는 한 문장에만 있다
  all=$(cat "$sk" "$dir"/references/*.md | joined)
  rest=${all//'Never run the whole test set once per commit.'/}
  for f in '(each|every|per) commit[^.]{0,60}(whole|full|all) (test|check)' '(whole|full|all) (test|check)[^.]{0,40}(each|every|per) commit' '커밋마다[^.,]{0,12}(전체|전부|모든 시험)' '(전체|전부)[^.,]{0,12}커밋마다'; do
    printf '%s\n' "$rest" | grep -E -- "$f" >/dev/null && bad "(d) 커밋마다 전체를 요구하는 꼴 '$f' 가 있다"
  done
  printf '%s\n' "$all" | grep -iE 're-?run the checks' >/dev/null && bad "(d) 're-?run the checks' 가 남아 있다"
  [ "$(printf '%s\n' "$all" | grep -oF 'rebase -x' | wc -l)" = 1 ] || bad "(d) 'rebase -x' 가 한 문장에만 있지 않다"
  # (e) review-brief: 변이 문단 전체
  exact_block '(e) review-brief mutate.sh 문단' "$(awk '/^`mutate.sh` checks the text/ { f = 1 } /^Never write to the PR/ { f = 0 } f' "$rb")" "${mutate_para[@]}"
  # (f) SKILL.md 7단계: 3항 (a) 불릿 전체, 5항 전체
  exact_block '(f) 7단계 3항 (a)' "$(awk '/^   - \(a\) \*\*재실행/ { f = 1 } /^   - \(b\)/ { f = 0 } f' "$sk")" "${review_a[@]}"
  exact_block "(f) inspection.md '재실행 맡기기' 절" "$(ref_sec "$dir/references/inspection.md" '재실행 맡기기')" "${review_a_ref[@]}"
  exact_block '(f) inspection.md 재실행 지시의 기다림 규칙' "$(ref_sec "$dir/references/inspection.md" '재실행 지시의 기다림 규칙' | sed '/^$/d')" "${review_wait[@]}"
  # 증거 (b), (c) 와 EVIDENCE 라벨은 references/inspection.md 로 옮겼다(#109): 3항에는 가리킴만
  grep -qxF -- '   - (b) **판정 줄**, (c) **이어 받기**: 1항에 `--verdict` 나 `--carry` 를 주면 [`references/inspection.md`](references/inspection.md) 의 "증거 (b), (c)" 대로 한다.' "$sk" \
    || bad "(f) 7단계 3항에 증거 (b), (c) 의 inspection.md 가리킴 줄이 없다"
  for f in '**스스로 계산해**' '`EVIDENCE OK` 는 받고' '이어 받은 결과를 다시'; do
    grep -qF -- "$f" "$sk" && bad "(f) SKILL.md 에 inspection.md 로 옮긴 증거 글 '$f' 가 다시 있다"
  done
  all=$(ref_sec "$dir/references/inspection.md" '증거 (b), (c)' | joined)
  for f in '- (b) **판정 줄**: 실행기가 실행 시점에 **스스로 계산해** 찍은 40자 SHA 가 든 판정 줄.' '- (c) **이어 받기**: 앞 SHA 의 결과를 받는다.' \
    '`EVIDENCE OK` 는 받고 `RERUN` 은 다시 돌린다.'; do
    case $all in *"$f"*) ;; *) bad "(f) inspection.md '증거 (b), (c)' 절에 '${f:0:40}...' 이 없다" ;; esac
  done
  exact_block '(f) 7단계 5항' "$(awk '/^5\. \*\*주장을 재현한다\*\*/ { f = 1 } /^6\. / { f = 0 } f' "$sk")" "${review_5[@]}"
  # (g) 5단계 계약서 시험 항목 전체
  # 시험, PR 항목은 references/contract.md 로 옮겼다(#109). 5단계의 항목 목록도 그 파일의 "본문에 담는 것" 절로 옮겼다(#128): 5단계에는 가리킴만
  exact_block '(g) contract.md 시험 항목' "$(ref_sec "$dir/references/contract.md" '시험, PR 항목' | awk '/^- \*\*시험\*\*/ { f = 1 } /^- \*\*PR\*\*/ { f = 0 } f')" "${contract_test[@]}"
  [ "$(ref_sec "$dir/references/contract.md" '본문에 담는 것' | grep -E '^- \*\*시험\*\*')" = '- **시험**, **PR**: 아래 "시험, PR 항목" 대로 적는다.' ] || bad "(g) contract.md '본문에 담는 것' 절에 시험, PR 항목의 가리킴이 없다"
  sent_in '(g) SKILL.md 5단계' "$(awk '/^## 5\. / { f = 1; next } /^## / { f = 0 } f' "$sk" | joined)" \
    '본문에 담는 항목은 `contract.md` 의 "본문에 담는 것" 대로 적고, 게시 직전에 그 "게시 전 대조" 를 한다.'
  for f in '시험마다 **이어 받기' '`커밋별 싼 검사:' '**마지막 PR 의 본문에**' '등급 상한은 가벼움 0장' '`선행:` 줄은 지우지 않고' 'SHA 가 있어야 어긋남을'; do
    grep -qF -- "$f" "$sk" && bad "(g) SKILL.md 에 contract.md 로 옮긴 글 '$f' 가 다시 있다"
  done
  # (h) sequence 카드 전체
  exact_block '(h) sequence 카드' "$(awk '$0 == "### sequence" { f = 1; next } /^### measure/ { f = 0 } f' "$dc")" "${seq_card[@]}"
}
# Claude Code 밖의 하네스(#118 PR 3): 새로 넣거나 바꾼 규칙 문장은 문장 전체를 그 절 안에서만 본다(줄바꿈은 한 칸으로 잇는다).
# 본문 크기 상한 때문에 lifecycle 항목은 disciplines.md 로, 쉬게 하라는 항목은 waking.md 로 옮겼다: 본문에는 가리킴만 있다.
pre_of() { awk '/^## / { exit } { print }' "$1" | joined; }  # <파일> -- 첫 절 앞의 글
sent_in() { # <이름> <글> <문장>... -- 문장마다 그 글 안에 통째로 있어야 한다
  local what=$1 got=$2 s
  shift 2
  [ -n "$got" ] || { bad "$what 이 비었다(절이 없다)"; return 0; }
  for s in "$@"; do
    case $got in *"$s"*) ;; *) bad "$what 에 문장 '${s:0:70}...' 이 통째로 없다" ;; esac
  done
}
sec_is() { # <이름> <절 본문> <항목>... -- 줄바꿈과 빈 줄을 한 칸으로 이은 절 본문이 항목을 차례로 이은 글과 같아야 한다
  local what=$1 got want s
  got=$(printf '%s\n' "$2" | joined | tr -s ' ') want="${*:3}"
  got=${got# } got=${got% }
  [ "$got" != "$want" ] || return 0
  bad "$what 이 기대한 글과 같지 않다"
  for s in "${@:3}"; do case $got in *"$s"*) ;; *) bad "$what 에 '${s:0:70}...' 이 통째로 없다" ;; esac; done
}
case_harnesses_static() {
  local dir=$DOCS sk hn wk dc f got
  sk=$dir/SKILL.md hn=$dir/references/harnesses.md wk=$dir/references/waking.md dc=$dir/references/disciplines.md
  # (a) SKILL.md: 머리의 가리킴 문장, 원칙 절의 두 가리킴, 등급 절의 하한 문장. 옮긴 글은 본문에 다시 없다
  sent_in 'SKILL.md 머리' "$(pre_of "$sk")" \
    'Claude Code 밖의 하네스(스크립트 경로에 `CLAUDE_SKILL_DIR` 변수가 그대로 보이면)는 그 변수를 "Base directory for this skill" 줄(OMP 는 `[Skill directory: <경로>]` 줄)의 경로로 바꾸고 `references/harnesses.md` 대로 읽는다.'
  sent_in "SKILL.md '실행 전반의 원칙' 절" "$(ref_sec "$sk" '실행 전반의 원칙' | joined)" \
    '- **lifecycle 은 이 스킬이 가진다**: 다른 오케스트레이션 모드, 스킬, 모델 규칙이 같은 세션에 있으면 `references/disciplines.md` 의 "lifecycle" 대로 한다.' \
    '- 사람이 쉬게 하라면 `references/waking.md` 의 "쉬게 하라면" 대로 한다.'
  sent_in "SKILL.md '서브에이전트의 크기' 절" "$(ref_sec "$sk" '서브에이전트의 크기 -- model/effort' | joined)" \
    '가벼움 구현 밖에서 판단이 드는 일의 하한은 `sonnet`/`medium` 이다. 이 스킬이나 서브에이전트 크기를 직접 가리키는 사용자, 저장소 규칙이 정하면 그것을 따른다(pstack 모델 rules 파일은 들지 않는다).'
  grep -qxF -- '위치 <VERDICT>, <답|해당 없음>[, 세션 <id>]' "$sk" || bad "SKILL.md 상태 블록의 위치 줄이 '위치 <VERDICT>, <답|해당 없음>[, 세션 <id>]' 가 아니다"
  got=$(joined < "$sk")
  for f in 'setup-pstack 이 쓰는' 'PR 상태는 이 스킬을 따른다' '커밋은 worktree 에 남으니' '들지 않는다 -- "실행 전반의 원칙"'; do
    case $got in *"$f"*) bad "SKILL.md 에 references 로 옮긴 글 '$f' 가 다시 있다" ;; esac
  done
  # (b) disciplines.md 의 lifecycle 절: 옮긴 글 통째로
  sent_in "disciplines.md 'lifecycle' 절" "$(ref_sec "$dc" 'lifecycle' | joined)" \
    'SKILL.md "실행 전반의 원칙" 의 lifecycle 항목대로, 다른 오케스트레이션 모드, 스킬, 모델 규칙이 같은 세션에 있을 때 읽는다.' \
    '다른 오케스트레이션 모드나 스킬(예: poteto-mode)과 그 모델 규칙이 같은 세션에 있어도, 서브에이전트 종류, `model`/`effort`, 지시문, PR 상태는 이 스킬을 따른다.' \
    'setup-pstack 이 쓰는 pstack 모델 rules 파일(`pstack-models.md`)은 pstack 역할(feature, bug-fix, arena runners 등)의 설정이라 등급 표에 쓰지 않는다.'
  # (c) waking.md: 머리, 깨운다의 OpenCode 가리킴, OpenCode 갈래(결정 7 차례), 쉬게 하라면
  sent_in 'waking.md 머리' "$(pre_of "$wk")" \
    'SKILL.md "실행 전반의 원칙" 의 "서브에이전트의 알림과 감시" 에서 알림을 받거나, 이어 하기를 보내거나, 감시가 끝나거나, 1시간 이상 보고가 없거나, 리포트 뒤에 알림이 오거나, 사용 한도나 API 오류로 멈췄거나, 사람이 쉬게 하라고 할 때 읽는다.'
  got=$(ref_sec "$wk" '깨운다' | awk '/^ *```/ { c = !c; next } !c' \
      | awk '/^[0-9]+\. |^   - / { if (s != "") print s; s = $0; next } s != "" { sub(/^ +/, " "); s = s $0 } END { if (s != "") print s }' \
      | grep -F -- '- `깨움 뒤 응답 없음` 이면' || true)
  sent_in "waking.md '깨운다' 의 '깨움 뒤 응답 없음' 항목" "$got" \
    '하네스가 OpenCode 면 `TaskStop` 과 새로 띄우기 대신 아래 "OpenCode 에서 옛 agent 를 바꾼다" 의 차례대로 한다.'
  # OpenCode 갈래: 1 interrupt, 2 셸 PID 살아 있음 줄만 kill_tree, 3 프로세스를 기다리지 않고 relocate, 4 셸 PID 가 모두 끝남이고 프로세스 줄이 없을 때만 remove
  local wk1='1. `opencode api POST /api/session/<id>/interrupt` 로 그 세션만 멈춘다. interrupt 는 그 세션이 띄운 셸을 죽이지 않는다.'
  local wk2='2. 감시 명령을 `--wait --check-min 60` 없이 한 번 돌려 나온 `셸 PID <pid> (<shell id>) 살아 있음` 줄마다 `kill_tree <pid>` 로 그 pid 의 자손을 깊은 것부터 멈추고 그 pid 를 멈춘다.'
  local wk3='3. 2 바로 뒤에 기다리지 않고 `temp-tree.sh relocate <옛 worktree>` 를 돌려, 그것이 만든 새 worktree(마지막 줄 `RELOCATED <새 경로> <브랜치> <sha>`)에서 **같은 등급**으로 이어 하기 줄을 채워 새로 띄운다. relocate 뒤의 옛 worktree 는 detached 라 브랜치를 잡지 않으니 옛 agent 와 worktree 를 나눠 쓰지 않는다. worktree 가 없는 agent(grilling, 리뷰어, 재실행)는 relocate 없이 새로 띄운다. 진행 목록 그 줄의 agent id 와 worktree 를 바꾸고 새 감시를 건다.'
  local wk4rm='옛 worktree 는 `--agent <옛 agent id> --path <옛 worktree>` 판정을 `--wait` 없이 새로 돌려 `셸 PID` 줄이 모두 `끝남` 이고 `프로세스 <pid>` 줄이 없을 때만 `temp-tree.sh remove <옛 worktree>` 로 치운다.'
  local wk4="4. $wk4rm"' 아니면(`판정 불가` 줄이 있어도) 그대로 두고 리포트의 "주인 없이 남은 worktree" 에 적는다.'
  local wknk='`판정 불가` 로 나온 pid 는 죽이지 않는다.'
  local wkfn='kill_tree() { local c; for c in $(pgrep -P "$1"); do kill_tree "$c"; done; kill "$1" 2>/dev/null; }'
  got=$(ref_sec "$wk" 'OpenCode 에서 옛 agent 를 바꾼다' | joined)
  sent_in "waking.md 'OpenCode 에서 옛 agent 를 바꾼다' 절" "$got" \
    '하네스가 OpenCode 면 "깨운다" 4의 `깨움 뒤 응답 없음` 에서 옛 agent 를 `TaskStop` 하고 새로 띄우는 대신 이 차례로 한다.' \
    '"1시간 확인" 3 에서 멈출 때도 이 차례이고, 그때 3의 등급은 SKILL.md 등급 절의 "한 칸 올려 다시 보낸다" 가 정한다.' \
    'Claude Code 의 `TaskStop` 과 worktree 규칙은 그대로다.' \
    "$wk2" '되는 만큼만 하고, 멈췄는지 기다리지 않는다.' \
    '`opencode` 서비스 pid(comm 이 `opencode` 인 프로세스)는 죽이지 않는다.' "$wknk" \
    '`프로세스 <pid>` 줄은 `--path` 를 인자에 담은 모든 프로세스라 죽이지 않는다.' \
    "$wk4rm"
  for f in '2를 다시' '모두 `끝남` 이면' 'pkill -P' '참고로만'; do
    case $got in *"$f"*) bad "waking.md OpenCode 갈래에 옛 차례의 글 '$f' 가 남았다(프로세스를 기다리는 문)" ;; esac
  done
  # 차례 항목 통째로(코드 블록은 빼고 이어 붙인 줄): 3 에 프로세스 문이 없고, 4 는 셸 PID 가 모두 끝남이고 프로세스 줄이 없을 때만 remove
  got=$(ref_sec "$wk" 'OpenCode 에서 옛 agent 를 바꾼다' | awk '/^ *```/ { c = !c; next } !c' \
      | awk '/^[0-9]+\. / { if (s != "") print s; s = $0; next } s != "" && $0 != "" { sub(/^ +/, " "); s = s $0 } END { if (s != "") print s }')
  [ "$(printf '%s\n' "$got" | grep -c '^[0-9]\. ')" = 4 ] || bad "waking.md OpenCode 갈래의 차례가 넷이 아니다: '$got'"
  [ "$(printf '%s\n' "$got" | grep '^1\. ')" = "$wk1" ] || bad "waking.md OpenCode 갈래 1 이 interrupt 문장 통째가 아니다: '$(printf '%s\n' "$got" | grep '^1\. ')'"
  case $(printf '%s\n' "$got" | grep '^2\. ') in "$wk2"*) ;; *) bad "waking.md OpenCode 갈래 2 가 kill_tree 문장으로 시작하지 않는다" ;; esac
  [ "$(printf '%s\n' "$got" | grep '^3\. ')" = "$wk3" ] || bad "waking.md OpenCode 갈래 3 이 기다리지 않는 relocate 문장 통째가 아니다: '$(printf '%s\n' "$got" | grep '^3\. ')'"
  [ "$(printf '%s\n' "$got" | grep '^4\. ')" = "$wk4" ] || bad "waking.md OpenCode 갈래 4 가 판정이 깨끗할 때만 치우는 문장 통째가 아니다: '$(printf '%s\n' "$got" | grep '^4\. ')'"
  ref_sec "$wk" 'OpenCode 에서 옛 agent 를 바꾼다' | sed 's/^ *//' | grep -xF -- "$wkfn" >/dev/null \
    || bad "waking.md OpenCode 갈래에 kill_tree 함수 줄이 통째로 없다"
  # 늦게 온 감시의 알림(#139): '감시가 끝났다' 절은 세 문장을 차례로 이은 글로 시작한다(다른 자리로 옮기면 FAIL)
  local late1='먼저 판정 줄의 agent id 를 본다.'
  local late2='그 agent 의 리포트를 이미 받았고 그 뒤에 일을 더 시키는 메시지(Fix, 계약의 빈틈을 메운 재전송 등)를 보내지 않았거나, 그 agent 를 새 agent 로 바꿔 띄웠으면, 판정이 무엇이든 정보로만 읽고 깨우지도 다시 걸지도 않는다.'
  local late3='아니면 위 "한 번 판정" 을 해 그 판정으로 아래 표에서 맨 먼저 맞는 줄대로 한다(이어 하기 전에 건 옛 감시의 알림일 수 있다).'
  got=$(ref_sec "$wk" '감시가 끝났다' | joined)
  case ${got#"${got%%[! ]*}"} in "$late1 $late2 $late3 "*) ;;
    *) bad "waking.md '감시가 끝났다' 절이 늦게 온 알림의 세 문장을 차례로 이은 글로 시작하지 않는다" ;; esac
  sent_in "waking.md '쉬게 하라면' 절" "$(ref_sec "$wk" '쉬게 하라면' | joined)" \
    '사람이 쉬게 하라면 서브에이전트와 그 감시를 `TaskStop` 한다.' \
    '커밋은 worktree 에 남으니 나중에 `SendMessage` 로 이어 하게 한다.'
  # (d) harnesses.md: 머리, 대응 표의 행 통째로, 절마다 문장
  [ -f "$hn" ] || { bad "references/harnesses.md 가 없다"; return 0; }
  sent_in 'harnesses.md 머리' "$(pre_of "$hn")" \
    'SKILL.md 머리의 가리킴 문장대로, 스크립트 경로에 `CLAUDE_SKILL_DIR` 변수가 그대로 보이는 하네스에서 읽는다.' \
    '지금 대응을 적은 하네스는 OpenCode 와 OMP 다.' \
    '스킬 본문과 references 는 Claude Code 의 이름을 그대로 쓰니, 그 이름을 만나면 "대응 표" 의 그 하네스 칸대로 바꿔 읽는다.' \
    '서브에이전트에게 그대로 넘기는 지시문 줄(세 지시문의 `**Waiting**` 줄과 `**OMP only**` 줄, implement-brief 의 사용 한도 뒤 이어 하기 줄)은 세 하네스를 함께 적었으니 고치지 않고 넘긴다.'
  sent_in "harnesses.md '대응 표' 절" "$(ref_sec "$hn" '대응 표' | joined)" \
    '| 무엇 | Claude Code(본문의 이름) | OpenCode | OMP |' \
    '| 질문 도구 | `AskUserQuestion` | `question` 도구 | `ask` 도구. `No answer before the timeout` 으로 시작하는 결과는 미리 고른 값이 제출된 것이지 사람의 답이 아니다 |' \
    '| 서브에이전트 | Agent 도구로 띄운 agent 와 그 agent id | `subagent` 도구로 띄운 자식 세션. agent id(`in-flight.sh --agent`, 진행 목록)는 그 세션 id(`ses_...`)다 | `task` 도구로 띄운 agent. agent id 는 `Spawned agent` 줄이 알린 이름(`Implement122`)이다 |' \
    '| 메시지 | `SendMessage` | `opencode api POST /api/session/<id>/prompt`("다른 세션에 보내는 메시지") | `write` 도구로 `agent://<id>` 에 쓴다. 일하는 중이거나, 끝났거나, 멈춘 agent 모두 받는다 |' \
    '| task 멈춤 | `TaskStop <task id>` | 셸 도구가 그 명령을 띄울 때 알린 `PID` 만 `kill` 한다. 진행 목록의 `감시 <task id>` 에는 셸 id(`sh_...`)와 그 `PID` 를 함께 적는다 | `write` 도구로 `proc://<job id>/kill` 에 빈 `content` 를 쓴다 |' \
    '| agent 멈춤 | `TaskStop <agent id>` | `opencode api POST /api/session/<id>/interrupt`(그 세션만 멈춘다). 정체한 agent 는 `references/waking.md` 의 "OpenCode 에서 옛 agent 를 바꾼다" 대로 바꾼다 | `write` 도구로 `proc://<agent id>/kill` 에 빈 `content` 를 쓴다 |' \
    '| 백그라운드 명령 | Bash 도구의 `run_in_background` | `shell` 도구의 `background: true` | bash 도구 명령 끝의 `&`. 턴 안에서 그 끝을 기다릴 때는 `wait` 도구를 쓴다. 끝나면 너를 깨워야 하는 명령(감시, 지켜보기)은 `{ sleep 2; <명령>; } &` 로 건다(1초 안에 성공으로 끝난 job 은 알림이 오지 않는다) |' \
    '| 스킬 디렉터리 | `${CLAUDE_SKILL_DIR}` | 스킬 본문의 "Base directory for this skill: <경로>" 줄의 경로 | 본문 끝의 `[Skill directory: <경로>]` 줄의 경로. `read` 도구로 `skill://<이름>` 을 읽었으면 첫 줄 `[Skill file: <경로>/SKILL.md]` 의 디렉터리 |' \
    '| 알림 본문 | `references/waking.md` 의 본문 글 | "알림" 절 | "OMP 의 알림" 절 |' \
    '| 모델 | 등급 표의 `model`/`effort` | "모델" 절 | "모델" 절 |'
  sent_in "harnesses.md '다른 세션에 보내는 메시지' 절" "$(ref_sec "$hn" '다른 세션에 보내는 메시지' | joined)" \
    '본문이 `SendMessage` 로 보내라는 것(MAYBE 질문, 도구 공용화 알림, 깨우기, 끝난 자식 세션에 보내는 이어 하기)은 `opencode api POST /api/session/<id>/prompt` 로 보낸다.' \
    'OpenCode 세션의 이름(판정과 `--peers` 의 근거)은 세션 id 이고, 마지막 idle 이 있으면 뒤에 `(마지막 idle ...)` 이 붙으니 `(` 앞의 세션 id 로 보낸다.' \
    '답은 그 세션의 화면으로만 간다(한 방향이다).' \
    '보낸 것과 답이 그 세션의 화면에 있다는 것을 보고에 적는다.' \
    '`opencode api` 는 상태를 읽는 데 쓰지 않는다.' \
    '판정과 감시는 `in-flight.sh` 가 OpenCode DB 를 읽기 전용으로 읽어 하고, `opencode api` 는 prompt 쓰기와 interrupt 에만 쓴다.'
  sent_in "harnesses.md '알림' 절" "$(ref_sec "$hn" '알림' | joined)" \
    'Claude Code 는 `references/waking.md` 의 알림 본문 글(`has not reported yet`, `report was delivered`)로 가른다.' \
    'OpenCode 에는 그 글이 오지 않으니 그 글로 가르지 않고, 서브에이전트의 `<subagent>` 알림의 `state`, 백그라운드 셸의 `<shell id state="completed">` 알림, 감시(`in-flight.sh --agent`)의 판정 줄로 가른다.' \
    '`state="completed"` 알림은 리포트 도착이고, 본문이 곧 그 agent 의 리포트다(Claude Code 의 리포트 메시지에 해당하며, 따로 메시지로 오지 않는다).' \
    '`state="running"` 알림은 리포트 전이고 SKILL.md 의 백그라운드 대기 알림으로 읽는다(Claude Code 의 `has not reported yet` 에 해당한다).' \
    '그 본문 뒤에는 `Background work still running:` 블록이 붙는다.' \
    '`running` 본문이 최종 보고처럼 보여도 `state` 와 블록으로는 중간 보고와 가를 수 없으니 본문은 정보로만 읽고, 리포트는 그 agent 의 다음 `completed` 알림으로 받는다.' \
    '`completed` 알림을 받고 한 "한 번 판정"(`references/waking.md`)에 `셸 PID <pid> (<shell id>) 살아 있음` 줄이 있으면, 그것이 Claude Code 의 `report was delivered` 와 `still running` 이니 그 줄마다 `references/waking.md` 의 "OpenCode 에서 옛 agent 를 바꾼다" 2 대로(같은 `kill_tree`, 같은 제외) 리포트마다 한 번 멈춘다.' \
    '그 리포트 뒤에 이어 하기 없이 오는 그 agent 의 알림은 `state` 와 상관없이 정보로만 읽는다(판정하지도 깨우지도 않는다).' \
    '리포트 뒤에 그 agent 에 일을 더 시키려고 보낸 메시지는 모두 이어 하기다(Fix, 따라잡기, Next PR, 계약의 빈틈을 메운 재전송 등).' \
    '이어 하기를 보내면 그 agent 는 다시 리포트 전이고, 그다음에 온 `completed` 알림이 새 리포트이며 거기서 이 규칙(셸 PID 멈춤, 뒤의 알림은 정보)이 새로 시작된다(`references/waking.md` 의 "리포트 뒤의 알림" 과 같다).' \
    '`state="cancelled"` 는 interrupt 로 멈춘 agent 의 알림이라 정보로만 읽는다.' \
    '이 값들의 출처는 OpenCode v2.3.2 관측(#130)이고, `cancelled` 는 #122 관측이다.' \
    '리포트 전의 `running` 알림과 리포트인 `completed` 알림이 오면 `references/waking.md` 의 "한 번 판정" 을 해 그 판정 줄을 보고의 근거로 쓴다.' \
    '`running` 알림의 판정이 `STALLED` 면 `references/waking.md` 의 "깨운다" 대로 한다.' \
    '`completed` 알림의 판정은 `셸 PID ... 살아 있음` 줄을 보려는 것이라 `STALLED` 여도 깨우지 않고, SKILL.md 대로 그 agent 의 감시 task 를 멈춘다.' \
    '`<shell id state="completed">` 알림이 감시 셸의 것이면 그 출력의 판정 줄로 `references/waking.md` 의 "감시가 끝났다" 대로 한다.'
  sent_in "harnesses.md '모델' 절" "$(ref_sec "$hn" '모델' | joined)" \
    'Claude Code 밖의 하네스는 0단계에 등급 표의 칸마다 쓸 `provider/model` 을 정해 상태 블록에 적는다.' \
    '모르면 4단계 라운드에서 묻고 답을 메모리에 남긴다.' \
    'effort 칸은 버린다.' \
    'OpenCode 에서는 모델의 variant 가 effort 역할을 한다.' \
    '그 줄은 상태 블록의 `판단 위임` 줄 앞에 `모델 <등급>/<칸> <provider/model>, ...` 꼴로 둔다.' \
    '`subagent` 도구의 `model` 에 그 값을 `providerID/modelID` 로 준다(effort 인자는 없다).'
  sent_in "harnesses.md 'OpenCode 에서 in-flight.sh 판정을 읽는다' 절" "$(ref_sec "$hn" 'OpenCode 에서 in-flight.sh 판정을 읽는다' | joined)" \
    '0단계 `--where` 는 스킬 루트(`~/.claude/skills`, `~/.config/opencode/skills`, `~/.agents/skills`)의 `agent-dispatch` symlink 대상을 설치본으로 보고, 그 대상에서 돌면 `VERDICT PLUGIN` 을 낸다.' \
    '`OPENCODE_SESSION_ID` 가 없는 OpenCode(v2.2.5 등)에서는 `in-flight.sh` 가 자기 세션을 가리지 못해, 자기 claim 은 `BUSY`(근거 `claim: 세션 - 이 맡았다`)로, 자기 세션의 사람 지시는 `MAYBE` 로 판정을 올리고 자기 세션이 `--peers` 에 남는다.' \
    '그래서 `OPENCODE_SESSION_ID` 가 없으면 0단계에 늘 `AskUserQuestion` 으로 사람에게 이 세션(오케스트레이터)의 id 를 묻는다(`--peers` 가 낸 세션 이름을 후보로 보여도 된다).' \
    '답은 상태 블록 `위치` 줄 끝에 `, 세션 <id>` 로 적고, 그 뒤의 `in-flight.sh` 는 모두 `OPENCODE_SESSION_ID=<그 id>` 를 앞에 붙여 돌린다.' \
    '아는 type(`user`, `assistant`, `idle`, `synthetic`, `system`, `compaction`, `shell`)이 하나도 없는 OpenCode 세션이 하나라도 살아 있으면 모든 이슈의 판정이 `MAYBE`(근거 `세션 <이름> 의 OpenCode 기록을 판정하지 못했다(<이유>) -- 그 세션에 물어 확인`)로 오르고, 그 세션이 보관(archive)되면 풀린다.' \
    '그때는 사람에게 그 세션을 보관해 달라고 묻는다(`opencode api` 는 prompt 쓰기와 interrupt 에만 쓰니 네가 보관하지 않는다).' \
    '메시지 행이 없는 세션은 건너뛰니 그 세션의 claim 은 `--peers` 에 나오지 않지만, 판정은 claim 파일로 `BUSY`(근거 `claim: 세션 - 이 맡았다`)를 낸다.' \
    '감시(`--agent <ses_...>`)의 task 출력은 그 세션의 백그라운드 셸 도구 항목에서 `state.metadata.shellID` 가 가리키는 `.../opencode/shell/<키>/<shell id>.out` 이다.' \
    'v2.3.0 기록(#127)에서 그 항목은 `state.metadata.pid` 도 갖고 `state.title` 은 갖지 않는다.' \
    '감시는 그 항목의 `state.metadata.pid`(1 보다 큰 정수만)마다 `셸 PID <pid> (<shell id>) <상태>` 근거 줄을 낸다.' \
    '상태는 그 pid 의 프로세스가 없으면 `끝남`, 다른 사용자의 것이면 `판정 불가(다른 사용자)`, 그 밖에는 `살아 있음` 이나 `판정 불가(재사용 가능)` 이다.' \
    '`살아 있음` 은 그 프로세스가 그 기록의 메시지 시각 뒤에 떴고 `ps` 의 args 에 그 항목의 `state.input.command` 앞 40자가 그대로 들어 있을 때만이고, 둘 중 하나라도 아니면 `판정 불가(재사용 가능)` 다.' \
    '`판정 불가` 는 이 세션의 셸이라고 가릴 수 없다는 뜻이라 그 pid 를 멈추지 않는다.' \
    '시작 알림 글 `state.content[0].text` 에도 `.out` 경로가 있지만 자유 글이라 판정에 쓰지 않는다.'
  # 자기 세션 id(OPENCODE_SESSION_ID 가 없을 때)는 진행 목록으로 가리지 않고 사람에게 묻는다. 0단계의 가리킴은 setup.md 에(본문 크기 상한)
  case $(joined < "$hn") in *'자기 것으로 읽고(FREE 로 읽는다)'*) bad "harnesses.md 에 진행 목록으로 자기 claim 을 가리던 옛 문장이 남았다" ;; esac
  sent_in "setup.md 'OpenCode 의 자기 세션 id' 절" "$(ref_sec "$dir/references/setup.md" 'OpenCode 의 자기 세션 id' | joined)" \
    '하네스가 OpenCode 이고 `OPENCODE_SESSION_ID` 가 비었으면(`printenv OPENCODE_SESSION_ID` 가 아무것도 내지 않으면) `references/harnesses.md` 의 "OpenCode 에서 in-flight.sh 판정을 읽는다" 대로 자기 세션 id 를 사람에게 물어 상태 블록에 적는다.'
  # (e) 세 지시문의 Waiting 줄: 두 하네스의 백그라운드 실행과 멈추기(그 줄 안에서)
  for f in "$dir/references/grill-brief.md" "$dir/references/implement-brief.md" "$dir/references/review-brief.md"; do
    sent_in "$(basename "$f") 의 Waiting 줄" "$(grep -F -- '- **Waiting**:' "$f" || true)" \
      'run a long command as a background run of your shell tool (in Claude Code the Bash tool'\''s `run_in_background` on the command itself, in OpenCode the shell tool'\''s `background: true` on the command itself, in OMP a trailing `&` on the command in the bash tool, which OMP tracks as a `proc://<id>` job).' \
      'In OpenCode you stop a background run by killing the PID its start notice gave, never the `opencode` process.'
  done
}
# 감시, 1시간 확인, 모델이 같을 때, 라벨 질문, OMP 갈래(#145): 문장은 통째로, 그 절 안에서만 본다(줄바꿈은 한 칸으로 잇는다)
case_watch_check_static() {
  local dir=$DOCS sk wk hn f got line
  sk=$dir/SKILL.md wk=$dir/references/waking.md hn=$dir/references/harnesses.md
  # (a) SKILL.md: 띄우자마자 거는 감시, 1시간 확인, 모델이 같을 때, 라벨
  got=$(awk '/^  - \*\*감시를 건다\*\*/ { f = 1; print; next } f && /^  - \*\*/ { exit } f' "$sk")
  sent_in "(a) SKILL.md '감시를 건다'" "$(printf '%s\n' "$got" | awk '/^ *```/ { c = !c; next } !c' | joined)" \
    '- **감시를 건다**: 서브에이전트를 띄우거나 이어 하기를 보내면 알림을 기다리지 않고 바로 아래를 `run_in_background` 로 걸고 진행 목록 그 줄에 `감시 <task id>, 확인 <걸기 직전 epoch>` 을 적는다.' \
    '이어 하기면 `references/waking.md` 의 "이어 하기의 감시" 대로 `--after` 를 붙인다. 감시는 agent 마다 하나다.'
  sent_in "(a) SKILL.md '감시를 건다' 의 명령" "$(printf '%s\n' "$got" | joined)" '--agent <id> (--path <그 agent 가 쓰는 곳>)... --wait --check-min 60 ```'
  case $(joined < "$sk") in *'백그라운드 대기 알림을 받았는데'*|*'처음 걸 때는'*) bad "(a) 알림을 받은 뒤에야 감시를 거는 옛 문장이 남았다" ;; esac
  sent_in "(a) SKILL.md '서브에이전트의 알림과 감시'" "$(ref_sec "$sk" '실행 전반의 원칙' | joined)" \
    '- **1시간 확인**: 1시간 이상 보고가 없거나, 판정이 `NONCONVERGENT` 거나, `(진전 없음)` 인 agent 의 답이 오면 `references/waking.md` 의 "1시간 확인" 대로 확인하고, 판단과 근거를 보고에 적는다. 멈출지는 네가 정한다.'
  sent_in "(a) SKILL.md '한 칸 올려 다시 보낸다'" "$(awk '/^- \*\*한 칸 올려 다시 보낸다\*\*/ { f = 1; print; next } f && /^- / { exit } f' "$sk" | joined)" \
    '- 상태 블록의 `모델` 줄에서 다음 등급의 모델이 지금과 같으면, 이 스킬 어디서든 올리는 대신 `references/harnesses.md` 의 "모델이 같을 때" 대로 계약을 더 좁은 조각으로 나눠 새 agent 에 보낸다.'
  sent_in '(a) SKILL.md 0단계 라벨' "$(item_in "$sk" '^## 0[.] ' '^- [*][*]라벨[*][*]:' | joined)" \
    '`references/setup.md` 의 "라벨과 범위 질의 준비" 대로 확인하고, 없는 라벨은 쓰기 전에 묻는다.'
  # (b) waking.md: 이어 하기의 감시, 끝난 감시의 표(줄 통째로, 차례대로), 1시간 확인, OMP
  sent_in '(b) waking.md 머리' "$(pre_of "$wk")" \
    '진행 목록의 `확인 <epoch>` 은 새 agent 의 감시를 걸기 직전, 이어 하기를 보내기 직전, 1시간 확인에서 진전을 봤거나 막힌 전제를 물은 때 가운데 가장 늦은 시각이다. 그 뒤의 `(진전 없음)` 은 막힌 전제를 물었다는 표식이고, `재실패 <epoch>` 은 물은 뒤 첫 `NONCONVERGENT` 에 감시를 다시 건 시각이다. `확인` 을 새 시각으로 고치면 앞의 괄호는 지운다. 한 줄에서 agent 가 여럿 돌면 (리뷰어, 재실행) `감시`, `확인`, `깨움` 을 agent 마다 이름을 앞에 붙여 적는다(`리뷰어 감시 <task id>, 확인 <epoch>`).'
  sec_is "(b) waking.md '한 번 판정' 절" "$(ref_sec "$wk" '한 번 판정')" \
    '알림이나 리포트를 받았을 때, 감시가 끝났을 때, 보고 직전에는 이렇게 판정한다.' \
    '1. `date +%s` 로 시각을 잰다. 이 시각이 아래 절들의 `<지금>` 이다.' \
    '2. 감시 명령에서 `--wait --check-min 60` 을 빼고 `--after` 에 **기준 시각**을 주어 한 번 돌린다. 기준 시각은 진행 목록 그 줄의 `확인`, `깨움`, `재실패` 가운데 가장 늦은 epoch 다. 끝난 감시의 명령에 있던 `--after` 는 쓰지 않는다(이어 하기 전에 건 옛 감시일 수 있다). ```sh bash "${CLAUDE_SKILL_DIR}/scripts/in-flight.sh" --agent <id> (--path <그 agent 가 쓰는 곳>)... --after <기준 시각> ```' \
    '3. 끝에 `(--after 앞)` 이 붙은 근거 줄은 이미 처리한 사건이니 없는 것으로 본다. `OMP budget stop` 줄에 `(--after 앞)` 이 붙었으면 이미 처리한 중단이고, 그 뒤에 온 리포트는 온전한 리포트다.'
  sec_is "(b) waking.md '이어 하기의 감시' 절" "$(ref_sec "$wk" '이어 하기의 감시')" \
    '일을 더 시키는 메시지(Fix, 따라잡기, Next PR, 계약의 빈틈을 메운 재전송, 사용 한도가 풀린 뒤의 재개)는 모두 이어 하기다. 이 차례로 보낸다.' \
    '1. 그 agent 의 감시가 아직 돌면 `TaskStop` 한다.' \
    '2. 보내기 **직전에** `date +%s` 로 시각을 재어 진행 목록 그 줄의 `확인` 에 적는다.' \
    '3. 보내고 바로 감시를 `--after <그 epoch>` 을 붙여 건다. 앞 리포트 때의 낡은 흔적과 이미 처리한 사건으로 곧바로 끝나지 않는다.' \
    '새로 띄운 agent 의 감시는 `--after` 없이 건다.'
  sec_is "(b) waking.md '감시가 끝났다' 절" "$(ref_sec "$wk" '감시가 끝났다')" \
    '먼저 판정 줄의 agent id 를 본다. 그 agent 의 리포트를 이미 받았고 그 뒤에 일을 더 시키는 메시지(Fix, 계약의 빈틈을 메운 재전송 등)를 보내지 않았거나, 그 agent 를 새 agent 로 바꿔 띄웠으면, 판정이 무엇이든 정보로만 읽고 깨우지도 다시 걸지도 않는다. 아니면 위 "한 번 판정" 을 해 그 판정으로 아래 표에서 맨 먼저 맞는 줄대로 한다(이어 하기 전에 건 옛 감시의 알림일 수 있다). 1시간이 지났는지는 진행 목록의 `확인` 으로만 가른다: `<지금>` 에서 `확인` 을 뺀 값이 3600 이상이면 지났다. 끝난 감시의 출력에 있는 `보고 확인 60분 경과` 로 가르지 않는다.' \
    '| 다시 한 판정 | 처리 |' \
    '|---|---|' \
    '| 근거 줄에 `API 오류` 가 있다 | 아래 "사용 한도, API 오류" |' \
    '| 근거 줄에 `OMP budget stop` 이 있다 | 아래 "OMP 의 예산과 파일 감시 불가" |' \
    '| `UNKNOWN` | 표 아래의 이유별 처리 |' \
    '| `STALLED` | 아래 "깨운다". 기준 시각이 진행 목록의 `깨움` 과 같으면 4부터 |' \
    '| `NONCONVERGENT` 이거나, 근거 줄에 `OMP budget notice` 가 있거나, `확인` 에서 3600초가 지났다 | 아래 "1시간 확인" |' \
    '| 그 밖의 `WORKING` | 깨우지 않고, 그 agent 의 다른 감시가 돌고 있지 않을 때만 감시를 `--after <기준 시각>` 으로 다시 건다 |' \
    '감시는 흔적이 모두 15분(`--idle-min`) 넘게 그대로면 `STALLED`, 그 id 의 기록이 없거나 판정할 흔적이 없으면(모두 지금보다 300초 넘게 미래) `UNKNOWN` 을 내고 끝난다. 그래서 하네스가 너를 깨운다. `UNKNOWN` 이면 근거 줄의 이유를 본다. `기록이 없다` 면 id 를 확인해 고쳐 다시 건다. `판정할 흔적이 없다` 면 감시를 다시 걸지 않고 진행 목록에 `감시 없음(판정할 흔적 없음)` 으로 적는다(다시 걸면 곧바로 `UNKNOWN` 으로 끝나 되풀이된다). 그 agent 는 알림으로 기다리고, 다음 알림과 보고 때마다 "한 번 판정" 을 해 판정이 나오면 그때 다시 건다. `PI_SESSION_FILE` 이나 `OMP 기록을 읽지 못했다` 면 아래 "OMP 의 예산과 파일 감시 불가" 대로 한다.'
  sec_is "(b) waking.md '1시간 확인' 절" "$(ref_sec "$wk" '1시간 확인')" \
    '1시간 이상 보고가 없거나 판정이 `NONCONVERGENT` 면 서브에이전트의 상황을 확인한다. `확인` 에 `(진전 없음)` 이 있는 agent 의 답이 왔을 때도 확인한다(맡긴 일을 마친 리포트는 답이 아니라 리포트다). `WORKING` 은 흔적이 새로 쓰였다는 뜻뿐이라 같은 자리를 맴도는 agent 도 `WORKING` 이다. 여기서는 **진전**을 본다.' \
    '1. "한 번 판정" 을 아직 하지 않았으면 하고, 진행 목록의 `확인 <epoch>` 뒤에 생긴 것을 모은다.' \
    '- 판정 줄과 근거 줄. `NONCONVERGENT <도구> | <대상> | <종류> | <본문>` 은 되풀이된 호출과 그 실패다(세는 법은 `in-flight.sh -h`).' \
    '- 새 커밋: `git -C <worktree> log --format='\''%at %h %s'\'' origin/<base>..HEAD` 가 낸 줄 가운데 첫 칸(author 시각)이 `확인` 보다 큰 줄. rebase 로 다시 쓰인 옛 커밋은 author 시각이 그대로라 진전이 아니다.' \
    '- 새로 초록이 된 시험: 그 agent 의 scratch 로그에서 `확인` 앞에는 실패했고 뒤에는 통과한 시험.' \
    '- 새 결과: 커밋하지 않는 agent(grilling, 리뷰어, 재실행)와 긴 실행을 기다리는 agent(근거 줄에 그 실행의 `프로세스 <pid>` 가 있다)만 본다. 그 agent 의 scratch 로그에서 `확인` 뒤에 끝난 실행의 결과나, 도는 실행의 로그에 늘어난 줄.' \
    '- 답: `(진전 없음)` 이 있으면 그 agent 의 메시지, 리포트, 기록에서 물음에 답한 글을 찾는다. 근거 줄 `깨움 뒤 응답 <시각>` 은 도구 호출도 세므로 답이 왔다는 근거가 아니다. 커밋하지 않는 agent 의 답이나 부분 보고에 새로 확인한 사실(파일:줄, 명령 출력)이 있으면 새 결과로 센다.' \
    '2. 새 커밋, 새로 초록이 된 시험, 새 결과 가운데 하나라도 있으면 **진전이 있다**. 그 agent 의 감시가 아직 돌면 `TaskStop` 하고, `확인` 을 `<지금>` 으로 고치고(괄호는 지운다) 감시를 `--after <지금>` 으로 다시 건다. 판정이 `STALLED` 면 다시 거는 대신 "깨운다" 1부터 한다. 답만 하고 턴을 끝낸 agent 면 다시 거는 대신 "이어 하기의 감시" 대로 남은 일을 이어 하게 한다.' \
    '3. 셋 다 없으면 **진전이 없다**. 아래에서 맨 먼저 맞는 것 하나를 한다.' \
    '- `확인` 에 `(진전 없음)` 이 없다: 막힌 실패(명령과 로그 경로)와 그 실패에 대해 기댄 전제를 메시지로 묻고, 답한 뒤 하던 일을 이어 하라고 적는다. 커밋하지 않는 agent 에는 새로 확인한 사실(파일:줄, 명령 출력)도 묻는다. "깨운다" 1~3 의 차례로 보내고, `확인 <깨움 epoch>(진전 없음)` 으로 적는다.' \
    '- 답이 왔는데 판정이 `NONCONVERGENT` 이거나 답에 다음에 해 볼 다른 방법이 없다, 또는 `확인` 에서 3600초가 지났다, 또는 `재실패` 가 있는데 판정이 다시 `NONCONVERGENT` 다: 그 agent 와 그 감시를 멈추고, 답과 근거에서 찾은 실패한 전제를 적어 SKILL.md 등급 절의 "한 칸 올려 다시 보낸다" 대로 다시 보낸다. 하네스가 OpenCode 면 아래 "OpenCode 에서 옛 agent 를 바꾼다" 의 차례로 멈추고 띄운다.' \
    '- 그 밖: 멈추지도 다시 묻지도 않는다. 답이 왔다는 것만으로는 멈추지 않는다. 그 agent 의 감시가 아직 돌면 `TaskStop` 하고 감시를 `--after <지금>` 으로 다시 건다. 답만 하고 턴을 끝낸 agent 면 감시만 다시 거는 대신 "이어 하기의 감시" 대로 남은 일을 이어 하게 한다. 판정이 `NONCONVERGENT` 면 `확인 <그대로>(진전 없음, 재실패 <지금>)` 으로 적는다. 물은 뒤 첫 실패는 메시지를 읽기 전에 돌던 호출의 것일 수 있다.' \
    '4. 판단과 근거를 보고에 적는다: 판정 줄, 새 커밋, 새로 초록이 된 시험, 고른 처리.' \
    '감시도 스크립트도 agent 를 멈추지 않는다. 멈춤은 이 확인을 한 네가 정하고, 사람의 허락을 기다리지 않는다.' \
    '**OMP 의 요청 줄**: 근거 줄 `요청 <n>, 실패 <도구> <실패>/<호출>, ...` 을 예산 알림(200)과 견준다. 끝낸 할 일 하나에 든 요청 수에 남은 할 일 수를 곱한 값이 `200 - <n>` 보다 크면 남은 요청으로 끝나지 않을 일이다(끝낸 할 일이 없으면 견주지 않고 진전만 본다). 그때는 진전이 있어도, 지금 조각을 커밋하고 끝난 것과 남은 것을 보고하라고 메시지로 보낸다. 남은 것은 그 리포트 뒤에 보낸다(이어 하기마다 요청을 처음부터 센다). 강제 중단은 알림의 1.5배(300)에서 온다. 근거 줄 `OMP budget notice` 의 `soft budget` 이 200 이 아니면 그 수로 견준다.'
  sent_in "(b) waking.md '깨운다' 절" "$(ref_sec "$wk" '깨운다' | joined)" \
    '`깨움 뒤 응답 없음` 이 아니고 `확인` 에서 3600초가 지났으면 다시 깨우기 전에 "1시간 확인" 을 한다.' \
    '그 줄의 agent id 를 바꾸고 새 감시를 건다.' \
    '3. 그 agent 의 감시가 아직 돌면 `TaskStop` 하고, 감시를 `--after <깨움 epoch>` 로 다시 건다. 정체 나이를 그 시각부터 세므로 이미 낡은 흔적으로 곧바로 끝나지 않고, 근거 줄에 깨움 뒤의 응답이 나온다.' \
    '--agent <id> (--path <그 agent 가 쓰는 곳>)... --after <깨움 epoch> --wait --check-min 60 ```'
  sec_is "(b) waking.md 'OMP 의 예산과 파일 감시 불가' 절" "$(ref_sec "$wk" 'OMP 의 예산과 파일 감시 불가')" \
    '- **`OMP budget stop ...`**: 요청 예산의 강제 중단이다. 그 리포트는 `completed` 로 와도 **부분 보고**이니 검수로 넘기지 않는다. 끝난 것과 남은 것을 worktree 의 커밋과 로그로 가른다. "1시간 확인" 1의 진전이 있으면 그 agent 에 남은 것을 이어 하게 하고, 없으면 남은 것을 더 좁은 조각으로 나눠 새 agent 에 보낸다(나누는 법은 `references/harnesses.md` 의 "모델이 같을 때"). 감시로 중단을 먼저 알았으면 그 실행의 완료 알림(`completed` 나 `cancelled`)을 받은 뒤에 이어 하게 하거나 새 agent 를 띄운다.' \
    '- **파일 감시 불가**(`PI_SESSION_FILE` 이 비었다, header 나 session 이 다르다, 하위 기록이 없다): `UNKNOWN` 과 그 이유가 나온다. 다른 하네스의 기록으로 넘기지 않고 `references/harnesses.md` 의 "OMP 의 세션 파일, claim, 비 영구 세션" 대로 대체 근거를 읽는다.' \
    '- 예산 알림, 사용 한도(API 오류 429), 응답 오류(503 등)는 서로 다른 일이다. 예산이나 한도를 올려 풀지 않고, 이미 끝난 명령은 다시 돌리지 않는다.'
  # 사람의 허락이 있어야 멈춘다던 옛 문장, 되풀이를 묶던 옛 말은 어디에도 없다
  got=$(cat "$sk" "$dir"/references/*.md | joined)
  for f in '중단을 허락했을 때만' '이 판정에서 사람에게' 'same-family' '<family>' 'temporary directories and UUIDs are incidental'; do
    case $got in *"$f"*) bad "(b) 옛 글 '$f' 가 남았다" ;; esac
  done
  # (c) harnesses.md: OMP 의 알림, 모델이 같을 때, 세션 파일 절의 멈춤과 깨울 사건
  sec_is "(c) harnesses.md 'OMP 의 알림' 절" "$(ref_sec "$hn" 'OMP 의 알림')" \
    'OMP 는 job 이 끝나면 `Background job <job id> has completed` 로 시작하는 알림을 보낸다. 아래 값은 19.8.9 의 실제 실행과 소스에서 확인했다.' \
    '- **첫 리포트**: `<task-result id="<agent id>" status="..." ...>` 이 들어 있다. **이어 하기 뒤의 리포트**에는 그 표식이 없고, job id 가 `<agent id>-<k>` 이며 끝에 `Agent: agent://<agent id>` 줄이 있다.' \
    '- 리포트가 오면(`status="completed"`, 또는 이어 하기 뒤의 리포트) `references/waking.md` 의 "한 번 판정" 을 한다. 강제 중단도 `completed` 로 오므로 알림만으로는 가를 수 없다. 어느 쪽이든 그 agent 의 감시 job 은 멈춘다.' \
    '- 근거 줄에 `OMP budget stop` 이 있으면 리포트가 아니라 부분 보고이니 `references/waking.md` 의 "OMP 의 예산과 파일 감시 불가" 대로 한다.' \
    '- 그 줄이 `(--after 앞)` 으로 끝나면 이어 하기 전에 이미 처리한 중단이니 온전한 리포트다.' \
    '- 판정이 `UNKNOWN` 이면 그 줄이 나올 수 없으니 아래 "OMP 의 세션 파일, claim, 비 영구 세션" 대로 `history://<agent id>` 를 읽어 가른다.' \
    '- `status="cancelled"` 가 네가 멈춘 agent 의 것이면 정보로만 읽는다. 네가 멈추지 않은 `cancelled` 와 `failed (exit <n>)` 는 리포트가 아니니, "한 번 판정" 을 해 `references/waking.md` 의 "감시가 끝났다" 표대로 한다. 단 알림 본문에 `Soft request budget exceeded` 가 있으면 예산의 강제 중단이니 `OMP budget stop` 줄이 있을 때와 같게 한다.' \
    '- `<handed-off-jobs>` 의 job 은 이제 네 것이다. 리포트의 근거가 될 실행이면 `wait` 로 끝을 받고, 아니면 `proc://<job id>/kill` 로 멈춘다.' \
    '- 알림의 job 이 감시면 그 본문이 감시의 출력이다. `references/waking.md` 의 "감시가 끝났다" 대로 한다.'
  sent_in "(c) harnesses.md '모델' 절" "$(ref_sec "$hn" '모델' | joined)" \
    'OMP 의 `task` 도구에는 `model` 인자가 보일 때만 준다. 보이지 않으면 고를 모델이 하나뿐이니 `모델` 줄의 모든 칸에 같은 값을 적는다.'
  sec_is "(c) harnesses.md '모델이 같을 때' 절" "$(ref_sec "$hn" '모델이 같을 때')" \
    '상태 블록의 `모델` 줄에서 다음 등급의 그 칸(grilling, 리뷰, 구현) 모델이 지금 보낸 것과 같으면, 등급을 올려도 같은 모델이 같은 계약을 다시 받을 뿐이다. 스킬 본문과 references 가 한 칸 올리라고 하는 자리마다 올리는 대신 **계약을 더 좁은 조각으로 나눠** 새 agent 에 보낸다.' \
    '1. 남은 할 일을 완료 기준 하나나 시험 하나로 끝을 가를 수 있는 조각으로 나눈다. 앞 시도가 막힌 판단이 있으면 네가 정해 그 조각에 적는다.' \
    '2. 조각 하나를 새 agent 에 보낸다. 이어 하기 줄의 `Your request` 에는 그 조각만, `Failed premise` 에는 실패한 전제를 적는다. worktree, 브랜치, PR 은 그대로 잇는다.' \
    '3. 그 조각의 리포트를 받은 뒤 다음 조각을 보낸다. 조각이 모두 끝나면 7단계로 간다.' \
    '나눠 보낸 것은 `올림` 한 번으로 센다. 모든 등급의 모델이 같은 하네스에서 "가장 높은 등급이다" 는 나눠 보낸 뒤에만 참이다: 아직 나누지 않았으면 사람에게 넘기기 전에 먼저 나눠 보낸다.'
  sent_in "(c) harnesses.md 'OMP 의 세션 파일, claim, 비 영구 세션' 절" "$(ref_sec "$hn" 'OMP 의 세션 파일, claim, 비 영구 세션' | joined)" \
    '`in-flight.sh` 는 어떤 판정에서도 agent 를 멈추지 않는다. 멈출지는 `references/waking.md` 의 "1시간 확인" 을 한 네가 정한다.' \
    '`completed` 를 온전한 리포트로 받기 전에 `history://<agent id>` 에서 `Request budget crossed` 를 찾는다.' \
    '마지막 `[irc]` 줄(네가 보낸 메시지) 뒤에 있거나, `[irc]` 줄 없이 있으면 강제 중단이니 부분 보고로 다룬다(`references/waking.md` 의 "OMP 의 예산과 파일 감시 불가").' \
    '감시 대신 `sleep 3600 &` 을 걸어 그 끝을 1시간 확인의 깨울 사건으로 쓴다.'
  # (d) setup.md 의 라벨 질문, reporting.md 의 판단과 근거
  sec_is "(d) setup.md '라벨과 범위 질의 준비' 절" "$(ref_sec "$dir/references/setup.md" '라벨과 범위 질의 준비')" \
    '범위와 저장소가 정해지면 claim, 이슈, 라벨, agent 를 만들기 전에 읽기 전용 준비 확인을 한다. `--labels` 에는 저장소 문서가 정한 실제 라벨 이름 셋을 준다. 없으면 뺀다(기본 이름으로 확인한다).' \
    '```sh bash "${CLAUDE_SKILL_DIR}/scripts/preflight.sh" --repo <owner>/<repo> (--map <M> | --query '\''<조건>'\'') [--labels <triage>,<agent>,<human>] ```' \
    '- 마지막 줄이 `PREFLIGHT OK` 면 진행한다.' \
    '- `저장소에 없는 label: <이름>, ...` 이 나오면 어떤 쓰기도 하기 전에 `AskUserQuestion` 으로 그 이름을 들어 묻는다: 만든다 / 이미 있는 다른 라벨을 쓴다 / 멈춘다. `판단 위임` 중에도 묻는다. 사람의 답 없이 라벨을 만들지 않는다. "만든다" 면 `gh label create <이름> --repo <owner>/<repo>` 로 만들고, "다른 라벨" 이면 그 이름을 `--labels` 로 주고 상태 블록의 `라벨` 에 적는다. 그다음 준비 확인을 다시 돌려 `PREFLIGHT OK` 를 본다.' \
    '- `읽지 못했다`(권한, 네트워크), 없는 map, 지원하지 않는 query 는 보고하고 그 플로우를 중단한다.' \
    '숫자 및 따옴표를 붙인 숫자 query는 direct issue 조회로 검증하며, 일반 검색의 0건은 실패로 오인하지 않는다.'
  sent_in "(d) reporting.md '보고 항목' 절" "$(ref_sec "$dir/references/reporting.md" '보고 항목' | joined)" \
    '1시간 확인을 한 서브에이전트마다 판단과 근거(판정 줄, 새 커밋, 새로 초록이 된 시험, 고른 처리)'
  # (e) 세 지시문: Waiting 줄의 OMP 갈래, Output 줄 다음의 OMP only 줄(바이트가 같다). implement-brief 의 되풀이, 예산 알림
  line='- **OMP only**: run a shell test as `/bin/bash <script>`; plain `bash <script>` runs inside OMP'\''s embedded shell. When `edit` fails twice in a row on the same file, read that file again before the third try and change the method: a smaller edit, or `write` with the whole file.'
  for f in grill-brief.md implement-brief.md review-brief.md; do
    sent_in "(e) $f 의 Waiting 줄" "$(grep -F -- '- **Waiting**:' "$dir/references/$f" || true)" \
      'Do not detach it with `nohup`, `setsid`, `( ... & )` or, outside OMP, `&`: the harness cannot tell when a detached run ends.' \
      'In OMP a turn you end is your report: stay in the turn and call the `wait` tool until none of your jobs is running, and stop a job by writing empty `content` to `proc://<id>/kill`.' \
      'In OMP, if you have no Skill tool, read `skill://<name>` wherever this brief says to call the Skill tool, follow what it says, and stop and report only if that read fails.' \
      'In OMP, if you have no `task` tool, a Helpers line in this brief does not apply to you.'
    [ "$(awk '/^- \*\*Output\*\*: / { getline; print; exit }' "$dir/references/$f")" = "$line" ] || bad "(e) $f 의 Output 줄 다음이 OMP only 줄 통째가 아니다"
  done
  grep -qxF -- '- **Attack the premise**: if two fixes that rest on the same premise fail the same check, write that premise down and test it directly before a third fix. Count failures per call. A call is the tool and all its arguments except the intent `i` and `timeout`; for `edit` and `write` it is the file they change, whatever the content and the failure text. The same failure is the same kind and body, apart from values that change on every run (durations, timestamps, UUIDs, pids, random temporary names); every other path and the pass/fail counts are part of the failure. Only a success or a different failure of that same call restarts its count; results of other calls do not. At two consecutive same failures of one call run a direct premise experiment. At three, make no more implementation edits: report NONCONVERGENT with the call, the failure, the log, and the preserved diff. Wall-clock time, assistant message count, token/request totals, no output-only files, and not-yet-green alone are not nonconvergence.' "$dir/references/implement-brief.md" \
    || bad "(e) implement-brief 에 Attack the premise 줄이 통째로 없다"
  grep -qxF -- '- **Budget notice (OMP)**: when a message starts with `[budget notice]`, start no new slice. Commit what is green, then report what is done and what is left.' "$dir/references/implement-brief.md" \
    || bad "(e) implement-brief 에 예산 알림 줄이 통째로 없다"
}
# 계약서의 자리, 인계, 멈춤(#128): 규칙 문장은 문장 전체를 그 절 안에서만 본다(줄바꿈은 한 칸으로 잇는다).
skill_step() { awk -v h="^## $2\\\\. " '/^## / { f = ($0 ~ h); n = 0; next } f && (n || NF) { n = 1; print }' "$1" | joined; }  # <SKILL.md> <단계 번호> -- 그 단계 본문(앞 빈 줄 없이)
case_deferred_work_static() {
  local dir=$DOCS sk ri rp ct blk
  sk=$dir/SKILL.md ri=$dir/references/run-issues.md rp=$dir/references/reporting.md ct=$dir/references/contract.md
  local defer=(
    '**미룬 일**은 네가 하기로 정했는데 지금 하지 않는 일 가운데, 그 일을 할 열린 이슈의 본문에 아직 없는 것이다. 사건(이슈 닫힘, 착륙, 배포, 답)을 기다리는 일과, 다른 이슈의 할 일이나 완료 기준을 바꾸는 일이 전형이다. `minor` 후속 메모와 경계 메모(할지 정하지 않았다), 계약서에 적힌 다음 PR, 진행 목록의 순서, 사람에게 물을 질문, 한 번뿐인 공용화 후보, 이 실행이 이미 구현을 보낸 이슈의 계약을 고치는 일(지금 고쳐 그 구현자에게 보낸다)은 미룬 일이 아니다.'
    '정한 그 자리에서, 다음 행동으로 가기 전에 적는다. 착륙을 기다리지 않는다. 대화, 상태 블록, 메모리에 적은 것은 적은 것이 아니다.'
    '받는 저장소가 공개(`gh repo view <o>/<r> --json visibility`)면 거기 남기는 글 전부(새 이슈, 본문, 선행 줄, 댓글)에 비공개 저장소나 사내의 이름, 주소, 내용을 적지 않는다. 할 일이나 깨울 사건이 그것을 말해야 하면 받는 이슈를 그 비공개 저장소에서 고르거나 낸다. 그 일을 정한 곳의 링크만 걸리면 링크를 뺀다.'
    '1. **받는 이슈를 고른다**: 그 일이 할 일이나 완료 기준에 들어갈 이슈이고, 기다리는 사건 뒤에도 열려 있을 이슈다. 이 실행이 이미 구현을 보낸 이슈, 열린 PR 로 닫힐 이슈, 지도 이슈는 고르지 않는다. 진행 목록의 `grilling`, `사람 답`, `구현 대기` 이슈는 골라도 된다(`구현 대기` 면 적은 뒤 1단계 갈래를 다시 나눈다). 저장소와 담당은 가리지 않는다. 없으면 그 일을 할 저장소에 위 "실행 중에 낸 이슈를 넣는다" 의 낸 직후 1~5항대로 낸다(1항에서 같은 할 일의 이슈를 찾으면 그것이 받는 이슈다). 새 이슈의 본문은 3의 `## 미룬 일` 절과 완료 기준이고, 선행은 4대로 건다. 깨울 사건이 남은 이슈는 그 5항에서 막힌 것으로 친다. 결함이 아니면 `bug` 라벨을 붙이지 않고, 그 저장소에 없는 라벨은 만들지 않고 뺀다. 저장소와 사용자의 이슈 규칙(예: 사내/사외 분리)이 이 절보다 앞선다.'
    '2. **쥔 세션을 본다**: 그 저장소의 체크아웃 안에서 `in-flight.sh` 를 돌린다(체크아웃이 없으면 건너뛴다). 다른 세션이 쥔 `BUSY`, `MAYBE` 면 본문을 고치지 않고 3의 글을 이슈 댓글로 남기고 그 세션에 `SendMessage` 로 알리고 끝낸다(4는 하지 않는다).'
    '3. **본문에 적는다**: 쓰기 직전에 본문을 다시 읽어, 4의 선행 줄과 `## 미룬 일` 항목 말고는 그 글에 덧붙이기만 한다. 같은 일이 이미 있으면 다시 적지 않는다. 묻지 않고 고친다(사용자 결정 2026-12-30). `## 미룬 일` 절(없으면 본문 끝에 만든다)에 일마다 한 항목으로 할 일, 깨울 사건(기다리는 것이 없으면 `없음`), 그 일을 정한 이슈나 PR 의 링크를 적는다. "착륙 전", "대기 중" 같은 지금 상태는 적지 않는다. 상태는 선행 줄과 링크가 말한다. 본문 수정이 실패하면 같은 글을 댓글로 남기고 끝낸다(4는 하지 않는다). 그 이슈가 진행 목록에 있으면 `references/contract.md` 의 "인계한 이슈" 대로 뺀다.'
    '4. **선행을 건다**: 깨울 사건이 이슈 닫힘이면 그 이슈의 상태를 먼저 읽는다. 이미 닫혔으면 걸지 않는다(`NOT_PLANNED` 면 기다리던 결과가 나오지 않으니 그 일을 3단계대로 다시 정하고 3의 항목을 그 결과로 고친다). 열려 있으면 본문의 선행 줄과 blocked_by 링크를 둘 다 건다. 링크가 실패하면 선행 줄만 남긴다. 선행 줄에는 참조(`#K`, 다른 저장소면 `o/r#K`)만 적는다(할 일을 적으면 그 글의 번호까지 선행으로 읽힌다). `frontier.sh` 는 비어 있지 않은 맨 앞 다섯 줄만 읽는다. 그 안에 `선행: 없음` 이 있으면 그 줄을 바꾸고, 선행 줄이 있으면 그 줄 끝에 `, #K` 를 덧붙이고, 없으면 본문 첫 줄에 새 `선행:` 줄을 넣는다. 걸고 나서 `frontier.sh --repo <o>/<r> --query <N> --anyone` 이 그 이슈를 `BLOCKED` 로 내고 5열에 그 참조가 있는지 본다. 없으면 선행 줄의 자리와 꼴을 한 번 고쳐 본다. 그래도 없으면 그대로 둔다(3의 항목이 남아 있어 1단계가 `references/contract.md` 의 "계약서의 자리" 대로 거른다). 1단계가 본문에서 읽은 남의 선행에 링크를 걸지 않는 것은 그대로다.'
    '5. **이슈로 걸 수 없는 사건**: 배포, 답, 여러 PR 가운데 하나의 착륙, 다른 호스트나 트래커의 일이면 선행 줄과 링크를 쓰지 않고, 3의 항목에 그 사건을 확인할 URL 이나 명령을 적는다. `frontier.sh` 는 이것을 읽지 못해 `READY` 로 내므로 1단계가 `references/contract.md` 의 "계약서의 자리" 대로 거른다.'
    '6. **적지 못하면**: 2, 3대로 댓글로 남긴 것은 적은 것이다. 본문, 댓글, 새 이슈 가운데 어느 것으로도 남기지 못했거나(권한이 없거나 저장소 규칙이 막은 것도 든다) 사람이 멈추라 했으면, 적으려던 글을 `<세션 scratchpad>/orch/` 의 파일로 두고 상태 블록의 `못 적은 미룬 일` 에 이유, 그 경로와 함께 적고, 마지막 보고에 그 글을 싣는다. 그렇게 한 것은 9단계 "끝낸다" 에서 적은 것으로 친다.'
  )
  local report=(
    '닫힌 이슈와 PR, 남은 이슈와 이유(사람이 풀어야 할 것 먼저), 지도 실행의 담당 밖 이슈, 함께 처리한 범위 밖 버그, `위임으로 정한 것`(줄마다 결정과 이슈 링크), `미룬 일`(줄마다 받는 이슈의 링크, 못 적은 것은 이유와 적으려던 글), 정리한 worktree 와 주인 없이 남은 것을 싣는다.'
  )
  exact_block "run-issues.md '미룬 일을 적는다' 절" "$(ref_sec "$ri" '미룬 일을 적는다' | sed '/^$/d')" "${defer[@]}"
  exact_block "reporting.md '마지막 보고' 절" "$(ref_sec "$rp" '마지막 보고' | sed '/^$/d')" "${report[@]}"
  sent_in 'run-issues.md 머리' "$(pre_of "$ri")" \
    'SKILL.md 의 "실행 전반의 원칙" 과 1단계에서 이어진다. 어느 계약서에도 들지 않는 결함의 재현이 있거나, 미룬 일이 생겼거나, 같은 손 절차를 두 번째 하려 할 때 읽는다.'
  sent_in "run-issues.md '실행 중에 낸 이슈를 넣는다' 절" "$(ref_sec "$ri" '실행 중에 낸 이슈를 넣는다' | joined)" \
    '대상: 어느 계약서에도 들지 않는 결함으로 재현(명령과 출력)이 있는 것 -- 네 검수, base 에서도 실패하는 시험, 서브에이전트 리포트의 계약 밖 결함(등급 무관), 이미 병합된 PR 에서 찾은 것 -- 그리고 아래의 도구 이슈와, 미룬 일의 받는 이슈가 없어 내는 이슈.'
  sent_in "reporting.md '범위 안에서 열려 있는 이슈' 절" "$(ref_sec "$rp" '범위 안에서 열려 있는 이슈' | joined)" \
    '선행이나 깨울 사건으로 막혔다고 적기 직전에 그 상태를 다시 읽는다(이슈면 `gh issue view <K> --repo <o>/<r> --json state,stateReason`).' \
    '이미 풀렸으면 막힘으로 적지 않고 1단계 갈래를 나눈다.' \
    '`NOT_PLANNED` 로 닫혔으면 기다리던 결과가 나오지 않으니 그 이슈의 할 일을 3단계대로 다시 정한다.'
  [ "$(item_in "$ct" '^## 계약서의 자리' '^- [*][*]미룬 일이 남았다[*][*]:' | joined)" = '- **미룬 일이 남았다**: 본문에 `## 미룬 일` 제목 줄이 있으면 계약서가 그 일을 아직 담지 않았다. 갈래를 나눌 때와 5단계에서 본문을 고치기 직전에 항목마다 깨울 사건을 본다. 사건이 이슈 닫힘이면 `stateReason` 도 읽어, `NOT_PLANNED` 면 그 할 일을 3단계대로 다시 정하고 항목을 그 결과로 고친다(기다릴 것이 없으면 깨울 사건을 `없음` 으로 바꾸고, 하지 않기로 했으면 항목을 지운다). 아직 일어나지 않은 항목이 있으면 갈래를 나누지 않고 계약서도 쓰지 않으며, 보고에 `깨울 사건 <사건>(본문)` 으로 적는다. 5단계였으면 쓰려던 계약을 초안 댓글로 남긴다. 진행 목록에 있는 이슈면 SKILL.md 1단계의 "기다림에는 깨울 사건이 있어야 한다" 대로 남기거나 뺀다(이슈가 아닌 사건은 진행 목록 밖의 이슈처럼 다룬다). 남긴 이슈는 사건이 일어나면 갈래를 다시 나눈다. 모두 일어났거나 `없음` 이면 `바로 구현` 대신 `바로 계약` 으로 보낸다(결정이 남았으면 `grilling`). ' ] \
    || bad "contract.md '계약서의 자리' 절의 '미룬 일이 남았다' 항목이 기대한 글과 같지 않다"
  [ "$(item_in "$sk" '^## 실행 전반의 원칙' '^- [*][*]미룬 일[*][*]:' | joined)" = '- **미룬 일**: 하기로 정했는데 지금 하지 않는 일은 다음 행동으로 가기 전에 `references/run-issues.md` 의 "미룬 일을 적는다" 대로 받는 이슈에 적는다. ' ] \
    || bad "SKILL.md '실행 전반의 원칙' 절의 미룬 일 불릿이 기대한 글과 같지 않다"
  sent_in "SKILL.md 9단계 '끝낸다' 문단" "$(awk '/^## / { s = /^## 9\./; next } s && /^\*\*끝낸다\*\*/ { f = 1 } f && /^$/ { exit } f' "$sk" | joined)" \
    '**끝낸다**: 진행 목록이 비었고, 지켜볼 PR 이 없고, `frontier.sh` 에 고를 frontier 가 없고, 적지 않은 미룬 일이 없으면 `references/reporting.md` 의 "마지막 보고" 를 하고 멈춘다.'
  blk=$(awk '/^\*\*상태 블록\*\*/ { f = 1; next } f && /^```/ { if (c) exit; c = 1; next } c' "$sk")
  printf '%s\n' "$blk" | grep -xF '못 적은 미룬 일: <일> <이유> <글 경로> | 없음' >/dev/null || bad "상태 블록의 코드 펜스 안에 '못 적은 미룬 일: <일> <이유> <글 경로> | 없음' 줄이 없다"
}
case_contract_handoff_static() {
  local dir=$DOCS sk ct blk got
  local items=(
    '- **선행, 상위**: 막는 이슈, 지도, 설계 문서, ADR, 경계를 맞대는 이슈. 원 본문 맨 앞의 `선행:` 줄은 지우지 않고 유지한다(가능하면 blocked_by 링크도 건다). 풀린 선행은 아래 "선행 줄" 대로 적는다.'
    '- **사실**: 제목 줄을 `## 사실 (<base> <sha> 기준)` 으로 쓴다(위 "계약서가 있다" 가 이 줄을 본다). 바로잡은 경로, 줄 번호, 이름. SHA 가 있어야 어긋남을 알아본다. 주장마다 아래 "사실의 출처" 대로 출처를 붙인다.'
    '- **끝난 것**: 일부만 끝난 이슈면 아래 "끝난 것" 대로 적는다.'
    '- **할 일**: 단계로. 사람이 정한 것은 "사용자 결정(날짜)". 옛 본문의 `## 미룬 일` 항목은 할 일과 완료 기준으로 옮기고 그 절을 지운다.'
    '- **시험**, **PR**: 아래 "시험, PR 항목" 대로 적는다.'
    '- **`규율:`**: 카드 id 마다 그 이슈에서의 뜻 한 줄. 등급 상한은 가벼움 0장 / 보통 1장 이하 / 무거움 이상 3장'
    '  이하다. 카드는 근거이지 결정이 아니다(3단계 분류를 바꾸지 않는다).'
    '- **완료 기준**: 하나씩 확인할 수 있는 것. **범위 밖**과 **경계**.'
  )
  local handoff=(
    '`멈춤 계약` 인 실행과 본문을 고치지 못한 5단계는 계약을 다른 환경(구현할 곳)에 넘기고 이 이슈에서 손을 뗀다. 보고에는 `인계` 로 적는다.'
    '- **`멈춤 계약` 의 frontier**: 1단계 frontier 는 초안 댓글이 없는 `needs-triage` 만이다(PR 없는 `ready-for-agent` 와 이 실행 같은 쪽이 남긴 초안을 다시 고르는 순환을 막는다).'
    '- **`멈춤 계약` 의 5단계**: 게시 전에 아래 "리허설" 대로 한다. 라벨을 옮긴 뒤 아래 "인계한 이슈" 대로 한다. 6단계 이후로 가지 않는다.'
    '- **본문을 고치지 못하면**: `gh issue edit --body-file` 이 0 이 아닌 값으로 끝나면 계약을 초안 댓글(한 줄이 `## 계약서 초안`)로 남기고, 라벨은 옮기지 않고(`needs-triage` 든 `ready-for-agent` 든 그대로 둔다) 아래 "인계한 이슈" 대로 한다.'
    '- **인계한 이슈**: 진행 목록에서 빼고 `--release` 하고, 상태 블록의 `범위에서 뺀 이슈` 에 `#N(인계)` 로 적는다. `멈춤 계약` 과 본문 수정 실패 둘 다 그렇다.'
  )
  local rehearsal=(
    '`멈춤 계약` 이고 계약의 시험 명령을 이 환경에서 돌릴 수 있으면(저장소가 있고, 계약의 시험을 사본에 넣은 뒤 돌린 시험 명령이 exit 127 이 아니면) 게시 전에 리허설한다. 계약을 쓴 쪽이 시험 명령의 오타를 구현 쪽보다 먼저 잡는다.'
    '1. `temp-tree.sh add <사본> origin/<base>` 로 사본을 만들고, 계약의 시험을 넣은 뒤 할 일의 교체를 적용한다.'
    '2. `mutate.sh --file <파일> --from '\''<교체 후>'\'' --to '\''<교체 전>'\'' -- <시험 명령>` 이 `KILLED` 인지 본다(수정 전 빨강, 수정 후 초록). 변이 전에 이미 빨강이면 exit 2(기대값 오류)이고, `SURVIVED` 면 시험이 결정을 지키지 못한다. 둘 다 계약의 시험이나 교체를 고쳐 다시 한다. 단 exit 2 이고 stderr 의 `(exit N)` 이 124 이상이면 기대값 오류가 아니라 시험이 끝까지 돌지 못했다는 뜻이다(아래 `리허설: 못 함`).'
    '3. `temp-tree.sh remove <사본>` 으로 지운다.'
    '돌릴 수 없으면 계약서 시험 항목에 `리허설: 못 함(<이유>)` 를 적는다. 리허설은 쓴 쪽 SHA 에서 돈 결과라 7단계의 증거가 아니다.'
  )
  local draft='- **초안**: 댓글의 어느 한 줄이 줄 끝 공백과 CR 을 떼고 `## 계약서 초안` 과 정확히 같으면 초안이다(첫 줄일 필요 없다). 초안이 둘 이상이면 `createdAt` 이 가장 늦은 것을 쓴다. `grep -x` 는 쓰지 않는다(CRLF 에서 GNU grep 과 ugrep 이 다르게 답한다). 판정 예시(가장 늦은 초안의 본문, 없으면 빈 출력): ```sh gh issue view <N> --repo <o>/<r> --json comments --jq '\''[.comments[] | select(.body | split("\n") | map(sub("\\s+$"; "")) | any(. == "## 계약서 초안"))] | max_by(.createdAt) | .body // empty'\'' ``` '
  sk=$dir/SKILL.md ct=$dir/references/contract.md
  blk=$(awk '/^\*\*상태 블록\*\*/ { f = 1 } f' "$sk")
  # (a) SKILL.md: 0단계 멈춤 불릿, 1단계 frontier 문장과 갈래 행, 5단계 첫 문장과 인계 가리킴, 상태 블록 멈춤 줄
  [ "$(item_in "$sk" '^## 0[.] ' '^- [*][*]멈춤[*][*]:')" = '- **멈춤**: [`references/setup.md`](references/setup.md) 의 "멈춤" 대로 정한다.' ] || bad "(a) 0단계에 '멈춤' 불릿이 기대한 글로 없다"
  sent_in '(a) SKILL.md 1단계' "$(skill_step "$sk" 1)" \
    '`READY` 가운데 `needs-triage` 인 것과, `ready-for-agent` 인데 열린 PR 이 없는 것이 이번 frontier 다(`멈춤 계약` 이면 `references/contract.md` 의 "인계" 대로 거른다).' \
    '| grilling | 결정이 남았거나 본문이 코드와 어긋났을 수 있다. 계약서도 초안 댓글도 없는 `ready-for-agent` | 2단계 |' \
    '| 바로 계약 | 남은 일이 다 정해졌다. 계약서는 없고 초안 댓글이 있는 `ready-for-agent` | 5단계 |' \
    '| 바로 구현 | `ready-for-agent` 이고 계약서(`references/contract.md` 의 "계약서의 자리")의 사실 절이 지금 base 와 맞다(SHA 만 고친다) | 6단계 |' \
    '진행 목록에 있는 이슈, 사람이 범위에서 뺀 이슈, 이 실행이 인계한 이슈는 뺀다.'
  got=$(skill_step "$sk" 5)
  case $got in '본문만 구현 서브에이전트의 **계약서**다(`references/contract.md` 의 "계약서의 자리"). '*) ;; *) bad "(a) 5단계 첫 문장이 '본문만 ... 계약서다' 가 아니다" ;; esac
  sent_in '(a) SKILL.md 5단계' "$got" '`멈춤 계약` 이거나 본문을 고치지 못했으면 `references/contract.md` 의 "인계" 대로 하고 6단계로 가지 않는다.'
  [ "$(printf '%s\n' "$blk" | awk '/^판단 위임 </ { getline; print; exit }')" = '멈춤 <없음 | 계약>' ] || bad "(a) 상태 블록 '판단 위임' 다음 줄이 '멈춤 <없음 | 계약>' 이 아니다"
  printf '%s\n' "$blk" | grep -xF '범위에서 뺀 이슈: #<x>[(인계)] | 없음' >/dev/null || bad "(a) 상태 블록에 '범위에서 뺀 이슈: #<x>[(인계)] | 없음' 줄이 없다"
  case $(joined < "$sk") in *'(댓글은 놓친다)'*) bad "(a) SKILL.md 에 옛 규칙 '(댓글은 놓친다)' 가 남아 있다" ;; esac
  # (b) contract.md '계약서의 자리': 본문만 계약서, 계약서가 있다의 판정, 초안 판정(줄 하나가 정확히 같다, 가장 늦은 것, grep -x 금지), 본문 우선
  got=$(ref_sec "$ct" '계약서의 자리' | joined)
  sent_in "(b) contract.md '계약서의 자리' 절" "$got" \
    '본문만 계약서다(사용자 결정 2026-12-14). 다른 환경이 남긴 계약은 **계약서 초안** 댓글이고, 5단계가 본문으로 옮겨 쓰는 입력일 뿐이다.' \
    '- **계약서가 있다**: 본문에 `## 사실 (` 나 `## 사실(` 로 시작하고 SHA 가 든 제목 줄이 있다. 오케스트레이터가 이슈를 읽어 가른다(`frontier.sh` 는 댓글을 받아 오지 않는다).' \
    '판정 예시는 `gh issue view <N> --repo <o>/<r> --json body --jq '\''.body | split("\n") | any(test("^## 사실 ?\\(.*\\b[0-9a-f]{7,40}\\b"))'\''` 가 `true` 를 내는지 본다.' \
    '- **어긋나면**: 본문과 댓글이 어긋나면 본문이 이긴다. 5단계는 초안의 사실 절을 지금 base 에 다시 대조한 뒤 본문으로 옮겨 쓴다.'
  # 초안 항목은 통째로(판정 예시의 머리와 jq 한 줄 전체까지)
  [ "$(item_in "$ct" '^## 계약서의 자리' '^- [*][*]초안[*][*]:' | joined)" = "$draft" ] || bad "(b) contract.md '계약서의 자리' 절의 초안 항목이 기대한 글과 같지 않다"
  # (c) contract.md '본문에 담는 것' 절은 통째로(옮긴 항목, 사실 제목 줄의 꼴, 끝난 것과 선행 줄 가리킴)
  exact_block "(c) contract.md '본문에 담는 것' 절" "$(ref_sec "$ct" '본문에 담는 것' | sed '/^$/d')" "${items[@]}"
  # (d) contract.md '인계' 절은 통째로: 멈춤 계약의 frontier 거르기, 5단계, 본문 수정 실패 경로(라벨은 옮기지 않는다), 인계한 이슈의 자리
  exact_block "(d) contract.md '인계' 절" "$(ref_sec "$ct" '인계' | sed '/^$/d')" "${handoff[@]}"
  # (e) contract.md '리허설' 절은 통째로: 조건(사본에 시험을 넣은 뒤의 exit 127), 기존 도구로 하는 방법, 다시 하기, 지우기, 못 할 때, 7단계 증거가 아니다
  exact_block "(e) contract.md '리허설' 절" "$(ref_sec "$ct" '리허설' | sed '/^$/d')" "${rehearsal[@]}"
  # (f) contract.md '끝난 것', '선행 줄'(해소 꼴과 쓰지 않는 꼴)
  sent_in "(f) contract.md '끝난 것' 절" "$(ref_sec "$ct" '끝난 것' | joined)" \
    '일부만 끝난 이슈는 계약서에 **끝난 것** 절을 둔다. 항목마다 무엇, 결과가 보이는 URL 이나 읽기 전용 확인 명령과 그 출력 요지, 확인 날짜를 적는다.' \
    '5단계가 직접 확인한 것만 적고 확인 못 한 것은 할 일에 남긴다. 남은 것은 기존 `할 일` 이다(새 칸 없음). 완료 기준에는 `[x] (끝남: <근거>)` 로 적는다.'
  sent_in "(f) contract.md '선행 줄' 절" "$(ref_sec "$ct" '선행 줄' | joined)" \
    '풀린 `선행:` 줄은 지우지 않고 같은 줄 끝에 ` -- 해소(<YYYY-MM-DD> 닫힘 확인)` 를 덧붙인다. 덧붙이는 글에 `#` 을 쓰지 않고, 새 줄을 넣지 않으며, 선행 줄은 맨 앞 5줄 안에 둔다.' \
    '풀렸는지는 트래커 상태 하나로 가른다(`frontier.sh` 는 이 줄의 번호를 그대로 읽고 닫힌 이슈를 풀림으로 본다).' \
    '다음 꼴은 쓰지 않는다: 덧붙인 글의 `PR #12` 같은 번호(선행으로 읽힌다), `docs/a.md#5` 같은 경로 조각(저장소 참조로 읽혀 조회가 실패한다), `[해소] 선행:` 이나 `- [x] 선행:` 처럼 글자가 든 접두(선행 줄로 보지 않아 번호가 통째로 빠진다), `선행(해소):`, 체크박스, 선행 줄 앞이나 사이에 넣은 새 줄(뒤 선행 줄이 5줄 창 밖으로 밀린다).'
  # (g) setup.md 머리와 '멈춤' 값
  sent_in '(g) setup.md 머리' "$(pre_of "$dir/references/setup.md")" \
    'SKILL.md 0단계에서 라벨을 확인하고 모양 규칙, 사본 준비, 멈춤 값을 정할 때 읽는다. 정한 값은 상태 블록의 `모양`, `사본` 칸과 `멈춤` 줄에 적는다.'
  sent_in "(g) setup.md '멈춤' 절" "$(ref_sec "$dir/references/setup.md" '멈춤' | joined)" \
    '사람이 이번 실행을 계약까지만 하라고 하면 `계약`, 아니면 `없음` 이다. `계약` 이면 1단계와 5단계가 `references/contract.md` 의 "인계" 대로 한다.'
  # (h) 두 지시문: 계약서 줄 안에서 본문 우선
  sent_in '(h) implement-brief 계약서 줄' "$(grep -F -- '- The issue body is your **contract**.' "$dir/references/implement-brief.md" || true)" 'If a comment disagrees with the body, the body wins.'
  sent_in '(h) review-brief 계약서 줄' "$(grep -F -- '- **The contract** is the issue body:' "$dir/references/review-brief.md" || true)" 'If a comment disagrees with the body, the body wins.'
}

# 계약서의 사실 출처와 게시 전 대조(#153): 두 절은 통째로 같아야 하고, 5단계의 가리킴은 문장 전체로 본다.
case_fact_source_static() {
  local dir=$DOCS sk ct
  sk=$dir/SKILL.md ct=$dir/references/contract.md
  local fact_items=(
    '사실 절에는 네가 직접 읽거나 돌려서 확인한 것만 적는다. 경로, 버전, SHA, 숫자, 상태를 말하는 주장마다 출처를 붙인다. 출처가 없으면 사실 절에 넣지 않는다.'
    '- `[읽음 <path>[:<줄>]]`: 그 파일을 직접 읽었다. 다른 저장소의 파일이면 저장소 이름도 적는다.'
    '- `[읽음 <URL 또는 이슈 번호>]`: 이슈, PR, API 에서 직접 읽었다.'
    '- `[실행 <명령>]`: 그 명령을 직접 돌려 출력을 보았다. 돌리지 않은 명령은 적지 않는다.'
    '- 서브에이전트의 리포트, 초안 댓글, 이슈의 옛 본문, 다른 문서가 말한 것은 주장이다. 거기 붙은 `[실행]`, `[읽음 file:line]` 은 그것을 쓴 쪽의 출처다. 원본을 직접 읽거나 읽기 전용 명령을 돌린 뒤에 네 출처로 적는다. SKILL.md 3단계에서 이미 직접 확인한 것은 그 출처를 그대로 쓴다.'
    '- `[추론]` 은 사실 절에 두지 않는다. 확인할 수 있으면 확인해서 사실로 적고, 확인할 수 없으면 할 일의 확인 항목이나 사람에게 물을 질문으로 옮긴다. 확인하지 않은 값을 짐작으로 채우지 않는다.'
    '- 사용자 결정과 선호는 `사용자 결정(날짜)` 로 적고 출처를 붙이지 않아도 된다. 버전이나 상태를 말하는 줄은 이 예외에 들지 않는다.'
  )
  local gate_items=(
    '계약서를 다 쓴 뒤 본문(본문을 고치지 못하면 초안 댓글)을 게시하기 직전에 한다. 마치기 전에는 라벨을 `ready-for-agent` 로 옮기지 않는다. 걸린 것은 고치고 1부터 다시 한다.'
    '1. 사실 절을 한 줄씩 보아 출처 없는 주장과 `[추론]` 이 없는지 본다.'
    '2. `git fetch origin <base>` 뒤 `git rev-parse origin/<base>` 가 사실 절 제목 줄의 SHA 와 같은지 본다. 다르면 `git diff --stat <제목 줄의 SHA> origin/<base>` 에 나온 파일에 기대는 사실을 다시 읽고 SHA 를 고친다.'
    '3. 버전은 그 SHA 의 파일에서 다시 읽는다(`git show <sha>:<버전 파일>`). 이슈, PR 의 현재 상태도 트래커에서 다시 읽는다. 기억, 변경 이력, 다른 이슈에서 옮긴 값을 쓰지 않는다.'
    '4. 사실 절에 적은 버전과 상태, 그리고 결정, 할 일, 시험, PR, 완료 기준에 적은 버전과 SHA 가 2, 3에서 읽은 값과 맞는지 본다.'
  )
  exact_block "계약서 '사실의 출처' 절" "$(ref_sec "$ct" '사실의 출처' | sed '/^$/d')" "${fact_items[@]}"
  exact_block "계약서 '게시 전 대조' 절" "$(ref_sec "$ct" '게시 전 대조' | sed '/^$/d')" "${gate_items[@]}"
  sent_in "SKILL.md 5단계" "$(skill_step "$sk" 5)" \
    '본문에 담는 항목은 `contract.md` 의 "본문에 담는 것" 대로 적고, 게시 직전에 그 "게시 전 대조" 를 한다.'
}

# ---- 정적 검사 ----
# 길이 확인 없이 펼친 배열("${a[@]}", ${a[*]}, ${a[@]:1})이 없어야 한다. bash 4.3 이하는 set -u 아래 빈 배열 펼침에서 죽는다.
# 안전한 꼴: ${a[@]+"${a[@]}"}, ${a[*]+${a[*]}}, ${#a[@]}, ${!a[@]}.
# 예외 "파일:줄에 든 글": 바로 앞에서 길이를 확인하는 자리. 줄 내용으로 매칭한다.
STATIC_ALLOW=(
  'wait-prs.sh:printf '\''%s\n'\'' "${events[@]}"'   # `if [ ${#events[@]} -gt 0 ]` 안에서만 펼친다
)
# find_unguarded <파일> -- 길이 확인 없이 펼친 줄을 "줄번호:내용" 으로 낸다(주석 줄 제외).
find_unguarded() {
  grep -n -v '^[[:space:]]*#' "$1" \
    | sed -E 's/\$\{([A-Za-z_][A-Za-z_0-9]*)\[[@*]\]\+"\$\{\1\[[@*]\]\}"\}//g; s/\$\{([A-Za-z_][A-Za-z_0-9]*)\[\*\]\+\$\{\1\[\*\]\}\}//g' \
    | grep -E '\$\{[A-Za-z_][A-Za-z_0-9]*\[[@*]\][^}]*\}' || true
}
case_static_empty_array() {
  local f line a ok
  for f in "$WAIT" "$FLIGHT" "$SCRIPTS/land.sh" "$SCRIPTS/pr-check.sh"; do
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      ok=0
      for a in "${STATIC_ALLOW[@]}"; do
        [ "${a%%:*}" = "$(basename "$f")" ] && case $line in *"${a#*:}"*) ok=1 ;; esac
      done
      [ $ok = 1 ] || bad "$(basename "$f"): 길이 확인 없이 펼친 배열: $line"
    done <<<"$(find_unguarded "$f")"
  done
}
# bash 3.2 는 뒤로 띄운 것이 아직 없으면 기본값을 붙인 $! 펼침에서도 unbound variable 로 죽는다. `set +u` 로 감싼 "$!" 를 쓴다.
find_bang_default() { grep -n -v '^[[:space:]]*#' "$1" | grep -E '\$\{!:?[-+=?]' || true; } # <파일> -> "줄번호:내용"
case_static_bang_default() {
  local f line n=0
  while IFS= read -r f; do
    n=$((n + 1))
    while IFS= read -r line; do
      [ -z "$line" ] || bad "${f##*/}: 기본값을 붙인 \$! 펼침(set +u 로 감싼 \"\$!\" 로 쓴다): $line"
    done <<<"$(find_bang_default "$f")"
  done <<<"$(all_scripts)"
  [ "$n" -ge 10 ] || bad "scripts/*.sh 를 $n 개만 보았다"
}
case_static_bang_default_detects() { # 검사 자체의 시험
  local t=$TMP/bang.sh r b='${!'
  printf '%s\n' "x=${b}-}" "y=\"a ${b}:-0}\"" "z=${b}+x}" > "$t"
  r=$(find_bang_default "$t" | wc -l); [ "$r" = 3 ] || bad "세 줄을 잡아야 하는데 $r"
  printf '%s\n' 'x=$!' "for k in \"${b}a[@]}\"; do" "y=${b}name}" "# ${b}-}" > "$t"
  r=$(find_bang_default "$t" | wc -l); [ "$r" = 0 ] || bad "안전한 꼴을 놓아줘야 하는데 $r 줄을 잡았다"
}
case_static_detects() { # 검사 자체의 시험: 실제 검사(find_unguarded)가 풀어 쓴 꼴은 잡고 안전한 꼴은 놓아준다
  local t=$TMP/probe.sh r
  printf '%s\n' 'x=("${a[@]}")' 'y=${b[*]}' 'z=${c[@]:1}' > "$t"
  r=$(find_unguarded "$t" | wc -l)
  [ "$r" = 3 ] || bad "unguarded 세 줄을 잡아야 하는데 $r"
  printf '%s\n' 'x=(${a[@]+"${a[@]}"})' 'echo ${#a[@]} ${!a[@]} ${b[*]+${b[*]}}' '# "${c[@]}"' > "$t"
  r=$(find_unguarded "$t" | wc -l)
  [ "$r" = 0 ] || bad "안전한 꼴을 놓아줘야 하는데 $r 줄을 잡았다"
}

# `set -o pipefail` 아래에서 파이프 뒤의 grep -q 는 첫 일치에서 끝나 앞 명령이 SIGPIPE 로 죽고, 일치가 있어도 파이프라인이 진다.
# GNU grep 은 출력이 /dev/null 이어도 파이프 입력을 끝까지 읽는다.
# find_pipe_grep_q <파일> -- 파이프 뒤의 grep(egrep, fgrep, 앞의 {, (, if, !, command, 환경 대입 포함)이 -q 를 받는 줄을 "줄번호:내용" 으로 낸다.
# -q 는 그 grep 의 인자(다음 |, ;, &, 괄호 앞까지) 어디에 있어도 잡는다. `\` 와 줄 끝 `|` 로 이어지는 줄은 이어 본다(주석 줄 제외).
find_pipe_grep_q() {
  perl -e '
    my $word = qr/(?:\x27[^\x27]*\x27|"(?:\\.|[^"\\])*"|\\.|[^\s\x27"|&;()<>])+/;
    my ($buf, $start) = ("", 0);
    while (my $line = <>) {
      chomp $line;
      next if $buf eq "" && $line =~ /^\s*#/;
      $start = $. if $buf eq "";
      $buf .= $line;
      next if $buf =~ s/\\$// || $buf =~ /(?<!\|)\|&?\s*$/;
      LINE: while ($buf =~ /(?<!\|)\|&?\s*(?:(?:\{|\(|!|if\b|command\b|[A-Za-z_]\w*=\S*)\s*)*[ef]?grep(?![\w-])/g) {
        my $after = pos $buf;
        while ($buf =~ /\G\s*(?:\d*[<>]+&?\s*$word|($word))/gc) {
          next unless defined $1;
          last if $1 eq "--";
          if ($1 =~ /^(?:-[A-Za-z]*q[A-Za-z]*|--quiet|--silent)$/) { print "$start:$buf\n"; last LINE }
        }
        pos($buf) = $after;
      }
      $buf = "";
    }' "$1"
}
case_static_pipe_grep_q() {
  local f line n=0
  while IFS= read -r f; do
    n=$((n + 1))
    while IFS= read -r line; do
      [ -z "$line" ] || bad "${f##*/}: 파이프 뒤의 grep -q(grep ... >/dev/null 로 쓴다): $line"
    done <<<"$(find_pipe_grep_q "$f")"
  done <<<"$(all_scripts)"
  [ "$n" -ge 10 ] || bad "scripts/*.sh 를 $n 개만 보았다"
}
case_static_pipe_grep_q_detects() { # 검사 자체의 시험
  local t=$TMP/pipe-probe.sh g=grep r
  printf '%s\n' "a | $g -q x" "a | $g -qF x f" "a | $g -F -q x" "a | $g -E --quiet x" "a |& LC_ALL=C $g -xq x" \
    "a \\" "  | $g -qxF x" "a |" "  $g -q x" "! printf x | $g -iqE x" \
    "a | $g x -q" "a | $g -e x -q" "a | $g -m 1 -q x" "a | $g 'b|c' -q" "a | $g -q>/dev/null x" "a | e$g -q x" "a | f$g -q x" \
    "a | command $g -q x" "a | { $g -q x; }" "a | ($g -q x)" "a | if $g -q x; then :; fi" "a | ! $g -q x" > "$t"
  r=$(find_pipe_grep_q "$t" | wc -l)
  [ "$r" = 20 ] || bad "파이프 뒤 grep -q 스무 곳을 잡아야 하는데 $r"
  printf '%s\n' "$g -q x f" "a || $g -q x f" "a ||" "  $g -q x f" "a | $g x >/dev/null" "a | $g -F -- -x >/dev/null" \
    "# a | $g -q x" "a | $g -c x; $g -q y f" \
    "a | $g -c x && $g -q y f" "a | $g x | sort -q" "a | $g -F -- -q" "a | $g -F 'b -q c'" "a | $g x 2>&1" "a | { $g x; } >/dev/null" \
    "a | p$g -q x" "a | $g-wrapper -q x" > "$t"
  r=$(find_pipe_grep_q "$t" | wc -l)
  [ "$r" = 0 ] || bad "안전한 꼴을 놓아줘야 하는데 $r 줄을 잡았다"
}

# OMP 내장 셸은 `bash x.sh` 를 제 안에서 돌리고 $$ 에 2^30 이상의 가상 pid 를 준다(PATH 스텁과 ps, /proc 이 통하지 않는다).
# 그래서 스크립트마다 헤더 바로 뒤 첫 실행 줄에서 진짜 bash 로 바뀐다. MUTATE 면 변이한 사본을 본다.
REAL_BASH_GUARD='[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0" "$@"'
first_code_line() { grep -v -m 1 -E '^[[:space:]]*(#|$)' "$1"; }  # <스크립트>
all_scripts() { local f m; for f in "$SCRIPTS"/*.sh; do m=$(dirname "$FLIGHT")/${f##*/}; if [ -f "$m" ]; then echo "$m"; else echo "$f"; fi; done; }
has_real_bash_guard() { [ "$(first_code_line "$1")" = "$REAL_BASH_GUARD" ]; }  # <스크립트>
case_static_real_bash() {
  local f n=0
  while IFS= read -r f; do
    n=$((n + 1))
    has_real_bash_guard "$f" || bad "${f##*/}: 첫 실행 줄이 진짜 bash 가드가 아니다: '$(first_code_line "$f")'"
  done <<<"$(all_scripts)"
  [ "$n" -ge 9 ] || bad "scripts/*.sh 를 $n 개만 보았다"
}
case_static_real_bash_detects() { # 검사 자체의 시험: 비슷하지만 틀린 줄과 자리를 잡고, 옳은 줄은 놓아준다
  local t=$TMP/guard-probe.sh g
  printf '%s\n' '#!/usr/bin/env bash' '# 머리말' '' "$REAL_BASH_GUARD" 'set -u' > "$t"
  has_real_bash_guard "$t" || bad "옳은 가드를 놓아줘야 한다"
  for g in '[ "$$" -lt 1073741823 ] || exec /usr/bin/env bash "$0" "$@"' '[ "$$" -gt 1073741824 ] || exec /usr/bin/env bash "$0" "$@"' \
    '[ "$$" -lt 1073741824 ] && exec /usr/bin/env bash "$0" "$@"' '[ "$$" -lt 1073741824 ] || exec bash "$0" "$@"' \
    '[ "$$" -lt 1073741824 ] || /usr/bin/env bash "$0" "$@"' '[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0" $@' \
    '[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0"' "# $REAL_BASH_GUARD" "set -u"$'\n'"$REAL_BASH_GUARD" ''; do
    printf '%s\n' '#!/usr/bin/env bash' '# 머리말' "$g" 'echo x' > "$t"
    ! has_real_bash_guard "$t" || bad "틀린 첫 줄을 잡지 못했다: '$g'"
  done
}

# 가상 pid 는 흉내 낼 수 없으니 가드의 문턱을 바꾼 사본으로 재실행을 본다: 문턱은 처음 볼 때 0(어느 pid 든 다시 실행), 그 뒤로는 원래 값이다.
# 본 횟수는 $STUB_DATA/guard_seen 의 줄 수다.
guard_fires_once() { # <스크립트> <사본>
  printf '%s\n' 'echo x >> "$1"' 'if [ "$(wc -l < "$1")" -gt 1 ]; then echo 1073741824; else echo 0; fi' > "$TMP/threshold.sh"
  rm -f "$STUB_DATA/guard_seen"
  T="\$(sh '$TMP/threshold.sh' '$STUB_DATA/guard_seen')" perl -pe 's/ 1073741824 / $ENV{T} / if /^\[ "\$\$" -lt 1073741824 \] /' "$1" > "$2"
}
expect_reran_once() { local n; n=$(cat "$STUB_DATA/guard_seen" 2>/dev/null | wc -l); [ "$n" -eq 2 ] || bad "가드를 두 번(재실행 앞뒤) 보아야 하는데 $n 번"; }
case_guard_keeps_call() { # via -- 빈 인자, 공백, 글롭 글자, stdin, exit code 가 재실행 뒤에도 그대로다
  { echo '#!/usr/bin/env bash'; first_code_line "$FLIGHT"; printf '%s\n' 'printf "[%s]" "$#" "$@"; echo' 'cat' 'exit 7'; } > "$TMP/probe-src.sh"
  guard_fires_once "$TMP/probe-src.sh" "$TMP/probe.sh"
  printf 'printf "in 1\\nin 2\\n" | bash "%s" "" "a  b" "*" -x\n' "$TMP/probe.sh" > "$TMP/probe-call.sh"
  run_script "$1" "$TMP/probe-call.sh"
  expect_rc 7; expect_err_empty; expect_out $'[4][][a  b][*][-x]\nin 1\nin 2'
  expect_reran_once
}
case_guard_keeps_help() { # -h 는 가드가 없는 사본(수정 전)과 바이트까지 같고, 재실행해도 같다
  local f n=0 plain=$TMP/plain.sh
  while IFS= read -r f; do
    grep -q '^usage()' "$f" || continue
    n=$((n + 1))
    grep -vxF -- "$REAL_BASH_GUARD" "$f" > "$plain"
    run_script native "$plain" -h; expect_rc 0; [ -n "$OUT" ] || bad "${f##*/} -h 가 비었다"
    cp "$TMP/so" "$TMP/plain.out"
    run_script native "$f" -h; expect_rc 0; cmp -s "$TMP/so" "$TMP/plain.out" || bad "${f##*/} -h 가 가드 때문에 달라졌다"
    guard_fires_once "$f" "$TMP/rerun.sh"
    run_script native "$TMP/rerun.sh" -h; expect_rc 0; cmp -s "$TMP/so" "$TMP/plain.out" || bad "${f##*/} -h 가 재실행 뒤 달라졌다"
    expect_reran_once
  done <<<"$(all_scripts)"
  [ "$n" -ge 7 ] || bad "-h 를 내는 스크립트를 $n 개만 보았다"
}

# land.sh 의 BLOCKED 줄(이유)마다 references/landing-results.md 의 착륙 결과 표에 다음 행동을 적은 행이 있다. 이유를 변수와 괄호에서 끊은 조각 가운데
# 10바이트 이상인 것이 모두 한 행의 결과 칸(첫 칸)에 글자 그대로 있어야 한다.
blocked_keys() { # <이유> -> 조각(한 줄에 하나)
  printf '%s\n' "$1" | LC_ALL=C awk '{
    gsub(/\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*|[()]/, "\n"); n = split($0, seg, "\n")
    for (i = 1; i <= n; i++) { s = seg[i]; sub(/^[ :,]+/, "", s); sub(/[ :,]+$/, "", s); if (length(s) >= 10) print s }
  }'
}
result_cells() { # <SKILL.md> -> BLOCKED, NEEDS_HUMAN 행의 결과 칸(한 줄에 하나)
  grep -E '^\| `(BLOCKED|NEEDS_HUMAN) ' "$1" | awk '{ s = substr($0, 3); print substr(s, 1, index(s, " | ") - 1) }'
}
row_has_all() { # <결과 칸> <조각들>
  local k
  while IFS= read -r k; do case $1 in *"$k"*) ;; *) return 1 ;; esac; done <<<"$2"
}
case_land_blocked_rows() {
  local sk=$DOCS/SKILL.md lr=$DOCS/references/landing-results.md rows row reason keys found n=0
  # 결과 표는 한 곳에만: SKILL.md 8단계는 레퍼런스를 가리키고 BLOCKED, NEEDS_HUMAN 행을 갖지 않는다
  awk '/^## / { s = ($0 ~ /^## 8\./) } s' "$sk" | grep -F '(references/landing-results.md)' >/dev/null || bad "SKILL.md 8단계가 references/landing-results.md 를 가리키지 않는다"
  [ -z "$(result_cells "$sk")" ] || bad "SKILL.md 에 BLOCKED, NEEDS_HUMAN 행이 남아 있다(결과 표는 references/landing-results.md 한 곳)"
  rows=$(result_cells "$lr")
  [ -n "$rows" ] || { bad "references/landing-results.md 에 착륙 결과 표의 BLOCKED 행이 없다"; return; }
  while IFS= read -r reason; do
    n=$((n + 1)); keys=$(blocked_keys "$reason"); found=0
    [ -n "$keys" ] || { bad "'$reason' 에 10바이트 이상인 조각이 없다"; continue; }
    while IFS= read -r row; do row_has_all "$row" "$keys" && { found=1; break; }; done <<<"$rows"
    [ $found = 1 ] || bad "land.sh 의 'BLOCKED #P $reason' 에 맞는 착륙 결과 표 행이 없다(조각: $(printf '%s' "$keys" | tr '\n' '|'))"
  done < <(grep -oE 'BLOCKED #\$pr [^"]*' "$SCRIPTS/land.sh" | sed 's/^BLOCKED #\$pr //' | sort -u)
  [ "$n" -ge 20 ] || bad "land.sh 의 BLOCKED 줄을 $n 개만 읽었다"
}
case_land_blocked_key() { # 검사 자체의 시험: 변수, 괄호, 끝의 콜론에서 끊고 짧은 조각은 버린다
  local r
  r=$(blocked_keys 'base $tbase 를 받지 못했다'); [ "$r" = '를 받지 못했다' ] || bad "조각: '$r'"
  r=$(blocked_keys 'PR HEAD 가 올린 tip ${tip:0:12} 이 되지 않았다(${seen% *})' | tr '\n' '|'); [ "$r" = 'PR HEAD 가 올린 tip|이 되지 않았다|' ] || bad "조각: '$r'"
  r=$(blocked_keys 'PR HEAD 가 검수한 SHA 와 다르다(HEAD ${head:0:12}, 검수 $sha)'); [ "$r" = 'PR HEAD 가 검수한 SHA 와 다르다' ] || bad "조각: '$r'"
  r=$(blocked_keys '검사 실패: $check'); [ "$r" = '검사 실패' ] || bad "조각: '$r'"
  row_has_all '| `ready 로 바꾸지 못했다` |' "$(blocked_keys '대상 브랜치를 $base 로 바꾸지 못했다')" && bad "다른 행의 조각 하나에 맞았다"
  printf '%s\n' '| `BLOCKED ... 착륙 명령이 실패했다` | 저장소 검사 실패면 Fix |' > "$TMP/table.md"
  r=$(result_cells "$TMP/table.md"); [ "$r" = '`BLOCKED ... 착륙 명령이 실패했다`' ] || bad "결과 칸: '$r'"
  row_has_all "$r" "$(blocked_keys '검사 실패: $check')" && bad "행동 칸 글자에 맞았다"
}

# 헤더 구조 시험: 헤더 한가운데(`필요한 것` 줄 바로 앞)에 줄을 끼운 사본으로 -h 를 돌린다. 기대 줄은 여기서 직접 정한다.
# 끼운 줄이 주석이면 도움말에 들어가고 마지막 줄은 그대로 `필요한 것:` 이다(줄 번호 범위면 잘린다).
case_header_mid_comment() { # <스크립트>
  local t=$TMP/hdr.sh
  awk '/^# 필요한 것:/ { print "# 시험용으로 끼운 줄" } { print }' "$1" > "$t"
  run_script native "$t" -h
  expect_rc 0; expect_out_has '시험용으로 끼운 줄'
  case $(printf '%s\n' "$OUT" | tail -n 1) in '필요한 것: '*) ;; *) bad "마지막 줄이 '필요한 것' 이 아니다: '$(printf '%s\n' "$OUT" | tail -n 1)'" ;; esac
}
# 끼운 줄이 빈 줄이면 도움말은 그 앞에서 끊긴다: 마지막 줄은 바로 앞의 `헤더 규칙:` 줄이고 `필요한 것` 은 나오지 않는다.
case_header_mid_blank() { # <스크립트>
  local t=$TMP/hdr.sh
  awk '/^# 필요한 것:/ { print "" } { print }' "$1" > "$t"
  run_script native "$t" -h
  expect_rc 0
  case $OUT in *'필요한 것'*) bad "빈 줄 뒤의 '필요한 것' 이 나왔다" ;; esac
  case $(printf '%s\n' "$OUT" | tail -n 1) in '헤더 규칙: '*) ;; *) bad "마지막 줄이 '헤더 규칙' 이 아니다: '$(printf '%s\n' "$OUT" | tail -n 1)'" ;; esac
}

case_hdr_comment_wait() { case_header_mid_comment "$WAIT"; }
case_hdr_comment_flight() { case_header_mid_comment "$FLIGHT"; }
case_hdr_blank_wait() { case_header_mid_blank "$WAIT"; }
case_hdr_blank_flight() { case_header_mid_blank "$FLIGHT"; }

# ---- 하네스 자신: ONLY, MUTATE ----
# 변이하지 않은 원본 하네스($SCRIPTS/test-scripts.sh)를 다시 불러 OUT/ERR/RC 를 채운다. 바깥의 ONLY/MUTATE 가 새어 들지 않게
# 안쪽 실행은 둘을 언제나 명시적으로 준다(없앨 것은 env -u). 안쪽의 ONLY 는 이 절의 경우에 맞지 않는 라벨로 골라야 같은 경우가 또 돌지 않는다.
# SELF_DOCKER=none|fake 이면 안쪽 PATH 앞에 docker 스텁을 둔다: none 은 이미지가 없는 호스트(docker 가 exit 1), fake 는 이미지가 있고
# `docker run` 이 컨테이너 없이 같은 bash 로 스크립트를 돌리는 호스트다. 그래서 호스트와 상관없이 두 분기를 모두 본다.
make_docker_stub() { # <none|fake>
  local d=$TMP/dstub_$1
  mkdir -p "$d"
  if [ "$1" = none ]; then printf '#!/bin/sh\nexit 1\n' > "$d/docker"; else cat > "$d/docker" <<'STUB'
#!/usr/bin/env bash
[ "$1" = image ] && exit 0
[ "$1" = run ] || exit 1
shift; wd=.
while [ $# -gt 0 ]; do
  case $1 in
    -w) wd=$2; shift 2 ;;
    -e) case $2 in *=*) export "$2" ;; esac; shift 2 ;;
    -v|--network) shift 2 ;;
    bash:3.2) shift; break ;;
    *) shift ;;
  esac
done
cd "$wd" && exec "$@"
STUB
  fi
  chmod +x "$d/docker"
}
# HARNESS_INNER 는 안쪽 실행의 표시다: 안쪽에서 이 절의 경우가 돌면 끝없이 불러 대지 않고 바로 실패한다.
run_self() { # <ONLY|빈 문자열> [<MUTATE>]
  local -a e=(-u ONLY -u MUTATE -u JOBS -u HARNESS_SHARD HARNESS_INNER=1)
  OUT='' ERR='' RC=0
  if [ -n "${HARNESS_INNER:-}" ]; then bad "안쪽 실행에서 하네스 자신을 다시 불렀다(ONLY 가 이 절의 경우를 거르지 못했다)"; return; fi
  [ -z "${SELF_DOCKER:-}" ] || { make_docker_stub "$SELF_DOCKER"; e+=("PATH=$TMP/dstub_$SELF_DOCKER:$PATH"); }
  [ -n "$1" ] && e+=("ONLY=$1")
  [ -n "${2:-}" ] && e+=("MUTATE=$2")
  [ -z "${SELF_JOBS+x}" ] || e+=("JOBS=$SELF_JOBS")
  env "${e[@]}" timeout 600 bash "${SELF_HARNESS:-$SCRIPTS/test-scripts.sh}" >"$TMP/self_so" 2>"$TMP/self_se" || RC=$?
  OUT=$(cat "$TMP/self_so"); ERR=$(cat "$TMP/self_se")
}
count_lines() { printf '%s\n' "$OUT" | grep -c "$1" || true; }  # OUT 에서 정규식(BRE)에 맞는 줄 수
orig_sum() { cksum "$SCRIPTS/wait-prs.sh" "$SCRIPTS/in-flight.sh"; }
ONE='^in-flight 77 -> FREE$'   # 값싼 경우 하나의 라벨

case_only_one() {
  run_self "$ONE"
  expect_rc 0
  [ "$(count_lines '^PASS ')" = 1 ] || bad "PASS 줄이 하나여야 한다: '$OUT'"
  expect_out_has 'PASS in-flight 77 -> FREE'
  [ "$(count_lines '^FAIL \|^SKIP ')" = 0 ] || bad "FAIL/SKIP 줄이 없어야 한다: '$OUT'"
  expect_out_has '1 passed, 0 failed, 0 skipped'
}
case_only_no_match() {
  run_self '^맞는-경우-없음$'
  expect_rc 1
  [ -n "$ERR" ] || bad "맞는 항목이 없을 때 stderr 에 이유가 있어야 한다"
  [ "$(count_lines '^PASS \|^FAIL \|^SKIP ')" = 0 ] || bad "PASS/FAIL/SKIP 줄이 없어야 한다: '$OUT'"
}
case_only_bad_ere() { # ONLY 가 올바른 ERE 가 아니면 exit 2 와 이유 (맞는 것 없음의 exit 1 과 구별)
  run_self '('
  expect_rc 2
  case $ERR in *'올바른 정규식'*) ;; *) bad "stderr 에 '올바른 정규식' 이 있어야 한다: '$ERR'" ;; esac
  [ "$(count_lines '^PASS \|^FAIL \|^SKIP ')" = 0 ] || bad "PASS/FAIL/SKIP 줄이 없어야 한다: '$OUT'"
}
case_only_32() { # bash:3.2 경우만 고르면: 이미지가 없으면 SKIP 한 번, 있으면 PASS
  local pat='^bash:3\.2 wait-prs 7 -> CONFLICTING 7$'
  SELF_DOCKER=none run_self "$pat"
  expect_rc 0
  [ "$(count_lines '^SKIP bash:3.2 (이미지 없음)$')" = 1 ] || bad "이미지가 없으면 SKIP 줄이 한 번이어야 한다: '$OUT'"
  expect_out_has '0 passed, 0 failed, 1 skipped'
  SELF_DOCKER=fake run_self "$pat"
  expect_rc 0
  expect_out_has 'PASS bash:3.2 wait-prs 7 -> CONFLICTING 7'; expect_out_has '1 passed, 0 failed, 0 skipped'
  [ "$(count_lines '^SKIP ')" = 0 ] || bad "이미지가 있으면 SKIP 줄이 없어야 한다: '$OUT'"
}
case_only_32_unselected_no_skip() { # bash:3.2 경우를 하나도 고르지 않으면 이미지가 없어도 SKIP 줄이 없다
  SELF_DOCKER=none run_self "$ONE"
  expect_rc 0
  [ "$(count_lines '^SKIP ')" = 0 ] || bad "SKIP 줄이 없어야 한다: '$OUT'"
}
case_mutate_killed() {
  local before; before=$(orig_sum)
  run_self "$ONE" 'in-flight.sh:s/FREE/XFREE/'
  expect_rc 0; expect_out_has 'MUTANT KILLED'
  [ "$(count_lines '^FAIL in-flight 77 -> FREE')" = 1 ] || bad "죽인 경우의 FAIL 줄이 있어야 한다: '$OUT'"
  [ "$(orig_sum)" = "$before" ] || bad "원본 스크립트가 바뀌었다"
}
case_mutate_survived() { # 주석 줄만 바꾼다
  local before; before=$(orig_sum)
  run_self "$ONE" 'in-flight.sh:s/$/ x/ if $. == 2'
  expect_rc 1; expect_out_has 'MUTANT SURVIVED'
  expect_out_has '1 passed, 0 failed, 0 skipped'
  [ "$(orig_sum)" = "$before" ] || bad "원본 스크립트가 바뀌었다"
}
case_mutate_noop() {
  local before; before=$(orig_sum)
  run_self "$ONE" 'in-flight.sh:s/이_글은_스크립트에_없다/x/'
  expect_rc 2; [ -n "$ERR" ] || bad "stderr 에 이유가 있어야 한다"
  [ "$(count_lines '^PASS \|^FAIL \|MUTANT')" = 0 ] || bad "경우를 돌거나 판정을 냈다: '$OUT'"
  [ "$(orig_sum)" = "$before" ] || bad "원본 스크립트가 바뀌었다"
}
case_mutate_bad_input() { # 대상이 틀리거나, ':' 가 없거나, perl 식이 틀리면 exit 2 와 그 이유
  local m why
  for m in 'other.sh:s/a/b/|대상은' 'in-flight.sh|꼴이어야' 'in-flight.sh:s/(/x/|perl 식이 실패'; do
    why=${m##*|}; m=${m%|*}
    run_self "$ONE" "$m"
    [ "$RC" = 2 ] || bad "MUTATE='$m' 는 exit 2 여야 하는데 $RC"
    case $ERR in *"$why"*) ;; *) bad "MUTATE='$m' 의 stderr 에 '$why' 가 있어야 한다: '$ERR'" ;; esac
    [ "$(count_lines '^PASS \|MUTANT')" = 0 ] || bad "MUTATE='$m' 가 경우를 돌았다: '$OUT'"
  done
}
case_mutate_wait_native() { # wait-prs.sh 대상: 출력되는 일 이름만 바꿔 네이티브 경우를 죽인다
  local before; before=$(orig_sum)
  run_self '^wait-prs 7 -> CONFLICTING 7$' 'wait-prs.sh:s/events\+=\("CONFLICTING \$n"\)/events+=("XCONFLICTING \$n")/'
  expect_rc 0; expect_out_has 'MUTANT KILLED'
  [ "$(count_lines '^FAIL wait-prs 7 -> CONFLICTING 7')" = 1 ] || bad "죽인 경우의 FAIL 줄이 있어야 한다: '$OUT'"
  [ "$(orig_sum)" = "$before" ] || bad "원본 스크립트가 바뀌었다"
}
case_mutate_wait_docker() { # docker 경로도 사본을 돈다: bash:3.2 경우를 죽인다. 이미지가 없어 아무 경우도 못 돌면 exit 2
  local pat='^bash:3\.2 wait-prs 7 -> CONFLICTING 7$' m='wait-prs.sh:s/events\+=\("CONFLICTING \$n"\)/events+=("XCONFLICTING \$n")/'
  SELF_DOCKER=fake run_self "$pat" "$m"
  expect_rc 0; expect_out_has 'MUTANT KILLED'
  [ "$(count_lines '^FAIL bash:3.2 wait-prs 7 -> CONFLICTING 7')" = 1 ] || bad "죽인 경우의 FAIL 줄이 있어야 한다: '$OUT'"
  SELF_DOCKER=none run_self "$pat" "$m"
  expect_rc 2; expect_out_has 'SKIP bash:3.2 (이미지 없음)'
  case $ERR in *'아무 경우도 돌지 않았다'*) ;; *) bad "stderr 에 이유가 있어야 한다: '$ERR'" ;; esac
  case $OUT in *MUTANT*) bad "판정을 내면 안 된다: '$OUT'" ;; esac
}
case_mutate_no_match() { # MUTATE 일 때 ONLY 에 맞는 것이 없으면 exit 2 (MUTATE 없이는 exit 1)
  run_self '^맞는-경우-없음$' 'in-flight.sh:s/FREE/XFREE/'
  expect_rc 2; [ -n "$ERR" ] || bad "stderr 에 이유가 있어야 한다"
  case $OUT in *MUTANT*) bad "판정을 내면 안 된다: '$OUT'" ;; esac
}
case_mutate_static_sees_copy() { # 정적 검사도 변이한 사본을 읽는다: 둘째 줄을 길이 확인 없는 펼침으로 바꾼다
  local before; before=$(orig_sum)
  run_self '^정적 검사: 빈 배열 펼침 없음$' 'in-flight.sh:s/^#.*/y=\$\{b[*]\}/ if $. == 2'
  expect_rc 0; expect_out_has 'MUTANT KILLED'
  [ "$(orig_sum)" = "$before" ] || bad "원본 스크립트가 바뀌었다"
}

case_mutate_docs() { # 문서 대상: 정적 검사가 변이한 SKILL.md, references 사본을 읽고 원본은 그대로다
  local before pat='^SKILL.md 본문 크기 상한 정적 검사$' m
  before=$(cksum "$SCRIPTS/../SKILL.md" "$SCRIPTS"/../references/*.md)
  for m in 'SKILL.md:s/$/x x x x x x x x x x/' 'references/waking.md:s/$/ [x](references\/x.md)/ if $. == 1'; do
    run_self "$pat" "$m"
    expect_rc 0; expect_out_has 'MUTANT KILLED'
  done
  run_self "$pat" 'references/waking.md:s/^# /# x /'
  expect_rc 1; expect_out_has 'MUTANT SURVIVED'
  run_self "$pat" 'references/../SKILL.md:s/^# /# x /'
  expect_rc 2
  [ "$(cksum "$SCRIPTS/../SKILL.md" "$SCRIPTS"/../references/*.md)" = "$before" ] || bad "원본 문서가 바뀌었다"
}
case_mutate_meta_inherit() { # 하네스 자신의 안쪽 실행은 바깥 MUTATE 를 물려받지 않는다: 무해한 변이는 SURVIVED, exit 1
  run_self '^case 함수가 없으면 FAIL$' 'in-flight.sh:s/^# in-flight.sh -- /# in-flight.sh - /'
  expect_rc 1; expect_out_has 'MUTANT SURVIVED'
  expect_out_has '1 passed, 0 failed, 0 skipped'
}

# ---- 하네스 자신: JOBS
THREE='^(bash:3\.2 )?wait-prs 7 -> (CONFLICTING|MERGED|CLOSED) 7$'   # 네이티브 셋과 bash:3.2 하나
PROBE='^probe$|^wait-prs 7 -> (MERGED|CLOSED) 7$'
WAIT_KILL='wait-prs.sh:s/events\+=\("CONFLICTING \$n"\)/events+=("XCONFLICTING \$n")/'
verdict_set() { printf '%s\n' "$OUT" | grep -E '^(PASS|FAIL|SKIP) ' | sort; }
last_line() { printf '%s\n' "$OUT" | tail -n 1; }
expect_no_verdict_line() { case $OUT in *MUTANT*|*' passed, '*) bad "판정, 합계 줄이 없어야 한다: '$OUT'" ;; esac; }
# 원본 하네스의 사본에 <본문> 을 도는 경우 'probe', 'probe 2' 를 CASES 맨 앞에 끼운다. 사본의 경로는 PROBE_CP 다.
probe_harness() { # <본문>
  PROBE_CP=$TMP/probe-harness.sh
  B=$1 S=$SCRIPTS awk '/^SCRIPTS=/ { print "SCRIPTS=" ENVIRON["S"]; next }
    /^CASES=\($/ { print "case_probe() { " ENVIRON["B"] "; }"; print; print "  '\''probe:case_probe'\''"; print "  '\''probe 2:case_probe'\''"; next } { print }' "${BASH_SOURCE[0]}" > "$PROBE_CP"
}
# 사본을 뒤에서(SIGINT 를 무시한 채) 띄운다. 출력은 <디렉터리>/out, 임시 파일은 <디렉터리>/tmp 다.
probe_start() { # <디렉터리> <ONLY>
  mkdir -p "$1/tmp"
  env -u MUTATE -u HARNESS_SHARD HARNESS_INNER=1 ONLY="$2" JOBS=2 TMPDIR="$1/tmp" bash "$PROBE_CP" >"$1/out" 2>&1 &
}

case_jobs_same_as_sequential() { # PASS/SKIP 라벨 집합, 마지막 줄, 줄 수가 JOBS 없는 실행과 같고 SKIP 줄은 한 번이다
  local d set last lines
  for d in fake none; do
    SELF_DOCKER=$d run_self "$THREE"; expect_rc 0
    set=$(verdict_set) last=$(last_line) lines=$(count_lines '')
    SELF_JOBS=3 SELF_DOCKER=$d run_self "$THREE"; expect_rc 0; expect_err_empty
    [ "$(verdict_set)" = "$set" ] || bad "$d: 라벨 집합이 '$set' 이어야 하는데 '$(verdict_set)'"
    [ "$(last_line)" = "$last" ] || bad "$d: 마지막 줄이 '$last' 여야 하는데 '$(last_line)'"
    [ "$(count_lines '')" = "$lines" ] || bad "$d: 줄 수가 $lines 여야 한다: '$OUT'"
  done
}
case_jobs_values() { # 0, 글자, 음수는 exit 2 와 이유, 빈 값은 1 과 같다
  local v
  for v in 0 x -1; do
    SELF_JOBS=$v run_self "$ONE"
    expect_rc 2; expect_out_empty
    [ "$ERR" = "JOBS 는 1 이상의 정수여야 한다: '$v'" ] || bad "JOBS='$v' 의 stderr: '$ERR'"
  done
  SELF_JOBS='' run_self "$ONE"; expect_rc 0; expect_err_empty; expect_out_has '1 passed, 0 failed, 0 skipped'
}
case_jobs_more_than_cases() { # 빈 조각이 있어도 통과한다
  SELF_JOBS=5 run_self '^wait-prs 7 -> (MERGED|CLOSED) 7$'
  expect_rc 0; expect_err_empty; expect_out_has '2 passed, 0 failed, 0 skipped'
}
case_jobs_validation_errors() { # ONLY, MUTATE 의 오류는 조각을 띄우기 전에 차례 실행과 같은 exit code, stderr 로 한 번 난다
  local c only m rc err
  for c in '(|' "$ONE|in-flight.sh" "$ONE|in-flight.sh:s/(/x/" "$ONE|in-flight.sh:s/이_글은_스크립트에_없다/x/" '^맞는-경우-없음$|' '^맞는-경우-없음$|in-flight.sh:s/FREE/XFREE/'; do
    case $c in "$ONE|"*) only=$ONE m=${c#"$ONE|"} ;; *) only=${c%%|*} m=${c#*|} ;; esac
    run_self "$only" "$m"; rc=$RC err=$ERR
    [ "$rc" != 0 ] && [ -n "$err" ] || bad "차례 실행이 오류가 아니다($c): exit $rc"
    SELF_JOBS=2 run_self "$only" "$m"
    [ "$RC" = "$rc" ] || bad "$c: exit $rc 여야 하는데 $RC"
    [ "$ERR" = "$err" ] || bad "$c: stderr 가 '$err' 여야 하는데 '$ERR'"
    expect_out_empty
  done
}
case_jobs_mutant_verdict() { # MUTANT 판정은 부모가 한 번 낸다
  local pat='^wait-prs 7 -> (CONFLICTING|MERGED|CLOSED) 7$'
  SELF_JOBS=2 run_self "$pat" "$WAIT_KILL"
  expect_rc 0; [ "$(count_lines '^MUTANT KILLED')" = 1 ] && [ "$(count_lines 'MUTANT')" = 1 ] || bad "MUTANT KILLED 가 한 번이어야 한다: '$OUT'"
  expect_out_has '2 passed, 1 failed, 0 skipped'
  SELF_JOBS=2 run_self "$pat" 'in-flight.sh:s/$/ x/ if $. == 2'
  expect_rc 1; [ "$(count_lines '^MUTANT SURVIVED')" = 1 ] && [ "$(count_lines 'MUTANT')" = 1 ] || bad "MUTANT SURVIVED 가 한 번이어야 한다: '$OUT'"
  expect_out_has '3 passed, 0 failed, 0 skipped'
}
expect_broken_shards() { # <stderr 에 있어야 할 글> -- probe 사본이 0 이 아닌 값과 이유로 끝나고, MUTATE 면 exit 2 다
  mkdir -p "$TMP/broken-tmp"
  TMPDIR=$TMP/broken-tmp SELF_HARNESS=$PROBE_CP SELF_JOBS=2 run_self "$PROBE"
  expect_rc 1; expect_no_verdict_line
  case $ERR in *"$1"*) ;; *) bad "stderr 에 '$1' 이 없다: '$ERR'" ;; esac
  TMPDIR=$TMP/broken-tmp SELF_HARNESS=$PROBE_CP SELF_JOBS=2 run_self "$PROBE|^wait-prs 7 -> CONFLICTING 7$" "$WAIT_KILL"
  expect_rc 2; expect_no_verdict_line
  rm -rf "$TMP/broken-tmp"
}
case_jobs_dead_shard() { probe_harness 'kill -9 $$'; expect_broken_shards 'JOBS: 조각 0 이 끝까지 돌지 못했다(exit 137)'; }
case_jobs_missed_case() { probe_harness 'SHARD_N=1000000'; expect_broken_shards '개만 돌았다'; }
case_jobs_term() { # 부모가 TERM 을 받으면 조각과 그 자손이 끝나고 임시 디렉터리가 남지 않는다
  local d=$TMP/term p i pid
  probe_harness "timeout 30 sh -c 'echo \$\$ >> $d/pids; exec sleep 30'"
  rm -rf "$d"; probe_start "$d" '^probe'; p=$!
  for i in $(seq 200); do [ "$(cat "$d/pids" 2>/dev/null | wc -l)" -ge 2 ] && break; sleep 0.05; done
  [ "$(cat "$d/pids" 2>/dev/null | wc -l)" = 2 ] || bad "두 조각이 probe 에 닿지 않았다: $(cat "$d/out")"
  kill -TERM "$p"; wait "$p"; RC=$?
  [ "$RC" = 143 ] || bad "exit 143 이어야 하는데 $RC"
  for pid in $(cat "$d/pids" 2>/dev/null); do
    for i in $(seq 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
    ! kill -0 "$pid" 2>/dev/null || { bad "조각의 자손 $pid 이 남았다"; kill "$pid" 2>/dev/null; }
  done
  local procs; procs=$(ps -A -o args=)
  case $procs in *"$PROBE_CP"*) bad "조각이 남았다" ;; esac
  [ -z "$(ls -A "$d/tmp")" ] || bad "임시 디렉터리가 남았다: $(ls -A "$d/tmp")"
}
# <디렉터리> <probe 본문> <신호> <대상: parent|group> <exit code> [again] -- JOBS=2 로 띄우고 두 조각이 probe 에 닿으면 신호를 보낸다(again 이면 정리하는 동안에도 거듭 보낸다). 끝났을 때 자손도 임시 디렉터리도 없다
signal_probe() {
  local d=$1 p i t rc
  probe_harness "$2"
  rm -rf "$d"; mkdir -p "$d/tmp"
  env -u MUTATE HARNESS_INNER=1 ONLY='^probe' JOBS=2 TMPDIR="$d/tmp" perl -e 'setpgrp(0, 0); $SIG{$_} = "DEFAULT" for qw(HUP INT); exec @ARGV' bash "$PROBE_CP" >"$d/out" 2>&1 & p=$!
  for i in $(seq 600); do [ "$(cat "$d/pids" 2>/dev/null | wc -l)" -ge 2 ] && break; sleep 0.05; done
  [ "$(cat "$d/pids" 2>/dev/null | wc -l)" -ge 2 ] || bad "$3 $4: 두 조각이 probe 에 닿지 않았다: $(cat "$d/out")"
  t=$p; [ "$4" = parent ] || t=-$p
  kill -"$3" -- "$t"
  [ -z "${6:-}" ] || for i in 1 2 3 4 5 6 7 8; do sleep 0.05; kill -"$3" -- "$t" 2>/dev/null; done
  wait "$p"; rc=$?
  [ $rc = "$5" ] || bad "$3 $4: exit $5 이어야 하는데 $rc"
  for i in $(cat "$d/pids"); do ! kill -0 "$i" 2>/dev/null || { bad "$3 $4: 자손 $i 이 남았다"; kill "$i"; }; done
  sleep 1   # 늦게 쓰는 자손이 있으면 디렉터리가 되살아난다
  [ -z "$(ls -A "$d/tmp")" ] || bad "$3 $4: 임시 디렉터리가 남았다: $(ls -A "$d/tmp" | tr '\n' ' ')"
}
case_jobs_signals() { # 터미널의 Ctrl-C(그룹), timeout(그룹 TERM), 부모만
  local d=$TMP/sig big
  big='mkdir "$TMP/big" && (cd "$TMP/big" && seq 20000 | xargs touch); '
  signal_probe "$d" "$big echo \$\$ >> $d/pids; timeout 30 sleep 30" INT group 130
  signal_probe "$d" "$big echo \$\$ >> $d/pids; timeout 30 sleep 30" TERM group 143
  signal_probe "$d" "$big echo \$\$ >> $d/pids; timeout 30 sleep 30" INT group 130 again
  signal_probe "$d" "echo \$\$ >> $d/pids; timeout 30 sleep 30" INT parent 130
  signal_probe "$d" "echo \$\$ >> $d/pids; timeout 30 sleep 30" HUP parent 129
}
case_jobs_early_signal() { # 조각을 띄운 직후, 그 pid 를 적기 전에 신호가 와도 그 조각을 끝낸다
  local s=$SECONDS
  probe_harness 'sleep 30'
  sed 's/^    SHARD_PIDS\[i\]=\$!$/    [ $i = 0 ] || kill -TERM $$\n&/' "$PROBE_CP" > "$PROBE_CP.early"
  SELF_HARNESS=$PROBE_CP.early SELF_JOBS=2 run_self '^probe'
  expect_rc 143
  [ $((SECONDS - s)) -lt 20 ] || bad "조각이 끝까지 돌 때까지 기다렸다: $((SECONDS - s))초"
}
case_jobs_late_writer() { # TERM 을 받고 정리하며 파일을 쓰는 자손에게 TERM 을 거듭 보내지 않는다
  local d=$TMP/late
  signal_probe "$d" "R=\$TMP timeout 30 sh -c 'trap \"sleep 0.3; mkdir -p \\\$R/late; echo >> $d/done; exit\" TERM; echo \$\$ >> $d/pids; sleep 30 & wait'" TERM parent 143
  [ "$(cat "$d/done" 2>/dev/null | wc -l)" = 2 ] || bad "자손이 정리를 마치지 못했다"
}
case_jobs_orphan() { # 부모가 먼저 죽어 ppid 로는 닿지 않는 자손도 끝낸다
  local d=$TMP/orphan; signal_probe "$d" "( sh -c 'echo \$\$ >> $d/pids; exec sleep 30' & ); sleep 30" TERM parent 143
}
case_jobs_stubborn() { # TERM 을 무시하는 자손은 KILL 로 끝낸다. 30초를 다 기다리지 않는다
  local d=$TMP/stubborn s=$SECONDS; signal_probe "$d" "sh -c 'trap \"\" TERM; echo \$\$ >> $d/pids; sleep 30; :'" TERM parent 143
  [ $((SECONDS - s)) -lt 25 ] || bad "KILL 하지 않고 기다렸다: $((SECONDS - s))초"
}
case_jobs_skip_counted() { # 조각의 SKIP, stderr 가 부모의 합계, 출력에 든다
  probe_harness 'echo probe-err >&2; SKIP=$((SKIP + 1)); printf "SKIP probe: %s\n" "$CASE"'
  SELF_HARNESS=$PROBE_CP SELF_JOBS=2 run_self '^probe'
  expect_rc 0; expect_out_has '0 passed, 0 failed, 2 skipped'
  case $ERR in *probe-err*) ;; *) bad "조각의 stderr 가 없다: '$ERR'" ;; esac
}
case_jobs_background_int() { # 뒤에서 띄운 실행도 조각은 SIGINT 를 받는다
  local d=$TMP/bg
  probe_harness "case \$(trap -p INT) in *\"''\"*) bad 'INT 가 무시된 채다' ;; esac"
  rm -rf "$d"; probe_start "$d" '^probe$'
  wait $!; RC=$?; OUT=$(cat "$d/out")
  expect_rc 0; expect_out_has 'PASS probe'
}
case_jobs_inner_env() { # 바깥의 JOBS, 조각 번호는 안쪽 실행에 새지 않는다
  JOBS=x run_self "$ONE"
  expect_rc 0; expect_out_has '1 passed, 0 failed, 0 skipped'
  JOBS=x case_missing_case_fn
  probe_harness 'bad probe'; OUT=$(env -u JOBS -u MUTATE HARNESS_INNER=1 HARNESS_SHARD="9 0 1 /dev/null" ONLY='^probe$' bash "$PROBE_CP"; echo "rc=$?")
  expect_out_has '0 passed, 1 failed, 0 skipped'; expect_out_has 'rc=1'
}

# ---- 실행 ----
run_case() { # <표시 이름> <함수> [인자...] -- 경우가 SKIP 을 올리면(그 줄은 경우가 낸다) PASS 로 세지 않는다
  local label=$1 skipped=$SKIP; shift
  CASE=$label BAD=0 SHARD_RAN=$((SHARD_RAN + 1))
  rm -rf "$STUB_DATA"; mkdir -p "$STUB_DATA"   # 앞 경우의 fixture 가 남지 않게
  if declare -F "$1" >/dev/null; then "$@"; else bad "$1 함수가 없다"; fi
  if [ $BAD != 0 ]; then FAIL=$((FAIL + 1)); elif [ "$SKIP" = "$skipped" ]; then PASS=$((PASS + 1)); printf 'PASS %s\n' "$label"; fi
}

# CASES 에 적힌 함수가 없으면(오타, 이름 바꾸기, 지운 함수) 그 경우를 FAIL 로 센다. 이 하네스의 복사본에 없는 함수를 끼워 돌려 본다.
case_missing_case_fn() {
  local cp=$STUB_DATA/../self.sh
  sed -e "s|^SCRIPTS=.*|SCRIPTS=$SCRIPTS|" -e "s|^CASES=(\$|&\n  'no such case:case_no_such_fn native'|" "${BASH_SOURCE[0]}" > "$cp"
  run_nested=$(env -u MUTATE -u JOBS -u HARNESS_SHARD -u HARNESS_INNER ONLY='^no such case$' bash "$cp" 2>&1); local rc=$?
  [ "$rc" = 1 ] || bad "exit 1 이어야 하는데 $rc ($run_nested)"
  case $run_nested in *'FAIL no such case: case_no_such_fn 함수가 없다'*) ;; *) bad "FAIL 줄이 없다: $run_nested" ;; esac
  case $run_nested in *'PASS no such case'*) bad "PASS 로 셌다: $run_nested" ;; esac
}

CASES=(
  'case 함수가 없으면 FAIL:case_missing_case_fn native'
  'wait-prs --other 5 -> MERGED 5:case_wait_other_merged native'
  'wait-prs 7 -> CONFLICTING 7:case_wait_mine_conflicting native'
  'wait-prs 7 -> MERGED 7:case_wait_mine_merged native'
  'wait-prs 7 -> CLOSED 7:case_wait_mine_closed native'
  'wait-prs --other 5 충돌 -> 일이 아니다(TIMEOUT):case_wait_other_conflict_ignored native'
  'wait-prs 한 차례 조회의 일을 모두 낸다:case_wait_together native'
  'wait-prs 조회 실패 -> GH_FAILING:case_wait_gh_failing native'
  'wait-prs 피드백: 커서 뒤의 것만, 가장 늦은 시각:case_fb_after_cursor native'
  'wait-prs 피드백: 리뷰가 가장 늦으면 그 시각:case_fb_review_latest native'
  'wait-prs 피드백: 커서와 같은 시각은 뺀다:case_fb_cursor_equal native'
  'wait-prs 피드백: --since 가 없으면 모두 센다:case_fb_no_cursor native'
  'wait-prs 피드백: 보류 리뷰, Bot, 숨긴 댓글은 뺀다:case_fb_excluded native'
  'wait-prs 피드백: author 가 null 이면 센다:case_fb_deleted_author native'
  'wait-prs 피드백: APPROVED 도 센다:case_fb_approved native'
  'wait-prs 피드백: --other 는 무시한다:case_fb_other_ignored native'
  'wait-prs 피드백: MERGED/CLOSED 면 FEEDBACK 이 없다:case_fb_merged_closed native'
  'wait-prs 피드백: CONFLICTING 과 함께 낸다:case_fb_with_conflict native'
  'wait-prs 피드백: --since 와 --other 를 함께:case_fb_since_32 native'
  'wait-prs --since 가 틀리면 exit 2:case_fb_bad_since'
  'wait-prs --repo 가 틀리면 exit 2:case_wait_bad_repo'
  'wait-prs 응답, --jq 가 깨지면 GH_FAILING:case_fb_broken native'
  'wait-prs 질의가 피드백 필드를 받는다:case_fb_query_fields'
  'wait-prs 질의 변수(feedback, number, owner, name, hostname):case_fb_query_args'
  'wait-prs --show: 커서 뒤의 리뷰, 댓글을 한 줄 JSON 으로:case_show_after_cursor'
  'wait-prs --show: --since 가 없으면 모두, 커서와 같은 시각은 뺀다:case_show_no_cursor'
  'wait-prs --show: 피드백이 없으면 빈 출력, exit 0:case_show_empty'
  'wait-prs --show: 질의와 변수:case_show_query'
  'wait-prs --show: 조회 실패 -> stderr 와 exit 1:case_show_gh_fail'
  'wait-prs --show: 인자가 틀리면 exit 2:case_show_bad_args'
  'bash:3.2 미리 정한 출력 = 실제 jq 결과:case_precomputed_vs_jq'
  'wait-prs -h -> 헤더 전체, exit 0:case_wait_help native'
  'wait-prs 인자 없음 -> exit 2:case_wait_no_args native'
  'in-flight 77 -> FREE:case_flight_free'
  'in-flight -h -> 헤더 전체, exit 0:case_flight_help native'
  'in-flight 인자 없음 -> exit 2:case_flight_no_args native'
  'in-flight --peers: 세션 파일 cwd 로 찾는다:case_peers_session_cwd'
  'in-flight --peers: 기록 cwd 로 찾는다:case_peers_transcript_cwd'
  'in-flight --peers: claim 으로 찾는다:case_peers_claim'
  'in-flight --peers: 죽은 세션, 자기 세션은 뺀다:case_peers_excluded'
  'in-flight --peers: 주 체크아웃의 세션도 낸다:case_peers_main_checkout'
  'in-flight --peers 5 -> exit 2:case_peers_rejects_number'
  'in-flight --peers 를 git 밖에서 -> 이유와 exit 2:case_peers_outside_git'
  'in-flight 5: 기록 cwd 가 worktree -> BUSY:case_flight_busy_transcript_cwd'
  'in-flight 7: 다른 저장소 세션의 맨 #7 -> FREE:case_flight_ask_other_repo_bare'
  'in-flight 7: 주 체크아웃 세션의 맨 #7 -> MAYBE(이 저장소):case_flight_ask_main_checkout_bare'
  'in-flight 7: 다른 worktree 세션의 맨 #7 -> MAYBE(이 저장소):case_flight_ask_other_worktree_bare'
  'in-flight 7: 다른 저장소 세션의 o/r#7 -> MAYBE(다른 저장소):case_flight_ask_other_repo_qualified'
  'in-flight 7: 다른 저장소 세션의 이슈 URL -> MAYBE(다른 저장소):case_flight_ask_other_repo_url'
  'in-flight 7: 다른 저장소 세션의 xo/r#7 -> FREE:case_flight_ask_other_repo_x_prefix'
  'in-flight 7: 다른 저장소 세션의 foo/r#7 -> FREE:case_flight_ask_other_repo_foo_prefix'
  'in-flight 7: 다른 저장소 세션의 2o/r#7 -> FREE:case_flight_ask_other_repo_digit_prefix'
  'in-flight 7: 다른 저장소 세션의 o/r-x#7 -> FREE:case_flight_ask_other_repo_dash_suffix'
  'in-flight 7: 다른 저장소 세션의 o/r_x#7 -> FREE:case_flight_ask_other_repo_underscore_suffix'
  'in-flight 7: 다른 저장소 세션의 .o/r#7 -> FREE:case_flight_ask_other_repo_dot_prefix'
  'in-flight 7: 다른 저장소 세션의 -o/r#7 -> FREE:case_flight_ask_other_repo_dash_prefix'
  'in-flight 7: 다른 저장소 세션의 o/x#7 -> FREE:case_flight_ask_other_repo_other_name'
  'in-flight 7: 다른 저장소 세션의 o/r#77 -> FREE:case_flight_ask_other_repo_longer_number'
  'in-flight 7: 다른 저장소 세션의 o/r/issues/77 -> FREE:case_flight_ask_other_repo_longer_url_number'
  'in-flight 7: 다른 저장소 세션의 xo/r#7 뒤의 o/r#7 -> MAYBE(다른 저장소):case_flight_ask_other_repo_second_occurrence'
  'in-flight 7: 다른 저장소 세션의 issues URL 의 #issuecomment -> MAYBE(다른 저장소):case_flight_ask_other_repo_issue_url'
  'in-flight 7: --repo O/R 도 소문자 참조를 맞춘다 -> MAYBE:case_flight_ask_repo_case_insensitive'
  'in-flight 7: 이 저장소 세션의 #75 -> FREE:case_flight_ask_same_repo_longer_number'
  'in-flight 7: repo 의 . 은 이스케이프:case_flight_ask_dot_in_repo'
  'in-flight 5: 세션 파일 cwd 가 worktree -> BUSY:case_flight_busy_session_cwd'
  'in-flight 5 6: MAYBE 근거 뒤의 BUSY 근거 -> BUSY:case_flight_maybe_then_busy'
  'in-flight 5 6: HELD 근거와 MAYBE 근거 -> 순서와 상관없이 MAYBE:case_flight_held_then_maybe'
  'in-flight --release 5 -> 표시를 지운다:case_flight_release'
  'in-flight 5: name 이 빈 세션도 기록 cwd 로 BUSY:case_flight_empty_name_busy'
  'in-flight --peers: name 이 빈 세션은 이름 -, 기록 cwd:case_peers_empty_name_transcript'
  'in-flight --peers: name 이 빈 세션은 이름 -, 세션 파일 cwd:case_peers_empty_name_session_cwd'
  'in-flight 5: procStart 가 빈 claim -> BUSY, claim 유지, --peers 에 claim:case_flight_empty_procstart_claim'
  'in-flight 5: procStart 가 null 인 claim -> BUSY, claim 유지, --peers 에 claim:case_flight_null_procstart_claim'
  'in-flight 5: procStart 키가 없는 claim -> BUSY, claim 유지, --peers 에 claim:case_flight_missing_procstart_claim'
  'in-flight --peers: 세션 파일 procStart 가 빈 문자열:case_peers_empty_procstart_session'
  'in-flight --peers: 세션 파일 procStart 가 null:case_peers_null_procstart_session'
  'in-flight 5 를 git 밖에서 -> 이유와 exit 2:case_flight_outside_git'
  'in-flight --agent: 기록이 새것 -> WORKING:case_agent_fresh_log'
  'in-flight --agent: 없는 id -> UNKNOWN:case_agent_unknown'
  'OMP monitor protocol:case_omp_monitor_protocol'
  'in-flight --agent: 기록에 나온 task 출력이 새것 -> WORKING:case_agent_fresh_output'
  'in-flight --agent: --path 아래 파일이 새것 -> WORKING:case_agent_fresh_path'
  'in-flight --agent: 사고 재연(흔적 모두 낡음, 루프 생존) -> STALLED:case_agent_incident'
  'in-flight --agent: 두 번째 사례(프로세스 없음, 커밋 안 한 수정, 흔적 15분 넘게 그대로) -> STALLED:case_agent_incident2'
  'in-flight --agent: 남의 task 출력만 새것 -> STALLED:case_agent_foreign_output'
  'in-flight --agent: --idle-min 경계와 기본값:case_agent_idle_boundary'
  'in-flight --agent --wait: 정체, 기록 없음이면 끝난다:case_agent_wait_stalled'
  'in-flight --agent --wait: 흔적이 바뀌는 동안은 끝나지 않는다:case_agent_wait_working'
  'in-flight --agent --wait: 기본 간격은 60초:case_agent_wait_default_interval'
  'in-flight --agent --wait --after: 깨운 뒤 다시 건 감시는 그 시각부터 기다린다:case_agent_rearm_after_wake'
  'in-flight --agent --after: 흔적보다 늦으면 그 시각부터 센다:case_agent_after_old'
  'in-flight --agent: 미래 시각 흔적은 판정에서 뺀다:case_agent_future_mtime'
  'in-flight --agent: 줄바꿈 든 파일 이름은 한 흔적 행이다:case_agent_trace_newline'
  'in-flight --agent: 이어진 줄이 숫자뿐이거나 빈 줄이어도 한 흔적 행이다:case_agent_trace_newline_joined'
  'in-flight --agent: - 로 시작하는 --path 도 흔적에 든다:case_agent_trace_dash_path'
  'in-flight --agent: 흔적이 모두 몇 초 미래면 지금으로 깎는다 -> WORKING:case_agent_future_skew'
  'in-flight --agent: 흔적이 모두 먼 미래면 UNKNOWN:case_agent_future_all'
  'in-flight --agent: 미래 시각 허용 오차 300초의 경계:case_agent_future_tolerance'
  'in-flight --agent --after: 허용 오차 안은 지금으로 깎고 넘으면 exit 2:case_agent_after_bounds'
  'in-flight --agent --after: 깨움 뒤 assistant 응답을 근거 줄로:case_agent_wake_reply'
  'in-flight --agent --after: 깨움 뒤 응답의 초 경계:case_agent_wake_reply_boundary'
  'in-flight --agent --after: 못 읽은 timestamp 는 그 줄만 건너뛰고 판정 불가를 낸다:case_agent_wake_reply_unreadable'
  'in-flight --agent: 기록 끝의 API 오류 -> 근거 줄:case_agent_api_error'
  'in-flight --agent: 인자 오류 -> exit 2:case_agent_bad_args'
  'in-flight --agent: --idle-min, --interval 은 6자리까지:case_agent_digit_bounds'
  'in-flight --agent --check-min: 정한 분에 WORKING 이어도 끝난다, 없으면 안 끝난다:case_agent_check_min'
  'in-flight --agent --check-min: 정체가 먼저면 정체 판정:case_agent_check_min_stalled_first'
  'in-flight --agent --check-min: 인자 오류는 exit 2:case_agent_check_min_bad_args'
  'in-flight --agent: 감시, 기다림 규칙 정적 검사:case_agent_prose_static'
  'in-flight --where: installPath 안이면 PLUGIN:case_where_plugin'
  'in-flight --where: 다른 SKILL.md 의 사본은 STALE:case_where_stale'
  'in-flight --where: 같은 SKILL.md 의 사본은 SAME:case_where_same'
  'in-flight --where: references 만 다른 사본은 STALE:case_where_stale_references'
  'in-flight --where: 사본에만 있는 파일은 STALE:case_where_stale_only_in_copy'
  'in-flight --where: 설치본에만 있는 파일은 STALE:case_where_stale_only_in_installed'
  'in-flight --where: scripts 파일 하나만 다른 사본은 STALE:case_where_stale_scripts_file'
  'in-flight --where: 숨은 파일 하나만 다른 사본은 STALE:case_where_stale_hidden_file'
  'in-flight --where: 파일 링크는 따라간 내용으로 견준다:case_where_file_symlink_followed'
  'in-flight --where: 디렉터리 링크 순환이 있어도 SAME:case_where_dir_symlink_loops'
  'in-flight --where: 디렉터리 링크가 한쪽에만 있으면 STALE:case_where_stale_dir_symlink_one_side'
  'in-flight --where: 깨진 링크가 설치본에만 있으면 STALE:case_where_stale_broken_symlink_installed'
  'in-flight --where: 파일이 없으면 NONE:case_where_none_no_file'
  'in-flight --where: 항목이 없으면 NONE:case_where_none_no_entry'
  'in-flight --where: 깨진 JSON 은 UNKNOWN, exit 0:case_where_broken_json'
  'in-flight --where: jq 가 없으면 UNKNOWN:case_where_no_jq'
  'in-flight --where: 링크가 installPath 를 가리키면 PLUGIN:case_where_symlink_to_plugin'
  'in-flight --where: 링크가 다른 곳을 가리키면 실제 경로로 STALE:case_where_symlink_to_copy'
  'in-flight --where: installPath 가 링크를 거쳐도 PLUGIN:case_where_installpath_via_symlink'
  'in-flight --where: git 밖, gh 없이 돈다:case_where_outside_git_no_gh'
  'in-flight --where: version 이 빈 문자열이어도 PLUGIN:case_where_empty_version'
  'in-flight --where: installPath 가 빈 문자열이면 건너뛴다:case_where_empty_installpath'
  'in-flight --where: CDPATH 가 걸려도 상대 경로 실행이 PLUGIN:case_where_cdpath'
  'in-flight --where: 인자를 주면 exit 2:case_where_rejects_args'
  'in-flight --where: SKILL.md 정적 검사:case_where_skill_static'
  '지시문, 규율 카드 정적 검사:case_dispatch_prose_static'
  '병합 방식 정적 검사:case_merge_method_static'
  '판단 규칙 정적 검사(숫자 상한 없음):case_judgment_static'
  '오케스트레이터 파일 자리, 판단 위임 정적 검사:case_orch_delegation_static'
  'SKILL.md 본문 크기 상한 정적 검사:case_body_size_static'
  '사본 준비, <사본 옵션> 정적 검사(venv):case_copy_prep_static'
  'pr-check CI, 이력, 필수 trailer 정적 검사:case_pr_check_ci_static'
  'CI 전용 시험의 증명 정적 검사:case_ci_proof_static'
  '시험 범위 정적 검사(내부 고리 좁게, 최종 전체 한 번):case_test_scope_static'
  '하네스 대응 정적 검사(harnesses.md, waking.md 의 OpenCode 갈래, 옮긴 lifecycle):case_harnesses_static'
  '감시, 1시간 확인, 라벨 질문, OMP 갈래 정적 검사:case_watch_check_static'
  '계약서 인계 정적 검사(계약서의 자리, 초안, 인계, 리허설, 끝난 것, 선행 줄, 멈춤):case_contract_handoff_static'
  '계약서 사실 출처와 게시 전 대조 정적 검사(출처, 직접 확인, 추론 배제, 게시 전 대조):case_fact_source_static'
  '미룬 일 정적 검사(정의, 받는 이슈, 쓰기, 선행, 끝낸다, 마지막 보고):case_deferred_work_static'
  'in-flight 7 6 -> 0바이트 claim 이 판정을 막지 않는다:case_flight_empty_claim_file'
  'in-flight 7 6 -> 깨진 claim 이 판정을 막지 않는다:case_flight_broken_claim_file'
  'in-flight --claim -> 임시 파일이 남지 않고 새 파일로 바뀐다:case_flight_claim_atomic'
  'in-flight --claim -> 깨진 자기 세션 파일이면 실패하고 아무것도 남기지 않는다:case_flight_claim_broken_self'
  'in-flight --claim -> 0바이트 자기 세션 파일이면 실패하고 아무것도 남기지 않는다:case_flight_claim_empty_self'
  'in-flight --claim -> pid 없는 자기 세션 파일이면 실패하고 아무것도 남기지 않는다:case_flight_claim_nopid_self'
  'in-flight --claim -> 표시 자리가 디렉터리면 실패하고 아무것도 더하지 않는다:case_flight_claim_dir_slot'
  'in-flight OpenCode 판별: 가장 가까운 조상이 opencode 면 OpenCode(먼 Claude Code 세션보다 앞선다):case_oc_detect_parent'
  'in-flight OpenCode 판별: 세션 파일 조상이 더 가까우면 Claude Code:case_oc_detect_nearer_claude'
  'in-flight OpenCode 판별: IN_FLIGHT_HARNESS=claude 면 opencode 조상이 있어도 Claude Code:case_oc_detect_env_claude'
  'in-flight OpenCode 판별: 조상에 둘 다 없으면 Claude Code 경로:case_oc_detect_neither'
  'in-flight OpenCode 판별: 모르는 IN_FLIGHT_HARNESS 는 exit 2:case_oc_detect_bad_env'
  'in-flight OpenCode --agent -> 새 메시지면 WORKING, 기록 <db>#<id>:case_oc_agent_working'
  'in-flight OpenCode --agent -> 마지막 메시지가 20분 전이면 STALLED:case_oc_agent_stalled'
  'in-flight OpenCode --agent -> 세션이 없으면 UNKNOWN:case_oc_agent_unknown'
  'in-flight OpenCode --agent -> background 셸이 metadata 에 적은 sh_ id 의 .out 이 흔적(남의 것, 포그라운드는 아니다):case_oc_agent_shell_out'
  'in-flight OpenCode --agent -> 마지막 assistant 의 error 가 API 오류 근거 줄:case_oc_agent_api_error'
  'in-flight OpenCode --agent -> 셸 출력에 나온 남의 sh_ id 는 흔적이 아니다:case_oc_agent_shell_listing'
  'in-flight OpenCode --agent -> title, metadata 글에 든 남의 sh_ id 는 흔적이 아니다:case_oc_shell_id_title_text'
  'in-flight OpenCode --agent -> metadata.output 목록의 남의 sh_ id 는 흔적이 아니다:case_oc_shell_id_metadata_listing'
  'in-flight OpenCode --agent -> background 셸의 metadata.pid 마다 셸 PID 근거 줄(경로를 인자에 담은 남의 프로세스는 아니다):case_oc_agent_shell_pid'
  'in-flight OpenCode --agent -> 정수가 아닌 metadata.pid 는 셸 PID 근거 줄이 되지 않는다:case_oc_agent_shell_pid_not_int'
  'in-flight OpenCode --agent -> metadata.pid 가 1, 0, -5 면 셸 PID 근거 줄이 되지 않는다:case_oc_agent_shell_pid_guard'
  'in-flight OpenCode --agent -> 같은 셸이 기록에 두 번 나와도 셸 PID 근거 줄은 하나:case_oc_agent_shell_pid_dedupe'
  'in-flight OpenCode --agent -> 기록 시각보다 먼저 뜬 프로세스의 pid 는 판정 불가(재사용 가능):case_oc_agent_shell_pid_reuse'
  'in-flight OpenCode --agent -> 다른 사용자의 프로세스 pid 는 판정 불가(다른 사용자):case_oc_agent_shell_pid_other_user'
  'in-flight OpenCode --agent -> 하루 전 기록의 pid 를 쓰는 남의 프로세스는 판정 불가(재사용 가능):case_oc_agent_shell_pid_reuse_old'
  'in-flight OpenCode --agent -> 기록 시각 뒤에 뜨고 args 에 기록된 명령(앞 40자)이 있으면 살아 있음:case_oc_agent_shell_pid_command'
  'waking.md 의 kill_tree 는 셸 pid 의 손자까지 멈춘다:case_waking_kill_tree'
  'in-flight OpenCode --agent -> title 이 통째로 sh_ id 면 흔적:case_oc_shell_id_title'
  'in-flight OpenCode --agent -> metadata 안쪽 값이 통째로 sh_ id 면 흔적:case_oc_shell_id_metadata_nested'
  'in-flight OpenCode content 가 목록이 아니면 셸 도구 없음(--agent, --peers 가 멈추지 않는다):case_oc_content_not_list'
  'in-flight OpenCode --agent --after -> 깨움 뒤 응답, 응답 없음, 판정 불가:case_oc_agent_wake_reply'
  'in-flight OpenCode --peers -> 최상위 산 세션만, 자기 세션 빼고, Claude Code 세션도 함께:case_oc_peers'
  'in-flight OpenCode 메시지 없는 세션은 건너뛰고 옆 세션은 판정, --agent 는 기록 없음:case_oc_empty_session'
  'in-flight OpenCode 아는 type 이 없는 세션만 판정 불가(MAYBE, --peers 근거, --agent UNKNOWN):case_oc_unknown_types'
  'in-flight OpenCode ps 로 opencode 프로세스를 못 읽으면 판정과 --peers 는 exit 2:case_oc_ps_unusable'
  'in-flight OpenCode opencode 조상이 있는데 ps 에 opencode 가 없으면 exit 2:case_oc_ps_no_opencode'
  'in-flight OpenCode 이상한 행(surrogate, 깊은 중첩)은 그 세션에서 끝나고 판정, --peers 는 exit 0:case_oc_odd_rows'
  'in-flight OpenCode 5 -> 셸 workdir 이면 BUSY, 셸 command 면 MAYBE:case_oc_busy_maybe'
  'in-flight OpenCode 7 -> 이 저장소 세션의 맨 #7 은 MAYBE:case_oc_ask_same_repo'
  'in-flight OpenCode 7 -> 다른 저장소 세션의 맨 #7 은 짚지 않는다:case_oc_ask_other_repo_bare'
  'in-flight OpenCode 7 -> 다른 저장소 세션의 o/r#7 은 MAYBE:case_oc_ask_other_repo_qualified'
  'in-flight OpenCode --claim -> exit 0, Claude Code 경로는 BUSY, 같은 sessionId 는 자기 것:case_oc_claim'
  'in-flight OpenCode --claim -> OPENCODE_SESSION_ID 가 없으면 sessionId -:case_oc_claim_no_session_id'
  'in-flight OpenCode --claim -> 물려받은 OPENCODE_SESSION_ID 가 있어도 Claude Code 경로는 BUSY:case_oc_inherited_env_claude'
  'in-flight OpenCode --peers -> claim 은 sessionId 로 그 세션에만:case_oc_peers_claim_by_session'
  'in-flight AGENT_DISPATCH_STATE_DIR -> claim 자리를 옮겨도 --claim/--release/판정/--peers 가 같다:case_state_dir_env'
  'in-flight 5 -> claim 의 sessionId 가 문자열이 아니어도 BUSY 와 --peers claim:case_claim_sessionid_not_string'
  'in-flight OpenCode 쓰는 열이 없으면 --agent UNKNOWN 과 이유, 판정과 --peers 는 exit 2:case_oc_schema_column'
  'in-flight OpenCode DB 가 없으면 --agent UNKNOWN 과 이유, 판정과 --peers 는 exit 2:case_oc_no_db'
  'in-flight OpenCode python3 가 없으면 --agent UNKNOWN 과 이유, 판정과 --peers 는 exit 2:case_oc_no_python'
  'in-flight OpenCode --where -> ~/.agents/skills symlink 가 이 디렉터리면 PLUGIN:case_oc_where_plugin'
  'in-flight OpenCode --where -> 내용이 같은 symlink 대상이면 SAME:case_oc_where_same'
  'in-flight OpenCode --where -> 내용이 다른 symlink 대상이면 STALE:case_oc_where_stale'
  'in-flight OpenCode --where -> symlink 가 없으면 NONE:case_oc_where_none'
  'in-flight OMP --where -> agents skills symlink가 설치본이면 PLUGIN:case_oc_where_omp'
  'in-flight 저장소 대조 -> 다른 저장소의 같은 번호 브랜치로 HELD 를 내지 않는다:case_flight_repo_false_held'
  'in-flight 저장소 대조 -> 근거가 없어도 FREE 나 (없음) 대신 exit 2:case_flight_repo_false_free'
  'in-flight 저장소 대조 -> stderr 에 remote URL 의 토큰이 없다:case_flight_repo_hides_token'
  'in-flight 저장소 대조 -> 경로 끝만 비슷하면 거부:case_flight_repo_similar_tail'
  'in-flight 저장소 대조 -> scp 꼴 remote:case_flight_repo_scp'
  'in-flight 저장소 대조 -> ssh.github.com:443 과 끝 /:case_flight_repo_ssh_port'
  'in-flight 저장소 대조 -> 대소문자를 가리지 않는다:case_flight_repo_case'
  'in-flight 저장소 대조 -> --repo HOST/o/r:case_flight_repo_host'
  'in-flight 저장소 대조 -> fork 의 upstream remote:case_flight_repo_upstream'
  'in-flight 저장소 대조 -> remote 가 없으면 견주지 않는다:case_flight_repo_no_remote'
  'in-flight 저장소 대조 -> --repo 를 생략하면 견주지 않는다:case_flight_repo_omitted'
  'in-flight 저장소 대조 -> --claim/--release 는 견주지 않는다:case_flight_repo_claim_release'
  'in-flight 저장소 대조 -> 이름이 바뀐 저장소는 gh 정식 이름으로:case_flight_repo_renamed'
  'in-flight 저장소 대조 -> gh 가 지면 거부한다:case_flight_repo_gh_fails'
  'in-flight 저장소 대조 -> remote 의 이름을 gh 가 못 읽으면 거부한다:case_flight_repo_remote_gh_fails'
  'in-flight 저장소 대조 -> gh 가 빈 이름을 내면 거부한다:case_flight_repo_gh_empty'
  'in-flight 저장소 대조 -> 이름이 바뀐 저장소의 scp 꼴과 / 로 끝나는 remote:case_flight_repo_renamed_urls'
  'in-flight 저장소 대조 -> 이름이 바뀐 저장소의 --repo HOST/o/old:case_flight_repo_renamed_host'
  'in-flight 저장소 대조 -> 불일치면 git fetch 도 하지 않는다:case_flight_repo_before_fetch'
  'in-flight 저장소 대조 -> 불일치면 죽은 claim 이 남는다:case_flight_repo_keeps_claim'
  'in-flight 저장소 대조 -> claim 키는 대소문자를 가리지 않는다:case_flight_repo_claim_key'
  '정적 검사: in-flight.sh 와 land.sh 의 repo_remote 가 같다:case_static_repo_remote'
  '정적 검사: 빈 배열 펼침 없음:case_static_empty_array'
  '정적 검사: 검사기 자체:case_static_detects'
  '정적 검사: scripts/*.sh 에 기본값을 붙인 $! 펼침 없음:case_static_bang_default'
  '정적 검사: $! 펼침 검사기 자체:case_static_bang_default_detects'
  '정적 검사: scripts/*.sh 의 파이프 뒤 grep -q 없음:case_static_pipe_grep_q'
  '정적 검사: 파이프 뒤 grep -q 검사기 자체:case_static_pipe_grep_q_detects'
  '정적 검사: 스크립트마다 첫 실행 줄이 진짜 bash 가드:case_static_real_bash'
  '정적 검사: 진짜 bash 가드 검사기 자체:case_static_real_bash_detects'
  '진짜 bash 가드가 다시 실행해도 인자, stdin, exit code 가 그대로:case_guard_keeps_call native'
  '진짜 bash 가드가 있어도 -h 출력이 그대로:case_guard_keeps_help'
  '정적 검사: land.sh 의 BLOCKED 줄마다 착륙 결과 표 행:case_land_blocked_rows'
  '정적 검사: BLOCKED 조각 고르기:case_land_blocked_key'
  'wait-prs -h -> 헤더 중간에 낀 주석 줄도 낸다:case_hdr_comment_wait'
  'in-flight -h -> 헤더 중간에 낀 주석 줄도 낸다:case_hdr_comment_flight'
  'wait-prs -h -> 헤더 중간의 빈 줄에서 끊긴다:case_hdr_blank_wait'
  'in-flight -h -> 헤더 중간의 빈 줄에서 끊긴다:case_hdr_blank_flight'
  'ONLY=<라벨> -> 그 경우 하나만 돈다:case_only_one'
  'ONLY=<맞는 것 없음> -> exit 1 과 이유:case_only_no_match'
  'ONLY 가 bash:3.2 경우만 고르면 PASS 나 SKIP 한 번:case_only_32'
  'ONLY 가 bash:3.2 경우를 안 고르면 SKIP 줄이 없다:case_only_32_unselected_no_skip'
  'MUTATE 가 경우를 죽이면 MUTANT KILLED, exit 0:case_mutate_killed'
  'MUTATE 가 주석만 바꾸면 MUTANT SURVIVED, exit 1:case_mutate_survived'
  'MUTATE 가 아무것도 안 바꾸면 exit 2:case_mutate_noop'
  'MUTATE 의 대상, 형식, perl 식이 틀리면 exit 2:case_mutate_bad_input'
  'MUTATE 의 변이를 정적 검사도 본다:case_mutate_static_sees_copy'
  'MUTATE 가 SKILL.md, references 사본을 바꾸면 정적 검사가 그 사본을 본다:case_mutate_docs'
  'MUTATE 가 wait-prs.sh 사본의 네이티브 경우를 죽인다:case_mutate_wait_native'
  'MUTATE 가 docker 경로의 사본도 돌고, 못 돌면 exit 2:case_mutate_wait_docker'
  'MUTATE 일 때 ONLY 에 맞는 것이 없으면 exit 2:case_mutate_no_match'
  'MUTATE 가 하네스 자신의 안쪽 실행에 새지 않는다:case_mutate_meta_inherit'
  'ONLY 가 올바른 ERE 가 아니면 exit 2 와 이유:case_only_bad_ere'
  'JOBS 는 차례로 돈 것과 라벨 집합, 마지막 줄이 같다:case_jobs_same_as_sequential'
  'JOBS 가 0, 글자면 exit 2, 빈 값은 1 과 같다:case_jobs_values'
  'JOBS 가 고른 경우보다 커도 통과한다:case_jobs_more_than_cases'
  'JOBS 로 돌려도 ONLY, MUTATE 의 오류는 같고 한 번이다:case_jobs_validation_errors'
  'JOBS 로 돌려도 MUTANT 판정은 한 번이다:case_jobs_mutant_verdict'
  'JOBS 조각이 죽으면 판정하지 않는다:case_jobs_dead_shard'
  'JOBS 조각이 경우를 빠뜨리면 판정하지 않는다:case_jobs_missed_case'
  'JOBS 부모가 TERM 을 받으면 남는 것이 없다:case_jobs_term'
  'JOBS 부모나 그룹이 HUP, INT, TERM 을 받아도 남는 것이 없다:case_jobs_signals'
  'JOBS 조각을 띄우자마자 신호가 와도 그 조각을 끝낸다:case_jobs_early_signal'
  'JOBS 늦게 쓰는 자손을 기다려 지운다:case_jobs_late_writer'
  'JOBS 부모를 잃은 자손도 끝낸다:case_jobs_orphan'
  'JOBS TERM 을 무시하는 자손은 KILL 로 끝낸다:case_jobs_stubborn'
  'JOBS 조각의 SKIP 을 센다:case_jobs_skip_counted'
  'JOBS 조각은 뒤에서 띄워도 SIGINT 를 받는다:case_jobs_background_int'
  '바깥의 JOBS 가 하네스 자신의 안쪽 실행에 새지 않는다:case_jobs_inner_env'
)
# bash:3.2 컨테이너에서 같은 경우를 돌린다(3.2 의 빈 배열 동작은 4.0~4.3 과 같다)
CASES_32=(
  'wait-prs --other 5 -> MERGED 5:case_wait_other_merged'
  'wait-prs 7 -> CONFLICTING 7:case_wait_mine_conflicting'
  'wait-prs 피드백: --since 와 --other 를 함께:case_fb_since_32'
  '진짜 bash 가드가 다시 실행해도 인자, stdin, exit code 가 그대로:case_guard_keeps_call'
)

# ONLY=<ERE> -- 라벨(PASS/FAIL 줄에 찍히는 글)이 맞는 경우만 돈다. 배열은 그대로 두고 루프에서 거른다.
selected() { [ -z "${ONLY:-}" ] || [[ $1 =~ $ONLY ]]; }
shard_takes() { [ -z "$SHARD_I" ] || [ $((SHARD_SEQ++ % SHARD_N)) = "$SHARD_I" ]; }  # 고른 경우마다 한 번 부른다
shards_kill() { # 조각과 그 자손이 하나도 없을 때까지 끝낸다. 조각은 제 프로세스 그룹의 우두머리라, 부모가 먼저 죽은 자손도 그룹으로 찾는다.
  # TERM 은 프로세스마다 한 번만 보낸다(거듭 보내면 자손의 trap 이 끝없이 다시 돈다). 5초 넘게 버티면 KILL
  # $! 는 띄웠지만 아직 SHARD_PIDS 에 적지 못한 조각이다
  local seen sent=" " live new p n=0
  set +u; seen="${SHARD_PIDS[*]-} $!"; set -u # bash 3.2 의 set -u 는 뒤로 띄운 것이 아직 없는 $! 에서 죽는다
  while [ -n "$seen" ]; do
    live=$(ps -A -o pid=,ppid=,pgid=,stat= | awk -v p="$seen" 'BEGIN { split(p, a, " "); for (i in a) up[a[i]] = 1 }
      { pid[NR] = $1; pp[NR] = $2; pg[NR] = $3; st[NR] = $4 }
      END { do { more = 0; for (i = 1; i <= NR; i++) if (!(pid[i] in up) && (pp[i] in up || pg[i] in up)) more = up[pid[i]] = 1 } while (more)
        for (i = 1; i <= NR; i++) if (pid[i] in up && st[i] !~ /^Z/) printf "%s ", pid[i] }')
    [ -n "$live" ] || break
    new=''; for p in $live; do case $sent in *" $p "*) ;; *) new="$new $p" ;; esac; done
    seen="$seen $live" sent="$sent$new " n=$((n + 1))
    # shellcheck disable=SC2086  # pid 목록을 낱낱의 인자로 넘긴다
    if [ $n -ge 100 ]; then kill -KILL $live 2>/dev/null; elif [ -n "$new" ]; then kill -TERM $new 2>/dev/null; fi
    sleep 0.05
  done
  wait
}
# 조각의 임시 디렉터리는 부모의 것 안에 두어 부모가 한 번에 지운다. 뒤에서 띄운 셸은 SIGINT, SIGQUIT 를 무시한 채 시작하고 bash 는 그것을 되살리지 못한다. 그래서 perl 이 되살리고 bash 로 바뀐다.
run_shards() {
  local i s
  # 정리하는 동안 온 신호는 무시한다(rm 도 물려받는다). 조각은 다른 그룹이라 터미널이 닫힐 때의 HUP 도 부모가 전한다
  # shellcheck disable=SC2064  # s 는 지금 펼친다
  for s in HUP:129 INT:130 TERM:143; do trap "trap '' HUP INT TERM; shards_kill; exit ${s#*:}" "${s%:*}"; done
  for ((i = 0; i < JOBS_N; i++)); do
    mkdir "$TMP/shard_$i"
    env -u JOBS HARNESS_SHARD="$$ $i $JOBS_N $TMP/shard_$i.tally" TMPDIR="$TMP/shard_$i" perl -e 'setpgrp(0, 0); $SIG{INT}="DEFAULT"; $SIG{QUIT}="DEFAULT"; exec @ARGV' \
      "$BASH" "${BASH_SOURCE[0]}" >"$TMP/shard_$i.out" 2>"$TMP/shard_$i.err" &
    SHARD_PIDS[i]=$!
  done
}
collect_shards() { # <고른 경우 수> -- 조각의 출력을 조각 순서로 내고 PASS, FAIL, SKIP 을 더한다. 조각이 죽었거나 돈 수가 모자라면 1
  local i rc ran p f s total=0 broken=0
  for ((i = 0; i < JOBS_N; i++)); do
    wait "${SHARD_PIDS[i]}"; rc=$?
    unset "SHARD_PIDS[i]"
    cat "$TMP/shard_$i.out"; cat "$TMP/shard_$i.err" >&2
    if [ $rc = 0 ] && [ -f "$TMP/shard_$i.tally" ]; then
      read -r ran p f s < "$TMP/shard_$i.tally"
      total=$((total + ran)) PASS=$((PASS + p)) FAIL=$((FAIL + f)) SKIP=$((SKIP + s))
    else
      echo "JOBS: 조각 $i 이 끝까지 돌지 못했다(exit $rc)" >&2; broken=1
    fi
  done
  [ "$total" = "$1" ] || { echo "JOBS: 고른 경우 $1 개 가운데 $total 개만 돌았다" >&2; broken=1; }
  [ $broken = 0 ]
}

n_sel=0 n_sel32=0
if [ -n "${ONLY:-}" ]; then
  [[ x =~ $ONLY ]]; [ $? != 2 ] || { echo "ONLY 가 올바른 정규식이 아니다: '$ONLY'" >&2; exit 2; }
fi
for c in "${CASES[@]}"; do selected "${c%%:case_*}" && n_sel=$((n_sel + 1)); done
for c in "${CASES_32[@]}"; do selected "bash:3.2 ${c%%:case_*}" && n_sel32=$((n_sel32 + 1)); done
if [ $((n_sel + n_sel32)) = 0 ]; then echo "ONLY 에 맞는 경우가 없다: '${ONLY:-}'" >&2; [ -z "${MUTATE:-}" ] && exit 1; exit 2; fi
want32=0 has32=0
if [ -z "${ONLY:-}" ] || [ "$n_sel32" -gt 0 ]; then
  want32=1
  docker image inspect bash:3.2 >/dev/null 2>&1 && has32=1
fi

if [ -z "$SHARD_I" ] && [ "$JOBS_N" -gt 1 ]; then
  run_shards
  collect_shards $((n_sel + has32 * n_sel32)) || { [ -z "${MUTATE:-}" ] && exit 1; exit 2; }
else
  for c in "${CASES[@]}"; do
    label=${c%%:case_*}; rest=case_${c#*:case_}
    selected "$label" && shard_takes || continue
    # shellcheck disable=SC2086
    run_case "$label" $rest
  done
  if [ $has32 = 1 ]; then
    for c in "${CASES_32[@]}"; do
      label=${c%%:case_*}; rest=case_${c#*:case_}
      selected "bash:3.2 $label" && shard_takes || continue
      run_case "bash:3.2 $label" "$rest" docker
    done
  fi
fi
if [ -n "$SHARD_I" ]; then echo "$SHARD_RAN $PASS $FAIL $SKIP" > "$SHARD_TALLY"; exit 0; fi
if [ $want32 = 1 ] && [ $has32 = 0 ]; then SKIP=$((SKIP + 1)); echo 'SKIP bash:3.2 (이미지 없음)'; fi

printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
if [ -n "${MUTATE:-}" ]; then
  if [ $((PASS + FAIL)) = 0 ]; then echo "MUTATE: 아무 경우도 돌지 않았다(판정할 수 없다)" >&2; exit 2; fi
  if [ "$FAIL" != 0 ]; then echo "MUTANT KILLED ($MUTATE)"; exit 0; fi
  echo "MUTANT SURVIVED ($MUTATE)"; exit 1
fi
[ "$FAIL" = 0 ]
