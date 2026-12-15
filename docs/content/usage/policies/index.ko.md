+++
title = "API 정책"
description = "CI에서 한 번의 스캔으로 OpenAPI 문서화와 경로 버전 규칙을 검사합니다."
weight = 3
+++

프로젝트 루트에 아래 내용을 `.noir-policy.yml`로 저장하고 `noir check --policy .noir-policy.yml .`을 실행합니다. Noir는 `--policy`로 직접 지정한 정책만 읽습니다.

```yaml
version: 1
rules:
  - id: public-api-documented
    match:
      url: "/public/**"
    require:
      seen_in: openapi
    severity: error
  - id: public-api-versioned
    match:
      url: "/public/**"
      seen_in: code
    require:
      url: "/public/v[0123456789]/*"
    severity: warning
```

첫 번째 규칙은 공개 경로가 OpenAPI 문서에 있어야 한다고 정합니다. 두 번째 규칙은 코드에 구현된 공개 경로에 `v1`처럼 한 자리 숫자로 된 버전 구간이 없으면 경고합니다. 프로젝트의 버전 표기법에 맞게 URL 패턴을 바꿀 수 있습니다.

## 예제 실행하기

Noir 저장소에서 바이너리를 빌드한 뒤 각 명령을 따로 실행해 보세요.

```sh
demo=spec/functional_test/fixtures/policy
./bin/noir check --policy "$demo/policy.yml" "$demo/clean"
./bin/noir check --policy "$demo/policy.yml" "$demo/warning"
./bin/noir check --policy "$demo/policy.yml" "$demo/error"
./bin/noir check --policy "$demo/policy.yml" "$demo/error" --exclude-techs oas2,oas3
```

| 디렉터리 | 예상 결과 | 종료 코드 |
|---|---|---|
| `clean` | OpenAPI에 `GET /public/v1/books`가 있어 두 규칙을 통과합니다. | 0 |
| `warning` | OpenAPI에 `GET /public/books`가 있어 버전 경고만 나옵니다. | 0 |
| `error` | 문서의 paths가 비어 있어 같은 경로에 문서화 오류와 버전 경고가 모두 나옵니다. | 3 |
| `error`에서 OpenAPI 분석기 둘 다 비활성화 | 문서화 여부는 평가할 수 없으며 버전 경고는 그대로 나옵니다. | 2 |

## 버전 1 규칙

정수 `version: 1`과 비어 있지 않은 `rules` 목록을 사용합니다. 각 규칙에는 고유한 `id`(영문자, 숫자, 마침표, 밑줄, 하이픈), `severity`(`error` 또는 `warning`), 비어 있지 않은 `match`와 `require` 매핑이 필요합니다. 알 수 없는 필드, 중복 키, `!env` 같은 사용자 정의 YAML 태그, 잘못된 값이 있으면 스캔 전에 중단합니다.

- 같은 경로가 모든 `match` 조건을 만족할 때만 해당 규칙을 적용합니다. `method`, `protocol`, `tech`, `seen_in`에는 비어 있지 않은 문자열이나 YAML 목록을 씁니다. 목록에서는 하나만 일치해도 됩니다. 메서드는 대소문자를 구분하지 않으며 여러 개를 지정할 때는 `[GET, POST]`처럼 씁니다. `tech`에는 `noir list techs`에 나오는 정확한 키를 사용합니다. 예를 들어 `python_flask`는 유효하며 스캔 별칭인 `flask`는 허용하지 않습니다. 뷰는 `code`, `spec`, `gateway`, `traffic` 중에서 고릅니다. 병합된 경로는 모든 기술을 유지합니다.
- `match.url`, `match.path`, `require.url`은 각각 패턴 하나를 받으며 쉼표도 패턴에 포함됩니다. `noir query`와 같이 `*`, `?`, `[`가 있으면 글로브로, 나머지는 부분 문자열로 비교합니다. 별표는 슬래시를 넘을 수 있습니다. 상대 소스 경로 글로브는 어느 디렉터리 경계에서나 시작할 수 있습니다.
- `require`에는 `url`과 `seen_in` 중 하나 또는 둘 다 지정하며 모든 조건을 충족해야 합니다. `require.seen_in`은 값 하나를 받습니다. `openapi`는 병합된 경로에 OAS 2 또는 3 작업이 있어야 통과합니다. `spec`은 gRPC를 포함한 모든 명세 형식을 인정합니다.
- 경로의 출처 정보가 없거나, 분석기가 꺼졌거나, 문서를 읽지 못했거나, 사용할 문서가 없으면 문서화 여부를 평가하지 못할 수 있습니다. OpenAPI의 빈 paths 매핑도 유효한 근거입니다. 다른 파일에서 오류가 나도 이미 확인한 작업은 인정합니다. `spec`은 명세 근거가 있고 관련 스캔 오류가 없을 때만 누락으로 판정합니다. URL 검사는 별도로 진행합니다.

## CI에서 실행하기

Noir가 설치된 환경에서 저장소 체크아웃 후 다음 단계를 실행합니다. 검사에 실패해도 JSON 보고서를 출력하고 원래 종료 코드를 반환합니다.

```yaml
- name: Check API policy
  shell: bash
  run: |
    status=0
    noir check --policy .noir-policy.yml -f json . > policy.json || status=$?
    cat policy.json
    exit "$status"
```

내장 기본값으로 로컬 스캔을 한 번 실행하며 사용자 스캔 설정은 읽지 않습니다. 범위는 `--only-techs`, `--exclude-techs`, `--exclude-path`로 지정할 수 있습니다. 모든 규칙이 같은 결과를 사용합니다. `--only-techs`로 선택한 기술을 `--exclude-techs`로 모두 제외하면 서로 다른 별칭을 사용했더라도 명령 사용 오류로 처리합니다.

선택한 경로가 없는 규칙은 텍스트에서 `unmatched`로 표시되고 JSON의 `unmatched_rules` 배열에 ID가 기록됩니다. 이 사유만으로 CI가 실패하지는 않습니다. 일치하는 경로를 예상했다면 선택 조건과 스캔 범위를 확인하세요. 평가 불가는 경로가 선택됐지만 조건을 판단할 근거가 부족한 경우를 뜻합니다.

기본 텍스트 보고서와 `-f json`에는 규칙 ID, 심각도, 메서드, URL, 사유와 확인 가능한 소스 경로 및 줄 번호가 표시됩니다. JSON은 `violations`, `unevaluated`, `scan_errors`를 구분합니다. 진단 메시지는 표준 오류에 기록합니다. 입력 오류가 있으면 보고서를 만들기 전에 종료할 수 있습니다.

| 종료 코드 | 의미 |
|---|---|
| 0 | 모든 평가를 마쳤고 오류가 없습니다. 경고만 있어도 통과합니다. |
| 1 | 디렉터리 누락 등으로 스캔 입력 검증에 실패했습니다. |
| 2 | 정책이나 명령 사용법이 잘못됐거나, 평가할 수 없는 조건 또는 스캔 누락이 있습니다. |
| 3 | 오류 등급 위반이 하나 이상 있습니다. 전체 보고서를 출력한 뒤 평가 불가보다 우선해 이 코드를 반환합니다. |
