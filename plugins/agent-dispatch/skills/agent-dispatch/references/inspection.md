# 검수 상세 -- 재실행 지시, 증거 (b), (c), 닫힌 예외와 재리뷰

SKILL.md 7단계에서 이어진다. 항 번호(1항, 3항 등)는 SKILL.md 7단계의 것이다.

## 1항 옵션

`--closes-body` 는 0단계 `병합` 이 squash 이고 `착륙` 이 `--via` 가 아닐 때 준다(`Closes #N` 을 PR 본문에서 찾는다).
`SHAPE FAIL` 이면 리뷰어를 띄우지 않고 그것부터 Fix/따라잡기로 돌려보낸다. stacked PR 의 아래층은 `--closes` 를 빼고
위층은 `--base <앞 층 브랜치>` 를 준다. 검수 중인 PR 은 늘 draft 다(`--draft`). 8단계의 `land.sh` 가 ready 로 바꾼 뒤
`BLOCKED` 로 돌아온 PR 이면 `gh pr ready --undo` 로 되돌리고 돈다.
0단계 `모양` 에 `CI 필수` 가 있으면 `--ci` 와 그 check 마다 `--ci-expect <check>` 를 주고, ci 줄이 `WAIT` 이면 같은 명령에
`--ci-wait` 를 붙여 `run_in_background` 로 돌린다. 0단계 `병합` 이 squash 면 `--no-rewrite <리뷰한 SHA>`(첫 검수면 구현자가
처음 보고한 SHA)를 주고, `EVIDENCE FAIL history` 면 그 라운드는 "닫힌 예외와 재리뷰" 의 예외 (i)~(iii) 없이 재리뷰한다.
ci 줄이 `RERUN` 이면 이유로 가른다. 결과 없음(취소, STALE)이면 `gh run list --repo <o>/<r> --commit <PR HEAD>` 로 그 run 을
찾아 `gh run rerun <run id>` 로 다시 돌리고 1항을 `--ci-wait` 를 붙여 다시 돈다. 건너뛴 필수 check 면 그 check 는 이 PR 에서
건너뛰어지니 0단계 `CI 필수` 에서 빼고 상태 블록을 고친 뒤 1항을 다시 돈다. 모르는 상태나 `check 가 100개를 넘는다` 면
`pr-check.sh` 가 가를 수 없으니 그 PR 을 SKILL.md 등급 절의 "사람에게 넘긴다" 대로 넘긴다.
ci 줄이 `WAIT` 이고 그 이름이 모두 `(등록 전)` 이면 `--ci-wait` 를 붙이기 전에 같은 명령을 `--ci-expect` 없이 한 번 돈다. 그
ci 줄이 `EVIDENCE OK` 나 `EVIDENCE FAIL` 이면 이 PR HEAD 에 생긴 check 가 모두 끝났는데도 그 check 가 없는 것이니 0단계 `CI 필수`
를 workflow 트리거로 다시 정해 상태 블록을 고친 뒤 1항을 다시 돈다. `WAIT` 이나 `RERUN ...: check 가 없다` 면 `--ci-wait` 를
붙인다. `--ci-wait` 가 도는 동안 이 PR 로 돌아올 때마다 같은 확인을 하고, `CI 필수` 를 다시 정하면 그 `--ci-wait` 를 `TaskStop` 한다.

## 기존 시험, check 의 실패

PR 이 건드리지 않은 기존 시험이 실패하면 `origin/<base>` 사본에서 같은
시험을 돌려, 같은 자리에서 같은 메시지로 지면 이 PR 의 걸림이 아니다(1단계대로 이슈를 낸다). PR 이 더하거나 바꾼
시험, 계약서가 정한 시험의 실패는 언제나 걸림이다.
1항의 `EVIDENCE FAIL ci` 도 같다: 진 check 마다 `git fetch origin <base>` 뒤 1항에 `--ci-red <git rev-parse origin/<base> 의 SHA>:<check>` 를 더해
`EVIDENCE OK ci-red#<k>` 면(base 끝에서도 진다) 이 PR 의 걸림이 아니고 1단계대로 이슈를 낸다. `EVIDENCE FAIL` 이면 걸림이다.
`WAIT` 이면 `--ci-wait` 를 붙여 다시 가른다.
`RERUN ci-red#<k> ...: 결과 없음` 이면 `gh run list --repo <o>/<r> --commit <그 줄의 SHA>` 로 그 run 을 찾아 `gh run rerun <run id>` 로 다시 돌리고 1항을 `--ci-wait` 를 붙여 다시 돈다.
그 밖의 `RERUN ci-red#<k>` 면 base 끝에서도 진다는 증거가 없으니 그 check 의 실패를 이 PR 의 걸림으로 본다.

## 계약 대조, 계약과 다른 점

- 4항 **계약 대조**: 할 일이 다 들어갔는가, 범위 밖 변경이 없는가, 막힌 파일을 건드리지 않았는가, 바뀐 기존 단언마다 이유가
  있는가. 구현자의 규율 보고가 계약서의 `규율:` 줄과 맞는가(보고한 바꾼 선택이 diff 의 그 자리에 있는가). 규율 보고는
  리뷰어에게 주지 않는다(리뷰어는 계약서와 코드만 본다).
- 7항 **계약과 다른 점**: 받아들인 것은 계약서에 반영한다. 범위 밖 회귀 때문에 완료 기준 하나를 채울 수 없으면 그 회귀를
  이슈로 내고, 기준을 어떻게 보는지(예: "base 와 견주어 새 실패가 없으면 충족")를 이슈 댓글로 남긴다.

## 재실행 맡기기

SKILL.md 7단계 3항 (a) 에서 이어진다.
오래 걸리는 것은 서브에이전트(`haiku`/`max`)에 맡기되
`<세션 scratchpad>/<N>-run` 을 scratch 로 정해 진행 목록 그 줄에 `재실행 scratch <경로>` 로 적고, 로그 파일을 그 안에 남기게 하고
판정 줄을 네가 직접 읽는다. 하위 에이전트의 "통과" 요약만으로 받지 않는다.
그 지시에는 아래 "재실행 지시의 기다림 규칙" 을 넣는다.

## 재실행 지시의 기다림 규칙

그 지시에는 기다림 규칙을 넣는다(implement-brief 의 `**Waiting**` 줄을 그대로 옮긴다): 긴 실행은 그 실행 자체를
`run_in_background` 로(OMP 는 bash 도구 명령 끝의 `&` 로) 띄우고, `nohup`, `setsid`, `( ... & )` 나 OMP 밖의 `&` 로 떼어
띄우지 않는다. 로그나 다른 task 출력을
폴링하는 루프를 쓰지 않는다(꼭 써야 하면 `timeout` 으로 묶고 기다리는 실행이 끝나면 루프도 끝나게 한다). 마지막이
아닌 턴을 끝내며 기다릴 때는 무엇을 기다리고 언제 끝날지 그 실행의 로그 경로와 함께 한 줄로 쓴다. 리포트 전에는 띄운
백그라운드 실행이 끝나기를 기다리거나 `TaskStop` 하고, 멈춘 것을 리포트에 적어 아무것도 남기지 않는다.

## 증거 (b), (c)

- (b) **판정 줄**: 실행기가 실행 시점에 **스스로 계산해** 찍은 40자 SHA 가 든 판정 줄. SHA 가 PR `headRefOid` 와 같고,
  줄에 계약서의 시험 id 가 들어 있고, 로그가 worktree 밖에 있어야 한다(8단계 뒷정리가 worktree 를 지운다). 에이전트가
  인자로 넘긴 SHA 를 그대로 찍는 실행기는 안 된다. 실행기 코드에서 SHA 를 계산하는 `file:line` 을 확인한다. 판정은
  1항에 `--verdict '<로그>=<판정 줄, SHA 자리는 {sha}>'` 를 더해 한다. 판정 줄 글자는 앞뒤 구분자까지 넣어 실패 줄에
  맞지 않게 고유하게 쓴다(`--verdict` 는 줄의 어디서든 고정 문자열로 찾는다. 예: `통과: {sha}` 는 `불통과: <sha>` 에도
  맞는다).
- (c) **이어 받기**: 앞 SHA 의 결과를 받는다. 그 SHA 는 결과가 실제로 생산된 SHA 여야 한다(이어 받은 결과를 다시
  이어 받지 않는다). 1항에 `--carry <그 SHA> [--may-touch '<계약서가 그 시험에 적은 이어 받기 허용 경로>']...` 를 더해
  tree diff(`git diff --no-renames --name-only <sha> HEAD`, rename 은 옛 경로와 새 경로 둘 다)로 본다. base 가
  움직였으면 형제 PR 의 변경도 그 시험의 입력이라 diff 에 든다. tree 가 같으면 받고, 다르면 diff 가 허용 경로에만 맞을
  때 받는다. 선언이 없으면 tree 가 같을 때만.

`EVIDENCE OK` 는 받고 `RERUN` 은 다시 돌린다. 라벨은 `verdict#<k> <로그>` 나 `carry#<k> <SHA 12자>` 이고 k 는 그
옵션을 준 순번이다. 이 줄들은 `SHAPE` 와 exit 를 바꾸지 않는다(증거 부족은 PR 결함이 아니라
"다시 돌려라"다).

## 증거 (d)

- (d) **CI 전용**: 계약서 시험 항목에 `CI 전용: <check>` 로 적힌 시험은 1항에 그 check 를 `CI 필수` 와 별도로
  `--ci-expect <check>` 로 더해 `EVIDENCE OK ci` 가 나오면 받는다. 그 시험의 수정 전 빨강과 변이는 "CI 전용 시험의 증명" 대로
  받는다.

## CI 전용 시험의 증명

SKILL.md 7단계 5항에서 이어진다. 로컬에서 못 도는 CI 전용 시험의 "수정 전 빨강" 은 증명 커밋 T(시험만 넣음)로, 변이는
M(그 시험이 지키는 결정을 깨는 커밋)과 R(M 을 되돌린 커밋)로 받는다. 구현자가 PR 브랜치에 하나씩 push 하고 리포트에 T, M,
R 의 40자 SHA 와 check 이름을 적는다. 1항에 `--ci-red <T>:<check>`, `--revert-pair <M>:<R>`, `--ci-red <M>:<check>`,
`--ci-red <R>:<check>` 를 더해 앞의 셋이 `EVIDENCE OK` 이고 `--ci-red <R>:<check>` 가 `EVIDENCE FAIL`(R 에서 통과하고
tree(R) == tree(M^) 이니 M^ 이 초록이다)이면 받는다. `--ci-red` 는 빨강의 이유를 보지 않으니 T 가 시험만 넣었는지는
`바뀐 경로` 와 T 의 내용을 네가 읽고 판정한다.
- 0단계 `병합` 이 커밋 보존이면 증거를 받은 뒤 Fix 로 M, R 을 빼고 T 를 고친 커밋에 접게 한다. 최종 tree 가 같으니 "닫힌
  예외와 재리뷰" 의 예외 (i) 에 든다. 증거는 착륙 기록의 `EVIDENCE` 줄로 남기고 뒤 라운드에서 같은 옵션을 다시 주지 않는다.
- 0단계 `병합` 이 squash 면 M, R 을 그대로 둔다. 그 메시지가 squash 커밋 본문에 남으므로 증명 커밋 메시지 첫 줄은
  `test(proof): ` 로 시작한다.

## 닫힌 예외와 재리뷰

다음 닫힌 예외에 들 때만 기계 재검사(1, 3, 4항과, 리뷰가 살아남았다고
한 변이를 `mutate.sh` 로 다시)로 끝낸다. 너의 "뜻이 안 바뀌었다"는 판단은 예외가 아니다. 파일 종류로도 가르지 않는다.
시험 파일, fixture, 시험이 읽는 문서(SKILL.md 를 읽는 정적 검사 등)가 바뀐 Fix 는 모두 재리뷰한다.

- (i) `git rev-parse <리뷰한 SHA>^{tree}` 와 `HEAD^{tree}` 가 같다(메시지, 이력만 바뀜). base 가 움직였으면 range-diff 가
  비어 있다.
- (ii) `리뷰한 SHA` 이후 diff 의 경로가 모두 0단계의 판정 무관 경로에 맞는다. 1항에 `--carry <리뷰한 SHA> --may-touch
  '<판정 무관 ERE>'...` 를 더해 `EVIDENCE OK carry#<k> ...` 가 나와야 한다.
- (iii) 구현자가 충돌 없이, 또는 기계적으로 풀었다고 보고한 따라잡기로, 패치가 같다. 명령은 0단계 `병합` 으로 갈린다.
  - 커밋 보존: `git log -p -U0 --reverse <mb>..<리뷰한 SHA> | git patch-id --stable` 과
    `git log -p -U0 --reverse <mb'>..HEAD | git patch-id --stable` 의 patch-id 열 목록(순서, 개수 포함)이 같다(`<mb>` 는
    `git merge-base <리뷰한 SHA> origin/<base>`, `<mb'>` 는 `git merge-base HEAD origin/<base>`). 범위에 merge 커밋이 있거나
    한쪽이 비면 예외가 아니다. `land.sh` 의 커밋 패치 판정과 같은 명령이다.
  - 합침(squash): PR 고유 diff 의 patch-id 가 같다:
    `git diff -U0 $(git merge-base <리뷰한 SHA> origin/<base>) <리뷰한 SHA> | git patch-id --stable` 과
    `git diff -U0 $(git merge-base HEAD origin/<base>) HEAD | git patch-id --stable` 의 patch-id 열이 같다. 따라잡기 merge 커밋이
    범위에 있어도 된다. 한쪽이 비면 예외가 아니다. `land.sh` 의 고유 diff 판정과 같은 명령이다.

재리뷰는 1항 `SHAPE OK` 직후(예외 (ii) 는 1항의 `--carry` 로, (i) 은 `rev-parse`, (iii) 은 patch-id 비교로 직접) 3, 4항과 **나란히** 띄운다(새
직렬 단계가 아니다). 대상은 커밋 보존이면 `리뷰한 SHA` 이후의 diff 다(base 가 움직였으면 `git range-diff`). 합침(squash)이면
`git diff <리뷰한 SHA>..HEAD` 가 아니라(따라잡기 merge 뒤에는 형제 PR 의 파일까지 끌어온다) PR 고유 diff 둘
(`git diff $(git merge-base <리뷰한 SHA> origin/<base>) <리뷰한 SHA>` 와 `git diff $(git merge-base HEAD origin/<base>) HEAD`)의
비교다(review-brief 의 재리뷰 줄). 크기는 첫 리뷰 열보다 한 칸
아래, 하한 `sonnet`/`high`. 가벼움 PR 은 처음부터 리뷰가 없으니 재리뷰도 없다.

## 판단

SKILL.md 7단계 걸림 문단 뒤에서 이어진다.

리뷰를 거듭해도 같은 지적이 남거나 새 지적이 이어지면, 남은 지적의 크기와 성격을 보고 다음 중 하나를 네가 고른다. 숫자 상한은 두지 않는다.

- 재리뷰 한 번 더.
- **기계 확인**: 남은 지적이 모두 판정 술어(이름 붙은 시험의 빨강->초록, `mutate.sh` 의 SURVIVED->KILLED, 고정 문자열 grep)로
  가를 수 있고, 그 술어를 Fix 를 보내기 **전에** 정해 둘 수 있을 때. 이 처리는 위의 닫힌 예외 (i)~(iii) 규칙보다 앞선다. Fix 뒤 그 술어와 1, 3, 4항으로 끝내고, Fix diff 가 지적의 경로에만 닿는지
  `pr-check.sh --carry <리뷰한 SHA> --may-touch '<지적 경로>'` 로 본다.
- **다음 PR 첫 할 일**: 같은 이슈에 다음 PR 이 있고 남은 지적이 완료 기준을 깨지 않을 때. 계약서의 그 PR 할 일 맨 앞에 재현,
  기대, 출처 PR 과 SHA 를 적는다. 한 번 넘긴 지적은 다시 넘기지 않는다.
- 한 칸 올림(등급 절, `references/regression.md` 의 올림 한 번 규칙, 올림을 아직 쓰지 않았을 때).
- 사람에게 넘긴다(위 처리로 풀리지 않는다고 판단했을 때).

고른 처리로 풀리지 않은 지적에는 같은 처리를 다시 고르지 않는다.

착륙한다면 착륙 기록에 `판단:` 한 줄(고른 처리, 남은 지적, 근거 재현)과 `리뷰하지 못한 범위` 를 남긴다.
