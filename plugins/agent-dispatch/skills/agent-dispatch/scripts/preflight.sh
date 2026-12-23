#!/usr/bin/env bash
# preflight.sh -- 실행 전에 저장소 상태 라벨과 범위 질의를 확인한다(agent-dispatch 0단계).
#
#   preflight.sh --repo O/R (--map M | --query Q) [--labels <triage>,<agent>,<human>]
#
# 진행 라벨 셋(기본 needs-triage,ready-for-agent,ready-for-human. --labels 는 저장소의 실제 이름을 그 순서로 받는다)이
# 있는지 읽고, map 이나 query 도 실제 조회한다. 없는 라벨은 모두 모아 "저장소에 없는 label: <이름>, <이름>" 한 줄로 내고,
# 읽지 못한 것(권한, 네트워크)은 "읽지 못했다" 로 가른다. 둘 다 exit 1 이다.
# 라벨을 만들거나 이슈, agent 를 바꾸지 않는다. 0건 질의는 성공이다.
# 정상 마지막 줄은 PREFLIGHT OK O/R 다. 조회 실패는 exit 1, 인자 오류는 exit 2 다.
[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0" "$@"
set -uo pipefail

die() { echo "preflight: $*" >&2; exit 2; }
usage() { awk 'NR >= 2 { if ($0 !~ /^#/) exit; print }' "$0" | sed 's/^# \{0,1\}//'; }
need_arg() { [ $# -ge 2 ] || die "$1 에 값을 줘라"; }
repo='' map='' query='' labels=needs-triage,ready-for-agent,ready-for-human
while [ $# -gt 0 ]; do
  case $1 in
    --repo) need_arg "$@"; repo=$2; shift 2 ;;
    --map) need_arg "$@"; map=$2; shift 2 ;;
    --query) need_arg "$@"; query=$2; shift 2 ;;
    --labels) need_arg "$@"; labels=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "모르는 인자: $1" ;;
  esac
done
[[ $repo =~ ^[^/]+/[^/]+$ ]] || die "--repo 는 OWNER/REPO 다: '$repo'"
{ [ -n "$map" ] || [ -n "$query" ]; } && { [ -z "$map" ] || [ -z "$query" ]; } || die "--map 과 --query 가운데 하나만 줘라"
[ -z "$map" ] || [[ $map =~ ^[0-9]+$ ]] || die "--map 은 번호다: $map"
names=$(jq -nre --arg v "$labels" '$v | split(",") | map(gsub("^\\s+|\\s+$"; ""))
  | select(length == 3 and all(.[]; . != "") and (unique | length) == 3) | .[]') \
  || die "--labels 는 서로 다른 이름 셋이다(<triage>,<agent>,<human>): '$labels'"
err=$(mktemp) || exit 1
trap 'rm -f "$err"' EXIT
missing=''
while IFS= read -r label; do
  if ! label_json=$(gh api "repos/$repo/labels/$(jq -nr --arg v "$label" '$v | @uri')" 2>"$err" </dev/null); then
    if grep -q 'HTTP 404' "$err"; then missing+="${missing:+, }$label"; continue; fi
    cat "$err" >&2
    echo "preflight: 필요한 label '$label' 을 읽지 못했다. 저장소 읽기 권한과 연결을 확인하라" >&2; exit 1
  fi
  name=$(jq -r .name <<< "$label_json") || { echo "preflight: label '$label' 응답이 깨졌다" >&2; exit 1; }
  [ "$name" = "$label" ] || { echo "preflight: 필요한 label 응답이 repo:$repo 의 '$label' 이 아니다" >&2; exit 1; }
done <<< "$names"
if [ -n "$missing" ]; then # 읽을 수 없는 저장소의 라벨 조회도 404 다
  gh api "repos/$repo" >/dev/null || { echo "preflight: 저장소 $repo 을 읽지 못했다. 이름과 읽기 권한을 확인하라" >&2; exit 1; }
  echo "preflight: 저장소에 없는 label: $missing" >&2; exit 1
fi
D=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
if [ -n "$map" ]; then
  gh issue view "$map" --repo "$repo" --json number,state >/dev/null || { echo "preflight: map #$map 을 읽지 못했다" >&2; exit 1; }
else
  if [[ $query =~ ^[0-9]+$ ]] || [[ $query =~ ^\"[0-9]+\"$ ]]; then
    n=${query#\"}; n=${n%\"}
    gh api "repos/$repo/issues/$n" >/dev/null || { echo "preflight: 질의 이슈 #$n 을 읽지 못했다" >&2; exit 1; }
  else
    search=$(gh api -X GET --paginate search/issues -f q="repo:$repo is:issue is:open $query" -F per_page=100) || { echo "preflight: query '$query' 를 지원하지 않거나 조회하지 못했다" >&2; exit 1; }
    jq -e '.items | type == "array"' >/dev/null <<< "$search" || { echo "preflight: query '$query' 응답이 깨졌다" >&2; exit 1; }
  fi
fi
if [ -n "$map" ]; then
  "$D/frontier.sh" --repo "$repo" --map "$map"
else
  "$D/frontier.sh" --repo "$repo" --query "$query"
fi || exit $?
echo "PREFLIGHT OK $repo"
