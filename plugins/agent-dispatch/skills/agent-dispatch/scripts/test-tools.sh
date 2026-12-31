#!/usr/bin/env bash
# land.sh, pr-check.sh, temp-tree.sh, mutate.sh, frontier.sh 의 시험 하네스. 네트워크를 쓰지 않는다.
# gh 는 PATH 의 스텁(상태 파일로 움직인다), git 은 진짜이고 원격은 임시 bare 저장소다.
#
#   bash plugins/agent-dispatch/skills/agent-dispatch/scripts/test-tools.sh
#   ONLY='land' bash .../test-tools.sh       라벨이 ERE 에 맞는 경우만 돈다(맞는 것이 없으면 exit 1)
#   JOBS=8 bash .../test-tools.sh            경우를 8개 프로세스로 나눠 동시에 돈다(1 이상의 정수, 기본 1). ONLY 와 함께 쓴다
#
# 경우를 더하는 법: t_<이름>() 를 쓰고 CASES 에 이름을 적는다. 안에서 setup_repo 로 저장소를 만들고,
# run <스크립트> [인자...] 로 돌린 뒤 expect_* 로 대조한다. gh 상태는 pr <N> <필드>=<값>... 으로 둔다.
[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0" "$@"
set -uo pipefail

SCRIPTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
JOBS_N=${JOBS:-1}
case $JOBS_N in *[!0-9]*) JOBS_N=0 ;; esac
JOBS_N=$((10#$JOBS_N))
[ "$JOBS_N" -ge 1 ] || { echo "JOBS 는 1 이상의 정수여야 한다: '$JOBS'" >&2; exit 2; }
SHARD_I='' SHARD_N=1 SHARD_TALLY='' SHARD_SEQ=0 SHARD_PIDS=()
# 조각 번호는 띄운 부모가 적은 것만 읽는다(밖에서 새어 든 값이면 합계 없이 끝나 거짓 초록이 된다)
case ${HARNESS_SHARD:-} in "$PPID "*) read -r _ SHARD_I SHARD_N SHARD_TALLY <<<"$HARNESS_SHARD" ;; esac
unset HARNESS_SHARD
BIN=$ROOT/bin; mkdir -p "$BIN"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_NOSYSTEM=1 HOME=$ROOT
git config --global init.defaultBranch main
git config --global advice.detachedHead false

# gh 스텁. 상태: $ST/pr_<N>.json, $ST/merge_err, $ST/repo.json(repo view --json 의 병합 설정, $ST/fail_repo_view 면 exit 1), $ST/issue_<N>, $ST/mseq_<N>(mergeable 을 차례로 낸다),
# $ST/sub_issues.json, $ST/search.json, $ST/fail_json_<필드>(pr view --json <필드> 가 exit 1). 받은 호출은 $ST/calls 에 한 줄씩 남는다. $ST/issue_<N> 내용이 FAIL 이면 조회가 exit 1 이다.
# opt-in: $ST/live_head(내용은 bare 원격 경로)가 있으면 headRefOid 를 그 원격의 head 브랜치에서 읽고, 병합은 base 를 그 HEAD 로
# 앞당긴다(--squash 면 HEAD 의 트리로 base 하나만 부모인 병합 커밋을 만들어 base 를 그것으로 옮긴다). $ST/on_merge_<N> 은 병합 호출마다 한 줄 "<move|stay> [gh 오류]" 를 꺼내 move 면 base 에 빈 커밋을 올리고, 그 오류
# (없으면 "Base branch was modified")로 exit 1. $ST/merge_hook 이 있으면 병합 호출의 맨 앞에서 sh 로 돌린다.
# api graphql: -f oid=<sha> 의 $ST/rollup_<sha>.json(그 커밋 object 의 JSON, 없으면 exit 1)을 응답으로 감싸 --jq 를 진짜 jq 로 적용한다.
# 응답 뒤 $ST/rollup_<sha>.next 가 있으면 그것이 다음 응답이 되고, $ST/graphql_hook 이 있으면 sh 로 돌린다. 질의는 $ST/graphql_query 에 남는다.
cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
st=${ST:?}
echo "$*" >> "$st/calls"
arg() { local k=$1; shift; while [ $# -gt 0 ]; do [ "$1" = "$k" ] && { echo "$2"; return; }; shift; done; }
jqf=$(arg --jq "$@")
emit() { if [ -n "$jqf" ]; then jq -r "$jqf"; else cat; fi; }
setf() { local f=$st/pr_$1.json t; t=$(mktemp); jq "$2" "$f" > "$t" && mv "$t" "$f"; }
field() { jq -r ".$2" "$st/pr_$1.json"; }
bare() { git --git-dir="$(cat "$st/live_head")" "$@"; }
live() { [ ! -f "$st/live_head" ] || [ "$(field "$1" state)" = MERGED ] || setf "$1" ".headRefOid=\"$(bare rev-parse "refs/heads/$(field "$1" headRefName)")\""; }
on_merge() {
  local f=$st/on_merge_$1 ev msg b old
  [ -s "$f" ] || return 0
  ev=$(head -1 "$f"); sed -i 1d "$f"; b=refs/heads/$(field "$1" baseRefName)
  msg=${ev#* }; [ "$msg" != "$ev" ] || msg="GraphQL: Base branch was modified. Review and try the merge again. (mergePullRequest)"
  if [ "${ev%% *}" = move ]; then old=$(bare rev-parse "$b"); bare update-ref "$b" "$(bare commit-tree "$old^{tree}" -p "$old" -m moved)"; fi
  echo "$msg" >&2; exit 1
}
case "$1 $2" in
  "pr view")
    n=$3; f=$st/pr_$n.json; [ -f "$f" ] || { echo "no PR $n" >&2; exit 1; }
    [ ! -f "$st/fail_json_$(arg --json "$@")" ] || { echo "gh: could not read $(arg --json "$@")" >&2; exit 1; }
    live "$n"
    if [ -s "$st/mseq_$n" ]; then m=$(head -1 "$st/mseq_$n"); sed -i 1d "$st/mseq_$n"; setf "$n" ".mergeable=\"$m\""; fi
    [ ! -f "$st/merge_on_view_$n" ] || setf "$n" '.state="MERGED" | .mergeCommit={"oid":"feedface0000"}'
    emit < "$f" ;;
  "pr ready") setf "$3" '.isDraft=false' ;;
  "pr merge")
    n=$3; [ ! -f "$st/merge_hook" ] || sh "$st/merge_hook"
    : >> "$st/calls"
    [ ! -f "$st/merge_err" ] || { cat "$st/merge_err" >&2; exit 1; }
    live "$n"; on_merge "$n"
    want=$(arg --match-head-commit "$@"); head=$(field "$n" headRefOid)
    [ "$want" = "$head" ] || { echo "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)" >&2; exit 1; }
    if [ -f "$st/live_head" ]; then
      b=refs/heads/$(field "$n" baseRefName); mc=$head
      case " $* " in *" --squash "*) mc=$(bare commit-tree "$head^{tree}" -p "$(bare rev-parse "$b")" -m squash) ;; esac
      bare update-ref "$b" "$mc"; setf "$n" ".state=\"MERGED\" | .mergeCommit={\"oid\":\"$mc\"}"
    else
      setf "$n" '.state="MERGED" | .mergeCommit={"oid":"cafebabe1234"}'
    fi ;;
  "pr close") setf "$3" '.state="CLOSED"' ;;
  "issue comment") cp "$(arg --body-file "$@")" "$st/comment_$3" ;;
  "issue view")
    if [ -f "$st/issue_$3" ]; then [ "$(cat "$st/issue_$3")" != FAIL ] || { echo "gh: issue $3 not found" >&2; exit 1; }; cat "$st/issue_$3"; else echo OPEN; fi ;;
  "repo view")
    case " $* " in
      *" defaultBranchRef "*) echo main ;;
      *" nameWithOwner "*)
        case $3 in -*) emit < "$st/repo.json"; exit 0 ;; esac
        [ ! -f "$st/fail_name" ] || { echo "gh: could not resolve to a Repository" >&2; exit 1; }
        n=$(awk -v a="$3" '$1 == a { print $2 }' "$st/names" 2>/dev/null)   # names: <물은 이름> <정식 이름|FAIL(진다)|EMPTY(빈 답)>
        case $n in FAIL) echo "gh: could not resolve to a Repository" >&2; exit 1 ;; EMPTY) exit 0 ;; esac
        echo "${n:-$3}" ;;
      *) [ ! -f "$st/fail_repo_view" ] || { echo "gh: could not read repository" >&2; exit 1; }; emit < "$st/repo.json" ;;
    esac ;;
  "api repos/"*labels/*)
    label=${2##*/}
    if [ -f "$st/missing_labels" ] && grep -qx -- "$label" "$st/missing_labels"; then echo '{"message":"Not Found","documentation_url":"https://docs.github.com/rest","status":"404"}'; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
    if [ -f "$st/fail_labels" ]; then echo '{"message":"Server Error","status":"502"}'; echo "gh: Server Error (HTTP 502)" >&2; exit 1; fi
    label=$(printf '%s' "$label" | perl -pe 's/%([0-9A-F]{2})/chr hex $1/ge')
    echo "{\"name\":\"$label\"}" ;;
  "api repos/o/r")
    if [ -f "$st/missing_repo" ]; then echo '{"message":"Not Found","status":"404"}'; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
    echo '{"full_name":"o/r"}' ;;
  "api repos/o/r/issues/"[0-9]*)
    n=${2##*/}; [ -f "$st/issue_$n.json" ] || { echo "gh: issue $n not found" >&2; exit 1; }; cat "$st/issue_$n.json" ;;
  "api graphql")
    shift
    oid=''; for a in "$@"; do case $a in oid=*) oid=${a#oid=} ;; query=*) printf '%s\n' "${a#query=}" > "$st/graphql_query" ;; esac; done
    f=$st/rollup_$oid.json; [ -f "$f" ] || { echo "gh stub: rollup 이 없는 oid: $oid" >&2; exit 1; }
    printf '{"data":{"repository":{"object":%s}}}\n' "$(cat "$f")" | emit
    [ ! -f "$st/rollup_$oid.next" ] || mv "$st/rollup_$oid.next" "$f"
    [ ! -f "$st/graphql_hook" ] || sh "$st/graphql_hook" ;;
  "api user") echo me ;;
  *)
    case " $* " in
      *" -X PATCH "*pulls/*) all="$*"; n=${all##*pulls/}; n=${n%% *}; b=$(arg -f "$@"); setf "$n" ".baseRefName=\"${b#base=}\"" ;;
      *sub_issues*) cat "$st/sub_issues.json" ;;
      *search/issues*) [ ! -f "$st/fail_search" ] || exit 1; arg -f "$@" > "$st/search_q"; cat "$st/search.json" ;;
      *) echo "gh stub: 모르는 호출: $*" >&2; exit 1 ;;
    esac ;;
esac
STUB
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH" LAND_POLL=0 PR_CHECK_POLL=0

PASS=0 FAIL=0 CASE='' BAD=0 OUT='' ERR='' RC=0
bad() { [ $BAD = 1 ] || printf 'FAIL %s: %s\n' "$CASE" "${1//$'\n'/ }"; BAD=1; }
expect_rc() { [ "$RC" = "$1" ] || bad "exit $1 이어야 하는데 $RC (out: $OUT) (err: $ERR)"; }
expect_last() { [ "$(printf '%s\n' "$OUT" | tail -1)" = "$1" ] || bad "마지막 줄이 '$1' 이어야 하는데 '$(printf '%s\n' "$OUT" | tail -1)'"; }
expect_has() { case $OUT in *"$1"*) ;; *) bad "출력에 '$1' 이 없다: $OUT" ;; esac; }
expect_not() { case $OUT in *"$1"*) bad "출력에 '$1' 이 있으면 안 된다: $OUT" ;; esac; }
expect_called() { grep -qF -- "$1" "$ST/calls" 2>/dev/null || bad "gh 호출 '$1' 이 없다: $(tr '\n' '|' < "$ST/calls" 2>/dev/null)"; }
expect_not_called() { ! grep -qF -- "$1" "$ST/calls" 2>/dev/null || bad "gh 호출 '$1' 이 있으면 안 된다: $(tr '\n' '|' < "$ST/calls")"; }
expect_err() { case $ERR in *"$1"*) ;; *) bad "stderr 에 '$1' 이 없다: $ERR" ;; esac; }
expect_path() { [ -e "$1" ] || bad "$1 이 있어야 한다"; }
expect_gone() { [ ! -e "$1" ] || bad "$1 이 없어야 한다"; }

# setup_repo -- $T 아래에 bare 원격 o/r.git, 주 체크아웃 repo, 브랜치 feat 의 worktree wt(커밋 하나, push 됨)를 만든다
setup_repo() {
  T=$(mktemp -d "$ROOT/c.XXXX"); ST=$T/st; mkdir -p "$ST" "$T/o"; export ST
  git init -q --bare "$T/o/r.git"
  git clone -q "$T/o/r.git" "$T/repo" 2>/dev/null
  ( cd "$T/repo" && echo a > a && git add a && git commit -qm init && git push -q origin main
    git worktree add -q "$T/wt" -b feat && cd "$T/wt" && echo b > b && git add b && git commit -qm "feat: b" -m "Closes #5" && git push -q -u origin feat ) >/dev/null 2>&1
  HEAD_SHA=$(git -C "$T/wt" rev-parse HEAD)
  echo '{"rebaseMergeAllowed":true,"squashMergeAllowed":true,"mergeCommitAllowed":false}' > "$ST/repo.json"
  pr 7 state=OPEN isDraft=true headRefOid="$HEAD_SHA" headRefName=feat baseRefName=main mergeable=MERGEABLE
}
pr() { # pr <N> k=v... -- PR 상태 파일을 만들거나 고친다(isDraft 는 불리언)
  local n=$1 f; shift; f=$ST/pr_$n.json; [ -f "$f" ] || echo '{"mergeCommit":null}' > "$f"
  local kv k v t
  for kv in "$@"; do k=${kv%%=*}; v=${kv#*=}; t=$(mktemp)
    if [ "$k" = isDraft ]; then jq ".$k=$v" "$f" > "$t"; else jq --arg v "$v" ".$k=\$v" "$f" > "$t"; fi; mv "$t" "$f"; done
}
run() { local s=$1; shift; ( cd "${RUN_DIR:-$T/repo}" && bash "$SCRIPTS/$s" "$@" ) >"$T/so" 2>"$T/se"; RC=$?; OUT=$(cat "$T/so"); ERR=$(cat "$T/se"); }

# ---- land.sh
t_land_gh() { # draft 를 ready 로 바꾸고, 리뷰한 HEAD 로 rebase 병합하고, 기록을 남기고, 뒷정리한다
  setup_repo; echo "기록" > "$T/ev"
  run land.sh --repo o/r --pr 7 --sha "${HEAD_SHA:0:9}" --issue 5 --evidence "$T/ev"
  expect_rc 0; expect_last "LANDED #7 cafebabe1234 ISSUE #5 OPEN"
  expect_called "pr ready 7"; expect_called "pr merge 7 --repo o/r --rebase --match-head-commit $HEAD_SHA"
  [ "$(cat "$ST/comment_5" 2>/dev/null)" = "기록" ] || bad "검증 기록이 이슈 댓글로 가지 않았다"
  expect_gone "$T/wt"
  git -C "$T/repo" show-ref --verify -q refs/heads/feat && bad "로컬 브랜치가 남았다"
  [ -z "$(git -C "$T/repo" ls-remote --heads origin feat)" ] || bad "원격 브랜치가 남았다"
}
t_land_head_moved() { # 리뷰 뒤 HEAD 가 바뀌면 넣지도 지우지도 않는다
  setup_repo; run land.sh --repo o/r --pr 7 --sha 0123456789
  expect_rc 1; expect_has "BLOCKED #7 PR HEAD 가 검수한 SHA 와 다르다"; expect_not_called "pr merge"; expect_not_called "pr ready"; expect_path "$T/wt"
}
t_land_conflict() {
  setup_repo; pr 7 mergeable=CONFLICTING; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 1; expect_has "충돌"; expect_not_called "pr merge"; expect_path "$T/wt"
}
t_land_unknown_then_ok() { # mergeable 이 UNKNOWN 이면 다시 본다
  setup_repo; pr 7 mergeable=UNKNOWN; printf 'UNKNOWN\nMERGEABLE\n' > "$ST/mseq_7"; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 0; expect_has "LANDED #7"
}
t_land_needs_human() { # 보호 규칙이 승인을 요구하면 exit 3 이고 worktree 를 남긴다
  setup_repo; echo "GraphQL: At least 1 approving review is required by reviewers with write access." > "$ST/merge_err"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 3; expect_has "NEEDS_HUMAN #7"; expect_path "$T/wt"
}
t_land_needs_human_base_policy() { # 보호 규칙이 base branch policy 를 내세워 막으면 exit 3 이고, 판정 줄의 이유는 그 문구가 든 줄이다(마지막 안내 줄이 아니다)
  setup_repo; printf '%s\n' 'X Pull request o/r#7 is not mergeable: the base branch policy prohibits the merge.' 'To have the pull request merged after all the requirements have been met, add the `--auto` flag.' 'To use administrator privileges to immediately merge the pull request, add the `--admin` flag.' > "$ST/merge_err"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 3; expect_last "NEEDS_HUMAN #7 X Pull request o/r#7 is not mergeable: the base branch policy prohibits the merge."; expect_path "$T/wt"
}
t_land_not_mergeable_conflict() { # 충돌로 is not mergeable 이 된 것은 사람 승인이 아니므로 BLOCKED 다
  setup_repo; echo "X Pull request o/r#7 is not mergeable: the merge commit cannot be cleanly created." > "$ST/merge_err"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 1; expect_last "BLOCKED #7 gh pr merge 실패: X Pull request o/r#7 is not mergeable: the merge commit cannot be cleanly created."
}
t_land_merge_fail() { # 그 밖의 병합 실패는 BLOCKED
  setup_repo; echo "something else broke" > "$ST/merge_err"; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 1; expect_has "BLOCKED #7 gh pr merge 실패: something else broke"; expect_path "$T/wt"
}
t_land_gh_transient() { # 저장소 명령 없이도 base 이동 경합(Base branch was modified)은 같은 HEAD 로 다시 병합한다
  setup_repo; echo stay > "$ST/on_merge_7"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 0; expect_has "LANDED #7"; expect_not "NEEDS_HUMAN"; expect_merges 2
}
t_land_gh_transient_limit() { # 다시 하는 횟수는 LAND_ROUNDS 가 정하고, 넘으면 BLOCKED 다
  setup_repo; printf 'stay\nstay\nstay\n' > "$ST/on_merge_7"
  LAND_ROUNDS=2 run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 1; expect_last "BLOCKED #7 base 가 움직여 2번 다시 했다"; expect_merges 2
  : > "$ST/calls"; printf 'stay\nstay\nstay\nstay\n' > "$ST/on_merge_7"
  LAND_ROUNDS=3 run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 1; expect_last "BLOCKED #7 base 가 움직여 3번 다시 했다"; expect_merges 3
}
t_land_gh_retry_mergeable() { # 다시 하기 전에 mergeable 을 다시 읽는다
  setup_repo; printf 'stay\nstay\n' > "$ST/on_merge_7"; printf 'MERGEABLE\nCONFLICTING\n' > "$ST/mseq_7"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 1; expect_has "충돌"; expect_merges 1
  setup_repo; printf 'stay\n' > "$ST/on_merge_7"; printf 'MERGEABLE\nUNKNOWN\nMERGEABLE\n' > "$ST/mseq_7"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 0; expect_has "LANDED #7"; expect_merges 2
}
t_land_gh_rounds_arg() { # gh 길도 LAND_ROUNDS 를 검증하고 --via 는 검증하지 않는다
  setup_repo; LAND_ROUNDS=x run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"; expect_rc 2
  LAND_ROUNDS=0 run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"; expect_rc 2
  LAND_ROUNDS=x run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --via true; expect_rc 1
}
t_land_gh_head_modified() { # 병합 직전에 HEAD 가 바뀌었다는 오류는 사람 승인이 아니라 BLOCKED 다
  setup_repo; echo "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)" > "$ST/merge_err"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 1; expect_last "BLOCKED #7 PR HEAD 가 병합 직전에 바뀌었다: GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)"
}
t_land_loop_head_modified() { # 고리 길도 같다. PR 브랜치는 검수한 SHA 로 돌아간다
  loop_setup; echo "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)" > "$ST/merge_err"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 1; expect_has "BLOCKED #7 PR HEAD 가 병합 직전에 바뀌었다"; expect_pr_branch "$HEAD_SHA"
}
t_land_method_squash() { # 저장소가 rebase 를 막았으면 squash
  setup_repo; echo '{"rebaseMergeAllowed":false,"squashMergeAllowed":true,"mergeCommitAllowed":false}' > "$ST/repo.json"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"; expect_rc 0; expect_called "pr merge 7 --repo o/r --squash"
}
t_land_method_explicit() { # 설정이 rebase, squash 를 모두 허용해도 --method squash 면 squash 로 넣는다
  setup_repo; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash
  expect_rc 0; expect_called "pr merge 7 --repo o/r --squash --match-head-commit $HEAD_SHA"; expect_not_called "--rebase"
}
t_land_method_disallowed() { # 저장소가 허용하지 않는 --method 는 기록, ready, push, 병합 전에 BLOCKED 다(gh 길, 고리 길)
  setup_repo; echo "기록" > "$T/ev"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --issue 5 --evidence "$T/ev" --method merge
  expect_rc 1; expect_last "BLOCKED #7 저장소가 merge 병합을 허용하지 않는다"
  expect_not_called "pr ready"; expect_not_called "pr merge"; expect_gone "$ST/comment_5"; expect_path "$T/wt"
  loop_setup; echo '{"rebaseMergeAllowed":true,"squashMergeAllowed":false,"mergeCommitAllowed":false}' > "$ST/repo.json"
  base_commit c c
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --pre-merge "$PRE"
  expect_rc 1; expect_last "BLOCKED #7 저장소가 squash 병합을 허용하지 않는다"
  expect_not_called "pr ready"; expect_not_called "pr merge"; expect_pr_branch "$HEAD_SHA"
}
t_land_method_merge() { # 설정이 merge 커밋을 허용하면 --method merge 로 넣는다
  setup_repo; echo '{"rebaseMergeAllowed":true,"squashMergeAllowed":true,"mergeCommitAllowed":true}' > "$ST/repo.json"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method merge
  expect_rc 0; expect_called "pr merge 7 --repo o/r --merge --match-head-commit $HEAD_SHA"
}
t_land_method_unreadable() { # 병합 설정을 읽지 못하면 기록, ready, 병합 전에 BLOCKED 다
  setup_repo; echo "기록" > "$T/ev"; touch "$ST/fail_repo_view"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --issue 5 --evidence "$T/ev"
  expect_rc 1; expect_last "BLOCKED #7 저장소의 병합 방식을 읽지 못했다"
  expect_not_called "pr ready"; expect_not_called "pr merge"; expect_gone "$ST/comment_5"
}
t_land_via() { # 저장소의 착륙 명령을 PR 의 worktree 에서 돌리고 MERGED 를 확인한다. 병합 설정은 읽지 않는다
  setup_repo
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --via "pwd > $T/via_cwd; touch $ST/merge_on_view_7"
  expect_rc 0; expect_has "LANDED #7 feedface0000"; expect_not_called "pr merge"; expect_not_called "repo view"
  [ "$(cat "$T/via_cwd" 2>/dev/null)" = "$(cd "$T" && pwd -P)/wt" ] || bad "착륙 명령이 PR worktree 에서 돌지 않았다: $(cat "$T/via_cwd" 2>/dev/null)"
  expect_gone "$T/wt"
}
t_land_via_fails() {
  setup_repo; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --via "exit 4"
  expect_rc 1; expect_has "착륙 명령이 실패했다"; expect_path "$T/wt"
}
t_land_via_not_merged() { # 착륙 명령이 0 으로 끝나도 MERGED 가 아니면 BLOCKED, 정리하지 않는다
  setup_repo; LAND_TRIES=2 run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --via "true"
  expect_rc 1; expect_has "PR 이 OPEN 다"; expect_path "$T/wt"
}
t_land_stack() { # 마지막 층의 대상을 base 로 바꾸고, 앞 층을 닫고 그 브랜치도 정리한다
  setup_repo
  ( cd "$T/repo" && git worktree add -q "$T/wt0" -b low main && cd "$T/wt0" && echo c > c && git add c && git commit -qm low && git push -q -u origin low ) >/dev/null 2>&1
  pr 6 state=OPEN isDraft=false headRefOid="$(git -C "$T/wt0" rev-parse HEAD)" headRefName=low baseRefName=main mergeable=MERGEABLE
  pr 7 baseRefName=low
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --base main --close-stack 6
  expect_rc 0; expect_called "api -X PATCH repos/o/r/pulls/7 -f base=main"; expect_called "pr close 6 --repo o/r --comment #7 로 들어갔다"
  expect_gone "$T/wt0"; [ -z "$(git -C "$T/repo" ls-remote --heads origin low)" ] || bad "앞 층 원격 브랜치가 남았다"
}
t_land_keep() {
  setup_repo; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --keep
  expect_rc 0; expect_path "$T/wt"; [ -z "$(git -C "$T/repo" ls-remote --heads origin feat)" ] || bad "--keep 이어도 원격 브랜치는 지운다"
}
t_land_cleanup() { # --cleanup 은 MERGED 일 때만 정리한다
  setup_repo; run land.sh --cleanup --repo o/r --pr 7
  expect_rc 1; expect_path "$T/wt"
  pr 7 state=MERGED; echo CLOSED > "$ST/issue_5"; run land.sh --cleanup --repo o/r --pr 7 --issue 5
  expect_rc 0; expect_last "CLEANED #7 ISSUE #5 CLOSED"; expect_gone "$T/wt"
}
t_land_args() {
  setup_repo
  run land.sh --repo o/r --pr 7; expect_rc 2
  run land.sh --repo bad --pr 7 --sha "$HEAD_SHA"; expect_rc 2
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --evidence "$T/none"; expect_rc 2
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method fast; expect_rc 2
  run land.sh --cleanup --repo o/r --pr 7 --via x; expect_rc 2
  expect_not_called "pr merge"
}

# ---- land.sh: --repo 와 체크아웃의 저장소 대조
# land_other_origin -- setup_repo 의 origin 을 다른 저장소 me/other 로 바꾼다. 브랜치 feat 은 로컬, origin, worktree 에 그대로다
land_other_origin() {
  setup_repo; mkdir -p "$T/me"; mv "$T/o/r.git" "$T/me/other.git"
  git -C "$T/repo" remote set-url origin "$T/me/other.git"
}
land_names() { printf '%s\n' "$@" > "$ST/names"; }  # '<물은 이름> <정식 이름>'... 없으면 물은 이름 그대로다
expect_land_refused() {
  expect_rc 2; [ -z "$OUT" ] || bad "stdout 이 비어 있어야 한다: $OUT"
  local want="land: --repo o/r 를 가리키는 remote 가 이 체크아웃($T/repo)에 없다. o/r 의 체크아웃에서 다시 돌려라(맞는 체크아웃이면 git remote add 로 더한다)"
  [ "$ERR" = "$want" ] || bad "stderr 가 '$want' 이어야 하는데 '$ERR'"
  expect_path "$T/wt"
  git -C "$T/repo" show-ref --verify -q refs/heads/feat || bad "로컬 브랜치가 지워졌다"
  [ -n "$(git -C "$T/repo" ls-remote --heads origin feat)" ] || bad "원격 브랜치가 지워졌다"
  local w; for w in "issue comment" "pr ready" "pr merge" "-X PATCH" "pr close"; do expect_not_called "$w"; done
}
t_land_repo_mismatch_cleanup() {
  land_other_origin; pr 7 state=MERGED
  run land.sh --cleanup --repo o/r --pr 7
  expect_land_refused
}
t_land_repo_mismatch_landing() {
  land_other_origin; echo "기록" > "$T/ev"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --issue 5 --evidence "$T/ev" --base main --close-stack 6
  expect_land_refused
}
t_land_repo_mismatch_gh_fails() { # 정식 이름을 못 읽으면 같다고 보지 않는다
  land_other_origin; pr 7 state=MERGED; : > "$ST/fail_name"
  run land.sh --cleanup --repo o/r --pr 7
  expect_land_refused
}
t_land_repo_mismatch_remote_gh_fails() { # --repo 는 풀렸는데 remote 의 이름을 못 읽으면 그 remote 를 같다고 보지 않는다
  land_other_origin; pr 7 state=MERGED; land_names 'me/other FAIL'
  run land.sh --cleanup --repo o/r --pr 7
  expect_land_refused
}
t_land_repo_mismatch_upper_host() { # URL 만으로 맞는다(gh 가 져도 통과한다)
  setup_repo; pr 7 state=MERGED; : > "$ST/fail_name"
  run land.sh --cleanup --repo github.com/O/R --pr 7
  expect_rc 0; expect_last "CLEANED #7"
}
t_land_repo_mismatch_fork_renamed() { # origin 은 fork, 이름이 바뀐 upstream 이 맞는 remote 다. 인자 없는 gh repo view 는 upstream 을 고른다
  land_other_origin; pr 7 state=MERGED; land_names 'o/old o/r'
  echo '{"nameWithOwner":"o/r"}' > "$ST/repo.json"
  git init -q --bare "$T/o/old.git"; git -C "$T/repo" remote add upstream "$T/o/old.git"; git -C "$T/repo" push -q upstream main feat
  run land.sh --cleanup --repo o/r --pr 7
  expect_rc 0; expect_last "CLEANED #7"
  [ -n "$(git -C "$T/repo" ls-remote --heads origin feat)" ] || bad "fork(origin)의 브랜치가 지워졌다"
  [ -z "$(git -C "$T/repo" ls-remote --heads upstream feat)" ] || bad "upstream 의 브랜치가 남았다"
}
t_land_repo_mismatch_renamed() { # 이름이 바뀐 저장소는 gh 정식 이름이 같아 통과한다
  land_other_origin; land_names 'me/other o/new' 'o/r o/new'
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 0; expect_has "LANDED #7"; expect_gone "$T/wt"
  [ -z "$(git -C "$T/repo" ls-remote --heads origin feat)" ] || bad "origin 의 브랜치가 남았다"
}
t_land_repo_mismatch_upstream() { # fork 의 origin 말고 upstream 이 맞으면 upstream 의 브랜치를 지운다
  land_other_origin; pr 7 state=MERGED
  git init -q --bare "$T/o/r.git"
  git -C "$T/repo" remote add upstream "$T/o/r.git"
  git -C "$T/repo" push -q upstream main feat
  run land.sh --cleanup --repo o/r --pr 7
  expect_rc 0; expect_last "CLEANED #7"
  [ -z "$(git -C "$T/repo" ls-remote --heads upstream feat)" ] || bad "upstream 의 브랜치가 남았다"
  [ -n "$(git -C "$T/repo" ls-remote --heads origin feat)" ] || bad "origin 의 브랜치가 지워졌다"
}

# ---- land.sh 뒷정리: 이름이 아니라 커밋으로 가른다
TIDY='land.sh --cleanup --repo o/r --pr 7'
FAKE=0123456789012345678901234567890123456789
s12() { git -C "$1" rev-parse --short=12 "$2"; }                      # <트리> <rev>
rtip() { git --git-dir="$T/o/r.git" rev-parse -q --verify --short=12 "refs/heads/$1"; }
quietly() { "$@" >/dev/null 2>&1; }
commit_in() { echo "$2" > "$1/$2"; quietly git -C "$1" add "$2"; quietly git -C "$1" commit -qm "$2"; }   # <트리> <파일이자 제목>
expect_kept() { # L:<로컬 브랜치> | R:<원격 브랜치> | <경로> ...
  local x; for x; do case $x in
    L:*) git -C "$T/repo" show-ref --verify -q "refs/heads/${x#L:}" || bad "로컬 ${x#L:} 가 지워졌다" ;;
    R:*) rtip "${x#R:}" >/dev/null || bad "원격 ${x#R:} 가 지워졌다" ;;
    *) expect_path "$x" ;; esac; done
}
expect_tidied() {
  local x; for x; do case $x in
    L:*) ! git -C "$T/repo" show-ref --verify -q "refs/heads/${x#L:}" || bad "로컬 ${x#L:} 가 남았다" ;;
    R:*) ! rtip "${x#R:}" >/dev/null || bad "원격 ${x#R:} 가 남았다" ;;
    *) expect_gone "$x" ;; esac; done
}
expect_land_lines() { # <줄>... -- stderr 의 "land: " 줄이 이것뿐이다
  local want='' got; [ $# = 0 ] || want=$(printf '%s\n' "$@"); got=$(printf '%s\n' "$ERR" | grep '^land: ')
  [ "$got" = "$want" ] || bad "land: 줄이 '$want' 이어야 하는데 '$got'"
}
MORE='쓸 커밋이면 새 브랜치로 옮기고, 버릴 것이면 손으로 지운다'
LATE='병합 뒤 올라온 커밋이면 새 PR 로 넣고, 버릴 것이면 손으로 지운다'
t_land_tidy_fork_unrelated() { # fork 에서 온 PR: 같은 이름의 무관한 브랜치는 로컬도 원격도 남는다
  setup_repo; pr 7 state=MERGED isCrossRepository=true headRefOid=$FAKE; run $TIDY
  expect_rc 0; expect_last "CLEANED #7"; expect_kept L:feat R:feat "$T/wt"
  expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/wt 를 남긴다: fork 에서 온 PR 이고 이 브랜치의 끝은 PR HEAD ${FAKE:0:12} 이 아니다" \
    "land: #7 원격 브랜치 feat(${HEAD_SHA:0:12}) 를 남긴다: fork 에서 온 PR 이라 그 PR 의 브랜치가 아니다"
}
t_land_tidy_fork_same_tip() { # gh pr checkout 으로 받은 fork PR 의 로컬 브랜치는 지우고, 원격은 끝이 같아도 fork 의 것이 아니니 남긴다
  setup_repo; pr 7 state=MERGED isCrossRepository=true; run $TIDY
  expect_last "CLEANED #7"; expect_tidied L:feat "$T/wt"; expect_kept R:feat
  expect_land_lines "land: #7 원격 브랜치 feat(${HEAD_SHA:0:12}) 를 남긴다: fork 에서 온 PR 이라 그 PR 의 브랜치가 아니다"
}
t_land_tidy_fork_base_name() { # fork 의 main 에서 온 PR 이 fast-forward 로 들어가면 여기의 main 도 끝이 PR HEAD 와 같다. base 는 말없이 둔다
  setup_repo; git --git-dir="$T/o/r.git" symbolic-ref HEAD refs/heads/other; quietly git -C "$T/wt" push origin feat:main; quietly git -C "$T/repo" checkout --detach; quietly git -C "$T/repo" branch -f main feat
  pr 7 state=MERGED isCrossRepository=true headRefName=main; run $TIDY
  expect_last "CLEANED #7"; expect_kept R:main L:main; expect_land_lines
}
t_land_tidy_fork_behind() { # 뒤처진 로컬 develop 은 PR HEAD 에 없는 커밋이 없지만 fork PR 의 것이 아니다
  setup_repo; quietly git -C "$T/repo" worktree add "$T/dev" -b develop main; echo wip > "$T/dev/wip"; pr 7 state=MERGED isCrossRepository=true headRefName=develop; run $TIDY
  expect_last "CLEANED #7"; expect_kept L:develop "$T/dev/wip"
  expect_land_lines "land: #7 로컬 브랜치 develop($(s12 "$T/repo" develop)), worktree $T/dev 를 남긴다: fork 에서 온 PR 이고 이 브랜치의 끝은 PR HEAD ${HEAD_SHA:0:12} 이 아니다"
}
t_land_tidy_late_commits() { # 병합 뒤 올린 커밋과 올리지 않은 커밋
  setup_repo; pr 7 state=MERGED; commit_in "$T/wt" late; quietly git -C "$T/wt" push origin feat; commit_in "$T/wt" later; run $TIDY
  expect_rc 0; expect_last "CLEANED #7"; expect_kept L:feat R:feat "$T/wt/later"
  expect_land_lines "land: #7 로컬 브랜치 feat($(s12 "$T/wt" HEAD)), worktree $T/wt 를 남긴다: PR HEAD ${HEAD_SHA:0:12} 에 없는 커밋이 있다. $MORE" \
    "land: #7 원격 브랜치 feat($(s12 "$T/wt" HEAD~1)) 를 남긴다: 끝이 PR HEAD ${HEAD_SHA:0:12} 이 아니다. $LATE"
}
t_land_tidy_local_merge() { # 올리지 않은 merge 커밋도 PR HEAD 에 없는 커밋이다
  setup_repo; pr 7 state=MERGED; commit_in "$T/repo" c; quietly git -C "$T/repo" push origin main; quietly git -C "$T/wt" merge --no-edit main; run $TIDY
  expect_kept L:feat "$T/wt"; expect_tidied R:feat
}
t_land_tidy_empty_commit() { # 같은 패치의 커밋과 빈 커밋: 빈 커밋은 패치가 없어 패치만 세면 놓친다
  setup_repo; pr 7 state=MERGED; quietly git -C "$T/wt" commit --amend -m same; quietly git -C "$T/wt" commit --allow-empty -m empty; run $TIDY
  expect_kept L:feat "$T/wt"; expect_tidied R:feat
}
t_land_tidy_pushurl() { # push URL 이 다른 저장소면 그 저장소의 같은 커밋도 지우지 않는다
  setup_repo; pr 7 state=MERGED; mkdir "$T/me"; git init -q --bare "$T/me/other.git"; quietly git -C "$T/repo" push "$T/me/other.git" feat; git -C "$T/repo" remote set-url --push origin "$T/me/other.git"; run $TIDY
  expect_last "CLEANED #7"; expect_tidied L:feat "$T/wt"; expect_kept R:feat
  git --git-dir="$T/me/other.git" show-ref --verify -q refs/heads/feat || bad "me/other 의 feat 이 지워졌다"
  expect_land_lines "land: #7 원격 브랜치 feat(${HEAD_SHA:0:12}) 를 남긴다: origin 의 push URL 이 fetch URL 과 다른 저장소 이름이다. 맞는 저장소에서 손으로 지운다"
}
t_land_tidy_loop_rebase() { loop_setup; base_commit c c; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"; expect_rc 0; expect_tidied L:feat R:feat "$T/wt"; case $ERR in *남긴다*|*"떠 두었다"*) bad "남기거나 떠 둔 것이 없어야 한다: $ERR" ;; esac; }
t_land_tidy_loop_squash() { loop_setup; base_commit c c; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --pre-merge "$PRE"; expect_rc 0; expect_tidied L:feat R:feat "$T/wt"; case $ERR in *남긴다*|*"떠 두었다"*) bad "남기거나 떠 둔 것이 없어야 한다: $ERR" ;; esac; }
t_land_tidy_human_then_cleanup() { # 고리가 rebase 한 tip 을 올린 뒤 사람이 넣고 --cleanup: 로컬은 검수한 SHA 다. base 가 문맥 줄을 바꿔도 같은 패치라, 떠 두고 치운다
  patch_setup; base_edit 3s/3/three/; echo "At least 1 approving review is required" > "$ST/merge_err"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true; expect_rc 3; pr 7 state=MERGED; local oid; oid=$(git --git-dir="$T/o/r.git" rev-parse refs/heads/feat); run $TIDY
  expect_last "CLEANED #7"; expect_tidied L:feat R:feat "$T/wt"; expect_saved "$HEAD_SHA" "$oid"
}
t_land_tidy_via_rewrites() { # 착륙 명령이 PR 브랜치를 고쳐 올린다: 병합 뒤의 PR HEAD 로 가른다
  loop_setup; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --via "git commit -q --amend -m x && git push -q -f origin feat && touch $ST/merge_on_view_7"
  expect_rc 0; expect_tidied L:feat R:feat "$T/wt"; expect_land_lines
}
t_land_tidy_push_in_merge() { # 병합하는 사이에 다른 clone 이 PR 브랜치에 올린다
  setup_repo; quietly git clone "$T/o/r.git" "$T/other"; quietly git -C "$T/other" checkout feat
  printf 'cd %s/other && git commit -q --allow-empty -m z && git push -q origin feat\n' "$T" > "$ST/merge_hook"; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"
  expect_rc 0; expect_has "LANDED #7"; expect_kept R:feat; expect_tidied L:feat "$T/wt"
  expect_land_lines "land: #7 원격 브랜치 feat($(rtip feat)) 를 남긴다: 끝이 PR HEAD ${HEAD_SHA:0:12} 이 아니다. $LATE"
}
t_land_tidy_behind_missing() { # 다른 clone 이 올린 커밋이 PR HEAD 고 여기에는 그 객체가 없다: 받아서 가른다
  setup_repo; quietly git clone "$T/o/r.git" "$T/other"; quietly git -C "$T/other" checkout feat; commit_in "$T/other" upd; quietly git -C "$T/other" push origin feat
  pr 7 state=MERGED headRefOid="$(git -C "$T/other" rev-parse HEAD)"; run $TIDY; expect_tidied L:feat R:feat "$T/wt"; expect_land_lines
}
t_land_tidy_head_unfetchable() { # PR HEAD 를 받지 못하면 로컬을 남긴다
  setup_repo; quietly git -C "$T/wt" push origin :refs/heads/feat; pr 7 state=MERGED headRefOid=$FAKE; run $TIDY
  expect_last "CLEANED #7"; expect_kept L:feat "$T/wt"
  expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/wt 를 남긴다: PR HEAD ${FAKE:0:12} 을 받지 못해 견주지 못했다. land.sh --cleanup 으로 다시 부른다"
}
t_land_tidy_remote_gone() { setup_repo; pr 7 state=MERGED; quietly git -C "$T/wt" push origin :refs/heads/feat; run $TIDY; expect_tidied L:feat "$T/wt"; expect_land_lines; }
t_land_tidy_suffix_ref() { # x/feat 은 feat 이 아니다
  setup_repo; pr 7 state=MERGED; quietly git -C "$T/wt" push origin feat:refs/heads/x/feat :refs/heads/feat; run $TIDY; expect_kept R:x/feat; expect_land_lines
}
t_land_tidy_reused_name() { # 정리한 이름으로 다음 PR 을 연 뒤 앞 PR 의 --cleanup 을 다시 부른다
  setup_repo; pr 7 state=MERGED; quietly git -C "$T/wt" reset --hard main; commit_in "$T/wt" next; quietly git -C "$T/wt" push -f origin feat; run $TIDY; expect_kept L:feat R:feat "$T/wt/next"
}
t_land_tidy_stack_low_ahead() { # 스택의 앞 층도 그 PR 의 HEAD 로 가른다
  setup_repo; quietly git -C "$T/repo" worktree add "$T/wt0" -b low main; commit_in "$T/wt0" c; quietly git -C "$T/wt0" push origin low
  pr 6 state=OPEN isDraft=false headRefOid="$(git -C "$T/wt0" rev-parse HEAD)" headRefName=low baseRefName=main mergeable=MERGEABLE; pr 7 baseRefName=low; commit_in "$T/wt0" extra
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --base main --close-stack 6; expect_rc 0; expect_kept L:low "$T/wt0"; expect_tidied R:low L:feat R:feat
  expect_land_lines "land: #6 로컬 브랜치 low($(s12 "$T/wt0" HEAD)), worktree $T/wt0 를 남긴다: PR HEAD $(s12 "$T/wt0" HEAD~1) 에 없는 커밋이 있다. $MORE"
}
t_land_tidy_dirty_saved() { # 커밋하지 않은 변경은 떠 두고 치운다. 되살리면 내용이 같다
  setup_repo; pr 7 state=MERGED; echo wip > "$T/wt/새 파일"; echo staged > "$T/wt/s"; git -C "$T/wt" add s; echo more >> "$T/wt/s"; echo edit >> "$T/wt/$(git -C "$T/wt" ls-files | grep -vx s | head -1)"
  local f; f=$(git -C "$T/wt" diff --name-only | grep -vx s); cp "$T/wt/$f" "$T/want"
  git -C "$T/repo" config user.useConfigOnly true; printf '#!/bin/sh\nexit 1\n' > "$T/repo/.git/hooks/pre-commit"; chmod +x "$T/repo/.git/hooks/pre-commit"
  unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL   # 신원이 없는 환경
  run $TIDY; export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  expect_rc 0; expect_last "CLEANED #7"; expect_tidied L:feat R:feat "$T/wt"
  local ref; ref=$(git -C "$T/repo" for-each-ref --format='%(refname)' refs/land); case $ref in refs/land/7/????????????) ;; *) bad "refs/land/7/<SHA 12자> 하나여야 한다: '$ref'"; return ;; esac
  expect_land_lines "land: #7 worktree $T/wt 의 커밋하지 않은 변경을 $ref 에 떠 두었다. 쓸 것이면 git switch -c <새 브랜치> $ref 로 되살린다. 스테이지에만 있던 내용은 $ref^2 에 있다"
  [ "$(git -C "$T/repo" show "$ref^2:s")" = staged ] || bad "스테이지에만 있던 내용이 없다"
  quietly git -C "$T/repo" worktree add --detach "$T/back"; quietly git -C "$T/back" switch -c again "$ref" || bad "git switch -c 로 되살리지 못한다"
  [ "$(cat "$T/back/새 파일")" = wip ] && [ "$(cat "$T/back/s")" = $'staged\nmore' ] && cmp -s "$T/want" "$T/back/$f" || bad "되살린 내용이 다르다"
  [ "$(git -C "$T/repo" rev-parse again~1)" = "$HEAD_SHA" ] || bad "떠 둔 커밋의 부모가 PR HEAD 가 아니다"
}
t_land_tidy_dirty_ignored() { # 무시된 파일은 변경이 아니다
  setup_repo; pr 7 state=MERGED; echo '*.log' > "$T/repo/.git/info/exclude"; echo l > "$T/wt/a.log"; run $TIDY
  expect_tidied L:feat "$T/wt"; expect_land_lines; [ -z "$(git -C "$T/repo" for-each-ref refs/land)" ] || bad "떠 둘 것이 없다"
}
t_land_tidy_dirty_nested_repo() { # 안쪽 저장소의 내용은 커밋에 담기지 않으니 worktree 를 남긴다
  setup_repo; pr 7 state=MERGED; git init -q "$T/wt/sub"; commit_in "$T/wt/sub" k; run $TIDY
  expect_last "CLEANED #7"; expect_kept L:feat "$T/wt/sub/k"; expect_tidied R:feat; [ "$(git -C "$T/wt" status --porcelain)" = "?? sub/" ] || bad "남긴 worktree 의 스테이지가 바뀌었다"; [ -z "$(git -C "$T/repo" for-each-ref refs/land)" ] || bad "ref 가 생겼다"
  expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/wt 를 남긴다: 안쪽 저장소나 submodule 에 올리지 않은 커밋이나 남은 변경이 있다. 올리거나 옮긴 뒤 land.sh --cleanup 으로 다시 부른다"
  setup_repo; pr 7 state=MERGED; git init -q "$T/lib"; commit_in "$T/lib" v; quietly git clone "$T/lib" "$T/wt/sub"; local was; was=$(staged_entries); run $TIDY; expect_kept L:feat "$T/wt/sub/v"; expect_left "$was"   # 다 올린 것도 PR 에 없는 저장소다
  setup_repo; pr 7 state=MERGED; echo /vendor > "$T/repo/.git/info/exclude"; git init -q "$T/wt/vendor/x"; commit_in "$T/wt/vendor/x" k; run $TIDY; expect_tidied L:feat "$T/wt"; expect_land_lines   # 무시된 것은 세지 않는다
}
t_land_tidy_dirty_submodule() { # submodule 안의 변경도 담기지 않는다
  setup_repo; git init -q "$T/lib"; commit_in "$T/lib" v; quietly git -C "$T/wt" -c protocol.file.allow=always submodule add "$T/lib" lib; quietly git -C "$T/wt" commit -m sub; quietly git -C "$T/wt" push origin feat
  pr 7 state=MERGED headRefOid="$(git -C "$T/wt" rev-parse HEAD)"; echo dirty > "$T/wt/lib/v"; local was; was=$(staged_entries); run $TIDY; expect_last "CLEANED #7"; expect_kept L:feat "$T/wt/lib/v"; expect_left "$was"
}
t_land_tidy_dirty_unreadable() { # 담지 못한 파일이 있으면 남긴다
  setup_repo; pr 7 state=MERGED; echo k > "$T/wt/k"; chmod 000 "$T/wt/k"; local was; was=$(staged_entries); run $TIDY; chmod 600 "$T/wt/k"
  if [ "$(id -u)" = 0 ]; then return; fi
  expect_kept L:feat "$T/wt/k"; expect_left "$was"
}
t_land_tidy_dirty_broken_index() { # git status 가 실패하면 깨끗한 것으로 보지 않는다
  setup_repo; pr 7 state=MERGED; echo wip > "$T/wt/wip"; local ix; ix=$(cd "$T/wt" && git rev-parse --path-format=absolute --git-path index); echo x > "$ix"; run $TIDY
  expect_last "CLEANED #7"; expect_kept L:feat "$T/wt/wip"; expect_tidied R:feat; [ -z "$(saved_ref)" ] && [ "$(cat "$ix")" = x ] || bad "ref 가 생겼거나 index 를 고쳤다"
  expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/wt 를 남긴다: worktree 의 상태를 읽지 못했다. 손으로 본 뒤 지운다"
}
t_land_tidy_gone_dir() { # 디렉터리가 이미 없는 worktree 는 떠 둘 것이 없다. 등록과 브랜치를 지운다
  setup_repo; pr 7 state=MERGED; mv "$T/wt" "$T/moved"; run $TIDY; expect_tidied L:feat R:feat; expect_land_lines
  case $(git -C "$T/repo" worktree list) in *"$T/wt"*) bad "worktree 등록이 남았다" ;; esac
}
GONE_LEFT='커밋하지 않은 스테이지나 올리지 않은 submodule 커밋이 있다. 버릴 것이면 git worktree prune 뒤 land.sh --cleanup 으로 다시 부른다'
t_land_tidy_gone_dir_left() { # 디렉터리만 지운 worktree: 스테이지와 submodule 저장소는 git 디렉터리에 남아 있다
  local d; setup_repo; pr 7 state=MERGED; echo s > "$T/wt/s"; git -C "$T/wt" add s; d=$(git -C "$T/wt" rev-parse --absolute-git-dir); rm -rf "$T/wt"; run $TIDY; expect_kept L:feat "$d/index"
  expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/wt 를 남긴다: 디렉터리는 없지만 $d 에 $GONE_LEFT"
  hidden_submodule; quietly git -C "$T/wt/lib" switch --detach; commit_in "$T/wt/lib" more; bump_submodule more; d=$(git -C "$T/wt/lib" rev-parse --absolute-git-dir); rm -rf "$T/wt"; run $TIDY; expect_kept L:feat "$d"
  hidden_submodule; quietly git -C "$T/wt/lib" switch --detach; commit_in "$T/wt/lib" v2; quietly git -C "$T/wt/lib" push origin HEAD:refs/heads/v2; git -C "$T/repo" config diff.ignoreSubmodules all   # 설정이 숨기는, 스테이지에만 있는 gitlink
  quietly git -C "$T/wt" add -f lib; d=$(git -C "$T/wt" rev-parse --absolute-git-dir); [ -n "$(git -C "$T/wt" diff --cached --ignore-submodules=none)" ] || bad "스테이지가 비었다"; rm -rf "$T/wt"; run $TIDY; expect_kept L:feat "$d/index"
  hidden_submodule; rm -rf "$T/wt"; run $TIDY; expect_tidied L:feat R:feat; expect_land_lines; case $ERR in *fatal:*|*find:*) bad "없는 디렉터리를 훑었다: $ERR" ;; esac
}
BUSY='끝내지 않은 merge 따위나 이 worktree 만의 ref 가 있거나 잠겨 있다. 끝내거나 푼 뒤 land.sh --cleanup 으로 다시 부른다'
t_land_tidy_unfinished() { # 끝내지 않은 merge: git 이 치워 둔 변경(autostash)과 merge 할 커밋은 worktree 의 git 디렉터리에만 있다. git status 에는 나오지 않는다
  local m d; setup_repo; git -C "$T/repo" config merge.autoStash true; echo M > "$T/repo/b"; git -C "$T/repo" add b; quietly git -C "$T/repo" commit -m m; echo precious >> "$T/wt/a"
  quietly git -C "$T/wt" merge main; echo R > "$T/wt/b"; git -C "$T/wt" add b; m=$(git -C "$T/wt" rev-parse -q --verify MERGE_AUTOSTASH) || bad "치워 둔 변경이 없다"; pr 7 state=MERGED; run $TIDY; expect_kept L:feat "$T/wt/b"; [ -z "$(saved_ref)" ] || bad "ref 가 생겼다"
  [ "$(git -C "$T/wt" rev-parse -q --verify MERGE_AUTOSTASH)" = "$m" ] || bad "치워 둔 변경이 사라졌다"; expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/wt 를 남긴다: $BUSY"
  for m in MERGE_HEAD MERGE_AUTOSTASH CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG NOTES_MERGE_PARTIAL rebase-merge rebase-apply sequencer locked; do setup_repo; pr 7 state=MERGED; echo w > "$T/wt/w"; d=$(git -C "$T/wt" rev-parse --absolute-git-dir); echo "$HEAD_SHA" > "$d/$m"; run $TIDY; expect_kept L:feat "$T/wt/w"; [ -z "$(saved_ref)" ] || bad "$m: ref 가 생겼다"; done
  for m in worktree/keep bisect/bad rewritten/x; do setup_repo; pr 7 state=MERGED; git -C "$T/wt" update-ref "refs/$m" "$(git -C "$T/wt" commit-tree -m k 'HEAD^{tree}')"; run $TIDY; expect_kept L:feat "$T/wt"; done
}
t_land_tidy_squash_autostash() { # merge --squash 가 치워 둔 변경: MERGE_HEAD 가 없고, 합친 결과가 비면 git status 도 깨끗하다
  local m f; for f in M ''; do
    setup_repo; [ -z "$f" ] || { echo M > "$T/repo/mm"; git -C "$T/repo" add mm; }; quietly git -C "$T/repo" commit --allow-empty -m m; echo precious >> "$T/wt/a"; quietly git -C "$T/wt" merge --squash --autostash main
    m=$(git -C "$T/wt" rev-parse -q --verify MERGE_AUTOSTASH) || bad "치워 둔 변경이 없다"; ! git -C "$T/wt" rev-parse -q --verify MERGE_HEAD >/dev/null || bad "MERGE_HEAD 가 있다"; pr 7 state=MERGED; run $TIDY; expect_kept L:feat "$T/wt/a"; [ -z "$(saved_ref)" ] || bad "ref 가 생겼다"
    [ "$(git -C "$T/wt" rev-parse -q --verify MERGE_AUTOSTASH)" = "$m" ] || bad "치워 둔 변경이 사라졌다"; expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/wt 를 남긴다: $BUSY"
  done
}
t_land_tidy_submodule_rebase() { # submodule 에서 멈춘 rebase 가 치워 둔 변경
  hidden_submodule; local L=$T/wt/lib; commit_in "$L" v2; quietly git -C "$L" push origin HEAD:refs/heads/v2; bump_submodule v2; echo precious >> "$L/v2"; quietly git -C "$L" rebase --autostash --exec false HEAD~1
  [ -e "$(git -C "$L" rev-parse --absolute-git-dir)/rebase-merge/autostash" ] || bad "치워 둔 변경이 없다"; [ -z "$(git -C "$L" status --porcelain)" ] || bad "상태가 깨끗하지 않다"; run $TIDY; expect_kept L:feat "$L/v2"
}
t_land_tidy_local_race() { # 견주는 사이, 지우는 사이에 worktree 에서 커밋이 생긴다
  setup_repo; quietly git clone "$T/o/r.git" "$T/other"; quietly git -C "$T/other" checkout feat; commit_in "$T/other" upd; quietly git -C "$T/other" push origin feat; pr 7 state=MERGED headRefOid="$(git -C "$T/other" rev-parse HEAD)"
  race_git fetch 'commit_raced'; PATH="$T/b:$PATH" run $TIDY; expect_kept L:feat "$T/wt/raced"
  expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/wt 를 남긴다: 견주는 사이에 끝이 움직였다. land.sh --cleanup 으로 다시 부른다"
  setup_repo; pr 7 state=MERGED; race_git 'worktree remove' 'commit_raced'; PATH="$T/b:$PATH" run $TIDY; expect_kept L:feat; git -C "$T/repo" cat-file -e feat:raced || bad "그 사이의 커밋이 사라졌다"; expect_land_lines "land: #7 로컬 브랜치 feat 를 남긴다: 지우는 사이에 끝이 움직였다"
}
race_git() { # <git 인자의 앞부분> <commit_raced | drop_remote> -- PATH 앞에 둘 git: 그 명령을 처음 부를 때 먼저 끼어든다
  mkdir "$T/b"; { echo '#!/bin/bash'; echo "PATH=\${PATH#*:}; T='$T'"; echo 'commit_raced() { echo r > "$T/wt/raced"; git -C "$T/wt" add raced; git -C "$T/wt" commit -qm raced; }'
    echo 'drop_remote() { git --git-dir="$T/o/r.git" update-ref -d refs/heads/feat; }'; echo "if [[ \"\$* \" == '$1 '* ]] && [ ! -e \"\$T/raced\" ]; then touch \"\$T/raced\"; $2; fi"; echo 'exec git "$@"'; } > "$T/b/git"; chmod +x "$T/b/git"
}
t_land_tidy_remote_race() { # 지우기 직전에 원격 브랜치가 없어졌으면 할 말이 없다
  setup_repo; pr 7 state=MERGED; race_git push drop_remote; PATH="$T/b:$PATH" run $TIDY; [ -e "$T/raced" ] || bad "끼어들지 않았다"; expect_tidied L:feat R:feat "$T/wt"; expect_land_lines
}
t_land_tidy_remote_refuses() { # 끝이 같은데 원격이 삭제를 거절한다: "지우지 못했다" 이지 "끝이 아니다" 가 아니다
  setup_repo; pr 7 state=MERGED; git --git-dir="$T/o/r.git" config receive.denyDeletes true; run $TIDY; expect_kept R:feat; expect_land_lines "land: 원격 브랜치를 지우지 못했다: feat"
}
t_land_tidy_main_tree() { # 지울 수 없는 주 worktree 의 변경은 떠 두지 않는다
  setup_repo; quietly git -C "$T/wt" switch --detach; quietly git -C "$T/repo" switch feat; pr 7 state=MERGED; echo w > "$T/repo/w"; RUN_DIR=$T/wt run $TIDY; expect_kept L:feat "$T/repo/w"; [ -z "$(saved_ref)" ] || bad "ref 가 생겼다"
  expect_land_lines "land: #7 로컬 브랜치 feat(${HEAD_SHA:0:12}), worktree $T/repo 를 남긴다: 주 worktree 라 지울 수 없다. 다른 브랜치로 옮긴 뒤 land.sh --cleanup 으로 다시 부른다"
}
t_land_tidy_current_tree() { # 지금 서 있는 worktree 는 지우지 않는다
  setup_repo; pr 7 state=MERGED; RUN_DIR=$T/wt run $TIDY; expect_kept L:feat "$T/wt/a"; expect_land_lines "land: feat 이 지금 트리에 체크아웃돼 있어 남긴다: $T/wt" "land: 로컬 브랜치를 지우지 못했다: feat"
}
t_land_tidy_bare() { # bare 저장소에서 부른다. worktree 가 없는 브랜치는 말없이 지운다
  setup_repo; quietly git clone --bare "$T/o/r.git" "$T/b.git"; quietly git -C "$T/b.git" remote set-url origin "$T/o/r.git"; pr 7 state=MERGED; RUN_DIR=$T/b.git run $TIDY; expect_land_lines; ! git --git-dir="$T/b.git" show-ref --verify -q refs/heads/feat || bad "로컬 feat 가 남았다"
}
t_land_tidy_caller_env() { # git alias 로 linked worktree 에서 부르면 GIT_DIR 이 그 worktree 를 가리킨다
  setup_repo; pr 7 state=MERGED; echo s > "$T/wt/s"; git -C "$T/wt" add s; rm "$T/wt/s"; quietly git -C "$T/repo" worktree add --detach "$T/l"
  ( cd "$T/l" && git -c alias.land="!bash $SCRIPTS/land.sh" land --cleanup --repo o/r --pr 7 ) >"$T/so" 2>"$T/se"; ERR=$(cat "$T/se"); expect_tidied L:feat "$T/wt"; [ "$(git -C "$T/repo" show "$(saved_ref)^2:s")" = s ] || bad "스테이지의 내용이 사라졌다"
  local v; for v in GIT_INDEX_FILE="$T/repo/.git/index" GIT_WORK_TREE="$T/repo" GIT_COMMON_DIR="$T/none"; do setup_repo; pr 7 state=MERGED; echo s > "$T/wt/s"; git -C "$T/wt" add s; rm "$T/wt/s"; echo w > "$T/wt/w"; ( export "$v"; run $TIDY ); expect_tidied L:feat "$T/wt"; [ "$(git -C "$T/repo" show "$(saved_ref)^2:s" "$(saved_ref):w")" = $'s\nw' ] || bad "$v 가 새어 들었다"; done
}
t_land_tidy_stack_fork() { # 앞 층이 fork 에서 온 PR 이면 여기의 같은 이름은 끝이 같아도 원격을 남긴다
  setup_repo; quietly git -C "$T/repo" worktree add "$T/wt0" -b low main; commit_in "$T/wt0" c; quietly git -C "$T/wt0" push origin low
  pr 6 state=OPEN isDraft=false isCrossRepository=true headRefOid="$(git -C "$T/wt0" rev-parse HEAD)" headRefName=low baseRefName=main mergeable=MERGEABLE; pr 7 state=MERGED; run $TIDY --close-stack 6; expect_kept R:low; expect_tidied L:low R:feat
}
t_land_tidy_two_pushurls() { # push URL 이 둘이고 앞의 것만 다른 저장소다
  setup_repo; pr 7 state=MERGED; mkdir "$T/me"; git init -q --bare "$T/me/other.git"; quietly git -C "$T/repo" push "$T/me/other.git" feat; git -C "$T/repo" remote set-url --push origin "$T/me/other.git"; git -C "$T/repo" remote set-url --add --push origin "$T/o/r.git"; run $TIDY
  expect_kept R:feat; git --git-dir="$T/me/other.git" show-ref --verify -q refs/heads/feat || bad "me/other 의 feat 이 지워졌다"
}
t_land_tidy_head_unread() { # 병합 뒤 PR HEAD 를 읽지 못하면 아무것도 지우지 않는다
  setup_repo; printf 'touch %s/fail_json_headRefOid,mergeCommit\n' "$ST" > "$ST/merge_hook"; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA"; expect_rc 0; expect_kept L:feat R:feat "$T/wt"; expect_err "PR HEAD 를 읽지 못해"
}
t_land_tidy_dirty_unstaged() { # 스테이지가 HEAD 와 같으면 두 번째 부모도 ^2 안내도 없다
  setup_repo; pr 7 state=MERGED; echo w > "$T/wt/w"; run $TIDY; local ref; ref=$(saved_ref); ! git -C "$T/repo" rev-parse -q --verify "$ref^2" >/dev/null || bad "두 번째 부모가 있다"
  expect_land_lines "land: #7 worktree $T/wt 의 커밋하지 않은 변경을 $ref 에 떠 두었다. 쓸 것이면 git switch -c <새 브랜치> $ref 로 되살린다"
}
t_land_tidy_submodule_names() { # 한글, UTF-8 이 아닌 이름, objects 로 끝나는 이름의 submodule 도 같게 본다
  local n; for n in 라이브러리 $'z\xb0\xa1' third/objects; do
    named_submodule "$n"; run $TIDY; expect_tidied L:feat "$T/wt"; expect_land_lines
    named_submodule "$n"; quietly git -C "$T/wt" submodule deinit -f --all; echo w > "$T/wt/$n/w"; LC_ALL=C.UTF-8 run $TIDY; expect_kept L:feat "$T/wt/$n/w"
    named_submodule "$n"; quietly git -C "$T/wt/$n" switch -c side; commit_in "$T/wt/$n" s; quietly git -C "$T/wt/$n" switch --detach HEAD~; quietly git -C "$T/wt" submodule deinit -f --all; run $TIDY; expect_kept L:feat "$T/wt"
  done
}
named_submodule() { setup_repo; git init -q "$T/lib"; commit_in "$T/lib" v; quietly git -C "$T/wt" -c protocol.file.allow=always submodule add "$T/lib" "$1"; quietly git -C "$T/wt" commit -m s; publish_wt; }
t_land_tidy_submodule_untracked() { # git rm --cached 한 submodule 은 index 에 없지만 저장소는 그 자리에 있다
  hidden_submodule; git -C "$T/wt/lib" config status.showUntrackedFiles no; echo n > "$T/wt/lib/n"; git -C "$T/wt" rm -q --cached lib; run $TIDY; expect_kept L:feat "$T/wt/lib/n"
  in_place_submodule; quietly git -C "$T/wt/lib" switch -c side; commit_in "$T/wt/lib" s; quietly git -C "$T/wt/lib" switch --detach HEAD~
  git -C "$T/wt" rm -q --cached lib; run $TIDY; expect_kept L:feat "$T/wt/lib/v"
}
t_land_tidy_tracked_nested() { # 추적되는 디렉터리 안에 만든 저장소: 상위의 git status 는 깨끗하다
  setup_repo; mkdir "$T/wt/d"; echo 1 > "$T/wt/d/f"; quietly git -C "$T/wt" add d; quietly git -C "$T/wt" commit -m d; publish_wt; git init -q "$T/wt/d"; echo 2 > "$T/wt/d/f"; quietly git -C "$T/wt/d" add f; quietly git -C "$T/wt/d" commit -m nested
  echo 1 > "$T/wt/d/f"; quietly git -C "$T/wt/d" commit -am back; [ -z "$(git -C "$T/wt" status --porcelain)" ] || bad "상위의 상태가 깨끗하지 않다"; run $TIDY; expect_kept L:feat "$T/wt/d/.git"
}
t_land_tidy_submodule_unfinished() { # submodule 에서 끝내지 않은 merge. 받은 채로, deinit 한 뒤, .git 이 통째로 있는 옛 꼴
  local how; for how in kept deinit in_place; do
    if [ $how = in_place ]; then in_place_submodule; else hidden_submodule; fi
    local L=$T/wt/lib; quietly git -C "$L" merge --no-commit --no-ff "$(git -C "$L" commit-tree -p HEAD -m k 'HEAD^{tree}')"; [ -z "$(git -C "$L" status --porcelain)" ] || bad "상태가 깨끗하지 않다"
    [ $how != deinit ] || drop_submodule deinit; run $TIDY; expect_kept L:feat "$T/wt"
  done
}
in_place_submodule() { setup_repo; git init -q "$T/lib"; commit_in "$T/lib" v; quietly git clone "$T/lib" "$T/wt/lib"; quietly git -C "$T/wt" submodule add "$T/lib" lib; bump_submodule add; }
t_land_tidy_dirty_keep() { # --keep 이면 떠 두지도 않는다
  setup_repo; echo wip > "$T/wt/wip"; run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --keep; expect_rc 0; expect_kept L:feat "$T/wt/wip"; expect_tidied R:feat; expect_land_lines
  [ -z "$(git -C "$T/repo" for-each-ref refs/land)" ] || bad "ref 가 생겼다"
}
expect_saved() { # <로컬 끝> <PR HEAD> -- 그 커밋이 refs/land/7/ 에 있고, 알림이 그 한 줄뿐이다
  [ "$(git -C "$T/repo" for-each-ref --format='%(refname) %(objectname)' refs/land)" = "refs/land/7/${1:0:12} $1" ] || bad "refs/land/7/${1:0:12} 하나가 $1 이어야 한다: $(git -C "$T/repo" for-each-ref refs/land)"
  expect_land_lines "land: #7 로컬 브랜치 feat(${1:0:12}) 의 커밋을(PR HEAD ${2:0:12} 에는 패치만 같은 것이 있다) refs/land/7/${1:0:12} 에 떠 두었다. 쓸 것이면 git switch -c <새 브랜치> refs/land/7/${1:0:12} 로 되살린다"
}
rewritten() { # [<p 의 새 내용> <git commit 인자>...] -- PR HEAD 는 커밋 X 를 다시 쓴 것이고, 로컬은 X 에서 p 를 더 고쳐 커밋했다. OID=PR HEAD, TIP=로컬 끝
  setup_repo; local W=$T/wt
  printf 'a1\na2\na3\na4\n' > "$W/p"; git -C "$W" add p; quietly git -C "$W" commit -qm base2; printf 'a1\nNEW\na2\na3\na4\n' > "$W/p"; quietly git -C "$W" commit -qam X
  OID=$(git -C "$W" commit-tree -p HEAD~ -m again 'HEAD^{tree}'); quietly git -C "$W" push -f origin "$OID:refs/heads/feat"
  [ $# = 0 ] || { printf "$1" > "$W/p"; shift; quietly git -C "$W" commit -qa "$@"; }; TIP=$(git -C "$W" rev-parse HEAD); pr 7 state=MERGED headRefOid="$OID"
}
t_land_tidy_same_patch_indent() { # patch-id 는 공백을 세지 않는다: 들여쓰기만 고친 커밋도 잃지 않는다
  rewritten 'a1\n    NEW\na2\na3\na4\n' --amend -m X; run $TIDY; expect_tidied L:feat R:feat "$T/wt"; expect_saved "$TIP" "$OID"
}
t_land_tidy_same_patch_moved() { # patch-id 는 줄 번호를 세지 않는다: 같은 줄을 다른 자리에 넣은 커밋도 잃지 않는다
  rewritten 'a1\na2\na3\nNEW\na4\n' --amend -m X; run $TIDY; expect_tidied L:feat R:feat "$T/wt"; expect_saved "$TIP" "$OID"
}
t_land_tidy_same_patch_twice() { # 같은 패치가 PR HEAD 에 하나인데 로컬에 둘이면 하나는 새 커밋이다
  rewritten 'a1\nNEW\na2\na3\nNEW\na4\n' -m Y; run $TIDY; expect_kept L:feat "$T/wt"; expect_tidied R:feat
  expect_land_lines "land: #7 로컬 브랜치 feat(${TIP:0:12}), worktree $T/wt 를 남긴다: PR HEAD ${OID:0:12} 에 없는 커밋이 있다. $MORE"
}
t_land_tidy_same_patch_unsaved() { # 떠 둘 ref 를 만들지 못하면 남긴다
  rewritten; git -C "$T/repo" update-ref refs/land HEAD; run $TIDY; expect_kept L:feat "$T/wt"; expect_tidied R:feat; expect_rc 0; expect_last "CLEANED #7"
}
t_land_tidy_same_patch_dirty() { # 커밋하지 않은 변경까지 있으면 떠 둔 커밋 하나가 둘을 모두 담는다
  rewritten; echo wip > "$T/wt/w"; run $TIDY; expect_tidied L:feat R:feat "$T/wt"; local ref; ref=$(git -C "$T/repo" for-each-ref --format='%(refname)' refs/land)
  [ "$(git -C "$T/repo" rev-parse "$ref~1")" = "$TIP" ] && [ "$(git -C "$T/repo" show "$ref:w")" = wip ] || bad "떠 둔 커밋이 로컬 끝과 변경을 함께 담지 않는다: '$ref'"
}
t_land_tidy_dirty_racy() { # git 이 index 를 다시 쓰지 못할 때 같은 크기, 같은 mtime 으로 고친 파일도 떠 둔다
  setup_repo; pr 7 state=MERGED; git -C "$T/repo" config core.trustctime false
  local t0=202601010000 ix ref; ix=$(cd "$T/wt" && git rev-parse --path-format=absolute --git-path index)
  touch -t $t0 "$T/wt/b"; git -C "$T/wt" update-index -q --refresh; echo c > "$T/wt/b"; touch -t $t0 "$T/wt/b" "$ix"
  GIT_OPTIONAL_LOCKS=0 run $TIDY; expect_tidied L:feat "$T/wt"
  ref=$(git -C "$T/repo" for-each-ref --format='%(refname)' refs/land); [ "$(git -C "$T/repo" show "$ref:b")" = c ] || bad "떠 둔 커밋에 고친 내용이 없다: '$ref'"
}
saved_ref() { git -C "$T/repo" for-each-ref --format='%(refname)' refs/land; }
staged_entries() { git -C "$T/wt" ls-files --stage; }
expect_left() { [ -z "$(saved_ref)" ] || bad "ref 가 생겼다"; [ "$(staged_entries)" = "$1" ] || bad "남긴 worktree 의 스테이지가 바뀌었다"; }   # <돌리기 전 스테이지>
t_land_tidy_dirty_staged_only() { # 스테이지에만 있는 내용: 새 파일을 add 한 뒤 지웠다(AD), 고쳐 add 한 뒤 되돌렸다(MM)
  setup_repo; pr 7 state=MERGED; echo only > "$T/wt/g"; echo two > "$T/wt/b"; git -C "$T/wt" add g b; rm "$T/wt/g"; echo b > "$T/wt/b"; run $TIDY; expect_tidied L:feat "$T/wt"
  local ref; ref=$(saved_ref); [ "$(git -C "$T/repo" show "$ref^2:g")$(git -C "$T/repo" show "$ref^2:b")" = onlytwo ] || bad "스테이지에만 있던 내용이 없다: '$ref'"
}
t_land_tidy_dirty_all_staged() { # 스테이지와 worktree 가 같으면 두 번째 부모를 두지 않는다
  setup_repo; pr 7 state=MERGED; echo n > "$T/wt/n"; git -C "$T/wt" add n; run $TIDY; expect_tidied L:feat "$T/wt"; local ref; ref=$(saved_ref)
  ! git -C "$T/repo" rev-parse -q --verify "$ref^2" >/dev/null || bad "두 번째 부모가 있다"
  expect_land_lines "land: #7 worktree $T/wt 의 커밋하지 않은 변경을 $ref 에 떠 두었다. 쓸 것이면 git switch -c <새 브랜치> $ref 로 되살린다"
}
t_land_tidy_dirty_conflict() { # 풀지 않은 충돌은 커밋으로 담을 수 없다
  setup_repo; pr 7 state=MERGED; quietly git -C "$T/wt" switch -c other HEAD~; echo x > "$T/wt/b"; quietly git -C "$T/wt" add b; quietly git -C "$T/wt" commit -m x; quietly git -C "$T/wt" switch feat
  quietly git -C "$T/wt" merge other; [ -n "$(git -C "$T/wt" ls-files -u)" ] || bad "충돌이 나지 않았다"; local was; was=$(staged_entries); run $TIDY; expect_kept L:feat "$T/wt"; expect_left "$was"
  setup_repo; pr 7 state=MERGED; echo x > "$T/wt/b"; quietly git -C "$T/wt" stash; echo y > "$T/wt/b"; quietly git -C "$T/wt" add b; quietly git -C "$T/wt" commit -m y; publish_wt; quietly git -C "$T/wt" stash pop
  [ -n "$(git -C "$T/wt" ls-files -u)" ] || bad "stash 의 충돌이 나지 않았다"; [ ! -e "$(git -C "$T/wt" rev-parse --absolute-git-dir)/MERGE_HEAD" ] || bad "merge 중이다"; was=$(staged_entries); run $TIDY; expect_kept L:feat "$T/wt"; expect_left "$was"
}
hidden_submodule() { # .gitmodules 의 ignore=all 이 변경을 숨기는 submodule
  setup_repo; git init -q "$T/lib"; commit_in "$T/lib" v; quietly git -C "$T/wt" -c protocol.file.allow=always submodule add "$T/lib" lib; git -C "$T/wt" config -f .gitmodules submodule.lib.ignore all
  quietly git -C "$T/wt" commit -am sub; quietly git -C "$T/wt" push origin feat; pr 7 state=MERGED headRefOid="$(git -C "$T/wt" rev-parse HEAD)"
}
t_land_tidy_hidden_submodule() { hidden_submodule; echo dirty > "$T/wt/lib/v"; run $TIDY; expect_kept L:feat "$T/wt/lib/v"; [ -z "$(saved_ref)" ] || bad "ref 가 생겼다"; }
t_land_tidy_hidden_submodule_dirty() { hidden_submodule; echo dirty > "$T/wt/lib/v"; echo w > "$T/wt/w"; run $TIDY; expect_kept L:feat "$T/wt/lib/v" "$T/wt/w"; [ -z "$(saved_ref)" ] || bad "ref 가 생겼다"; }
t_land_tidy_hidden_submodule_commit() { # 올리지 않은 submodule 커밋, 올렸지만 gitlink 를 커밋하지 않은 것
  hidden_submodule; commit_in "$T/wt/lib" more; run $TIDY; expect_kept L:feat "$T/wt/lib/more"; [ -z "$(saved_ref)" ] || bad "ref 가 생겼다"
  hidden_submodule; commit_in "$T/wt/lib" more; quietly git -C "$T/wt/lib" push origin HEAD:refs/heads/up; run $TIDY; expect_kept L:feat "$T/wt/lib/more"
  expect_land_lines "land: #7 로컬 브랜치 feat($(git -C "$T/wt" rev-parse --short=12 HEAD)), worktree $T/wt 를 남긴다: 커밋하지 않은 변경을 다 떠 두지 못했다(안쪽 저장소, 고친 gitlink, 읽을 수 없는 파일, 풀지 않은 충돌). 손으로 옮긴 뒤 지운다"
}
t_land_tidy_dirty_sparse() { # sparse checkout 밖의 고친 파일은 git add -A 가 말없이 건너뛴다
  setup_repo; pr 7 state=MERGED; quietly git -C "$T/wt" sparse-checkout set --no-cone a; [ ! -e "$T/wt/b" ] || bad "b 가 남아 있다"; echo out > "$T/wt/b"; run $TIDY; expect_kept L:feat "$T/wt/b"; [ -z "$(saved_ref)" ] || bad "ref 가 생겼다"
}
t_land_tidy_clean_submodule() { # 원격 브랜치에 없는 태그를 받아 두었어도 잃을 것은 없다
  hidden_submodule; quietly git -C "$T/lib" switch --detach; commit_in "$T/lib" rel; quietly git -C "$T/lib" tag v1; quietly git -C "$T/wt/lib" fetch --tags; quietly git -C "$T/wt/lib" rev-parse v1 || bad "태그를 받지 못했다"
  run $TIDY; expect_tidied L:feat R:feat "$T/wt"; expect_land_lines
}
t_land_tidy_unpushed_submodule() { # submodule 안에서 커밋하고 PR 에 그 gitlink 까지 넣었지만 submodule 은 올리지 않았다: 상태는 깨끗해도 그 커밋은 worktree 와 함께 사라진다
  hidden_submodule; quietly git -C "$T/wt/lib" switch --detach; commit_in "$T/wt/lib" more; quietly git -C "$T/wt" add -f lib; quietly git -C "$T/wt" commit -m bump; quietly git -C "$T/wt" push origin feat; local h; h=$(git -C "$T/wt" rev-parse HEAD)
  pr 7 state=MERGED headRefOid="$h"; run $TIDY; expect_kept L:feat "$T/wt/lib/more"; expect_tidied R:feat
  expect_land_lines "land: #7 로컬 브랜치 feat(${h:0:12}), worktree $T/wt 를 남긴다: 안쪽 저장소나 submodule 에 올리지 않은 커밋이나 남은 변경이 있다. 올리거나 옮긴 뒤 land.sh --cleanup 으로 다시 부른다"
}
bump_submodule() { # <메시지> -- submodule 의 지금 HEAD 를 gitlink 로 커밋해 PR 에 올린다
  quietly git -C "$T/wt" add -f lib; quietly git -C "$T/wt" commit -m "$1"; publish_wt
}
publish_wt() { quietly git -C "$T/wt" push origin feat; pr 7 state=MERGED headRefOid="$(git -C "$T/wt" rev-parse HEAD)"; }
t_land_tidy_submodule_side_commits() { # submodule 의 다른 브랜치나 stash 에만 있는 커밋도 센다
  hidden_submodule; local L=$T/wt/lib; quietly git -C "$L" switch -c side; commit_in "$L" s; quietly git -C "$L" switch --detach HEAD~; run $TIDY; expect_kept "$L/v" L:feat
  hidden_submodule; L=$T/wt/lib; echo st > "$L/v"; quietly git -C "$L" stash; run $TIDY; expect_kept "$L/v" L:feat
}
t_land_tidy_submodule_local_tag() { # 여기서 단 태그는 올렸다는 근거가 아니다
  hidden_submodule; quietly git -C "$T/wt/lib" switch --detach; commit_in "$T/wt/lib" more; quietly git -C "$T/wt/lib" tag here; bump_submodule tag; run $TIDY; expect_kept "$T/wt/lib/more" L:feat
}
t_land_tidy_submodule_gone() { # deinit 하거나 지운 submodule 의 저장소도 worktree 의 git 디렉터리에 남아 있다
  local how; for how in deinit rm; do
    hidden_submodule; quietly git -C "$T/wt/lib" switch --detach; commit_in "$T/wt/lib" more; bump_submodule more; drop_submodule $how; run $TIDY; expect_kept "$T/wt" L:feat
    hidden_submodule; drop_submodule $how; run $TIDY; expect_tidied L:feat "$T/wt"; expect_land_lines
  done
}
drop_submodule() { if [ "$1" = rm ]; then quietly git -C "$T/wt" rm -f lib; quietly git -C "$T/wt" commit -m rm; publish_wt; else quietly git -C "$T/wt" submodule deinit -f lib; fi; }
t_land_tidy_submodule_unpopulated() { # 받지 않은 submodule 자리에 쓴 파일은 git status 에 나오지 않는다
  hidden_submodule; drop_submodule deinit; echo w > "$T/wt/lib/w"; [ -z "$(git -C "$T/wt" status --porcelain --ignore-submodules=none)" ] || bad "git status 가 보여 준다"; run $TIDY; expect_kept "$T/wt/lib/w" L:feat
  hidden_submodule; local L=$T/wt/lib; quietly git -C "$L" -c protocol.file.allow=always submodule add "$T/lib" in; quietly git -C "$L" commit -am in; quietly git -C "$L" push origin HEAD:refs/heads/in; bump_submodule in
  quietly git -C "$L" submodule deinit -f in; echo w > "$L/in/w"; [ -z "$(git -C "$L" status --porcelain --ignore-submodules=none)" ] || bad "안쪽의 git status 가 보여 준다"; run $TIDY; expect_kept L:feat "$L/in/w"
}
t_land_tidy_submodule_hidden_untracked() { # submodule 의 설정이 숨기는 새 파일, 안쪽 submodule 의 ignore 가 숨기는 변경
  hidden_submodule; git -C "$T/wt/lib" config status.showUntrackedFiles no; echo n > "$T/wt/lib/n"; run $TIDY; expect_kept "$T/wt/lib/n" L:feat
  hidden_submodule; quietly git -C "$T/wt/lib" -c protocol.file.allow=always submodule add "$T/lib" in; git -C "$T/wt/lib" config -f .gitmodules submodule.in.ignore all; quietly git -C "$T/wt/lib" commit -am in
  quietly git -C "$T/wt/lib" push origin HEAD:refs/heads/in; bump_submodule in; echo n > "$T/wt/lib/in/n"; run $TIDY; expect_kept "$T/wt/lib/in/n" L:feat
}
t_land_tidy_submodule_worktree() { # submodule 저장소의 다른 worktree 가 쥔 커밋
  hidden_submodule; quietly git -C "$T/wt/lib" worktree add --detach "$T/other"; commit_in "$T/other" o; run $TIDY; expect_kept "$T/wt/lib/v" L:feat; quietly git -C "$T/other" rev-parse HEAD || bad "submodule 의 다른 worktree 가 깨졌다"
}
t_land_tidy_submodule_in_place() { # submodule 디렉터리 안에 .git 이 통째로 있는 옛 꼴, 그 안쪽 submodule
  setup_repo; git init -q "$T/lib"; commit_in "$T/lib" v; quietly git clone "$T/lib" "$T/wt/lib"; quietly git -C "$T/wt" submodule add "$T/lib" lib; bump_submodule add; quietly git clone "$T/lib" "$T/wt/lib/in"
  [ -d "$T/wt/lib/.git" ] || bad ".git 이 디렉터리가 아니다"
  quietly git -C "$T/wt/lib" submodule add "$T/lib" in; quietly git -C "$T/wt/lib" commit -m in; quietly git -C "$T/wt/lib" push origin HEAD:refs/heads/in; bump_submodule in
  commit_in "$T/wt/lib/in" deep; quietly git -C "$T/wt/lib" commit -am deep; quietly git -C "$T/wt/lib" push origin HEAD:refs/heads/in; bump_submodule deep; run $TIDY; expect_kept "$T/wt/lib/in/deep" L:feat
}
t_land_tidy_hidden_untracked() { setup_repo; pr 7 state=MERGED; git -C "$T/repo" config status.showUntrackedFiles no; echo w > "$T/wt/w"; run $TIDY; expect_tidied L:feat "$T/wt"; [ "$(git -C "$T/repo" show "$(saved_ref):w")" = w ] || bad "추적되지 않는 파일이 사라졌다"; }

# ---- pr-check.sh
t_check_ok() {
  setup_repo; git -C "$T/wt" fetch -q origin
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --sha "${HEAD_SHA:0:9}" --closes 5 --forbid-trailer '^Co-Authored-By:' --forbid-path '^CHANGELOG\.md$'
  expect_rc 0; expect_last "SHAPE OK"; expect_has "OK Closes #5"; expect_has "INFO 커밋 1개"
}
t_check_fails() { # 각 검사가 저마다 걸린다
  setup_repo; git -C "$T/wt" fetch -q origin
  ( cd "$T/wt" && echo x > CHANGELOG.md && git add CHANGELOG.md && git commit -qm "chore" -m "Co-Authored-By: x <x@x>" && echo dirt > d ) >/dev/null
  pr 7 mergeable=CONFLICTING baseRefName=dev
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --sha 0123456 --closes 9 --forbid-trailer '^Co-Authored-By:' --forbid-path '^CHANGELOG\.md$'
  expect_rc 1; expect_last "SHAPE FAIL"
  for w in "FAIL 대상" "FAIL HEAD" "FAIL 보고한 SHA" "FAIL 작업 트리" "FAIL 충돌" "FAIL Closes" "FAIL 커밋 메시지" "FAIL 바뀐 파일"; do expect_has "$w"; done
}
t_check_forbid_rename() { # 금지 경로를 이름 바꾸기로 옮겨도 옛 경로로 걸린다
  setup_repo; git -C "$T/wt" fetch -q origin
  ( cd "$T/wt" && git mv a moved-a && git commit -qm "chore: move" ) >/dev/null
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --forbid-path '^a$'
  expect_rc 1; expect_last "SHAPE FAIL"; expect_has "FAIL 바뀐 파일"
}
t_check_closes_body() { # --closes-body: Closes 를 커밋 메시지 대신 PR 본문에서 찾는다
  setup_repo; git -C "$T/wt" fetch -q origin
  git -C "$T/wt" commit -q --amend -m "feat: b"; HEAD_SHA=$(git -C "$T/wt" rev-parse HEAD); pr 7 headRefOid="$HEAD_SHA" body="무엇을 고쳤나

Closes #5"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --closes 5 --closes-body
  expect_rc 0; expect_last "SHAPE OK"; expect_has "OK Closes #5"; expect_called "--json body"
  pr 7 body="본문에는 없다"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --closes 5 --closes-body
  expect_rc 1; expect_last "SHAPE FAIL"; expect_has "FAIL Closes: PR 본문에"
  setup_repo; git -C "$T/wt" fetch -q origin; pr 7 body="본문에는 없다"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --closes 5 --closes-body
  expect_rc 1; expect_last "SHAPE FAIL"; expect_has "FAIL Closes: PR 본문에"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --closes 5
  expect_rc 0; expect_has "OK Closes #5"
  touch "$ST/fail_json_body"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --closes 5 --closes-body
  expect_rc 1; expect_last "SHAPE FAIL"; expect_has "FAIL Closes: PR 본문을 읽지 못했다"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --closes-body
  expect_rc 2; expect_err "--closes-body"; expect_not "SHAPE"
}
t_check_closes_long_body() { # 긴 PR 본문의 앞쪽에 Closes 가 있어도 찾는다(pipefail 아래에서 앞 명령이 SIGPIPE 로 죽지 않는다)
  setup_repo; git -C "$T/wt" fetch -q origin
  { echo 'Closes #5'; head -c 200000 /dev/zero | tr '\0' a; } > "$T/body"
  jq --rawfile v "$T/body" '.body=$v' "$ST/pr_7.json" > "$T/pr.json" && mv "$T/pr.json" "$ST/pr_7.json"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --closes 5 --closes-body
  expect_rc 0; expect_last "SHAPE OK"; expect_has "OK Closes #5"
}
t_check_unknown() {
  setup_repo; git -C "$T/wt" fetch -q origin; pr 7 mergeable=UNKNOWN; printf 'UNKNOWN\nMERGEABLE\n' > "$ST/mseq_7"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt"; expect_rc 0; expect_has "OK 충돌 없음"
}
t_check_args() { setup_repo; run pr-check.sh --repo o/r --pr 7 --worktree "$T/none"; expect_rc 2; }
t_check_draft_ok() { # --draft: draft PR 이면 OK draft
  setup_repo; git -C "$T/wt" fetch -q origin
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --draft
  expect_rc 0; expect_last "SHAPE OK"; expect_has "OK draft"
}
t_check_draft_ready() { # --draft: ready 인 PR 은 FAIL draft. --draft 가 없으면 draft 를 보지 않는다
  setup_repo; git -C "$T/wt" fetch -q origin; pr 7 isDraft=false
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --draft
  expect_rc 1; expect_last "SHAPE FAIL"; expect_has "FAIL draft: "
  : > "$ST/calls"; run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt"
  expect_rc 0; expect_last "SHAPE OK"; expect_not "draft"; expect_not_called "isDraft"
}
t_check_draft_unreadable() { # --draft: isDraft 를 읽지 못하면 draft 로 치지 않는다
  setup_repo; git -C "$T/wt" fetch -q origin; touch "$ST/fail_json_isDraft"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --draft
  expect_rc 1; expect_last "SHAPE FAIL"; expect_has "FAIL draft: "; expect_has "isDraft=?"; expect_called "--json isDraft"
}
# 증거 판정(--verdict, --carry): EVIDENCE OK 나 RERUN 을 내되 fails 에 세지 않는다
vsetup() { setup_repo; git -C "$T/wt" fetch -q origin; mkdir -p "$T/logs"; }
vlog() { printf 'run e2e\n%s\n' "$1" > "$T/logs/e2e.log"; }
t_check_verdict_ok() {
  vsetup; vlog "통과: $HEAD_SHA e2e-login"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --verdict "$T/logs/e2e.log=통과: {sha} e2e-login"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK verdict#1 $T/logs/e2e.log: 통과: $HEAD_SHA e2e-login"; expect_not RERUN
}
t_check_verdict_short_sha() { # 12자 SHA 는 PR HEAD 의 증거가 아니다
  vsetup; vlog "통과: ${HEAD_SHA:0:12}"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --verdict "$T/logs/e2e.log=통과: {sha}"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "RERUN verdict#1 $T/logs/e2e.log"; expect_not "EVIDENCE OK"
}
t_check_verdict_old_sha() { # 앞 커밋에서 찍힌 판정 줄은 받지 않는다
  vsetup; OLD=$(git -C "$T/wt" rev-parse HEAD~1); vlog "통과: $OLD"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --verdict "$T/logs/e2e.log=통과: {sha}"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "RERUN verdict#1 $T/logs/e2e.log"; expect_not "EVIDENCE OK"
}
t_check_verdict_no_placeholder() { # {sha} 가 없는 글자는 아무 SHA 에나 맞으므로 인자 오류다
  vsetup; vlog "통과: $HEAD_SHA"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --verdict "$T/logs/e2e.log=통과:"
  expect_rc 2; expect_err "{sha}"; expect_not "SHAPE"
}
t_check_verdict_newline() { # 줄바꿈이 든 글자는 grep -F 가 패턴 여럿으로 가르므로 인자 오류다
  vsetup; vlog "통과: $HEAD_SHA"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --verdict "$T/logs/e2e.log=x {sha}"$'\n'"통과"
  expect_rc 2; expect_err "줄바꿈"; expect_not "SHAPE"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --verdict "$T/logs/e2e.log=통과: {sha}"$'\r'
  expect_rc 2; expect_err "줄바꿈"; expect_not "SHAPE"
}
t_check_verdict_labels() { # 같은 로그를 여러 번 줘도 라벨이 순번으로 갈리고, 못 읽는 로그는 RERUN
  vsetup; vlog "통과: $HEAD_SHA"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --verdict "$T/logs/e2e.log=통과: {sha}" \
    --verdict "$T/logs/e2e.log=불가 {sha}" --verdict "$T/logs/none.log=통과: {sha}"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK verdict#1 $T/logs/e2e.log: 통과: $HEAD_SHA"
  expect_has "RERUN verdict#2 $T/logs/e2e.log: "; expect_has "RERUN verdict#3 $T/logs/none.log: 로그를 읽지 못했다"
}
# carry_commit <메시지> <파일>... -- wt 에 파일을 고쳐 커밋하고 PR HEAD 를 그리로 옮긴다. OLD 는 앞 HEAD 다
carry_commit() { local m=$1 f; shift; OLD=$(git -C "$T/wt" rev-parse HEAD)
  for f in "$@"; do echo "$m" >> "$T/wt/$f"; done
  git -C "$T/wt" add -A && git -C "$T/wt" commit -qm "$m"; carry_head; }
carry_head() { HEAD_SHA=$(git -C "$T/wt" rev-parse HEAD); pr 7 headRefOid="$HEAD_SHA"; }
t_check_carry_same_tree() { # 메시지만 바꾼 HEAD 는 선언 없이 이어 받고, 선언이 없으면 tree 가 같을 때만 받는다
  setup_repo; git -C "$T/wt" fetch -q origin; OLD=$HEAD_SHA
  git -C "$T/wt" commit -q --amend -m "feat: b 다시"; carry_head
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK carry#1 ${OLD:0:12}"; expect_not RERUN
  local same=$OLD; carry_commit "chore: version" VERSION
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$same"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "RERUN carry#1 ${same:0:12}: --may-touch 밖 경로 VERSION"; expect_not "EVIDENCE OK"
}
t_check_carry_allowed() { # 허용 경로는 합집합이다(두 경로가 각각 다른 ERE 에만 맞는다)
  setup_repo; git -C "$T/wt" fetch -q origin; carry_commit "chore: version" VERSION CHANGELOG.md
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD" --may-touch '^CHANGELOG\.md$' --may-touch '^VERSION$'
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK carry#1 ${OLD:0:12}: 2 files changed"; expect_not RERUN
}
t_check_carry_outside() { # 허용 밖 경로가 하나라도 있으면 다시 돌리라고 하고, 그 경로만 댄다
  setup_repo; git -C "$T/wt" fetch -q origin; carry_commit "fix: src" VERSION src.sh
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD" --may-touch '^VERSION$'
  expect_rc 0; expect_last "SHAPE OK"; expect_has "RERUN carry#1 ${OLD:0:12}: "; expect_has "src.sh"; expect_not "VERSION"; expect_not "EVIDENCE OK"
}
t_check_carry_rebased() { # base 가 움직였으면 base 쪽 변경도 시험의 입력이다
  setup_repo; OLD=$HEAD_SHA
  ( cd "$T/repo" && echo s > sibling.sh && git add sibling.sh && git commit -qm "형제 PR" && git push -q origin main ) >/dev/null 2>&1
  git -C "$T/wt" fetch -q origin && git -C "$T/wt" rebase -q origin/main >/dev/null 2>&1; carry_head
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD" --may-touch '^VERSION$'
  expect_rc 0; expect_last "SHAPE OK"; expect_has "RERUN carry#1 ${OLD:0:12}: "; expect_has "sibling.sh"; expect_not "EVIDENCE OK"
}
t_check_carry_bad_sha() {
  setup_repo; run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry deadbeef
  expect_rc 2; expect_err "deadbeef"; expect_not "SHAPE"
}
t_check_carry_ref() { # 참조 이름(HEAD, 브랜치, HEAD~1)과 7자 미만 SHA 는 받지 않는다. --carry HEAD 는 언제나 맞기 때문이다
  setup_repo; run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry HEAD
  expect_rc 2; expect_err "HEAD"; expect_not "SHAPE"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "${HEAD_SHA:0:6}"
  expect_rc 2; expect_err "${HEAD_SHA:0:6}"; expect_not "SHAPE"
}
t_check_carry_wide_ere() { # 줄바꿈이 든 값, 빈 경로에도 맞는 ERE 는 모든 경로를 허용하므로 인자 오류다
  setup_repo; git -C "$T/wt" fetch -q origin; carry_commit "fix: src" src.sh
  local e
  for e in '^VERSION$'$'\n' '^VERSION$'$'\n''^X$' '^VERSION$'$'\r' '^VERSION$|' '.*'; do
    run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD" --may-touch "$e"
    expect_rc 2; expect_err "--may-touch"; expect_not "EVIDENCE OK"
  done
}
t_check_carry_bad_ere() { # 틀린 ERE 를 통과로 읽지 않는다
  setup_repo; git -C "$T/wt" fetch -q origin; carry_commit "fix: src" src.sh
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD" --may-touch '^src\.sh$' --may-touch '['
  expect_rc 2; expect_err "--may-touch"; expect_not "EVIDENCE OK"
}
t_check_carry_rename() { # 시험이 읽는 파일을 허용 경로로 옮기면 옛 경로가 RERUN 에 나온다
  setup_repo; git -C "$T/wt" fetch -q origin; mkdir -p "$T/wt/lib"; seq 1 50 > "$T/wt/lib/reader.sh"; carry_commit "feat: reader"
  OLD=$HEAD_SHA; mkdir -p "$T/wt/docs"; git -C "$T/wt" mv lib/reader.sh docs/reader.sh; git -C "$T/wt" commit -qm "mv"; carry_head
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD" --may-touch '^docs/'
  expect_rc 0; expect_last "SHAPE OK"; expect_has "RERUN carry#1 ${OLD:0:12}: --may-touch 밖 경로 lib/reader.sh"; expect_not "EVIDENCE OK"
}
t_check_carry_nonascii() { # 한글 경로도 ERE 에 그대로 맞는다
  setup_repo; git -C "$T/wt" fetch -q origin; carry_commit "docs" "문서.md"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD" --may-touch '^문서\.md$'
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK carry#1 ${OLD:0:12}"; expect_not RERUN
}
t_check_carry_two() { # --may-touch 는 바로 앞 --carry 에만 붙고, 같은 SHA 둘은 순번으로 갈린다
  setup_repo; git -C "$T/wt" fetch -q origin; carry_commit "chore: version" VERSION
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --carry "$OLD" --carry "$OLD" --may-touch '^VERSION$'
  expect_rc 0; expect_last "SHAPE OK"
  expect_has "RERUN carry#1 ${OLD:0:12}: --may-touch 밖 경로 VERSION"; expect_has "EVIDENCE OK carry#2 ${OLD:0:12}: 1 file changed"
}
# CI 판정(--ci): $ST/rollup_<sha>.json 이 GitHub 이 그 커밋에 주는 object 다
cr() { # cr <이름> <status> <conclusion|-> [startedAt] [workflow] [event] -- CheckRun 노드
  local c=null; [ "$3" = - ] || c="\"$3\""
  printf '{"__typename":"CheckRun","name":"%s","status":"%s","conclusion":%s,"startedAt":"%s","checkSuite":{"workflowRun":{"event":"%s","workflow":{"name":"%s"}}}}' \
    "$1" "$2" "$c" "${4:-2026-12-01T00:00:00Z}" "${6:-pull_request}" "${5:-checks}"
}
sc() { printf '{"__typename":"StatusContext","context":"%s","state":"%s","createdAt":"2026-12-01T00:00:00Z"}' "$1" "$2"; } # sc <context> <state>
rollup_json() { local IFS=,; printf '{"statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":false},"nodes":[%s]}}}' "$*"; }
rollup() { local s=$1; shift; rollup_json "$@" > "$ST/rollup_$s.json"; } # rollup <sha> <노드>...
ci_setup() { setup_repo; git -C "$T/wt" fetch -q origin; H12=${HEAD_SHA:0:12}; }
ci_run() { run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --ci "$@"; }
t_check_ci_off() { # --ci 가 없으면 CI 를 묻지 않고 ci 줄을 내지 않는다
  ci_setup; rollup "$HEAD_SHA" "$(cr lint COMPLETED FAILURE)"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt"
  expect_rc 0; expect_last "SHAPE OK"; expect_not " ci "; expect_not_called "api graphql"
}
t_check_ci_pass() { # 모두 통과면 EVIDENCE OK 에 통과, 건너뜀 개수를 싣는다. PR HEAD 40자로 묻는다
  ci_setup; rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)" "$(cr test COMPLETED SUCCESS)"
  ci_run; expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK ci $H12: 통과 2, 건너뜀 0"; expect_called "oid=$HEAD_SHA"
}
t_check_ci_skipped() { # SKIPPED, NEUTRAL 은 건너뜀이라 막지 않는다
  ci_setup; rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)" "$(cr deploy COMPLETED SKIPPED)" "$(cr info COMPLETED NEUTRAL)"
  ci_run; expect_rc 0; expect_has "EVIDENCE OK ci $H12: 통과 1, 건너뜀 2"
}
t_check_ci_fail() { # 실패는 EVIDENCE FAIL 이고 SHAPE 와 exit 에 세지 않는다
  ci_setup; rollup "$HEAD_SHA" "$(cr lint COMPLETED FAILURE)" "$(cr test COMPLETED SUCCESS)"
  ci_run; expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE FAIL ci $H12: 실패 lint(FAILURE)"; expect_not "test(SUCCESS)"
  local s; for s in ERROR TIMED_OUT ACTION_REQUIRED STARTUP_FAILURE; do
    rollup "$HEAD_SHA" "$(cr build COMPLETED "$s")"; ci_run; expect_has "EVIDENCE FAIL ci $H12: 실패 build($s)"
  done
}
t_check_ci_running() { # 끝나지 않은 status 는 WAIT
  ci_setup; local s
  for s in QUEUED IN_PROGRESS PENDING WAITING REQUESTED; do
    rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)" "$(cr build "$s" -)"; ci_run; expect_rc 0; expect_has "WAIT ci $H12: 도는 중 build($s)"
  done
}
t_check_ci_no_result() { # 취소와 STALE 은 쓸 결과가 없다
  ci_setup; local s
  for s in CANCELLED STALE; do
    rollup "$HEAD_SHA" "$(cr build COMPLETED "$s")"; ci_run; expect_rc 0; expect_has "RERUN ci $H12: 결과 없음 build($s)"
  done
}
t_check_ci_unknown() { # 모르는 값은 도는 중이 아니라 RERUN 이다(끝난 run 의 빈 conclusion, 모르는 status, 모르는 타입)
  ci_setup
  rollup "$HEAD_SHA" "$(cr build COMPLETED FUTURE_VALUE)"; ci_run; expect_has "RERUN ci $H12: 모르는 상태 build(FUTURE_VALUE)"
  rollup "$HEAD_SHA" "$(cr build COMPLETED -)"; ci_run; expect_has "RERUN ci $H12: 모르는 상태 build(-)"
  rollup "$HEAD_SHA" "$(cr build SLEEPING -)"; ci_run; expect_has "RERUN ci $H12: 모르는 상태 build(SLEEPING)"; expect_not WAIT
  rollup "$HEAD_SHA" '{"__typename":"FutureCheck"}'; ci_run; expect_has "RERUN ci $H12: 모르는 상태 "
}
t_check_ci_rerun_dedup() { # 같은 (이름, workflow, event) 는 가장 늦게 시작한 run 하나만 본다. workflow 가 다르면 따로 센다
  ci_setup
  rollup "$HEAD_SHA" "$(cr test COMPLETED SUCCESS 2026-12-01T00:05:00Z)" "$(cr test COMPLETED FAILURE 2026-12-01T00:01:00Z)"
  ci_run; expect_has "EVIDENCE OK ci $H12: 통과 1, 건너뜀 0"
  rollup "$HEAD_SHA" "$(cr test COMPLETED FAILURE 2026-12-01T00:09:00Z)" "$(cr test COMPLETED SUCCESS 2026-12-01T00:05:00Z)"
  ci_run; expect_has "EVIDENCE FAIL ci $H12: 실패 test(FAILURE)"
  rollup "$HEAD_SHA" "$(cr test COMPLETED SUCCESS 2026-12-01T00:01:00Z a)" "$(cr test COMPLETED SUCCESS 2026-12-01T00:01:00Z b)"
  ci_run; expect_has "EVIDENCE OK ci $H12: 통과 2, 건너뜀 0"
}
t_check_ci_event_dedup() { # (이름, workflow) 가 같아도 event 가 다르면 따로 센다
  ci_setup
  rollup "$HEAD_SHA" "$(cr test COMPLETED FAILURE 2026-12-01T00:01:00Z checks push)" "$(cr test COMPLETED SUCCESS 2026-12-01T00:05:00Z)"
  ci_run; expect_has "EVIDENCE FAIL ci $H12: 실패 test(FAILURE)"
}
t_check_ci_status_dedup() { # 같은 context 의 commit status 는 가장 늦은 하나만 본다
  ci_setup
  rollup "$HEAD_SHA" '{"__typename":"StatusContext","context":"ext/ci","state":"SUCCESS","createdAt":"2026-12-01T00:05:00Z"}' '{"__typename":"StatusContext","context":"ext/ci","state":"FAILURE","createdAt":"2026-12-01T00:01:00Z"}'
  ci_run; expect_has "EVIDENCE OK ci $H12: 통과 1, 건너뜀 0"
}
t_check_ci_status_two_contexts() { # 다른 context 의 commit status 는 따로 센다
  ci_setup
  rollup "$HEAD_SHA" "$(sc ext/lint FAILURE)" "$(sc ext/ci SUCCESS)"
  ci_run; expect_has "EVIDENCE FAIL ci $H12: 실패 ext/lint(FAILURE)"
}
t_check_ci_status_context() { # commit status: EXPECTED, PENDING 은 WAIT, ERROR, FAILURE 는 실패
  ci_setup
  rollup "$HEAD_SHA" "$(sc ext/ci SUCCESS)" "$(sc ext/lint EXPECTED)"; ci_run; expect_has "WAIT ci $H12: 도는 중 ext/lint(EXPECTED)"
  rollup "$HEAD_SHA" "$(sc ext/ci PENDING)"; ci_run; expect_has "WAIT ci $H12: 도는 중 ext/ci(PENDING)"
  rollup "$HEAD_SHA" "$(sc ext/ci ERROR)" "$(cr lint COMPLETED SUCCESS)"; ci_run; expect_has "EVIDENCE FAIL ci $H12: 실패 ext/ci(ERROR)"
  rollup "$HEAD_SHA" "$(sc ext/ci SUCCESS)"; ci_run; expect_has "EVIDENCE OK ci $H12: 통과 1, 건너뜀 0"
}
t_check_ci_empty() { # check 가 없는 커밋(rollup null)과 GitHub 에 없는 커밋(object null)은 이유가 다른 RERUN 이다
  ci_setup
  echo '{"statusCheckRollup":null}' > "$ST/rollup_$HEAD_SHA.json"; ci_run; expect_rc 0; expect_has "RERUN ci $H12: check 가 없다"
  echo null > "$ST/rollup_$HEAD_SHA.json"; ci_run; expect_rc 0; expect_has "RERUN ci $H12: GitHub 에 이 커밋이 없다"; expect_not "check 가 없다"
  rm "$ST/rollup_$HEAD_SHA.json"; ci_run; expect_rc 0; expect_last "SHAPE OK"; expect_has "RERUN ci $H12: CI 를 읽지 못했다"
  printf '{"statusCheckRollup":{"contexts":{"pageInfo":{"hasNextPage":true},"nodes":[%s]}}}' "$(cr lint COMPLETED SUCCESS)" > "$ST/rollup_$HEAD_SHA.json"
  ci_run; expect_has "RERUN ci $H12: check 가 100개를 넘는다"
}
t_check_ci_priority() { # 실패 > 결과 없음, 모름 > 도는 중 > 통과
  ci_setup
  rollup "$HEAD_SHA" "$(cr a COMPLETED CANCELLED)" "$(cr b IN_PROGRESS -)" "$(cr c COMPLETED FAILURE)" "$(cr d COMPLETED SUCCESS)"
  ci_run; expect_has "EVIDENCE FAIL ci $H12: 실패 c(FAILURE)"; expect_not RERUN; expect_not WAIT
  rollup "$HEAD_SHA" "$(cr b IN_PROGRESS -)" "$(cr a COMPLETED CANCELLED)" "$(cr d COMPLETED SUCCESS)"
  ci_run; expect_has "RERUN ci $H12: 결과 없음 a(CANCELLED)"; expect_not WAIT; expect_not "EVIDENCE"
  rollup "$HEAD_SHA" "$(cr d COMPLETED SUCCESS)" "$(cr b IN_PROGRESS -)"
  ci_run; expect_has "WAIT ci $H12: 도는 중 b(IN_PROGRESS)"; expect_not "EVIDENCE"
}
t_check_ci_expect() { # --ci-expect: 없으면 WAIT(등록 전), SKIPPED/NEUTRAL 이면 RERUN, 실패면 EVIDENCE FAIL, 통과여야 OK
  ci_setup
  rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)"
  ci_run --ci-expect lint --ci-expect 'ios build'; expect_rc 0; expect_has "WAIT ci $H12: 도는 중 ios build(등록 전)"
  echo '{"statusCheckRollup":null}' > "$ST/rollup_$HEAD_SHA.json"
  ci_run --ci-expect lint; expect_has "WAIT ci $H12: 도는 중 lint(등록 전)"; expect_not "check 가 없다"
  local s; for s in SKIPPED NEUTRAL; do
    rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)" "$(cr 'ios build' COMPLETED "$s")"
    ci_run --ci-expect 'ios build'; expect_has "RERUN ci $H12: 건너뛴 필수 check ios build($s)"
  done
  rollup "$HEAD_SHA" "$(cr 'ios build' COMPLETED SUCCESS 2026-12-01T00:01:00Z a)" "$(cr 'ios build' COMPLETED SKIPPED 2026-12-01T00:01:00Z b)"
  ci_run --ci-expect 'ios build'; expect_has "RERUN ci $H12: 건너뛴 필수 check ios build(SKIPPED)"
  rollup "$HEAD_SHA" "$(cr 'ios build' COMPLETED FAILURE)"
  ci_run --ci-expect 'ios build'; expect_has "EVIDENCE FAIL ci $H12: 실패 ios build(FAILURE)"
  rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)" "$(cr 'ios build' COMPLETED SUCCESS)" "$(cr deploy COMPLETED SKIPPED)"
  ci_run --ci-expect 'ios build' --ci-expect lint; expect_has "EVIDENCE OK ci $H12: 통과 2, 건너뜀 1"
}
t_check_ci_args() { # --ci-expect, --ci-wait 는 --ci 와 함께만 준다
  ci_setup
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --ci-expect lint; expect_rc 2; expect_err "--ci-expect"; expect_not "SHAPE"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --ci-wait; expect_rc 2; expect_err "--ci-wait"; expect_not "SHAPE"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --ci --ci-expect "a"$'\n'"b"; expect_rc 2; expect_err "--ci-expect"
}
t_check_ci_wait() { # --ci-wait: WAIT 이면 PR_CHECK_POLL 뒤 다시 묻고, 끝난 판정 한 줄만 낸다
  ci_setup
  rollup "$HEAD_SHA" "$(cr lint IN_PROGRESS -)"; rollup_json "$(cr lint COMPLETED SUCCESS)" > "$ST/rollup_$HEAD_SHA.next"
  ci_run --ci-wait; expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK ci $H12: 통과 1, 건너뜀 0"; expect_not "WAIT"
  [ "$(grep -c 'api graphql' "$ST/calls")" = 2 ] || bad "CI 를 두 번 물어야 한다: $(grep -c 'api graphql' "$ST/calls")"
  rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)"; : > "$ST/calls"
  ci_run --ci-wait; expect_has "EVIDENCE OK ci $H12"; [ "$(grep -c 'api graphql' "$ST/calls")" = 1 ] || bad "끝난 CI 를 다시 물었다"
}
t_check_ci_wait_head_moved() { # --ci-wait 중 PR HEAD 가 바뀌면 RERUN 으로 끝난다
  ci_setup; rollup "$HEAD_SHA" "$(cr lint IN_PROGRESS -)"; cp "$ST/rollup_$HEAD_SHA.json" "$ST/rollup_$HEAD_SHA.next"
  printf 'f=%s/pr_7.json; jq %s "$f" > "$f.t" && mv "$f.t" "$f"\n' "$ST" "'.headRefOid=\"$(printf %040d 1)\"'" > "$ST/graphql_hook"
  ci_run --ci-wait; expect_rc 0; expect_has "RERUN ci $H12: HEAD 가 바뀌었다"; expect_not "WAIT"
}
t_check_ci_query() { # 질의가 --jq 가 읽는 필드를 받고, SHA 에 고정되며, --repo 의 HOST 를 --hostname 으로 넘긴다
  ci_setup; rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)"
  run pr-check.sh --repo ghe.example/o/r --pr 7 --worktree "$T/wt" --ci
  expect_has "EVIDENCE OK ci $H12"; expect_called "api graphql --hostname ghe.example"; expect_called "owner=o"; expect_called "name=r"
  local f q; q=$(tr -d ' \n' < "$ST/graphql_query")
  for f in 'object(oid:$oid)' 'statusCheckRollup' 'contexts(first:100)' 'pageInfo{hasNextPage}' '__typename' '...onCheckRun{' 'name' \
    'status' 'conclusion' 'startedAt' 'checkSuite{workflowRun{' 'event' 'workflow{name}' '...onStatusContext{' 'context' 'state' 'createdAt'; do
    case $q in *"$f"*) ;; *) bad "질의에 '$f' 가 없다: $q" ;; esac
  done
}

t_check_ci_wait_head_unreadable() { # --ci-wait 중 PR HEAD 를 읽지 못하면 HEAD 가 바뀐 것으로 치지 않고 RERUN 으로 끝난다
  ci_setup; rollup "$HEAD_SHA" "$(cr lint IN_PROGRESS -)"; cp "$ST/rollup_$HEAD_SHA.json" "$ST/rollup_$HEAD_SHA.next"
  printf 'touch %s/fail_json_headRefOid\n' "$ST" > "$ST/graphql_hook"
  ci_run --ci-wait; expect_rc 0; expect_has "RERUN ci $H12: PR HEAD 를 읽지 못했다"; expect_not "HEAD 가 바뀌었다"; expect_not "WAIT"
}
# CI 전용 시험의 증명(--ci-red, --revert-pair): T(시험만 넣음), M(변이), R(M 을 되돌림)을 PR 브랜치에 쌓는다
proof_setup() {
  ci_setup
  carry_commit "test(proof): t" t.sh; T_SHA=$HEAD_SHA
  carry_commit "test(proof): m" b; M_SHA=$HEAD_SHA
  git -C "$T/wt" revert --no-edit HEAD >/dev/null; carry_head; R_SHA=$HEAD_SHA
}
red_run() { run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" "$@"; }
t_check_ci_red_ok() { # 그 check 가 실패면 EVIDENCE OK 이고, 그 커밋이 바꾼 경로를 싣는다. SHAPE 와 exit 에 세지 않는다
  proof_setup; rollup "$T_SHA" "$(cr lint COMPLETED SUCCESS)" "$(cr 'android test' COMPLETED FAILURE)"
  red_run --ci-red "${T_SHA:0:9}:android test"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK ci-red#1 ${T_SHA:0:12} android test: 실패(FAILURE), 바뀐 경로 t.sh"
  expect_called "oid=$T_SHA"; expect_not " ci ${H12}"
}
t_check_ci_red_pass() { # 빨강이어야 할 check 가 통과면 반증이다
  proof_setup; rollup "$T_SHA" "$(cr 'android test' COMPLETED SUCCESS)"
  red_run --ci-red "$T_SHA:android test"; expect_rc 0; expect_has "EVIDENCE FAIL ci-red#1 ${T_SHA:0:12} android test: 통과(SUCCESS), 바뀐 경로 t.sh"
}
t_check_ci_red_unusable() { # 없음, 이름 겹침, 취소, STALE, 건너뜀, 모르는 값은 RERUN, 도는 중은 WAIT
  proof_setup; local l="ci-red#1 ${T_SHA:0:12} android test"
  rollup "$T_SHA" "$(cr lint COMPLETED FAILURE)"; red_run --ci-red "$T_SHA:android test"; expect_has "RERUN $l: check 가 없다"
  rollup "$T_SHA" "$(cr 'android test' COMPLETED FAILURE 2026-12-01T00:01:00Z a)" "$(cr 'android test' COMPLETED FAILURE 2026-12-01T00:01:00Z b)"
  red_run --ci-red "$T_SHA:android test"; expect_has "RERUN $l: 이름이 같은 check 가 2개다"; expect_not "EVIDENCE"
  local s; for s in CANCELLED STALE SKIPPED NEUTRAL FUTURE_VALUE; do
    rollup "$T_SHA" "$(cr 'android test' COMPLETED "$s")"; red_run --ci-red "$T_SHA:android test"; expect_has "RERUN $l: "; expect_has "($s)"; expect_not "EVIDENCE"
  done
  rollup "$T_SHA" "$(cr 'android test' IN_PROGRESS -)"; red_run --ci-red "$T_SHA:android test"; expect_has "WAIT $l: 도는 중(IN_PROGRESS)"
  echo '{"statusCheckRollup":null}' > "$ST/rollup_$T_SHA.json"; red_run --ci-red "$T_SHA:android test"; expect_has "RERUN $l: check 가 없다"
  echo null > "$ST/rollup_$T_SHA.json"; red_run --ci-red "$T_SHA:android test"; expect_has "RERUN $l: GitHub 에 이 커밋이 없다"
}
t_check_ci_red_ancestor() { # PR HEAD 의 조상이 아닌 커밋의 빨강은 이 PR 의 증거가 아니다(CI 를 묻지도 않는다)
  proof_setup; local side
  side=$(git -C "$T/wt" commit-tree "$T_SHA^{tree}" -p "$T_SHA" -m side); rollup "$side" "$(cr 'android test' COMPLETED FAILURE)"
  : > "$ST/calls"; red_run --ci-red "$side:android test"
  expect_rc 0; expect_has "RERUN ci-red#1 ${side:0:12} android test: HEAD 의 조상이 아니다"; expect_not "EVIDENCE"; expect_not_called "api graphql"
}
t_check_ci_red_not_first() { # 이름이 맞는 check 가 목록의 첫째가 아니어도 그 check 로 판정한다
  proof_setup; rollup "$T_SHA" "$(cr 'a lint' COMPLETED SUCCESS)" "$(cr 'android test' COMPLETED FAILURE)"
  red_run --ci-red "$T_SHA:android test"; expect_has "EVIDENCE OK ci-red#1 ${T_SHA:0:12} android test: 실패(FAILURE)"
}
t_check_ci_red_base_tip() { # origin/<base> 의 조상(base 끝)도 받는다: base 가 merge-base 보다 앞서 있어도 base 끝의 check 를 판정한다
  proof_setup
  ( cd "$T/repo" && echo s > sibling.sh && git add sibling.sh && git commit -qm "형제 PR" && git push -q origin main ) >/dev/null 2>&1
  git -C "$T/wt" fetch -q origin; local tip; tip=$(git -C "$T/wt" rev-parse origin/main)
  git -C "$T/wt" merge-base --is-ancestor "$tip" HEAD && bad "base 끝이 PR HEAD 의 조상이면 이 경우가 아니다"
  rollup "$tip" "$(cr lint COMPLETED FAILURE)"; red_run --ci-red "$tip:lint"
  expect_rc 0; expect_has "EVIDENCE OK ci-red#1 ${tip:0:12} lint: 실패(FAILURE), 바뀐 경로 sibling.sh"; expect_not "RERUN"
  rollup "$tip" "$(cr lint COMPLETED SUCCESS)"; red_run --ci-red "$tip:lint"; expect_has "EVIDENCE FAIL ci-red#1 ${tip:0:12} lint: 통과(SUCCESS)"
}
t_check_ci_red_colon() { # 첫 ':' 에서 가르므로 CHECK 에 ':' 가 들어도 된다. 여러 번 주면 순번으로 갈린다
  proof_setup; rollup "$T_SHA" "$(cr 'ios:unit' COMPLETED FAILURE)"; rollup "$M_SHA" "$(cr 'ios:unit' COMPLETED SUCCESS)"
  red_run --ci-red "$T_SHA:ios:unit" --ci-red "$M_SHA:ios:unit"
  expect_has "EVIDENCE OK ci-red#1 ${T_SHA:0:12} ios:unit: 실패(FAILURE)"; expect_has "EVIDENCE FAIL ci-red#2 ${M_SHA:0:12} ios:unit: 통과(SUCCESS), 바뀐 경로 b"
}
t_check_ci_red_args() { # SHA 는 7~40자 소문자 16진수 커밋, CHECK 는 비지 않은 한 줄이어야 한다
  proof_setup; local a
  for a in "HEAD:android" "${T_SHA:0:6}:android" "deadbeef:android" "$T_SHA" "$T_SHA:" "$T_SHA:a"$'
'"b"; do
    red_run --ci-red "$a"; expect_rc 2; expect_err "--ci-red"; expect_not "SHAPE"
  done
}
t_check_ci_red_wait() { # --ci-wait 는 --ci 없이 --ci-red 의 WAIT 에도 듣는다
  proof_setup; rollup "$T_SHA" "$(cr 'android test' IN_PROGRESS -)"; rollup_json "$(cr 'android test' COMPLETED FAILURE)" > "$ST/rollup_$T_SHA.next"
  red_run --ci-red "$T_SHA:android test" --ci-wait
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK ci-red#1 ${T_SHA:0:12} android test: 실패(FAILURE)"; expect_not "WAIT"
  rollup "$T_SHA" "$(cr 'ios:unit' IN_PROGRESS -)"; cp "$ST/rollup_$T_SHA.json" "$ST/rollup_$T_SHA.next"; rollup "$HEAD_SHA" "$(cr lint COMPLETED SUCCESS)"
  printf 'f=%s/pr_7.json; jq %s "$f" > "$f.t" && mv "$f.t" "$f"\n' "$ST" "'.headRefOid=\"$(printf %040d 1)\"'" > "$ST/graphql_hook"
  red_run --ci --ci-red "$T_SHA:ios:unit" --ci-wait
  expect_has "RERUN ci ${HEAD_SHA:0:12}: HEAD 가 바뀌었다"; expect_has "RERUN ci-red#1 ${T_SHA:0:12} ios:unit: HEAD 가 바뀌었다"; expect_not "WAIT"
}
t_check_revert_pair_ok() { # tree(R) == tree(M^) 이고 R 이 PR HEAD 의 조상이면 받는다
  proof_setup; red_run --revert-pair "${M_SHA:0:9}:$R_SHA"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK revert-pair#1 ${M_SHA:0:12}:${R_SHA:0:12}: tree(R) == tree(M^)"; expect_not_called "api graphql"
}
t_check_revert_pair_differs() { # R 이 M 을 다 되돌리지 않았으면 반증이고, 다른 경로를 싣는다
  proof_setup; carry_commit "fix: 덜 되돌림" b; local r2=$HEAD_SHA
  red_run --revert-pair "$M_SHA:$r2"; expect_rc 0; expect_has "EVIDENCE FAIL revert-pair#1 ${M_SHA:0:12}:${r2:0:12}: tree(R) 와 tree(M^) 가 다르다: b"
}
t_check_revert_pair_unusable() { # R 이 PR HEAD 의 조상이 아니거나 M 이 R 의 조상이 아니면 RERUN
  proof_setup; local side
  side=$(git -C "$T/wt" commit-tree "$T_SHA^{tree}" -p "$M_SHA" -m side)
  red_run --revert-pair "$M_SHA:$side"; expect_has "RERUN revert-pair#1 ${M_SHA:0:12}:${side:0:12}: R 이 HEAD 의 조상이 아니다"; expect_not "EVIDENCE"
  red_run --revert-pair "$R_SHA:$M_SHA"; expect_has "RERUN revert-pair#1 ${R_SHA:0:12}:${M_SHA:0:12}: M 이 R 의 조상이 아니다"; expect_not "EVIDENCE"
  local a; for a in "$M_SHA" "$M_SHA:HEAD" "HEAD:$R_SHA" "$M_SHA:deadbeef"; do
    red_run --revert-pair "$a"; expect_rc 2; expect_err "--revert-pair"; expect_not "SHAPE"
  done
}
# 이력 다시 쓰기(--no-rewrite): 리뷰한 SHA 가 PR HEAD 의 조상이어야 한다. SHAPE 와 exit 에 세지 않는다
t_check_history_kept() { # 리뷰한 SHA 위에 커밋을 더하거나 merge 해도 조상이다
  setup_repo; git -C "$T/wt" fetch -q origin; carry_commit "fix: more" src.sh
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --no-rewrite "${OLD:0:9}"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE OK history ${OLD:0:12}"; expect_not "EVIDENCE FAIL"
  pr 7 headRefOid="$(printf %040d 1)"; run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --no-rewrite "$OLD"
  expect_has "RERUN history ${OLD:0:12}: PR HEAD 0000000000"; expect_not "EVIDENCE"
}
t_check_history_rewritten() { # amend, rebase 로 리뷰한 SHA 가 HEAD 의 조상에서 빠지면 EVIDENCE FAIL 이다
  setup_repo; git -C "$T/wt" fetch -q origin; OLD=$HEAD_SHA
  git -C "$T/wt" commit -q --amend -m "feat: b 다시"; carry_head
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --no-rewrite "$OLD"
  expect_rc 0; expect_last "SHAPE OK"; expect_has "EVIDENCE FAIL history ${OLD:0:12}: HEAD 의 조상이 아니다"; expect_not "EVIDENCE OK"
}
t_check_history_args() { # --no-rewrite 는 --carry 와 같이 7~40자 소문자 16진수 커밋만 받는다
  setup_repo; local a
  for a in HEAD "${HEAD_SHA:0:6}" "$(printf %s "$HEAD_SHA" | tr a-f A-F)" deadbeef; do
    run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --no-rewrite "$a"
    expect_rc 2; expect_err "--no-rewrite"; expect_not "SHAPE"
  done
}

# 필수 trailer(--require-trailer): base 이후 merge 가 아닌 커밋마다 메시지의 어느 줄이든 ERE 에 맞아야 한다
trailer_setup() { # 첫 커밋에 trailer 를 달고, trailer 가 본문 가운데 줄에 있는 커밋을 하나 더한다
  setup_repo; git -C "$T/wt" fetch -q origin
  git -C "$T/wt" commit -q --amend -m "feat: b" -m "Closes #5" -m "Co-Authored-By: x <x@x>"
  echo c > "$T/wt/c"; git -C "$T/wt" add c; git -C "$T/wt" commit -qm "fix: c" -m "Co-Authored-By: x <x@x>" -m "뒤 문단"; carry_head
}
t_check_trailer_ok() {
  trailer_setup
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --require-trailer '^Co-Authored-By: '
  expect_rc 0; expect_last "SHAPE OK"; expect_has "OK 커밋마다 /^Co-Authored-By: / 있음"; expect_not "FAIL"
}
t_check_trailer_missing() { # 빠진 커밋마다 SHAPE 에 세는 FAIL 이고, 그 커밋의 12자 SHA 와 제목을 적는다
  trailer_setup; echo d > "$T/wt/d"; git -C "$T/wt" add d; git -C "$T/wt" commit -qm "fix: d 빠짐"; carry_head
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --require-trailer '^Co-Authored-By: ' --require-trailer '^Signed-off-by: '
  expect_rc 1; expect_last "SHAPE FAIL"
  expect_has "FAIL require-trailer: ${HEAD_SHA:0:12} fix: d 빠짐 (/^Co-Authored-By: / 없음)"
  expect_has "FAIL require-trailer: ${HEAD_SHA:0:12} fix: d 빠짐 (/^Signed-off-by: / 없음)"
  expect_has "fix: c (/^Signed-off-by: / 없음)"; expect_not "fix: c (/^Co-Authored-By: / 없음)"
}
t_check_trailer_merge() { # 따라잡기 merge 커밋에는 trailer 가 없어도 된다
  trailer_setup
  ( cd "$T/repo" && echo s > s && git add s && git commit -qm "형제 PR" && git push -q origin main ) >/dev/null 2>&1
  git -C "$T/wt" fetch -q origin; git -C "$T/wt" merge -q --no-edit origin/main >/dev/null 2>&1; carry_head
  [ "$(git -C "$T/wt" rev-list --count --merges HEAD^..HEAD)" = 1 ] || bad "merge 커밋을 만들지 못했다"
  run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --require-trailer '^Co-Authored-By: '
  expect_rc 0; expect_last "SHAPE OK"; expect_has "OK 커밋마다 /^Co-Authored-By: / 있음"
}
t_check_trailer_args() { # 틀린 ERE, 줄바꿈이 든 값, 빈 줄에도 맞는 ERE(모든 커밋이 통과한다)는 인자 오류다
  setup_repo; local e
  for e in '[' '.*' '^$|x' '^X$'$'\n''^Y$' '^X$'$'\r'; do
    run pr-check.sh --repo o/r --pr 7 --worktree "$T/wt" --require-trailer "$e"
    expect_rc 2; expect_err "--require-trailer"; expect_not "SHAPE"
  done
}

# ---- temp-tree.sh
t_tree_roundtrip() { # 사본을 꺼내 의존성을 걸고 복사하고 표식을 쓰며, 작업 트리를 더럽히지 않고, 지우면 사라진다
  setup_repo; mkdir -p "$T/repo/deps" "$T/src"; echo dep > "$T/repo/deps/x"; echo p > "$T/src/p"
  run temp-tree.sh add "$T/tmp1" main --link deps --copy "$T/src:plugins" --file .marker=v3
  expect_rc 0; expect_last "$(cd "$T" && pwd -P)/tmp1"
  [ -L "$T/tmp1/deps" ] && [ "$(cat "$T/tmp1/deps/x")" = dep ] || bad "--link 가 걸리지 않았다"
  [ -f "$T/tmp1/plugins/p" ] && [ ! -L "$T/tmp1/plugins" ] || bad "--copy 가 복사본이 아니다"
  [ "$(cat "$T/tmp1/.marker")" = v3 ] || bad "--file 이 쓰이지 않았다"
  case $(git -C "$T/tmp1" status --porcelain) in *temp-tree*) bad "기록 파일이 작업 트리에 있다" ;; esac
  run temp-tree.sh remove "$T/tmp1"; expect_rc 0; expect_gone "$T/tmp1"; [ -f "$T/repo/deps/x" ] || bad "remove 가 주 체크아웃의 의존성을 지웠다"
}
t_tree_refuses() {
  setup_repo; run temp-tree.sh remove "$T/repo"; expect_rc 2
  run temp-tree.sh add "$T/wt" main; expect_rc 2
  run temp-tree.sh add "$T/tmp2" main --link nope; expect_rc 2; expect_gone "$T/tmp2"
  mkdir "$T/plain"; run temp-tree.sh remove "$T/plain"; expect_rc 2
}
t_tree_many_worktrees() { # worktree 목록이 파이프 버퍼보다 길어도 주 체크아웃을 찾는다(git 이 SIGPIPE 로 죽어 exit 141 이 되지 않는다)
  setup_repo; mkdir "$T/stub"
  awk 'BEGIN { for (i = 0; i < 5000; i++) printf "worktree /fake/%d\nHEAD 0000000000000000000000000000000000000000\nbranch refs/heads/f%d\n\n", i, i }' > "$T/stub/more"
  printf '%s\n' '#!/bin/sh' "'$(command -v git)' \"\$@\" || exit" "[ \"\$*\" != 'worktree list --porcelain' ] || exec cat '$T/stub/more'" > "$T/stub/git"
  chmod +x "$T/stub/git"
  PATH="$T/stub:$PATH" run temp-tree.sh add "$T/tmp1" main
  expect_rc 0; expect_last "$(cd "$T" && pwd -P)/tmp1"
}
# uv 스텁(UVBIN 을 PATH 앞에 둔 경우에만 보인다). 호출마다 $ST/uv_calls 에 인자, cwd, UV_PROJECT_ENVIRONMENT, uv.lock 내용을 남기고
# .venv/pyvenv.cfg 를 만든다. $ST/uv_fail 이 있으면 exit 1. stdout 에도 한 줄 낸다(마지막 줄 계약을 지키는지 본다).
UVBIN=$ROOT/uvbin; mkdir -p "$UVBIN"
cat > "$UVBIN/uv" <<'STUB'
#!/usr/bin/env bash
st=${ST:?}
{ echo "args: $*"; echo "cwd: $(pwd -P)"; echo "env: ${UV_PROJECT_ENVIRONMENT-unset}"; [ ! -f uv.lock ] || echo "lock: $(cat uv.lock)"; } >> "$st/uv_calls"
[ ! -f "$st/uv_fail" ] || { echo "error: stub sync failed" >&2; exit 1; }
mkdir -p .venv && echo "uv = stub" > .venv/pyvenv.cfg
echo "Resolved 1 package"
STUB
chmod +x "$UVBIN/uv"
nouv_path() { local d out='' ds; IFS=: read -ra ds <<< "$PATH"; for d in "${ds[@]}"; do [ -x "$d/uv" ] || out=${out:+$out:}$d; done; echo "$out"; }
wt_list() { git -C "$T/repo" worktree list --porcelain; }
# fake_venv <REL> <pyvenv.cfg 내용> [direct_url.json 내용] -- 주 체크아웃에 가짜 venv 를 만든다
fake_venv() {
  local v=$T/repo/$1 di; rm -rf "$v"; di=$v/lib/python3.12/site-packages/x-0.1.0.dist-info; mkdir -p "$di"
  printf '%s\n' "$2" > "$v/pyvenv.cfg"
  if [ -n "${3:-}" ]; then printf '%s\n' "$3" > "$di/direct_url.json"; fi
}
py_commit() { ( cd "$T/repo" && mkdir -p py && echo '[project]' > py/pyproject.toml && git add py && git commit -qm py ) >/dev/null 2>&1; }
t_tree_link_editable() { # editable 설치 venv 의 --link 는 두 표기 모두 사본 없이 exit 2 로 거절하고 --venv 를 가리킨다
  setup_repo; local before form; before=$(wt_list)
  for form in '"editable":true' '"editable": true'; do
    fake_venv .venv 'home = /usr/bin' "{\"url\":\"file:///src\",\"dir_info\":{$form}}"
    run temp-tree.sh add "$T/tmp3" main --link .venv
    expect_rc 2; expect_err "temp-tree: "; expect_err ".venv"; expect_err "x-0.1.0.dist-info"; expect_err "--venv . 를 쓴다"
    expect_gone "$T/tmp3"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다($form)"
  done
}
t_tree_link_uv_venv() { # uv 가 만든 venv 의 --link 는 editable 이 없어도 거절하고 REL 의 부모를 --venv 로 가리킨다
  setup_repo; local before; before=$(wt_list)
  fake_venv py/.venv "$(printf 'home = /usr/bin\nuv = 0.11.14')"
  run temp-tree.sh add "$T/tmp4" main --link py/.venv
  expect_rc 2; expect_err "py/.venv"; expect_err "uv venv"; expect_err "--venv py 를 쓴다"
  expect_gone "$T/tmp4"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
}
t_tree_link_plain_venv() { # uv 표식도 editable 도 없는 venv 와 pyvenv.cfg 가 없는 디렉터리(editable 표식이 있어도)는 지금처럼 건다
  setup_repo; fake_venv .venv 'home = /usr/bin' '{"url":"file:///src","dir_info":{"editable": false}}'
  fake_venv site 'home = /usr/bin' '{"url":"file:///src","dir_info":{"editable": true}}'; rm "$T/repo/site/pyvenv.cfg"
  run temp-tree.sh add "$T/tmp5" main --link .venv --link site
  expect_rc 0; expect_last "$(cd "$T" && pwd -P)/tmp5"; [ -L "$T/tmp5/.venv" ] && [ -L "$T/tmp5/site" ] || bad "--link 가 걸리지 않았다"
  run temp-tree.sh remove "$T/tmp5"; expect_rc 0; expect_gone "$T/tmp5"; expect_path "$T/repo/.venv/pyvenv.cfg"
}
t_tree_venv() { # --venv 는 사본의 DIR 에서 호출자 env 를 떼고 uv sync --offline --frozen 을 돌고, 마지막 줄은 사본 경로, remove 가 지운다
  setup_repo; py_commit; local p; p=$(cd "$T" && pwd -P)/tmp6
  UV_PROJECT_ENVIRONMENT=$T/elsewhere PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp6" main --venv py
  expect_rc 0; expect_last "$p"; expect_not "Resolved"
  grep -qxF "args: sync --offline --frozen" "$ST/uv_calls" 2>/dev/null || bad "uv 인자가 다르다: $(cat "$ST/uv_calls" 2>/dev/null)"
  grep -qxF "cwd: $p/py" "$ST/uv_calls" 2>/dev/null || bad "uv 의 cwd 가 사본의 py 가 아니다"
  grep -qxF "env: unset" "$ST/uv_calls" 2>/dev/null || bad "호출자의 UV_PROJECT_ENVIRONMENT 가 uv 에 갔다"
  expect_path "$p/py/.venv/pyvenv.cfg"; expect_gone "$T/elsewhere"
  run temp-tree.sh remove "$T/tmp6"; expect_rc 0; expect_gone "$T/tmp6"
}
t_tree_venv_order() { # --copy 로 넣은 uv.lock 을 sync 가 본다(--copy 뒤에 sync 한다)
  setup_repo; echo L1 > "$T/lock"
  PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp7" main --venv py --copy "$T/lock:py/uv.lock"
  expect_rc 0; grep -qxF "lock: L1" "$ST/uv_calls" 2>/dev/null || bad "sync 가 --copy 한 uv.lock 을 보지 못했다: $(cat "$ST/uv_calls" 2>/dev/null)"
}
t_tree_venv_no_uv() { # PATH 에 uv 가 없으면 사본을 만들기 전에 exit 2
  setup_repo; py_commit; local before; before=$(wt_list)
  PATH=$(nouv_path) run temp-tree.sh add "$T/tmp8" main --venv py
  expect_rc 2; expect_err "PATH 에 없다"; case $ERR in *"uv sync 가 졌다"*) bad "사전 검사가 아니라 sync 에서 졌다: $ERR" ;; esac
  expect_gone "$T/tmp8"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
}
t_tree_venv_sync_fails() { # sync 가 지면 uv 의 메시지를 남기고 사본을 지운 뒤 exit 2, 같은 명령을 다시 돌리면 된다
  setup_repo; py_commit; local before; before=$(wt_list); touch "$ST/uv_fail"
  PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp9" main --venv py
  expect_rc 2; expect_err "stub sync failed"; expect_gone "$T/tmp9"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
  rm -f "$ST/uv_fail"; PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp9" main --venv py
  expect_rc 0; expect_last "$(cd "$T" && pwd -P)/tmp9"
}
t_tree_venv_linked_venv() { # --venv 와 함께 주면 표식 없는 venv 의 --link 도 사전 검사가 사본 없이 거절한다(sync 가 주 체크아웃 venv 에 쓴다)
  setup_repo; py_commit; local before; before=$(wt_list)
  fake_venv py/.venv 'home = /usr/bin'
  PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp11" main --link py/.venv --venv py
  expect_rc 2; expect_err "--link py/.venv 은 Python venv 라 --venv 와 함께 걸지 않는다"; expect_gone "$T/tmp11"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
  [ ! -s "$ST/uv_calls" ] || bad "uv 가 불렸다"
  ! grep -q '^uv = stub' "$T/repo/py/.venv/pyvenv.cfg" || bad "주 체크아웃 venv 가 바뀌었다"
}
t_tree_venv_linked_venv_subdir() { # uv 는 DIR 위의 프로젝트 루트 .venv 를 쓰므로 DIR 아래가 아닌 venv 링크도 --venv 와 함께면 거절한다
  setup_repo; py_commit; ( cd "$T/repo" && mkdir -p py/sub && echo s > py/sub/s && git add py && git commit -qm sub ) >/dev/null 2>&1
  local before; before=$(wt_list); fake_venv py/.venv 'home = /usr/bin'
  PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp13" main --link py/.venv --venv py/sub
  expect_rc 2; expect_err "--link py/.venv 은 Python venv 라 --venv 와 함께 걸지 않는다"
  expect_gone "$T/tmp13"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
  [ ! -s "$ST/uv_calls" ] || bad "uv 가 불렸다"
  [ "$(cat "$T/repo/py/.venv/pyvenv.cfg")" = 'home = /usr/bin' ] || bad "주 체크아웃 venv 가 바뀌었다"
}
t_tree_venv_root() { # --venv . (저장소 루트의 uv 프로젝트)는 사본 루트에서 sync 한다
  setup_repo; local p; p=$(cd "$T" && pwd -P)/tmp14
  PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp14" main --venv .
  expect_rc 0; expect_last "$p"; grep -qxF "cwd: $p" "$ST/uv_calls" 2>/dev/null || bad "uv 의 cwd 가 사본 루트가 아니다"
  expect_path "$p/.venv/pyvenv.cfg"
}
t_tree_venv_sibling() { # 사본과 이름 앞부분이 같은 옆 디렉터리도 사본 밖이다
  setup_repo; mkdir "$T/tmp15b"; local before; before=$(wt_list)
  PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp15" main --venv ../tmp15b
  expect_rc 2; expect_err "사본 밖"; expect_gone "$T/tmp15"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
  [ ! -s "$ST/uv_calls" ] || bad "uv 가 불렸다"; expect_gone "$T/tmp15b/.venv"
}
t_tree_venv_missing_dir() { # 사본에 없는 DIR 은 sync 전에 exit 2
  setup_repo; local before; before=$(wt_list)
  PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp16" main --venv nope
  expect_rc 2; expect_err "사본에 --venv nope 가 없다"; expect_gone "$T/tmp16"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
  [ ! -s "$ST/uv_calls" ] || bad "uv 가 불렸다"
}
t_tree_venv_linked_dir() { # --venv DIR 자체가 --link 로 건 symlink 면 사본 밖이므로 사본 없이 거절한다
  setup_repo; local before; before=$(wt_list)
  mkdir -p "$T/repo/py" && echo '[project]' > "$T/repo/py/pyproject.toml"
  PATH="$UVBIN:$PATH" run temp-tree.sh add "$T/tmp12" main --link py --venv py
  expect_rc 2; expect_err "사본 밖"; expect_gone "$T/tmp12"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
  [ ! -s "$ST/uv_calls" ] || bad "uv 가 불렸다"; expect_gone "$T/repo/py/.venv"
}
t_tree_rollback() { # worktree add 뒤의 다른 실패(--file 이 쓸 수 없는 자리)도 사본을 남기지 않는다
  setup_repo; local before; before=$(wt_list)
  run temp-tree.sh add "$T/tmp10" main --file a/x=1
  expect_rc 2; expect_gone "$T/tmp10"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
}
# dirty_wt -- wt 에 커밋 안 된 변경을 둔다: 스테이징한 수정(b), 미스테이징 수정(a), 스테이징한 바이너리 추가(s.bin), untracked(u/n, 바이너리 u/z.bin)
dirty_wt() {
  ( cd "$T/wt" && echo b2 > b && printf 'x\0y\n' > s.bin && git add b s.bin && echo a2 > a
    mkdir u && echo n > u/n && printf '\0\1\2' > u/z.bin ) >/dev/null 2>&1
}
same_file() { cmp -s "$1" "$2" || bad "$2 가 $1 과 다르다"; }
t_tree_relocate_moves() { # 커밋 안 된 변경(스테이징, 미스테이징, untracked, 바이너리)이 같은 브랜치의 새 worktree <옛 경로>-r1 로 옮겨진다
  setup_repo; dirty_wt; local p; p=$(cd "$T" && pwd -P)
  run temp-tree.sh relocate "$T/wt"
  expect_rc 0; expect_last "RELOCATED $p/wt-r1 feat $HEAD_SHA"
  [ "$(git -C "$p/wt-r1" symbolic-ref -q HEAD)" = refs/heads/feat ] || bad "새 worktree 가 feat 에 있지 않다"
  local f; for f in a b s.bin u/n u/z.bin; do same_file "$p/wt/$f" "$p/wt-r1/$f"; done
}
t_tree_relocate_old() { # 옛 worktree 는 detached 이고 표식(새 경로)이 있다. 브랜치는 하나로 남고, 옛 worktree 의 커밋은 브랜치를 움직이지 않는다
  setup_repo; dirty_wt; local p heads; p=$(cd "$T" && pwd -P); heads=$(git -C "$T/repo" for-each-ref refs/heads)
  run temp-tree.sh relocate "$T/wt"; expect_rc 0
  ! git -C "$p/wt" symbolic-ref -q HEAD >/dev/null || bad "옛 worktree 가 detached 가 아니다"
  [ "$(git -C "$p/wt" rev-parse HEAD)" = "$HEAD_SHA" ] || bad "옛 worktree 의 HEAD 가 바뀌었다"
  [ "$(cat "$(git -C "$p/wt" rev-parse --absolute-git-dir)/temp-tree-relocated" 2>/dev/null)" = "$p/wt-r1" ] || bad "옛 worktree 에 새 경로 표식이 없다"
  [ "$(git -C "$T/repo" for-each-ref refs/heads)" = "$heads" ] || bad "브랜치 목록이 바뀌었다"
  [ "$(wt_list | grep -cxF 'branch refs/heads/feat')" = 1 ] || bad "feat 를 쓰는 worktree 가 하나가 아니다"
  git -C "$p/wt" commit -qam late >/dev/null 2>&1
  [ "$(git -C "$T/repo" rev-parse feat)" = "$HEAD_SHA" ] || bad "옛 worktree 의 커밋이 feat 를 움직였다"
  run temp-tree.sh remove "$T/wt"; expect_rc 0; expect_gone "$T/wt"; expect_path "$p/wt-r1/u/n"
}
t_tree_relocate_k() { # 새 경로의 k 는 <옛 경로>-r<k> 가 비어 있는(없는) 가장 작은 수다
  setup_repo; local p; p=$(cd "$T" && pwd -P); mkdir "$T/wt-r1" "$T/wt-r3"; echo x > "$T/wt-r1/x"
  run temp-tree.sh relocate "$T/wt"
  expect_rc 0; expect_last "RELOCATED $p/wt-r2 feat $HEAD_SHA"; expect_gone "$T/wt-r4"
}
t_tree_relocate_refuses() { # 옛 경로가 worktree 가 아니면(없는 경로, 일반 디렉터리, 주 체크아웃, detached worktree) 아무것도 만들지 않고 exit 2
  setup_repo; local before d; mkdir "$T/plain"; git -C "$T/repo" worktree add -q --detach "$T/det" main >/dev/null 2>&1; before=$(wt_list)
  for d in none plain repo det; do
    run temp-tree.sh relocate "$T/$d"
    expect_rc 2; expect_err "temp-tree: "; expect_gone "$T/$d-r1"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다($d)"
  done
  [ "$(git -C "$T/repo" symbolic-ref -q HEAD)" = refs/heads/main ] || bad "주 체크아웃이 detached 가 됐다"
}
t_tree_relocate_rollback() { # 새 worktree 를 만든 뒤 실패하면 새 worktree 를 지우고 옛 worktree 를 브랜치로 되돌린다. 다시 돌리면 --link, --file 을 새 worktree 에 건다
  setup_repo; dirty_wt; mkdir -p "$T/repo/deps"; echo dep > "$T/repo/deps/x"; local p before; p=$(cd "$T" && pwd -P); before=$(wt_list)
  run temp-tree.sh relocate "$T/wt" --file a/x=1
  expect_rc 2; expect_gone "$T/wt-r1"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다"
  [ "$(git -C "$p/wt" symbolic-ref -q HEAD)" = refs/heads/feat ] || bad "옛 worktree 가 feat 로 돌아오지 않았다"
  [ "$(cat "$p/wt/b")" = b2 ] && [ -f "$p/wt/u/n" ] || bad "옛 worktree 의 변경이 사라졌다"
  expect_gone "$(git -C "$p/wt" rev-parse --absolute-git-dir)/temp-tree-relocated"
  run temp-tree.sh relocate "$T/wt" --link deps --file .m=v
  expect_rc 0; expect_last "RELOCATED $p/wt-r1 feat $HEAD_SHA"
  [ -L "$p/wt-r1/deps" ] && [ "$(cat "$p/wt-r1/.m")" = v ] || bad "--link, --file 이 새 worktree 에 걸리지 않았다"
}

t_tree_relocate_submodule() { # 서브모듈의 변경(가리키는 커밋, 안의 untracked)은 옮기지 않으므로 아무것도 만들지 않고 exit 2
  setup_repo; local before
  git init -q "$T/sub" && git -C "$T/sub" commit -q --allow-empty -m s1
  ( cd "$T/repo" && git -c protocol.file.allow=always submodule -q add "$T/sub" sub && git commit -qm sub
    cd "$T/wt" && git merge -q main && git -c protocol.file.allow=always submodule -q update --init ) >/dev/null 2>&1
  echo in > "$T/wt/sub/inside"; before=$(wt_list)
  run temp-tree.sh relocate "$T/wt"
  expect_rc 2; expect_err "서브모듈"; expect_gone "$T/wt-r1"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다(안의 변경)"
  rm "$T/wt/sub/inside"; git -C "$T/wt/sub" commit -q --allow-empty -m s2
  run temp-tree.sh relocate "$T/wt"
  expect_rc 2; expect_err "서브모듈"; expect_gone "$T/wt-r1"; [ "$(wt_list)" = "$before" ] || bad "worktree 목록이 바뀌었다(가리키는 커밋)"
  [ "$(git -C "$T/wt" symbolic-ref -q HEAD)" = refs/heads/feat ] || bad "옛 worktree 가 feat 에 있지 않다"
}
t_tree_relocate_tag() { # 브랜치와 같은 이름의 태그가 있어도 새 worktree 는 그 브랜치에 있다
  setup_repo; dirty_wt; local p; p=$(cd "$T" && pwd -P); git -C "$T/repo" tag feat main
  run temp-tree.sh relocate "$T/wt"
  expect_rc 0; expect_last "RELOCATED $p/wt-r1 feat $HEAD_SHA"
  [ "$(git -C "$p/wt-r1" symbolic-ref -q HEAD)" = refs/heads/feat ] || bad "새 worktree 가 feat 에 있지 않다"
}
t_tree_relocate_config() { # 사용자 설정(diff.noprefix, apply.whitespace=fix)과 상관없이 변경을 바이트 그대로 옮긴다
  setup_repo; local p; p=$(cd "$T" && pwd -P)
  git -C "$T/repo" config diff.noprefix true; git -C "$T/repo" config apply.whitespace fix
  printf 'a   \nl2\t\n' > "$T/wt/a"; printf 's \n' > "$T/wt/ws"; git -C "$T/wt" add ws
  run temp-tree.sh relocate "$T/wt"
  expect_rc 0; same_file "$p/wt/a" "$p/wt-r1/a"; same_file "$p/wt/ws" "$p/wt-r1/ws"
}
t_tree_relocate_staged() { # 스테이징한 변경(새 파일, 이름 바꾸기)은 스테이징된 채로, 미스테이징 변경은 미스테이징으로 옮겨진다
  setup_repo; local p; p=$(cd "$T" && pwd -P)
  ( cd "$T/wt" && echo n > staged_new && git add staged_new && git mv b b2 && echo a2 > a ) >/dev/null 2>&1
  run temp-tree.sh relocate "$T/wt"; expect_rc 0
  [ "$(git -C "$p/wt-r1" diff --cached --name-status HEAD)" = "$(git -C "$p/wt" diff --cached --name-status HEAD)" ] || bad "스테이징이 다르다: $(git -C "$p/wt-r1" diff --cached --name-status HEAD | tr '\n' '|')"
  [ "$(git -C "$p/wt-r1" diff --name-status)" = "$(git -C "$p/wt" diff --name-status)" ] || bad "미스테이징 변경이 다르다: $(git -C "$p/wt-r1" diff --name-status | tr '\n' '|')"
  [ -z "$(git -C "$p/wt-r1" ls-files --others --exclude-standard)" ] || bad "스테이징한 것이 untracked 로 왔다: $(git -C "$p/wt-r1" ls-files --others --exclude-standard | tr '\n' '|')"
}
t_tree_relocate_overlap() { # 스테이징 패치와 미스테이징 패치가 한 경로를 함께 건드려도(git add -N 한 파일, 디렉터리, ignore 되는 파일, 스테이징한 뒤 다시 고친 파일) git status, git diff, git diff --cached 가 옛 worktree 와 같다
  setup_repo; local p g; p=$(cd "$T" && pwd -P); echo ign >> "$T/repo/.git/info/exclude"
  ( cd "$T/wt" && echo n > nf && mkdir d && echo 1 > d/x && echo 2 > d/y && echo i > ign && git add -N nf d && git add -N -f ign
    echo b2 > b && echo a2 > a && git add a b && echo a3 > a ) >/dev/null 2>&1
  run temp-tree.sh relocate "$T/wt"; expect_rc 0
  for g in 'status --porcelain' diff 'diff --cached'; do
    [ "$(git -C "$p/wt-r1" $g)" = "$(git -C "$p/wt" $g)" ] || bad "git $g 이 다르다: $(git -C "$p/wt-r1" $g | tr '\n' '|')"
  done
}
# ---- mutate.sh
mut_setup() { T=$(mktemp -d "$ROOT/m.XXXX"); mkdir "$T/tmp"; printf 'limit=3\nother=1\n' > "$T/f"; printf '#!/bin/sh\ngrep -q "limit=3" %s\n' "$T/f" > "$T/t.sh"; }
t_mut_killed() { mut_setup; TMPDIR=$T/tmp RUN_DIR=$T run mutate.sh --file "$T/f" --from 'limit=3' --to 'limit=4' -- sh "$T/t.sh"
  RUN_DIR=''; expect_rc 0; expect_last "KILLED rc=1"; grep -q 'limit=3' "$T/f" || bad "되돌리지 않았다"; mut_no_leftover; }
t_mut_survived() { mut_setup; RUN_DIR=$T run mutate.sh --file "$T/f" --from 'other=1' --to 'other=2' -- sh "$T/t.sh"
  RUN_DIR=''; expect_rc 1; expect_last "SURVIVED"; grep -q 'other=1' "$T/f" || bad "되돌리지 않았다"; }
t_mut_baseline_red() { mut_setup; RUN_DIR=$T run mutate.sh --file "$T/f" --from 'other=1' --to 'other=2' -- false
  RUN_DIR=''; expect_rc 2; grep -q 'other=1' "$T/f" || bad "파일이 바뀌었다"; }
t_mut_not_unique() { mut_setup; printf 'a\na\n' > "$T/g"; RUN_DIR=$T run mutate.sh --file "$T/g" --from 'a' --to 'b' -- true
  RUN_DIR=''; expect_rc 2; [ "$(cat "$T/g")" = $'a\na' ] || bad "파일이 바뀌었다"
  RUN_DIR=$T run mutate.sh --file "$T/g" --from 'zz' --to 'b' -- true; RUN_DIR=''; expect_rc 2; }
t_mut_literal() { # 정규식 특수문자도 글자 그대로 바꾼다
  mut_setup; printf 'x = a.b(c)*$d\n' > "$T/h"; RUN_DIR=$T run mutate.sh --no-baseline --file "$T/h" --from 'a.b(c)*$d' --to 'q' -- grep -q 'a.b' "$T/h"
  RUN_DIR=''; expect_rc 0; [ "$(cat "$T/h")" = 'x = a.b(c)*$d' ] || bad "되돌리지 않았다"; }

mut_py_cmd() { # mut_py_cmd <스크립트> <조건> -- mtime 을 고정하고 .pyc 를 직접 쓰는 시험 명령을 만든다
  printf '#!/bin/sh\ncd "%s" || exit 9\ntouch -d "2026-01-01 00:00:00" m.py || exit 9\nenv -u PYTHONDONTWRITEBYTECODE python3 -c "import m, sys; sys.exit(0 if %s else 1)"\n' "$T/py" "$2" > "$1"
}
mut_py_setup() {
  command -v python3 >/dev/null || { echo "SKIP python3 없음: $CASE"; return 1; }
  mut_setup; mkdir "$T/py"; printf 'X = 90\n' > "$T/py/m.py"
}
t_mut_pyc_stale() { # 같은 mtime, 같은 크기의 낡은 .pyc 가 있어도 변이 내용으로 돌고, 되돌린 뒤 .pyc 가 남지 않는다
  mut_py_setup || return 0; mut_py_cmd "$T/pys.sh" 'm.X == 90'
  RUN_DIR=$T run mutate.sh --file "$T/py/m.py" --from 'X = 90' --to 'X = 91' -- sh "$T/pys.sh"
  RUN_DIR=''; expect_rc 0; expect_last "KILLED rc=1"
  ls "$T/py/__pycache__"/m.*.pyc >/dev/null 2>&1 && bad "되돌린 뒤 대상의 .pyc 가 남았다"; }
t_mut_pyc_false_killed() { # 앞 변이의 .pyc 가 같은 길이의 다음 변이를 가리지 않는다
  mut_py_setup || return 0; mut_py_cmd "$T/pys.sh" 'm.X in (90, 92)'
  RUN_DIR=$T run mutate.sh --no-baseline --file "$T/py/m.py" --from 'X = 90' --to 'X = 91' -- sh "$T/pys.sh"
  RUN_DIR=''; expect_rc 0; expect_last "KILLED rc=1"
  RUN_DIR=$T run mutate.sh --no-baseline --file "$T/py/m.py" --from 'X = 90' --to 'X = 92' -- sh "$T/pys.sh"
  RUN_DIR=''; expect_rc 1; expect_last "SURVIVED"; }
t_mut_pyc_env() { # 시험은 PYTHONDONTWRITEBYTECODE=1 로 돈다
  mut_py_setup || return 0
  printf 'cd "%s" && python3 -c "import m" && [ "$PYTHONDONTWRITEBYTECODE" = 1 ]\n' "$T/py" > "$T/pyd.sh"
  local had=${PYTHONDONTWRITEBYTECODE+x} old=${PYTHONDONTWRITEBYTECODE-}; unset PYTHONDONTWRITEBYTECODE
  RUN_DIR=$T run mutate.sh --file "$T/py/m.py" --from 'X = 90' --to 'X = 91' -- sh "$T/pyd.sh"
  RUN_DIR=''; [ -z "$had" ] || export PYTHONDONTWRITEBYTECODE=$old
  expect_rc 1; expect_last "SURVIVED"; }
t_mut_pyc_stem() { # 점이 든 디렉터리의 확장자 없는 대상: 대상의 캐시만 지우고 다른 모듈의 캐시는 둔다
  mut_setup; mkdir -p "$T/a.b/__pycache__"; printf 'x=1\n' > "$T/a.b/prog"
  : > "$T/a.b/__pycache__/a.cpython-99.pyc"; : > "$T/a.b/__pycache__/prog.cpython-99.pyc"
  RUN_DIR=$T run mutate.sh --no-baseline --file "$T/a.b/prog" --from 'x=1' --to 'x=2' -- true
  RUN_DIR=''; expect_rc 1
  [ -f "$T/a.b/__pycache__/a.cpython-99.pyc" ] || bad "다른 모듈의 캐시를 지웠다"
  [ ! -e "$T/a.b/__pycache__/prog.cpython-99.pyc" ] || bad "대상의 캐시가 남았다"
  printf 'y=1\n' > "$T/a.b/prog.js"; : > "$T/a.b/__pycache__/other.cpython-99.pyc"; : > "$T/a.b/__pycache__/prog.cpython-99.pyc"
  RUN_DIR=$T run mutate.sh --no-baseline --file "$T/a.b/prog.js" --from 'y=1' --to 'y=2' -- true
  RUN_DIR=''; expect_rc 1
  [ -f "$T/a.b/__pycache__/other.cpython-99.pyc" ] || bad "확장자 있는 대상: 다른 캐시를 지웠다"
  [ ! -e "$T/a.b/__pycache__/prog.cpython-99.pyc" ] || bad "확장자 있는 대상: 대상의 캐시가 남았다"; }

mut_sig_cmd() { # mut_sig_cmd <신호> -- 부모 mutate.sh 에 신호를 보내고 오래 자는 시험 명령을 만든다
  printf '#!/bin/sh\necho ran >&2\nkill -%s $PPID\nsleep 1\ngrep -q "limit=3" %s\n' "$1" "$T/f" > "$T/sig.sh"
}
mut_sig_check() { # mut_sig_check <기대 exit> -- 중단된 실행은 판정 줄 없이 끝나고, 파일은 원본이고, 되돌리기는 한 번만 돈다
  RUN_DIR=''; expect_rc "$1"
  case $(printf '%s\n' "$OUT" | tail -1) in KILLED*|SURVIVED*) bad "중단됐는데 판정을 냈다: $OUT" ;; esac
  [ "$(cat "$T/f")" = $'limit=3\nother=1' ] || bad "파일이 원본이 아니다"
  case $ERR in *"cp:"*) bad "되돌리기가 두 번 돌았다: $ERR" ;; esac
  mut_no_leftover
}
mut_no_leftover() { [ -z "$(ls -A "$T/tmp")" ] || bad "백업이 남았다: $(ls -A "$T/tmp")"; }
t_mut_term() { mut_setup; mut_sig_cmd TERM; TMPDIR=$T/tmp RUN_DIR=$T run mutate.sh --no-baseline --file "$T/f" --from 'limit=3' --to 'limit=4' -- sh "$T/sig.sh"; mut_sig_check 143; }
t_mut_int() {
  case $(trap -p INT) in *"''"*) echo "SKIP INT 무시된 환경: $CASE"; return 0 ;; esac
  mut_setup; mut_sig_cmd INT; TMPDIR=$T/tmp RUN_DIR=$T run mutate.sh --no-baseline --file "$T/f" --from 'limit=3' --to 'limit=4' -- sh "$T/sig.sh"; mut_sig_check 130; }
MUT_ORIG=$'limit=3\nother=1'
mut_single() { TMPDIR=${MUT_TMP:-$T/tmp} RUN_DIR=$T run mutate.sh --file "${MUT_FILE:-$T/f}" --from 'limit=3' --to 'limit=4' "$@"; RUN_DIR=''; }
mut_bad() { # <명령> <몇 번째> <지기 전에 할 일> -- 그 번째 호출만 지는 <명령> 을 $T/bin 에 둔다. 할 일에서 "$to" 는 마지막 인자다
  mkdir "$T/bin"
  printf '#!/bin/sh\nfor to; do :; done\necho x >> %s/%s_n\n[ $(($(wc -l < %s/%s_n))) != %s ] || { %s; exit 1; }\nexec %s "$@"\n' "$T" "$1" "$T" "$1" "$2" "$3" "$(command -v "$1")" > "$T/bin/$1"
  chmod +x "$T/bin/$1"
}
mut_alerted() { # <stderr 의 그 줄> -- 그 줄이 대상과 남겨 둔 원본의 자리를 알리고, 원본은 처음 내용이다
  local b; b=$(ls -d "$T"/tmp/*)
  [ "$1" = "mutate: 변이된 채 남았을 수 있다: '${MUT_FILE:-$T/f}' (원본 '$b')" ] || bad "변이된 채 남은 파일을 알리지 않았다: $ERR"
  [ "$(cat "$b")" = "$MUT_ORIG" ] || bad "남겨 둔 원본이 다르다: $(cat "$b")"
}
mut_not_saved() { # <stderr 전체> -- 원본을 떠 두지 못하면 대상에 쓰기 전에 멈춘다
  expect_rc 2; expect_out ''; expect_stderr "$1"
  [ "$(cat "$T/f")" = "$MUT_ORIG" ] || bad "대상이 바뀌었다: $(cat "$T/f")"
  mut_no_leftover
}
t_mut_save_mktemp() {
  local why; mut_setup; printf 'echo ran >> "%s/ran"; grep -q limit=3 "%s"\n' "$T" "$T/f" > "$T/u.sh"
  why=$(TMPDIR=$T/none mktemp 2>&1)
  MUT_TMP=$T/none mut_single -- sh "$T/u.sh"; mut_not_saved "$why"$'\n''mutate: 원본을 떠 두지 못했다'
  [ "$(cat "$T/ran")" = ran ] || bad "시험이 변이 없는 실행 말고도 돌았다: $(cat "$T/ran")"
}
t_mut_save_cp() { mut_setup; mut_bad cp 1 ': > "$to"'; PATH="$T/bin:$PATH" mut_single -- sh "$T/t.sh"; mut_not_saved 'mutate: 원본을 떠 두지 못했다'; }
t_mut_restore_cp() { # 되돌리지 못하면 판정이 없다. 변이가 걸린 동안 온 신호로 끝날 때는 exit code 가 신호의 것이다
  local s MUTL_BIN base=$CASE CASE=$CASE
  mut_setup; mut_bad cp 2 :; PATH="$T/bin:$PATH" mut_single -- sh "$T/t.sh"
  expect_rc 2; expect_out ''; mut_alerted "$ERR"
  for s in HUP:129 INT:130 TERM:143; do
    CASE="$base ${s%:*}"; mut_setup; mut_bad cp 2 :; MUTL_BIN=$T/bin; printf 'kill -%s $PPID\n' "${s%:*}" > "$T/u.sh"
    mut_spawn --no-baseline --file "$T/f" --from 'limit=3' --to 'limit=4' -- sh u.sh; mutl_wait
    expect_rc "${s#*:}"; expect_out ''; mut_alerted "$ERR"
  done
}
t_mut_restore_second_signal() { # 되돌리는 cp 가 대상을 비운 순간 프로세스 그룹에 같은 신호가 또 온다
  local s MUTL_BIN base=$CASE CASE=$CASE
  for s in HUP:129 INT:130 TERM:143; do
    CASE="$base ${s%:*}"; mut_setup; MUTL_BIN=$T/bin
    mut_bad cp 2 ": > \"\$to\"; kill -s ${s%:*} -- -\$(cat $T/pid); exec $(command -v cp) \"\$@\""
    printf 'kill -%s $PPID\n' "${s%:*}" > "$T/u.sh"
    mut_spawn --no-baseline --file "$T/f" --from 'limit=3' --to 'limit=4' -- sh u.sh; mutl_wait 2>/dev/null # 신호로 죽은 job 의 알림을 버린다
    expect_rc "${s#*:}"; expect_out ''; [ "$(cat "$T/f")" = "$MUT_ORIG" ] || bad "대상을 잃었다: '$(cat "$T/f")' (err: $ERR)"
    mut_no_leftover
  done
}
t_mut_hup_during_test() { # 변이가 걸린 시험이 도는 동안 mutate.sh 에만 온 HUP, TERM
  local s MUTL_BIN='' base=$CASE CASE=$CASE
  for s in HUP:129 TERM:143; do
    CASE="$base ${s%:*}"; mut_setup
    echo 'echo started >> started; i=0; while [ ! -e go ]; do i=$((i + 1)); [ $i -lt 200 ] || exit 124; sleep 0.05; done
i=0; while grep -q limit=4 f && [ $i -lt 40 ]; do i=$((i + 1)); sleep 0.05; done; head -n 1 f > seen' > "$T/u.sh"
    mut_spawn --no-baseline --file "$T/f" --from 'limit=3' --to 'limit=4' -- sh u.sh
    mutl_await "$T/started" 1; kill -"${s%:*}" "$MUTL_PID"; : > "$T/go"; mutl_wait 2>/dev/null; mutl_await "$T/seen" 1
    [ "$(cat "$T/seen")" = 'limit=4' ] || bad "$CASE: 시험이 도는데 대상을 되돌렸다: $(cat "$T/seen")"
    expect_rc "${s#*:}"; expect_out ''; [ "$(cat "$T/f")" = "$MUT_ORIG" ] || bad "$CASE: 대상이 원본이 아니다: $(cat "$T/f")"
    mut_no_leftover
  done
}
t_mut_readonly() { # 쓸 수 없는 대상은 시험을 돌리기 전에 멈춘다
  [ "$(id -u)" != 0 ] || { echo "SKIP root 는 쓰기 권한에 막히지 않는다: $CASE"; return 0; }
  mut_setup; chmod 400 "$T/f"; echo 'echo ran >> ran' > "$T/u.sh"
  mut_single -- sh u.sh
  expect_rc 2; expect_out ''; expect_stderr "mutate: --file 을 쓸 수 없다: '$T/f'"; expect_gone "$T/ran"; mut_no_leftover
}
t_mut_restore_renew() { # perl 의 6번째 호출이 되돌린 파일의 renew 다(앞은 --from 세기, 변이 쓰기, 어느 파일인지 적기, 변이의 renew, 되돌리기 전의 확인)
  mut_setup; mut_bad perl 6 :; PATH="$T/bin:$PATH" mut_single -- sh "$T/t.sh"
  expect_rc 2; expect_out ''; mut_alerted "$ERR"
}
t_mut_restore_dir() { # 디렉터리가 된 대상에는 쓰지 않는다(cp 는 그 안에 넣고 성공한다)
  mut_setup; echo 'mv f was; mkdir f; exit 1' > "$T/u.sh"
  mut_single --no-baseline -- sh u.sh
  expect_rc 2; expect_out ''; mut_alerted "$(tail -n 1 "$T/se")"
}
mut_link_setup() { # <꼴> -- $T/other 는 변이와 관계없는 파일이다. was*, deep* 는 처음부터 $T/f -> real, par* 는 대상이 $T/s/f 다
  mut_setup; MUT_FILE=$T/f; echo precious > "$T/other"
  case $1 in
    waslink*|atomic|deep*) mv "$T/f" "$T/real"; ln -s real "$T/f" ;;
    washard*) ln "$T/f" "$T/real" ;;
    midlink) mv "$T/f" "$T/real"; ln -s real "$T/mid"; ln -s mid "$T/f" ;;
    par*) mkdir "$T/s" "$T/e"; mv "$T/f" "$T/s/f"; MUT_FILE=$T/s/f; echo precious > "$T/e/f" ;;
  esac
}
t_mut_restore_linked() { # 되돌리며 쓰면 다른 곳의 파일이 바뀌게 된 대상에는 쓰지 않는다. copy 는 내용이 같은 다른 파일이고, washard-edited 는 내용이 바뀌어 변이를 쓴 그 파일인지 모른다
  local s MUT_FILE other want base=$CASE CASE=$CASE
  for s in 'sym:ln -sf other f' 'hard:ln -f other f' 'waslink:ln -sf other f' 'deepsym:ln -sf other real' 'deephard:ln -f other real' \
    'midlink:ln -sf other mid' 'parent:mv s s2; ln -s e s' 'copy:cp f c; ln -sf c f' 'washard-edited:sed s/other/x/ f > n; cat n > f'; do
    CASE="$base ${s%%:*}"; mut_link_setup "${s%%:*}"; other=$T/other want=precious
    case ${s%%:*} in parent) other=$T/e/f ;; copy) other=$T/c want=$'limit=4\nother=1' ;; washard-edited) other=$T/real want=$'limit=4\nx=1' ;; esac
    echo "${s#*:}; exit 1" > "$T/u.sh"
    mut_single --no-baseline -- sh u.sh
    expect_rc 2; expect_out ''; mut_alerted "$(tail -n 1 "$T/se")"
    [ "$(cat "$other")" = "$want" ] || bad "$CASE: 다른 곳의 파일을 덮어썼다: $(cat "$other")"
  done
}
t_mut_restore_followed() { # 거기 써도 다른 곳의 파일이 바뀌지 않는 대상은 되돌리고 판정을 낸다
  local s MUT_FILE base=$CASE CASE=$CASE
  for s in 'waslink::' 'washard::' 'atomic:cp real n; mv n real' 'sed:sed "s/other/x/" f > n; cat n > f' 'sedi:sed -i s/other/x/ f' 'gone:mv f was' \
    'mvln:mv f was; ln -s was f' 'snap:ln f snap' 'waslink-respelled:ln -sf ./real f' 'pargone:mv s s2; mkdir s' 'parnew:mv s s2; mkdir s; cp s2/f s/f' \
    'parln:mv s s2; ln -s s2 s'; do
    CASE="$base ${s%%:*}"; mut_link_setup "${s%%:*}"
    echo "${s#*:}; exit 1" > "$T/u.sh"
    mut_single --no-baseline -- sh u.sh
    expect_rc 0; expect_out 'KILLED rc=1'
    [ "$(cat "$MUT_FILE")" = "$MUT_ORIG" ] || bad "$CASE: 대상이 원본이 아니다: $(cat "$MUT_FILE")"
    [ "$(cat "$T/other")" = precious ] || bad "$CASE: 관계없는 파일을 덮어썼다"
    mut_no_leftover
  done
}
MUT_REUSE='ino=$(ls -i f | { read -r n _; echo "$n"; }); rm f
i=0; while :; do i=$((i + 1)); echo precious > v$i; [ "$(ls -i v$i | { read -r n _; echo "$n"; })" != "$ino" ] && [ $i -lt 100 ] || break; done'
mut_expect_precious() { local v; for v in "$1"/v*; do [ "$(cat "$v")" = precious ] || bad "$CASE: 관계없는 파일 ${v##*/} 를 덮어썼다: $(cat "$v")"; done; }
t_mut_restore_reused_inode() { # 지운 대상의 inode 를 새 파일이 받아도 그 파일에 쓰지 않는다. 대개 받는다. inode 를 곧바로 다시 쓰지 않는 파일 시스템(tmpfs)에서는 inode 만 견주어도 지지 않는다
  local s base=$CASE CASE=$CASE
  for s in 'sym:ln -s' 'hard:ln'; do
    CASE="$base ${s%%:*}"; mut_setup; printf '%s\n%s v$i f; exit 1\n' "$MUT_REUSE" "${s#*:}" > "$T/u.sh"
    mut_single --no-baseline -- sh u.sh
    expect_rc 2; expect_out ''; mut_alerted "$(tail -n 1 "$T/se")"; mut_expect_precious "$T"
  done
}
t_mut_restore_unicode() { # PERL_UNICODE 가 있고 경로에 한글이 있어도, 새 파일로 갈아 끼운 대상을 되돌리고 판정한다
  local MUT_FILE; mut_setup; mkdir "$T/한글"; mv "$T/f" "$T/한글/f"; MUT_FILE=$T/한글/f
  echo 'cp 한글/f n; mv n 한글/f; exit 1' > "$T/u.sh"
  PERL_UNICODE=S mut_single --no-baseline -- sh u.sh
  expect_rc 0; expect_out 'KILLED rc=1'; [ "$(cat "$MUT_FILE")" = "$MUT_ORIG" ] || bad "대상이 원본이 아니다: $(cat "$MUT_FILE")"
  mut_no_leftover
}
t_mut_restore_cmp() { # 되돌리는 cp 가 성공하고도 내용이 다르면 알린다
  mut_setup; mut_bad cp 2 'exit 0'; PATH="$T/bin:$PATH" mut_single --no-baseline -- sh "$T/t.sh"
  expect_rc 2; expect_out ''; mut_alerted "$(tail -n 1 "$T/se")"
}
t_mut_file_id_fails() { # 어느 파일인지 적지 못하면 변이를 쓰지 못한 것이다. perl 의 3번째, cksum 의 첫 호출이 적기다
  local s base=$CASE CASE=$CASE
  for s in 'perl 3' 'cksum 1'; do
    CASE="$base ${s% *}"; mut_setup; mut_bad "${s% *}" "${s#* }" :; PATH="$T/bin:$PATH" mut_single --no-baseline -- sh "$T/t.sh"
    expect_rc 2; expect_out ''; expect_stderr 'mutate: 변이를 쓰지 못했다'; [ "$(cat "$T/f")" = "$MUT_ORIG" ] || bad "대상이 원본이 아니다: $(cat "$T/f")"; mut_no_leftover
  done
}
t_mut_file_id_garbled() { # 적어 둔 값을 읽지 못하면 되돌리기 전의 확인이 쓰지 않는다
  mut_setup; mut_bad perl 3 'echo junk; exit 0'; PATH="$T/bin:$PATH" mut_single --no-baseline -- sh "$T/t.sh"
  expect_rc 2; expect_out ''; mut_alerted "$(tail -n 1 "$T/se")"
}
t_mut_restore_check_fails() { # 되돌리기 전의 확인(perl 의 5번째 호출)이 쓰지 말라는 답(exit 1)이 아니라 돌다가 죽어도 쓰지 않는다
  mut_setup; mut_bad perl 5 'exit 2'; PATH="$T/bin:$PATH" mut_single -- sh "$T/t.sh"
  expect_rc 2; expect_out ''; mut_alerted "$ERR"; [ "$(cat "$T/f")" = $'limit=4\nother=1' ] || bad "확인하지 못했는데 썼다: $(cat "$T/f")"
}
mut_in_time() { # <fifo> -- mut_spawn 으로 띄운 것이 10초 안에 끝나지 않으면 자손까지 끝내고 진 것으로 센다. fifo 를 열다 멈춘 자손은 양쪽을 열어 놓아준다
  local i CASE_NOTE=$CASE
  for ((i = 0; i < 200; i++)); do kill -0 "$MUTL_PID" 2>/dev/null || break; sleep 0.05; done
  [ $i -lt 200 ] || { bad "10초 안에 끝나지 않았다"; kill -KILL -- "-$MUTL_PID"; mutl_none_left; : <> "$1"; }
  mutl_wait 2>/dev/null
}
t_mut_restore_fifo() { # fifo 는 읽지도 쓰지도 않는다: 상대가 없으면 끝나지 않는다
  local s MUTL_BIN='' base=$CASE CASE=$CASE
  for s in 'sym:mkfifo p; ln -sf p f' 'hard:mkfifo p; ln -f p f' 'place:rm f; mkfifo f'; do
    CASE="$base ${s%%:*}"; mut_setup; echo "${s#*:}; exit 1" > "$T/u.sh"
    mut_spawn --no-baseline --file "$T/f" --from 'limit=3' --to 'limit=4' -- sh u.sh; mut_in_time "$T/f"
    expect_rc 2; expect_out ''; mut_alerted "$(tail -n 1 "$T/se")"
  done
}
mut_no_realpath() { mkdir "$T/lib"; echo 'package Cwd; sub realpath { undef } 1;' > "$T/lib/Cwd.pm"; } # PERL5LIB=$T/lib 이면 실제 경로를 구하지 못한다
t_mut_restore_unresolved() { # 실제 경로를 구하지 못해도 변이를 쓴 그 파일이면 되돌리고 판정한다
  local s base=$CASE CASE=$CASE
  for s in stub denied; do
    CASE="$base $s"; mut_setup; mut_no_realpath; mkdir -p "$T/a/b"; mv "$T/f" "$T/a/b/f"; echo '! grep -q limit=4 f' > "$T/u.sh"
    if [ $s = stub ]; then ( cd "$T/a/b" && PERL5LIB=$T/lib TMPDIR=$T/tmp bash "$SCRIPTS/mutate.sh" --file f --from limit=3 --to limit=4 -- sh "$T/u.sh" ) > "$T/so" 2> "$T/se"
    else ( cd "$T/a/b" && chmod 600 "$T/a" && TMPDIR=$T/tmp bash "$SCRIPTS/mutate.sh" --file f --from limit=3 --to limit=4 -- sh "$T/u.sh" ) > "$T/so" 2> "$T/se"; fi
    RC=$?; chmod 700 "$T/a"; OUT=$(cat "$T/so"); ERR=$(cat "$T/se")
    expect_rc 0; expect_out 'KILLED rc=1'; [ "$(cat "$T/a/b/f")" = "$MUT_ORIG" ] || bad "대상이 원본이 아니다: $(cat "$T/a/b/f")"; mut_no_leftover
  done
}
t_mut_int_baseline() { # 변이 없는 실행을 기다리는 동안 mutate.sh 에만 온 INT
  local MUTL_BIN=''
  mut_setup; echo 'grep limit= f >> runs; echo started >> started; i=0; while [ ! -e go ]; do i=$((i + 1)); [ $i -lt 200 ] || exit 124; sleep 0.05; done; grep -q limit=3 f' > "$T/u.sh"
  mut_spawn --file "$T/f" --from 'limit=3' --to 'limit=4' -- sh u.sh
  mutl_await "$T/started" 1; kill -INT "$MUTL_PID"; : > "$T/go"; mutl_wait
  expect_rc 130; expect_out ''; expect_stderr ''
  [ "$(cat "$T/runs")" = 'limit=3' ] || bad "변이를 건 실행이 돌았다: $(cat "$T/runs")"
  [ "$(cat "$T/f")" = "$MUT_ORIG" ] || bad "대상이 바뀌었다"
  mut_no_leftover
}
t_mut_dash_path() { # -로 시작하는 대상도 변이를 걸고 되돌리고, 그 대상의 캐시를 지운다
  mut_setup; mkdir -p "$T/-d/__pycache__"; printf 'X=1\n' > "$T/-d/m.py"
  : > "$T/-d/__pycache__/m.cpython-99.pyc"; : > "$T/-d/__pycache__/other.cpython-99.pyc"
  printf '#!/bin/sh\ngrep -q "X=1" "%s"\n' "$T/-d/m.py" > "$T/dash.sh"
  RUN_DIR=$T run mutate.sh --file -d/m.py --from 'X=1' --to 'X=2' -- sh "$T/dash.sh"
  RUN_DIR=''; expect_rc 0; expect_last "KILLED rc=1"
  [ "$(cat "$T/-d/m.py")" = 'X=1' ] || bad "되돌리지 않았다"
  [ ! -e "$T/-d/__pycache__/m.cpython-99.pyc" ] || bad "대상의 캐시가 남았다"
  [ -f "$T/-d/__pycache__/other.cpython-99.pyc" ] || bad "다른 모듈의 캐시를 지웠다"; }

# ---- mutate.sh --list
# $T/d1(과 mutl_dirs 의 사본들)이 던져 둘 사본이다. 시험 명령 t.sh 는 돈 것을 $T/ran 에 "<이름>|<파일>|<cwd 의 끝>" 으로 적는다
mutl_setup() {
  mut_setup; T=$(cd "$T" && pwd -P); mkdir "$T/d1"; : > "$T/l"; : > "$T/ran"
  printf 'limit=3\nother=1\ntwice\ntwice\n' > "$T/d1/f"
  mutl_test 'grep -q "limit=3" f'
}
mutl_test() { printf '#!/bin/sh\necho "$MUTANT_NAME|$MUTANT_FILE|${PWD##*/}" >> %s/ran\n%s\n' "$T" "$1" > "$T/d1/t.sh"; }
mutl_dirs() { local i; for ((i = 2; i <= $1; i++)); do cp -R "$T/d1" "$T/d$i"; done; }
mutl_add() { printf '@@mutant %s\n@@file %s\n@@from\n%s\n@@to\n%s\n@@end\n' "$1" "$2" "$3" "$4" >> "$T/l"; }
mutl() { TMPDIR=$T/tmp RUN_DIR=$T run mutate.sh --list "$T/l" "$@"; RUN_DIR=''; }
expect_out() { [ "$OUT" = "$1" ] || bad "stdout 이 '$1' 이어야 하는데 '$OUT' (err: $ERR)"; }
expect_stderr() { [ "$ERR" = "$1" ] || bad "stderr 가 '$1' 이어야 하는데 '$ERR'"; }
expect_ran() { [ "$(cat "$T/ran")" = "$1" ] || bad "시험이 돈 차례가 '$1' 이어야 하는데 '$(cat "$T/ran")'"; }
mutl_restored() { # 사본마다 대상이 원래대로이고 임시 파일이 없다
  local d; for d in "$T"/d[0-9]*; do [ "$(cat "$d/f")" = $'limit=3\nother=1\ntwice\ntwice' ] || bad "${d##*/}/f 가 원래대로가 아니다: $(cat "$d/f")"; done
  mut_no_leftover; [ -z "$(find "$T" -name '.work.*')" ] || bad "작업 디렉터리가 남았다: $(find "$T" -name '.work.*')"
}
t_mutl_verdicts() { # 이름마다 한 줄, 합계, exit code: ERROR 가 있으면 2, SURVIVED 만 있으면 1, 모두 KILLED 면 0
  mutl_setup
  mutl_add dies f limit=3 limit=4; mutl_add 'two times' f twice once; mutl_add lives f other=1 other=2; mutl_add never f zz y; mutl_add 'no file' g a b
  printf 'abababa\n' > "$T/d1/o"; mutl_add overlap o aba x
  mutl --dir "$T/d1" -- sh t.sh
  expect_rc 2; expect_stderr ''
  expect_out $'dies\tKILLED rc=1\ntwo times\tERROR from 2번\nlives\tSURVIVED\nnever\tERROR from 0번\nno file\tERROR 대상 파일이 없다\noverlap\tERROR from 3번\nkilled=1 survived=1 error=4'
  expect_ran $'||d1\ndies|f|d1\nlives|f|d1\n||d1'; mutl_restored
  : > "$T/l"; mutl_add dies f limit=3 limit=4; mutl_add lives f other=1 other=2; mutl --dir "$T/d1" -- sh t.sh
  expect_rc 1; expect_out $'dies\tKILLED rc=1\nlives\tSURVIVED\nkilled=1 survived=1 error=0'
  : > "$T/l"; mutl_add dies f limit=3 limit=4; mutl --dir "$T/d1" -- sh t.sh
  expect_rc 0; expect_out $'dies\tKILLED rc=1\nkilled=1 survived=0 error=0'; mutl_restored
}
t_mutl_logs() { # 시험 출력은 --logs(기본 <목록>.logs)의 <이름>.log 에만 있다
  mutl_setup; mutl_test 'echo "out $MUTANT_NAME"; echo err >&2; grep "limit=3" f'
  mutl_add 'a b' f limit=3 limit=4
  mutl --dir "$T/d1" -- sh t.sh
  expect_rc 0; expect_stderr ''; [ "$(cat "$T/l.logs/a b.log")" = $'out a b\nerr' ] || bad "로그: $(cat "$T/l.logs/a b.log")"
  mutl --dir d1 --logs else/where -- sh t.sh
  expect_rc 0; [ "$(cat "$T/else/where/a b.log")" = $'out a b\nerr' ] || bad "--logs 의 로그: $(ls -R "$T/else")"
}
t_mutl_literal() { # 목록의 글은 이스케이프 없이 그대로다: 변이된 파일이 바이트까지 기대와 같다
  mutl_setup
  cat > "$T/d1/g" <<'X'
a $HOME ${x} \n \\ "q" 'q' `id` $(id)	탭 한글 .* [z] @@to @@end.
b
c
X
  cp "$T/d1/g" "$T/g.orig"; mutl_test 'cp g "../seen.$MUTANT_NAME"'
  cat > "$T/l" <<'X'

@@mutant line
@@file g
@@from
a $HOME ${x} \n \\ "q" 'q' `id` $(id)	탭 한글 .* [z] @@to @@end.
b
@@to
\1 $& ${y} \t "" '' `x` $(y)	가
 @@end

$1 @@from
@@end

@@mutant delete
@@file g
@@from
 \n \\ "q"
@@to
@@end
@@mutant newline
@@file g
@@from

b

@@to
B
@@end
X
  mutl --dir "$T/d1" -- sh t.sh
  expect_rc 1; expect_out $'line\tSURVIVED\ndelete\tSURVIVED\nnewline\tSURVIVED\nkilled=0 survived=3 error=0'
  [ "$(cat "$T/seen.line"; echo x)" = $'\\1 $& ${y} \\t "" \'\' `x` $(y)\t가\n @@end\n\n$1 @@from\nc\nx' ] || bad "여러 줄 변이: $(cat "$T/seen.line")"
  [ "$(cat "$T/seen.delete"; echo x)" = $'a $HOME ${x} \'q\' `id` $(id)\t탭 한글 .* [z] @@to @@end.\nb\nc\nx' ] || bad "지우는 변이: $(cat "$T/seen.delete")"
  [ "$(cat "$T/seen.newline"; echo x)" = $'a $HOME ${x} \\n \\\\ "q" \'q\' `id` $(id)\t탭 한글 .* [z] @@to @@end.Bc\nx' ] || bad "개행이 든 변이: $(cat "$T/seen.newline")"
  cmp -s "$T/d1/g" "$T/g.orig" || bad "되돌리지 않았다"
}
mutl_refuses() { # <이유> <인자...> -- 아무것도 돌리지 않고 이유 한 줄과 exit 2
  local why=$1; shift; : > "$T/ran"
  TMPDIR=$T/tmp RUN_DIR=$T run mutate.sh "$@"; RUN_DIR=''
  expect_rc 2; expect_out ''; expect_stderr "mutate: $why"; expect_ran ''; mutl_restored
}
mutl_refuses_list() { # <이유> <목록> -- 뒤에 성한 블록이 있어도 그것까지 돌리지 않는다
  printf '%s\n' "$2" > "$T/l"; mutl_refuses "$1" --list "$T/l" --dir "$T/d1" -- sh t.sh
}
t_mutl_bad_list() {
  mutl_setup; local ok=$'@@mutant ok\n@@file f\n@@from\nlimit=3\n@@to\nlimit=4\n@@end' body=$'@@file f\n@@from\na\n@@to\nb\n@@end'
  mutl_refuses "--list 가 없다: '$T/none'" --list "$T/none" --dir "$T/d1" -- sh t.sh
  mutl_refuses "--list 가 없다: ''" --list '' --dir "$T/d1" -- sh t.sh
  mutl_refuses_list "목록이 비었다: '$T/l'" ''
  mutl_refuses_list "목록 8행: '@@mutant' 자리다: 'mutant x'" "$ok"$'\nmutant x'
  mutl_refuses_list "목록 9행: '@@file' 자리다: '@@from'" "$ok"$'\n@@mutant x\n@@from\na\n@@to\nb\n@@end'
  mutl_refuses_list "목록 10행: '@@from' 자리다: 'a'" "$ok"$'\n@@mutant x\n@@file f\na\n@@to\nb\n@@end'
  mutl_refuses_list "목록 12행: '@@to' 자리다: '@@end'" "$ok"$'\n@@mutant x\n@@file f\n@@from\na\n@@end'
  mutl_refuses_list "목록 7행: '@@end' 자리다: '@@mutant ok'" $'@@mutant x\n@@file f\n@@from\na\n@@to\nb\n'"$ok"
  mutl_refuses_list "목록 13행: '@@end' 없이 끝났다" "$ok"$'\n@@mutant x\n@@file f\n@@from\na\n@@to\nb'
  mutl_refuses_list "목록 8행: 같은 이름이 두 번 나온다: 'ok'" "$ok"$'\n'"$ok"
  mutl_refuses_list "목록 8행: 이름이 비었다" "$ok"$'\n@@mutant\n'"$body"
  mutl_refuses_list "목록 8행: 이름이 비었다" "$ok"$'\n@@mutant  \n'"$body"
  mutl_refuses_list "목록 8행: 이름에 '/' 나 탭을 쓸 수 없다: 'a/b'" "$ok"$'\n@@mutant a/b\n'"$body"
  mutl_refuses_list "목록 8행: 이름에 '/' 나 탭을 쓸 수 없다: 'a"$'\t'"b'" "$ok"$'\n@@mutant a\tb\n'"$body"
  mutl_refuses_list "목록 11행: from 이 비었다" "$ok"$'\n@@mutant x\n@@file f\n@@from\n@@to\nb\n@@end'
  mutl_refuses_list "목록 14행: from 과 to 가 같다" "$ok"$'\n@@mutant x\n@@file f\n@@from\na\n@@to\na\n@@end'
  mutl_refuses_list "목록 9행: 파일이 비었다" "$ok"$'\n@@mutant x\n@@file\n@@from\na\n@@to\nb\n@@end'
  mutl_refuses_list "목록 9행: 절대 경로나 '..' 는 쓸 수 없다: '$T/d1/f'" "$ok"$'\n@@mutant x\n@@file '"$T/d1/f"$'\n@@from\na\n@@to\nb\n@@end'
  mutl_refuses_list "목록 9행: 절대 경로나 '..' 는 쓸 수 없다: 'x/../../d1/f'" "$ok"$'\n@@mutant x\n@@file x/../../d1/f\n@@from\na\n@@to\nb\n@@end'
}
t_mutl_symlink() { # 대상이나 그 앞의 디렉터리가 symlink 면 사본 밖을 고칠 수 있다. 한 사본에서만 그래도 멈춘다
  mutl_setup; mkdir "$T/out"; echo a > "$T/out/g"; mutl_dirs 2; ln -s ../out/g "$T/d2/g"; ln -s ../out "$T/d2/sub"
  mutl_add ok f limit=3 limit=4; cp "$T/l" "$T/ok"
  mutl_add x g a b; mutl_refuses "대상이 symlink 를 지난다: '$T/d2/g'" --list "$T/l" --dir "$T/d1" --dir "$T/d2" -- sh t.sh
  cp "$T/ok" "$T/l"; mutl_add x sub/g a b; mutl_refuses "대상이 symlink 를 지난다: '$T/d2/sub/g'" --list "$T/l" --dir "$T/d1" --dir "$T/d2" -- sh t.sh
  [ "$(cat "$T/out/g")" = a ] || bad "사본 밖을 고쳤다"
}
t_mutl_bad_args() {
  mutl_setup; mutl_dirs 10; mutl_add ok f limit=3 limit=4; ln -s d1 "$T/link"; mkdir "$T/d1/in" "$T/file.d"
  local l=(--list "$T/l") opt
  mutl_refuses "--dir 를 줘라" "${l[@]}" -- sh t.sh
  mutl_refuses "-- 뒤에 시험 명령을 줘라" "${l[@]}" --dir "$T/d1"
  mutl_refuses "--dir 가 없다: '$T/none'" "${l[@]}" --dir "$T/d1" --dir "$T/none" -- sh t.sh
  mutl_refuses "--dir 가 없다: ''" "${l[@]}" --dir '' -- sh t.sh
  mutl_refuses "같은 --dir 가 두 번 나온다: '$T/link'" "${l[@]}" --dir "$T/d1" --dir "$T/link" -- sh t.sh
  mutl_refuses "--dir 가 다른 --dir 안에 있다: '$T/d1/in'" "${l[@]}" --dir "$T/d1/in" --dir "$T/d1" -- sh t.sh
  mutl_refuses "--dir 가 다른 --dir 안에 있다: '$T/d1/in'" "${l[@]}" --dir "$T/d1" --dir "$T/d1/in" -- sh t.sh
  mutl_refuses "시험 명령에 --dir 의 경로가 있다(명령은 사본마다 그 안에서 돈다): '$T/d1/t.sh'" "${l[@]}" --dir "$T/d1" --dir "$T/d2" -- sh "$T/d1/t.sh"
  mutl_refuses "시험 명령에 --dir 의 경로가 있다(명령은 사본마다 그 안에서 돈다): 'cd $T/link; sh t.sh'" "${l[@]}" --dir "$T/link" -- sh -c "cd $T/link; sh t.sh"
  mutl_refuses "시험 명령에 --dir 의 경로가 있다(명령은 사본마다 그 안에서 돈다): '--root=$T/d1'" "${l[@]}" --dir "$T/link" -- sh t.sh "--root=$T/d1"
  for opt in '--file f' '--from a' '--to a' "--from-file $T/l" "--to-file $T/l" --no-baseline; do
    # shellcheck disable=SC2086  # 옵션과 값을 나눈다
    mutl_refuses "${opt%% *} 는 --list 와 함께 쓸 수 없다" "${l[@]}" --dir "$T/d1" $opt -- sh t.sh
  done
  for opt in "--dir $T/d1" "--logs $T/x" '--fail x'; do
    # shellcheck disable=SC2086  # 옵션과 값을 나눈다
    mutl_refuses "${opt%% *} 는 --list 와 함께 쓴다" --file "$T/d1/f" --from limit=3 --to limit=4 $opt -- sh "$T/d1/t.sh"
  done
  mutl_refuses "--fail 이 빈 값이다" "${l[@]}" --dir "$T/d1" --fail '' -- sh t.sh
  mutl_refuses "--fail 이 올바른 ERE 가 아니다: '('" "${l[@]}" --dir "$T/d1" --fail '(' -- sh t.sh
  mutl_refuses "--logs 가 빈 값이다" "${l[@]}" --dir "$T/d1" --logs '' -- sh t.sh
  mutl --dir "$T/d1" -- sh t.sh "$T/d10" "$T/d1-x" "$T/d1.x"
  expect_rc 0; expect_out $'ok\tKILLED rc=1\nkilled=1 survived=0 error=0'
}
t_mutl_log_unwritable() { # 로그를 쓸 수 없는 이름은 변이를 걸기 전에 걸린다
  mutl_setup; mutl_add ok f limit=3 limit=4; mutl_add x f other=1 other=2; mkdir -p "$T/logs/x.log"
  mutl --dir "$T/d1" --logs "$T/logs" -- sh t.sh
  expect_rc 2; expect_out ''; expect_err "mutate: 로그를 쓸 수 없다: '$T/logs/x.log'"; expect_ran ''; mutl_restored
}
t_mutl_baseline_red() { # 한 사본이라도 변이 없는 실행이 빨강이면 어느 사본에도 변이를 걸지 않는다
  mutl_setup; mutl_dirs 2; echo 'exit 7' > "$T/d2/t.sh"; mutl_add a f limit=3 limit=4; mutl_add b f limit=3 limit=5
  mutl --dir "$T/d1" --dir "$T/d2" -- sh t.sh
  expect_rc 2; expect_out ''; expect_stderr "mutate: 변이 없는 실행이 빨갛다(exit 7) -- 변이가 아무것도 증명하지 못한다: '$T/d2' (로그 '$T/l.logs/2.before')"
  expect_ran '||d1'; mutl_restored
}
t_mutl_after_red() { # 끝의 변이 없는 실행이 빨강이면 그 사본의 판정만 모두 ERROR 다
  mutl_setup; mutl_dirs 2; printf '#!/bin/sh\n[ ! -e left ] || exit 3\n[ "$MUTANT_NAME" != a ] || : > left\ngrep -q limit=3 f\n' > "$T/d1/t.sh"
  mutl_add a f limit=3 limit=4; mutl_add b f limit=3 limit=4; mutl_add c f other=1 other=2; mutl_add d f other=1 other=2; mutl_add e f twice x
  mutl --dir "$T/d1" --dir "$T/d2" -- sh t.sh
  expect_rc 2; expect_stderr ''; mutl_restored
  expect_out $'a\tERROR 끝의 변이 없는 실행이 빨갛다(exit 3)\nb\tKILLED rc=1\nc\tERROR 끝의 변이 없는 실행이 빨갛다(exit 3)\nd\tSURVIVED\ne\tERROR 끝의 변이 없는 실행이 빨갛다(exit 3)\nkilled=1 survived=1 error=3'
}
t_mutl_undecided() { # 124~127 과 128 이상은 시험이 진 것이 아니다. 123 은 졌다
  local rc; mutl_setup; mutl_test '[ -z "$MUTANT_NAME" ] || exit "$MUTANT_NAME"'
  for rc in 123 124 125 126 127 128 255; do mutl_add $rc f limit=3 limit=4; done
  mutl --dir "$T/d1" -- sh t.sh; expect_rc 2; expect_stderr ''; mutl_restored
  expect_out $'123\tKILLED rc=123\n124\tERROR rc=124\n125\tERROR rc=125\n126\tERROR rc=126\n127\tERROR rc=127\n128\tERROR rc=128\n255\tERROR rc=255\nkilled=1 survived=0 error=6'
  : > "$T/l"; mutl_add shot f limit=3 limit=4; mutl_test '[ -z "$MUTANT_NAME" ] || kill -9 $$'
  mutl --dir "$T/d1" -- sh t.sh; expect_rc 2; expect_stderr ''; expect_out $'shot\tERROR rc=137\nkilled=0 survived=0 error=1'
  mutl --dir "$T/d1" -- sh -c 'exit 127'; expect_rc 2; expect_out ''; expect_err 'mutate: 변이 없는 실행이 빨갛다(exit 127)'
}
t_mut_undecided() { # 하나짜리 꼴: 판정 줄 없이 이유를 stderr 에 내고 exit 2, 되돌린다
  local rc
  for rc in 124 125 127 137; do
    mut_setup; printf 'grep -q limit=3 "%s" || exit %s\n' "$T/f" $rc > "$T/u.sh"
    TMPDIR=$T/tmp RUN_DIR=$T run mutate.sh --file "$T/f" --from limit=3 --to limit=4 -- sh "$T/u.sh"; RUN_DIR=''
    expect_rc 2; expect_out ''; expect_stderr "mutate: 시험이 진 것이 아니라 판정하지 못했다(exit $rc)"
    [ "$(cat "$T/f")" = $'limit=3\nother=1' ] || bad "되돌리지 않았다"; mut_no_leftover
  done
  mut_setup; printf 'grep -q limit=3 "%s" || exit 123\n' "$T/f" > "$T/u.sh"
  RUN_DIR=$T run mutate.sh --file "$T/f" --from limit=3 --to limit=4 -- sh "$T/u.sh"; RUN_DIR=''; expect_rc 0; expect_out 'KILLED rc=123'
}
t_mutl_fail_lines() { # --fail: 맞는 줄의 앞 3개가 판정 줄에 붙고, 맞는 줄이 없으면 하네스가 죽은 것이다
  mutl_setup; mutl_test 'case $MUTANT_NAME in many) printf "ok\nFAIL a\tb\nFAIL c\n" ; printf "FAIL d\nFAIL e\n" >&2; exit 1 ;; one) echo "FAIL 하나"; exit 2 ;; none) echo crash; exit 1 ;; green) echo "FAIL x" ;; cut) echo "FAIL x"; exit 124 ;; esac'
  local n; for n in many one none green cut; do mutl_add $n f limit=3 limit=4; done
  mutl --dir "$T/d1" --fail '^FAIL' -- sh t.sh; expect_rc 2; expect_stderr ''; mutl_restored
  expect_out $'many\tKILLED rc=1\tFAIL a b | FAIL c | FAIL d\none\tKILLED rc=2\tFAIL 하나\nnone\tERROR rc=1 인데 --fail 에 맞는 줄이 없다\ngreen\tSURVIVED\ncut\tERROR rc=124\nkilled=2 survived=1 error=2'
}
t_mutl_parallel() { # 사본끼리는 동시에 돌고(서로를 10초까지 기다린다), 변이는 목록 순서대로 돌아가며 나눈다. 시험은 SIGINT 를 무시하지 않는다
  mutl_setup
  mutl_test ': > "../here.${PWD##*/}.$MUTANT_NAME"; perl -e "exit(\$SIG{INT} eq q(IGNORE))" || exit 125
case $MUTANT_NAME in a) o=d2.b ;; b) o=d1.a ;; "") if [ "${PWD##*/}" = d1 ]; then o=d2.; else o=d1.; fi ;; *) exit 1 ;; esac
i=0; while [ ! -e "../here.$o" ]; do i=$((i + 1)); [ $i -lt 200 ] || exit 124; sleep 0.05; done; [ -z "$MUTANT_NAME" ]'
  mutl_dirs 2; local n; for n in a b c d e; do mutl_add $n f limit=3 limit=4; done
  mutl_start --dir "$T/d1" --dir "$T/d2"; mutl_wait
  expect_rc 0; expect_stderr ''; mutl_restored
  expect_out $'a\tKILLED rc=1\nb\tKILLED rc=1\nc\tKILLED rc=1\nd\tKILLED rc=1\ne\tKILLED rc=1\nkilled=5 survived=0 error=0'
  [ "$(sort "$T/ran")" = "$(printf '%s\n' 'a|f|d1' 'c|f|d1' 'e|f|d1' 'b|f|d2' 'd|f|d2' '||d1' '||d1' '||d2' '||d2' | sort)" ] || bad "나눈 몫: $(cat "$T/ran")"
}
# 뒤에서 제 프로세스 그룹의 우두머리로, 신호를 무시하지 않은 채 띄운다. MUTL_SCRIPT 는 돌릴 mutate.sh, MUTL_BIN 은 PATH 앞에 둘 디렉터리다
mutl_start() { mut_spawn --list "$T/l" "$@" -- sh t.sh; } # <인자...>
mut_spawn() { # <mutate.sh 인자...> -- cwd 는 $T 다
  local path=$PATH; [ -z "${MUTL_BIN:-}" ] || path=$MUTL_BIN:$PATH
  TMPDIR=$T/tmp PATH=$path perl -e 'setpgrp(0, 0); $SIG{$_} = "DEFAULT" for qw(HUP INT TERM QUIT); open my $f, ">", shift; print $f $$; close $f; chdir shift; exec @ARGV' "$T/pid" "$T" \
    bash "${MUTL_SCRIPT:-$SCRIPTS/mutate.sh}" "$@" >"$T/so" 2>"$T/se" & MUTL_PID=$!
}
mutl_wait() { wait "$MUTL_PID"; RC=$?; OUT=$(cat "$T/so"); ERR=$(cat "$T/se"); }
mutl_await() { local i; for ((i = 0; i < 400; i++)); do [ "$(cat "$1" 2>/dev/null | wc -l)" -ge "$2" ] && return; sleep 0.05; done; bad "$1 이 $2 줄이 되지 않았다: $(cat "$T/se")"; } # <파일> <줄 수>
mutl_none_left() { # 남은 것은 $T 로 가려 끝내고 진 것으로 센다
  local left
  for left in $(ps -A -o pid=,args= | T=$T awk 'index($0, ENVIRON["T"] "/") { print $1 }') $(cat "$T/pids" 2>/dev/null); do
    ! kill -KILL "$left" 2>/dev/null || bad "$CASE_NOTE: 자손 $left 이 남았다"
  done
}
mutl_ended() { mutl_wait; expect_rc "$1"; expect_out ''; mutl_none_left; mutl_restored; } # <exit code> -- 판정도 합계도 없고, 자손도 임시 파일도 없고, 파일은 원래대로다
mutl_aborted() { mutl_ended "$1"; expect_stderr ''; } # <exit code>
mutl_sig_setup() { # <변이가 걸렸을 때 도는 글> -- 사본 둘에 변이가 하나씩 걸린다
  mutl_setup; mutl_test "[ -n \"\$MUTANT_NAME\" ] || exit 0; $1"; mutl_dirs 2; mutl_add a f limit=3 limit=4; mutl_add b f other=1 other=2; mutl_add c f limit=3 limit=5
}
mutl_signal() { # <신호> <parent|group> <exit code> [again] -- 두 시험이 $T/pids 에 적으면 신호를 보낸다
  local t i; CASE_NOTE="$1 $2"
  mutl_start --dir "$T/d1" --dir "$T/d2"; mutl_await "$T/pids" 2
  t=$MUTL_PID; [ "$2" = parent ] || t=-$t
  kill -"$1" -- "$t"
  [ -z "${4:-}" ] || for i in 1 2 3 4 5 6 7 8; do sleep 0.05; kill -"$1" -- "$t" 2>/dev/null; done
  mutl_aborted "$3"
}
MUTL_SLEEP='echo $$ >> ../pids; timeout 30 sleep 30'
t_mutl_signals() {
  mutl_sig_setup "$MUTL_SLEEP"; mutl_signal HUP parent 129; mutl_sig_setup "$MUTL_SLEEP"; mutl_signal HUP group 129
  mutl_sig_setup "$MUTL_SLEEP"; mutl_signal INT parent 130; mutl_sig_setup "$MUTL_SLEEP"; mutl_signal INT group 130 again
  mutl_sig_setup "$MUTL_SLEEP"; mutl_signal TERM parent 143 again; mutl_sig_setup "$MUTL_SLEEP"; mutl_signal TERM group 143
}
t_mutl_signal_baseline() { # 변이 없는 실행을 도는 동안의 신호
  mutl_sig_setup :; mutl_test "$MUTL_SLEEP"; mutl_dirs 2; cp "$T/d1/t.sh" "$T/d2/t.sh"; mutl_signal TERM parent 143
}
t_mutl_signal_early() { # 첫 사본의 일꾼을 띄운 직후, 그 pid 를 적기 전의 신호. 변이 없는 실행과 변이의 일꾼 둘 다
  local phase s=$SECONDS; CASE_NOTE=early
  for phase in 1 2; do
    mutl_sig_setup "$MUTL_SLEEP"; [ $phase = 2 ] || { mutl_test "$MUTL_SLEEP"; cp "$T/d1/t.sh" "$T/d2/t.sh"; }
    sed 's/^    workers\[k\]=\$!$/    [ $k != 0 ] || [ $((nth_start = ${nth_start:-0} + 1)) != '$phase' ] || { sleep 0.5; kill -TERM $$; }\n&/' "$SCRIPTS/mutate.sh" > "$T/early.sh"
    ! cmp -s "$SCRIPTS/mutate.sh" "$T/early.sh" || bad "신호를 끼울 자리를 찾지 못했다"
    MUTL_SCRIPT=$T/early.sh; mutl_start --dir "$T/d1" --dir "$T/d2"; MUTL_SCRIPT=''; mutl_aborted 143
    [ "$(cat "$T/pids" | wc -l)" = 1 ] || bad "$phase: 시험이 하나만 떠 있어야 한다: $(cat "$T/pids" | wc -l)"
  done
  [ $((SECONDS - s)) -lt 20 ] || bad "시험이 끝까지 돌 때까지 기다렸다: $((SECONDS - s))초"
}
t_mutl_signal_late_child() { # 신호 뒤에 뜬 자손(시험의 정리)에는 TERM 을 보내지 않는다
  mutl_sig_setup "trap 'sh -c \"sleep 0.7 && echo >> ../done\"; exit 1' TERM; echo \$\$ >> ../pids; sleep 30 & wait"
  mutl_signal TERM parent 143
  [ "$(cat "$T/done" 2>/dev/null | wc -l)" = 2 ] || bad "시험이 정리를 마치지 못했다"
}
t_mutl_signal_orphan() { # 부모가 먼저 죽은 자손도 끝낸다
  mutl_sig_setup "( sh -c 'echo \$\$ >> ../pids; exec sleep 30' & ); sleep 30"; mutl_signal TERM parent 143
}
# 받는 쪽에 원본의 앞 3바이트만 쓰고 <초> 를 잔 뒤 진짜 cp 를 하는 cp. $T/cp_n 에 부른 횟수를 적고, $T/cp_kill 의 번째면 mutate.sh 에 TERM 을 보낸다
mutl_slow_cp() { # <초>
  mkdir -p "$T/bin"; MUTL_BIN=$T/bin
  printf '#!/bin/sh\nfor to; do from=$last; last=$to; done\necho x >> %s/cp_n\nhead -c 3 "$from" > "$to"\n[ "$(cat %s/cp_kill 2>/dev/null)" != "$(($(wc -l < %s/cp_n)))" ] || kill -TERM "$(cat %s/pid)"\nsleep %s\nexec %s "$@"\n' "$T" "$T" "$T" "$T" "$1" "$(command -v cp)" > "$T/bin/cp"
  chmod +x "$T/bin/cp"
}
t_mutl_signal_slow_restore() { # 되돌리는 cp 가 느려도 끝까지 기다린다. 버티는 시험을 KILL 한 뒤에 시작한 되돌리기도 그렇다
  mutl_sig_setup "$MUTL_SLEEP"; mutl_slow_cp 1.5; mutl_signal TERM parent 143; mutl_sig_setup "$MUTL_SLEEP"; mutl_slow_cp 1.5; mutl_signal INT group 130 again
  mutl_sig_setup "trap '' TERM; echo \$\$ >> ../pids; sleep 30; :"; mutl_slow_cp 3; mutl_signal TERM parent 143; MUTL_BIN=''
}
t_mutl_signal_in_cp() { # 원본을 떠 두는 cp(1번째)와 되돌리는 cp(2번째)가 TERM 을 받아도 파일은 원래대로다
  local nth; CASE_NOTE='cp 중의 TERM'
  for nth in 1 2; do
    mutl_setup; mutl_add a f limit=3 limit=4; mutl_add b f limit=3 limit=5; mutl_slow_cp 0.5; echo $nth > "$T/cp_kill"
    mutl_start --dir "$T/d1"; mutl_aborted 143
  done
  MUTL_BIN=''
}
t_mutl_signal_stubborn() { # TERM 을 무시하는 시험은 KILL 로 끝내고 파일을 되돌린다. 30초를 다 기다리지 않는다
  local s=$SECONDS; mutl_sig_setup "trap '' TERM; echo \$\$ >> ../pids; sleep 30; :"; mutl_signal TERM parent 143
  [ $((SECONDS - s)) -lt 25 ] || bad "KILL 하지 않고 기다렸다: $((SECONDS - s))초"
}
mutl_unrestored() { # stderr 의 마지막 줄이 변이된 채 남은 파일과 원본의 자리를 알린다
  local backup; backup=$(ls -d "$T"/l.logs/.work.*/0.backup)
  [ "$(tail -n 1 "$T/se")" = "mutate: 변이된 채 남았을 수 있다: '$T/d1/f' (원본 '$backup')" ] || bad "변이된 채 남은 파일을 알리지 않았다: $ERR"
  [ "$(cat "$backup")" = $'limit=3\nother=1\ntwice\ntwice' ] || bad "떠 둔 원본이 다르다: $(cat "$backup")"
}
t_mutl_restore_hangs() { # 끝나지 않는 되돌리기도 KILL 하고, 변이된 채일 수 있는 파일을 알린다
  mutl_setup; mutl_test '[ -n "$MUTANT_NAME" ] || exit 0; printf "#!/bin/sh\nexec sleep 60\n" > ../bin/cp; echo $$ >> ../pids; exec sleep 30'; mutl_add a f limit=3 limit=4
  local s=$SECONDS; mutl_slow_cp 0; mutl_start --dir "$T/d1"; MUTL_BIN=''; mutl_await "$T/pids" 1; kill -TERM "$MUTL_PID"; mutl_wait
  expect_rc 143; expect_out ''; mutl_unrestored; CASE_NOTE=hang; mutl_none_left; [ $((SECONDS - s)) -lt 40 ] || bad "$((SECONDS - s))초를 기다렸다"
}
t_mutl_restore_fails() { # 되돌리지 못한 사본에는 다음 변이를 걸지 않고, 그 사본의 판정은 모두 ERROR 다
  mutl_setup; mutl_test '[ "$MUTANT_NAME" != c ] || printf "#!/bin/sh\nexit 1\n" > ../bin/cp; grep -q limit=3 f'
  local n; for n in a b c; do mutl_add $n f limit=3 limit=4; done; mutl_add e f limit=3 limit=4
  mutl_slow_cp 0; mutl_start --dir "$T/d1"; mutl_wait; MUTL_BIN=''
  expect_rc 2; mutl_unrestored; expect_ran $'||d1\na|f|d1\nb|f|d1\nc|f|d1'
  expect_out $'a\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nb\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nc\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\ne\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nkilled=0 survived=0 error=4'
}
t_mutl_worker_killed() { # 시험이 제 그룹을 KILL 해 일꾼이 죽으면 그 사본의 판정은 모두 ERROR 다. TERM 이면 일꾼은 산다
  mutl_setup; mutl_test 'case $MUTANT_NAME in a) kill -9 0 ;; c) trap "" TERM; kill 0; exit 1 ;; "") ;; *) exit 1 ;; esac'; mutl_dirs 2
  local n; for n in c b a d; do mutl_add $n f limit=3 limit=4; done
  mutl --dir "$T/d1" --dir "$T/d2" -- sh t.sh; expect_rc 2; mutl_unrestored
  expect_out $'c\tERROR 이 사본을 끝까지 돌리지 못했다(exit 137)\nb\tKILLED rc=1\na\tERROR 이 사본을 끝까지 돌리지 못했다(exit 137)\nd\tKILLED rc=1\nkilled=2 survived=0 error=2'
  mutl_setup; mutl_test '[ -z "$MUTANT_NAME" ] || { trap "" TERM; kill 0; exit 1; }'; mutl_add a f limit=3 limit=4
  mutl --dir "$T/d1" -- sh t.sh; expect_rc 0; expect_stderr ''; expect_out $'a\tKILLED rc=1\nkilled=1 survived=0 error=0'; mutl_restored
}
t_mutl_signal_leftover() { # 변이 없는 실행이 뒤에 남긴 프로세스도 중단하면 끝낸다. 그 일꾼은 이미 끝났다
  mutl_sig_setup :; mutl_test 'if [ -n "$MUTANT_NAME" ]; then echo $$ >> ../pids; exec sleep 30; fi; sleep 30 & echo $! >> ../left'; mutl_dirs 2; cp "$T/d1/t.sh" "$T/d2/t.sh"
  mutl_signal TERM parent 143; local p
  for p in $(cat "$T/left"); do ! kill -KILL "$p" 2>/dev/null || bad "변이 없는 실행이 남긴 $p 이 돈다"; done
}
t_mutl_target_state() { # 쓸 수 없는 대상은 그 변이만 ERROR 다. 시험이 대상을 지워도 되돌리고, 디렉터리로 바꾸면 되돌리지 못한 것이다
  mutl_setup; mutl_test 'case $MUTANT_NAME in gone) rm f; exit 1 ;; dir) rm f; mkdir f; exit 1 ;; esac; [ -z "$MUTANT_NAME" ]'
  echo k=1 > "$T/d1/ro"; chmod 444 "$T/d1/ro"
  [ -w "$T/d1/ro" ] || mutl_add locked ro k=1 k=2
  mutl_add gone f limit=3 limit=4; mutl_add last f limit=3 limit=4
  mutl --dir "$T/d1" -- sh t.sh; mutl_restored; expect_stderr ''; [ -w "$T/d1/ro" ] || expect_has $'locked\tERROR 대상 파일을 쓸 수 없다\n'
  expect_has $'gone\tKILLED rc=1\nlast\tKILLED rc=1\nkilled=2 survived=0'
  : > "$T/l"; mutl_add dir f limit=3 limit=4; mutl --dir "$T/d1" -- sh t.sh
  expect_rc 2; mutl_unrestored; expect_out $'dir\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nkilled=0 survived=0 error=1'
}
mutl_linked_setup() { # <변이가 걸렸을 때 시험이 지기 전에 하는 일>
  mutl_setup; echo precious > "$T/d1/other"; mutl_test "[ -n \"\$MUTANT_NAME\" ] || exit 0; $1; exit 1"; mutl_add a f limit=3 limit=4
}
mutl_expect_other() { [ "$(cat "$T/d1/other")" = precious ] || bad "$CASE: 관계없는 파일을 덮어썼다: $(cat "$T/d1/other")"; }
mutl_expect_kept() { # 되돌리지 않고 알린다
  expect_rc 2; expect_out $'a\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nkilled=0 survived=0 error=1'; mutl_unrestored; mutl_expect_other
}
t_mutl_restore_linked() { # 시험이 제 대상을 링크로 바꾸면 쓰지 않는다. 대상의 하드링크를 남기는 것은 그대로 판정한다
  local s base=$CASE CASE=$CASE
  for s in 'sym:ln -sf other f' 'hard:ln -f other f'; do
    CASE="$base ${s%%:*}"; mutl_linked_setup "${s#*:}"; mutl --dir "$T/d1" -- sh t.sh; mutl_expect_kept
  done
  CASE="$base snap"; mutl_linked_setup 'ln -f f snap'; mutl_add b f limit=3 limit=5; mutl --dir "$T/d1" -- sh t.sh
  expect_rc 0; expect_stderr ''; expect_out $'a\tKILLED rc=1\nb\tKILLED rc=1\nkilled=2 survived=0 error=0'; mutl_expect_other; mutl_restored
}
t_mutl_restore_reused_inode() { # 목록 모드도 지운 대상의 inode 를 받은 파일에 쓰지 않는다(tmpfs 에서는 inode 만 견주어도 지지 않는다)
  local s base=$CASE CASE=$CASE
  for s in 'sym:ln -s' 'hard:ln'; do
    CASE="$base ${s%%:*}"; mutl_linked_setup "$MUT_REUSE
${s#*:} v\$i f"; mutl --dir "$T/d1" -- sh t.sh; mutl_expect_kept; mut_expect_precious "$T/d1"
  done
}
t_mutl_restore_unicode() {
  mutl_setup; mv "$T/d1" "$T/한글"; printf '#!/bin/sh\n[ -n "$MUTANT_NAME" ] || exit 0; cp f n; mv n f; exit 1\n' > "$T/한글/t.sh"; mutl_add a f limit=3 limit=4
  PERL_UNICODE=S mutl --dir "$T/한글" -- sh t.sh
  expect_rc 0; expect_stderr ''; expect_out $'a\tKILLED rc=1\nkilled=1 survived=0 error=0'
  [ "$(cat "$T/한글/f")" = $'limit=3\nother=1\ntwice\ntwice' ] || bad "대상이 원본이 아니다: $(cat "$T/한글/f")"
  mut_no_leftover
}
t_mutl_restore_cmp() { # 되돌리는 cp 가 성공하고도 내용이 다르면 알린다
  mutl_setup; mutl_add a f limit=3 limit=4; mut_bad cp 2 'exit 0'
  PATH="$T/bin:$PATH" mutl --dir "$T/d1" -- sh t.sh
  expect_rc 2; mutl_unrestored; expect_out $'a\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nkilled=0 survived=0 error=1'
}
t_mutl_file_id_fails() { # perl 의 3번째, cksum 의 첫 호출이 적기다(perl 의 앞 둘은 목록 읽기, 변이 만들기)
  local s base=$CASE CASE=$CASE
  for s in 'perl 3' 'cksum 1'; do
    CASE="$base ${s% *}"; mutl_setup; mutl_add a f limit=3 limit=4; mut_bad "${s% *}" "${s#* }" :
    PATH="$T/bin:$PATH" mutl --dir "$T/d1" -- sh t.sh
    expect_rc 2; expect_stderr ''; expect_out $'a\tERROR 변이를 쓰지 못했다\nkilled=0 survived=0 error=1'; mutl_restored
  done
}
t_mutl_file_id_garbled() {
  mutl_setup; mutl_add a f limit=3 limit=4; mut_bad perl 3 'echo junk; exit 0'
  PATH="$T/bin:$PATH" mutl --dir "$T/d1" -- sh t.sh
  expect_rc 2; mutl_unrestored; expect_out $'a\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nkilled=0 survived=0 error=1'
}
t_mutl_restore_unresolved() {
  mutl_setup; mut_no_realpath; mutl_add a f limit=3 limit=4; mutl_add b f limit=3 limit=5
  PERL5LIB=$T/lib mutl --dir "$T/d1" -- sh t.sh
  expect_rc 0; expect_stderr ''; expect_out $'a\tKILLED rc=1\nb\tKILLED rc=1\nkilled=2 survived=0 error=0'; mutl_restored
}
t_mut_restore_unresolved_linked() { # 실제 경로를 구하지 못하면 변이를 쓴 그 파일이 아닌 것에는 쓰지 않는다
  mut_setup; mut_no_realpath; echo precious > "$T/other"; echo 'ln -sf other f; exit 1' > "$T/u.sh"
  PERL5LIB=$T/lib mut_single --no-baseline -- sh u.sh
  expect_rc 2; expect_out ''; mut_alerted "$(tail -n 1 "$T/se")"; [ "$(cat "$T/other")" = precious ] || bad "$CASE: 다른 곳의 파일을 덮어썼다: $(cat "$T/other")"
}
t_mutl_restore_check_fails() { # 확인이 두 번 다 돌다가 죽어도(exit 2) 쓰지 않는다
  local MUTL_BIN=''; mutl_linked_setup 'ln -sf other f'; mkdir "$T/bin"
  printf '#!/bin/sh\ncase "$*" in *\047($file, $was)\047*) exit 2 ;; esac\nexec %s "$@"\n' "$(command -v perl)" > "$T/bin/perl"; chmod +x "$T/bin/perl"
  PATH="$T/bin:$PATH" mutl --dir "$T/d1" -- sh t.sh
  mutl_expect_kept
}
t_mutl_restore_fifo() { local MUTL_BIN=''; mutl_linked_setup 'mkfifo p; ln -sf p f'; mutl_start --dir "$T/d1"; mut_in_time "$T/d1/p"; mutl_expect_kept; }
mutl_term_check() { # 되돌리기 전의 확인을 하는 perl 만 한 번 TERM 을 받게 한다. 받으면 $T/termed 가 생긴다
  mkdir "$T/bin"; MUTL_BIN=$T/bin
  printf '#!/bin/sh\ncase "$*" in *\047($file, $was)\047*) [ -e %s/termed ] || { : > %s/termed; kill -TERM $$; } ;; esac\nexec %s "$@"\n' "$T" "$T" "$(command -v perl)" > "$T/bin/perl"
  chmod +x "$T/bin/perl"
}
t_mutl_signal_in_check() { # 되돌리기 직전의 확인이 TERM 에 끊겨도, 링크가 된 대상에는 쓰지 않고 성한 대상은 되돌린다
  local MUTL_BIN='' CASE_NOTE='확인 중의 TERM' base=$CASE CASE=$CASE
  CASE="$base linked"; mutl_linked_setup 'ln -sf other f'; mutl_term_check; mutl_start --dir "$T/d1"; mutl_wait
  [ -e "$T/termed" ] || bad "$CASE: 확인하는 perl 에 신호가 가지 않았다"; mutl_expect_kept
  CASE="$base plain"; mutl_linked_setup :; mutl_term_check; mutl_start --dir "$T/d1"; mutl_wait
  [ -e "$T/termed" ] || bad "$CASE: 확인하는 perl 에 신호가 가지 않았다"; expect_rc 0; expect_out $'a\tKILLED rc=1\nkilled=1 survived=0 error=0'; mutl_restored
  case $ERR in *'변이된 채'*) bad "$CASE: 되돌린 대상을 알렸다: $ERR" ;; esac # bash 는 TERM 에 죽은 perl 을 stderr 에 적는다
}
t_mutl_signal_before_test() { # 신호가 온 뒤에는 시험을 새로 띄우지 않는다: 일꾼이 변이를 걸고 시험을 띄우기 직전에 신호가 온다
  CASE_NOTE='시험 직전'
  mutl_sig_setup "$MUTL_SLEEP"
  sed 's/^    run_test "\$1" "\$log"/    kill -TERM $$; while ! stopping; do :; done; s=$SECONDS; while [ $((SECONDS - s)) -lt 2 ]; do :; done\n&/' "$SCRIPTS/mutate.sh" > "$T/before.sh"
  ! cmp -s "$SCRIPTS/mutate.sh" "$T/before.sh" || bad "신호를 끼울 자리를 찾지 못했다"
  MUTL_SCRIPT=$T/before.sh; mutl_start --dir "$T/d1" --dir "$T/d2"; MUTL_SCRIPT=''; mutl_aborted 143
  expect_gone "$T/pids"
}
t_mutl_signal_rest() { # 신호가 온 뒤에는 남은 변이를 걸지 않는다: cp 가 느린데 변이가 많이 남아 있어도 곧 끝난다
  local i; CASE_NOTE='남은 변이'
  mutl_setup; mutl_test "[ -n \"\$MUTANT_NAME\" ] || exit 0; $MUTL_SLEEP"; for ((i = 0; i < 12; i++)); do mutl_add "m$i" f limit=3 limit=4; done
  mutl_slow_cp 1; mutl_start --dir "$T/d1"; MUTL_BIN=''; mutl_await "$T/pids" 1; kill -TERM "$MUTL_PID"; mutl_aborted 143
  [ "$(wc -l < "$T/cp_n")" -le 3 ] || bad "신호 뒤에 변이를 더 걸었다: cp $(wc -l < "$T/cp_n") 번"
}
# 시각으로 다시 짓는 빌드: <원본>.src 의 mtime 이 <원본>.o 보다 확실히 뒤일 때만 .o 를 다시 쓴다(make 의 규칙). 마지막 일이 .o 를 새로 찍는 것이라 되돌리기와 눈금이 자주 겹친다
MUT_BUILD='perl -MTime::HiRes=stat -e '\''for my $n (qw(a b)) { my ($s, $o) = map { (stat "$n.$_")[9] } qw(src o); next if defined $o && $s <= $o; open my $i, "<", "$n.src" or exit 125; my $x = <$i>; open my $w, ">", "$n.o"; print $w $x; close $w; $x{$n} = 1 }
my $bad = 0; for ("a.o:A=1", "b.o:B=1") { my ($f, $want) = split /:/; open my $i, "<", $f or exit 125; $bad = 1 if index(<$i>, $want) }
for (keys %x) { utime undef, undef, "$_.o" } exit $bad'\'
mut_build_setup() { printf 'A=1\n' > "$1/a.src"; printf 'B=1 # note\n' > "$1/b.src"; } # <디렉터리>
t_mutl_mtime() { # 앞 변이의 산출물이 다음 변이를 지게 하지 않는다. 눈금이 겹치도록 30번 되풀이한다
  local i want=''; mutl_setup; mut_build_setup "$T/d1"; mutl_test "$MUT_BUILD"
  for ((i = 0; i < 30; i++)); do
    mutl_add "kill$i" a.src A=1 "A=2$i"; mutl_add "equiv$i" b.src note "NOTE$i"; want="${want}kill$i"$'\tKILLED rc=1\n'"equiv$i"$'\tSURVIVED\n'
  done
  mutl --dir "$T/d1" -- sh t.sh; expect_rc 1; expect_out "${want}killed=30 survived=30 error=0"
}
# 눈금 겹침을 만든다: mutate.sh 가 띄우는 perl 과 cat 이 제 일을 시작하기 직전에 $T/stamp 를 새로 찍게 한다. $T/newest.pl 은 대상보다 앞서지 않은 파일이 하나라도 있으면 진다
mut_stamp_setup() { # <대상> <보지 않을 파일 이름...>
  local target=$1; shift; mkdir "$T/lib"; printf '#!/bin/sh\n: > "$STAMP"\nexec %s "$@"\n' "$(command -v cat)" > "$T/lib/cat"; chmod +x "$T/lib/cat"
  printf 'package Stamp; if (open my $f, ">", $ENV{STAMP}) { close $f; utime undef, undef, $ENV{STAMP} } 1;\n' > "$T/lib/Stamp.pm"
  printf '%s\n' 'use File::Find; use Time::HiRes; my ($target, %skip) = ($ARGV[0], map { $_ => 1 } @ARGV); my $t = (Time::HiRes::stat($target))[9]; my $bad = 0;' \
    'find({ no_chdir => 1, wanted => sub { my ($name) = m{([^/]*)\z}; return if !-f $_ || $skip{$name} || $_ eq $target; if ((Time::HiRes::stat($_))[9] >= $t) { print "$name\n"; $bad = 1 } } }, $ENV{T}); exit $bad;' > "$T/newest.pl"
  printf 'unset PERL5OPT; exec perl "%s" "%s"' "$T/newest.pl" "$target" > "$T/newest.sh"; [ $# = 0 ] || printf ' "%s"' "$@" >> "$T/newest.sh"; echo >> "$T/newest.sh"
}
mut_stamped() { T=$T PATH=$T/lib:$PATH STAMP=$T/stamp PERL5LIB=$T/lib PERL5OPT=-MStamp "$@"; } # <명령...>
t_mutl_mtime_newest() { # 변이를 건 대상은 그때까지 쓰인 어떤 파일보다도 확실히 뒤다
  local i; mutl_setup; mut_stamp_setup "$T/d1/f" ran so se '$MUTANT_NAME.log'
  mutl_test '[ -z "$MUTANT_NAME" ] || . ../newest.sh'
  for ((i = 0; i < 15; i++)); do mutl_add "m$i" f limit=3 "limit=4$i"; done
  mut_stamped mutl --dir "$T/d1" -- sh t.sh; [ -e "$T/stamp" ] || bad "perl 이 stamp 를 찍지 않았다"
  [ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'killed=0 survived=15 error=0' ] || bad "대상보다 앞서지 않은 파일이 있다: $(cat "$T"/l.logs/m*.log | sort | uniq -c | tr '\n' ' ')"
}
t_mut_mtime_newest() { # 하나짜리 꼴도 그렇다
  local i; mut_setup; mut_stamp_setup "$T/f" so se
  for ((i = 0; i < 15; i++)); do
    RUN_DIR=$T mut_stamped run mutate.sh --no-baseline --file "$T/f" --from limit=3 --to limit=4 -- sh "$T/newest.sh"; expect_rc 1; expect_out SURVIVED
  done
  RUN_DIR=''
}
t_mut_mtime() { # 하나짜리 꼴도 되돌린 파일이 산출물보다 뒤라 다음 변이가 앞 변이의 산출물로 지지 않는다
  local i; mut_setup; mkdir "$T/d"; mut_build_setup "$T/d"; printf '%s\n' "$MUT_BUILD" > "$T/d/t.sh"
  for ((i = 0; i < 30; i++)); do
    RUN_DIR=$T/d run mutate.sh --no-baseline --file a.src --from A=1 --to A=2 -- sh t.sh; expect_rc 0; expect_out 'KILLED rc=1'
    RUN_DIR=$T/d run mutate.sh --no-baseline --file b.src --from note --to NOTE -- sh t.sh; expect_rc 1; expect_out SURVIVED
  done
  RUN_DIR=''
}
t_mutl_pyc() { # 소스와 견주지 않는 .pyc 도 변이를 쓴 뒤(m), 되돌린 뒤(n)에 남아 판정을 바꾸지 않는다
  mut_py_setup || return 0; mutl_setup
  echo 'A=1' > "$T/d1/a.py"; echo 'B=1 # x' > "$T/d1/b.py"
  local compile='import py_compile as p; p.compile("a.py", invalidation_mode=p.PycInvalidationMode.UNCHECKED_HASH)'
  ( cd "$T/d1" && python3 -c "$compile" ) || bad ".pyc 를 만들지 못했다"
  mutl_test "[ \"\$MUTANT_NAME\" != compile ] || python3 -c '$compile' || exit 125
python3 -c 'import sys; sys.path.insert(0, \".\"); import a; sys.exit(a.A != 1)'"
  mutl_add m a.py A=1 A=2; mutl_add compile a.py A=1 A=3; mutl_add n b.py '# x' '# y'
  mutl --dir "$T/d1" -- sh t.sh; expect_rc 1; expect_stderr ''; expect_out $'m\tKILLED rc=1\ncompile\tKILLED rc=1\nn\tSURVIVED\nkilled=2 survived=1 error=0'
}
t_mutl_stdin() { # 부모의 stdin 에 글이 있어도 시험은 읽지 않는다
  mutl_setup; mutl_test 'cat >> ../in; [ -z "$MUTANT_NAME" ]'; mutl_add a f limit=3 limit=4
  mutl --dir "$T/d1" -- sh t.sh <<<'부모의 글'; expect_rc 0
  [ -z "$(cat "$T/in")" ] || bad "시험이 부모의 stdin 을 읽었다: $(cat "$T/in")"
}
t_mut_no_hires() { # Time::HiRes 가 없는 perl(Debian 의 perl-base)에서도 두 꼴이 판정하고, mtime 은 앞서 쓰인 파일보다 뒤 초다
  mut_setup; mkdir -p "$T/lib/Time"; printf 'die "no Time::HiRes\\n";\n' > "$T/lib/Time/HiRes.pm"
  PERL5LIB=$T/lib RUN_DIR=$T run mutate.sh --file "$T/f" --from limit=3 --to limit=4 -- sh -c "grep -q limit=3 '$T/f'; rc=\$?; : > '$T/stamp'; exit \$rc"; RUN_DIR=''
  expect_rc 0; expect_out 'KILLED rc=1'
  perl -e 'exit !((stat shift)[9] > (stat shift)[9])' "$T/f" "$T/stamp" || bad "되돌린 파일이 시험이 쓴 파일보다 다음 초가 아니다"
  mutl_setup; mutl_add a f limit=3 limit=4; export PERL5LIB=$T/lib; mkdir -p "$T/lib/Time"; echo 'die;' > "$T/lib/Time/HiRes.pm"
  mutl --dir "$T/d1" -- sh t.sh; unset PERL5LIB; expect_rc 0; expect_stderr ''; expect_out $'a\tKILLED rc=1\nkilled=1 survived=0 error=0'
}
t_mutl_path_guards() { # pwd -L 과 준 글자의 겹친 '/' 도 보고, 상대로 준 --dir 는 글자가 아니라 풀어서 견준다
  local why='시험 명령에 --dir 의 경로가 있다(명령은 사본마다 그 안에서 돈다)'; mutl_setup; mutl_add ok f limit=3 limit=4; mkdir "$T/x"; ln -s d1 "$T/link"
  mutl_refuses "$why: '$T/link/t.sh'" --list "$T/l" --dir "$T/x/../link" -- sh "$T/link/t.sh"
  mutl_refuses "$why: '$T/x/../d1/t.sh'" --list "$T/l" --dir "$T//x/../d1" -- sh "$T/x/../d1/t.sh"
  mutl --dir d1 -- sh t.sh other/d1; expect_rc 0
}
t_mutl_signal_in_args() { # 인자를 보는 자식(grep, ps)을 기다리는 동안 부모에만 온 INT 를 버리지 않는다
  local tool when
  for tool in grep:-E ps:-A; do
    mutl_setup; mutl_add a f limit=3 limit=4; mkdir "$T/bin"; CASE_NOTE=${tool%:*} when=${tool#*:}
    printf '#!/bin/sh\n[ "$1" != "%s" ] || [ -e "%s/sent" ] || { : > "%s/sent"; kill -INT "$(cat "%s/pid")"; }\nexec %s "$@"\n' "$when" "$T" "$T" "$T" "$(type -P "${tool%:*}")" > "$T/bin/${tool%:*}"; chmod +x "$T/bin/${tool%:*}"
    MUTL_BIN=$T/bin; mutl_start --dir "$T/d1"; MUTL_BIN=''; mutl_aborted 130; expect_ran ''
    [ -e "$T/sent" ] || bad "${tool%:*} 이 불리지 않았다"
  done
}
t_mutl_path_aliases() { # 명령에 든 T 의 경로는 // 와 /./ 를 줄여, 준 글자, pwd -L, pwd -P 와 견준다
  local why='시험 명령에 --dir 의 경로가 있다(명령은 사본마다 그 안에서 돈다)' p; mutl_setup; mutl_dirs 2; mutl_add ok f limit=3 limit=4; ln -s d1 "$T/link"; mkdir "$T/x"
  local l=(--list "$T/l")
  mutl_refuses "$why: '$T//d1/t.sh'" "${l[@]}" --dir "$T//d1" --dir "$T//d2" -- sh "$T//d1/t.sh"
  for p in "$T///d1/t.sh" "$T/././d1/t.sh" "$T/.//./d1"; do mutl_refuses "$why: '$p'" "${l[@]}" --dir "$T/d1" -- sh t.sh "$p"; done
  mutl_refuses "$why: '$T/d1/t.sh'" "${l[@]}" --dir "$T/.//d1/." -- sh "$T/d1/t.sh"
  mutl_refuses "$why: '$T/x/../d1/t.sh'" "${l[@]}" --dir "$T/x/../d1" -- sh "$T/x/../d1/t.sh"
  mutl_refuses "$why: '$T/link/t.sh'" "${l[@]}" --dir link -- sh "$T/link/t.sh"
}
t_mutl_logs_inside() { # 로그와 떠 둔 원본이 T 안이면 시험이 지울 수 있다. 기본값, 준 값, symlink 모두 걸리고 T 에 아무것도 만들지 않는다
  local why="--logs 가 --dir 안이다(사본 밖의 자리를 --logs 로 줘라)" before; mutl_setup; mutl_dirs 2; mutl_add ok f limit=3 limit=4; ln -s d2 "$T/link"; cp "$T/l" "$T/d1/muts"; before=$(find "$T/d1" "$T/d2")
  mutl_refuses "$why: '$T/d1/muts.logs'" --list "$T/d1/muts" --dir "$T/d1" -- sh t.sh
  mutl_refuses "$why: 'd2'" --list "$T/l" --dir "$T/d1" --dir "$T/d2" --logs d2 -- sh t.sh
  mutl_refuses "$why: '$T/link/a/b'" --list "$T/l" --dir "$T/d1" --dir "$T/d2" --logs "$T/link/a/b" -- sh t.sh
  mutl_refuses "--logs 가 없는 디렉터리를 '..' 로 지난다: 'new/../d1/logs'" --list "$T/l" --dir "$T/d1" --logs new/../d1/logs -- sh t.sh
  [ ! -e "$T/new" ] || bad "거절하기 전에 디렉터리를 만들었다"
  [ "$(find "$T/d1" "$T/d2")" = "$before" ] || bad "사본에 무언가를 만들었다: $(find "$T/d1" "$T/d2")"
  mutl --dir "$T/d1" --logs "$T/d1-logs" -- sh t.sh; expect_rc 0
}
t_mutl_work_gone() { # 시험이 작업 디렉터리나 판정 파일을 지워도 빈 판정을 내지 않고, 그 사본을 알린다
  mutl_setup; mutl_test '[ "$MUTANT_NAME" != b ] || rm -rf ../l.logs/.work.*; [ -z "$MUTANT_NAME" ]'; mutl_add a f limit=3 limit=4; mutl_add b f limit=3 limit=4; mutl_add c f limit=3 limit=4
  mutl --dir "$T/d1" -- sh t.sh; expect_rc 2
  expect_out $'a\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nb\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nc\tERROR 이 사본을 끝까지 돌리지 못했다(exit 1)\nkilled=0 survived=0 error=3'
  [ "$(tail -n 1 "$T/se")" = "mutate: 작업 디렉터리가 사라졌다. 변이된 채 남았을 수 있다: '$T/d1'" ] || bad "사본을 알리지 않았다: $ERR"
  mutl_setup; mutl_test '[ "$MUTANT_NAME" != b ] || rm -f ../l.logs/.work.*/0.verdict; [ -z "$MUTANT_NAME" ]'; mutl_add a f limit=3 limit=4; mutl_add b f limit=3 limit=4
  mutl --dir "$T/d1" -- sh t.sh; expect_rc 2; mutl_restored
  expect_out $'a\tERROR 판정 파일이 사라졌다\nb\tKILLED rc=1\nkilled=1 survived=0 error=1'; expect_stderr "mutate: 판정 파일이 사라졌다: '$T/d1'"
}
t_mutl_hardlink() { # 링크 수가 2 이상인 대상에 제자리에 쓰면 다른 곳의 파일까지 바뀐다
  mutl_setup; mutl_dirs 2; echo a > "$T/orig"; ln "$T/orig" "$T/d2/g"; echo a > "$T/d1/g"; mutl_add x g a b
  mutl_refuses "대상이 hardlink 다(다른 곳의 파일까지 바뀐다): '$T/d2/g'" --list "$T/l" --dir "$T/d1" --dir "$T/d2" -- sh t.sh; [ "$(cat "$T/orig")" = a ] || bad "사본 밖을 고쳤다"
}
t_mutl_nul() { # bash 는 NUL 을 버린다: 이름과 경로의 다른 검사를 비켜 간다
  local ok='@@mutant n\n@@file f\n@@from\nlimit=3\n@@to\nlimit=4\n@@end\n'; mutl_setup; mkdir "$T/out"; echo limit=3 > "$T/out/a"
  printf "$ok"'@@mutant n\0\n@@file f\n@@from\nlimit=3\n@@to\nlimit=4\n@@end\n' > "$T/l"; mutl_refuses "목록 8행: 이름에 NUL 이 있다" --list "$T/l" --dir "$T/d1" -- sh t.sh
  printf "$ok"'@@mutant x\n@@file .\0./out/a\n@@from\nlimit=3\n@@to\nlimit=4\n@@end\n' > "$T/l"; mutl_refuses "목록 9행: 파일에 NUL 이 있다" --list "$T/l" --dir "$T/d1" -- sh t.sh
}
t_mutl_reports() { # CR 은 판정 줄에 들지 않고, 일꾼의 오류는 stderr 에 나고, 돌지 않은 변이의 로그에 앞 실행의 것이 남지 않는다
  mutl_setup; mutl_test 'printf "FAIL a\r\nFAIL b\rc\n"; echo out; [ -z "$MUTANT_NAME" ]'; mutl_add a f limit=3 limit=4
  mutl --dir "$T/d1" --fail '^FAIL' -- sh t.sh; expect_rc 0; expect_out $'a\tKILLED rc=1\tFAIL a  | FAIL b c\nkilled=1 survived=0 error=0'
  : > "$T/l"; mutl_add a f zz y; mutl --dir "$T/d1" -- sh t.sh; expect_rc 2; [ ! -s "$T/l.logs/a.log" ] || bad "앞 실행의 로그가 남았다: $(cat "$T/l.logs/a.log")"
  mutl_setup; mutl_test '[ -n "$MUTANT_NAME" ] || exit 0; printf "#!/bin/sh\necho \"cp 의 까닭\" >&2; exit 1\n" > ../bin/cp; exit 1'; mutl_add a f limit=3 limit=4
  mutl_slow_cp 0; mutl_start --dir "$T/d1"; MUTL_BIN=''; mutl_wait; expect_rc 2; expect_err 'cp 의 까닭'; mutl_unrestored
}
t_mutl_signal_detached() { # TERM 을 버티고 제 세션으로 떨어져 나간 자손: 부모가 살아 있을 때 보아 두고 끝낸다
  mutl_sig_setup "setsid sh -c 'trap : TERM; echo \$\$ >> ../pids; while :; do sleep 1; done' & wait"; mutl_signal TERM parent 143
}
t_mutl_signal_stopped() { # 제 그룹을 멈춘(STOP) 시험을 깨워 끝낸다. KILL 할 때까지 기다리지 않는다
  local p i s; CASE_NOTE=STOP; mutl_setup; mutl_test '[ -n "$MUTANT_NAME" ] || exit 0; echo $$ >> ../pids; kill -STOP 0; sleep 30'; mutl_add a f limit=3 limit=4
  mutl_start --dir "$T/d1"; mutl_await "$T/pids" 1; p=$(cat "$T/pids")
  for ((i = 0; i < 400; i++)); do case $(ps -A -o pid=,stat= | awk -v p="$p" '$1 == p { print $2 }') in T*) break ;; esac; sleep 0.05; done
  s=$SECONDS; kill -TERM "$MUTL_PID"; mutl_aborted 143; [ $((SECONDS - s)) -lt 4 ] || bad "깨우지 않고 $((SECONDS - s))초를 기다렸다"
}
t_mutl_parent_killed() { # 부모만 KILL: 걸려 있던 변이를 되돌리고 다음 변이로 가지 않는다
  local i; CASE_NOTE='부모 KILL'; mutl_setup; mutl_test '[ -n "$MUTANT_NAME" ] || exit 0; echo $$ >> ../pids; while [ ! -e ../go ]; do sleep 0.05; done; exit 1'
  for i in a b c d; do mutl_add $i f limit=3 limit=4; done
  mutl_start --dir "$T/d1"; mutl_await "$T/pids" 1; kill -KILL "$MUTL_PID"; wait "$MUTL_PID" 2>/dev/null; : > "$T/go"
  for ((i = 0; i < 400; i++)); do ps -A -o args= | T=$T awk 'index($0, "--list " ENVIRON["T"] "/l") { found = 1 } END { exit !found }' || break; sleep 0.05; done
  mutl_none_left; expect_ran $'||d1\na|f|d1'; [ "$(cat "$T/d1/f")" = $'limit=3\nother=1\ntwice\ntwice' ] || bad "되돌리지 않았다: $(cat "$T/d1/f")"
}
t_mutl_signal_any_time() { # 인자를 보고 작업 디렉터리를 만드는 동안의 어느 때 와도 exit code 는 신호의 것이고 아무것도 남지 않는다
  local ms s; CASE_NOTE='아무 때'
  mutl_sig_setup "$MUTL_SLEEP"; mutl_test "$MUTL_SLEEP"; mutl_dirs 2; cp "$T/d1/t.sh" "$T/d2/t.sh"
  for ((ms = 0; ms < 120; ms++)); do
    for s in "TERM $((ms % 2))" "INT $((ms % 2))"; do
      mutl_start --dir "$T/d1" --dir "$T/d2"; mutl_await_pid; sleep "0.$(printf '%03d' $((ms / 2)))"
      if [ "${s#* }" = 1 ]; then kill -"${s% *}" -- -"$MUTL_PID"; else kill -"${s% *}" "$MUTL_PID"; fi 2>/dev/null
      case $s in TERM*) mutl_ended 143 ;; *) mutl_ended 130 ;; esac
      case $ERR in *mutate:*|*trap*) bad "$ERR" ;; esac   # 그룹에 온 신호로 죽은 자식을 bash 가 알리는 줄은 괜찮다
      [ $BAD = 0 ] || { echo "신호 $s, ${ms}번째" >&2; return; }
      rm -f "$T/pid" "$T/pids"
    done
  done
}
t_mutl_signal_at_mkdir() { # 작업 디렉터리가 생기자마자 온 신호: 디렉터리가 남지 않는다
  mutl_setup; mutl_add a f limit=3 limit=4; mkdir "$T/bin"; CASE_NOTE=mkdir
  printf '#!/bin/sh\n%s "$@" || exit\nfor last; do :; done\ncase $last in */.work.*) kill -TERM "$(cat %s/pid)" ;; esac\n' "$(command -v mkdir)" "$T" > "$T/bin/mkdir"; chmod +x "$T/bin/mkdir"
  MUTL_BIN=$T/bin; mutl_start --dir "$T/d1"; MUTL_BIN=''; mutl_aborted 143; expect_ran ''
}
mutl_await_pid() { local i; for ((i = 0; i < 2000; i++)); do [ ! -s "$T/pid" ] || return; sleep 0.005; done; bad "mutate.sh 가 뜨지 않았다"; }

# ---- frontier.sh
t_frontier_map() {
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  cat > "$ST/sub_issues.json" <<'J'
[{"number":1,"state":"open","title":"mine","labels":[{"name":"needs-triage"}],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":{"blocked_by":0}},
 {"number":2,"state":"open","title":"blocked","labels":[],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":{"blocked_by":1}},
 {"number":3,"state":"open","title":"theirs","labels":[],"user":{"login":"bob"},"assignees":[],"issue_dependencies_summary":{"blocked_by":0}},
 {"number":4,"state":"open","title":"assigned to me","labels":[],"user":{"login":"bob"},"assignees":[{"login":"me"}],"issue_dependencies_summary":{"blocked_by":0}},
 {"number":5,"state":"closed","title":"done","labels":[],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":{"blocked_by":0}},
 {"number":6,"state":"open","title":"mine but assigned away","labels":[],"user":{"login":"me"},"assignees":[{"login":"bob"}],"issue_dependencies_summary":{"blocked_by":0}}]
J
  RUN_DIR=$T run frontier.sh --repo o/r --map 9; RUN_DIR=''
  expect_rc 0
  [ "$OUT" = "# me=me"$'\n'"READY"$'\t'"#1"$'\t'"needs-triage"$'\t'"mine"$'\n'"BLOCKED"$'\t'"#2"$'\t\t'"blocked"$'\n'"OTHERS"$'\t'"#3"$'\t\t'"theirs"$'\t'"등록 bob, assignee 없음"$'\n'"READY"$'\t'"#4"$'\t\t'"assigned to me"$'\n'"OTHERS"$'\t'"#6"$'\t\t'"mine but assigned away"$'\t'"등록 me, assignee bob" ] || bad "분류가 틀렸다: $OUT"
  RUN_DIR=$T run frontier.sh --repo o/r --map 9 --anyone; RUN_DIR=''
  expect_not OTHERS; expect_has "# me=*"
}
t_frontier_query() {
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  echo '{"items":[{"number":8,"state":"open","title":"q","labels":[{"name":"bug"}],"user":{"login":"me"},"assignees":[]}]}' > "$ST/search.json"
  RUN_DIR=$T run frontier.sh --repo o/r --query 'label:bug' --me me; RUN_DIR=''
  expect_rc 0; expect_has "READY"$'\t'"#8"$'\t'"bug"$'\t'"q"
  [ "$(cat "$ST/search_q")" = "q=repo:o/r is:issue is:open label:bug" ] || bad "질의가 틀렸다: $(cat "$ST/search_q")"
  RUN_DIR=$T run frontier.sh --repo o/r --query x --map 1; RUN_DIR=''; expect_rc 2
  RUN_DIR=$T run frontier.sh --repo o/r --query '' --me me; RUN_DIR=''; expect_rc 2
  echo OPEN > "$ST/issue_9"
  for q in 'number:9' 'NUMBER:9'; do : > "$ST/calls"; RUN_DIR=$T run frontier.sh --repo o/r --query "$q" --me me; RUN_DIR=''
    expect_rc 2; expect_err '--map 9 또는 --query 9'; expect_not_called 'search/issues'
  done
}
t_frontier_incomplete_search() { # 불완전한 검색은 어느 쪽에 있어도 빠진 이슈를 숨기지 않고 멈춘다
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  local i='{"number":8,"state":"open","title":"q","labels":[],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":{"blocked_by":0}}'
  printf '{"total_count":2,"incomplete_results":true,"items":[%s]}{"total_count":2,"incomplete_results":false,"items":[]}\n' "$i" > "$ST/search.json"
  RUN_DIR=$T run frontier.sh --repo o/r --query q; RUN_DIR=''
  expect_rc 1; expect_err '검색 결과가 불완전하다'; expect_not READY
  RUN_DIR=$T run preflight.sh --repo o/r --query q; RUN_DIR=''
  expect_rc 1; expect_err '검색 결과가 불완전하다'; expect_not 'PREFLIGHT OK'
  printf '{"total_count":1,"incomplete_results":false,"items":[%s]}\n' "$i" > "$ST/search.json"
  RUN_DIR=$T run frontier.sh --repo o/r --query q; RUN_DIR=''
  expect_rc 0; expect_has "READY"$'\t'"#8"; [ -z "$ERR" ] || bad "stderr 가 비어야 한다: $ERR"
}
t_frontier_no_dependency_field() { # 의존성 필드가 없으면 한 번 알리고 본문 선행으로만 가른다. 링크가 없다고 말하지 않는다
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  echo '[{"number":1,"state":"open","title":"a","labels":[],"user":{"login":"me"},"assignees":[]},
   {"number":2,"state":"open","title":"b","labels":[],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":null,"body":"선행: #9"},
   {"number":3,"state":"open","title":"c","labels":[],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":{"blocked_by":1}},
   {"number":4,"state":"closed","title":"d","labels":[],"user":{"login":"me"},"assignees":[]},
   {"number":5,"state":"open","title":"e","labels":[],"user":{"login":"bob"},"assignees":[]}]' > "$ST/sub_issues.json"
  echo OPEN > "$ST/issue_9"
  RUN_DIR=$T run frontier.sh --repo o/r --map 9; RUN_DIR=''
  expect_rc 0; expect_has "READY"$'\t'"#1"; expect_has "BLOCKED"$'\t'"#2"$'\t\t'"b"$'\t'"선행 #9(본문)"; expect_has "BLOCKED"$'\t'"#3"; expect_not '링크 없음'
  [ "$ERR" = 'frontier: 의존성 필드(issue_dependencies_summary)가 없어 본문 선행으로만 가른다: #1 #2' ] || bad "stderr 가 담당인 열린 이슈만 든 한 줄이어야 한다: $ERR"
}
t_frontier_numeric() {
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  printf '{"number":122,"state":"open","title":"numeric","labels":[],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":{"blocked_by":0},"body":"선행: #9"}\n' > "$ST/issue_122.json"
  echo OPEN > "$ST/issue_9"
  for q in 122 '"122"'; do : > "$ST/calls"; RUN_DIR=$T run frontier.sh --repo o/r --query "$q" --me me; RUN_DIR=''
    expect_rc 0; expect_has "BLOCKED"$'\t'"#122"$'\t\t'"numeric"$'\t'"선행 #9(본문), 링크 없음"
    expect_called 'api repos/o/r/issues/122'; expect_not_called 'search/issues'
  done
  rm "$ST/issue_122.json"
  RUN_DIR=$T run frontier.sh --repo o/r --query 122 --me me; RUN_DIR=''; expect_rc 1
}
t_preflight_ok() {
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  echo '{"number":122,"state":"open","title":"numeric","labels":[],"user":{"login":"me"},"assignees":[]}' > "$ST/issue_122.json"
  RUN_DIR=$T run preflight.sh --repo o/r --query 122; RUN_DIR=''
  expect_rc 0; expect_last 'PREFLIGHT OK o/r'; expect_called 'api repos/o/r/labels/needs-triage'
  expect_called 'api repos/o/r/labels/ready-for-agent'; expect_called 'api repos/o/r/labels/ready-for-human'; expect_called 'api repos/o/r/issues/122'
  echo '[]' > "$ST/sub_issues.json"
  RUN_DIR=$T run preflight.sh --repo o/r --map 141; RUN_DIR=''
  expect_rc 0; expect_called 'issue view 141 --repo o/r'; expect_called 'sub_issues?per_page=100'
}
t_preflight_missing_label() { # 없는 라벨은 모두 모아 한 줄로 낸다
  local miss
  for miss in needs-triage ready-for-agent ready-for-human 'needs-triage ready-for-human' 'needs-triage ready-for-agent ready-for-human'; do
    T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
    printf '%s\n' $miss > "$ST/missing_labels"
    RUN_DIR=$T run preflight.sh --repo o/r --query q; RUN_DIR=''
    expect_rc 1; expect_not_called 'search/issues'; expect_not 'PREFLIGHT OK'
    [ "$ERR" = "preflight: 저장소에 없는 label: ${miss// /, }" ] || bad "stderr 가 없는 label 한 줄이어야 한다: $ERR"
    case $(cat "$ST/calls") in *' issue '*|*' label '*|*' agent '*|*PATCH*|*POST*) bad "mutation 호출: $(cat "$ST/calls")" ;; esac
  done
}
t_preflight_label_read_failure() { # 404 가 아닌 실패는 없는 라벨이 아니다
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  echo needs-triage > "$ST/missing_labels"; : > "$ST/fail_labels"
  RUN_DIR=$T run preflight.sh --repo o/r --query q; RUN_DIR=''
  expect_rc 1; expect_err "label 'ready-for-agent' 을 읽지 못했다"; expect_err 'HTTP 502'; expect_not_called 'search/issues'
  case $ERR in *'없는 label'*) bad "읽기 실패인데 없는 label 을 낸다: $ERR" ;; esac
}
t_preflight_unreadable_repo() { # 저장소를 못 읽으면 라벨 조회도 404 다. 라벨이 없다고 말하지 않는다
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  printf '%s\n' needs-triage ready-for-agent ready-for-human > "$ST/missing_labels"; : > "$ST/missing_repo"
  RUN_DIR=$T run preflight.sh --repo o/r --query q; RUN_DIR=''
  expect_rc 1; expect_err '저장소 o/r 을 읽지 못했다'
  case $ERR in *'없는 label'*) bad "저장소를 못 읽는데 없는 label 을 낸다: $ERR" ;; esac
}
t_preflight_named_labels() { # --labels 로 저장소의 실제 이름을 받는다
  local a
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  echo '{"items":[]}' > "$ST/search.json"
  RUN_DIR=$T run preflight.sh --repo o/r --query q --labels 'triage, status/agent ok,human'; RUN_DIR=''
  expect_rc 0; expect_last 'PREFLIGHT OK o/r'; expect_called 'labels/triage'; expect_called 'labels/status%2Fagent%20ok'; expect_called 'labels/human'
  expect_not_called 'labels/needs-triage'
  echo human > "$ST/missing_labels"
  RUN_DIR=$T run preflight.sh --repo o/r --query q --labels 'triage,agent,human'; RUN_DIR=''
  expect_rc 1; expect_err '저장소에 없는 label: human'
  for a in 'a,b' 'a,b,c,d' 'a,,c' 'a,b,' 'a,b,b' ''; do
    : > "$ST/calls"; RUN_DIR=$T run preflight.sh --repo o/r --query q --labels "$a"; RUN_DIR=''
    expect_rc 2; expect_err '--labels 는'; [ ! -s "$ST/calls" ] || bad "인자 오류인데 gh 를 불렀다: $(cat "$ST/calls")"
  done
  RUN_DIR=$T run preflight.sh --repo o/r --query q --labels; RUN_DIR=''; expect_rc 2
}
t_preflight_query_boundaries() {
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  echo '{"items":[]}' > "$ST/search.json"
  RUN_DIR=$T run preflight.sh --repo o/r --query 'label:bug author:me'; RUN_DIR=''
  expect_rc 0; expect_last 'PREFLIGHT OK o/r'
  [ "$(cat "$ST/search_q")" = "q=repo:o/r is:issue is:open label:bug author:me" ] || bad "multiword query 보존: $(cat "$ST/search_q")"
  echo '{"items":[]}' > "$ST/search.json"
  RUN_DIR=$T run preflight.sh --repo o/r --query q; RUN_DIR=''
  expect_rc 0; expect_last 'PREFLIGHT OK o/r'
  echo q > "$ST/search.json"; RUN_DIR=$T run preflight.sh --repo o/r --query q; RUN_DIR=''; expect_rc 1
  echo '{"items":[]}' > "$ST/search.json"; : > "$ST/fail_search"
  RUN_DIR=$T run preflight.sh --repo o/r --query q; RUN_DIR=''; expect_rc 1
  RUN_DIR=$T run preflight.sh --repo o/r --map 999; RUN_DIR=''; expect_rc 1
  RUN_DIR=$T run preflight.sh --repo o/r --query 123 --map 4; RUN_DIR=''; expect_rc 2
}

t_preflight_map_fails_before_pipeline() {
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; local d=$T/d; mkdir -p "$ST" "$d"; export ST
  cp "$SCRIPTS/preflight.sh" "$d"
  cat > "$d/frontier.sh" <<EOF
#!/bin/sh
echo pipeline > "$ST/pipeline"
EOF
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$ST/calls"\ncase "$*" in issue\\ view*) exit 1;; *labels*) printf '"'"'{"name":"%%s"}'"'"' "${2##*/}";; *) exit 1;; esac\n' > "$ST/gh"
  chmod +x "$d/frontier.sh" "$ST/gh"
  ( cd "$T" && PATH="$ST:$PATH" /bin/bash "$d/preflight.sh" --repo o/r --map 141 ) >"$T/so" 2>"$T/se"; RC=$?
  OUT=$(cat "$T/so"); ERR=$(cat "$T/se")
  expect_rc 1
  [ ! -e "$ST/pipeline" ] || bad "지도 취득 실패인데 frontier pipeline 을 넘겼다"
}

# frontier 의 본문 선행 시험: fb_run <본문 JSON 문자열> [issue_9 상태] [blocked_by]. 이슈 #1 하나, 본문 선행은 #9 를 가리킨다
fb_run() {
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  [ -z "${2:-}" ] || printf '%s\n' "$2" > "$ST/issue_9"
  printf '[{"number":1,"state":"open","title":"t","labels":[],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":{"blocked_by":%s},"body":%s}]\n' "${3:-0}" "$1" > "$ST/sub_issues.json"
  RUN_DIR=$T run frontier.sh --repo "${4:-o/r}" --map 9; RUN_DIR=''
}
t_frontier_body_open() { fb_run '"\u26d4 선행: #9 끝날 때까지\n\n본문"' OPEN
  expect_rc 0; expect_has "BLOCKED"$'\t'"#1"$'\t\t'"t"$'\t'"선행 #9(본문), 링크 없음"; expect_called "issue view 9 --repo o/r --json state"; }
t_frontier_body_closed() { fb_run '"\u26d4 선행: #9"' CLOSED; expect_rc 0; expect_has "READY"$'\t'"#1"; expect_not BLOCKED
  fb_run '"선행: #9"' MERGED; expect_has "READY"$'\t'"#1"; }
t_frontier_body_mid() { fb_run '"a\nb\n\nc\nd\ne\nf\n선행: #9"' OPEN; expect_rc 0; expect_has "READY"$'\t'"#1"; expect_not_called "issue view"
  fb_run '"a\nb\nc\nd\ne\n\n\uc120\ud589: #9"' OPEN; expect_has "READY"$'\t'"#1"
  fb_run '"a\n\n\nb\nc\nd\n선행: #9"' OPEN; expect_has "BLOCKED"; }
t_frontier_body_linked() { fb_run '"선행: #9"' OPEN 1; expect_rc 0; expect_has "BLOCKED"$'\t'"#1"$'\t\t'"t"$'\t'"선행 #9(본문)"; expect_not "링크 없음"; }
t_frontier_body_cross_repo() { fb_run '"선행: x/y#3 와 #9"' OPEN; expect_rc 0
  expect_called "issue view 3 --repo x/y"; expect_called "issue view 9 --repo o/r"; expect_has "선행 #9 x/y#3(본문)"; }
t_frontier_body_union() { fb_run '"\uc120\ud589: #9\nBlocked by: x/y#3"' OPEN; expect_rc 0
  expect_called "issue view 9 --repo o/r"; expect_called "issue view 3 --repo x/y"; expect_has "선행 #9 x/y#3(본문)"; }
t_frontier_body_refs() {
  fb_run '"\uc120\ud589: o/r2#3"' OPEN; expect_called "issue view 3 --repo o/r2"; expect_has "선행 o/r2#3(본문)"
  fb_run '"\uc120\ud589: \uc774\uc288/\uac74#3"' OPEN; expect_rc 0; expect_called "issue view 3 --repo o/r"; expect_not_called "--repo 이슈"
  fb_run '"\uc120\ud589: O/R#1"' OPEN; expect_rc 0; expect_has "READY"$'\t'"#1"
  fb_run '"\uc120\ud589: O/R#9 #9"' OPEN; expect_has "선행 #9(본문)"; expect_not "#9 #9"
  fb_run '"\uc120\ud589: #10, #9, #9"' OPEN; expect_has "선행 #9 #10(본문)"; }
t_frontier_body_repo_case() { fb_run '"\uc120\ud589: #9 o/r#9 O/R#1"' OPEN 0 O/R; expect_rc 0
  expect_has "BLOCKED"$'\t'"#1"$'\t\t'"t"$'\t'"선행 #9(본문), 링크 없음"; expect_not "#9 #9"; expect_not_called "issue view 1 "; expect_called "issue view 9 --repo o/r"; }
t_frontier_body_prefix() { local b
  for b in '"Blocked By: #9"' '"- Blocked by: #9"' '"**선행**: #9"' '"> blocked by: #9"'; do fb_run "$b" OPEN; expect_has "선행 #9(본문)"; done
  fb_run '"선행: 없음"' OPEN; expect_has "READY"; fb_run 'null' OPEN; expect_has "READY"
  fb_run '"선행: #1 #9"' OPEN; expect_has "선행 #9(본문)"; expect_not "#1 #9"; }
t_frontier_body_none() { local b
  fb_run '"\u26d4 선행: 없음. #9 보다 먼저 한다."' OPEN; expect_rc 0; expect_has "READY"$'\t'"#1"; expect_not BLOCKED; expect_not_called "issue view"
  for b in '"Blocked by: none (#9 가 이것을 기다린다)"' '"선행: None, #9 참고"' '"**선행**: 없음 -- #9"' \
    '"선행:없음 #9"' '"선행:\t없음 #9"' '"선행: **없음** #9"' '"Blocked by: NONE #9"'; do
    fb_run "$b" OPEN; expect_rc 0; expect_has "READY"$'\t'"#1"; expect_not BLOCKED; expect_not_called "issue view"; done
  fb_run '"선행: 없음. #9 참고\nBlocked by: x/y#3"' OPEN; expect_rc 0
  expect_has "선행 x/y#3(본문)"; expect_not "#9"; expect_called "issue view 3 --repo x/y"; expect_not_called "issue view 9"
  for b in '"선행: 없음표 #9"' '"선행: nonexistent #9"' '"선행: 없음2 #9"' '"선행: none2 #9"'; do
    fb_run "$b" OPEN; expect_rc 0; expect_has "BLOCKED"$'\t'"#1"$'\t\t'"t"$'\t'"선행 #9(본문)"; done; }
t_frontier_body_others_skip() {
  T=$(mktemp -d "$ROOT/f.XXXX"); ST=$T/st; mkdir -p "$ST"; export ST
  echo '[{"number":3,"state":"open","title":"theirs","labels":[],"user":{"login":"bob"},"assignees":[],"issue_dependencies_summary":{"blocked_by":0},"body":"선행: #9"},
   {"number":4,"state":"closed","title":"done","labels":[],"user":{"login":"me"},"assignees":[],"issue_dependencies_summary":{"blocked_by":0},"body":"선행: #9"}]' > "$ST/sub_issues.json"
  RUN_DIR=$T run frontier.sh --repo o/r --map 9; RUN_DIR=''; expect_rc 0; expect_has OTHERS; expect_not_called "issue view"; }
# 풀린 선행 줄(#128): 줄 끝에 덧붙인 해소 표기는 번호를 바꾸지 않는다. 풀림은 트래커 상태 하나로 가른다
t_frontier_body_resolved() { local b='"선행: #9 -- 해소(2026-12-14 닫힘 확인)"'
  fb_run "$b" OPEN; expect_rc 0; expect_has "BLOCKED"$'\t'"#1"$'\t\t'"t"$'\t'"선행 #9(본문), 링크 없음"
  [ "$(grep -c 'issue view' "$ST/calls")" = 1 ] || bad "issue view 9 말고 다른 조회가 있다: $(tr '\n' '|' < "$ST/calls")"; expect_called "issue view 9 --repo o/r"
  fb_run "$b" CLOSED; expect_rc 0; expect_has "READY"$'\t'"#1"; expect_not BLOCKED
  [ "$(grep -c 'issue view' "$ST/calls")" = 1 ] || bad "issue view 9 말고 다른 조회가 있다: $(tr '\n' '|' < "$ST/calls")"; expect_called "issue view 9 --repo o/r"; }
t_frontier_body_fail() { fb_run '"선행: #9"' FAIL; expect_rc 1; case $ERR in *"frontier: 선행 #9 조회 실패"*) ;; *) bad "stderr: $ERR" ;; esac; }

# ---- land.sh 고리(저장소 명령이 있을 때). live_head 로 PR HEAD 를 bare 원격의 feat 에서 읽는다
loop_setup() { setup_repo; echo "$T/o/r.git" > "$ST/live_head"; }
bare() { git --git-dir="$T/o/r.git" "$@"; }
base_commit() { # <파일> <내용> -- main 에 커밋 하나를 올린다
  ( cd "$T/repo" && printf '%s\n' "$2" > "$1" && git add "$1" && git commit -qm "base: $1" && git push -q origin main ) >/dev/null 2>&1
}
PRE='echo pre >> pre-merge.txt && git add pre-merge.txt && git commit -q -m pre-merge'
last_merge_tip() { grep 'pr merge' "$ST/calls" 2>/dev/null | tail -1 | sed 's/.*--match-head-commit //'; }
expect_pr_branch() { [ "$(bare rev-parse feat)" = "$1" ] || bad "원격 feat 가 $1 이어야 하는데 $(bare rev-parse feat)"; }
expect_no_temp() { # land.sh 를 TMPDIR=$T/tmp 로 돌린 뒤: 임시 디렉터리도 임시 worktree 도 남지 않았다
  [ -z "$(ls -A "$T/tmp")" ] || bad "임시 디렉터리가 남았다: $(ls -A "$T/tmp")"
  [ "$(git -C "$T/repo" worktree list | wc -l)" = 2 ] || bad "임시 worktree 가 남았다: $(git -C "$T/repo" worktree list)"
}
expect_merges() { [ "$(grep -c 'pr merge' "$ST/calls" 2>/dev/null)" = "$1" ] || bad "병합 시도가 $1번이어야 하는데 $(grep -c 'pr merge' "$ST/calls" 2>/dev/null)번"; }
t_land_loop_retry() { # 병합 때 base 가 움직였으면 새 base 위에서 처음부터 다시 하고, 병합 전 명령도 새 base 위에서 다시 돈다.
  # remote 의 fetch 설정이 base 를 덮지 않아도 base 의 추적 ref 를 갱신해 이동을 본다
  loop_setup; local b0 b1 tip; b0=$(bare rev-parse main); echo move > "$ST/on_merge_7"
  git -C "$T/repo" config remote.origin.fetch +refs/heads/feat:refs/remotes/origin/feat
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "echo \$LAND_BASE_SHA >> $T/pm && $PRE"
  expect_rc 0; expect_has "LANDED #7"; expect_called "pr ready 7"
  [ -f "$T/pm" ] && [ "$(wc -l < "$T/pm")" = 2 ] || bad "병합 전 명령이 두 번 돌아야 하는데: $(cat "$T/pm" 2>/dev/null)"
  b1=$(sed -n 2p "$T/pm" 2>/dev/null); tip=$(last_merge_tip)
  [ "$(sed -n 1p "$T/pm" 2>/dev/null)" = "$b0" ] || bad "첫 LAND_BASE_SHA 가 처음 base 가 아니다"
  [ -n "$b1" ] && [ "$b1" != "$b0" ] && [ "$(bare rev-parse "$b1^" 2>/dev/null)" = "$b0" ] || bad "두 번째 LAND_BASE_SHA 가 움직인 base 가 아니다: $b1"
  bare merge-base --is-ancestor "$b1" "$tip" 2>/dev/null || bad "마지막 병합 tip $tip 이 새 base 의 자손이 아니다"
  [ "$(bare rev-list --count "$b1..$tip" 2>/dev/null)" = 2 ] || bad "검수한 SHA 에서 새로 돌지 않았다: 새 base 위 커밋 $(bare rev-list --count "$b1..$tip")개"
  expect_err "land: 올린 tip $tip"
}
t_land_loop_transient() { # base 가 그대로인데 Base branch was modified 이면 같은 tip 으로 다시 병합한다
  loop_setup; echo stay > "$ST/on_merge_7"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "echo x >> $T/pm && $PRE"
  expect_rc 0; expect_has "LANDED #7"
  [ -f "$T/pm" ] && [ "$(wc -l < "$T/pm")" = 1 ] || bad "병합 전 명령은 한 번만 돌아야 한다"
  [ "$(grep -oE '^pr merge|headRefOid,mergeable' "$ST/calls" | tr '\n' ' ')" = "headRefOid,mergeable pr merge headRefOid,mergeable pr merge " ] \
    || bad "mergeable 을 다시 기다린 뒤 두 번 병합해야 한다: $(grep -oE '^pr merge|headRefOid,mergeable' "$ST/calls" | tr '\n' ' ')"
}
t_land_loop_check_fails() { # 검사가 지면 병합 전 명령도 push 도 병합도 하지 않고 PR 은 draft 로 남는다
  loop_setup; base_commit c c
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check "exit 1" --pre-merge "touch $T/pm && $PRE"
  expect_rc 1; expect_last "BLOCKED #7 검사 실패: exit 1"; expect_not_called "pr merge"; expect_not_called "pr ready"; expect_gone "$T/pm"
  expect_pr_branch "$HEAD_SHA"; [ "$(jq .isDraft "$ST/pr_7.json")" = true ] || bad "draft 로 남아야 한다"
}
t_land_loop_conflict() { # rebase 가 충돌하면 되돌리고 충돌 파일을 stderr 로 내며, 임시 worktree 와 디렉터리를 남기지 않는다
  loop_setup; base_commit b other; mkdir "$T/tmp"
  TMPDIR=$T/tmp run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 와 충돌한다 -- 따라잡기가 필요하다"; expect_not_called "pr merge"
  printf '%s\n' "$ERR" | grep -x b >/dev/null || bad "stderr 에 충돌 파일 b 가 한 줄로 없다: $ERR"
  expect_no_temp; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_rebase_fails() { # 충돌 없이 rebase 가 지면(prepare-commit-msg 훅이 거절) 충돌이 아닌 이유로 BLOCKED, 임시 worktree 를 남기지 않는다. error: 앞의 훅 줄은 건너뛴다
  loop_setup; base_commit d d; reject_hook prepare-commit-msg; mkdir "$T/tmp"
  LC_ALL=C TMPDIR=$T/tmp run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_not "충돌"; expect_not_called "pr merge"; expect_pr_branch "$HEAD_SHA"; expect_no_temp
  expect_last "BLOCKED #7 base 를 합치지 못했다: error: 'prepare-commit-msg' hook failed"
  expect_err "hook: rejected"
}
stub_rebase_fail() { # <printf 서식> -- rebase 만 그 stderr 를 찍고 지는 git 을 PATH 앞에 둔다(--abort 는 조용히 성공)
  mkdir "$T/bin"
  printf '#!/bin/sh\nfor a in "$@"; do\n  case $a in --abort) exit 0 ;; rebase) printf "%s" >&2; exit 1 ;; esac\ndone\nexec %s "$@"\n' "$1" "$(command -v git)" > "$T/bin/git"
  chmod +x "$T/bin/git"
}
t_land_loop_base_fail_hook_error() { # 훅이 error: 원인을 찍으면 git 이 뒤에 붙인 일반 error: 줄이 아니라 그 첫 error: 줄이 실린다
  loop_setup; base_commit d d; reject_hook prepare-commit-msg; mkdir "$T/tmp"
  printf '#!/bin/sh\necho "error: hook says no" >&2\nexit 1\n' > "$T/hooks/prepare-commit-msg"
  LC_ALL=C TMPDIR=$T/tmp run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 를 합치지 못했다: error: hook says no"; expect_not_called "pr merge"; expect_no_temp
}
t_land_loop_base_fail_first_error() { # 줄머리 error:/fatal: 중 첫 줄을 고른다(줄머리가 아닌 error:, warning:, hint: 는 건너뛴다)
  loop_setup; base_commit d d; mkdir "$T/tmp"; stub_rebase_fail 'warning: w\nx error: not a cause\nfatal: real cause\nerror: later\nhint: h\n'
  PATH=$T/bin:$PATH TMPDIR=$T/tmp run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 를 합치지 못했다: fatal: real cause"; expect_not_called "pr merge"; expect_no_temp
}
t_land_loop_base_fail_no_cause() { # error:/fatal: 줄이 없는 실패(빈 줄로 시작, 비공백 줄 둘 이상)면 첫 비공백 줄로 떨어진다
  loop_setup; base_commit d d; mkdir "$T/tmp"; stub_rebase_fail '\n  \ncause line\n\nadvice line\n\n'
  PATH=$T/bin:$PATH TMPDIR=$T/tmp run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 를 합치지 못했다: cause line"; expect_not_called "pr merge"; expect_no_temp
}
patch_setup() { # main 에 아홉 줄 파일 p, feat 위에 p 의 1행과 5행을 바꾼 커밋
  loop_setup; base_commit p "$(seq 1 9)"
  ( cd "$T/wt" && git fetch -q origin && git rebase -q origin/main && sed -i -e 1s/1/one/ -e 5s/5/five/ p \
    && git commit -qam "feat: p" && git push -qf origin feat ) >/dev/null 2>&1
  HEAD_SHA=$(git -C "$T/wt" rev-parse HEAD)
}
base_edit() { ( cd "$T/repo" && sed -i "$1" p && git commit -qam "base: p" && git push -q origin main ) >/dev/null 2>&1; }
t_land_loop_patch() { # base 가 문맥 줄만 바꾸면 패치가 같고(-U0), PR 이 바꾼 줄을 base 가 먼저 바꿨거나 PR 을 이미 품었으면 바뀌었다
  patch_setup; base_edit 3s/3/three/
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 0; expect_has "LANDED #7"
  patch_setup; base_edit 1s/1/one/
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 를 얹은 뒤 패치가 달라졌다"; expect_not_called "pr merge"; expect_pr_branch "$HEAD_SHA"
  patch_setup; bare update-ref refs/heads/main "$(bare commit-tree "$HEAD_SHA^{tree}" -p "$HEAD_SHA" -m after)"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 를 얹은 뒤 패치가 달라졌다"
}
t_land_loop_patch_count() { # rebase 가 base 에 이미 있는 PR 커밋 하나를 빼면, 남은 커밋과 patch-id 가 같아도 개수가 달라 바뀌었다
  loop_setup; base_commit q "$(seq 1 9)"
  ( cd "$T/wt" && git fetch -q origin && git rebase -q origin/main && sed -i '2a x' q && git commit -qam "feat: q 2" \
    && sed -i '7a x' q && git commit -qam "feat: q 7" && git push -qf origin feat ) >/dev/null 2>&1
  HEAD_SHA=$(git -C "$T/wt" rev-parse HEAD)
  ( cd "$T/repo" && sed -i '6a x' q && git commit -qam "base: q" && git push -q origin main ) >/dev/null 2>&1
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 를 얹은 뒤 패치가 달라졌다"; expect_not_called "pr merge"; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_rounds() { # round 마다 base 가 움직이면 상한(기본 3)에서 멈추고 PR 브랜치를 검수한 SHA 로 되돌린다. round 는 병합 시도다
  loop_setup; printf 'move\nmove\nmove\nmove\n' > "$ST/on_merge_7"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 1; expect_last "BLOCKED #7 base 가 움직여 3번 다시 했다"; expect_merges 3; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_push_env() { # --push-env 는 여러 번 주고, tip push 와 복원 push 모두에 붙는다(pre-push git hook 이 env 를 기록한다)
  loop_setup; echo "something else broke" > "$ST/merge_err"
  printf '#!/bin/sh\nwhile read -r l s r o; do echo "${PUSH_X:-none}/${PUSH_Y:-none} $s" >> %s/hook; done\n' "$T" > "$T/repo/.git/hooks/pre-push"
  chmod +x "$T/repo/.git/hooks/pre-push"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE" --push-env PUSH_X=q1 --push-env PUSH_Y=q2
  expect_rc 1; expect_last "BLOCKED #7 gh pr merge 실패: something else broke"; expect_pr_branch "$HEAD_SHA"
  local first; first=$(head -1 "$T/hook" 2>/dev/null)
  [ "${first% *}" = q1/q2 ] && [ "${first#* }" != "$HEAD_SHA" ] || bad "tip push 에 env 가 없다: $first"
  grep -qx "q1/q2 $HEAD_SHA" "$T/hook" 2>/dev/null || bad "복원 push 에 env 가 없다: $(cat "$T/hook" 2>/dev/null)"
}
t_land_loop_needs_human() { # 사람의 승인이 필요하면 올린 tip 을 되돌리지 않는다
  loop_setup; echo "GraphQL: At least 1 approving review is required by reviewers with write access." > "$ST/merge_err"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 3; expect_has "NEEDS_HUMAN #7"
  [ "$(bare rev-parse feat)" != "$HEAD_SHA" ] && [ "$(bare rev-parse feat^)" = "$HEAD_SHA" ] || bad "올린 tip 이 남아야 한다"
}
t_land_loop_hn_nopush() { # 올릴 것이 없으면 NEEDS_HUMAN 이어도 PR HEAD 는 검수한 SHA 이고 올린 tip 줄이 없다
  loop_setup; echo "GraphQL: At least 1 approving review is required by reviewers with write access." > "$ST/merge_err"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 3; expect_pr_branch "$HEAD_SHA"; case $ERR in *"land: 올린 tip"*) bad "push 했다" ;; esac
}
t_land_loop_args() {
  setup_repo
  run land.sh --repo o/r --pr 7 --sha 0123456789 --check true --pre-merge true --push-env A=1 --push-env B=x=y; expect_rc 1
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --via x --check true; expect_rc 2
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --via x --push-env A=1; expect_rc 2
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true --push-env BAD; expect_rc 2
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true --push-env 1A=1; expect_rc 2
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --push-env A=1; expect_rc 2
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true --check false; expect_rc 2
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge true --pre-merge false; expect_rc 2
  run land.sh --cleanup --repo o/r --pr 7 --pre-merge true; expect_rc 2
  run land.sh --cleanup --repo o/r --pr 7 --check true; expect_rc 2
  expect_not_called "pr merge"; expect_not_called "pr ready"
}

t_land_loop_lease() { # 검수 뒤 남이 PR 브랜치에 push 하고 그것이 fetch 돼 추적 ref 가 따라가도 명시 lease 가 덮지 않는다
  loop_setup; base_commit c c
  git clone -q "$T/o/r.git" "$T/other" 2>/dev/null; git -C "$T/other" checkout -q feat
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" \
    --check "( cd $T/other && echo z > z && git add z && git commit -qm other && git push -q origin feat ) >/dev/null 2>&1 && git fetch -q origin"
  local theirs; theirs=$(git -C "$T/other" rev-parse HEAD)
  expect_rc 1; expect_last "BLOCKED #7 PR 브랜치에 push 하지 못했다"; expect_pr_branch "$theirs"
}
t_land_loop_merged_keeps_tip() { # gh pr merge 가 0 으로 끝난 뒤의 BLOCKED 는 올린 tip 을 되돌리지 않는다(큐에 든 PR 을 덮지 않게)
  loop_setup; touch "$ST/fail_json_state"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 1; expect_has "gh pr merge 뒤에도"
  [ "$(bare rev-parse feat^)" = "$HEAD_SHA" ] || bad "병합 뒤에 PR 브랜치를 되돌렸다: $(bare rev-parse feat)"
}
t_land_loop_transient_counts() { # base 가 그대로인 Base branch was modified 도 round 로 센다
  loop_setup; printf 'stay\nstay\n' > "$ST/on_merge_7"
  LAND_ROUNDS=1 run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 1; expect_last "BLOCKED #7 base 가 움직여 1번 다시 했다"; expect_merges 1; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_delete_no_env() { # 정리 단계의 브랜치 삭제 push 에는 --push-env 를 주지 않는다
  loop_setup
  printf '#!/bin/sh\nwhile read -r l s r o; do echo "${PUSH_X:-none} $s" >> %s/hook; done\n' "$T" > "$T/repo/.git/hooks/pre-push"
  chmod +x "$T/repo/.git/hooks/pre-push"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE" --push-env PUSH_X=q1
  expect_rc 0; expect_has "LANDED #7"
  grep -qx "none 0000000000000000000000000000000000000000" "$T/hook" 2>/dev/null || bad "삭제 push 가 env 없이 돌지 않았다: $(cat "$T/hook" 2>/dev/null)"
}
t_land_loop_merge_commit() { # 범위에 merge 커밋이 있으면 패치가 바뀐 것으로 본다. side 의 날짜를 하루 늦춰 log 순서가 rebase 순서와 같게 한다(patch-id 목록만으로는 같음)
  loop_setup
  ( cd "$T/wt" && git checkout -q -b side HEAD~1 && echo s > s && git add s && GIT_COMMITTER_DATE="$(( $(date +%s) + 86400 )) +0000" git commit -qm side && git checkout -q feat \
    && git merge -q --no-ff side -m merge && git push -q origin feat ) >/dev/null 2>&1
  HEAD_SHA=$(git -C "$T/wt" rev-parse HEAD); base_commit c c
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 를 얹은 뒤 패치가 달라졌다"; expect_not_called "pr merge"
}
t_land_loop_premerge_bad() { # 병합 전 명령이 지거나, 트리를 더럽히거나, rebase 된 tip 을 버리면 BLOCKED 이고 push 하지 않는다
  local c
  for c in "exit 1" "touch junk" "git commit -q --amend -m rewritten"; do
    loop_setup; base_commit c c
    run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$c"
    expect_rc 1; expect_last "BLOCKED #7 병합 전 명령이 실패했다: $c"; expect_pr_branch "$HEAD_SHA"; expect_not_called "pr merge"
  done
}
t_land_loop_rounds_arg() { setup_repo; LAND_ROUNDS=1 run land.sh --repo o/r --pr 7 --sha 0123456789 --check true; expect_rc 1
  LAND_ROUNDS=0 run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true; expect_rc 2
  LAND_ROUNDS=x run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true; expect_rc 2; }
t_land_loop_env() { # 두 명령은 rebase 된 tip 의 임시 worktree 루트에서 env 를 받아 돌고, 출력은 stderr 로 간다. 커밋 0개인 병합 전 명령,
  # --keep 이어도 임시 worktree 는 지우고 PR 의 worktree 와 로컬 브랜치는 건드리지 않는다
  loop_setup; base_commit c c; mkdir "$T/tmp"; local b k e h tmp cwd top at
  b=$(bare rev-parse main); tmp=$(cd "$T/tmp" && pwd -P)
  printf '%s\n' 'echo "out-$1"' 'echo "$LAND_REPO $LAND_PR $LAND_BRANCH $LAND_BASE $LAND_BASE_SHA $LAND_SHA $LAND_HEAD" > "$0.$1"' \
    'echo "$(pwd -P) $(git rev-parse --show-toplevel) $(git rev-parse HEAD)" >> "$0.$1"' > "$T/rec"
  TMPDIR=$T/tmp run land.sh --repo o/r --pr 7 --sha "${HEAD_SHA:0:9}" --keep --check "sh $T/rec check" --pre-merge "sh $T/rec pre"
  expect_rc 0; expect_has "LANDED #7"; expect_not "out-"; expect_err "out-check"; expect_err "out-pre"
  for k in check pre; do
    e=$(sed -n 1p "$T/rec.$k" 2>/dev/null); h=${e##* }
    [ "$e" = "o/r 7 feat main $b $HEAD_SHA $h" ] || bad "$k 의 env: $e"
    [ "$(git -C "$T/repo" rev-parse "$h^" 2>/dev/null)" = "$b" ] || bad "$k 의 LAND_HEAD 가 base $b 위에 rebase 된 tip 이 아니다: $h"
    read -r cwd top at < <(sed -n 2p "$T/rec.$k" 2>/dev/null)
    [ "$cwd" = "$top" ] && [ "${cwd#"$tmp"/}" != "$cwd" ] && [ "$at" = "$h" ] || bad "$k 이 rebase 된 tip 의 임시 worktree 루트에서 돌지 않았다: $cwd $top $at"
  done
  [ "$(last_merge_tip)" = "$h" ] || bad "커밋 0개인 병합 전 명령 뒤에는 rebase 된 tip 으로 병합해야 한다"
  expect_no_temp
  [ "$(git -C "$T/wt" rev-parse HEAD)" = "$HEAD_SHA" ] && [ "$(git -C "$T/repo" rev-parse feat)" = "$HEAD_SHA" ] || bad "PR 의 worktree 나 로컬 브랜치가 움직였다"
}
t_land_loop_base() { # --base 로 바꾼 대상 위로 rebase 하고, 기록 댓글과 대상 변경은 round 를 거듭해도 고리 앞에서 한 번만 한다
  loop_setup; local n
  ( cd "$T/repo" && git checkout -q -b next && echo n > n && git add n && git commit -qm next && git push -q origin next && git checkout -q main ) >/dev/null 2>&1
  n=$(bare rev-parse next); echo move > "$ST/on_merge_7"; echo 기록 > "$T/ev"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --issue 5 --evidence "$T/ev" --base next --pre-merge "echo \$LAND_BASE \$LAND_BASE_SHA >> $T/pm && $PRE"
  expect_rc 0; expect_has "LANDED #7"
  [ "$(grep -c 'issue comment' "$ST/calls")" = 1 ] && [ "$(grep -c 'X PATCH' "$ST/calls")" = 1 ] || bad "기록 댓글, 대상 변경이 한 번이 아니다: $(tr '\n' '|' < "$ST/calls")"
  [ "$(sed -n 1p "$T/pm" 2>/dev/null)" = "next $n" ] || bad "첫 round 의 base 가 next 가 아니다: $(cat "$T/pm" 2>/dev/null)"
  bare merge-base --is-ancestor "$n" "$(last_merge_tip)" 2>/dev/null || bad "병합한 tip 이 next 위가 아니다"
}
t_land_loop_unknown() { # mergeable 이 끝내 UNKNOWN 이면 병합하지 않고 BLOCKED, 되돌린다
  loop_setup; base_commit c c; pr 7 mergeable=UNKNOWN
  LAND_TRIES=2 run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 mergeable 이 끝내 UNKNOWN 이다"; expect_not_called "pr merge"; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_base_rewound() { # base 가 강제로 되감겨도 받는다(+refspec): 되감긴 base 가 조상이면 rebase 없이 넣는다
  loop_setup; base_commit c c; bare update-ref refs/heads/main "$(bare rev-parse main^)"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 0; expect_has "LANDED #7"; [ "$(last_merge_tip)" = "$HEAD_SHA" ] || bad "rebase 없이 검수한 SHA 로 병합해야 한다"
}
t_land_loop_conflicting() { loop_setup; pr 7 mergeable=CONFLICTING
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_last "BLOCKED #7 base 와 충돌한다 -- 따라잡기가 필요하다"; expect_not_called "pr merge"; }

t_land_loop_term_on_push() { # push 하는 동안 TERM 을 받아도 끝나기 전에 PR 브랜치를 검수한 SHA 로 되돌린다
  loop_setup
  printf '#!/bin/sh\ncat >/dev/null\n[ -e %s/killed ] && exit 0\ntouch %s/killed\nkill -TERM "$(ps -o ppid= -p $PPID | tr -d " ")"\n' "$T" "$T" > "$T/repo/.git/hooks/pre-push"
  chmod +x "$T/repo/.git/hooks/pre-push"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 1; expect_not_called "pr merge"; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_term_on_poll() { # push 뒤 기다리는 동안 TERM 을 받으면 되돌린다
  loop_setup; pr 7 mergeable=UNKNOWN
  ( cd "$T/repo" && LAND_POLL=1 LAND_TRIES=20 exec bash "$SCRIPTS/land.sh" --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE" ) >"$T/so" 2>"$T/se" &
  local p=$! i
  for i in $(seq 1 50); do [ "$(bare rev-parse feat)" != "$HEAD_SHA" ] && break; sleep 0.1; done
  kill -TERM $p; wait $p; RC=$?
  expect_rc 1; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_undo_round2() { # 2 round 의 push 가 지면 1 round 에 올린 tip 에서 검수한 SHA 로 되돌린다
  loop_setup; echo move > "$ST/on_merge_7"
  printf '#!/bin/sh\nn=$(cat %s/n 2>/dev/null || echo 0); echo $((n+1)) > %s/n\n[ "$n" != 1 ]\n' "$T" "$T" > "$T/repo/.git/hooks/pre-push"
  chmod +x "$T/repo/.git/hooks/pre-push"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 1; expect_last "BLOCKED #7 PR 브랜치에 push 하지 못했다"; expect_merges 1; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_undo_round1_noise() { # 1 round 의 push 가 지면 PR 브랜치는 검수한 SHA 그대로라 되돌리지 않고, 되돌리기 실패도 알리지 않는다
  loop_setup
  printf '#!/bin/sh\nexit 1\n' > "$T/repo/.git/hooks/pre-push"; chmod +x "$T/repo/.git/hooks/pre-push"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 1; expect_last "BLOCKED #7 PR 브랜치에 push 하지 못했다"; expect_pr_branch "$HEAD_SHA"
  case $ERR in *되돌리지*) bad "거짓 복원 실패 알림: $ERR" ;; esac
}
t_land_loop_restore_lease() { # 복원 push 도 명시 lease 다: 병합 시도 중 남이 push 하고 그것이 fetch 돼도 덮지 않고 실패를 알린다
  loop_setup; echo "something else broke" > "$ST/merge_err"
  git clone -q "$T/o/r.git" "$T/other" 2>/dev/null
  printf 'cd %s/other && git fetch -q origin && git checkout -q -B feat origin/feat && echo z > z && git add z && git commit -qm other && git push -q origin feat && git -C %s/repo fetch -q origin\n' "$T" "$T" > "$ST/merge_hook"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE"
  expect_rc 1; expect_last "BLOCKED #7 gh pr merge 실패: something else broke"; expect_pr_branch "$(git -C "$T/other" rev-parse HEAD)"
  expect_err "되돌리지 못했다"
}
t_land_loop_tip_unseen() { # PR HEAD 가 올린 tip 이 되지 않으면 ready 도 병합도 하지 않고 BLOCKED, 되돌린다
  setup_repo; base_commit c c
  LAND_TRIES=2 run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 1; expect_has "BLOCKED #7 PR HEAD 가 올린 tip"; expect_not_called "pr merge"; expect_not_called "pr ready"; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_move_other_msg() { # base 이동은 gh 메시지가 아니라 fetch 비교로 판정한다
  loop_setup; echo "move GraphQL: Pull Request is not mergeable (mergePullRequest)" > "$ST/on_merge_7"
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "echo x >> $T/pm && $PRE"
  expect_rc 0; expect_has "LANDED #7"; [ "$(wc -l < "$T/pm")" = 2 ] || bad "다시 돌지 않았다: $(cat "$T/pm")"
}
t_land_loop_merge_commit_no_rebase() { # base 가 이미 조상이면 패치 판정을 건너뛰므로 범위에 merge 커밋이 있어도 넣는다. tip 이 PR HEAD 그대로라 push 하지 않는다
  loop_setup
  ( cd "$T/wt" && git checkout -q -b side HEAD~1 && echo s > s && git add s && git commit -qm side && git checkout -q feat \
    && git merge -q --no-ff side -m merge && git push -q origin feat ) >/dev/null 2>&1
  HEAD_SHA=$(git -C "$T/wt" rev-parse HEAD)
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --check true
  expect_rc 0; expect_has "LANDED #7"; case $ERR in *"land: 올린 tip"*) bad "올릴 것이 없는데 push 했다: $ERR" ;; esac
}
squash_setup() { # 고리 꼴에, base 를 한 번 움직인 뒤 feat 에서 git merge origin/main 으로 따라잡아 push 한다(PR HEAD 가 merge 커밋)
  loop_setup; base_commit c c
  ( cd "$T/wt" && git fetch -q origin && git merge -q --no-edit origin/main && git push -q origin feat ) >/dev/null 2>&1
  HEAD_SHA=$(git -C "$T/wt" rev-parse HEAD)
}
pushed_tips() { printf '%s\n' "$ERR" | sed -n 's/^land: 올린 tip //p'; }
t_land_loop_squash_catchup() { # squash 면 따라잡기 merge 뒤 base 가 움직여도 rebase 하지 않고 검수한 SHA 에 base 를 합친 tip 으로 넣는다.
  # tip 이 검수한 SHA 의 자손이라 push 는 fast-forward 다. 사용자 설정이 merge.ff=only 여도 base 를 merge 커밋으로 합친다
  squash_setup; base_commit d d; git -C "$T/repo" config merge.ff only; local b tip
  b=$(bare rev-parse main)
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --pre-merge "$PRE"
  expect_rc 0; expect_has "LANDED #7"; tip=$(last_merge_tip)
  expect_called "pr merge 7 --repo o/r --squash --match-head-commit $tip"
  [ -n "$tip" ] && [ "$(pushed_tips)" = "$tip" ] || bad "올린 tip 이 병합한 tip 하나가 아니다: $(pushed_tips | tr '\n' ' ')"
  [ "$(git -C "$T/repo" log -1 --format=%s "$tip" 2>/dev/null)" = pre-merge ] || bad "tip 이 병합 전 커밋이 아니다"
  [ "$(git -C "$T/repo" rev-parse "$tip^^1" "$tip^^2" 2>/dev/null | tr '\n' ' ')" = "$HEAD_SHA $b " ] \
    || bad "병합 전 커밋 아래가 검수한 SHA 와 base $b 를 합친 merge 커밋이 아니다"
  case $ERR in *경고*) bad "경고가 나왔다: $ERR" ;; esac
}
t_land_loop_squash_ancestor() { # squash 에서도 base 가 이미 조상이면 base 를 합치지 않고 검수한 SHA 로 넣는다(push 없음)
  squash_setup
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --check true
  expect_rc 0; expect_has "LANDED #7"
  [ "$(last_merge_tip)" = "$HEAD_SHA" ] || bad "검수한 SHA 로 병합해야 한다: $(last_merge_tip)"
  [ -z "$(pushed_tips)" ] || bad "올릴 것이 없는데 push 했다: $ERR"
}
t_land_loop_squash_absorbed() { # base 가 PR 변경을 흡수하면(같은 변경을 따로 넣었거나 PR 을 품었으면) 고유 diff 가 비어 바뀐 것이다
  local c
  for c in "base_commit b b" 'bare update-ref refs/heads/main "$(bare commit-tree "$HEAD_SHA^{tree}" -p "$HEAD_SHA" -m after)"'; do
    squash_setup; eval "$c"
    run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --check true
    expect_rc 1; expect_last "BLOCKED #7 base 를 얹은 뒤 패치가 달라졌다"; expect_not_called "pr merge"; expect_pr_branch "$HEAD_SHA"
  done
}
t_land_loop_squash_conflict() { # squash 갈래도 base 와 충돌하면 merge 를 되돌리고 충돌 파일을 stderr 로 내며, 임시 worktree 와 디렉터리를 남기지 않는다
  squash_setup; base_commit b other; mkdir "$T/tmp"
  TMPDIR=$T/tmp run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --check true
  expect_rc 1; expect_last "BLOCKED #7 base 와 충돌한다 -- 따라잡기가 필요하다"; expect_not_called "pr merge"
  printf '%s\n' "$ERR" | grep -x b >/dev/null || bad "stderr 에 충돌 파일 b 가 한 줄로 없다: $ERR"
  expect_no_temp; expect_pr_branch "$HEAD_SHA"
}
t_land_loop_squash_retry() { # 병합 때 base 가 움직이면 round 2 는 검수한 SHA 에서 base 를 새로 합친 tip 을 만들어 round 1 에 올린 tip 을 lease 로 대체한다
  loop_setup; base_commit c c; echo move > "$ST/on_merge_7"; local t1 t2 b
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --check true
  expect_rc 0; expect_has "LANDED #7"; expect_merges 2
  t1=$(pushed_tips | sed -n 1p); t2=$(pushed_tips | sed -n 2p); b=$(bare rev-parse main^)
  [ "$(pushed_tips | wc -l)" = 2 ] && [ "$t1" != "$t2" ] && [ "$(last_merge_tip)" = "$t2" ] || bad "올린 tip 이 서로 다른 둘이고 둘째로 병합해야 한다: $(pushed_tips | tr '\n' ' ')"
  [ "$(git -C "$T/repo" rev-parse "$t1^1" "$t2^1" "$t2^2" 2>/dev/null | tr '\n' ' ')" = "$HEAD_SHA $HEAD_SHA $b " ] \
    || bad "두 tip 이 검수한 SHA 에서 만든 것이 아니거나 둘째가 움직인 base $b 를 합치지 않았다"
  case $ERR in *경고*) bad "경고가 나왔다: $ERR" ;; esac
}
reject_hook() { # <훅 이름> -- $T/hooks 에 거절하는 훅을 두고 주 체크아웃의 core.hooksPath 로 건다(임시 worktree 도 따른다)
  mkdir -p "$T/hooks"; printf '#!/bin/sh\necho "hook: rejected" >&2\nexit 1\n' > "$T/hooks/$1"; chmod +x "$T/hooks/$1"
  git -C "$T/repo" config core.hooksPath "$T/hooks"
}
t_land_loop_squash_no_verify() { # base 를 합치는 merge 는 rebase 처럼 commit-msg, pre-merge-commit 훅을 돌리지 않는다
  local h
  for h in commit-msg pre-merge-commit; do
    squash_setup; base_commit d d; reject_hook "$h"
    run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --check true
    expect_rc 0; expect_has "LANDED #7"
  done
}
t_land_loop_squash_signatures() { # merge.verifySignatures=true 여도 base 의 서명을 따지지 않고 합친다(rebase 갈래와 같다)
  squash_setup; base_commit d d; git -C "$T/repo" config merge.verifySignatures true
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --check true
  expect_rc 0; expect_has "LANDED #7"
}
t_land_loop_squash_merge_fails() { # 충돌 없이 merge 가 지면(prepare-commit-msg 훅이 거절) 충돌이 아닌 이유로 BLOCKED, 임시 worktree 를 남기지 않는다
  squash_setup; base_commit d d; reject_hook prepare-commit-msg; mkdir "$T/tmp"
  LC_ALL=C TMPDIR=$T/tmp run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --check true
  expect_rc 1; expect_not "충돌"; expect_not_called "pr merge"; expect_pr_branch "$HEAD_SHA"; expect_no_temp
  expect_last "BLOCKED #7 base 를 합치지 못했다: hook: rejected"
  expect_err "hook: rejected"
}
t_land_loop_squash_context() { # base 가 PR 이 바꾼 줄 옆의 문맥 줄만 바꾸면 고유 diff(-U0)가 같아 넣는다
  patch_setup; base_edit 3s/3/three/
  run land.sh --repo o/r --pr 7 --sha "$HEAD_SHA" --method squash --check true
  expect_rc 0; expect_has "LANDED #7"
}
t_land_loop_term_in_merge() { # 병합 호출 중에 TERM 을 받아도 병합이 이뤄졌으면 PR 브랜치를 되돌리지 않는다
  loop_setup; printf 'while [ ! -s %s/pid ]; do sleep 0.05; done; kill -TERM "$(cat %s/pid)"\n' "$T" "$T" > "$ST/merge_hook"
  ( cd "$T/repo" && exec bash "$SCRIPTS/land.sh" --repo o/r --pr 7 --sha "$HEAD_SHA" --pre-merge "$PRE" ) >"$T/so" 2>"$T/se" &
  local p=$!; echo "$p" > "$T/pid"; wait "$p"; RC=$?
  [ "$(jq -r .state "$ST/pr_7.json")" = MERGED ] || bad "병합 호출에 닿지 않았다: $(cat "$T/se")"
  expect_rc 1; expect_pr_branch "$(jq -r .mergeCommit.oid "$ST/pr_7.json")"
}

# CASES 에 적힌 이름의 함수가 없으면(오타, 이름 바꾸기, 지운 함수) 그 경우를 FAIL 로 센다. 이 하네스의 복사본에
# 없는 이름을 끼워 돌려 본다.
t_missing_case_fn() {
  local cp=$ROOT/self.sh
  sed -e "s|^SCRIPTS=.*|SCRIPTS=$SCRIPTS|" -e "s|^CASES='|CASES='no_such_case |" "${BASH_SOURCE[0]}" > "$cp"
  OUT=$(env -u JOBS -u HARNESS_SHARD ONLY='^no such case$' bash "$cp" 2>&1); RC=$?
  expect_rc 1; expect_has 'FAIL no such case: t_no_such_case 함수가 없다'; expect_not 'PASS no such case'; expect_has 'pass 0 fail 1'
}

# ---- 하네스 자신: JOBS
CHEAP='^(mut killed|mut survived|mut not unique)$'
PROBE='^(probe a|mut killed|mut survived)$'
# 하네스를 다시 돌려 OUT/ERR/RC 를 채운다. SELF_JOBS 를 주면 그 JOBS 로, SELF_HARNESS 를 주면 그 사본을 돈다.
self_run() { # <ONLY>
  OUT='' ERR='' RC=0
  if [ -n "${HARNESS_INNER:-}" ]; then bad "안쪽 실행에서 하네스 자신을 다시 불렀다"; return; fi
  local -a e=(-u ONLY -u JOBS -u HARNESS_SHARD HARNESS_INNER=1 "ONLY=$1")
  [ -z "${SELF_JOBS+x}" ] || e+=("JOBS=$SELF_JOBS")
  env "${e[@]}" bash "${SELF_HARNESS:-${BASH_SOURCE[0]}}" >"$ROOT/self_so" 2>"$ROOT/self_se" || RC=$?
  OUT=$(cat "$ROOT/self_so"); ERR=$(cat "$ROOT/self_se")
}
verdict_set() { printf '%s\n' "$OUT" | grep -E '^(PASS|FAIL|SKIP) ' | sort; }
expect_no_total() { case $OUT in *'pass '[0-9]*' fail '*) bad "합계 줄이 없어야 한다: $OUT" ;; esac; }
# 원본 하네스의 사본에 <본문> 을 도는 경우 'probe a', 'probe b' 를 CASES 맨 앞에 끼운다. 사본의 경로는 PROBE_CP 다.
probe_harness() { # <본문>
  PROBE_CP=$ROOT/probe-harness.sh
  B=$1 S=$SCRIPTS awk -v q="'" '/^SCRIPTS=/ { print "SCRIPTS=" ENVIRON["S"]; next }
    index($0, "CASES=" q) == 1 { print "t_probe_a() { " ENVIRON["B"] "; }"; print "t_probe_b() { t_probe_a; }"; sub("^CASES=" q, "CASES=" q "probe_a probe_b ") }
    { print }' "${BASH_SOURCE[0]}" > "$PROBE_CP"
}
# 하네스를 뒤에서(SIGINT 를 무시한 채) JOBS=2 로 띄운다. 출력은 <디렉터리>/out, 임시 파일은 <디렉터리>/tmp 다.
jobs_start() { # <디렉터리> <ONLY> <하네스>
  mkdir -p "$1/tmp"
  env -u HARNESS_SHARD HARNESS_INNER=1 ONLY="$2" JOBS=2 TMPDIR="$1/tmp" bash "$3" >"$1/out" 2>&1 &
}
t_harness_jobs_same() { # PASS 라벨 집합, 마지막 줄, 줄 수가 JOBS 없는 실행과 같다
  local set last lines
  self_run "$CHEAP"; expect_rc 0
  set=$(verdict_set) lines=$(printf '%s\n' "$OUT" | wc -l); last=$(printf '%s\n' "$OUT" | tail -1)
  SELF_JOBS=3 self_run "$CHEAP"; expect_rc 0; [ -z "$ERR" ] || bad "stderr: $ERR"
  [ "$(verdict_set)" = "$set" ] || bad "라벨 집합이 '$set' 이어야 하는데 '$(verdict_set)'"
  expect_last "$last"
  [ "$(printf '%s\n' "$OUT" | wc -l)" = "$lines" ] || bad "줄 수가 $lines 여야 한다: $OUT"
}
t_harness_jobs_values() { # 0, 글자, 음수는 exit 2 와 이유, 빈 값은 1 과 같다
  local v
  for v in 0 x -1; do
    SELF_JOBS=$v self_run "$CHEAP"; expect_rc 2
    [ -z "$OUT" ] || bad "stdout 이 비어야 한다: $OUT"
    [ "$ERR" = "JOBS 는 1 이상의 정수여야 한다: '$v'" ] || bad "JOBS='$v' 의 stderr: $ERR"
  done
  SELF_JOBS='' self_run "$CHEAP"; expect_rc 0; expect_last "pass 3 fail 0"
}
t_harness_jobs_more_than_cases() { # 빈 조각이 있어도 통과한다
  SELF_JOBS=5 self_run '^mut (killed|survived)$'; expect_rc 0; [ -z "$ERR" ] || bad "stderr: $ERR"; expect_last "pass 2 fail 0"
}
t_harness_jobs_only_errors() { # 맞는 것이 없거나 ONLY 가 틀리면 차례 실행과 같은 exit code, stderr 다
  local only rc err
  for only in '^맞는-경우-없음$' '('; do
    self_run "$only"; rc=$RC err=$ERR; expect_rc 1
    SELF_JOBS=2 self_run "$only"
    expect_rc "$rc"; [ -z "$OUT" ] || bad "stdout 이 비어야 한다: $OUT"
    [ "$ERR" = "$err" ] || bad "stderr 가 차례 실행과 다르다: $(printf '%s\n' "$ERR" | tail -2)"
  done
}
expect_broken_shards() { # <stderr 에 있어야 할 글> -- probe 사본이 0 이 아닌 값과 이유로 끝난다
  mkdir -p "$ROOT/broken-tmp"
  TMPDIR=$ROOT/broken-tmp SELF_HARNESS=$PROBE_CP SELF_JOBS=2 self_run "$PROBE"
  expect_rc 1; expect_no_total; expect_err "$1"
  rm -rf "$ROOT/broken-tmp"
}
t_harness_jobs_dead_shard() { probe_harness 'kill -9 $$'; expect_broken_shards 'JOBS: 조각 0 이 끝까지 돌지 못했다(exit 137)'; }
t_harness_jobs_missed_case() { probe_harness 'SHARD_N=1000000'; expect_broken_shards 'JOBS: 고른 경우 3 개 가운데 2 개만 돌았다'; }
t_harness_jobs_term() { # 부모가 TERM 을 받으면 조각과 그 자손이 끝나고 임시 디렉터리가 남지 않는다
  local d=$ROOT/term p i pid procs
  probe_harness "timeout 30 sh -c 'echo \$\$ >> $d/pids; exec sleep 30'"
  rm -rf "$d"; jobs_start "$d" '^probe' "$PROBE_CP"; p=$!
  for i in $(seq 200); do [ "$(cat "$d/pids" 2>/dev/null | wc -l)" -ge 2 ] && break; sleep 0.05; done
  [ "$(cat "$d/pids" 2>/dev/null | wc -l)" = 2 ] || bad "두 조각이 probe 에 닿지 않았다: $(cat "$d/out")"
  kill -TERM "$p"; wait "$p"; RC=$?
  expect_rc 143
  for pid in $(cat "$d/pids" 2>/dev/null); do
    for i in $(seq 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
    ! kill -0 "$pid" 2>/dev/null || { bad "조각의 자손 $pid 이 남았다"; kill "$pid" 2>/dev/null; }
  done
  procs=$(ps -A -o args=)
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
t_harness_jobs_signals() { # 터미널의 Ctrl-C(그룹), timeout(그룹 TERM), 부모만
  local d=$ROOT/sig big
  big='mkdir "$ROOT/big" && (cd "$ROOT/big" && seq 20000 | xargs touch); '
  signal_probe "$d" "$big echo \$\$ >> $d/pids; timeout 30 sleep 30" INT group 130
  signal_probe "$d" "$big echo \$\$ >> $d/pids; timeout 30 sleep 30" TERM group 143
  signal_probe "$d" "$big echo \$\$ >> $d/pids; timeout 30 sleep 30" INT group 130 again
  signal_probe "$d" "echo \$\$ >> $d/pids; timeout 30 sleep 30" INT parent 130
  signal_probe "$d" "echo \$\$ >> $d/pids; timeout 30 sleep 30" HUP parent 129
}
t_harness_jobs_early_signal() { # 조각을 띄운 직후, 그 pid 를 적기 전에 신호가 와도 그 조각을 끝낸다
  local s=$SECONDS
  probe_harness 'sleep 30'
  sed 's/^    SHARD_PIDS\[i\]=\$!$/    [ $i = 0 ] || kill -TERM $$\n&/' "$PROBE_CP" > "$PROBE_CP.early"
  SELF_HARNESS=$PROBE_CP.early SELF_JOBS=2 self_run '^probe'
  expect_rc 143
  [ $((SECONDS - s)) -lt 20 ] || bad "조각이 끝까지 돌 때까지 기다렸다: $((SECONDS - s))초"
}
t_harness_jobs_late_writer() { # TERM 을 받고 정리하며 파일을 쓰는 자손에게 TERM 을 거듭 보내지 않는다
  local d=$ROOT/late
  signal_probe "$d" "R=\$ROOT timeout 30 sh -c 'trap \"sleep 0.3; mkdir -p \\\$R/late; echo >> $d/done; exit\" TERM; echo \$\$ >> $d/pids; sleep 30 & wait'" TERM parent 143
  [ "$(cat "$d/done" 2>/dev/null | wc -l)" = 2 ] || bad "자손이 정리를 마치지 못했다"
}
t_harness_jobs_orphan() { # 부모가 먼저 죽어 ppid 로는 닿지 않는 자손도 끝낸다
  local d=$ROOT/orphan; signal_probe "$d" "( sh -c 'echo \$\$ >> $d/pids; exec sleep 30' & ); sleep 30" TERM parent 143
}
t_harness_jobs_stubborn() { # TERM 을 무시하는 자손은 KILL 로 끝낸다. 30초를 다 기다리지 않는다
  local d=$ROOT/stubborn s=$SECONDS; signal_probe "$d" "sh -c 'trap \"\" TERM; echo \$\$ >> $d/pids; sleep 30; :'" TERM parent 143
  [ $((SECONDS - s)) -lt 25 ] || bad "KILL 하지 않고 기다렸다: $((SECONDS - s))초"
}
t_harness_jobs_fail_counted() { # 조각의 FAIL, stderr 가 부모의 판정, 출력에 든다
  probe_harness 'echo probe-err >&2; bad probe'
  SELF_HARNESS=$PROBE_CP SELF_JOBS=2 self_run '^probe a$|^mut killed$'
  expect_rc 1; expect_has 'FAIL probe a: probe'; expect_last "pass 1 fail 1"; expect_err probe-err
}
t_harness_jobs_int() { # 뒤에서 띄운 실행도 조각은 SIGINT 를 받아 mut int 를 건너뛰지 않는다
  local d=$ROOT/bg
  rm -rf "$d"; jobs_start "$d" '^mut int$' "${BASH_SOURCE[0]}"
  wait $!; RC=$?; OUT=$(cat "$d/out")
  expect_rc 0; expect_has 'PASS mut int'; expect_not 'SKIP INT'
}
t_harness_jobs_inner_env() { # 바깥의 JOBS, 조각 번호는 안쪽 실행에 새지 않는다
  JOBS=x self_run '^mut killed$'; expect_rc 0; expect_last "pass 1 fail 0"
  probe_harness 'bad probe'; OUT=$(env -u JOBS HARNESS_INNER=1 HARNESS_SHARD="9 0 1 /dev/null" ONLY='^probe a$' bash "$PROBE_CP"; echo "rc=$?"); expect_last 'rc=1'; expect_has 'pass 0 fail 1'
  JOBS=x t_missing_case_fn
}

# ---- 옵션 값
# <스크립트> [앞 인자...] 뒤에 값을 받는 옵션을 마지막 인자로 준다. 새 옵션을 더하면 여기에도 더한다.
expect_value_required() { # <옵션들> <스크립트> [앞 인자...]
  local opts=$1 opt s; shift; s=$1; shift
  for opt in $opts; do
    ( cd "$T/repo" && timeout 5 bash "$SCRIPTS/$s" "$@" "$opt" ) >"$T/so" 2>"$T/se"; RC=$?; OUT=$(cat "$T/so"); ERR=$(cat "$T/se")
    [ "$RC" = 2 ] || bad "$s $opt: exit 2 이어야 하는데 $RC (err: $ERR)"
    case $ERR in *"$opt"*) ;; *) bad "$s $opt: stderr 에 옵션 이름이 없다: $ERR" ;; esac
  done
}
t_value_missing() { # 값을 받는 옵션에 값이 없으면 그 이름을 든 오류로 exit 2 다(끝나지 않는 일이 없다)
  setup_repo
  expect_value_required '--repo --map --query --me' frontier.sh
  expect_value_required '--map' frontier.sh --repo a/b
  expect_value_required '--repo --map --query --labels' preflight.sh
  expect_value_required '--file --from --to --from-file --to-file --list --dir --fail --logs' mutate.sh
  expect_value_required '--repo --agent --path --idle-min --after --interval --check-min' in-flight.sh
  expect_value_required '--repo --interval --timeout --other --since' wait-prs.sh
  expect_value_required '--repo --pr --sha --issue --evidence --base --via --method --close-stack --check --pre-merge --push-env' land.sh
  expect_value_required '--repo --pr --worktree --base --sha --closes --forbid-trailer --require-trailer --forbid-path --ci-expect --ci-red --revert-pair --verdict --carry --no-rewrite --may-touch' pr-check.sh
  expect_value_required '--link --copy --file --venv' temp-tree.sh add "$T/copy" HEAD
}

t_value_empty() { # 명시한 빈 값은 값이다: mutate --to '' 는 지우는 변이, frontier --map '' / --me '' 는 안 준 것과 같다
  mut_setup; RUN_DIR=$T run mutate.sh --file "$T/f" --from 'limit=3' --to '' -- sh "$T/t.sh"
  RUN_DIR=''; expect_rc 0; expect_last "KILLED rc=1"
  setup_repo; run frontier.sh --repo o/r --map '' --query '' --me ''; expect_rc 2; expect_err "--map 과 --query"
}
CASES='land_gh land_head_moved land_conflict land_unknown_then_ok land_needs_human land_needs_human_base_policy land_not_mergeable_conflict land_merge_fail land_gh_transient land_gh_transient_limit land_gh_retry_mergeable land_gh_rounds_arg land_gh_head_modified land_loop_head_modified land_method_squash land_method_explicit land_method_disallowed land_method_merge land_method_unreadable
land_tidy_fork_unrelated land_tidy_fork_same_tip land_tidy_fork_base_name land_tidy_fork_behind land_tidy_late_commits land_tidy_local_merge land_tidy_empty_commit land_tidy_pushurl land_tidy_loop_rebase land_tidy_loop_squash land_tidy_human_then_cleanup land_tidy_via_rewrites land_tidy_push_in_merge land_tidy_behind_missing land_tidy_head_unfetchable land_tidy_remote_gone land_tidy_suffix_ref land_tidy_reused_name land_tidy_stack_low_ahead land_tidy_dirty_saved land_tidy_dirty_ignored land_tidy_dirty_nested_repo land_tidy_dirty_submodule land_tidy_dirty_unreadable land_tidy_dirty_broken_index land_tidy_gone_dir land_tidy_dirty_keep land_tidy_same_patch_indent land_tidy_same_patch_moved land_tidy_same_patch_twice land_tidy_same_patch_unsaved land_tidy_same_patch_dirty land_tidy_dirty_racy land_tidy_dirty_staged_only land_tidy_dirty_all_staged land_tidy_dirty_conflict land_tidy_dirty_sparse land_tidy_gone_dir_left land_tidy_unfinished land_tidy_squash_autostash land_tidy_submodule_rebase land_tidy_local_race land_tidy_remote_race land_tidy_remote_refuses land_tidy_main_tree land_tidy_current_tree land_tidy_bare land_tidy_caller_env land_tidy_stack_fork land_tidy_two_pushurls land_tidy_head_unread land_tidy_dirty_unstaged land_tidy_submodule_names land_tidy_submodule_untracked land_tidy_tracked_nested land_tidy_submodule_unfinished land_tidy_hidden_submodule land_tidy_hidden_submodule_dirty land_tidy_hidden_submodule_commit land_tidy_clean_submodule land_tidy_unpushed_submodule land_tidy_submodule_side_commits land_tidy_submodule_local_tag land_tidy_submodule_gone land_tidy_submodule_unpopulated land_tidy_submodule_hidden_untracked land_tidy_submodule_worktree land_tidy_submodule_in_place land_tidy_hidden_untracked
land_via land_via_fails land_via_not_merged land_stack land_keep land_cleanup land_args
land_repo_mismatch_cleanup land_repo_mismatch_landing land_repo_mismatch_renamed land_repo_mismatch_upstream land_repo_mismatch_fork_renamed land_repo_mismatch_gh_fails land_repo_mismatch_remote_gh_fails land_repo_mismatch_upper_host
land_loop_retry land_loop_transient land_loop_check_fails land_loop_conflict land_loop_rebase_fails land_loop_base_fail_hook_error land_loop_base_fail_first_error land_loop_base_fail_no_cause land_loop_patch land_loop_rounds land_loop_push_env land_loop_needs_human land_loop_args land_loop_lease land_loop_merged_keeps_tip land_loop_transient_counts land_loop_delete_no_env land_loop_merge_commit land_loop_premerge_bad land_loop_rounds_arg land_loop_env land_loop_conflicting land_loop_term_on_push land_loop_term_on_poll land_loop_term_in_merge
land_loop_undo_round2 land_loop_undo_round1_noise land_loop_restore_lease land_loop_tip_unseen land_loop_move_other_msg land_loop_merge_commit_no_rebase
land_loop_base land_loop_unknown land_loop_base_rewound land_loop_patch_count land_loop_hn_nopush
land_loop_squash_catchup land_loop_squash_ancestor land_loop_squash_absorbed land_loop_squash_conflict land_loop_squash_retry
land_loop_squash_no_verify land_loop_squash_signatures land_loop_squash_merge_fails land_loop_squash_context
check_ok check_fails check_forbid_rename check_closes_body check_closes_long_body check_unknown check_args check_draft_ok check_draft_ready check_draft_unreadable
check_verdict_ok check_verdict_short_sha check_verdict_old_sha check_verdict_no_placeholder check_verdict_newline check_verdict_labels
check_carry_same_tree check_carry_allowed check_carry_outside check_carry_rebased check_carry_bad_sha
check_carry_ref check_carry_wide_ere check_carry_bad_ere check_carry_rename check_carry_nonascii check_carry_two
check_ci_off check_ci_pass check_ci_skipped check_ci_fail check_ci_running check_ci_no_result check_ci_unknown check_ci_rerun_dedup check_ci_event_dedup check_ci_status_dedup check_ci_status_two_contexts check_ci_status_context
check_ci_empty check_ci_priority check_ci_expect check_ci_args check_ci_wait check_ci_wait_head_moved check_ci_wait_head_unreadable check_ci_query
check_ci_red_ok check_ci_red_pass check_ci_red_unusable check_ci_red_ancestor check_ci_red_not_first check_ci_red_base_tip check_ci_red_colon check_ci_red_args check_ci_red_wait
check_revert_pair_ok check_revert_pair_differs check_revert_pair_unusable
check_history_kept check_history_rewritten check_history_args check_trailer_ok check_trailer_missing check_trailer_merge check_trailer_args tree_roundtrip tree_refuses tree_many_worktrees
tree_link_editable tree_link_uv_venv tree_link_plain_venv tree_venv tree_venv_order tree_venv_no_uv tree_venv_sync_fails tree_venv_linked_venv tree_venv_linked_venv_subdir tree_venv_root tree_venv_sibling tree_venv_missing_dir tree_venv_linked_dir tree_rollback
tree_relocate_moves tree_relocate_old tree_relocate_k tree_relocate_refuses tree_relocate_rollback tree_relocate_submodule tree_relocate_tag tree_relocate_config tree_relocate_staged tree_relocate_overlap
mut_killed mut_survived mut_baseline_red mut_not_unique mut_literal mut_pyc_stale mut_pyc_false_killed mut_pyc_env mut_pyc_stem mut_term mut_int mut_dash_path mut_save_mktemp mut_save_cp mut_restore_cp mut_restore_dir mut_restore_linked mut_restore_followed mut_restore_reused_inode mut_restore_unicode mut_restore_cmp mut_file_id_fails mut_file_id_garbled mut_restore_unresolved mut_restore_fifo mut_restore_check_fails mut_restore_unresolved_linked mutl_restore_check_fails mut_int_baseline mut_restore_second_signal mut_hup_during_test mut_readonly mut_restore_renew
mutl_verdicts mutl_logs mutl_literal mutl_bad_list mutl_symlink mutl_bad_args mutl_log_unwritable mutl_baseline_red mutl_after_red mutl_undecided mut_undecided mutl_fail_lines mutl_parallel mutl_signals mutl_signal_baseline mutl_signal_early mutl_signal_late_child mutl_signal_orphan mutl_signal_slow_restore mutl_signal_in_cp mutl_signal_stubborn mutl_restore_hangs mutl_restore_fails mutl_worker_killed mutl_signal_leftover mutl_target_state mutl_restore_linked mutl_restore_reused_inode mutl_restore_unicode mutl_restore_cmp mutl_file_id_fails mutl_file_id_garbled mutl_restore_unresolved mutl_restore_fifo mutl_signal_in_check mutl_signal_before_test mutl_signal_rest
mutl_mtime mutl_mtime_newest mut_mtime mut_mtime_newest mut_no_hires mutl_signal_in_args mutl_path_guards mutl_pyc mutl_stdin mutl_path_aliases mutl_logs_inside mutl_work_gone mutl_hardlink mutl_nul mutl_reports mutl_signal_detached mutl_signal_stopped mutl_parent_killed mutl_signal_any_time mutl_signal_at_mkdir
frontier_map frontier_query frontier_incomplete_search frontier_no_dependency_field frontier_numeric preflight_ok preflight_missing_label preflight_label_read_failure preflight_unreadable_repo preflight_named_labels preflight_query_boundaries preflight_map_fails_before_pipeline
frontier_body_open frontier_body_closed frontier_body_mid frontier_body_linked frontier_body_union frontier_body_refs frontier_body_repo_case frontier_body_cross_repo frontier_body_prefix frontier_body_none
frontier_body_others_skip frontier_body_resolved frontier_body_fail value_missing value_empty missing_case_fn
harness_jobs_same harness_jobs_values harness_jobs_more_than_cases harness_jobs_only_errors harness_jobs_dead_shard harness_jobs_missed_case harness_jobs_term harness_jobs_signals harness_jobs_early_signal harness_jobs_late_writer harness_jobs_orphan harness_jobs_stubborn harness_jobs_fail_counted harness_jobs_int harness_jobs_inner_env'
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
    mkdir "$ROOT/shard_$i"
    env -u JOBS HARNESS_SHARD="$$ $i $JOBS_N $ROOT/shard_$i.tally" TMPDIR="$ROOT/shard_$i" perl -e 'setpgrp(0, 0); $SIG{INT}="DEFAULT"; $SIG{QUIT}="DEFAULT"; exec @ARGV' \
      "$BASH" "${BASH_SOURCE[0]}" >"$ROOT/shard_$i.out" 2>"$ROOT/shard_$i.err" &
    SHARD_PIDS[i]=$!
  done
}
collect_shards() { # <고른 경우 수> -- 조각의 출력을 조각 순서로 내고 PASS, FAIL 을 더한다. 조각이 죽었거나 돈 수가 모자라면 1
  local i rc ran p f total=0 broken=0
  for ((i = 0; i < JOBS_N; i++)); do
    wait "${SHARD_PIDS[i]}"; rc=$?
    unset "SHARD_PIDS[i]"
    cat "$ROOT/shard_$i.out"; cat "$ROOT/shard_$i.err" >&2
    if [ $rc = 0 ] && [ -f "$ROOT/shard_$i.tally" ]; then
      read -r ran p f < "$ROOT/shard_$i.tally"
      total=$((total + ran)) PASS=$((PASS + p)) FAIL=$((FAIL + f))
    else
      echo "JOBS: 조각 $i 이 끝까지 돌지 못했다(exit $rc)" >&2; broken=1
    fi
  done
  [ "$total" = "$1" ] || { echo "JOBS: 고른 경우 $1 개 가운데 $total 개만 돌았다" >&2; broken=1; }
  [ $broken = 0 ]
}

selected=()
for c in $CASES; do
  if [ -n "${ONLY:-}" ] && ! printf '%s\n' "${c//_/ }" | grep -E -- "$ONLY" >/dev/null; then continue; fi
  selected+=("$c")
done
[ ${#selected[@]} -gt 0 ] || { echo "ONLY='${ONLY:-}' 에 맞는 경우가 없다" >&2; exit 1; }
if [ -z "$SHARD_I" ] && [ "$JOBS_N" -gt 1 ]; then
  run_shards
  collect_shards ${#selected[@]} || exit 1
else
  ran=0
  for c in "${selected[@]}"; do
    shard_takes || continue
    label=${c//_/ }
    CASE=$label BAD=0 ran=$((ran + 1))
    if declare -F "t_$c" >/dev/null; then "t_$c"; else bad "t_$c 함수가 없다"; fi
    if [ $BAD = 0 ]; then PASS=$((PASS + 1)); echo "PASS $label"; else FAIL=$((FAIL + 1)); fi
  done
  if [ -n "$SHARD_I" ]; then echo "$ran $PASS $FAIL" > "$SHARD_TALLY"; exit 0; fi
fi
echo "pass $PASS fail $FAIL"
[ $FAIL = 0 ]
