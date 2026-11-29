+++
title = "지원되는 기술"
description = "Noir가 지원하는 기술: 프로그래밍 언어, 프레임워크, API 명세."
weight = 1
sort_by = "weight"

+++

Noir가 분석할 수 있는 대상:

*   **[언어 및 프레임워크](language_and_frameworks/)**: Noir가 엔드포인트와 파라미터를 추출하는 프로그래밍 언어와 웹 프레임워크.
*   **[명세](specification/)**: OpenAPI(Swagger), RAML, HAR 등 Noir가 파싱할 수 있는 API·데이터 명세 형식.
*   **[Callee 커버리지](callee_coverage/)**: AI SAST와 코드 리뷰에 쓸 1-hop 핸들러 callee를 가능한 범위에서 내보내는 프레임워크.
*   **[AI 컨텍스트](ai_context_coverage/)**: `--ai-context`로 각 엔드포인트의 guard, source, sink, validator, signal을 AI 리뷰용 컨텍스트 객체 하나로 집계.
*   **[모바일 앱](mobile/)**: Android·iOS 앱의 딥링크 진입점(커스텀 스킴, 인텐트, 유니버설 링크)을 추출해 이를 처리하는 코드와 연결하는 방식.
*   **[CLI 앱](cli/)**: 21개 언어의 CLI 프로그램에서 커맨드라인 공격 표면(서브커맨드, 플래그, 위치 인자, 읽는 환경 변수)을 찾아내는 방식.
*   **[MCP 서버](mcp/)**: Python·TypeScript SDK로 작성된 Model Context Protocol 서버의 tool, resource, prompt를 보고하는 방식.

## 기술 검증 등급

스코어보드를 실행할 때마다 `core` 기술의 분석 결과를 실제 저장소의 특정 커밋에 있는 API 명세와 비교합니다. `extended` 기술은 테스트 픽스처로 검증합니다. 측정에 사용한 저장소와 결과는 [API 일치도 스코어보드](../accuracy/)에서 확인할 수 있습니다.
