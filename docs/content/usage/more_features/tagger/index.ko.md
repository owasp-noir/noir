+++
title = "태거로 컨텍스트 분석하기"
description = "엔드포인트와 파라미터에 태그를 붙여 기능과 보안 위험 지점을 표시합니다."
weight = 3
sort_by = "weight"

+++

태거는 엔드포인트와 파라미터에 태그를 붙입니다. 태그는 엔드포인트가 무슨 일을 하는지, 어디가 위험할 수 있는지를 알려 줍니다. 예를 들어 SQL 인젝션에 취약할 수 있는 파라미터나 로그인 엔드포인트가 그렇습니다.

{% mascot(mood="inspect") %}
태그는 내 돋보기야. `redirect_url` 같은 파라미터에 붙은 `ssrf` 태그를 보면 어느 핸들러부터 살펴볼지 감이 올 거야.
{% end %}

<img src="./tagger.png" alt="엔드포인트에 태그가 붙은 Noir 출력. GET /token에는 oauth, GET /api/me에는 sqli 태그가 붙어 있습니다." width="769" height="172" loading="lazy" decoding="async">

## 사용법

태거는 기본으로 꺼져 있습니다. `--verbose`, `--ai-context`, `-f only-tag`, `-f access-matrix`를 주면 모두 켜집니다. 직접 고르려면 다음 플래그를 쓰세요.

**모든 태거 활성화** (`-T` / `--use-all-taggers`)

```bash
noir scan <BASE_PATH> -T
# 같은 명령: noir scan <BASE_PATH> --use-all-taggers
```

**특정 태거만 활성화** (`noir list taggers`로 목록 확인)

```bash
noir scan <BASE_PATH> --use-taggers hunt,oauth
```

## 커스텀 태그 규칙

내부 라우트, 결제 모듈, 파트너 API처럼 내 코드베이스에서 중요한 것을 태깅하려면 YAML로 태그 규칙을 작성해 `--tagger-rules`로 넘깁니다. 이 플래그는 규칙 파일이나 디렉터리를 받고(디렉터리는 `*.yml` / `*.yaml`을 찾습니다), 여러 번 쓸 수 있습니다. 이렇게 불러온 규칙은 항상 실행되므로 `-T`를 함께 줄 필요가 없고, `-T`나 `--use-taggers`로 고른 태거와 함께 실행됩니다.

```yaml
# team-rules/internal.yml
key: internal_api
name: Internal API Tagger
summary: Flags routes the public gateway never exposes
order: 115
tag:
  tagger: Internal
  description: Internal-only route; must not be reachable from the public gateway.
match:
  any:
    - path_segment: [internal, ops]
    - param: { type: header, name: x-internal-token }
examples:
  match: [{ url: /internal/health }]
  no_match: [{ url: /api/internals }]
```

```bash
noir scan <BASE_PATH> --tagger-rules ./team-rules
noir list taggers --tagger-rules ./team-rules   # 스캔 없이 규칙과 examples만 확인
```

매번 불러오려면 설정 파일에 `tagger_rules_path`를 지정하세요. 규칙 파일 형식이 잘못됐거나 `key`가 다른 태거와 겹치면 스캔이 시작되기 전에 파일 이름과 함께 멈춥니다. `examples`가 적힌 대로 동작하지 않으면 경고를 출력합니다. 조건 전체는 [규칙 형식](https://github.com/owasp-noir/noir/blob/main/src/tagger/rules/README.md)에 있습니다. 내장 YAML 태거인 `login`, `payment`, `export`, `cron` 규칙에서 어떤 엔드포인트에 태그가 붙는지 예시로 확인할 수 있습니다. [내장 YAML 규칙](https://github.com/owasp-noir/noir/tree/main/src/tagger/rules)

## 출력

태그는 엔드포인트와 각 파라미터의 `tags` 배열에 들어갑니다. 태그마다 필드가 세 개 있습니다:

| 필드 | 의미 |
|---|---|
| `name` | 짧은 식별자. 예: `sqli`, `oauth` |
| `description` | 사람이 읽는 설명 |
| `tagger` | 태그를 붙인 태거. 예: 취약점 패턴은 `Hunt`, 인증 흐름은 `Oauth` |

```json
{
  "url": "/token",
  "method": "GET",
  "params": [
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
    }
  ],
  "protocol": "http",
  "tags": [
    {
      "name": "oauth",
      "description": "Suspected OAuth endpoint for granting 3rd party access.",
      "tagger": "Oauth"
    }
  ]
}
```

엔드포인트 태그는 AI 컨텍스트에도 신호로 들어가, AI 리뷰어가 읽는 엔드포인트별 요약에 함께 나옵니다.

## 태그 분류

현재 목록은 `noir list taggers`로 확인하세요.

| 분류 | 태거 | 태그를 붙이는 대상 |
|---|---|---|
| 파라미터 취약점 클래스 | `hunt` | 이름이 알려진 위험 패턴과 맞는 파라미터(`sqli`, `ssrf`, `idor`, `file-inclusion`, `command-injection` 등) |
| 프로토콜 / 인터페이스 | `graphql`, `soap`, `websocket`, `mcp`, `cors`, `rpc` | 해당 프로토콜이나 인터페이스를 쓰는 엔드포인트 |
| 인증 & 토큰 | `oauth`, `jwt` | OAuth와 JWT 인증 엔드포인트 |
| 프레임워크별 인증 | `django_auth`, `flask_auth`, `fastapi_auth`, `python_misc_auth`, `spring_auth`, `jaxrs_auth`, `quarkus_auth`, `micronaut_auth`, `java_misc_auth`, `ktor_auth`, `scala_auth`, `express_auth`, `nestjs_auth`, `hono_auth`, `nextjs_auth`, `adonisjs_auth`, `medusa_auth`, `socketio_auth`, `js_misc_auth`, `go_auth`, `rust_auth`, `ruby_auth`, `php_auth`, `aspnet_auth`, `fastendpoints_auth`, `elixir_auth`, `swift_auth`, `crystal_auth`, `perl_auth` | 로그인이 필요한 엔드포인트에 `auth` 태그. `nestjs_auth`와 `ruby_auth`는 역할이나 정책 검사가 걸린 라우트에 `authz`도 붙입니다 |
| 엔드포인트 용도 | `login`, `payment`, `pii`, `webhook` 등 | [엔드포인트 용도 목록](#엔드포인트-용도) 참고 |
| 프레임워크 보호 장치와 위험 | `rails_security`, `spring_security`, `rust_security`, `go_security` | 보안 설정과, 꺼진 안전한 기본값(아래 참고) |

`rpc`는 엔드포인트 하나에서 여러 메서드를 호출할 수 있는 JSON-RPC·XML-RPC 인터페이스를 표시합니다.

### 엔드포인트 용도

이 태그는 엔드포인트의 용도를 알려 주므로, 리뷰어가 중요한 것부터 볼 수 있습니다. 태그 이름은 태거 이름과 같습니다.

| 태그 | 표시하는 대상 | 확인할 점 |
|---|---|---|
| `account_recovery` | 비밀번호 재설정/변경, 이메일 변경, MFA/OTP, 본인 확인 엔드포인트. 계정 탈취가 주로 일어나는 곳입니다 | 리셋 토큰 유출, 재설정 링크의 host-header 인젝션, 계정 열거, 레이트 리밋 부재 |
| `address` | 우편·배송 주소 | 저장된 주소의 조회·변경 권한과 개인정보 노출 |
| `admin` | 관리자·특권 라우트(`/admin`, 권한을 바꾸는 파라미터) | 접근 제어 우회와 권한 상승 |
| `api_docs` | API 문서/스키마 엔드포인트(Swagger, OpenAPI, GraphiQL, ReDoc, WSDL) | API 전체를 보여 주고, 인증 없이 열려 있는 경우가 많습니다 |
| `api_key` | API 키 관리 | 키 노출과 다른 사용자의 키에 대한 접근 제어 |
| `approval` | 승인·반려 워크플로 | 필수 승인 단계, 승인자 권한, 승인 후 변경 |
| `audit` | 감사 로그와 활동 기록 | 조회 권한과 로그 변경 방지 |
| `backup` | 백업·복원·데이터 덤프 | 백업 데이터 노출과 복원 권한 |
| `bulk` | 배치·일괄 처리 | 항목별 권한 검사, 요청 크기 제한, 일괄 수정이 가능한 필드 |
| `cache` | 캐시 조회·무효화 | 캐시된 데이터의 접근 제어와 캐시 삭제 권한 |
| `calendar` | 캘린더·이벤트 일정 | 일정 상세 접근 권한과 비공개 구독 링크의 폐기 |
| `captcha` | 캡차 발급·검증 | 서버 측 응답 검증과 챌린지 재사용 방지 |
| `comment` | 댓글·리뷰·답글 | 콘텐츠 정화, 스팸 방지, 수정·삭제 권한 |
| `consent` | 약관·동의 기록 | 동의 내역의 변경 권한과 부여하는 스코프의 범위 |
| `cron` | 예약 작업 실행 | 스케줄러 인증과 반복·동시 실행의 안전성 |
| `crypto` | 암복호화, 서명, 해시, 키 관리를 하는 엔드포인트 | 약한 알고리즘, 패딩/서명 오라클, IV·salt 재사용, 키 노출 |
| `debug` | 디버그·진단·내부 전용 엔드포인트(디버그 콘솔/토글, 프로파일러, actuator/management, pprof, heap/thread dump, `/internal` API) | 외부에 열려 있으면 안 됩니다. 정보 노출과 위험한 진단 동작을 확인하세요 |
| `device` | 기기·푸시 토큰 등록 | 기기와 계정의 연결 권한, 사용하지 않는 토큰의 해제 |
| `export` | 데이터 내보내기·다운로드 | 내보내는 레코드의 접근 권한과 CSV 수식 처리 |
| `feed` | RSS·Atom 피드와 활동 피드 | 비공개 콘텐츠 필터링과 구독 링크의 폐기 |
| `file` | 저장된 파일·첨부파일 | 파일 소유권 검사와 안전한 경로 처리 |
| `file_upload` | 파일 업로드 엔드포인트 | 무제한 업로드, 경로 탐색, 악성 파일 처리 |
| `gift` | 선물 발송·수령 | 수신자 확인과 중복 수령 방지 |
| `health` | 서비스 상태·활성·준비 확인 | 내부 정보와 의존 서비스 상태 노출 |
| `identity_verification` | 본인인증 흐름 | 인증 제공자와의 서버 측 검증 및 식별정보 보호 |
| `image` | 이미지 크기 조정·자르기·썸네일 | 처리 크기 제한과 이미지 출처의 안전한 처리 |
| `inventory` | 재고 수량·창고 관리 | 수량 검증, 동시 갱신, 창고 접근 권한 |
| `invite` | 초대 발송·수락 | 토큰 만료, 지정된 수신자, 초대 역할을 부여할 권한 |
| `legacy` | 레거시·지원 중단 예정 엔드포인트 | 현재 기준의 접근 제어와 라우트를 유지할 필요가 있는지 여부 |
| `llm` | LLM을 사용하는 채팅·완성·임베딩 엔드포인트 | 프롬프트 인젝션, 컨텍스트 노출, 요청 한도, 안전한 응답 처리 |
| `location` | 위치·지리 정보 | 위치 기록의 접근 권한과 좌표 정밀도 |
| `login` | 로그인·가입·로그아웃 | 요청 횟수 제한, 계정 열거, 로그아웃 CSRF |
| `member` | 회원 관리와 계정 상태 변경 | 회원 열거, 회원 정보 수정 권한, 잠금·휴면 상태 처리 |
| `messaging` | SMS·카카오톡 메시지 발송 | 발신자·수신자 검증, 발송 권한, 발송량 제한 |
| `notification` | 푸시·앱 내 알림 | 알림 소유권과 사용자·토픽 대상 발송 권한 |
| `order` | 주문·장바구니 | 주문 소유권, 가격·수량·상태 검증 |
| `payment` | 결제·금융 거래 엔드포인트 | 금액·가격 조작, 통화 혼동, 금융 레코드 IDOR |
| `permission` | 역할·권한 관리 | 역할 배정과 정책 변경 권한 |
| `pii` | 개인정보(주민번호, 카드 정보, 연락처)를 다루는 엔드포인트 | 데이터 노출과 과도한 수집 |
| `product` | 상품·카탈로그 | 미공개 상품 접근 권한과 가격·재고 변경 권한 |
| `profile` | 사용자 프로필·내 계정 정보 | 프로필 소유권과 수정 가능한 필드 |
| `promotion` | 쿠폰·포인트·보상·기프트카드 | 코드 재사용과 잔액 변경 검증 |
| `proxy` | 서버 측 프록시·URL 가져오기 | 허용된 목적지와 전달되는 자격 증명의 처리 |
| `reaction` | 좋아요·투표·팔로우·북마크 | 중복 제출 방지와 비공개 반응 접근 권한 |
| `redirect` | 클라이언트 리디렉션 | 이동할 URL의 검증 |
| `report` | 리포트·분석·통계 | 데이터 조회 범위와 쿼리 실행 제한 |
| `reservation` | 예약·예매·방문 일정 | 예약 소유권, 취소 권한, 동시 예약 처리 |
| `search` | 검색·조회·자동완성 | 결과 접근 권한, 검색 질의 처리, 페이지 크기 제한 |
| `session` | 세션·토큰 수명 주기 | 토큰 교체와 로그아웃 후 무효화 |
| `settings` | 사용자·시스템 설정 | 조회·수정 권한과 각 작업에 노출된 필드 |
| `share` | 공유 링크 | 토큰의 추측 가능성, 만료, 접근 범위 |
| `shipping` | 배송·택배 추적 | 배송 정보에 대한 접근 권한과 결제 후 변경 |
| `stream` | HTTP 스트리밍·서버 전송 이벤트(SSE) | 연결 제한과 자격 증명 만료 후 접근 |
| `subscription` | 구독·구독 해지 | 다른 사용자의 구독이나 유료 상태를 변경할 권한 |
| `support` | 고객 지원·문의·티켓 | 문의 소유권과 고객이 제출한 콘텐츠 처리 |
| `survey` | 설문·여론 조사 | 중복 응답, 익명성, 결과 접근 권한 |
| `sync` | 데이터 동기화 | 계정·테넌트 격리, 재전송 방어, 갱신 순서 |
| `tenant` | 팀·조직·워크스페이스 | 테넌트 격리와 구성원·역할 관리 권한 |
| `version` | 애플리케이션 버전·빌드 정보 | 프레임워크·의존성·빌드 상세 정보 노출 |
| `webhook` | 들어오는 웹훅·콜백 엔드포인트 | 서명 검증, 재전송 방어, 바깥으로 나가는 호출의 SSRF |

### 프레임워크 보호 장치와 위험

이 태거들은 영향받는 엔드포인트에 두 가지를 표시합니다. 프레임워크의 보안 설정, 그리고 코드가 프레임워크의 안전한 기본값을 끈 지점입니다.

**Rails** (`rails_security`)

| 태그 | 표시하는 대상 |
|---|---|
| `csrf-protection` | CSRF 검증이 비활성화(`skip_before_action :verify_authenticity_token`, `skip_forgery_protection`)되었거나 약화(`protect_from_forgery with: :null_session`)된 경우. Rails는 상태를 바꾸는 요청을 기본으로 보호하므로, 일부러 끈 곳은 모두 확인하세요 |
| `mass-assignment` | Strong Parameters가 우회된 경우(`params.permit!`, `params.to_unsafe_h`, 또는 `Model.new(params[:user])`처럼 가공되지 않은 `params[:x]` 해시를 모델 라이터에 전달). 권한 플래그나 소유자 컬럼 같은 필드를 공격자가 쓸 수 있는지 확인하세요 |
| `rate-limit` | Rails 8 기본 `rate_limit` 매크로로 요청 수를 제한하는 액션. 로그인·복구 라우트에 없으면 그 자체가 발견 사항입니다 |

**Spring** (`spring_security`). 인증 태거 `spring_auth`를 보완합니다.

| 태그 | 표시하는 대상 |
|---|---|
| `csrf-protection` | `SecurityFilterChain`에서 CSRF를 끈 경우. 전체를 끄든(`csrf().disable()`, `csrf(AbstractHttpConfigurer::disable)`, Kotlin `csrf { disable() }`) 특정 경로만 빼든(`csrf(c -> c.ignoringRequestMatchers("/api/**"))`) 영향받는 POST/PUT/PATCH/DELETE 엔드포인트에 표시하며, 체인에 `securityMatcher`가 있으면 그 범위로 한정합니다. 토큰 API에서는 흔하지만 그래도 확인하세요 |
| `cors` | 핸들러/컨트롤러의 `@CrossOrigin` 애너테이션이나 전역 `WebMvcConfigurer` 매핑(`addMapping(...).allowedOrigins("*")`). 둘 다 엔드포인트의 브라우저 동일 출처 제한을 풉니다. 와일드카드 출처(`*`), 특히 자격 증명과 함께 쓰면 허용 범위가 넓은(permissive) 설정으로 표시합니다 |
| `security-headers` | Spring 기본 응답 헤더 보호를 약하게 만든 경우: 클릭재킹 보호 해제(`frameOptions().disable()`) 또는 헤더 라이터 전체 비활성화(`headers().disable()` / `headers(HeadersConfigurer::disable)`) |
| `input-validation` | `@Valid` / `@Validated`로 요청 본문에 Bean Validation을 적용한 경우. `@RequestBody`를 받으면서 이 태그가 없는 핸들러가 눈에 띕니다 |

**Rust** (`rust_security`, Actix-Web·Axum/tower-http·Rocket·Loco·Warp 등). Rust 프레임워크는 기본으로 켜 주는 보호 장치가 없습니다. 태거는 실제로 연결된 것(`.wrap(..)`/`.layer(..)` 미들웨어나 Loco의 `config/*.yaml`)을 기록하고 위험한 설정을 표시합니다.

| 태그 | 표시하는 대상 |
|---|---|
| `cors` | CORS 미들웨어. 허용 범위가 넓은 설정(`Cors::permissive()`, `CorsLayer::very_permissive()`, `allow_any_origin`, `allow_origins: ["*"]`)은 위험으로 표시하고, 제한된 허용 목록은 참고 정보로 기록합니다 |
| `rate-limit` | 요청 수 제한(`actix-governor`, `tower_governor`, `actix-limitation`, tower limit 레이어). 감싸는 스코프에 매핑되므로 제한이 없는 라우트를 알 수 있습니다 |
| `security-headers` | 라우트에 설정된 강화 응답 헤더(HSTS, CSP, `X-Frame-Options`, `X-Content-Type-Options` 등) |
| `body-limit` | 요청 본문 크기 제한(DoS 완화). 제한을 끄면(`DefaultBodyLimit::disable()`) 위험으로 표시합니다 |

**Go** (`go_security`). Go는 이런 미들웨어를 기본으로 켜지 않으므로, 있는지(또는 상태를 바꾸는 라우트에 없는지)가 신호입니다. 태거는 보호 미들웨어를 각 엔드포인트에 매핑합니다. Echo, Gin, Fiber, Chi 등에서 그룹 단위 `.Use(...)`, 전역 래퍼, 라우트별 미들웨어를 읽습니다.

| 태그 | 표시하는 대상 |
|---|---|
| `csrf-protection` | 라우트의 CSRF 미들웨어(Echo `middleware.CSRF`, Fiber `csrf.New`, gorilla/csrf `csrf.Protect`, gin-csrf, `nosurf`). 쿠키 인증을 쓰는 상태 변경 라우트에 없다면 확인하세요 |
| `security-headers` | 응답 강화 미들웨어(Echo `middleware.Secure`, Fiber `helmet`, unrolled/gin-contrib `secure`). HSTS / `X-Frame-Options` / nosniff / XSS 보호 헤더를 설정합니다 |
| `rate-limit` | 요청 수 제한 미들웨어(Echo `RateLimiter`, chi `Throttle`, Fiber/ulule `limiter`, go-chi/httprate, tollbooth). 무차별 대입이나 남용에 열린 라우트를 보여 줍니다 |
| `body-limit` | 요청 본문 크기 제한(Echo `BodyLimit`, gin-contrib/size). DoS 방어용입니다 |
| `timeout` | 요청 타임아웃 미들웨어(Echo/chi `middleware.Timeout`, Fiber `timeout`). 느린 요청 방어용입니다 |
| `cors` | CORS 미들웨어(Echo `middleware.CORS`, Fiber/gin-contrib/go-chi/rs `cors`, gorilla `handlers.CORS`). 허용 범위가 넓다고 알려진 생성자(`cors.Default()`, `cors.AllowAll()`)는 모든 origin 허용으로 표시합니다. 헤더 파라미터를 보는 `cors` 태거에 더해지는 태그입니다 |
| `secure-cookies` | 쿠키 기밀성/무결성 미들웨어(Fiber `encryptcookie`) |
