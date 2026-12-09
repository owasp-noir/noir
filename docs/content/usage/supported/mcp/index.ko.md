+++
title = "MCP 서버"
description = "Noir가 Python·TypeScript SDK로 작성된 Model Context Protocol 서버의 tool, resource, prompt를 보고하는 방식을 설명합니다."
weight = 8
sort_by = "weight"

+++

Noir는 Model Context Protocol(MCP) 서버가 클라이언트에 제공하는 기능을 보고합니다. tool의 인자는 모델이 고르고, 그 근거가 외부인이 쓴 텍스트인 경우도 많습니다. 이 인자도 HTTP 파라미터처럼 셸, 파일 경로, SQL 쿼리, 외부 요청까지 닿을 수 있습니다.

tool, resource, prompt 하나가 엔드포인트 하나이며, 각각이 받는 입력을 함께 기록합니다.

## 엔드포인트 모델

MCP 진입점은 `method = "MCP"`, `protocol = "mcp"`인 엔드포인트입니다. URL은 서버와 기능을 가리킵니다.

| URL 형태 | 의미 |
|---|---|
| `mcp://<server>/tools/<name>` | 클라이언트가 호출할 수 있는 tool |
| `mcp://<server>/resources/<name>` | 클라이언트가 읽을 수 있는 resource 또는 resource 템플릿 |
| `mcp://<server>/prompts/<name>` | 클라이언트가 요청할 수 있는 prompt |

서버 이름은 코드에 선언된 이름입니다(`FastMCP("weather")`, `new McpServer({ name: "weather" })`). 이름을 읽지 못하면 서버가 바인딩된 변수 이름을 쓰고, TypeScript에서는 패키지 이름을 씁니다. URL을 깨뜨리는 문자는 `-`로 바뀌므로 `Demo Server`는 `Demo-Server`가 됩니다. 선언된 이름은 `metadata.server`에 남습니다.

입력은 파라미터로 기록됩니다.

| param_type | 의미 |
|---|---|
| `json` | tool이나 prompt의 인자 |
| `path` | resource URI 템플릿의 변수(`users://{user_id}/profile`) |
| `query` | resource URI 템플릿의 쿼리 변수(`search://docs{?q,page}`) |

resource 자체의 URI나 URI 템플릿은 `metadata.uri`에 있습니다.

```
MCP mcp://weather/tools/get_forecast
  ○ body: {"city":"","days":""}

MCP mcp://weather/resources/station
  ○ path: station_id
  ○ uri: stations://{station_id}/latest
```

스캔 범위 밖 패키지에서 가져온 상수처럼 Noir가 문자열로 읽지 못한 이름으로 등록된 tool도 보고합니다. 이때 URL의 마지막 세그먼트는 중괄호로 감싼 표현식이고(`mcp://ctx/tools/{TOOL_NAME}`), 엔드포인트에 `resolution: {name: unresolved}`가 붙습니다.

## 지원 SDK

| 언어 | 기술 | 읽는 내용 |
|---|---|---|
| Python | `python_fastmcp` | [FastMCP](https://gofastmcp.com)와 공식 SDK의 `mcp.server.fastmcp`: `@mcp.tool`, `@mcp.resource`, `@mcp.prompt`, 호출형 `mcp.tool(name="x")(fn)`과 `mcp.tool(fn)`, `mcp.add_tool(fn)`. `@mcp.custom_route`로 추가한 HTTP 라우트는 일반 HTTP 엔드포인트로 보고합니다. |
| Python | `python_mcp` | 공식 `mcp` 패키지: 같은 데코레이터를 쓰는 `MCPServer`, 그리고 tool을 `Tool(name=..., inputSchema={...})`로 선언하는 저수준 `Server`. |
| JavaScript / TypeScript | `js_mcp` | 공식 SDK(`@modelcontextprotocol/sdk`, `@modelcontextprotocol/server` 모두): `registerTool`, `registerResource`, `registerPrompt`, 이전 방식인 `tool`, `resource`, `prompt` 오버로드, 그리고 tool이 `name`과 `inputSchema`를 가진 객체로 선언되는 저수준 `Server`. |
| Go | `go_mcp` | 공식 Go SDK의 `AddTool`, `AddPrompt`, `AddResource`, `AddResourceTemplate` 등록과 Go 구조체 또는 명시적 스키마로 선언한 도구 입력을 읽습니다. |
| C# | `cs_mcp` | 공식 C# SDK의 assembly 검색 또는 제네릭 등록으로 등록한 `McpServerTool`, `McpServerPrompt`, `McpServerResource` 메서드와 클라이언트 인자를 읽습니다. |
| Java | `java_mcp` | 공식 SDK의 동기·비동기 기능 선언과 Tool, Prompt, Resource, ResourceTemplate 생성 코드를 읽습니다. JSON Schema 또는 Map으로 선언한 도구 입력을 수집합니다. |
| Kotlin | `kotlin_mcp` | SDK Server의 `addTool`, `addPrompt`, `addResource`, `addResourceTemplate` 등록과 ToolSchema 속성을 읽습니다. |
| Rust | `rust_mcp` | rmcp의 `#[tool]`·`#[prompt]` 메서드, `Parameters<T>` 구조체 필드, ServerHandler의 리소스 목록 선언을 읽습니다. |

인자는 Python에서는 함수 시그니처에서, TypeScript에서는 입력 스키마(Zod shape, `z.object({...})`, JSON Schema 리터럴)에서 읽습니다. FastMCP의 `Context`처럼 프레임워크가 주입하는 파라미터는 인자가 아닙니다.

등록 코드는 서버를 만드는 곳과 떨어져 있는 경우가 많습니다. Python에서는 다른 모듈에서 import한 서버, 함수 인자로 받은 서버, `self`에 보관한 서버, SDK 서버 클래스의 서브클래스로 만든 서버를 따라갑니다. TypeScript에서는 SDK에 의존하는 패키지의 모든 파일을 읽고, 워크스페이스 패키지 하나를 거쳐 SDK에 의존하는 패키지도 읽습니다.

## 조회

```bash
# 모든 tool, resource, prompt
noir query --protocol mcp .

# 인자가 명령 실행, 파일, 외부 요청에 닿는 tool
noir query --protocol mcp --sink command_exec,file_io,outbound_http .

# tool 하나를 핸들러와 sink까지 추적
noir trace "MCP mcp://weather/tools/get_forecast" .

# tool을 추가하는 pull request를 실패 처리
noir scan . --diff-ref origin/main --fail-on added
```

## 출력 동작

MCP 엔드포인트는 구조화된 인벤토리(JSON, JSONL, YAML, TOML, SARIF, Markdown table, mermaid, HTML)에 남습니다. HTTP 형태의 출력과 전송(cURL, HTTPie, PowerShell, OpenAPI 2.0 / 3.0, Postman, 능동 프로브 / 프록시 전송)에서는 빠집니다. 클라이언트가 JSON-RPC로 접근하므로 적어 둘 HTTP 요청이 없기 때문입니다.

## 참고 및 한계

* 자체 추상화로 tool을 등록하는 서버(`defineTool` 헬퍼, 시작 시점에 모으는 tool 클래스)는 따라가지 않습니다.
* 서버나 트랜스포트에 설정한 인증은 tool별 guard로 붙지 않습니다.
* 저수준 API에서는 tool의 핸들러가 공용 호출 핸들러의 분기 하나이므로, 이런 tool에는 핸들러와 callee가 없습니다.
