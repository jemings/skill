# 0단계 값 -- 라벨, 모양 규칙, 사본 준비, 멈춤, OpenCode 의 자기 세션 id

SKILL.md 0단계에서 라벨을 확인하고 모양 규칙, 사본 준비, 멈춤 값을 정할 때 읽는다. 정한 값은 상태 블록의 `모양`, `사본` 칸과 `멈춤` 줄에 적는다.

## 라벨과 범위 질의 준비

범위와 저장소가 정해지면 claim, 이슈, 라벨, agent 를 만들기 전에 읽기 전용 준비 확인을 한다. `--labels` 에는 저장소 문서가 정한 실제
라벨 이름 셋을 준다. 없으면 뺀다(기본 이름으로 확인한다).

```sh
bash "${CLAUDE_SKILL_DIR}/scripts/preflight.sh" --repo <owner>/<repo> (--map <M> | --query '<조건>') [--labels <triage>,<agent>,<human>]
```

- 마지막 줄이 `PREFLIGHT OK` 면 진행한다.
- `저장소에 없는 label: <이름>, ...` 이 나오면 어떤 쓰기도 하기 전에 `AskUserQuestion` 으로 그 이름을 들어 묻는다: 만든다 / 이미 있는 다른
  라벨을 쓴다 / 멈춘다. `판단 위임` 중에도 묻는다. 사람의 답 없이 라벨을 만들지 않는다. "만든다" 면 `gh label create <이름> --repo <owner>/<repo>` 로
  만들고, "다른 라벨" 이면 그 이름을 `--labels` 로 주고 상태 블록의 `라벨` 에 적는다. 그다음 준비 확인을 다시 돌려 `PREFLIGHT OK` 를 본다.
- `읽지 못했다`(권한, 네트워크), 없는 map, 지원하지 않는 query 는 보고하고 그 플로우를 중단한다.

숫자 및 따옴표를 붙인 숫자 query는 direct issue 조회로 검증하며, 일반 검색의 0건은 실패로 오인하지 않는다.

## OpenCode 의 자기 세션 id

하네스가 OpenCode 이고 `OPENCODE_SESSION_ID` 가 비었으면(`printenv OPENCODE_SESSION_ID` 가 아무것도 내지 않으면)
`references/harnesses.md` 의 "OpenCode 에서 in-flight.sh 판정을 읽는다" 대로 자기 세션 id 를 사람에게 물어 상태 블록에 적는다.

## 멈춤

사람이 이번 실행을 계약까지만 하라고 하면 `계약`, 아니면 `없음` 이다. `계약` 이면 1단계와 5단계가 `references/contract.md` 의 "인계" 대로 한다.

## 모양 규칙, 사본 준비

- **모양 규칙**: 규칙이 막는 커밋 trailer, 브랜치에서 고치면 안 되는 경로(버전, CHANGELOG 등)를 `pr-check.sh` 의
  `--forbid-trailer`/`--forbid-path` 로 옮긴다. 규칙이 요구하는 커밋 trailer 는 `--require-trailer` 로 옮긴다.
  **CI 필수**: 대상이 0단계 base 인 PR 에 언제나 도는 check 의 이름 목록을 workflow 트리거와 job `if:` 를 읽어 정하고, 없으면
  `없음` 이다(경로 필터로 안 도는 workflow, draft 에서 건너뛰는 job 은 넣지 않는다). 7단계 1항이 `--ci --ci-expect` 로 준다.
  **판정 무관 경로**(어떤 시험도 읽지 않는 경로: version 파일, CHANGELOG
  등)를 ERE 목록으로 정한다. `references/inspection.md` 의 재리뷰 예외 (ii) 가 `--may-touch` 로 쓴다. 시험이 읽는 문서(SKILL.md 를 읽는
  정적 검사, 모든 파일을 읽는 문자 검사 등)는 넣지 않는다.
- **사본 준비**: 시험을 돌리려면 사본에 걸어야 하는 설치물(`node_modules` 등)을 `temp-tree.sh --link` 목록으로,
  저장소 밖에서 가져와야 하는 것을 `--copy` 로, uv 프로젝트(`uv.lock` 이 있는 디렉터리)마다 사본 venv 를 `--venv <그 디렉터리>`
  로 정한다. Python venv 는 `--link` 하지 않는다(링크한 venv 는 사본이 아니라 주 체크아웃의 코드를 돌린다).
