+++
title = "문제 해결"
description = "OWASP Noir를 쓰다 자주 겪는 문제와 해결 방법."
weight = 2
sort_by = "weight"

+++

{% mascot(mood="anger") %}
어디서 막혔어? 아래에서 지금 겪는 증상부터 찾아보자. 플래그 하나만 바꿔도 해결되는 경우가 많아.
{% end %}

## 엔드포인트가 발견되지 않음

**증상:** Noir는 실행되는데 엔드포인트가 0개로 나옵니다.

- 올바른 디렉터리를 지정했는지 확인하세요: `noir scan ./your-app`
- 프레임워크가 지원되는지 확인하세요: `noir list techs`
- 로그의 탐지 단계를 확인하세요. 탐지된 기술이 하나씩 나옵니다. `No technologies detected`가 나오면 `-t`로 프레임워크를 직접 지정하세요: `noir scan . -t rails`
- 지원하지 않는 프레임워크라면 [AI 기반 분석](@/get_started/ai_power/index.ko.md)으로 엔드포인트를 찾으세요
- 로그에 `Skipped N media/large files out of M total files`가 있는지 확인하세요. 10MB가 넘는 소스 파일과 64MB가 넘는 명세 파일(OpenAPI 등)은 건너뜁니다. `NOIR_MAX_FILE_SIZE`와 `NOIR_MAX_SPEC_FILE_SIZE`로 기준을 올리세요: `NOIR_MAX_SPEC_FILE_SIZE=128MB noir scan .`
  (값은 `5242880` 같은 바이트 숫자나 `500K`, `5MB`, `1G` 같은 단위로 씁니다. 읽을 수 없는 값이면 기본값을 쓰고, 명세 파일 기준은 `NOIR_MAX_FILE_SIZE`보다 작아지지 않습니다)

## 스캔이 너무 오래 걸림

**증상:** 대규모 코드베이스에서 Noir가 오래 걸립니다.

- `--only-techs`로 지정한 탐지기만 실행하고 나머지는 건너뛰세요: `noir scan . --only-techs rails`
  (`--techs`는 다릅니다. 탐지 범위를 좁히지 않고 분석 대상에 기술을 추가합니다)
- 탐지됐지만 필요 없는 프레임워크의 분석기는 `--exclude-techs`로 건너뛰세요(로그에 `(skip)`으로 표시됩니다)
- `--exclude-path`로 vendor·생성 코드 트리를 건너뛰세요: `--exclude-path "vendor/*,**/node_modules/**"`
- AI 응답은 캐시되므로 같은 코드를 다시 스캔하면 더 빠릅니다
- `NOIR_PARSE_TIMEOUT_MS`는 tree-sitter가 파일 하나를 파싱하는 시간 제한입니다(기본값 `10000`, 10초). 제한을 넘은 파일만 빠지고 스캔은 계속됩니다. 값을 줄이면 느린 파일을 더 빨리 포기하지만, 그 파일의 엔드포인트는 놓칩니다
- `NOIR_PARSER_MAX_DEPTH`는 import를 따라가는 깊이를 제한합니다. 이 제한은 Flask와 Quart 분석이 import를 따라가는 깊이와 Symfony YAML 라우트 임포트 확장 깊이 모두에 적용됩니다(기본값은 제한 없음). Flask와 Quart의 경우 `0`은 시작 파일만, `1`은 직접 import한 파일까지 읽습니다. Symfony의 경우 `routes.yaml`에서 시작할 때 `0`은 `a.yaml` 앞에서 멈추고, `1`은 `routes.yaml → a.yaml → b.yaml` 체인에서 `a.yaml`은 읽지만 `b.yaml`은 읽지 않습니다. 값을 줄이면 빨라지지만, 더 깊은 import 뒤에 있는 엔드포인트를 놓칠 수 있습니다. 이 설정은 중첩 YAML 임포트 확장만 제어하며, 파일 탐색이나 모든 PHP 컨트롤러 스캔을 제한하지 않습니다

## AI 제공업체 연결 오류

**증상:** `--ai-provider`를 쓰면 오류가 납니다.

- `NOIR_AI_KEY`, `--ai-key-file`, `--ai-key` 중 하나로 넘긴 API 키가 맞는지 확인하세요
- 로컬 제공업체(Ollama, vLLM, LM Studio)라면 서버가 실행 중인지 확인하세요
- [AI 제공업체](@/usage/ai_providers/_index.ko.md) 비교표에서 기본 호스트를 확인하세요
- 직접 띄운 엔드포인트라면 전체 URL을 쓰세요: `--ai-provider=http://your-server:port`
- ACP 제공업체라면 `NOIR_ACP_RAW_LOG=1`을 설정해 에이전트의 원본 로그를 보세요

**증상:** AI 분석이 멈춰 있거나, 모델이 아직 생성 중인데 중단됩니다.

- 호스트에 연결할 수 없으면 `NOIR_AI_CONNECT_TIMEOUT`(기본 10초) 후에, 요청은 받았지만 응답이 오지 않으면 `NOIR_AI_TIMEOUT`(기본 300초) 후에 실패합니다
- 느린 로컬 모델이 실제로 더 오래 걸린다면 `NOIR_AI_TIMEOUT`을 늘리고, 대신 번들을 작게 보내려면 `--ai-max-token`을 낮추세요
- 요청 한도 초과(HTTP 429)와 일시적인 게이트웨이 오류(502, 503 등)는 백오프를 두고 재시도하며, 최대 3번까지 시도합니다. 경고가 계속되면 `--concurrency`를 낮추거나 `--ai-max-requests`로 요청 수를 제한하세요
- 모델이 생성하는 동안 유휴 연결을 끊는 프록시나 게이트웨이가 있다면 `--ai-stream`을 추가하세요(OpenAI 호환 제공업체)

## 스캔이 메모리를 너무 많이 씀

**증상:** 큰 저장소를 스캔하면 Noir가 메모리를 많이 씁니다.

- 분석기들은 파일 내용 캐시를 같이 쓰고, 캐시 크기는 기본 512MB로 제한됩니다. `NOIR_CONTENT_CACHE_MAX_MB`(MB 단위)로 줄이세요: `NOIR_CONTENT_CACHE_MAX_MB=128 noir scan .`
- `NOIR_CONTENT_CACHE_MAX_MB=0`이나 `NOIR_CONTENT_CACHE_DISABLE=true`로 캐시를 끌 수 있습니다. 그러면 파일을 매번 디스크에서 읽습니다
- 캐시를 줄이면 메모리는 덜 쓰지만 스캔이 느려질 수 있습니다

## Docker 권한 문제

**증상:** Docker로 실행하면 권한 거부 오류가 납니다.

- 디렉터리가 제대로 마운트되었는지 확인하세요: `docker run --rm -v $(pwd):/tmp ghcr.io/owasp-noir/noir:latest noir scan /tmp`
- SELinux 시스템에서는 볼륨 마운트에 `:z`를 추가하세요: `-v $(pwd):/tmp:z`

## 셸 자동완성이 동작하지 않음

**증상:** 설치 후 탭 자동완성이 동작하지 않습니다.

- Homebrew(`brew install noir` 또는 `owasp-noir/noir` tap)로 설치했다면 bash, zsh, fish 자동완성이 자동으로 설정됩니다. 새 셸을 여세요
- 수동 설정은 [셸 자동완성](@/usage/configurations/shell-completion/index.ko.md)을 참조하세요
- 설정 후 셸을 다시 시작하거나 `source ~/.zshrc`(또는 쓰는 셸에 맞는 명령)를 실행하세요

## 더 도움이 필요하다면

- [GitHub 이슈](https://github.com/owasp-noir/noir/issues)를 열어주세요
- [팀에 연락하는 다른 방법](@/contributing/contributors/index.ko.md#연락하기)을 확인하세요
