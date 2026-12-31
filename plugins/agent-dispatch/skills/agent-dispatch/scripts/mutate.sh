#!/usr/bin/env bash
# mutate.sh -- 변이를 걸고 시험을 돌린 뒤 되돌린다(agent-dispatch 적대적 리뷰, 검수). 던져 둘 사본(temp-tree.sh) 안에서 돌린다.
#
#   mutate.sh --file F --from TEXT --to TEXT [--no-baseline] -- <시험 명령...>
#   mutate.sh --file F --from-file A --to-file B [--no-baseline] -- <시험 명령...>
#   mutate.sh --list L --dir T [--dir T2]... [--fail ERE] [--logs DIR] -- <시험 명령...>
#
# 변이 하나(--file):
#   F 안에서 TEXT 가 글자 그대로 정확히 한 번 나와야 한다(0번이나 2번 이상이면 exit 2). 여러 줄이면 --from-file/--to-file.
#   먼저 변이 없이 시험을 돌려 초록인지 본다(--no-baseline 이면 건너뛴다). 빨강이면 변이가 아무것도 증명하지 못하므로 exit 2.
#   그다음 변이를 걸어 돌리고, 끝나면(중단돼도) 원래 파일로 되돌린다. mtime 은 되돌리지 않고 지금으로 한다(시각으로 다시 짓는 빌드가 변이의 산출물을 쓰지 않게).
#   출력(마지막 줄): "KILLED rc=<시험의 exit>" exit 0 / "SURVIVED" exit 1 / 오류는 stderr 에 내고 exit 2.
#   변이를 건 뒤 INT 나 TERM 으로 중단되면 되돌리고 판정 줄 없이 exit 130(INT) / 143(TERM) 으로 끝난다(중단된 실행의 판정은 증거가 아니다).
#   대상을 쓸 수 없거나 원본을 떠 두지 못하면 쓰기 전에, 되돌리지 못하면 판정 없이 exit 2 다(후자는 원본을 남기고 그 자리를 알린다. 신호로 끝나는 중이면 exit code 는 신호의 것).
#   대상이 변이를 쓴 그 파일 그대로가 아니면서(시험이 내용을 고쳤거나 다른 파일이다) 실제 자리가 바뀌었거나(대상이나 윗 디렉터리를 링크로 바꿈 등) 다른 링크가 있으면 쓰지 않고, 되돌리지 못한 것으로 다룬다(목록 모드도 같다).
#   변이 없는 실행 동안 온 INT 는 그 실행이 끝난 뒤 exit 130 이다. 변이가 걸린 동안의 HUP 은 TERM 처럼 다룬다(exit 129).
#   시험 출력은 stderr 로 흘린다.
#
# 변이 목록(--list):
#   T 는 부르는 쪽이 만든 사본이다. 변이를 목록 순서대로 T 들에 돌아가며 나누고, 한 T 안에서는 하나씩, T 끼리는 동시에 돈다.
#   시험이 포트나 이름 같은 것을 나눠 쓰면 T 를 하나만 준다. T 가 저장소의 worktree 면 .git 과 가상환경이 원본을 가리키지 않는 사본이어야 한다(cp -r 말고 temp-tree.sh).
#   시험 명령은 T 에서(cwd), stdin 없이 돌고 환경의 MUTANT_NAME, MUTANT_FILE 로 변이를 안다(변이가 없는 실행이면 빈 값). 명령에 T 의 절대 경로를 쓰면 exit 2.
#   그 검사는 --dir 에 준 글자와 T 의 논리, 실제 경로만 안다('//' 와 '/./' 는 줄여서 본다). 다른 symlink 별칭이나 '..' 로 돌아가는 경로, 스크립트 안에 적힌 경로는 보지 못한다. 그러면 모든 변이가 한 T 만 시험한다.
#   시험이 T 에 남긴 것은 다음 변이가 본다. 끝의 변이 없는 실행은 마지막 상태만 본다. 대상의 mtime 은 변이를 걸 때도 되돌릴 때도 지금으로 바뀐다(시각으로 다시 짓는 빌드가 앞 변이의 산출물을 쓰지 않게).
#   L 은 아래 블록을 이어 적은 파일이다. 표시 줄은 줄 전체가 맞아야 하고, from 과 to 의 글은 이스케이프 없이 그대로다(표시 줄과 같은 줄만 쓸 수 없다).
#   from, to 의 마지막 개행 하나는 뗀다. to 가 비면 지우는 변이다. 블록 사이에는 빈 줄만 둔다.
#
#     @@mutant <이름>                 겹치지 않고, '/' 와 탭이 없다
#     @@file <T 기준 상대 경로>       '..' 와 symlink 를 지나지 않고, hardlink 가 아니다
#     @@from
#     <글>
#     @@to
#     <글>
#     @@end
#
#   목록과 인자가 틀렸거나, 변이 없는 실행이 한 T 에서라도 빨강이면 변이를 걸지 않고 exit 2.
#   출력은 모두 끝난 뒤 목록 순서로 한 줄씩이고 마지막 줄은 "killed=K survived=S error=E" 다.
#     <이름><TAB>KILLED rc=N[<TAB><--fail 에 맞는 시험 출력의 앞 3줄, " | " 로 잇는다>]
#     <이름><TAB>SURVIVED
#     <이름><TAB>ERROR <이유>       from 이 한 번 나오지 않는다, 판정하지 못한 exit code, 진 exit code 인데 --fail 에 맞는 줄이 없다,
#                                   끝에 한 번 더 한 변이 없는 실행이 빨갛다(그 T 의 판정이 모두 ERROR)
#   exit 0 은 모두 KILLED, 1 은 SURVIVED 가 있고 ERROR 는 없음, 2 는 ERROR 가 있거나 돌리지 못함, 129/130/143 은 중단(HUP/INT/TERM, stdout 이 비어 있다).
#   시험 출력은 --logs(기본 L.logs/, T 밖이어야 한다)의 <이름>.log 에 있고(앞 실행의 것은 덮어쓴다), 변이 없는 실행은 <몇 번째 T>.before, <몇 번째 T>.after 다. 진행도 거기서 본다.
#   중단되면 자손을 끝내고(5초를 버티면 KILL) T 의 파일을 되돌린다. 되돌리지 못한 파일이 있으면 그 경로와 원본의 자리를 stderr 에 낸다.
#   부모가 먼저 죽고 제 프로세스 그룹도 떠난 자손은 찾지 못한다. mutate.sh 가 KILL 되면 T 마다 돌던 시험이 끝난 뒤 파일을 되돌리고 멈춘다(--logs 에 .work.* 가 남는다).
#
# 시험의 exit code 124~127 과 128 이상은 진 것이 아니라 판정하지 못한 것이다(끊김, 못 돌림, 신호). --file 은 이유를 stderr 에 내고 exit 2, --list 는 그 변이가 ERROR rc=N 이다.
#   변이가 언어 문법을 깨면 시험이 그 때문에 빨개진다. 명령에서 문법을 먼저 검사해 exit 125 로 알리거나, 부르는 쪽이 변이 뒤의 파일을 본다.
# 헤더 규칙: 도움말(-h)은 2행부터 첫 비주석 줄 직전까지 낸다.
# 시험은 PYTHONDONTWRITEBYTECODE=1 로 돌리고, 대상의 __pycache__/<이름>.*.pyc 를 변이를 쓴 뒤와 되돌린 뒤에 지운다(낡은 .pyc 로 거짓 판정이 나지 않게).
# 필요한 것: bash, perl. --list 는 ps, awk 도.
[ "$$" -lt 1073741824 ] || exec /usr/bin/env bash "$0" "$@"
set -uo pipefail

die() { echo "mutate: $*" >&2; exit 2; }
usage() { awk 'NR >= 2 { if ($0 !~ /^#/) exit; print }' "$0" | sed 's/^# \{0,1\}//'; }
need_arg() { [ $# -ge 2 ] || die "$1 에 값을 줘라"; }

export PYTHONDONTWRITEBYTECODE=1
renew() { # <파일> -- mtime 을 그때까지 쓰인 어떤 파일보다도 뒤로 한다. 파일 시각의 눈금은 거칠어(약 4ms) 한 번 찍으면 앞 산출물과 같을 수 있고, 같으면 make 는 다시 짓지 않는다
  # Time::HiRes 가 없는 perl(Debian 의 perl-base)이면 초가 바뀔 때까지 찍는다(1초까지)
  perl -e '
    my ($file) = @ARGV; my $first; my $fine = eval { require Time::HiRes; 1 };
    while (1) {
      utime undef, undef, $file or die "mutate: $file: $!\n";
      my $now = ($fine ? Time::HiRes::stat($file) : stat $file)[9]; $first = $now unless defined $first;
      last if $now != $first; select undef, undef, undef, 0.001;
    }' -- "$1"
}
file_id() { # <대상> -> 어느 파일인지(장치:inode:내용의 cksum:실제 경로의 hex). hex 는 PERL_UNICODE 가 글자를 바꾸지 못하게 한다. 실제 경로를 구하지 못하면 비운다
  local sum; sum=$(cksum < "$1") || return
  SUM=$sum perl -MCwd -e 'my ($file) = @ARGV; print join ":", (stat $file)[0, 1], $ENV{SUM}, unpack "H*", Cwd::realpath($file)' -- "$1"
}
in_place() { # <대상> <변이를 쓴 뒤의 file_id, 쓰지 못했으면 빈 값> -- 대상에 써도 다른 곳의 파일이 바뀌지 않는다: 변이를 쓴 그 파일이거나, 같은 자리에 있고 다른 링크가 없는 보통 파일이거나 없다
  # inode 만으로는 그 파일인지 모른다: 지운 파일의 inode 를 새 파일이 이어받는다. fifo 나 장치를 읽거나 거기 쓰면 끝나지 않는다
  SUM=$({ [ -f "$1" ] && cksum < "$1"; } 2>/dev/null) perl -MCwd -e '
    my ($file, $was) = @ARGV; exit 0 if $was eq ""; my ($id, $path) = $was =~ /^([^:]+:[^:]+:[^:]+):([0-9a-f]*)\z/ or exit 1; my @now = stat $file; my $plain = -f _;
    exit 0 if @now && "$now[0]:$now[1]:$ENV{SUM}" eq $id;
    my $at = Cwd::realpath($file); exit !(defined $at && unpack("H*", $at) eq $path && (!@now || $plain && $now[3] < 2))' -- "$1" "$2"
}
undecided() { [ "$1" -ge 124 ]; } # <exit code> -- 끊김(124), 건너뜀(125), 못 돌림(126, 127), 신호(128 이상)는 시험이 진 것이 아니다
drop_bytecode() { # <대상>
  local dir=${1%/*} base=${1##*/}
  [ "$dir" != "$1" ] || dir=.
  rm -f "$dir/__pycache__/${base%.*}".*.pyc
}

# ---- 목록 모드. T 마다 일꾼(제 프로세스 그룹의 셸) 하나가 돈다. 중단하면 $work/stop 을 만든다. 그 밖의 $work 파일: <i>.from, <i>.to, <i>.verdict 는 변이 i 의 것, <k>.backup 은 T k 에 걸려 있는 변이의 원본, <k>.spoiled 는 T k 의 판정을 모두 ERROR 로 만드는 이유다.
dirs=() names=() files=() cmd=() workers=() past_workers='' launched=0 work='' keep=0 me=''

parse_list() { # <목록> <T...> -> $work/names, $work/files(한 줄에 하나), $work/<i>.from, $work/<i>.to. T 마다 대상이 그 안의 제 파일인지도 본다
  perl -e '
    my ($work, $list, @dirs) = @ARGV; my ($want, $n, $from, $text, @names, @files, %seen) = ("mutant", 0);
    sub bad { die "mutate: 목록 $.행: $_[0]\n" }
    sub put { open my $o, ">", "$work/$_[0]" or die "mutate: $work/$_[0]: $!\n"; print $o $_[1]; close $o or die "mutate: $work/$_[0]: $!\n" }
    my %then = (
      mutant => sub { my ($name) = @_; $name =~ /\S/ or bad("이름이 비었다"); $name !~ /\0/ or bad("이름에 NUL 이 있다"); $name !~ m{[/\t]} or bad("이름에 \x27/\x27 나 탭을 쓸 수 없다: \x27$name\x27");
        $seen{$name}++ and bad("같은 이름이 두 번 나온다: \x27$name\x27"); push @names, $name; "file" },
      file => sub { my ($file) = @_; $file =~ /\S/ or bad("파일이 비었다"); $file !~ /\0/ or bad("파일에 NUL 이 있다"); $file !~ m{^/|(?:^|/)\.\.(?:/|\z)} or bad("절대 경로나 \x27..\x27 는 쓸 수 없다: \x27$file\x27"); push @files, $file; "from" },
      from => sub { $text = ""; "to" },
      to => sub { $text =~ s/\n\z//; $text ne "" or bad("from 이 비었다"); put("$n.from", $from = $text); $text = ""; "end" },
      end => sub { $text =~ s/\n\z//; $text ne $from or bad("from 과 to 가 같다"); put("$n.to", $text); $n++; "mutant" },
    );
    open my $in, "<", $list or die "mutate: $list: $!\n";
    while (my $line = <$in>) {
      (my $mark = $line) =~ s/\n\z//;
      my ($kind, $value) = $mark =~ /^\@\@(mutant|file)(?: (.*))?\z/s ? ($1, defined $2 ? $2 : "") : $mark =~ /^\@\@(from|to|end)\z/ ? ($1, "") : ("", "");
      if ($kind eq $want) { $want = $then{$kind}->($value) }
      elsif ($kind eq "" && ($want eq "to" || $want eq "end")) { $text .= $line }
      elsif ($want ne "mutant" || $mark =~ /\S/) { bad("\x27\@\@$want\x27 자리다: \x27$mark\x27") }
    }
    $want eq "mutant" or bad("\x27\@\@$want\x27 없이 끝났다");
    $n or die "mutate: 목록이 비었다: \x27$list\x27\n";
    for my $file (@files) {
      for my $dir (@dirs) {
        my $at = $dir;
        for my $part (split m{/+}, $file) { $at .= "/$part"; die "mutate: 대상이 symlink 를 지난다: \x27$dir/$file\x27\n" if -l $at }
        die "mutate: 대상이 hardlink 다(다른 곳의 파일까지 바뀐다): \x27$dir/$file\x27\n" if -f $at && (stat _)[3] > 1;
      }
    }
    put("names", join("", map { "$_\n" } @names)); put("files", join("", map { "$_\n" } @files));
  ' "$work" "$@"
}

run_test() { # <k> <로그> <변이 이름> <변이 파일>
  { (
    ! stopping || exit 143
    cd "${dirs[$1]}" || exit
    export MUTANT_NAME=$3 MUTANT_FILE=$4
    exec "${cmd[@]}"
  ) } </dev/null >"$2" 2>&1
}

mutated_text() { # <원본> <변이 i> <쓸 곳> -> from 이 나온 횟수. 한 번일 때만 쓴다
  perl -0777 -e '
    my @text = map { open my $in, "<", $_ or die "mutate: $_: $!\n"; my $all = <$in>; defined $all ? $all : "" } @ARGV[0 .. 2];
    my ($src, $from, $to) = @text; my ($n, $at, $pos) = (0, 0, -1);
    while (($pos = index($src, $from, $pos + 1)) >= 0) { $n++; $at = $pos }
    if ($n == 1) {
      substr($src, $at, length $from) = $to;
      open my $o, ">", $ARGV[3] or die "mutate: $ARGV[3]: $!\n"; print $o $src; close $o or die "mutate: $ARGV[3]: $!\n";
    }
    print $n' "$1" "$work/$2.from" "$work/$2.to" "$3"
}

verdict() { # <exit code> <로그>
  local lines
  if [ "$1" = 0 ]; then echo SURVIVED; return; fi
  if undecided "$1"; then echo "ERROR rc=$1"; return; fi
  if [ -z "$fail" ]; then echo "KILLED rc=$1"; return; fi
  if lines=$(grep -a -m 3 -E -e "$fail" "$2" | tr '\t\r' '  ' | awk '{ printf "%s%s", (NR > 1 ? " | " : ""), $0 }'); then
    printf 'KILLED rc=%s\t%s\n' "$1" "$lines"
  else
    echo "ERROR rc=$1 인데 --fail 에 맞는 줄이 없다"
  fi
}

orphaned() { # 부모가 KILL 되면 일꾼의 부모가 바뀐다. 거두지 않은 부모는 kill -0 으로 가릴 수 없다
  ! ps -A -o pid=,ppid= | awk -v me="$me" -v parent="$$" '$1 == me && $2 != parent { gone = 1 } END { exit gone }'
}
stopping() { orphaned || [ ! -d "$work" ] || [ -e "$work/stop" ]; }
insist() { "$@" || "$@"; } # <명령...> -- 중단의 TERM 은 그때 돌던 프로세스에만 가므로, 그것에 끊겼어도 두 번째는 끝까지 돈다

judge() { # <k> <i> -> 판정. 파일을 되돌리지 못했으면 1
  local target=${dirs[$1]}/${files[$2]} backup=$work/$1.backup log=$logs/${names[$2]}.log n rc='' id=''
  [ -f "$target" ] || { echo "ERROR 대상 파일이 없다"; return; }
  [ -w "$target" ] || { echo "ERROR 대상 파일을 쓸 수 없다"; return; }
  n=$(mutated_text "$target" "$2" "$work/$1.mutated") || { echo "ERROR 변이를 만들지 못했다"; return; }
  [ "$n" = 1 ] || { echo "ERROR from ${n}번"; return; }
  echo "$target" > "$work/$1.target"
  cp -p "$target" "$work/$1.copy" && mv "$work/$1.copy" "$backup" || { echo "ERROR 원본을 떠 두지 못했다"; return; }
  if cat "$work/$1.mutated" > "$target" && id=$(file_id "$target") && renew "$target"; then
    drop_bytecode "$target"
    run_test "$1" "$log" "${names[$2]}" "${files[$2]}"
    rc=$?
  fi
  insist in_place "$target" "$id" && insist cp -p "$backup" "$target" && insist renew "$target" && insist cmp -s "$backup" "$target" && insist drop_bytecode "$target" && insist rm -f "$backup" || return 1
  if [ -n "$rc" ]; then verdict "$rc" "$log"; else echo "ERROR 변이를 쓰지 못했다"; fi
}

run_before() { run_test "$1" "$logs/$(($1 + 1)).before" '' ''; }  # <k>
run_mutants() { # <k> -- 제 몫의 변이를 차례로 돌리고 변이 없는 실행으로 끝을 확인한다
  local i rc
  for ((i = $1; i < ${#names[@]}; i += ${#dirs[@]})); do
    ! stopping || return 1
    judge "$1" "$i" > "$work/$i.verdict" || return 1
  done
  run_test "$1" "$logs/$(($1 + 1)).after" '' ''
  rc=$?
  [ "$rc" = 0 ] || echo "끝의 변이 없는 실행이 빨갛다(exit $rc)" > "$work/$1.spoiled"
}
worker() { trap : HUP INT TERM; me=$(exec sh -c 'echo $PPID'); "$@"; } # <함수> <k> -- 신호에 끊기지 않고, 시험이 끝나면 파일을 되돌린 뒤 stopping 을 보고 멈춘다
start_workers() { # <함수> -- T 마다 하나씩 동시에 띄운다. set -m 은 일꾼을 제 프로세스 그룹에 넣고 SIGINT 를 무시하지 않게 한다
  local k
  past_workers="$past_workers ${workers[*]-}" workers=() launched=1
  for ((k = 0; k < ${#dirs[@]}; k++)); do
    set -m; worker "$1" "$k" 2>"$work/$k.err" & set +m
    workers[k]=$!
  done
}

resolve() { # <디렉터리> -> logical, physical. 바꾸지 못하면 1. $( ) 없이 구한다(run_list 의 trap 참고)
  local home=$PWD
  CDPATH='' cd -P -- "$1" 2>/dev/null || return 1
  physical=$PWD
  cd -- "$home" && CDPATH='' cd -L -- "$1" && logical=$PWD && cd -- "$home" || return 1
}
check_dirs() { # --dir 들을 실제 경로로 풀어 dirs 에 담는다
  local d logical physical k
  [ ${#given_dirs[@]} -gt 0 ] || die "--dir 를 줘라"
  for d in "${given_dirs[@]}"; do
    [ -n "$d" ] && [ -d "$d" ] && resolve "$d" || die "--dir 가 없다: '$d'"
    for ((k = 0; k < ${#dirs[@]}; k++)); do
      [ "${dirs[k]}" != "$physical" ] || die "같은 --dir 가 두 번 나온다: '$d'"
      case $physical/ in "${dirs[k]}"/*) die "--dir 가 다른 --dir 안에 있다: '$d'" ;; esac
      case ${dirs[k]}/ in "$physical"/*) die "--dir 가 다른 --dir 안에 있다: '${given_dirs[k]}'" ;; esac
    done
    dirs+=("$physical")
  done
}
squeeze() { # <경로나 인자> -- 이어진 '/' 와 '/./' 를 하나로 줄여 squeezed 에 담는다
  local slash=/ was=''
  squeezed=$1
  while [ "$squeezed" != "$was" ]; do was=$squeezed squeezed=${squeezed//$slash$slash/$slash}; squeezed=${squeezed//$slash.$slash/$slash}; done
}
check_command() {
  local d logical physical path arg squeezed
  for d in "${given_dirs[@]}"; do
    resolve "$d"
    case $d in /*) ;; *) d=$logical ;; esac
    for path in "$d" "$logical" "$physical"; do
      squeeze "$path/"; path=${squeezed%/}
      for arg in "${cmd[@]}"; do
        squeeze "$arg"
        case $squeezed in *"$path"|*"$path"[!A-Za-z0-9._-]*) die "시험 명령에 --dir 의 경로가 있다(명령은 사본마다 그 안에서 돈다): '$arg'" ;; esac
      done
    done
  done
}
read_list() {
  local line
  parse_list "$list" "${dirs[@]}" || exit 2
  while IFS= read -r line; do names+=("$line"); done < "$work/names"
  while IFS= read -r line; do files+=("$line"); done < "$work/files"
}
refuse_logs_inside() { # <실제 경로>
  local d
  for d in "${dirs[@]}"; do
    case $1/ in "$d"/*) die "--logs 가 --dir 안이다(사본 밖의 자리를 --logs 로 줘라): '$logs'" ;; esac
  done
}
open_work() { # --logs 를 실제 경로로 풀고 그 안에 작업 디렉터리를 만든다. 사본 안이면 만들기 전에 멈춘다
  local at=$logs logical physical
  case $at in /*) ;; *) at=$PWD/$at ;; esac
  while [ ! -d "${at:-/}" ]; do
    [ "${at##*/}" != .. ] || die "--logs 가 없는 디렉터리를 '..' 로 지난다: '$logs'"
    at=${at%/*}
  done
  resolve "${at:-/}" && refuse_logs_inside "$physical"
  mkdir -p -- "$logs" && resolve "$logs" || die "--logs 를 쓸 수 없다: '$logs'"
  refuse_logs_inside "$physical"
  logs=$physical
  work=$logs/.work.$$.$RANDOM$RANDOM
  trap '[ "$keep" = 1 ] || rm -rf "$work"' EXIT
  mkdir -m 700 "$work" || die "--logs 를 쓸 수 없다: '$logs'"
}
open_logs() { # 앞 실행의 로그를 비운다. 변이의 로그는 모두 .log 로 끝나 .before, .after 와 겹치지 않는다
  local k name
  for name in "${names[@]}"; do : > "$logs/$name.log" || die "로그를 쓸 수 없다: '$logs/$name.log'"; done
  for ((k = 1; k <= ${#dirs[@]}; k++)); do : > "$logs/$k.before" && : > "$logs/$k.after" || die "로그를 쓸 수 없다: '$logs/$k.before'"; done
}

live_descendants() { # <일꾼 pid 들> <이미 본 자손> <TERM 을 받은 것> -> "<worker|restore|test> <pid>" 줄. restore 는 신호 뒤에 일꾼이 새로 띄운 것이다
  ps -A -o pid=,ppid=,pgid=,stat= | awk -v self="$$" -v workers="$1" -v seen="$2" -v sent="$3" '
    BEGIN { n = split(workers, w, " "); for (i = 1; i <= n; i++) worker[w[i]] = 1
      n = split(seen, a, " "); for (i = 1; i <= n; i++) up[a[i]] = 1
      n = split(sent, a, " "); for (i = 1; i <= n; i++) got[a[i]] = 1 }
    { pid[NR] = $1; pp[NR] = $2; pg[NR] = $3; st[NR] = $4; if ($1 in worker && $2 != self) reused[$1] = 1 } # 끝난 일꾼의 번호를 받은 남의 프로세스
    END { for (i in w) if (!(w[i] in reused)) up[w[i]] = ours[w[i]] = 1
      do { more = 0; for (i = 1; i <= NR; i++) if (!(pid[i] in up) && (pp[i] in up || pg[i] in ours)) more = up[pid[i]] = 1 } while (more)
      do { more = 0; for (i = 1; i <= NR; i++) if (!(pid[i] in restore) && !(pid[i] in got) && !(pid[i] in ours) && (pp[i] in ours || pp[i] in restore)) more = restore[pid[i]] = 1 } while (more)
      for (i = 1; i <= NR; i++) if (pid[i] in up && st[i] !~ /^Z/) print (pid[i] in ours ? "worker" : pid[i] in restore ? "restore" : "test"), pid[i] }'
}
pids_of() { awk -v roles=" $1 " 'index(roles, " " $1 " ") { printf "%s ", $2 }'; } # <역할들>
# shellcheck disable=SC2046,SC2086  # pid 목록을 낱낱의 인자로 넘긴다
stop_workers() { # 자손이 하나도 없을 때까지 끝낸다. TERM 은 신호가 왔을 때 돌던 것에만 한 번 보낸다(되돌리는 cp 가 받으면 변이된 채 남는다). 멈춘(STOP) 것은 깨워야 TERM 을 받는다
  # 5초를 버틴 시험은 KILL 한다. 되돌리기는 15초까지 기다린다. $! 는 띄웠지만 아직 workers 에 적지 못한 일꾼이다
  local started=$SECONDS roots live seen='' sent=''
  : > "$work/stop"
  set +u; roots="$past_workers ${workers[*]} $!"; set -u
  while live=$(live_descendants "$roots" "$seen" "$sent"); [ -n "$live" ]; do
    seen="$seen $(pids_of 'restore test' <<<"$live")"
    if [ -z "$sent" ]; then sent=" $seen"; kill -TERM $seen; fi
    kill -CONT $(pids_of 'worker restore test' <<<"$live")
    if [ $((SECONDS - started)) -ge 15 ]; then kill -KILL $(pids_of 'worker restore test' <<<"$live")
    elif [ $((SECONDS - started)) -ge 5 ]; then kill -KILL $(pids_of test <<<"$live")
    fi
    sleep 0.05
  done
  wait
}
interrupted() { # <exit code>
  exec 3>&2 2>/dev/null # 신호가 거듭 오면 bash 5.2 가 run_pending_traps 경고를 낸다
  trap '' HUP INT TERM
  if [ "$launched" = 1 ]; then stop_workers; fi
  exec 2>&3 3>&-
  if [ "$launched" = 1 ]; then report_unrestored; fi
  exit "$1"
}
report_unrestored() {
  local k
  for ((k = 0; k < ${#dirs[@]}; k++)); do
    if [ ! -d "$work" ]; then echo "mutate: 작업 디렉터리가 사라졌다. 변이된 채 남았을 수 있다: '${dirs[k]}'" >&2; continue; fi
    [ -e "$work/$k.backup" ] || continue
    keep=1; echo "mutate: 변이된 채 남았을 수 있다: '$(cat "$work/$k.target")' (원본 '$work/$k.backup')" >&2
  done
}

run_list() { # <시험 명령...>
  local k i rc text spoiled=() red=0 killed=0 survived=0 error=0
  cmd=("$@")
  # 여기부터 trap '' 까지 이 셸에서 $( ) 를 쓰지 않는다: bash 5.2 는 $( ) 를 읽는 동안 온 신호의 trap 을 돌리지 못하고 잃는다
  for k in HUP:129 INT:130 TERM:143; do
    # shellcheck disable=SC2064  # exit code 를 지금 펼친다
    trap "interrupted ${k#*:}" "${k%:*}"
  done
  # trap 을 걸기 전에 자식을 띄우지 않는다: 그 자식을 기다리는 동안 이 셸에만 온 INT 를 bash 가 버린다
  grep -E -e "$fail" /dev/null 2>/dev/null
  [ $? -lt 2 ] || die "--fail 이 올바른 ERE 가 아니다: '$fail'"
  ps -A -o pid=,ppid=,pgid=,stat= >/dev/null 2>&1 || die "ps 를 쓸 수 없다(중단할 때 자손을 찾는다)"
  check_dirs
  check_command
  open_work
  read_list
  open_logs

  start_workers run_before
  for k in "${!workers[@]}"; do
    wait "${workers[k]}" 2>/dev/null; rc=$?
    [ "$rc" = 0 ] || { echo "mutate: 변이 없는 실행이 빨갛다(exit $rc) -- 변이가 아무것도 증명하지 못한다: '${dirs[k]}' (로그 '$logs/$((k + 1)).before')" >&2; red=1; }
  done
  [ "$red" = 0 ] || exit 2
  start_workers run_mutants
  for k in "${!workers[@]}"; do
    wait "${workers[k]}" 2>/dev/null; rc=$?
    cat "$work/$k.err" >&2
    spoiled[k]=''
    if [ "$rc" != 0 ]; then spoiled[k]="이 사본을 끝까지 돌리지 못했다(exit $rc)"
    elif [ -e "$work/$k.spoiled" ]; then IFS= read -r "spoiled[k]" < "$work/$k.spoiled"; fi
  done
  trap '' HUP INT TERM
  report_unrestored
  for ((i = 0; i < ${#names[@]}; i++)); do
    k=$((i % ${#dirs[@]}))
    if [ -n "${spoiled[k]}" ]; then text="ERROR ${spoiled[k]}"
    elif [ -s "$work/$i.verdict" ]; then text=$(cat "$work/$i.verdict")
    else text='ERROR 판정 파일이 사라졌다'; echo "mutate: 판정 파일이 사라졌다: '${dirs[k]}'" >&2; fi
    case $text in KILLED*) killed=$((killed + 1)) ;; SURVIVED) survived=$((survived + 1)) ;; *) error=$((error + 1)) ;; esac
    printf '%s\t%s\n' "${names[i]}" "$text"
  done
  echo "killed=$killed survived=$survived error=$error"
  [ "$error" = 0 ] || exit 2
  [ "$survived" = 0 ] || exit 1
  exit 0
}

file='' from='' to='' have_from=0 have_to=0 baseline=1
have_list=0 list='' logs='' fail='' given_dirs=() single_opt='' list_opt=''
while [ $# -gt 0 ]; do
  case $1 in
    --file) single_opt=$1; need_arg "$@"; file=$2; shift 2 ;;
    --from) single_opt=$1; need_arg "$@"; from=$2; have_from=1; shift 2 ;;
    --to) single_opt=$1; need_arg "$@"; to=$2; have_to=1; shift 2 ;;
    --from-file) single_opt=$1; [ -f "${2:-}" ] || die "--from-file 이 없다"; from=$(cat "$2"; printf x); from=${from%x}; have_from=1; shift 2 ;;
    --to-file) single_opt=$1; [ -f "${2:-}" ] || die "--to-file 이 없다"; to=$(cat "$2"; printf x); to=${to%x}; have_to=1; shift 2 ;;
    --no-baseline) single_opt=$1; baseline=0; shift ;;
    --list) need_arg "$@"; have_list=1; list=$2; shift 2 ;;
    --dir) list_opt=$1; need_arg "$@"; given_dirs+=("$2"); shift 2 ;;
    --logs) list_opt=$1; need_arg "$@"; [ -n "$2" ] || die "--logs 가 빈 값이다"; logs=$2; shift 2 ;;
    --fail) list_opt=$1; need_arg "$@"; [ -n "$2" ] || die "--fail 이 빈 값이다"; fail=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) die "모르는 인자: $1" ;;
  esac
done
if [ "$have_list" = 1 ]; then
  [ -z "$single_opt" ] || die "$single_opt 는 --list 와 함께 쓸 수 없다"
  [ -f "$list" ] || die "--list 가 없다: '$list'"
  [ $# -gt 0 ] || die "-- 뒤에 시험 명령을 줘라"
  : "${logs:=$list.logs}"
  run_list "$@"
  exit 2
fi
[ -z "$list_opt" ] || die "$list_opt 는 --list 와 함께 쓴다"

case $file in -*) file=./$file ;; esac
[ -f "$file" ] || die "--file 이 없다: '$file'"
[ -w "$file" ] || die "--file 을 쓸 수 없다: '$file'"
[ "$have_from" = 1 ] && [ -n "$from" ] || die "--from(또는 --from-file)을 줘라"
[ "$have_to" = 1 ] || die "--to(또는 --to-file)를 줘라"
[ "$from" != "$to" ] || die "--from 과 --to 가 같다"
[ $# -gt 0 ] || die "-- 뒤에 시험 명령을 줘라"

leave() { trap '' HUP INT TERM; exit "$1"; } # 되돌리는 동안 또 온 신호가 cp 를 끊지 않게 한다
trap 'leave 130' INT # 변이 없는 실행을 기다리는 동안 이 셸에만 온 INT 도 버리지 않는다
n=$(FROM=$from perl -0777 -ne '$c = () = /\Q$ENV{FROM}\E/g; print $c' "$file") || die "perl 이 실패했다"
[ "$n" = 1 ] || die "$file 에서 --from 이 $n 번 나온다(정확히 한 번이어야 한다)"

if [ "$baseline" = 1 ]; then
  "$@" >&2 || die "변이 전 시험이 이미 빨갛다(exit $?) -- 변이가 아무것도 증명하지 못한다"
fi

backup='' id=''
restore() { # 되돌리지 못하면 원본을 남기고 알린다
  [ -n "$backup" ] || return 0
  if in_place "$file" "$id" && cp -p "$backup" "$file" && renew "$file" && cmp -s "$backup" "$file"; then
    drop_bytecode "$file"; local saved=$backup; backup=''; rm -f "$saved"; return 0
  fi
  echo "mutate: 변이된 채 남았을 수 있다: '$file' (원본 '$backup')" >&2; backup=''; return 1
}
saved=$(mktemp) || die "원본을 떠 두지 못했다"
cp -p "$file" "$saved" || { rm -f "$saved"; die "원본을 떠 두지 못했다"; }
trap 'trap "" HUP INT TERM; restore' EXIT
trap 'leave 143' TERM
trap 'leave 129' HUP # trap 이 없으면 시험이 도는 동안 되돌리고, 신호가 이어지면 bash 가 되돌리다 멈춘다
backup=$saved
FROM=$from TO=$to perl -0777 -pe 's/\Q$ENV{FROM}\E/$ENV{TO}/' "$backup" > "$file" || die "변이를 쓰지 못했다"
cmp -s "$backup" "$file" && die "변이가 파일을 바꾸지 않았다"
id=$(file_id "$file") && renew "$file" || die "변이를 쓰지 못했다"
drop_bytecode "$file"

"$@" >&2
rc=$?
restore || exit 2
undecided "$rc" && die "시험이 진 것이 아니라 판정하지 못했다(exit $rc)"
if [ "$rc" != 0 ]; then echo "KILLED rc=$rc"; exit 0; fi
echo "SURVIVED"; exit 1
