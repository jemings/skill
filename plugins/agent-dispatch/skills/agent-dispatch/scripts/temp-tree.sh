#!/usr/bin/env bash
# temp-tree.sh -- 커밋 하나를 던져 둘 사본(detached worktree)으로 꺼내고, 끝나면 지운다(agent-dispatch 7단계, 리뷰어, 구현자).
# 검수, 변이, 수정 전 커밋의 빨강 확인처럼 남의 worktree 를 건드리지 않고 다른 커밋을 돌려야 할 때 쓴다. 저장소 안에서 돌린다.
# relocate 는 정체한 agent 의 worktree 를 새 worktree 로 옮겨, 새 agent 가 옛 agent 와 worktree 를 나누지 않게 한다.
#
#   temp-tree.sh add <경로> <커밋> [--link REL]... [--copy SRC:REL]... [--file REL=TEXT]... [--venv DIR]...
#   temp-tree.sh remove <경로>
#   temp-tree.sh relocate <옛 worktree> [--link REL]... [--copy SRC:REL]... [--file REL=TEXT]... [--venv DIR]...
#
#   --link REL       주 체크아웃의 REL(설치된 의존성: node_modules 따위)을 사본의 같은 자리에 symlink 로 건다.
#                    사본에서 시험 실행기가 의존성 없이 소리 없이 죽는 것을 막는다. Python venv 중 uv venv 와 editable
#                    설치 venv 는 거절한다(exit 2, --venv 를 쓴다): 링크한 venv 는 사본이 아니라 주 체크아웃의 코드를 돌린다
#   --copy SRC:REL   SRC(파일이나 디렉터리)를 사본의 REL 로 복사한다. symlink 를 거절하는 도구(git apply 등)가 읽을 것은 이것으로
#   --file REL=TEXT  사본의 REL 에 TEXT 한 줄을 쓴다(표식 파일)
#   --venv DIR       --link, --copy, --file 을 적용한 뒤 사본의 DIR 에서 uv sync --offline --frozen 을 돌아 사본 venv
#                    (<사본>/DIR/.venv)를 만든다. 호출자의 UV_PROJECT_ENVIRONMENT 는 넘기지 않고, uv 의 출력은 stderr 로 간다.
#                    추적되지 않는 uv.lock 은 --copy 로 넣는다. DIR 은 사본 안에 있어야 하고, --venv 를 주면 Python venv
#                    (pyvenv.cfg 가 있는 것)의 --link 는 표식과 상관없이 거절한다(exit 2): uv 는 DIR 위의 프로젝트 루트 .venv 를 쓴다
#
# add 는 마지막 줄에 사본의 절대 경로를 낸다. 경로가 이미 있으면 exit 2. 사본을 만든 뒤의 실패(링크, 복사, 파일, sync)는
# 사본을 지우고 exit 2 로 끝나므로 같은 명령을 다시 돌릴 수 있다. remove 는 --link 로 건 symlink 를 먼저 걷고
# git worktree remove --force 로 지운다(주 체크아웃이나 git 이 모르는 경로면 exit 2). 주 체크아웃은
# git worktree list 의 첫 줄이다.
# relocate 는 옛 worktree 의 커밋 안 된 변경(스테이징한 것은 스테이징된 채로, 미스테이징 변경은 작업 트리로, git add -N 한 것은 그대로)과 untracked
# 파일(.gitignore 가 거르는 것은 빼고)을 같은 브랜치의 새 worktree <옛 경로>-r<k>(k 는 그 경로가 없는 가장 작은 수)로 옮기고,
# 옵션은 새 worktree 에 적용한다(옵션 설명의 사본). 옛 worktree 는 checkout --detach 한 버릴 사본이 되고(변경은 그대로 남고, 옛 agent 가
# 깨어나 커밋해도 브랜치는 움직이지 않는다) 그 git 디렉터리의 temp-tree-relocated 에 새 경로가 적힌다. 옛 사본은 remove 로 치운다.
# 마지막 줄은 "RELOCATED <새 경로> <브랜치> <sha>". 옛 경로가 git 이 모르는 경로, 주 체크아웃, detached worktree 면 exit 2.
# 패치는 사용자의 diff, apply 설정(diff.noprefix, apply.whitespace 따위)을 타지 않고 바이트 그대로 옮긴다.
# 서브모듈의 변경(가리키는 커밋, 서브모듈 안의 변경)은 옮기지 못하므로 그런 변경이 있으면 아무것도 만들지 않고 exit 2.
# 새 worktree 를 만든 뒤의 실패는 그것을 지우고 옛 worktree 를 브랜치로 되돌린 뒤 exit 2 로 끝나므로 같은 명령을 다시 돌릴 수 있다.
# 헤더 규칙: 도움말(-h)은 2행부터 첫 비주석 줄 직전까지 낸다.
# 필요한 것: bash, git(--venv 는 uv).
[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0" "$@"
set -euo pipefail

die() { echo "temp-tree: $*" >&2; exit 2; }
usage() { awk 'NR >= 2 { if ($0 !~ /^#/) exit; print }' "$0" | sed 's/^# \{0,1\}//'; }

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1; shift
case $cmd in -h|--help) usage; exit 0 ;; add|remove|relocate) ;; *) die "add, remove, relocate 가운데 하나다: $cmd" ;; esac
main=$(git worktree list --porcelain | awk '/^worktree / && !n++ {print substr($0,10)}')
[ -n "$main" ] || die "git 저장소 안에서 돌려라"
rec() { echo "$(git -C "$1" rev-parse --absolute-git-dir)/temp-tree-links"; }  # 사본의 git 디렉터리 안 -- 작업 트리를 더럽히지 않는다
marker() { echo "$(git -C "$1" rev-parse --absolute-git-dir)/temp-tree-relocated"; }
drop_links() {
  local r rel; r=$(rec "$1"); [ -f "$r" ] || return 0
  while IFS= read -r rel; do if [ -L "$1/$rel" ]; then rm -f "$1/$rel"; fi; done < "$r"
}

# linked_worktree <경로> <동사> -- 주 체크아웃이 아닌 이 저장소의 worktree 면 그 실제 경로를 낸다
linked_worktree() {
  local w; w=$(cd "$1" 2>/dev/null && pwd -P) || die "경로가 없다: $1"
  [ "$w" != "$(cd "$main" && pwd -P)" ] || die "주 체크아웃은 $2 않는다: $w"
  git worktree list --porcelain | grep -xF "worktree $w" >/dev/null || die "git worktree 가 아니다: $w"
  echo "$w"
}

if [ "$cmd" = remove ]; then
  [ $# = 1 ] || die "remove <경로>"
  p=$(linked_worktree "$1" 지우지)
  drop_links "$p"
  git worktree remove --force "$p"
  echo "removed $p"; exit 0
fi

# changed_paths <--ignore-submodules 값> -- 옛 worktree 에서 HEAD 와 다른 경로(스테이징한 것, 작업 트리의 것)
changed_paths() {
  git -C "$old" diff-index --cached --name-only --ignore-submodules="$1" HEAD
  git -C "$old" diff-index --name-only --ignore-submodules="$1" HEAD
}
old='' branch=''
if [ "$cmd" = add ]; then
  [ $# -ge 2 ] || die "add <경로> <커밋> [옵션...]"
  path=$1 commit=$2; shift 2
  [ ! -e "$path" ] || die "경로가 이미 있다: $path"
else
  [ $# -ge 1 ] || die "relocate <옛 worktree> [옵션...]"
  old=$(linked_worktree "$1" 옮기지); shift
  ref=$(git -C "$old" symbolic-ref -q HEAD) || die "브랜치에 있지 않은 worktree 다(detached): $old"
  branch=${ref#refs/heads/}
  [ "$(changed_paths none)" = "$(changed_paths all)" ] || die "서브모듈의 변경(가리키는 커밋, 서브모듈 안의 변경)은 옮기지 않는다: $old"
  k=1; while [ -e "$old-r$k" ]; do k=$((k + 1)); done
  path=$old-r$k
fi
links=() copies=() files=() venvs=()
while [ $# -gt 0 ]; do
  case $1 in
    --link) [ -n "${2:-}" ] || die "--link 에 값을 줘라"; links+=("$2"); shift 2 ;;
    --copy) [[ ${2:-} == ?*:?* ]] || die "--copy 는 SRC:REL 이다"; copies+=("$2"); shift 2 ;;
    --file) [[ ${2:-} == ?*=* ]] || die "--file 은 REL=TEXT 다"; files+=("$2"); shift 2 ;;
    --venv) [ -n "${2:-}" ] || die "--venv 에 값을 줘라"; venvs+=("$2"); shift 2 ;;
    *) die "모르는 인자: $1" ;;
  esac
done
uv_mark='^uv = ' editable_mark='"editable": *true'
venv_link_refusal() {
  local v=$main/$1 du
  [ -f "$v/pyvenv.cfg" ] || return 0
  if grep -q "$uv_mark" "$v/pyvenv.cfg"; then echo "uv venv"; return 0; fi
  for du in "$v"/lib/*/site-packages/*.dist-info/direct_url.json; do
    if [ -f "$du" ] && grep -q "$editable_mark" "$du"; then echo "editable 설치 venv($(basename "$(dirname "$du")"))"; return 0; fi
  done
}
for rel in ${links[@]+"${links[@]}"}; do
  [ -e "$main/$rel" ] || die "주 체크아웃에 $rel 이 없다"
  why=$(venv_link_refusal "$rel")
  [ -z "$why" ] || die "--link $rel 은 $why 라 걸지 않는다(링크한 venv 는 사본이 아니라 주 체크아웃의 코드를 돌린다). --venv $(dirname "$rel") 를 쓴다"
  [ ${#venvs[@]} -eq 0 ] || [ ! -f "$main/$rel/pyvenv.cfg" ] || die "--link $rel 은 Python venv 라 --venv 와 함께 걸지 않는다(--venv 가 사본 자신의 venv 를 만든다. uv 가 링크한 venv 에 sync 하면 주 체크아웃 venv 가 바뀐다)"
done
for c in ${copies[@]+"${copies[@]}"}; do [ -e "${c%%:*}" ] || die "--copy 원본이 없다: ${c%%:*}"; done
[ ${#venvs[@]} -eq 0 ] || command -v uv >/dev/null || die "--venv 에는 uv 가 필요한데 PATH 에 없다"

p=''
rollback() {
  if [ -n "$p" ]; then
    drop_links "$p" 2>/dev/null || true
    git worktree remove --force "$p" >/dev/null 2>&1 || true
    if [ -e "$p" ]; then rm -rf -- "$p"; git worktree prune; fi
  fi
  if [ -n "$old" ]; then
    rm -f "$(marker "$old")"
    git -C "$old" checkout -q "$branch" 2>/dev/null || true
  fi
  exit 2
}
if [ "$cmd" = add ]; then
  git worktree add -q --detach "$path" "$commit"
  p=$(cd "$path" && pwd -P)
  trap rollback EXIT
else
  trap rollback EXIT
  git -C "$old" checkout -q --detach
  echo "$path" > "$(marker "$old")"
  git worktree add -q "$path" "$branch"
  p=$path
  apply_in_new() { git -C "$p" apply --allow-empty --whitespace=nowarn "$@"; }
  # git add -N 한 경로는 diff-index --cached 가 빈 새 파일로, diff-files 가 내용을 가진 새 파일로 내므로 두 패치에 함께 들면 둘째 apply 가 거절한다
  ita=() not_ita=()
  while IFS= read -r -d '' f; do
    ita+=(":(literal)$f"); not_ita+=(":(exclude,literal)$f")
  done < <(git -C "$old" diff-files --diff-filter=A --name-only -z)
  git -C "$old" diff-index --cached -p --binary HEAD -- ${not_ita[@]+"${not_ita[@]}"} | apply_in_new --index
  git -C "$old" diff-files -p --binary | apply_in_new
  [ ${#ita[@]} -eq 0 ] || git -C "$p" add -N -f -- "${ita[@]}"
  while IFS= read -r -d '' f; do
    mkdir -p "$(dirname "$p/$f")"; cp -a "$old/$f" "$p/$f"
  done < <(git -C "$old" ls-files -z --others --exclude-standard)
fi
r=$(rec "$p"); : > "$r"
for rel in ${links[@]+"${links[@]}"}; do
  mkdir -p "$(dirname "$p/$rel")"
  [ ! -e "$p/$rel" ] || die "사본에 $rel 이 이미 있다(추적되는 파일이면 --link 로 덮지 않는다)"
  ln -s "$main/$rel" "$p/$rel"; echo "$rel" >> "$r"
done
for c in ${copies[@]+"${copies[@]}"}; do
  rel=${c#*:}; mkdir -p "$(dirname "$p/$rel")"; cp -a "${c%%:*}" "$p/$rel"
done
for f in ${files[@]+"${files[@]}"}; do
  rel=${f%%=*}; mkdir -p "$(dirname "$p/$rel")"; printf '%s\n' "${f#*=}" > "$p/$rel"
done
for d in ${venvs[@]+"${venvs[@]}"}; do
  real=$(cd "$p/$d" 2>/dev/null && pwd -P) || die "사본에 --venv $d 가 없다"
  case $real/ in "$p"/*) ;; *) die "--venv $d 가 사본 밖($real)이다(--link 로 건 자리에 sync 하면 주 체크아웃이 바뀐다)" ;; esac
  ( cd "$real" && env -u UV_PROJECT_ENVIRONMENT uv sync --offline --frozen ) >&2 || die "사본의 $d 에서 uv sync 가 졌다"
done
trap - EXIT
if [ "$cmd" = add ]; then echo "$p"; else echo "RELOCATED $p $branch $(git -C "$p" rev-parse HEAD)"; fi
