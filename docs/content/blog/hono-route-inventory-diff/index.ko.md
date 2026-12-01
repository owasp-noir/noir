+++
title = "릴리스 전에 Noir로 Hono 라우트 변경 검토하기"
description = "작은 Hono 예제로 엔드포인트 변경을 비교하고, 릴리스 전에 확인할 라우트를 골라내는 방법."
date = "2026-12-01"
tags = ["tips", "hono", "workflow"]
authors = ["jake-tao"]
template = "blog_post"
+++

의도해서 추가한 엔드포인트도 한 번 더 살펴볼 만하다. 예를 들어 리소스 목록에 검색 기능을 추가하면 사용자가 접근할 수 있는 라우트가 늘어난다. 리뷰 환경에서 애플리케이션을 실행할 수 없어도, 릴리스 전후의 라우트 목록을 비교하면 이 변화를 확인할 수 있다.

아래 코드는 설명을 위해 만든 예제다. 실제 운영 소스나 배포된 애플리케이션의 보안 상태를 다루지 않는다. 명령은 Noir 1.5.0으로 실행했다. 초안 작성에는 AI의 도움을 받았고, 결과는 로컬에서 재현했다.

## 변경 전후 예제 만들기

`before`와 `after` 디렉터리를 만든다. `before/app.ts`에 다음 코드를 넣는다.

```ts
import { Hono } from 'hono'

const app = new Hono()
app.get('/resources', (c) => c.json({ items: [] }))
app.get('/resources/:slug', (c) => c.json({ slug: c.req.param('slug') }))
export default app
```

이 파일을 `after/app.ts`로 복사하고, `export default app` 앞에 다음 라우트를 추가한다.

```ts
app.post('/api/search', async (c) => c.json({ query: (await c.req.json()).query }))
```

핸들러는 동작을 보여 주는 데 필요한 코드만 담았다. Noir는 소스 코드를 분석하므로 Hono 서버를 실행하거나 Hono 패키지를 설치할 필요가 없다.

## 라우트 목록 비교하기

`before`와 `after`의 상위 디렉터리에서 실행한다.

```sh
noir scan after --only-techs js_hono --diff-path before --format json --no-color
```

이 예제에서는 라우트 하나가 추가됐고, 삭제되거나 변경된 라우트는 없었다.

```json
{
  "added": [{ "method": "POST", "url": "/api/search" }],
  "removed": [],
  "changed": []
}
```

위 결과는 실제 보고서에서 일부만 발췌한 것이다. 변경 전과 후를 따로 스캔하면 각각 라우트가 두 개와 세 개 나온다. 상세 조회 라우트에는 경로 파라미터 `slug`도 기록됐다.

CI에서 예상치 못한 라우트 추가를 확인하려면 `--fail-on added`를 붙인다.

```sh
noir scan after --only-techs js_hono --diff-path before \
  --format json --no-color --fail-on added > route-diff.json
```

이 예제에서 명령은 `added`에 `POST /api/search`를 기록하고 종료 코드 `3`을 반환했다. 이 종료 코드는 라우트가 추가되어 검토할 필요가 있음을 알려 준다. 의도한 추가를 어떻게 처리할지는 팀에서 정할 수 있다. CI에서는 변경 감지와 도구 실행 오류를 구분해서 처리한다.

## 변경된 라우트에서 확인할 내용

추가된 라우트마다 HTTP 메서드와 공개 경로가 의도한 대로인지 확인하고, 핸들러와 주변 미들웨어를 살펴본다. 예제의 검색 라우트라면 어떤 요청 형식을 받는지, 입력 크기를 제한하는지, 오류를 어떻게 처리하는지, 누구에게 공개할지 확인할 수 있다. 예제에는 인증이나 입력 제한을 넣지 않았다. 라우트 목록의 변화를 보여 주기 위한 최소한의 코드다.

이 예제에서 Noir는 경로 파라미터 `slug`를 추출했다. 다만 위의 `c.req.json()` 표현식이 읽는 `query`는 본문 파라미터로 보고되지 않았다. 정적 분석 보고서에 파라미터가 빠질 수 있으므로, 핸들러 코드를 읽고 필요하면 실행 중인 애플리케이션에서도 확인한다.

소스 코드에서 추출한 목록만으로는 해당 엔드포인트가 실제로 배포됐는지, 외부에서 접근할 수 있는지, 인가가 올바르게 적용됐는지, 취약점이 있는지 판단할 수 없다. 동적 라우팅, 프레임워크 관례, 분석기가 지원하는 범위에 따라 결과가 달라질 수 있다. 보고서로 먼저 살펴볼 곳을 좁히고, 실행 결과와 배포 환경에서 확인한 정보에 맞춰 본다.

보고서에는 소스 경로와 엔드포인트 상세 정보가 들어갈 수 있다. CI 산출물로 업로드하거나 팀 밖으로 공유하기 전에 누가 접근할 수 있는지, 가려야 할 정보가 있는지 확인한다.
