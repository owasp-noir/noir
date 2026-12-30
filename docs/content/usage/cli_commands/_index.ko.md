+++
title = "CLI 명령어"
description = "Noir CLI 명령어와 옵션, 사용 예시를 정리한 문서입니다."
weight = 1
sort_by = "weight"

+++

{% mascot(mood="dev") %}
v1.0부터는 `noir` 뒤에 동사를 붙이면 돼. 스캔하려면 `scan`을 붙이는 식이야.
{% end %}

핵심 명령은 `scan`이고,
여기에 질의 명령(`trace`, `reach`, `query`)과 네임스페이스(`list`, `cache`, `config`, `rules`)가
붙습니다.

```
noir <command> [arguments] [flags]
```

## 빠른 참조

**스캔**

| 명령어                  | 설명                                                   |
|------------------------|--------------------------------------------------------|
| `noir scan PATHS...`   | 하나 이상의 코드베이스에서 엔드포인트 탐지              |

**질의**

| 명령어                  | 설명                                                   |
|------------------------|--------------------------------------------------------|
| `noir trace "<METHOD> <URL>"` | 요청을 라우트·가드·파라미터·싱크로 매핑          |
| `noir reach FILE[:LINE]` | 소스 파일에 닿는 엔드포인트 목록                      |
| `noir query [FILTERS]` | AND 조건 필터로 공격 표면 검색                          |
| `noir check --policy FILE PATHS...` | [API 정책](@/usage/policies/index.ko.md) |
| `noir compare PATH --spec FILE` | 구현과 OpenAPI의 요청 필드 비교 |
| `noir diff BEFORE.json AFTER.json` | [저장된 JSON 리포트 두 개 비교](@/usage/more_features/diff/index.ko.md#저장된-리포트-비교하기) |
| `noir tui --from FILE` | 저장된 JSON 리포트를 터미널에서 열기 |

**관리**

| 명령어                  | 설명                                                   |
|------------------------|--------------------------------------------------------|
| `noir list techs`      | 지원하는 언어, 프레임워크, 분석기 목록                  |
| `noir list taggers`    | 기본 태거와 프레임워크별 태거 목록                      |
| `noir list formats`    | 지원하는 출력 형식 목록                                 |
| `noir cache info`      | LLM 캐시 디렉터리, 항목 수, 크기 표시                   |
| `noir cache clear`     | 캐시된 AI 응답 전체 삭제                                |
| `noir cache purge <days>` | N일보다 오래된 캐시 항목 삭제                         |
| `noir doctor`          | 로컬 설치 상태와 설정, 캐시 점검                        |
| `noir config show`     | 현재 사용 중인 설정 파일 출력                           |
| `noir config edit`     | `$VISUAL` / `$EDITOR`로 설정 파일 열기                  |
| `noir config init`     | 기본 설정 파일 생성 (여러 번 실행해도 안전)             |
| `noir config path`     | 설정 파일 경로 출력                                     |
| `noir rules list`      | 규칙 경로에 설치된 규칙 파일 목록                           |
| `noir rules update`    | 최신 패시브 스캔 규칙을 clone 또는 pull                   |
| `noir rules path`      | 설정된 규칙 디렉터리 출력                                 |

**유틸리티**

| 명령어                  | 설명                                                   |
|------------------------|--------------------------------------------------------|
| `noir completion zsh`  | Zsh / Bash / Fish / Elvish 자동완성 스크립트 생성       |
| `noir version`         | 버전 출력 (`--verbose`를 붙이면 빌드 정보 추가)         |
| `noir explain <topic>` | 옵션이나 주제의 설명과 예시 출력                        |
| `noir help [command]`  | 전체 도움말 또는 명령어별 도움말                        |

## Scan

`noir scan`은 하나 이상의 코드베이스를 훑으면서 탐지된 기술마다
분석기를 실행합니다. 필요하면 패시브 스캔도 함께 돌리고, 지정한 출력 형식으로
엔드포인트를 출력합니다.

```bash
# 단일 코드베이스 스캔
noir scan ./app

# 한 번에 여러 코드베이스 스캔
noir scan ./api ./worker ./jobs

# JSON으로 파일 저장 + 패시브 스캔
noir scan ./app -P -f json -o endpoints.json

# AI 컨텍스트 전체 + plain 출력에 path/techs/callee 포함
noir scan ./app --include path,techs,callee --ai-context
```

경로를 인자로 바로 넘기든 `-b PATH`를 반복하든 동작은 같습니다.

> 여러 코드베이스는 나란히 있는 형제 루트로 넘기세요(`noir scan ./api ./worker`
> 또는 `-b` 반복). 이것이 지원하는 모노레포 형태입니다. 중첩되거나 겹치는
> 루트(예: `noir scan /repo /repo/sub`)에서는 라우트 정의와 사용처가 서로
> 다른 루트로 잡힐 수 있어서, 베이스를 넘나드는 경로 prefix를 합치지 않습니다.

### Scan 플래그

`noir scan -h`는 플래그를 아래 섹션으로 나눠 보여줍니다. 섹션마다
자세한 설명이 있는 페이지가 따로 있습니다.

| 섹션 | 플래그 | 자세히 |
|------|--------|--------|
| BASE | `-b/--base-path`, `-u/--url` | [첫 번째 스캔](@/get_started/running/index.ko.md) |
| OUTPUT | `-f/--format`, `-o/--output`, `--pvalue`, `--status-codes`, `--exclude-codes`, `--exclude-path`, `--include`, `--ai-context`, `--no-color`, `--no-spinner`, `--no-log`, `--strict` | [출력 형식](@/usage/output_formats/_index.ko.md), [AI 컨텍스트 커버리지](@/usage/supported/ai_context_coverage/index.ko.md) |
| PASSIVE SCAN | `-P/--passive-scan`, `--passive-scan-path`, `--passive-scan-severity`, `--passive-scan-auto-update`, `--passive-scan-no-update-check` | [패시브 스캔](@/usage/passive_scan/_index.ko.md) |
| TAGGER | `-T/--use-all-taggers`, `--use-taggers`, `--tagger-rules` | [태거](@/usage/more_features/tagger/index.ko.md) |
| PROBE | `--probe`, `--probe-via`, `--probe-header`, `--probe-match`, `--probe-skip`, `--tls-skip-verify` | [Deliver](@/usage/more_features/deliver/index.ko.md) |
| EXPORT | `--export-es`, `--export-opensearch`, `--export-webhook` | [Deliver](@/usage/more_features/deliver/index.ko.md) |
| AI Integration | `--ai-provider`, `--ai-model`, `--ai-key`, `--ai-key-file`, `--ai-temperature`, `--ai-seed`, `--ai-agent`, `--ai-agent-max-steps`, `--ai-dry-run`, `--ai-include-sensitive`, `--ai-no-optimize`, `--ai-native-tools-allowlist`, `--ai-scope`, `--ai-max-token`, `--ai-stream`, `--ai-max-requests` | [AI 제공업체](@/usage/ai_providers/_index.ko.md), [AI 기반 분석](@/get_started/ai_power/index.ko.md) |
| DIFF | `--diff-path`, `--diff-ref`, `--fail-on` | [Diff](@/usage/more_features/diff/index.ko.md) |
| TECHNOLOGIES | `-t/--techs`, `--only-techs`, `--exclude-techs` | [기술 범위 관리](@/usage/supported/tech-commands/index.ko.md) |
| CONFIG | `--config-file`, `--concurrency` | [설정 파일](@/usage/configurations/configuration_file/index.ko.md) |
| CACHE | `--cache-disable`, `--cache-clear` | 아래 [Cache](#cache) |
| DEBUG | `-d/--debug`, `--verbose`, `-h/--help` | `--verbose`는 `--include path`와 `--use-all-taggers`도 함께 켭니다 |

스캔이 성공하면 종료 코드는 `0`입니다. `--strict`를 주면 분석기가 실패했거나
파일을 건너뛰었을 때 `2`로 끝납니다. `--fail-on`을 주면 diff 스캔에서 지정한
변경 종류가 나왔을 때 `3`으로 끝납니다. 두 경우 모두 리포트는 먼저 끝까지
씁니다.

### v1의 플래그 통합

v0의 일부 플래그 묶음이 v1.0에서 더 짧은 형태로 합쳐졌습니다. 예전
형태도 v1.x 동안에는 경고 없이 그대로 동작합니다.

| v1 형식                                     | v0 형식 (계속 동작)                       |
|--------------------------------------------|-----------------------------------------|
| `--probe`                                  | `--send-req`                            |
| `--probe-via URL`                          | `--send-proxy URL`                      |
| `--probe-header VAL`                       | `--with-headers VAL`                    |
| `--probe-match VAL`                        | `--use-matchers VAL`                    |
| `--probe-skip VAL`                         | `--use-filters VAL`                     |
| `--export-es URL`                          | `--send-es URL`                         |
| `--pvalue query=FOO`                       | `--set-pvalue-query FOO`                |
| `--pvalue header=X`                        | `--set-pvalue-header X`                 |
| `--pvalue cookie=X`                        | `--set-pvalue-cookie X`                 |
| `--pvalue form=X`                          | `--set-pvalue-form X`                   |
| `--pvalue json=X`                          | `--set-pvalue-json X`                   |
| `--pvalue path=X`                          | `--set-pvalue-path X`                   |
| `--pvalue FOO` (`TYPE=` 없음)              | `--set-pvalue FOO`                      |
| `--include path,techs,callee`              | `--include-path --include-techs --include-callee` |
| `--ai-context guards,sinks`                | `--ai-context` (필터 없음, 전체 출력)   |
| `noir version --verbose`                   | `--build-info`                          |
| `noir completion zsh`                      | `--generate-completion zsh`             |
| `noir list techs`                          | `--list-techs`                          |
| `noir list taggers`                        | `--list-taggers`                        |
| `noir help`                                | `--help-all`                            |

v0의 deliver 플래그는 이제 `noir scan -h`에서 두 섹션으로 나뉩니다. **PROBE**는 발견한 엔드포인트로 HTTP 요청을 보내고, **EXPORT**는 엔드포인트 목록을 외부 저장소(Elasticsearch, OpenSearch, webhook)로 보냅니다. 전체 플래그는 [다른 도구로 결과 전송하기](@/usage/more_features/deliver/index.ko.md)를, 바뀐 이유와 v1에서 새로 생긴 export는 [v0에서 v1로 마이그레이션](@/get_started/migrate_v0_to_v1/index.ko.md)을 참고하세요.

### v1.0에서 제거된 항목

`--ollama`와 `--ollama-model`은 여러 릴리스 동안 지원 중단 상태였다가
v1.0에서 제거되었습니다. 대신 `--ai-provider ollama [--ai-model NAME]`을
쓰세요.

```bash
noir scan ./app --ai-provider ollama --ai-model llama3
```

## Trace, Reach, Query

엔드포인트를 전부 나열하는 대신 좁은 질문에 답하는 질의 명령 세 개입니다. AI 에이전트나
구체적인 질문이 있는 리뷰어에게 맞습니다. 각 명령은 `--ai-context all --include callee`가 적용된 스캔을 실행하며
`scan`의 모든 플래그를 받습니다. `--from`으로 저장된 리포트를 읽으면 스캔 한 번으로
여러 질문에 답할 수 있습니다.

```bash
noir scan ./app -f json --ai-context --include callee -o report.json   # 한 번만

noir trace "POST /api/users/42" --from report.json     # 요청 → 라우트, 가드, 파라미터, 싱크, callee
noir reach src/handlers/users.go:57 --from report.json # 파일 → 그 파일에 선언되거나 호출하는 엔드포인트
noir query --no-guard --sink any --from report.json    # 인증 없이 임의의 싱크에 닿는 라우트
```

### Trace

```bash
noir trace "<METHOD> <URL>" [paths...] [flags]
noir trace <URL> [paths...] [flags]              # 해당 경로의 모든 HTTP 메서드
```

`trace`는 실제 요청 경로를 선언된 라우트에 대응시킵니다. `/api/users/42`는
`/api/users/{id}`, `:id`, `<int:pk>`, `[id]`, `*`에 매칭됩니다. 라우터가 HEAD 요청을
자동으로 처리하는 경우 GET 라우트에도 매칭됩니다. 메서드를 생략하면 그 경로에
매칭되는 라우트를 메서드와 상관없이 나열합니다.
`noir trace "POST /api/users/42" ./app`처럼 스캔 대상 경로를 직접 전달할 수도 있습니다.

매칭되는 라우트는 가장 구체적인 것부터 전부 출력하며 `matched_by`(`exact`, `pattern`,
`wildcard`, 그리고 프록시 접두사 location이나 Go ServeMux의 `/x/` 하위 트리의 경우
`prefix`)를 함께 표시합니다. `jsonl`(기본값)과 `json`에서는 `endpoint` 아래에
전체 엔드포인트 레코드를 출력하고, 텍스트 형식(`-f text`)에서는 한 줄로 요약해
출력합니다.

매칭이 없으면 가장 가까운 라우트를 `candidates`(공통 접두사 세그먼트 수, 처음
달라지는 세그먼트의 편집 거리, 경로 길이 차이 기준 정렬)로 출력한 뒤 종료 코드 1을
반환합니다. `jsonl`과 `json`에서는 `{"query": "<label>", "match": false, "candidates": [...]}`를
출력하고, `text`에서는 `no match: <label>` 뒤에 후보를 차례로 출력합니다.
와일드카드나 접두사 라우트(`/*unmatched_route` 등)만 매칭됐을 때도 요청 경로가
오타였을 수 있으므로 매칭 결과 뒤에 후보 라우트를 함께 출력합니다.

### Reach

```bash
noir reach <FILE[:LINE]> [paths...] [flags]
```

`reach`는 Noir가 기록한 라우트 선언, 핸들러 정의, callee, 가드, 소스, 싱크,
검증기에서 `FILE`을 찾습니다. `users.go`나 `api/users.go`는 경로 접미사로
비교합니다. 절대 경로나 `./`, `../`로 시작하는 경로는 현재 디렉터리를 기준으로
파일 하나를 지정합니다. 다른 체크아웃에서 생성한 보고서에는 경로 접미사를 사용하세요.
Windows 드라이브 절대 경로(`C:/app/users.go`)와 네트워크 경로
(`\\server\share\app\users.go`)는 다른 운영체제에서 보고서를 읽을 때도 Windows의
구분자와 대소문자 규칙을 따릅니다.

근거는 `via`(`kind:name@line` 또는 `kind@line`)에 나열합니다. 그 행의 파일 밖에
있는 근거에는 경로(`@path:line`)가 붙습니다. Rails에서 액션을 상속한 경우
`dispatch`는 요청을 받는 컨트롤러 파일을, `handler`는 액션이 정의된 위치를 가리킵니다.
여러 등록이 하나의 엔드포인트로 합쳐지면, 각 등록에서 기록한 핸들러 위치도 조회합니다.
`:LINE`을 주면 근거와 행을 그 줄에서 가까운 순으로 정렬하며, 기록된 줄이 있으면
`nearest_line`을 채웁니다. 파일만 기록된 근거는 줄 번호가 있는 근거의 뒤에 옵니다.
조회는 스캔에서 기록한 위치를 사용합니다.

기록된 위치 중 `FILE`과 매칭되는 곳이 없으면 stderr에 힌트를 출력하고 종료
코드 1을 반환합니다. `:LINE`을 줬는데 그 파일의 근거에 줄 번호가 기록되어
있지 않으면 stderr에 안내 메시지를 출력합니다.

### Query

```bash
noir query [filters] [paths...] [flags]
```

`query`의 필터는 AND로 결합됩니다.

쉼표 목록으로 여러 값을 주면 OR 조건으로 매칭되는 필터:
- `--method GET,POST`: HTTP 메서드 (`--method POST`는 `ANY`로 선언된 라우트도 매칭하며, `--method ANY`는 `ANY` 라우트만 매칭)
- `--project <dir,...>`: 스캔 기준 경로에 상대적인 모노레포 프로젝트 디렉터리 (정확히 일치하거나, `*`, `?`, `[` 포함 시 글롭 매칭)
- `--tech <name,...>`: 기술 이름 (예: `go_gin`, `python_django`)
- `--tag <name,...>`: 태그 이름 (`auth`, `admin`, `login`, `payment`, `pii`, `webhook`, 등)
- `--param <name,...>`: 파라미터 이름 (헤더 파라미터는 대소문자 구분 없음)
- `--param-type <type,...>`: 파라미터 위치/유형 (`query`, `json`, `form`, `header`, `cookie`, `path`)
- `--protocol <proto,...>`: 프로토콜 (`http`, `ws`, `cli` 등)
- `--sink <kind,...|any>`: 이 유형의 싱크에 도달 (`sql`, `command_exec`, `file_io`, `outbound_http`, `template_render`, `redirect`, `mass_assignment` 등)
- `--source <kind,...|any>`: 이 유형의 소스를 읽음
- `--signal <kind,...|any>`: 파생 보안 리뷰 신호 포함 (`idor_review`, `ssrf`, `open_redirect` 등)
- `--validator <kind,...|any>`: 이 유형의 검증기 포함
- `--resolution <value,...>`: 이 값 중 하나로 표시된 주장이 하나 이상 있음 (`heuristic`, `unresolved`. [resolution](@/usage/output_formats/json/index.ko.md) 참고). 다른 값은 사용법 오류

`noir query --protocol kafka,amqp,sqs,nats,pubsub,celery,sidekiq,bullmq ./myapp`으로 메시지 소비자를 조회합니다. 메서드는 `SUBSCRIBE`이며, 대상은 `kafka:///orders`처럼 URI 경로 세그먼트 하나로 인코딩됩니다. 정적으로 확인할 수 없는 대상은 `unresolved`로 표시됩니다. 추출한 입력은 JSON 파라미터로 표시됩니다. MCP 기능은 `--protocol mcp`로 조회합니다.

| 프로토콜 | 지원하는 등록 |
| --- | --- |
| `kafka`, `amqp`, `sqs` | Spring 메시지 리스너 애너테이션 |
| `nats` | Go NATS 클라이언트의 주제 구독 |
| `pubsub` | Go Google Cloud Pub/Sub 클라이언트의 구독 수신 |
| `celery` | Python 태스크 데코레이터. URI에는 태스크 이름이 들어갑니다. |
| `sidekiq` | Ruby Sidekiq 작업 클래스의 큐와 `perform` 인자 |
| `bullmq` | JavaScript·TypeScript Worker 생성과 `job.data` 필드 접근 |

`login`, `payment`, `pii`, `webhook` 같은 용도 태그는 `-T`로 스캔한 뒤에 이렇게 골라
볼 수 있습니다.

```bash
noir scan ./myapp -T -f json -o report.json
noir query --tag webhook --from report.json
noir query --tag payment,pii --no-guard --from report.json
```

Go는 `prefix`, `handler`, `guard` 세 주장을 표시합니다. `guard: heuristic`은 모든 Go auth/authz 가드 경로가 이름, 모양, 텍스트 수준의 범위 추정에 의존한다는 뜻이며, 가드 태그에 이 표시가 없으면 적어도 하나를 따라가서 확인한 것이지 모두 확인한 것은 아닙니다. 가드 태그가 없는 엔드포인트는 표시하지 않으며, `resolution`이 없다는 것은 표시된 것이 없다는 뜻이지 모든 주장이 검증되었다는 뜻은 아닙니다.

```bash
# 어느 주장이든 heuristic인 가드 행
noir query --guard --resolution heuristic .
# heuristic 주장이 없는 가드 행
noir query --exclude resolution=heuristic --guard .
```

이 조합은 모든 주장을 대상으로 합니다. 첫 명령에는 가드를 따라가서 확인했어도 핸들러를 추정한 행이 포함되며, 두 번째 명령은 그 행을 제외합니다. `guard` 주장만 선택하는 필터는 아닙니다.

버킷별로 나올 수 있는 kind는 [AI 컨텍스트](@/usage/supported/ai_context_coverage/index.ko.md#버킷별-kind) 문서에 정리되어 있습니다.

단일 패턴을 받는 필터 (`<glob|substr>`):
- `--url <glob|substr>`: 라우트 URL
- `--path <glob|substr>`: 보고된 소스 파일 경로 (상대 글롭은 임의의 `/` 뒤에서도 매칭)
- `--handler <glob|substr>`: 핸들러 함수 이름 또는 핸들러 소스 파일 경로

불리언 스위치 (상호 배타적):
- `--guard` / `--no-guard`는 인증 가드의 존재 여부로 엔드포인트를 고릅니다. AI 컨텍스트와 기록된 접근 태그를 사용하며 저장 리포트에도 적용됩니다. 속도 제한과 CSRF 검사는 판정 범위 밖입니다.
- `--behind-gateway` / `--not-behind-gateway`: 앞에 게이트웨이 규칙이 있는지 여부 ([게이트웨이 뒤](#게이트웨이-뒤) 참고)

접근 요구 조건 (가드 태그와 그 [`requires`](@/usage/output_formats/json/index.ko.md) 필드에서 읽음):
- `--requires <atom,...>`: 엔드포인트의 요구 조건에 이 아톰 중 하나가 있음. 아톰은 `role`, `permission`, `scope`이면 `kind:value`(`role:ADMIN`, `permission:posts:write`, `scope:read:pets`. 값은 첫 번째 콜론 뒤부터 끝까지), 그 밖에는 `authenticated`, `anonymous`, `deny`, `unresolved`를 값 없이 씁니다. `unresolved`는 Noir가 읽지 못한 가드 전부에 매칭됩니다. `anonymous`는 `@PermitAll` 핸들러처럼 익명 호출자를 허용하는 선언에 매칭됩니다. 결과가 아니라 선언에 매칭되므로 같은 라우트의 다른 가드가 익명 호출자를 거부할 수 있습니다. 가드를 찾지 못한 라우트는 `--no-guard`로 찾습니다.
- `--reachable-by <principal>`: 이 값 하나를 가진 호출자가 거부되지 않음. principal은 `anonymous`, `authenticated`, `role:X`, `permission:X`, `scope:X`이고, [접근 매트릭스](@/usage/output_formats/access_matrix/index.ko.md)의 열과 같은 뜻입니다. 가드를 찾지 못한 라우트는 누구나 도달할 수 있습니다. Noir가 읽지 못한 가드 뒤의 라우트도 결과에 남으며, 그 행의 `via`에 그런 가드마다 `access_unknown`과 가드의 텍스트, 파일, 줄이 붙습니다. 이 항목이 없는 행은 확실히 도달 가능한 행입니다.

`requires`를 기록하지 않는 태거의 가드 태그도 셉니다. `auth` 태그는 "로그인 + Noir가 읽지 못한 검사"로, `authz` 태그는 Noir가 읽지 못한 검사로 읽습니다. 외부 서비스를 부르는 클라이언트 선언은 두 필터 어디에도 매칭되지 않습니다. 두 필터 모두 `--exclude`와 함께 쓸 수 있고 태그에서 접근 조건을 읽습니다. `--guard`는 AI 컨텍스트의 가드도 사용합니다. 익명 호출자를 허용하는 접근 규칙은 공개로 판단하며 다른 계층의 제한은 그대로 적용합니다.

```bash
noir query --requires role:ADMIN ./app
noir query --reachable-by anonymous --sink any ./app       # 누구나 열려 있거나, Noir가 읽지 못한 가드 뒤에 있음
noir query --reachable-by role:USER --exclude reachable-by=anonymous ./app   # 로그인한 USER가 추가로 도달하는 것
```

제외 (반복 가능):
- `--exclude <filter>=<value>`: 그 필터에 매칭되는 엔드포인트를 결과에서 뺍니다. `<filter>`는 위 필터 이름에서 대시를 뺀 것(`protocol`, `tech`, `url`, `path`, `tag`, `sink` 등)이고, `<value>`는 그 필터의 규칙을 그대로 따릅니다(쉼표 목록은 OR, `url`/`path`/`handler`는 글롭 또는 부분 문자열, 컨텍스트 유형에는 `any` 사용 가능). 어느 하나의 `--exclude`에라도 매칭되면 다른 필터와 상관없이 빠집니다.

```bash
noir query --exclude protocol=cli ./app                                     # 모든 언어의 CLI 명령 제외
noir query --exclude url='/health*' --exclude path='tests/**' --from report.json
noir query --no-guard --exclude sink=any --from report.json                 # 가드가 없고 싱크에도 닿지 않는 것
```

`--exclude-path`, `--exclude-techs`는 다릅니다. 파일이나 기술을 분석 대상에서 빼는 스캔 플래그라서 직접 스캔할 때만 쓸 수 있습니다. `--exclude`는 결과의 행만 숨기므로 `--from`과도 함께 쓸 수 있습니다.

뷰 (한 서비스를 서로 다른 출처로 대조):
- `--seen-in <view,...>`: 이 뷰에 속한 기술 중 하나가 보고한 엔드포인트
- `--not-seen-in <view,...>`: 이 뷰에 속한 기술은 하나도 보고하지 않은 엔드포인트

모든 기술은 뷰 하나에 속합니다. `code`(프레임워크 분석기, 그리고 Strapi나 Supabase처럼 스키마로 API를 만들어 서빙하는 백엔드), `spec`(OAS, RAML, gRPC, GraphQL SDL, WSDL 등), `gateway`(nginx, Ingress, Kong, Envoy, Terraform, serverless.yml 등), `traffic`(HAR, Burp, Postman, Bruno, `.http` 파일 등)입니다. 기술마다 어느 뷰인지는 `noir list techs`에 나옵니다. 두 출처가 같은 메서드와 URL을 보고하면 옵티마이저가 하나의 엔드포인트로 합치고 기여한 기술을 모두 남기는데, 뷰 필터는 그 기술 전부를 봅니다. 다른 필터처럼 쉼표 목록은 OR이지만, `--seen-in`을 반복하면 AND입니다. `--seen-in code --seen-in traffic`은 "서빙되면서 캡처나 컬렉션에도 등장하는가"라는 뜻입니다.

```bash
noir query --seen-in code --not-seen-in spec ./app        # shadow: 서빙되지만 명세에 없음
noir query --seen-in spec --not-seen-in code ./app        # zombie: 명세에는 있지만 서빙하는 코드를 못 찾음
noir query --seen-in gateway ./app                        # 게이트웨이·라우팅 규칙 자체
```

지금은 정확히 일치할 때만 대조됩니다. Noir가 흔한 파라미터 표기를 통일하므로 명세의 `/orders/{id}`와 코드의 `/orders/:id`는 합쳐지지만, 한쪽만 아는 접두사(`/orders` 앞의 `/api`)가 붙으면 따로 남습니다. 기술 정보가 아예 없는 엔드포인트(손으로 만든 리포트 등)는 두 필터 어디에도 매칭되지 않습니다.

게이트웨이 규칙은 이 대조에서 약한 쪽입니다. `--seen-in`으로는 메서드와 경로가 정확히 같을 때만 규칙이 라우트와 합쳐지는데, 접두사 규칙(`location /api`, Ingress의 `Prefix /api`)은 그 아래 라우트와 같아질 일이 없습니다. 그래서 code와 gateway를 함께 걸었을 때 결과가 비어 있어도 그 자체로는 발견이 아닙니다. `gateway`를 다른 뷰와 함께 쓰면 `query`가 stderr로 이 점을 알리고 아래 두 플래그를 안내합니다.

#### 게이트웨이 뒤

`--behind-gateway`는 앞에 게이트웨이가 있는 엔드포인트를, `--not-behind-gateway`는 나머지를 남깁니다. 게이트웨이도 그 엔드포인트를 보고했거나(정확히 합쳐진 경우로, `--seen-in gateway`와 같음), 게이트웨이 규칙이 그 경로를 포괄하면 게이트웨이 뒤에 있는 것으로 봅니다.

- exact 규칙은 끝의 슬래시까지 경로가 같은 라우트를 포괄합니다.
- nginx `location`, HAProxy `path_beg`, Istio와 Envoy의 `prefix`, Traefik `PathPrefix` 규칙은 경로의 시작 부분을 문자열로 비교합니다. `/api`는 `/apix`도 포괄하고, `/api/`는 `/api/`로 시작하는 경로를 포괄합니다.
- Ingress `Prefix`나 Envoy `path_separated_prefix` 같은 세그먼트 기준 규칙은 자기 경로와 그 아래 경로를 포괄합니다. `/api`는 `/api`와 `/api/users`를 포괄합니다. `/apix`는 범위 밖입니다. Ingress 규칙 끝의 슬래시는 무시합니다.
- 규칙의 메서드가 라우트의 메서드와 같아야 합니다. 다만 규칙이 모든 메서드(`ANY`)를 받으면 메서드를 보지 않으며, 게이트웨이 규칙은 대부분 이렇게 선언됩니다.

매치 방식은 분석기가 남긴 정보에서 읽습니다. nginx `location`, Ingress, Gateway API `HTTPRoute`, Istio, Kong, HAProxy, Apache는 경로 유형 태그를 보고, Spring Cloud Gateway, YARP, APISIX, Caddy, API Gateway(serverless.yml, CloudFormation, CDK, Terraform) 등 나머지 게이트웨이는 경로 모양(`/api/*`, `/api/**`, `{proxy+}`)을 봅니다. 재작성된 업스트림 경로 행(Ingress `rewrite-target`, Istio나 Gateway API의 rewrite)은 클라이언트 요청이 거치는 규칙이 아니므로 아무것도 포괄하지 않습니다.

Envoy는 대소문자를 구분하는 `path`, `prefix`, `path_separated_prefix`로 전달하는 규칙을 판정에 사용합니다. `:method` 조건이 있으면 정확히 일치하는 메서드만 사용합니다. 코드 라우트에 합쳐진 뒤에도 규칙의 원래 메서드를 보존합니다. 리다이렉션, 직접 응답, 업스트림 재작성 대상은 게이트웨이 뷰에 표시됩니다. 코드의 게이트웨이 판정에는 클라이언트가 만나는 전달 규칙의 지원되는 경로와 메서드 조건을 사용합니다. 각 규칙은 Envoy의 규칙 평가 순서와 별개로 판단합니다.

Caddy는 리터럴 경로와 끝에 `*`가 하나 붙은 경로를 대소문자 구분 없이 비교합니다. `/api*`는 `/apix`와 `/api`를 포괄하고, `/api/*`는 `/api/`로 시작하는 경로를 포괄합니다. 리다이렉션, `respond` 지시문, 더 복잡한 경로 패턴은 게이트웨이 뷰에 표시됩니다.

HAProxy의 exact·prefix 규칙은 스캔에 `-i`가 기록된 경우 대소문자를 구분하지 않습니다.

`/`에 걸린 catch-all prefix 규칙은 모든 라우트를 포괄하고, 실제로는 아무것도 앞에 두지 않은 정적 파일 서버인 경우도 많아서 세지 않습니다. catch-all만 포괄하는 라우트가 몇 개인지는 stderr에 그 규칙의 파일과 줄과 함께 나옵니다. `--behind-gateway`를 쓰면 각 행의 `via`에 그 행을 포괄하는 규칙(`gateway_prefix` 또는 `gateway_exact`, 규칙 경로, 파일과 줄)이 붙습니다. 가장 긴 규칙을 보여 주고, 길이가 같으면 exact 규칙을 우선합니다. 두 필터 모두 아웃바운드 클라이언트 선언과 비HTTP 진입점을 건너뜁니다. 게이트웨이가 직접 보고한 행은 `--not-behind-gateway`에 나오지 않습니다.

```bash
noir query --seen-in code --not-behind-gateway ./app      # 서빙되지만 앞에 게이트웨이 규칙이 없음
noir query --seen-in code --behind-gateway -f text ./app  # 행마다 앞에 있는 규칙을 함께 표시
```

이번 버전의 한계:
- 호스트를 보지 않습니다. nginx `server_name`이나 Ingress `host`가 달라도 모든 서비스의 라우트를 포괄합니다.
- 업스트림 대상을 보지 않습니다. 같은 저장소의 다른 서비스로 프록시하는 규칙도 셉니다.
- 경로 재작성을 적용하지 않습니다. `StripPrefix`나 경로가 붙은 `proxy_pass` 뒤에서는 서비스가 선언한 라우트가 규칙 경로 아래에 있지 않으므로 게이트웨이 뒤에 없는 것으로 나옵니다.
- regex 규칙과 implementation-specific 규칙은 읽지 않습니다. 경로 출처만 기록하는 게이트웨이에서는 정확히 합쳐진 라우트도 셉니다.
- 모노레포 프로젝트를 구분하지 않습니다. 한 프로젝트의 규칙이 다른 프로젝트의 라우트도 포괄합니다.
- Netlify 판정에 필요한 매치 방식과 동작 정보는 현재 리포트에서 생략됩니다. Traefik 접두사 판정과 Envoy 전달 규칙 판정에는 스캔이 기록한 규칙 정보가 필요합니다. 이전 리포트에는 보고된 경로의 게이트웨이 출처만 기록됩니다.
- 추가·변경·삭제를 함께 조회해도 추가·변경된 라우트에는 새 쪽 규칙을, 삭제된 라우트에는 옛 쪽 규칙을 적용합니다. `--from`은 저장된 diff의 각 버전에 기록된 규칙만 읽고 stderr에 경고를 출력합니다. 변경되지 않은 규칙까지 적용하려면 양쪽을 스캔하는 diff를 사용합니다.

패턴 매칭 규칙:
- 글롭 문자(`*`, `?`, `[`): `*`는 `/`를 넘어 매칭되고 `{id}`는 글자 그대로 비교됩니다. 글롭 문자가 없으면 부분 문자열로 매칭됩니다.
- `--param`과 `--param-type`: 같은 파라미터가 두 조건을 모두 만족해야 합니다.
- `any` 키워드: `--sink`, `--source`, `--signal`, `--validator`에서 `any`는 그 버킷이 비어 있지 않으면 매칭됩니다.
- 리포트에 없는 값을 필터에 지정하면 Noir는 실제로 찾은 값을 stderr에 경고와 함께 출력합니다. `--sink` 같은 컨텍스트 필터는 AI 컨텍스트가 없을 때 경고합니다. 가드 필터는 AI 컨텍스트와 기록된 접근 태그가 모두 없을 때 경고합니다.

#### 변경분에 대한 질의

`--diff-ref <rev>`나 `--diff-path <dir>`를 주면 `query`는 양쪽을 모두 스캔한 뒤, 변경이 건드린 엔드포인트만 놓고 필터를 적용합니다. 대상은 `noir scan --diff-ref`가 보고하는 것과 같습니다. 어떤 분류를 볼지는 `--change added,changed,removed`로 고릅니다(쉼표 목록은 OR). 기본값은 `added,changed`로, 리뷰어가 봐야 하는 새 쪽 엔드포인트입니다. `removed`를 고르면 이전 쪽 엔드포인트가 나오고, 필터도 그대로 적용됩니다.

```bash
noir query --diff-ref origin/main --no-guard --sink any .        # 추가·변경된 것 중 가드 없이 싱크에 닿는 것
noir query --diff-ref origin/main --change added --no-guard .     # 새로 생긴 라우트만
noir query --diff-path ../old --change removed .                  # 변경으로 사라진 것
```

`--from`으로 diff 리포트도 읽을 수 있어서, diff 스캔 한 번으로 여러 질문을 던질 수 있습니다.

```bash
noir scan --diff-ref origin/main --ai-context -f json -o diff.json .
noir query --from diff.json --change added --signal idor_review
```

diff 없이 `--change`를 쓰면(diff 플래그도 없고 `--from`이 일반 리포트일 때) 사용법 오류입니다. `trace`와 `reach`는 diff를 받지 않으며, diff 플래그를 넘기면 역시 사용법 오류입니다.

`--fail-on-match`를 붙이면 diff 유무와 상관없이 질의 자체가 CI 게이트가 됩니다. 한 행이라도 매칭되면 `3`(행은 그대로 출력되고, 몇 건인지는 stderr에 나옵니다), 하나도 없으면 `0`, 사용법 오류는 `2`로 끝납니다. `! noir query ...`로 종료 코드를 뒤집는 방식은 플래그 오타까지 통과로 바꿔 버리니, 대신 이 옵션을 쓰세요. `--count`와 함께 쓰면 개수를 기준으로 판단합니다. `noir scan`의 `--fail-on`은 질의 명령에서 사용법 오류로 처리됩니다. 받아 놓고 무시하면 게이트처럼 보여도 실제로는 한 번도 걸리지 않기 때문입니다.

```bash
noir query --diff-ref origin/main --no-guard --sink any --fail-on-match .
```

### 공통 플래그 및 종료 코드

세 질의 명령 모두 다음 옵션을 지원합니다:

| 플래그 | 설명 |
|--------|------|
| `--from <report>` | 스캔을 실행하는 대신 `noir scan -f json` 또는 `-f jsonl` 리포트 파일 읽기 |
| `-f, --format <fmt>` | 출력 형식: `jsonl` (기본값), `json`, `text` (`plain`은 `text`의 별칭) |
| `--full` | `jsonl` 및 `json`에서 `matched_by`, `via`, `nearest_line`과 함께 `endpoint`에 전체 엔드포인트 레코드 포함. `trace`는 기본으로 이렇게 출력합니다. `text`에서는 항상 한 줄 요약 유지 |
| `--limit <n>` | 최대 n개 행 출력 (양의 정수여야 하며, candidates 개수도 제한) |
| `--count` | 매칭된 엔드포인트 개수만 출력 |
| 스캔 플래그 | `--from` 없이 직접 스캔할 때 모든 `noir scan` 플래그(`-b`, `--exclude-path`, `--only-techs`, `-t`, `-u`, `--config-file` 등) 사용 가능 |

`--from`을 쓰면 아무것도 스캔하지 않으므로, 스캔 경로나 스캔 플래그를 함께 넘기면 사용법 오류(종료 코드 2)입니다. 글로벌 플래그(`--no-color`, `-d`, `--verbose`)는 `--from`과 함께 쓸 수 있습니다.

종료 코드는 grep 규칙을 따릅니다:
- `0`: 하나 이상의 엔드포인트가 매칭됨.
- `1`: 매칭된 결과가 없거나 소스 스캔의 입력 검증에 실패했습니다. 경로가 존재하지 않을 때도 `1`이므로 결과가 없다고 판단하기 전에 표준 오류(stderr)를 확인하세요.
- `2`: 사용법 오류 (잘못된 플래그, 필수 인자 누락, 상호 배타적 플래그 동시 사용, 양의 정수가 아닌 `--limit`, `--from`과 함께 스캔 인자 전달, 리포트 읽기 실패).
- `3`: `query --fail-on-match`에서 하나 이상의 엔드포인트가 매칭됨 (이때 매칭이 없으면 `0`으로 끝남).

### 출력 행 형식

기본 압축 행(`-f jsonl`)은 엔드포인트 레코드에서 일부 필드만 추린 것이며 빈 버킷은 생략합니다:

```json
{"method":"POST","url":"/api/users/{id}","path":"src/routes.go","line":42,"tech":"go_gin",
 "handler":{"name":"updateUser","path":"src/users.go","line":80},
 "params":["id:path","name:json"],"guards":["RequireAuth"],"sinks":["sql"],
 "signals":["idor_review"],"callees":["db.Exec","render"]}
```

- `path:line`: 라우트가 선언된 곳 (복사본이 병합된 경우 복사 디렉터리 밖의 첫 파일이며, 병합된 복사본이 둘 이상이면 `declarations`에 개수 표시).
- `project`: 스캔 기준 경로에 상대적인 모노레포 프로젝트 디렉터리 (없으면 생략).
- `handler`: 핸들러 본문 위치 (`name`, `path`, `line`, 분석기가 정의 위치를 찾은 경우). Go는 참조를 따라가지 못하고 이름, wrapper의 모양, 위치로 고른 정의를 `handler: heuristic`으로 표시합니다.
- `resolution`: 끝까지 읽지 못한 주장. 엔드포인트의 필드와 같습니다 (Go의 읽지 못한 접두사와 연결을 확인하지 못한 핸들러라면 `{"prefix":"unresolved","handler":"heuristic"}`). 표시된 것이 없으면 생략.
- `params`: `name:type` 형식의 파라미터 목록.
- `guards`: 인증 및 인가 가드 (rate limiter, CSRF 제외).
- `sinks`, `signals`: 프레임워크 인식 싱크 종류 및 파생 보안 리뷰 신호.
- `matched_by`는 `trace`가 경로를 매칭한 방식입니다(`exact`, `pattern`, `wildcard`, `prefix`). 대소문자를 구분하지 않는 규칙에서 요청 경로의 대소문자 표기가 선언과 다르면 마지막에 `exact_ci`, `pattern_ci`, `wildcard_ci`, `prefix_ci`로 표시됩니다.
- `via`: `reach`에서 추가 (`route`, `handler`, `callee`, `guard`, `source`, `sink`, `validator` 근거 목록). `query --behind-gateway`에서는 그 행 앞에 있는 게이트웨이 규칙(`gateway_prefix`, `gateway_exact`).
- `nearest_line`: `reach`에 `:LINE`을 지정했을 때 추가.

텍스트 형식(`-f text`)에서는 각 엔드포인트를 공백으로 구분된 한 줄로 출력합니다 (표시된 주장이 있으면 handler 뒤에 `resolution=prefix:unresolved,handler:heuristic` 같은 표시가 붙습니다):

```text
POST /api/users/{id}  src/routes.go:42  go_gin  handler=updateUser@src/users.go:80  guards=RequireAuth  sinks=sql  signals=idor_review
```

이 명령들과 스캔 한 번 후 `--from`으로 질의하는 루프, 에이전트가 알아야 할 주의점을
정리한 에이전트 스킬이 [`skills/noir/SKILL.md`](https://github.com/owasp-noir/noir/blob/main/skills/noir/SKILL.md)에
있습니다. 에이전트의 스킬 디렉터리에 복사해 사용하세요.

## Compare

같은 시점의 소스 코드와 지정한 OpenAPI 3.x 또는 Swagger 2.0 문서 한 개를 대조합니다. 명세는 소스 디렉터리 밖에 있어도 됩니다. 디렉터리 안에 있는 다른 명세는 비교 대상에 포함되지 않습니다.

```bash
noir compare ./src --spec openapi.yaml
noir compare . --spec docs/api.json -f json
```

메서드와 경로가 정확히 같은 쌍을 먼저 연결한 뒤 `/orders/:id`와 `/orders/{orderId}`처럼 변수 이름이 다른 경로를 연결합니다. 후보가 여러 개면 `ambiguous`에 후보를 모두 표시합니다.

`summary`에는 일치한 쌍(`matches`), 한쪽에만 있는 경로(`code_only`, `spec_only`), 차이가 확인된 쌍(`mismatched`), 정보가 부족해 판정하지 못한 쌍(`incomplete`), 모호한 후보 그룹 수가 나옵니다. 각 차이에서 양쪽 파일과 확인 가능한 줄 번호, 필드 이름과 위치, 타입, 필수 여부, 허용값을 확인할 수 있습니다. 필드가 없으면 JSON에 `null`로 표시합니다. 분석기가 확인하지 못한 속성은 `unknown`에 나열하며, 같은 필드에서 확인한 차이는 `changed`에 남깁니다.

차이 유무와 관계없이 보고서를 생성하면 종료 코드는 0입니다. 소스 경로 검증 실패는 1, 잘못된 인자, 명세 읽기 실패, 해석할 수 없는 참조 또는 분석 오류는 2입니다. 입력 오류가 발생하면 표준 오류로 원인을 알리고 보고서를 출력하지 않습니다.

## TUI

`noir tui`는 저장된 JSON 또는 JSONL 리포트를 터미널에서 엽니다. 해당 파일만 읽고 스캔하지 않으므로 오프라인에서도 동작합니다.

```bash
noir scan . -f json -o report.json
noir tui --from report.json
```

목록에는 현재 위치와 HTTP 메서드, 경로, 확인된 기술이 표시됩니다. 예를 들어 `/`를 누르고 `books`를 입력한 뒤 Enter를 누릅니다. 이어서 `m`을 누르고 `POST`를 입력한 뒤 Enter를 누르면 경로에 `books`가 포함된 POST 엔드포인트만 보입니다. 화면 상단에서 전체 엔드포인트 중 몇 개가 일치하는지 확인할 수 있습니다.

- **↑ / ↓ 또는 `k` / `j`**  한 행씩 이동합니다. 상세 화면과 도움말에서는 한 줄씩 스크롤합니다.
- **Page Up / Page Down 또는 `b` / Space**  한 페이지씩 이동합니다.
- **Home / End 또는 `g` / `G`**  처음이나 끝으로 이동합니다.
- **`/`, `m`, `t`, `#`**  경로, 메서드, 기술, 태그 필터를 각각 편집합니다.
- **편집 중 Enter / Esc**  변경 사항을 적용하거나 취소합니다. Backspace는 한 글자를 지우고 Ctrl-U는 입력란을 비웁니다.
- **`r`**  모든 필터를 초기화합니다. 검색 결과가 없을 때도 사용할 수 있습니다.
- **목록에서 Enter**  선택한 엔드포인트의 상세 정보를 엽니다. Esc나 Backspace를 누르면 목록의 원래 위치로 돌아갑니다.
- **`?`**  목록이나 상세 화면에서 단축키 도움말을 열고 닫습니다. 창이 좁아 목록에서 필터가 잘리면 도움말 상단에서 적용 중인 필터를 모두 확인할 수 있습니다.
- **`q`**  편집 중이 아닐 때 종료합니다. Ctrl-C와 Ctrl-D는 어느 화면에서든 동작합니다.

필터는 `noir query`와 같은 규칙을 사용합니다. 경로에는 부분 문자열이나 `*/books/*` 같은 글로브 패턴을 입력할 수 있습니다. 메서드, 기술, 태그는 쉼표로 구분한 값 중 하나만 일치하면 됩니다. 여러 필터를 적용하면 모든 조건을 충족하는 엔드포인트만 표시됩니다. 필터 하나만 해제하려면 해당 입력란을 비우고 Enter를 누릅니다.

상세 화면에는 요청 필드의 이름과 위치, 타입, 허용값, 소스 경로와 줄 번호가 리포트에 기록된 범위에서 표시됩니다. `requiredness unknown`은 필수 여부가 기록되지 않았다는 의미입니다. 선택 사항이라고 명시된 필드에는 `optional`이 표시됩니다.

표준 입력과 표준 출력 모두 터미널에 연결되어 있어야 합니다. 둘 중 하나라도 리디렉션하면 표준 오류에 안내를 출력하고 코드 2로 종료합니다. 리포트를 읽을 수 없거나 형식이 잘못된 경우에도 종료 코드는 2입니다. 스크립트에서는 `noir query --from report.json`을 사용합니다.

## List

`noir list`는 내장 카탈로그를 출력합니다.

```bash
noir list techs       # 지원하는 언어, 프레임워크, 스펙
noir list taggers     # 기본 태거와 프레임워크별 태거
noir list formats     # 지원하는 모든 출력 형식
noir list techs -f json   # 기계가 읽는 형식. -f는 text(기본), json, yaml
noir list taggers --tagger-rules ./team-rules   # 사용자 정의 태그 규칙을 함께 표시하고 예시 점검
```

`--tagger-rules PATH`에는 YAML 규칙 파일이나 디렉터리를 지정할 수 있으며(여러 번 지정 가능), 스캔 전에 사용자 정의 태그 규칙을 확인하고 예시를 점검할 때 유용합니다. 이 옵션은 `taggers` 대상에서만 사용할 수 있습니다.

## Cache

`noir cache`는 디스크에 저장되는 LLM 응답 캐시
(`~/.config/noir/cache/ai`)를 관리합니다.

```bash
noir cache info       # 경로, 항목 수, 총 크기
noir cache clear      # 캐시된 AI 응답 전체 삭제
noir cache purge 30   # 30일보다 오래된 항목 삭제
```

스캔할 때 쓰는 캐시 옵션은 `noir scan`에 그대로 있습니다. `--cache-disable`은
그 실행에서만 캐시를 쓰지 않고, `--cache-clear`는 스캔 전에 캐시를 비웁니다.

## Doctor

`noir doctor`는 Noir 버전과 빌드에 사용한 Crystal 버전, 설정 디렉터리의 접근 권한,
`config.yaml`의 YAML 구조를 점검합니다. 캐시된 응답의 내용을 읽지 않고 캐시
디렉터리 접근 권한, 캐시 파일 읽기 권한, 완료되지 않은 쓰기 작업을 확인합니다.
`NOIR_CACHE_DISABLE=1`이면 캐시 점검을 건너뜁니다.

파일을 만들거나 수정하지 않습니다. 디렉터리가 없으면 가장 가까운 상위 디렉터리에
새 디렉터리를 만들 수 있는지 확인합니다. 점검에 통과하면 종료 코드는 `0`이고, 문제가 있으면 해결 방법을
표시하고 `1`로 종료합니다.

## Config

`noir config`는 사용자 수준의 YAML 설정을 관리합니다.

```bash
noir config show      # 현재 설정 파일 출력
noir config edit      # $VISUAL / $EDITOR로 열기
noir config init      # 기본 설정 생성 (여러 번 실행해도 안전)
noir config path      # 최종 경로 출력
```

설정 디렉터리는 `NOIR_HOME`이 있으면 그 값을 씁니다. 없으면 Unix에서는
`$HOME/.config/noir`, Windows에서는 `%APPDATA%\noir`를 씁니다.

동시 작업 수는 `--concurrency`가 최우선입니다. 이 플래그가 없으면
`NOIR_CONCURRENCY`에 지정한 양의 정수가 YAML의 `concurrency` 값보다 우선합니다.

`noir config edit`는 `$VISUAL`, `$EDITOR`, 플랫폼 기본값(Unix는 `vi`,
Windows는 `notepad`) 순서로 에디터를 고릅니다. 설정 파일이 아직 없으면
먼저 만든 뒤 엽니다.

기본 파일이 아닌 다른 설정 파일을 쓰려면 `show`, `edit`, `path`에
`--config-file PATH`를 넘기세요.

```bash
noir config show --config-file ./ci/noir.yaml   # 특정 파일 출력
noir config path --config-file ./ci/noir.yaml   # 절대 경로 해석
```

`init`은 항상 기본 파일을 만들고 `--config-file`은 무시합니다.

## Rules

`noir rules`는 패시브 스캔 규칙 저장소를 관리합니다(`--tagger-rules`로 넘기는 사용자 정의 태그 규칙과는 별개입니다).

```bash
noir rules list             # 설치된 규칙 파일 목록
noir rules update           # 최신 규칙을 clone 또는 pull
noir rules update -v        # --verbose의 단축형
noir rules update --debug   # 업데이트 확인 과정과 실패 원인 출력
noir rules path             # 규칙 디렉터리 출력
```

`noir rules update`에 `-v`나 `--verbose`를 붙일 수 있지만, 현재는 진행 메시지가 추가로 나오지 않습니다. 업데이트 확인 과정이나 실패 원인을 보려면 `--debug`를 쓰세요.

기본 규칙 경로는 `~/.config/noir/passive_rules`입니다. `NOIR_HOME`으로
바꾸거나, 스캔할 때 `--passive-scan-path PATH`로 다른 경로를 지정할 수
있습니다.

## Completion

`noir completion <shell>`은 지정한 셸의 자동완성 스크립트를 출력합니다.

```bash
noir completion zsh    > "${fpath[1]}/_noir"
mkdir -p ~/.local/share/bash-completion/completions
noir completion bash   > ~/.local/share/bash-completion/completions/noir
mkdir -p ~/.config/fish/completions
noir completion fish   > ~/.config/fish/completions/noir.fish
mkdir -p ~/.config/elvish/lib
noir completion elvish > ~/.config/elvish/lib/noir.elv  # 그 다음 rc.elv에서 `use noir`
```

스크립트는 모든 서브커맨드를 알고 있습니다. `noir <TAB>`은 동사 목록을,
`noir scan -<TAB>`은 scan 플래그를 완성합니다. Elvish 스크립트는
`$edit:completion:arg-completer[noir]`에 완성기를 등록합니다. 셸별 설정
방법은 [셸 자동완성](@/usage/configurations/shell-completion/index.ko.md)을
참고하세요.

Bash, Zsh, Fish에서 `noir --no-color list form`까지 입력하고 Tab을 누르면
`formats`가 완성됩니다. `noir list formats --format` 뒤에 공백을 넣고 Tab을 누르면
`text`, `json`, `yaml`이 표시됩니다. 스크립트를 직접 저장했다면 업그레이드 후
스크립트를 다시 생성하고 새 셸을 열어 변경 사항을 적용하세요.

## Version

`noir version`은 버전 번호만 출력합니다. `noir version --verbose`는
Crystal, LLVM, 타깃 트리플 같은 빌드 정보를 함께 보여줍니다(v0의
`--build-info`와 같은 내용).

## Explain

`noir explain`은 터미널에서 짧은 설명과 예시를 보여줍니다.
인수를 생략하면 주제 목록이 나옵니다.

```bash
noir explain --format
noir explain config
noir explain exit-codes
```

## Help

`noir help`는 전체 개요를, `noir help <command>`는 그 명령어의
플래그를 보여줍니다.

도움말은 터미널 너비에 맞춰 줄바꿈됩니다. `COLUMNS=50 noir help > help.txt`처럼
`COLUMNS`를 지정하면 파일로 저장할 때도 한 줄의 너비를 정할 수 있습니다.

잘못 입력한 명령과 가장 가까운 후보가 하나라면 Noir는 표준 오류로 후보를
알리고 오류 코드로 종료합니다. 제안한 명령을 자동으로 실행하지 않습니다.
실제로 존재하는 경로는 계속 위치 인자로 사용할 수 있습니다.

## 글로벌 플래그

다음 플래그는 모든 서브커맨드에서 동작합니다.

| 플래그          | 효과                                                                 |
|----------------|----------------------------------------------------------------------|
| `--no-color`   | 모든 명령의 출력에서 ANSI 색상 제거 (`NO_COLOR` 환경 변수도 인식)     |
| `--no-spinner` | 로그는 그대로 두고 로딩 스피너만 끔                                   |
| `-v`, `-V`, `--version` | Noir 버전을 출력하고 종료                                    |
| `-h`, `--help` | 현재 명령의 도움말 표시                                              |

`--no-color`와 `--no-spinner`는 동사 앞뒤 어디에 두어도 됩니다.
`noir --no-color list techs`와 `noir list techs --no-color`는 같은 명령입니다.
`-v`/`--version`은 동사 앞에서만 동작합니다. 동사 뒤에서는 `noir version`을
쓰세요(`noir rules update -v`의 `-v`는 verbose입니다).

색상을 끄거나 표준 오류를 파일이나 파이프로 보내면 상태 메시지에
`[INFO]`, `[WARNING]`, `[ERROR]` 같은 등급이 표시됩니다.

명령어별 플래그(출력 형식, 동시성, 패시브 스캔, AI 제공업체 등)는
`noir scan`에 있습니다. 전체 목록은 `noir help scan`으로 볼 수 있습니다.

## v0 호환성

v0의 호출 방식은 모두 v1.x에서 수정 없이 그대로 동작합니다.

```bash
# 세 형태 모두 같은 스캔 결과를 냅니다
noir -b ./app                # v0 형식 (scan으로 라우팅)
noir scan ./app              # v1 형식
noir scan -b ./app           # v1 동사 + v0 스타일 플래그
```

글로벌 플래그를 뺀 첫 인자가 알려진 동사가 아니면 Noir는 `scan`을
실행합니다. CI 파이프라인, GitHub Actions, Dockerfile entrypoint, 셸
alias를 고치지 않아도 됩니다.

지원 중단 경고는 이후 v1.x 릴리스에서 추가됩니다. 동사 형식이
필수가 되는 것은 v2.x부터입니다.
