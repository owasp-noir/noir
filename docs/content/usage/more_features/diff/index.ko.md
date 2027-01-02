+++
title = "Diff 모드로 코드 비교하기"
description = "코드베이스의 두 버전을 비교해 추가, 삭제, 변경된 엔드포인트를 확인합니다."
weight = 2
sort_by = "weight"

+++

{% mascot(mood="binoculars") %}
두 버전 사이에 뭐가 달라졌을까? Diff 모드로 새로 생기거나 사라진 엔드포인트, 내용이 바뀐 엔드포인트를 한눈에 볼 수 있어. 코드 리뷰나 CI에서 써 봐.
{% end %}

```bash
noir scan <NEW_VERSION_PATH> --diff-path <OLD_VERSION_PATH>
```

## git 리비전과 비교하기

git 저장소 안이라면 이전 버전을 따로 체크아웃할 필요가 없습니다. `--diff-ref`에 git이 이해하는 리비전(브랜치, 태그, 커밋, `HEAD~1` 등)을 넘기면 그 시점을 이전 버전으로 삼습니다.

```bash
# 이 브랜치가 main 대비 공격 표면을 얼마나 늘렸는지 확인
noir scan . --diff-ref main

# 모노레포에서 서비스 하나만 비교
noir scan ./services/billing --diff-ref origin/main -f json
```

Noir는 스캔 경로 아래에서 REF가 추적하던 파일을 임시 디렉터리에 풀어 이전 버전으로 스캔하고, 스캔이 끝나면 그 디렉터리를 지웁니다. HEAD, 인덱스, 작업 트리는 건드리지 않고 git 훅도 실행하지 않습니다. 삭제된 엔드포인트의 코드 경로는 임시 디렉터리가 아니라 사용자가 넘긴 경로 기준으로 표시됩니다.

알아둘 점:

- 새 버전은 작업 트리를 그대로 스캔하므로 추적되지 않은 파일도 포함됩니다. 이전 버전에는 REF 시점에 git이 추적하던 파일만 들어갑니다.
- 모든 base 경로는 같은 저장소 안에 있어야 합니다. `--diff-ref`와 `--diff-path`는 함께 쓸 수 없습니다.
- REF 시점에 없던 base 경로는 빈 디렉터리로 스캔되므로, 그 아래 엔드포인트는 모두 Added로 나옵니다.
- CI 체크아웃은 대개 얕은 클론입니다(`actions/checkout`은 기본으로 커밋 하나만 가져옵니다). `fetch-depth: 0` 등으로 리비전을 먼저 가져오지 않으면 Noir가 그 이유를 담은 오류를 내고 멈춥니다.

## 저장된 리포트 비교하기

CI가 릴리스마다 `noir scan -f json` 리포트를 보관하고 있다면 `noir diff`로 두 리포트를 비교할 수 있습니다. 소스 트리나 git 체크아웃이 필요 없고 분석기도 실행하지 않습니다.

```bash
noir scan . -T -f json -o v1.json    # 이전 리비전에서
noir scan . -T -f json -o v2.json    # 새 리비전에서

noir diff v1.json v2.json
noir diff v1.json v2.json --fail-on removed,breaking -f markdown-table -o diff.md
```

첫 번째 리포트가 기준입니다. 결과는 같은 두 스캔에 `noir scan --diff-path`를 실행했을 때와 같고, 같은 형식(`plain`, `json`, `yaml`, `toml`, `markdown-table`, `sarif`)과 같은 `--fail-on` 종류, 같은 종료 코드를 씁니다. 리포트를 자기 자신과 비교하면 변경이 없습니다.

알아둘 점:

- 저장된 리포트에는 나중에 태그를 붙일 수 없습니다. `auth-removed`, `access-widened`와 리포트의 태그·접근 조건 줄은 두 스캔 모두 `-T`나 `--use-taggers`로 실행해야 나옵니다. 한쪽 리포트에만 auth 태거의 태그가 있을 때, 그리고 `--fail-on`이 이 두 종류 중 하나를 요청했는데 그 태그가 없는 리포트가 있을 때 Noir가 경고합니다. 앱에 인증이 없는 경우처럼 두 리포트를 모두 `-T`로 저장했다면 경고를 무시해도 됩니다.
- 어느 리포트에든 기록된 분석기 오류는 파일 이름과 함께 경고로 출력됩니다. 리포트의 `errors`에서는 각 메시지가 그 오류가 나온 리포트의 경로로 시작합니다. `--strict`를 주면 어느 한쪽에라도 오류가 있거나, 오류를 기록하지 않던 오래된 Noir 릴리스의 리포트일 때 `2`로 종료합니다.
- `-f json` 리포트만 읽습니다. JSONL 스트림, 비교 리포트, 이 Noir가 읽는 것보다 새로운 `schema_version`의 리포트는 이유를 밝힌 오류와 함께 거부합니다(종료 코드 `1`).
- `schema_version`이 없는 리포트는 [리포트 버전 관리](@/usage/output_formats/json/index.ko.md#스키마와-버전) 이전의 Noir가 만든 것입니다. 버전 1로 읽습니다. 그 릴리스가 쓰지 않던 필드는 없는 것으로 읽히므로, 새 리포트와 비교하면 코드가 아니라 업그레이드 때문에 생긴 변경이 나올 수 있고 Noir가 이를 경고합니다. v1.6 이전 릴리스는 라우트의 출처로 프로젝트까지만 기록했으므로 URL과 메서드로 짝을 짓고, 두 리포트에 모두 프로젝트가 있으면 프로젝트도 함께 봅니다. 가능하면 같은 Noir 릴리스로 만든 리포트끼리 비교하세요.

## 출력

### 일반 텍스트 출력

기본 출력에서는 변경 사항을 **Added**(새 엔드포인트), **Removed**(삭제된 엔드포인트), **Changed**(두 버전 모두에 존재하지만 파라미터, 요청 제약, 태그 또는 접근 요구 조건이 달라진 엔드포인트) 섹션으로 묶어 보여줍니다. 엔드포인트는 URL과 메서드 조합으로 매칭하므로, 메서드가 바뀌면 Changed가 아니라 Added 하나와 Removed 하나로 나타납니다. 각 섹션의 엔드포인트는 표준 일반 텍스트 형식으로 나오고, Changed 엔드포인트 아래에는 바뀐 내용이 붙습니다.

```
───────────── ✚ Added (2) ─────────────

GET /
  ○ headers: 
    └── x-api-key

POST /update

──────────── ✖ Removed (1) ─────────────

GET /secret.html

──────────── ≠ Changed (2) ─────────────

GET /public?q=
  + query: q

GET /profile
  ! auth tag removed
```

### 무엇을 변경으로 보는가

- **파라미터**는 이름과 전달 위치(query, header, cookie, path, form, JSON 본문)로 비교합니다. 예시 값이나 기본값만 바뀐 파라미터는 클라이언트가 보내는 요청이 달라지지 않으므로 변경으로 보지 않습니다.
- **태그**는 이름으로 비교합니다. 태그는 태거가 붙이므로 `-T`(또는 `--use-taggers`)와 함께 실행해야 보입니다.
- **`auth` 제거**: 이전에는 `auth` 태그가 있었는데 지금은 없는 엔드포인트는 맨 위에 `! auth tag removed`로 표시됩니다. 로그인이 필요하던 라우트가 더 이상 요구하지 않는다는 뜻이라 리뷰에서 가장 먼저 봐야 할 변경입니다. auth 태거는 `-T`나 `--use-taggers`를 줄 때만 실행되므로, 이 줄을 보려면 둘 중 하나를 켜세요.
- **접근 요구 조건**: 양쪽의 요구 조건을 가드 태그에서 읽습니다. [`-f access-matrix`](@/usage/output_formats/access_matrix/index.ko.md)와 같은 방식입니다. 새 요구 조건이 이전 요구 조건 중 하나를 더 이상 함축하지 않으면 태그 이름이 같아도 변경으로 봅니다. 리포트에는 `! access widened: no longer requires <절>, from <선언> (<이전 경로>:<줄>)`과 새 요구 조건이 나옵니다. 양쪽 모두 noir가 읽지 못한 가드인데 그 텍스트가 바뀐 경우는 `~ access check changed: <선언>`으로 표시합니다. 같은 호출자를 여전히 거부하는지 noir가 판단할 수 없다는 뜻입니다. 읽지 못한 가드가 사라졌거나 `or`에 역할이 더해진 경우는 넓어진 것으로 봅니다.

### 요청 호환성

기존 클라이언트가 같은 요청을 계속 보낼 수 있는지 확인하려면 `--fail-on breaking`을 사용하세요. 예를 들어 FastAPI 모델에서 `locale: str = "en"`을 `locale: str`로 바꾸면 클라이언트가 이제 `locale`을 반드시 보내야 합니다. Noir는 소스 코드만으로도 이 변경을 감지합니다. OpenAPI 문서 두 버전을 비교할 때도 같은 기준을 적용합니다.

```bash
noir scan . --diff-ref origin/main --fail-on breaking -f markdown-table
noir scan ./new --diff-path ./old --fail-on breaking,removed -f json
```

텍스트 출력에는 `! breaking json: locale (string, optional → string, required)`가 표시됩니다. Markdown에서는 Changed 표에 해당 필드를 강조합니다. JSON과 YAML에서는 요청 제약이 달라진 라우트의 `changes` 항목에 `schema_changes` 목록이 추가됩니다. 위 예시에서는 다음 항목이 들어갑니다.

```json
{
  "name": "locale",
  "param_type": "json",
  "before": {"required": false, "data_type": "string"},
  "after": {"required": true, "data_type": "string"},
  "classification": "breaking"
}
```

- `breaking`은 필수 필드 추가, 선택 필드의 필수화, 호환되지 않는 타입 변경, 허용값 축소를 뜻합니다. 예를 들어 `number`가 `integer`로 바뀌면 소수점 이하가 있는 값을 보낼 수 없습니다.
- `compatible`은 선택 필드 추가, 필수 조건 완화, 허용값 추가, `integer`에서 `number`로의 타입 확장을 뜻합니다. 허용값 순서나 예시 값만 달라진 경우는 변경으로 보지 않습니다.
- `unverified`는 타입을 더 이상 확인할 수 없거나 필드 선언이 사라진 경우처럼 호환성을 판정할 근거가 부족하다는 뜻입니다. 필드 자체가 없으면 해당 시점의 값은 null입니다. 필드가 있지만 특정 속성이 빠져 있으면 그 속성을 알 수 없다는 뜻입니다.

필드는 이름과 전달 위치로 비교하며 `body`와 `json`은 같은 위치로 봅니다. 중첩 속성과 배열 원소도 비교합니다. 한쪽에서만 객체의 속성 목록을 읽을 수 있으면 해당 필드 차이를 `unverified`로 표시합니다. 한 라우트에서 여러 필드의 호환성이 깨져도 한 건으로 셉니다. 라우트 삭제까지 검사하려면 `breaking`과 `removed`를 함께 지정하세요.

### 어떤 클라이언트를 확인해야 하나요?

API 제공 서비스와 클라이언트가 함께 있는 디렉터리에서 `--diff-impact`를 사용하면 삭제된 경로와 요청 호환성이 깨진 경로를 직접 호출하는 코드를 볼 수 있습니다. 기준 버전의 서비스 연결 정보를 사용하므로 삭제된 경로의 호출자도 찾을 수 있습니다.

```bash
noir scan . --diff-ref main --diff-impact -f markdown-table
noir scan ./new --diff-path ./old --diff-impact -f json
```

예를 들어 `POST /reports`에서 `locale`이 필수가 되면 **Candidate callers** 표에 웹 서비스의 `GET /export` 핸들러와 호출 위치 `web/app.js:10`이 표시될 수 있습니다. `path_exact`는 경로가 일치했다는 뜻입니다. 클라이언트가 이미 `locale`을 보내는지는 해당 줄에서 확인하세요. 호출자 후보는 `--fail-on` 판정에 영향을 주지 않습니다.

JSON의 `consumer_impact`는 API 제공 경로별로, 각 경로의 `candidate_callers`는 호출 프로젝트별로 묶입니다. 각 호출에는 호출자 경로와 일치 근거가 담기며 파일과 줄 번호도 확인할 수 있으면 표시됩니다. `evidence`가 `"evaluated"`이고 목록이 비어 있으면 일치하는 호출자가 없다는 뜻입니다. `"unavailable"`은 서비스 연결 정보가 부족하다는 뜻입니다. 예를 들어 제공 서비스의 프로젝트를 식별하지 못했거나 `--ai-context`에서 `sinks`를 제외한 경우입니다.

### CODEOWNERS로 담당자 찾기

`--codeowners`를 켜면 각 엔드포인트의 리포지토리 기준 소스 경로를 로컬 `CODEOWNERS` 파일과 대조해 담당자를 찾습니다(GitHub API 호출이나 리뷰어 알림 없음). GitHub의 파일 우선순위(`.github/CODEOWNERS`, `CODEOWNERS`, `docs/CODEOWNERS`)와 마지막으로 일치한 규칙이 우선하는 방식을 따르며, 담당자가 비어 있는 규칙으로 소유권을 해제하는 경우도 반영합니다.

```bash
noir scan ./services/billing --diff-ref main --codeowners -f markdown-table
noir scan . --diff-ref main --codeowners -f json
```

JSON 스캔·diff 보고서에서는 일치한 소스 파일별로 구분된 `ownership` 배열(`path`, `owners`, `pattern`, `source`)이 포함됩니다. Markdown diff 보고서에는 `Owners` 열이 추가되어 담당자와 일치한 경로를 표시하며, 지정된 담당자가 없으면 `-`로 나타납니다. 삭제된 경로는 가능한 경우 기준 버전의 `CODEOWNERS` 정보를 사용합니다. 소유권 정보는 `--fail-on` 판정에 영향을 주지 않습니다.

### JSON 및 YAML 출력

구조화된 출력이 필요하면 `-f json`이나 `-f yaml`을 쓰세요. 엔드포인트 목록 세 개(`added`, `removed`, `changed`)와 `changes` 목록이 들어 있습니다.

```json
{
  "added": [...],
  "removed": [...],
  "changed": [...],
  "changes": [
    {
      "method": "GET",
      "url": "/profile",
      "params_added": [],
      "params_removed": [{ "name": "token", "param_type": "header" }],
      "tags_added": [],
      "tags_removed": ["auth"],
      "auth_removed": true,
      "access_widened": [
        { "any_of": [{ "kind": "role", "value": "ADMIN" }], "source": "@PreAuthorize(\"hasRole('ADMIN')\")", "path": "src/AdminController.java", "line": 12 }
      ]
    }
  ],
  "errors": []
}
```

`changed`에는 현재 시점의 엔드포인트가 들어갑니다. `changes`에는 `changed`의 각 항목과 같은 순서로, 무엇이 달라졌는지를 담은 레코드가 하나씩 들어갑니다. `access_widened`에는 새 요구 조건이 더 이상 함축하지 않는 이전 절이, `access_unverified`에는 텍스트가 바뀐 읽지 못한 검사가 들어갑니다. 비어 있으면 둘 다 생략됩니다. `errors`에는 어느 쪽에서든 실패했거나 파일을 건너뛴 분석기가 `-f json`과 같은 형태로 들어갑니다. `removed`에 있는 엔드포인트가 이 때문에 빠졌을 수도 있습니다.

### Markdown 및 SARIF 출력

`-f markdown-table`은 diff를 풀 리퀘스트 코멘트 형태로 보여줍니다. 분석기 실패가 있으면 그 목록, 개수 요약 표, 인증이 빠진 라우트, 접근이 넓어진 라우트, 그리고 추가/삭제/변경된 엔드포인트 표가 차례로 나옵니다.

`-f sarif`는 코드 스캐닝용으로 새로 생긴 공격 표면을 보고합니다. 추가된 엔드포인트와 새 파라미터는 note, 인증이 빠지거나 접근이 넓어지거나 요청 호환성이 깨진 라우트는 warning, 텍스트가 바뀐 읽지 못한 검사는 note입니다. 삭제된 엔드포인트는 리뷰 대상 코드에 가리킬 줄이 없어서 제외합니다. 다른 출력 형식에는 그대로 나옵니다.

`-f toml`도 쓸 수 있습니다. 그 밖의 `-f`는 경고와 함께 텍스트 diff로 출력됩니다.

## Diff 결과로 CI 실패시키기

`--fail-on`을 주면 리포트를 쓴 뒤, diff에 지정한 종류가 하나라도 있을 때 종료 코드 `3`으로 끝납니다.

```bash
noir scan . --diff-ref origin/main --fail-on auth-removed,added -f markdown-table -o diff.md
```

| 종류 | 조건 |
|---|---|
| `added` | 이전에는 없던 엔드포인트가 생김 |
| `removed` | 이전에 있던 엔드포인트가 사라짐 |
| `changed` | 양쪽에 모두 있는 엔드포인트의 파라미터, 요청 제약, 태그, 접근 요구 조건이 달라짐 |
| `breaking` | 양쪽에 모두 있는 라우트에서 요청 호환성이 깨지는 변경이 하나 이상 확인됨 |
| `auth-removed` | `auth` 태그가 있던 엔드포인트에서 태그가 사라짐 |
| `access-widened` | 이전에 요구하던 조건을 엔드포인트가 더 이상 요구하지 않음 |

`access-widened`는 텍스트만 바뀐 읽지 못한 검사(`access_unverified`)에는 걸리지 않고, 사라진 요구 조건에만 걸립니다. `auth-removed`와 `access-widened`는 auth 태거 결과에 의존합니다. `-T`와 `--use-taggers`를 둘 다 주지 않았다면 Noir가 모든 태거를 켭니다. `--use-taggers` 목록에 auth 태거가 없으면 auth 태거를 목록에 더합니다. 실패 사유는 `--no-log`여도 stderr로 출력됩니다. 종료 코드 `1`은 여전히 사용법 오류, `2`는 `--strict`의 불완전 스캔이며 `2`가 `3`보다 우선합니다.

같은 검사를 로컬의 git `pre-push` 훅에서도 쓸 수 있습니다.

```bash
#!/bin/sh
exec noir scan . --diff-ref origin/main --fail-on auth-removed --no-log
```

풀 리퀘스트 워크플로 전체 예시는 [GitHub Action](../../github_action/)을 참고하세요.

CI에서는 `added`와 `changed` 엔드포인트만 DAST 스캐너에 넘겨 바뀐 공격 표면만 테스트할 수도 있습니다.
