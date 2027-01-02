+++
title = "JSON 및 JSONL"
description = "JSON 또는 JSONL 형식으로 Noir 스캔 결과를 생성합니다."
weight = 2
sort_by = "weight"

+++

Noir의 JSON 출력은 두 가지입니다.

*   JSON: 전체 결과를 JSON 객체 하나로 출력
*   JSONL: 줄마다 JSON 객체 하나를 출력. 스트리밍이나 큰 결과 처리에 적합

{% mascot(mood="dev") %}
다른 도구에서 결과를 쓸 땐 JSON이 편해. `jq`나 스크립트에 바로 넘길 수도 있고, AI가 코드를 검토할 때 참고 자료로 쓸 수도 있어.
{% end %}

## JSON 출력

`-f json`으로 JSON을 출력합니다. 로그는 stderr로 나가므로 stdout에는 JSON만 담기고, 그대로 다른 도구로 파이프해도 됩니다. 로그까지 숨기려면 `--no-log`를 함께 쓰세요.

```bash
noir scan . -f json --no-log
```

결과는 `schema_version` 숫자와 `endpoints`, `passive_results`, `errors`, `scan_technologies` 배열, 그리고 `coverage` 객체를 담습니다. 이 구조는 JSON Schema로 공개되어 있습니다([스키마와 버전](#스키마와-버전) 참고). 각 엔드포인트에는 URL, HTTP 메서드, 파라미터(타입: `query`, `path`, `header`, `cookie`, `form`, `json`, `file`, `xml` 등), 소스 코드 위치(`details.code_paths`), 엔드포인트를 만든 분석기(`details.technology`), 그리고 태거가 붙인 보안 태그가 들어갑니다.

같은 엔드포인트를 여러 분석기가 찾으면(예: Go 라우터와 프로젝트의 OpenAPI 문서) Noir는 하나의 항목으로 합칩니다. `details.technology`는 병합에서 이긴 분석기이고, `details.technologies`는 기여한 모든 분석기를 정렬·중복 제거해 담은 목록입니다. 이 목록은 항목이 둘 이상일 때만 출력되므로, 분석기 하나만 찾은 엔드포인트에는 `technology`만 있습니다. 출처가 모두 필요하면 `technologies`를 읽고, 이 키가 없을 때는 `[technology]`로 대체하면 됩니다.

```json
"details": {
  "code_paths": [
    { "path": "routers/router.go", "line": 42 },
    { "path": "swagger/swagger.json", "line": 1300 }
  ],
  "technology": "go_beego",
  "technologies": ["go_beego", "oas2"]
}
```

모노레포에서는 같은 라우트를 두 앱이 제공할 수 있고, Noir는 이를 두 개의 엔드포인트로 유지합니다. `details.project`는 각 엔드포인트가 속한 앱을 나타냅니다. 첫 번째 소스 파일에서 위쪽으로 찾은 가장 가까운 빌드 매니페스트(`pyproject.toml`, `package.json`, `go.mod`, `pom.xml` 등)의 디렉터리를 스캔 기준 경로에 대한 상대 경로로 적습니다. 이름 붙일 것이 없으면 출력되지 않습니다. 단일 프로젝트 스캔(매니페스트가 기준 경로에 있음)이나 코드가 아닌 명세에서 온 엔드포인트가 그렇습니다. 따라서 기존 리포트는 바뀌지 않습니다. `noir query --project services/orders`로 필터링할 수 있습니다.

```json
"details": {
  "code_paths": [{ "path": "mono/services/orders/app.py", "line": 7 }],
  "technology": "python_flask",
  "project": "services/orders"
}
```

Noir가 보고하는 내용 중에는 정의를 따라가서 읽은 것도 있고, 추정한 것도 있습니다. `resolution`은 엔드포인트의 주장 가운데 끝까지 읽지 못한 것을 나열하며, 각 주장에는 두 값 중 하나가 붙습니다.

*   `heuristic`: 이름, 모양, 위치로 맞춘 것
*   `unresolved`: 참조는 보았지만 따라가지 못한 것

끝까지 읽은 주장은 나열하지 않고, 나열할 것이 없는 엔드포인트에는 `resolution` 키가 없습니다. 이번 버전은 주장 세 개를 표시하며, 일부 분석기와 인증 태거만 표시합니다. 따라서 키가 없다는 것은 표시된 것이 없다는 뜻일 뿐, 그 엔드포인트의 모든 주장이 검증됐다는 뜻은 아닙니다.

Go는 `prefix`, `handler`, `guard`를 표시합니다. `prefix: unresolved`는 라우트 경로 앞쪽에 Noir가 읽지 못한 피연산자가 있고, URL은 그 뒤의 리터럴 부분이라는 뜻입니다. oapi-codegen은 모든 오퍼레이션을 `r.Get(options.BaseURL+"/status", ...)`로 등록하며, 이것은 `/status`로 보고됩니다. 실제 경로 앞에는 무언가가 더 있을 수 있습니다. Noir가 읽은 그룹이나 마운트 접두사는 그대로 붙지만(`r.Mount("/api", ...)`이면 `/api/status`), 그 사이의 피연산자는 여전히 읽지 못했으므로 표시는 남습니다. 접두사를 끝까지 읽지 못한 그룹에 등록된 라우트에도, 그 아래 중첩된 그룹의 라우트에도, 라우트가 어느 파일이나 패키지에 있든 같은 표시가 붙습니다. apache/answer의 `r.Group(uiConf.APIBaseURL + "/answer/api/v1")`은 뒤쪽 `/answer/api/v1`을 남기고, woodpecker의 `e.Group(server.Config.Server.RootPath)`는 라우트 경로에 아무것도 더하지 않습니다. 인라인으로 쓴 그룹도 같은 방식으로 읽습니다. `r.Group(base + "/v1").GET("/x", h)`는 `/v1/x`로 보고되고, `register(r.Group(base + "/v2"))`는 그 함수의 라우트에 `/v2`를 붙이며, 둘 다 표시됩니다. 그룹 매개변수(`func register(g *echo.Group)`, `*gin.RouterGroup`)를 받는 라우터 빌더 함수도, 읽을 수 있는 그룹을 넘기는 호출 지점을 찾지 못하면 같은 표시가 붙습니다. 루트 라우터일 수도 있는 인터페이스 매개변수(`fiber.Router`, `gin.IRouter`)는 표시하지 않습니다. 접두사를 끝까지 읽은 그룹의 라우트에는 표시가 붙지 않습니다. 메서드와 경로가 같은 두 행이 병합되면, 어느 한쪽이라도 표시한 주장은 표시된 채로 남습니다. 이런 행은 `noir query --resolution unresolved`로 볼 수 있습니다.

Express도 JavaScript/TypeScript 라우터 마운트의 접두사를 끝까지 읽지 못하면 `prefix: unresolved`를 표시합니다. `app.use(config.basePath + '/v1', router)`는 `/v1`을 남기고 `app.use(process.env.API_PREFIX, router)`는 경로를 더하지 않습니다. 표시는 중첩 마운트와 파일 간 라우터 해석을 거쳐도 유지됩니다. 기존에 일부만 읽은 접두사와 템플릿 플레이스홀더 경로는 그대로 두고 표시하며, 끝까지 읽은 리터럴이나 상수 접두사에는 표시가 붙지 않습니다.

FastAPI 분석기는 `APIRouter(prefix=...)`와 `include_router(..., prefix=...)`의 접두사를 읽지 못하면 표시하고, `BASE + "/v1"`처럼 마지막에 오는 슬래시로 시작하는 리터럴 부분을 URL에 남깁니다.

```json
{
  "url": "/api/status",
  "method": "GET",
  "resolution": { "prefix": "unresolved" },
  "details": {
    "code_paths": [{ "path": "api/api.gen.go", "line": 32 }],
    "technology": "go_chi"
  }
}
```

`handler: heuristic`은 참조와 정의의 연결을 확인하지 못한 채 이름, wrapper의 모양, 위치로 핸들러 정의를 골랐다는 뜻입니다. 핸들러의 이름, 경로, 줄 번호는 고른 정의를 그대로 가리키며, 이런 행은 `noir query --resolution heuristic`으로 볼 수 있습니다. 참조는 있지만 정의를 찾지 못한 핸들러는 표시하지 않습니다.

`guard: heuristic`은 Go의 auth/authz 태그가 보호된 엔드포인트라고 판단했지만, 그 근거가 모두 이름, 모양, 텍스트 수준의 범위 추정에 의존한다는 뜻입니다. 구문 트리로 라우트에 적용되는 범위를 확인하고 정의에서 거부 근거를 따라가서 확인한 그룹 및 라우터 수준 미들웨어도 표시하지 않습니다. 가드 태그가 있는 Go 엔드포인트에 이 표시가 없으면 적어도 하나의 가드를 따라가서 확인했다는 뜻이며, 모든 가드를 확인했다는 뜻은 아닙니다. 가드 태그가 없는 엔드포인트는 표시하지 않으며, 이 표시는 `ai_context.guards`의 개별 항목이 아닌 엔드포인트의 보호 여부에 붙습니다.

`spring_auth`도 Java와 Kotlin Spring 엔드포인트에 같은 주장을 적용합니다. 핸들러나 클래스에 붙은 제한적 표준 어노테이션을 끝까지 읽었으면 표시하지 않습니다. URL 규칙 매칭, 의미를 읽지 못한 사용자 정의/조합 어노테이션, 인터셉터/필터 범위, 읽지 못한 설정, 코드 모양으로 찾은 핸들러 거부는 `guard: heuristic`으로 표시합니다. 그 의미나 적용되는 경로를 추론했기 때문입니다.

Express 인증 태그도 모든 가드가 이름, 모양, 텍스트 수준의 범위 추정에 의존하면 `guard: heuristic`을 표시합니다. 가드 태그가 있는 Express 엔드포인트에 이 표시가 없으면 적어도 하나의 거부 경로를 따라가서 확인한 것이며, 가드 태그가 없는 엔드포인트에는 `guard` 표시가 붙지 않습니다.

YAML, JSONL, TOML 출력에도 같은 필드가 들어가고, 일반 리포트에는 `resolution` 행으로 출력됩니다.

인증 태그에는 `requires`가 붙을 수 있습니다. 가드가 호출자에게 요구하는 접근 조건입니다. 절(clause)의 목록이며, 모든 절이 성립해야 합니다. 절은 `any_of` 원자 중 하나라도 성립하면 성립합니다. 원자에는 `kind`가 있고 `role`, `permission`, `scope`, `authenticated`, `anonymous`, `deny`, `unresolved` 중 하나입니다. 대부분의 종류에는 `value`도 있습니다. `unresolved` 원자는 Noir가 읽지 못한 소스 텍스트를 담습니다. 빈(bean) 메서드 호출, 부정, 다른 파일의 상수가 그런 예입니다. 어떤 호출자도 충족한다고 알려지지 않은 조건으로 다루십시오. 각 절에는 읽어 온 선언 `source`가 있고, 알 수 있으면 `path`와 `line`도 있습니다. 빈 목록은 가드가 모든 호출자를 받아들인다는 뜻입니다. 이 키가 없는 태그는 아직 요구 조건을 읽지 않는 태거가 만든 것입니다. 이 키를 채우는 출처는 [접근 매트릭스](../access_matrix/) 문서에 있습니다. 다른 태그에도 붙을 수 있습니다. `denied` 태그, `anonymous` 태그, `azure-auth-level` 같은 선언 태그가 그렇습니다.

엔드포인트의 `requires` 배열은 모든 태그의 절을 합칩니다. 태거가 읽지 못한 가드에도 기본 절을 추가합니다. 접근 조건에 대한 근거가 없으면 엔드포인트에서 이 필드를 생략합니다.

`spring_auth`는 핸들러의 어노테이션을 읽습니다. 핸들러의 어노테이션은 같은 종류의 클래스 어노테이션을 대신합니다. 더 먼 곳에 선언된 다른 종류의 어노테이션(핸들러의 `@RolesAllowed` 위에 있는 클래스의 `@PreAuthorize`)은 `unresolved` 절로 남깁니다. Spring Security 5와 6이 이를 다르게 처리하기 때문입니다. 로그아웃한 호출자만 통과하는 조건(`isAnonymous()`)도 `unresolved`입니다. 그런 다음 경로에 맞는 보안 필터 체인 규칙의 절을 더합니다. 체인과 어노테이션을 모두 통과해야 하기 때문입니다. 가드가 있는 경로에 인터셉터나 서블릿 필터가 맞으면 `unresolved` 절이 하나 더해집니다.

통째로 거부되는 경로(`@DenyAll`, `@PreAuthorize("denyAll()")`, 체인의 `denyAll()`)는 인증 가드가 아니므로 `auth` 태그 대신 `denied` 태그를 받습니다. 이 태그의 `requires`에는 `deny` 원자 하나로 된 절이 들어 있습니다.

```json
{
  "name": "auth",
  "description": "Protected by Spring @PreAuthorize",
  "tagger": "spring_auth",
  "requires": [
    {
      "any_of": [{ "kind": "role", "value": "ADMIN" }, { "kind": "permission", "value": "posts:write" }],
      "source": "@PreAuthorize(\"hasRole('ADMIN') or hasAuthority('posts:write')\")",
      "path": "src/main/java/com/example/PostController.java",
      "line": 31
    },
    {
      "any_of": [{ "kind": "authenticated" }],
      "source": "authenticated()",
      "path": "src/main/java/com/example/SecurityConfig.java",
      "line": 19
    }
  ]
}
```

YAML, JSONL, TOML 출력에도 `requires`가 들어갑니다.

`--codeowners`를 사용하면 각 엔드포인트의 리포지토리 기준 소스 경로를 `CODEOWNERS` 파일과 대조해 일치한 소스 파일별로 구분된 `ownership` 배열(`path`, `owners`, `pattern`, `source`)을 기록합니다. 일치하는 규칙이 없거나 규칙이 소유권을 해제했거나 소스 위치가 없으면 `ownership`은 생략됩니다.

전체 리포트는 다음과 같습니다. 태거를 켠 상태(`-T`)로 만든 것이어서 `tags` 배열이 채워져 있습니다.

```json
{
  "schema_version": 1,
  "endpoints": [
    {
      "callees": [],
      "url": "/query",
      "method": "POST",
      "internal": false,
      "details": {
        "code_paths": [
          {
            "path": "spec/functional_test/fixtures/crystal/kemal/src/testapp.cr",
            "line": 17
          }
        ],
        "technology": "crystal_kemal"
      },
      "protocol": "http",
      "kind": "",
      "tags": [],
      "params": [
        {
          "name": "my_auth",
          "value": "",
          "param_type": "cookie",
          "tags": []
        },
        {
          "name": "query",
          "value": "",
          "param_type": "form",
          "tags": []
        }
      ]
    },
    {
      "callees": [],
      "url": "/token",
      "method": "GET",
      "internal": false,
      "details": {
        "code_paths": [
          {
            "path": "spec/functional_test/fixtures/crystal/kemal/src/testapp.cr",
            "line": 22
          }
        ],
        "technology": "crystal_kemal"
      },
      "protocol": "http",
      "kind": "",
      "tags": [
        {
          "name": "oauth",
          "description": "Suspected OAuth endpoint for granting 3rd party access.",
          "tagger": "Oauth"
        }
      ],
      "params": [
        {
          "name": "client_id",
          "value": "",
          "param_type": "form",
          "tags": []
        },
        {
          "name": "redirect_url",
          "value": "",
          "param_type": "form",
          "tags": [
            {
              "name": "ssrf",
              "description": "This parameter may be vulnerable to Server Side Request Forgery (SSRF) attacks.",
              "tagger": "Hunt"
            }
          ]
        },
        {
          "name": "grant_type",
          "value": "",
          "param_type": "form",
          "tags": []
        }
      ]
    }
  ],
  "passive_results": [],
  "errors": [],
  "scan_technologies": ["crystal_kemal"],
  "coverage": {
    "openapi": {"enabled_analyzers": ["oas2", "oas3"], "documents_read": 0, "status": "no_documents"}
  }
}
```

## 탐지된 기술

`scan_technologies`는 스캔에 사용된 기술을 정렬해서 담습니다. 탐지 단계가 찾은 기술(분석기가 엔드포인트를 하나도 내지 않은 프레임워크 포함)과 `--techs`로 지정한 기술이 모두 들어갑니다.

```json
{
  "scan_technologies": ["crystal_kemal", "oas3"]
}
```

엔드포인트의 `details.technology`는 그 엔드포인트를 만든 분석기를 가리킵니다. `scan_technologies`는 다른 질문, 즉 프레임워크가 탐지됐는지에 답합니다. 여기에 있는데 엔드포인트가 없다면 탐지는 됐지만 찾은 것이 없는 것이고, 여기에 없다면 탐지되지 않은 것입니다.

## OpenAPI 명세 비교 범위

단일 `noir scan -f json` 보고서는 엔드포인트가 0개일 때도 `coverage.openapi`를 기록합니다.

```json
{"enabled_analyzers":["oas2","oas3"],"documents_read":1,"status":"available"}
```

`enabled_analyzers`는 이번 스캔 설정에서 허용한 OpenAPI 분석기 목록입니다. `documents_read`는 Noir가 `paths` 맵을 읽은 루트 명세 수입니다. 빈 맵도 문서 한 개로 세며 같은 문서는 한 번만 셉니다. 외부 `$ref`로 읽은 조각 파일은 이 수에 더하지 않습니다.

| 상태 | 의미 |
| --- | --- |
| `available` | 루트 명세의 경로 맵을 하나 이상 읽었고, 파일 탐색과 활성 OpenAPI 분석기에서 누락을 보고하지 않았습니다. |
| `no_documents` | OpenAPI 분석이 허용됐지만 읽은 루트 경로 맵이 0개이고, 관련 오류도 없습니다. |
| `disabled` | 스캔 설정에서 두 OpenAPI 분석기를 모두 제외했습니다. |
| `incomplete` | 파일 탐색 또는 활성 OpenAPI 분석기가 누락을 보고했습니다. 일부 명세는 정상적으로 읽었을 수 있습니다. 원인은 `errors`에서 확인합니다. |

PR 요약을 만들 때는 서비스와 그 서비스의 계약을 함께 스캔하세요. 아래 예시는 코드에서 발견한 HTTP 경로 중 이번에 읽은 OpenAPI 명세에서 찾지 못한 경로를 나열합니다. 비교할 수 없으면 그 이유를 출력합니다. 이 필드가 없는 이전 보고서는 `unknown`으로 표시합니다.

```sh
jq '
  .coverage.openapi.status as $status
  | if $status == "available" then
      [.endpoints[]
       | select(.protocol == "http" and .internal != true)
       | select(any(.details.origins[]?; .kind == "code"))
       | select(any(.details.origins[]?; .technology == "oas2" or .technology == "oas3") | not)
       | {method, url}]
    else {openapi_comparison: ($status // "unknown")} end
' report.json
```

## 분석기 실패 기록

분석기 하나가 예외를 던지면 로그를 남기고 건너뛰며, 스캔은 나머지 분석기로 계속 진행합니다. 읽거나 파싱할 수 없는 파일 하나(예: 파싱 시간 상한을 넘긴 파일) 역시 그 파일만 건너뛰고 스캔은 이어집니다. `errors`에는 두 경우가 모두 남기 때문에, 결과가 비어 있는 이유가 "그 프레임워크가 없어서"인지 "아예 분석하지 못해서"인지, 그리고 조용히 빠진 파일이 있었는지 구분할 수 있습니다.

```json
{
  "schema_version": 1,
  "endpoints": [],
  "passive_results": [],
  "errors": [
    { "tech": "go_gin", "message": "Index out of bounds" },
    { "tech": "rust_axum", "message": "skipped 2 files: src/gen.rs, src/vendor.rs; first error: ts_parser_parse_string returned null (timed out after 10000ms, or out of memory)" }
  ],
  "scan_technologies": ["go_gin", "rust_axum"],
  "coverage": {
    "openapi": {"enabled_analyzers": ["oas2", "oas3"], "documents_read": 0, "status": "no_documents"}
  }
}
```

건너뛴 파일은 파일마다 한 줄이 아니라 기술별로 묶어서 개수와 예시 경로 최대 5개로 기록합니다. 그래야 깨진 체크아웃 하나가 리포트를 뒤덮지 않습니다.

이 키는 항상 출력됩니다. `"errors": []`는 선택된 분석기가 주어진 모든 파일을 끝까지 처리했다는 뜻입니다.

`-f yaml`도 같은 키를 담고, `-f sarif`는 `runs[0].invocations[0].executionSuccessful`로 같은 사실을 알립니다. `--strict`를 붙이면 분석기 실패나 건너뛴 파일이 있을 때 리포트를 쓴 뒤 종료 코드 2로 끝납니다.

```bash
noir scan . -f json --no-log --strict > endpoints.json
```

## 스키마와 버전

JSON 리포트의 구조는 JSON Schema로 [`schemas/report-v1.schema.json`](https://owasp-noir.github.io/noir/schemas/report-v1.schema.json)에 공개되어 있습니다. CI에서 리포트를 검증하거나 연동 코드의 타입을 생성할 때 쓰세요. `ai_context` 객체는 별도 스키마인 [`schemas/ai-context.schema.json`](https://owasp-noir.github.io/noir/schemas/ai-context.schema.json)을 따르며, 리포트 스키마가 이를 참조합니다.

```bash
noir scan . -f json --no-log > report.json
pipx run check-jsonschema \
  --schemafile https://owasp-noir.github.io/noir/schemas/report-v1.schema.json report.json
```

모든 리포트는 이 계약의 주 버전인 `schema_version`으로 시작합니다. 나머지를 읽기 전에 먼저 확인하세요.

```sh
jq -e '.schema_version == 1' report.json > /dev/null || {
  echo "unsupported Noir report" >&2
  exit 1
}
```

버전이 바뀌는 기준은 다음과 같습니다.

*   **유지**: 선택 필드를 추가하거나, `protocol`, `param_type`, 태그 이름, `ai_context` 항목의 `kind`처럼 열린 어휘에 새 값을 추가하는 경우입니다. 스키마 파일은 그 자리에서 갱신됩니다. 모르는 필드는 무시하도록 작성하면 새 버전의 Noir가 만든 리포트도 그대로 읽을 수 있습니다.
*   **올림**: 필드를 없애거나 이름을 바꾸는 경우, 타입을 바꾸는 경우, 선택 필드를 필수로 바꾸는 경우, 기존 값의 의미를 바꾸는 경우입니다. 새 버전은 `report-v2.schema.json` 같은 새 파일로 공개되고, 이전 파일은 원래 URL에 남습니다.
*   **폐기 예정**: 없앨 필드는 먼저 스키마에 `"deprecated": true`로 표시하고, 설명에 대체 필드를 적습니다. Noir는 다음 주 버전까지 그 필드를 계속 기록합니다.

스키마는 엄격합니다. Noir가 쓰는 필드를 모두 나열하고 그 밖의 필드는 거부합니다. 따라서 예전 사본에 고정된 검증기는 선택 필드가 추가된 새 리포트를 거부할 수 있습니다. 스키마는 URL에서 받아 쓰거나, Noir를 올릴 때 사본도 함께 갱신하세요.

`schema_version`이 없는 리포트는 버전 관리 이전의 Noir가 만든 것입니다. 들어 있는 필드는 버전 1을 따르지만, `scan_technologies`나 `coverage`처럼 이후에 추가된 필드는 없을 수 있습니다. [`noir diff`](@/usage/more_features/diff/index.ko.md#저장된-리포트-비교하기)는 이런 리포트를 버전 1로 읽고, 자신이 읽는 것보다 새로운 버전의 리포트는 거부합니다.

이 스키마는 `noir scan -f json`을 다룹니다. `-f jsonl`의 각 줄은 같은 파일의 `$defs/jsonl_line`에 맞고, `schema_version`은 들어가지 않습니다. YAML과 TOML 리포트도 같은 필드를 담지만 `schema_version`은 없습니다. 비교 리포트(`--diff-path`, `--diff-ref`, `noir diff`)는 구조가 달라 이 스키마의 대상이 아닙니다.

## JSONL 출력

[JSON Lines](https://jsonlines.org/) 형식은 줄마다 독립된 JSON 객체를 출력합니다. `jq`로 넘기거나, 큰 결과를 메모리에 다 올리지 않고 한 줄씩 처리할 때 쓰세요.

```bash
noir scan . -f jsonl --no-log
```

각 줄은 독립된 JSON 객체 하나입니다. 엔드포인트가 먼저 나오고, `-P`를 쓰면 그 뒤에 패시브 스캔 결과가 한 줄에 하나씩 붙습니다(엔드포인트에는 `url`, `method`가 있고, 패시브 결과에는 `id`, `info`가 있어서 구분할 수 있습니다). 분석기가 실패하면 실패 하나당 `tech`, `message`가 담긴 줄이 맨 뒤에 붙습니다(JSON의 `errors` 항목과 같은 내용). 문제없는 스캔에는 이 줄이 없습니다. 스캔이 온전하지 않을 때 0이 아닌 종료 코드를 받으려면 `--strict`를 쓰세요.

```jsonl
{"callees":[],"url":"/","method":"GET","internal":false,"details":{"code_paths":[{"path":"./src/testapp.cr","line":3}],"technology":"crystal_kemal"},"protocol":"http","kind":"","tags":[],"params":[{"name":"x-api-key","value":"","param_type":"header","tags":[]}]}
{"callees":[],"url":"/query","method":"POST","internal":false,"details":{"code_paths":[{"path":"./src/testapp.cr","line":17}],"technology":"crystal_kemal"},"protocol":"http","kind":"","tags":[],"params":[{"name":"my_auth","value":"","param_type":"cookie","tags":[]},{"name":"query","value":"","param_type":"form","tags":[]}]}
```

엔드포인트만 보려면 `method`와 `url`이 모두 있는 객체를 고르세요. 아래 Bash 예제는 두 값을 탭으로 구분해 출력하고 패시브 스캔 결과와 분석기 오류는 건너뜁니다.

```bash
set -o pipefail
noir scan . -f jsonl --no-log --strict |
  jq -r 'select(has("method") and has("url")) | [.method, .url] | @tsv'
```

기본적으로 Bash는 마지막 명령인 `jq`의 종료 코드를 반환합니다. `--strict`를 쓰면 스캔이 온전하지 않을 때 Noir가 종료 코드 2를 반환합니다. `pipefail`을 켜 두면 `jq`가 성공해도 이 코드가 파이프라인에 그대로 전달됩니다.
