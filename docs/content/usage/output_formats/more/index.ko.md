+++
title = "추가 출력 형식"
description = "일반 텍스트, only-* 필터, markdown-table, CSV, TSV, SQLite, JUnit XML, Markdown Summary, TOML, Postman 컬렉션 형식입니다."
weight = 6
sort_by = "weight"

+++

## 일반 텍스트 (기본값)

`-f` 없이 실행하면 엔드포인트마다 파라미터를 함께 출력합니다. 파라미터는 요청에서 실리는 위치별로 묶입니다.

```bash
noir scan . --no-log
```

```
GET /
  ○ headers: 
    └── x-api-key

POST /query
  ○ cookies: 
    └── my_auth
  ○ body: 
    └── query
```

`--include`로 엔드포인트별 정보를 더 볼 수 있습니다. `path`(소스 파일과 줄 번호), `techs`(분석기), `callee`(핸들러가 호출하는 함수) 중에서 고르세요. `--verbose`를 쓰면 `--include path`(그리고 모든 태거)가 켜집니다.

```bash
noir scan . --no-log --include path,techs
```

```
GET /
  ○ headers: 
    └── x-api-key
  ○ tech: crystal_kemal
  ○ file: ./src/testapp.cr (line 3)
```

## `only-*` 형식으로 필터링

한 종류의 값만 한 줄에 하나씩 출력합니다. 다른 도구에 파이프로 넘길 때 편합니다.

### URL만

쿼리 파라미터는 URL 뒤에 `?name=` 형태로 붙습니다.

```bash
noir scan . -f only-url
```

```
/
/paren?kind=
/query
/token
/socket
/api/v1/users/:id
```

### 파라미터만

```bash
noir scan . -f only-param
```

```
kind
query
client_id
redirect_url
grant_type
```

### 헤더만

```bash
noir scan . -f only-header
```

```
x-api-key
Cookie
```

### 쿠키만

```bash
noir scan . -f only-cookie
```

```
my_auth
```

### 태그만

태그는 태거가 붙이므로 `-T`를 함께 쓰세요.

```bash
noir scan . -f only-tag -T
```

```
oauth
ssrf
websocket
idor
```

## 마크다운 테이블

```bash
noir scan . -f markdown-table
```

```markdown
| Endpoint | Protocol | Params |
| -------- | -------- | ------ |
| `GET /` | http | `x-api-key (header)`  |
| `POST /query` | http | `my_auth (cookie)` `query (form)`  |
| `GET /token` | http | `client_id (form)` `redirect_url (form)` `grant_type (form)`  |
| `GET /socket` | ws | - |
```

## CSV와 TSV

스프레드시트로 가져올 때는 `-f csv`를, 셸에서 탭으로 열을 나눌 때는 `-f tsv`를 사용하세요. 두 형식 모두 결과가 없어도 헤더를 출력합니다.

```bash
noir scan . -f csv --include path --no-log -o report.csv
noir scan . -f tsv --no-log | cut -f 1-3
```

열은 `record_type`, `method`, `url`, `protocol`, `params`, `tags`, `project`, `technology`, `source`, `rule_id`, `severity`, `message` 순서입니다. 해당하지 않는 셀은 비워 둡니다.

- `endpoint` 행에는 파라미터 이름과 유형, 태그, 프로젝트, 대표 기술이 들어갑니다. `--include path`를 추가하면 `source`에 소스 파일 위치도 표시합니다.
- `passive_result` 행에는 소스 위치, 규칙 ID, 심각도가 들어갑니다. `message`에는 규칙 이름을 표시합니다.
- `error` 행에는 분석기 이름을 `technology`에, 오류 내용을 `message`에 표시합니다.

파라미터 값과 규칙에 일치한 원문은 생략합니다. 전체 데이터가 필요하면 JSON을 사용하세요. CSV와 TSV는 스캔 보고서에서 사용할 수 있습니다. 변경 사항 비교에는 [diff 출력 형식](@/usage/more_features/diff/index.ko.md)을 참고하세요.

구분자나 큰따옴표가 들어간 셀은 큰따옴표로 감싸고, 셀 안의 큰따옴표는 두 번 씁니다. 제어 문자는 `\xNN`으로 표시해 한 행이 한 줄을 차지합니다. 스프레드시트에서 수식으로 해석되는 것을 막기 위해 `=`, `+`, `-`, `@`로 시작하는 셀 앞에는 작은따옴표를 붙입니다. 앞에 공백이 있거나 전각 기호를 쓴 경우도 포함합니다.

## SQLite

`-f sqlite -o report.db`로 스캔 결과를 SQL로 조회할 수 있는 파일에 저장합니다. 데이터베이스는 지정한 일반 파일에만 기록하며 표준 출력으로 보내지 않습니다. 다른 프로그램에서 파일을 열었다면 먼저 닫으세요. 저장에 성공하면 기존 파일을 교체합니다. 저널, WAL 또는 공유 메모리 파일이 남아 있으면 교체를 중단합니다.

```bash
noir scan . -f sqlite --include path -o report.db
sqlite3 report.db 'SELECT method, count(*) FROM endpoints GROUP BY method ORDER BY method'
```

Noir는 하나의 트랜잭션으로 데이터베이스를 작성합니다. `sqlite3` 명령은 위 예제의 조회 단계에만 필요합니다. 스키마 버전은 `PRAGMA user_version`으로 확인할 수 있으며 현재 버전은 1입니다.

| 테이블 | 열 |
| --- | --- |
| `endpoints` | `id`, `method`, `url`, `protocol`, `technology` |
| `params` | `endpoint_id`, `position`, `name`, `param_type` |
| `tags` | `endpoint_id`, `position`, `name` |
| `projects` | `endpoint_id`, `name` |
| `sources` | `endpoint_id`, `position`, `path`, `line`. `--include path`를 지정할 때만 채웁니다. |
| `passive_results` | `id`, `rule_id`, `name`, `severity`, `file_path`, `line_number` |
| `errors` | `id`, `tech`, `message` |

하위 테이블은 `endpoint_id = endpoints.id`로 조인합니다. ID는 각 보고서 안에서만 유효합니다. `position`은 1부터 시작하며 이름이 같아도 항목의 순서를 보존합니다. 파라미터 값과 규칙에 일치한 원문은 생략합니다.

## JUnit XML

```bash
noir scan . --no-log -f junit -o noir.xml
```

CI에서 `noir.xml`을 JUnit 테스트 보고서로 게시하세요. 패시브 스캔 결과는 건별로 규칙, 심각도, 소스 위치를 포함한 실패로 기록하고 분석기 오류는 각각 오류로 기록합니다. 둘 다 없으면 엔드포인트가 0개여도 스캔을 통과한 테스트 한 건으로 표시합니다. 엔드포인트 수는 `endpoints` 속성에서 확인할 수 있습니다. 이 형식을 선택해도 패시브 스캔이 자동으로 켜지거나 Noir의 종료 코드가 바뀌지 않습니다.

## Markdown Summary

```bash
noir scan . --no-log -f markdown-summary >> "$GITHUB_STEP_SUMMARY"
```

GitHub Actions 단계에서 위 명령을 실행하면 작업 요약에 엔드포인트, 파라미터, 패시브 스캔 결과, 분석기 오류 건수를 추가합니다. 분석이 불완전하면 경고를 표시하고 메서드와 심각도별로 건수를 집계합니다. 알 수 없는 항목은 `Other` 한 행에 모아 프로젝트가 커져도 요약을 짧게 유지합니다. 개별 엔드포인트는 `-f markdown-table`로 확인하세요.

SQLite, JUnit XML, Markdown Summary는 스캔 보고서용입니다. `--diff-path`와 `--diff-ref`를 사용할 때는 [비교 출력 형식](@/usage/more_features/diff/index.ko.md)을 선택하세요.

## TOML

```bash
noir scan . -f toml
```

```toml
[[endpoints]]
callees = []
url = "/"
method = "GET"
internal = false
details = { code_paths = [{ path = "./src/testapp.cr", line = 3 }], technology = "crystal_kemal" }
protocol = "http"
kind = ""
tags = []
params = [{ name = "x-api-key", value = "", param_type = "header", tags = [] }]

[[endpoints]]
callees = []
url = "/query"
method = "POST"
internal = false
details = { code_paths = [{ path = "./src/testapp.cr", line = 17 }], technology = "crystal_kemal" }
protocol = "http"
kind = ""
tags = []
params = [{ name = "my_auth", value = "", param_type = "cookie", tags = [] }, { name = "query", value = "", param_type = "form", tags = [] }]
```

설정 파일 같은 형식이라 터미널에서 훑어보기 좋고, 프로젝트 설정에 붙여넣기도 쉽습니다. 엔드포인트 모델 전체를 담으며, `--include callee`와 `--ai-context` 플래그를 켜면 그 필드도 들어갑니다. TOML은 빈 테이블 배열을 쓸 수 없어서 `passive_results`와 `errors`는 항목이 있을 때만 나옵니다. diff 모드(`--diff-path` 또는 `--diff-ref`)에서 `-f toml`을 쓰면 diff 결과도 같은 형식으로 나옵니다.

## JSON Lines (JSONL)

JSONL(`-f jsonl`)은 [JSON 및 JSONL](../json/) 페이지에서 JSON과 함께 다룹니다.

## Postman 컬렉션

```bash
noir scan . -f postman -u https://api.example.com
```

Postman Collection v2.1 형식의 JSON 파일을 만듭니다. 출력을 저장해서 Postman으로 가져오면 됩니다. 컬렉션에는 `-u` 값으로 채운 `baseUrl` 변수가 들어갑니다(`-u`가 없으면 `http://localhost`). `-u` 없이 만들면 요청 URL이 `{{baseUrl}}/path` 형태라서 Postman 안에서 대상을 바꿀 수 있습니다.

요청 본문은 Noir가 기록한 파라미터 타입을 따릅니다.

- `json`은 raw JSON 본문이 됩니다.
- `form`은 `urlencoded`가 됩니다.
- `file`(같이 있는 form 필드 포함)은 `type: file`인 `formdata`가 됩니다.
- `xml`은 `Content-Type: application/xml`인 raw 본문이 되고, Postman raw language는 `xml`로 설정됩니다.

값이 비어 있는 `xml` 파라미터는 파라미터 이름을 딴 self-closing 태그가 됩니다(이름이 `body`이면 `<body/>`). 그래서 Postman raw 편집기가 비지 않고 필드가 보입니다. 이런 본문 타입이 없으면 아래 예시처럼 헤더와 URL만 있는 요청이 됩니다.

```json
{
  "info": {
    "name": "Generated by Noir",
    "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"
  },
  "item": [
    {
      "name": "GET api.example.com/",
      "request": {
        "method": "GET",
        "header": [
          {
            "key": "x-api-key",
            "value": ""
          }
        ],
        "url": {
          "raw": "https://api.example.com/",
          "host": ["api", "example", "com"],
          "path": [],
          "protocol": "https"
        }
      }
    }
  ],
  "variable": [
    {
      "key": "baseUrl",
      "value": "https://api.example.com"
    }
  ]
}
```
