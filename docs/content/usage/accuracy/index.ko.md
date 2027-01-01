+++
title = "API 일치도 스코어보드"
description = "고정된 공개 저장소의 API 명세와 코드 분석 결과를 비교한 재현율과 일치도입니다."
weight = 2
+++

실제 저장소에 포함된 OpenAPI 계약과 코드 분석 결과를 소스만 읽어 비교합니다. 코퍼스는 20개 기술에서 각각 두 저장소를, Nextcloud에서 한 저장소를 선정해 총 41개 커밋을 고정합니다. Flask, ASP.NET Core MVC, Ktor, Kotlin Spring, Fastify, Axum을 처음 측정했고, 나머지 단일 저장소 기술에도 두 번째 사례를 추가했습니다. 확인 가능한 계약을 기준으로 선정했으므로 이 수치를 각 프레임워크의 모든 프로젝트에 일반화할 수 없습니다. 아래 표의 기술 식별자와 저장소 메타데이터는 원문을 유지합니다.

<!-- SCOREBOARD -->

Measured: 2026-12-09. Analyzer source: `40f25afed8bd82695f9634c2548bf5613e627846`.

저장소 하나에서 측정한 기술은 단일 데이터 포인트입니다.

| Technology | Repositories | Matched | Spec-only | Code-only | Recall | Agreement | Marked |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| cs_aspnet_core_minimal_api | 2 | 23 | 0 | 10 | 100.0% | 69.7% | 0 (0.0%) |
| cs_aspnet_core_mvc | 2 | 32 | 528 | 338 | 5.7% | 8.6% | 0 (0.0%) |
| elixir_phoenix | 2 | 139 | 0 | 49 | 100.0% | 73.9% | 0 (0.0%) |
| go_chi | 2 | 264 | 41 | 249 | 86.6% | 51.5% | 21 (4.1%) |
| go_echo | 2 | 225 | 19 | 233 | 92.2% | 49.1% | 156 (34.1%) |
| go_gin | 2 | 238 | 3 | 44 | 98.8% | 84.4% | 230 (81.6%) |
| go_mux | 2 | 125 | 30 | 320 | 80.6% | 28.1% | 108 (24.3%) |
| java_spring | 2 | 341 | 257 | 96 | 57.0% | 78.0% | 0 (0.0%) |
| js_express | 2 | 413 | 18 | 255 | 95.8% | 61.8% | 244 (36.5%) |
| js_fastify | 2 | 33 | 14 | 26 | 70.2% | 55.9% | 0 (0.0%) |
| kotlin_ktor | 2 | 2 | 97 | 8 | 2.0% | 20.0% | 0 (0.0%) |
| kotlin_spring | 2 | 14 | 2 | 6 | 87.5% | 70.0% | 0 (0.0%) |
| php_laravel | 2 | 643 | 1 | 477 | 99.8% | 57.4% | 0 (0.0%) |
| php_nextcloud | 1 | 12 | 0 | 13 | 100.0% | 48.0% | 0 (0.0%) |
| python_django | 2 | 235 | 0 | 300 | 100.0% | 43.9% | 1 (0.2%) |
| python_fastapi | 2 | 348 | 1 | 114 | 99.7% | 75.3% | 21 (4.5%) |
| python_flask | 2 | 475 | 36 | 129 | 93.0% | 78.6% | 0 (0.0%) |
| ruby_rails | 2 | 308 | 22 | 1428 | 93.3% | 17.7% | 0 (0.0%) |
| rust_actix_web | 2 | 180 | 132 | 535 | 57.7% | 25.2% | 0 (0.0%) |
| rust_axum | 2 | 63 | 2 | 2 | 96.9% | 96.9% | 0 (0.0%) |
| ts_nestjs | 2 | 346 | 1 | 481 | 99.7% | 41.8% | 522 (63.1%) |

| Repository | Matched | Spec-only | Code-only | Recall | Agreement | Marked |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| InvokeAI | 264 | 1 | 3 | 99.6% | 98.9% | 0 (0.0%) |
| NodeBB | 360 | 18 | 244 | 95.2% | 59.6% | 244 (40.4%) |
| answer | 196 | 3 | 34 | 98.5% | 85.2% | 228 (99.1%) |
| auth | 23 | 41 | 60 | 35.9% | 27.7% | 0 (0.0%) |
| chatwoot | 159 | 7 | 595 | 95.8% | 21.1% | 0 (0.0%) |
| coolify | 330 | 1 | 395 | 99.7% | 45.5% | 0 (0.0%) |
| daily-rover-api | 0 | 2 | 3 | 0.0% | 0.0% | 0 (0.0%) |
| deployex | 13 | 0 | 32 | 100.0% | 28.9% | 0 (0.0%) |
| dobby-core | 14 | 0 | 3 | 100.0% | 82.4% | 0 (0.0%) |
| dvws-node | 53 | 0 | 11 | 100.0% | 82.8% | 0 (0.0%) |
| eShop | 16 | 0 | 0 | 100.0% | 100.0% | 0 (0.0%) |
| fanpoll-ops | 2 | 11 | 2 | 15.4% | 50.0% | 0 (0.0%) |
| firezone | 126 | 0 | 17 | 100.0% | 88.1% | 0 (0.0%) |
| flexo-mms-layer1-service | 0 | 86 | 6 | 0.0% | 0.0% | 0 (0.0%) |
| flowable-engine | 182 | 2 | 28 | 98.9% | 86.7% | 0 (0.0%) |
| forem | 149 | 15 | 833 | 90.9% | 15.2% | 0 (0.0%) |
| glimmr | 32 | 0 | 69 | 100.0% | 31.7% | 0 (0.0%) |
| gotify | 42 | 0 | 10 | 100.0% | 80.8% | 2 (3.8%) |
| gptrouter | 16 | 0 | 3 | 100.0% | 84.2% | 0 (0.0%) |
| halo | 159 | 255 | 68 | 38.4% | 70.0% | 0 (0.0%) |
| hyperswitch | 111 | 132 | 500 | 45.7% | 18.2% | 0 (0.0%) |
| imgforge | 2 | 2 | 2 | 50.0% | 50.0% | 0 (0.0%) |
| immich | 287 | 0 | 17 | 100.0% | 94.4% | 0 (0.0%) |
| invoiceshelf | 313 | 0 | 82 | 100.0% | 79.2% | 0 (0.0%) |
| langflow | 84 | 0 | 111 | 100.0% | 43.1% | 21 (10.8%) |
| listmonk | 72 | 0 | 118 | 100.0% | 37.9% | 151 (79.5%) |
| meridian | 17 | 14 | 23 | 54.8% | 42.5% | 0 (0.0%) |
| meshery | 99 | 29 | 232 | 77.3% | 29.9% | 0 (0.0%) |
| miroshark | 139 | 0 | 17 | 100.0% | 89.1% | 0 (0.0%) |
| nextcloud-dav | 12 | 0 | 13 | 100.0% | 48.0% | 0 (0.0%) |
| novu | 59 | 1 | 464 | 98.3% | 11.3% | 522 (99.8%) |
| owncast | 241 | 0 | 189 | 100.0% | 56.0% | 21 (4.9%) |
| podinfo | 26 | 1 | 88 | 96.3% | 22.8% | 108 (94.7%) |
| pokeapi | 102 | 0 | 0 | 100.0% | 100.0% | 0 (0.0%) |
| pretalx | 133 | 0 | 300 | 100.0% | 30.7% | 1 (0.2%) |
| qdrant | 69 | 0 | 35 | 100.0% | 66.3% | 0 (0.0%) |
| reviewcenter | 7 | 0 | 10 | 100.0% | 41.2% | 0 (0.0%) |
| superset | 336 | 36 | 112 | 90.3% | 75.0% | 0 (0.0%) |
| umbraco-cms | 0 | 528 | 269 | 0.0% | 0.0% | 0 (0.0%) |
| velesdb | 61 | 0 | 0 | 100.0% | 100.0% | 0 (0.0%) |
| vikunja | 153 | 19 | 115 | 89.0% | 57.1% | 5 (1.9%) |

| Scope | Estimated precision | Estimated recall | Marked matched / code-only |
| --- | ---: | ---: | ---: |
| cs_aspnet_core_minimal_api | n/a (n=0, 10 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| cs_aspnet_core_mvc | n/a (n=0, 17 unlabelled, 0 undecided) | n/a (n=0, 8 unlabelled, 0 undecided) | 0 / 0 |
| elixir_phoenix | n/a (n=0, 25 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| go_chi | 100.0% (n=17, 0 unlabelled, 0 undecided) | 100.0% (n=8, 0 unlabelled, 0 undecided) | 0 / 21 |
| go_echo | 100.0% (n=17, 0 unlabelled, 0 undecided) | 95.0% (n=8, 0 unlabelled, 0 undecided) | 64 / 92 |
| go_gin | 100.0% (n=22, 0 unlabelled, 0 undecided) | 100.0% (n=3, 0 unlabelled, 0 undecided) | 198 / 32 |
| go_mux | 100.0% (n=9, 7 unlabelled, 0 undecided) | 100.0% (n=2, 7 unlabelled, 0 undecided) | 26 / 82 |
| java_spring | n/a (n=8, 8 unlabelled, 0 undecided) | n/a (n=2, 7 unlabelled, 0 undecided) | 0 / 0 |
| js_express | 100.0% (n=10, 7 unlabelled, 0 undecided) | 100.0% (n=3, 5 unlabelled, 0 undecided) | 110 / 134 |
| js_fastify | n/a (n=0, 14 unlabelled, 0 undecided) | n/a (n=0, 11 unlabelled, 0 undecided) | 0 / 0 |
| kotlin_ktor | n/a (n=0, 8 unlabelled, 0 undecided) | n/a (n=0, 17 unlabelled, 0 undecided) | 0 / 0 |
| kotlin_spring | n/a (n=0, 6 unlabelled, 0 undecided) | n/a (n=0, 2 unlabelled, 0 undecided) | 0 / 0 |
| php_laravel | n/a (n=0, 24 unlabelled, 0 undecided) | n/a (n=0, 1 unlabelled, 0 undecided) | 0 / 0 |
| php_nextcloud | n/a (n=0, 13 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| python_django | 100.0% (n=25, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 1 |
| python_fastapi | 100.0% (n=24, 0 unlabelled, 0 undecided) | 100.0% (n=1, 0 unlabelled, 0 undecided) | 19 / 2 |
| python_flask | n/a (n=0, 17 unlabelled, 0 undecided) | n/a (n=0, 8 unlabelled, 0 undecided) | 0 / 0 |
| ruby_rails | n/a (n=0, 13 unlabelled, 0 undecided) | n/a (n=0, 12 unlabelled, 0 undecided) | 0 / 0 |
| rust_actix_web | n/a (n=0, 17 unlabelled, 0 undecided) | n/a (n=0, 8 unlabelled, 0 undecided) | 0 / 0 |
| rust_axum | n/a (n=0, 2 unlabelled, 0 undecided) | n/a (n=0, 2 unlabelled, 0 undecided) | 0 / 0 |
| ts_nestjs | n/a (n=12, 12 unlabelled, 0 undecided) | n/a (n=0, 1 unlabelled, 0 undecided) | 59 / 463 |
| InvokeAI | 100.0% (n=3, 0 unlabelled, 0 undecided) | 100.0% (n=1, 0 unlabelled, 0 undecided) | 0 / 0 |
| NodeBB | 100.0% (n=2, 7 unlabelled, 0 undecided) | 100.0% (n=3, 5 unlabelled, 0 undecided) | 110 / 134 |
| answer | 100.0% (n=12, 0 unlabelled, 0 undecided) | 100.0% (n=3, 0 unlabelled, 0 undecided) | 196 / 32 |
| auth | 100.0% (n=9, 0 unlabelled, 0 undecided) | 100.0% (n=8, 0 unlabelled, 0 undecided) | 0 / 0 |
| chatwoot | n/a (n=0, 7 unlabelled, 0 undecided) | n/a (n=0, 6 unlabelled, 0 undecided) | 0 / 0 |
| coolify | n/a (n=0, 12 unlabelled, 0 undecided) | n/a (n=0, 1 unlabelled, 0 undecided) | 0 / 0 |
| daily-rover-api | n/a (n=0, 3 unlabelled, 0 undecided) | n/a (n=0, 2 unlabelled, 0 undecided) | 0 / 0 |
| deployex | n/a (n=0, 13 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| dobby-core | n/a (n=0, 3 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| dvws-node | 100.0% (n=8, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| eShop | 100.0% (n=0, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| fanpoll-ops | n/a (n=0, 2 unlabelled, 0 undecided) | n/a (n=0, 9 unlabelled, 0 undecided) | 0 / 0 |
| firezone | n/a (n=0, 12 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| flexo-mms-layer1-service | n/a (n=0, 6 unlabelled, 0 undecided) | n/a (n=0, 8 unlabelled, 0 undecided) | 0 / 0 |
| flowable-engine | 100.0% (n=8, 0 unlabelled, 0 undecided) | 100.0% (n=2, 0 unlabelled, 0 undecided) | 0 / 0 |
| forem | n/a (n=0, 6 unlabelled, 0 undecided) | n/a (n=0, 6 unlabelled, 0 undecided) | 0 / 0 |
| glimmr | n/a (n=0, 9 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| gotify | 100.0% (n=10, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 2 / 0 |
| gptrouter | n/a (n=0, 3 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| halo | n/a (n=0, 8 unlabelled, 0 undecided) | n/a (n=0, 7 unlabelled, 0 undecided) | 0 / 0 |
| hyperswitch | n/a (n=0, 9 unlabelled, 0 undecided) | n/a (n=0, 8 unlabelled, 0 undecided) | 0 / 0 |
| imgforge | n/a (n=0, 2 unlabelled, 0 undecided) | n/a (n=0, 2 unlabelled, 0 undecided) | 0 / 0 |
| immich | 100.0% (n=12, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| invoiceshelf | n/a (n=0, 12 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| langflow | 100.0% (n=21, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 19 / 2 |
| listmonk | 100.0% (n=9, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 64 / 87 |
| meridian | n/a (n=0, 11 unlabelled, 0 undecided) | n/a (n=0, 11 unlabelled, 0 undecided) | 0 / 0 |
| meshery | 100.0% (n=1, 7 unlabelled, 0 undecided) | 100.0% (n=1, 7 unlabelled, 0 undecided) | 0 / 0 |
| miroshark | n/a (n=0, 9 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| nextcloud-dav | n/a (n=0, 13 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| novu | n/a (n=0, 12 unlabelled, 0 undecided) | n/a (n=0, 1 unlabelled, 0 undecided) | 59 / 463 |
| owncast | 100.0% (n=8, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 21 |
| podinfo | 100.0% (n=8, 0 unlabelled, 0 undecided) | 100.0% (n=1, 0 unlabelled, 0 undecided) | 26 / 82 |
| pokeapi | 100.0% (n=0, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| pretalx | 100.0% (n=25, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 1 |
| qdrant | n/a (n=0, 8 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| reviewcenter | n/a (n=0, 10 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| superset | n/a (n=0, 8 unlabelled, 0 undecided) | n/a (n=0, 8 unlabelled, 0 undecided) | 0 / 0 |
| umbraco-cms | n/a (n=0, 8 unlabelled, 0 undecided) | n/a (n=0, 8 unlabelled, 0 undecided) | 0 / 0 |
| velesdb | 100.0% (n=0, 0 unlabelled, 0 undecided) | 100.0% (n=0, 0 unlabelled, 0 undecided) | 0 / 0 |
| vikunja | 100.0% (n=8, 0 unlabelled, 0 undecided) | 92.8% (n=8, 0 unlabelled, 0 undecided) | 0 / 5 |
| Total | n/a (n=144, 200 unlabelled, 0 undecided) | n/a (n=27, 89 unlabelled, 0 undecided) | 476 / 827 |

| Technology | Detected / repositories | Other technologies detected | Forced-only rows | Automatic-only rows |
| --- | ---: | --- | ---: | ---: |
| cs_aspnet_core_minimal_api | 2 / 2 | cs_cli, cs_razor, http_file, oas3 | 0 | 0 |
| cs_aspnet_core_mvc | 2 / 2 | cs_aspnet_core_minimal_api, cs_signalr, oas3 | 0 | 0 |
| elixir_phoenix | 2 / 2 | elixir_bandit, elixir_phoenix_channel, elixir_plug, oas3 | 0 | 0 |
| go_chi | 2 / 2 | caddy, go_cli, go_http, js_cli, js_http, js_nextjs, oas3 | 0 | 0 |
| go_echo | 2 / 2 | go_cli, go_huma, oas2, oas3 | 0 | 0 |
| go_gin | 2 / 2 | go_cli, k8s_ingress, oas2 | 0 | 0 |
| go_mux | 2 / 2 | go_cli, graphql_sdl, grpc, k8s_gateway_api, k8s_ingress, oas2, oas3 | 0 | 0 |
| java_spring | 2 / 2 | oas2, oas3 | 0 | 0 |
| js_express | 2 / 2 | js_apollo, js_cli, js_socketio, js_sveltekit, oas3, wsdl | 0 | 0 |
| js_fastify | 2 / 2 | oas3 | 0 | 0 |
| kotlin_ktor | 2 / 2 | oas3 | 0 | 0 |
| kotlin_spring | 2 / 2 | http_file, oas3 | 0 | 0 |
| php_laravel | 2 / 2 | android, apache_httpd, ios, js_cli, js_http, nginx, oas3, php_cli, php_livewire, php_pure, php_symfony, traefik | 0 | 0 |
| php_nextcloud | 1 / 1 | oas3, php_cli, php_pure, php_symfony | 0 | 0 |
| python_django | 2 / 2 | graphql_operation, hasura, js_cli, k8s_ingress, nginx, oas3, python_cli | 0 | 0 |
| python_fastapi | 2 / 2 | oas3, python_cli, python_fastmcp, python_mcp, python_starlette | 0 | 0 |
| python_flask | 2 / 2 | js_cli, oas3, python_cli, python_fastmcp, python_mcp, python_starlette | 0 | 0 |
| ruby_rails | 2 / 2 | js_nextjs, netlify, nginx, oas3, ruby_actioncable, ruby_cli, well_known_applinks | 0 | 0 |
| rust_actix_web | 2 / 2 | oas3, rust_cli | 0 | 0 |
| rust_axum | 2 / 2 | oas3, rust_cli | 0 | 0 |
| ts_nestjs | 2 / 2 | js_cli, js_express, js_http, js_socketio, oas3 | 0 | 0 |

| Repository | Technology | Detected | Other technologies detected | Forced-only rows | Automatic-only rows |
| --- | --- | --- | --- | ---: | ---: |
| InvokeAI | python_fastapi | true | oas3, python_cli, python_starlette | 0 | 0 |
| NodeBB | js_express | true | js_cli, js_socketio, oas3 | 0 | 0 |
| answer | go_gin | true | go_cli, k8s_ingress, oas2 | 0 | 0 |
| auth | go_chi | true | go_cli, go_http, oas3 | 0 | 0 |
| chatwoot | ruby_rails | true | js_nextjs, nginx, oas3, ruby_actioncable, ruby_cli | 0 | 0 |
| coolify | php_laravel | true | js_cli, js_http, nginx, oas3, php_cli, php_livewire, php_pure, php_symfony, traefik | 0 | 0 |
| daily-rover-api | kotlin_spring | true | http_file, oas3 | 0 | 0 |
| deployex | elixir_phoenix | true | elixir_bandit, elixir_phoenix_channel, elixir_plug, oas3 | 0 | 0 |
| dobby-core | kotlin_spring | true | oas3 | 0 | 0 |
| dvws-node | js_express | true | js_apollo, js_sveltekit, oas3, wsdl | 0 | 0 |
| eShop | cs_aspnet_core_minimal_api | true | http_file, oas3 | 0 | 0 |
| fanpoll-ops | kotlin_ktor | true | oas3 | 0 | 0 |
| firezone | elixir_phoenix | true | elixir_bandit, elixir_phoenix_channel, elixir_plug, oas3 | 0 | 0 |
| flexo-mms-layer1-service | kotlin_ktor | true | oas3 | 0 | 0 |
| flowable-engine | java_spring | true | oas2 | 0 | 0 |
| forem | ruby_rails | true | netlify, oas3, ruby_cli, well_known_applinks | 0 | 0 |
| glimmr | cs_aspnet_core_mvc | true | cs_signalr, oas3 | 0 | 0 |
| gotify | go_gin | true | go_cli, oas2 | 0 | 0 |
| gptrouter | js_fastify | true | oas3 | 0 | 0 |
| halo | java_spring | true | oas3 | 0 | 0 |
| hyperswitch | rust_actix_web | true | oas3, rust_cli | 0 | 0 |
| imgforge | rust_axum | true | oas3 | 0 | 0 |
| immich | ts_nestjs | true | js_express, js_socketio, oas3 | 0 | 0 |
| invoiceshelf | php_laravel | true | android, apache_httpd, ios, oas3, php_cli, php_pure, php_symfony | 0 | 0 |
| langflow | python_fastapi | true | oas3, python_cli, python_fastmcp, python_mcp, python_starlette | 0 | 0 |
| listmonk | go_echo | true | go_cli, oas3 | 0 | 0 |
| meridian | js_fastify | true | oas3 | 0 | 0 |
| meshery | go_mux | true | graphql_sdl, grpc, oas3 | 0 | 0 |
| miroshark | python_flask | true | oas3, python_cli, python_mcp | 0 | 0 |
| nextcloud-dav | php_nextcloud | true | oas3, php_cli, php_pure, php_symfony | 0 | 0 |
| novu | ts_nestjs | true | js_cli, js_express, js_http, oas3 | 0 | 0 |
| owncast | go_chi | true | caddy, go_cli, go_http, js_cli, js_http, js_nextjs, oas3 | 0 | 0 |
| podinfo | go_mux | true | go_cli, grpc, k8s_gateway_api, k8s_ingress, oas2 | 0 | 0 |
| pokeapi | python_django | true | graphql_operation, hasura, js_cli, k8s_ingress, nginx, oas3, python_cli | 0 | 0 |
| pretalx | python_django | true | oas3, python_cli | 0 | 0 |
| qdrant | rust_actix_web | true | oas3, rust_cli | 0 | 0 |
| reviewcenter | cs_aspnet_core_minimal_api | true | cs_cli, cs_razor, oas3 | 0 | 0 |
| superset | python_flask | true | js_cli, oas3, python_cli, python_fastmcp, python_mcp, python_starlette | 0 | 0 |
| umbraco-cms | cs_aspnet_core_mvc | true | cs_aspnet_core_minimal_api, cs_signalr, oas3 | 0 | 0 |
| velesdb | rust_axum | true | oas3, rust_cli | 0 | 0 |
| vikunja | go_echo | true | go_cli, go_huma, oas2 | 0 | 0 |

| Technology | Inputs on matched rows | Both | Document only | Code only | Recall | Agreement |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| cs_aspnet_core_minimal_api | Parameters | 52 | 0 | 0 | 100.0% | 100.0% |
| cs_aspnet_core_minimal_api | Body fields | 46 | 0 | 0 | 100.0% | 100.0% |
| cs_aspnet_core_minimal_api | Typed inputs | 7 | 23 | 32 | 23.3% | 17.9% |
| cs_aspnet_core_mvc | Parameters | 5 | 0 | 0 | 100.0% | 100.0% |
| cs_aspnet_core_mvc | Body fields | 3 | 123 | 91 | 2.4% | 3.2% |
| cs_aspnet_core_mvc | Typed inputs | 0 | 285 | 75 | 0.0% | 0.0% |
| elixir_phoenix | Parameters | 130 | 95 | 0 | 57.8% | 100.0% |
| elixir_phoenix | Body fields | 36 | 4 | 0 | 90.0% | 100.0% |
| elixir_phoenix | Typed inputs | 0 | 294 | 0 | 0.0% | n/a |
| go_chi | Parameters | 57 | 1 | 110 | 98.3% | 34.1% |
| go_chi | Body fields | 168 | 10 | 37 | 94.4% | 82.0% |
| go_chi | Typed inputs | 161 | 76 | 48 | 67.9% | 77.0% |
| go_echo | Parameters | 254 | 16 | 78 | 94.1% | 76.5% |
| go_echo | Body fields | 428 | 169 | 295 | 71.7% | 59.2% |
| go_echo | Typed inputs | 1309 | 389 | 3428 | 77.1% | 27.6% |
| go_gin | Parameters | 130 | 11 | 122 | 92.2% | 51.6% |
| go_gin | Body fields | 326 | 16 | 467 | 95.3% | 41.1% |
| go_gin | Typed inputs | 460 | 55 | 655 | 89.3% | 41.3% |
| go_mux | Parameters | 79 | 265 | 0 | 23.0% | 100.0% |
| go_mux | Body fields | 0 | 138 | 0 | 0.0% | n/a |
| go_mux | Typed inputs | 0 | 580 | 0 | 0.0% | n/a |
| java_spring | Parameters | 647 | 129 | 111 | 83.4% | 85.4% |
| java_spring | Body fields | 438 | 101 | 144 | 81.3% | 75.3% |
| java_spring | Typed inputs | 432 | 1042 | 110 | 29.3% | 79.7% |
| js_express | Parameters | 313 | 35 | 80 | 89.9% | 79.6% |
| js_express | Body fields | 164 | 20 | 79 | 89.1% | 67.5% |
| js_express | Typed inputs | 0 | 256 | 0 | 0.0% | n/a |
| js_fastify | Parameters | 15 | 0 | 5 | 100.0% | 75.0% |
| js_fastify | Body fields | 4 | 42 | 0 | 8.7% | 100.0% |
| js_fastify | Typed inputs | 0 | 126 | 0 | 0.0% | n/a |
| kotlin_ktor | Parameters | 0 | 1 | 0 | 0.0% | n/a |
| kotlin_ktor | Body fields | 0 | 2 | 0 | 0.0% | n/a |
| kotlin_ktor | Typed inputs | 0 | 3 | 0 | 0.0% | n/a |
| kotlin_spring | Parameters | 10 | 0 | 0 | 100.0% | 100.0% |
| kotlin_spring | Body fields | 9 | 0 | 0 | 100.0% | 100.0% |
| kotlin_spring | Typed inputs | 0 | 21 | 0 | 0.0% | n/a |
| php_laravel | Parameters | 841 | 55 | 100 | 93.9% | 89.4% |
| php_laravel | Body fields | 1250 | 913 | 627 | 57.8% | 66.6% |
| php_laravel | Typed inputs | 0 | 2637 | 0 | 0.0% | n/a |
| php_nextcloud | Parameters | 19 | 0 | 0 | 100.0% | 100.0% |
| php_nextcloud | Body fields | 21 | 0 | 0 | 100.0% | 100.0% |
| php_nextcloud | Typed inputs | 0 | 48 | 0 | 0.0% | n/a |
| python_django | Parameters | 609 | 19 | 381 | 97.0% | 61.5% |
| python_django | Body fields | 393 | 60 | 21 | 86.8% | 94.9% |
| python_django | Typed inputs | 0 | 869 | 8 | 0.0% | 0.0% |
| python_fastapi | Parameters | 454 | 20 | 9 | 95.8% | 98.1% |
| python_fastapi | Body fields | 363 | 30 | 12 | 92.4% | 96.8% |
| python_fastapi | Typed inputs | 262 | 94 | 455 | 73.6% | 36.5% |
| python_flask | Parameters | 383 | 153 | 359 | 71.5% | 51.6% |
| python_flask | Body fields | 94 | 608 | 54 | 13.4% | 63.5% |
| python_flask | Typed inputs | 0 | 1049 | 0 | 0.0% | n/a |
| ruby_rails | Parameters | 479 | 63 | 288 | 88.4% | 62.5% |
| ruby_rails | Body fields | 354 | 158 | 335 | 69.1% | 51.4% |
| ruby_rails | Typed inputs | 0 | 1075 | 0 | 0.0% | n/a |
| rust_actix_web | Parameters | 228 | 117 | 17 | 66.1% | 93.1% |
| rust_actix_web | Body fields | 6 | 599 | 1 | 1.0% | 85.7% |
| rust_actix_web | Typed inputs | 0 | 661 | 0 | 0.0% | n/a |
| rust_axum | Parameters | 71 | 0 | 0 | 100.0% | 100.0% |
| rust_axum | Body fields | 24 | 98 | 0 | 19.7% | 100.0% |
| rust_axum | Typed inputs | 0 | 95 | 0 | 0.0% | n/a |
| ts_nestjs | Parameters | 439 | 66 | 10 | 86.9% | 97.8% |
| ts_nestjs | Body fields | 566 | 7 | 20 | 98.8% | 96.6% |
| ts_nestjs | Typed inputs | 57 | 2755 | 27 | 2.0% | 67.9% |

| Technology | Both guarded | Both open | Document guarded, code open | Document open, code guarded |
| --- | ---: | ---: | ---: | ---: |
| cs_aspnet_core_minimal_api | 5 | 16 | 0 | 2 |
| cs_aspnet_core_mvc | 0 | 32 | 0 | 0 |
| elixir_phoenix | 139 | 0 | 0 | 0 |
| go_chi | 120 | 3 | 8 | 133 |
| go_echo | 135 | 81 | 1 | 8 |
| go_gin | 162 | 56 | 10 | 10 |
| go_mux | 0 | 124 | 1 | 0 |
| java_spring | 157 | 0 | 184 | 0 |
| js_express | 8 | 172 | 0 | 233 |
| js_fastify | 0 | 15 | 3 | 15 |
| kotlin_ktor | 0 | 0 | 2 | 0 |
| kotlin_spring | 12 | 0 | 0 | 2 |
| php_laravel | 642 | 1 | 0 | 0 |
| php_nextcloud | 0 | 0 | 12 | 0 |
| python_django | 0 | 230 | 0 | 5 |
| python_fastapi | 325 | 17 | 6 | 0 |
| python_flask | 332 | 132 | 11 | 0 |
| ruby_rails | 264 | 15 | 0 | 29 |
| rust_actix_web | 0 | 5 | 111 | 64 |
| rust_axum | 0 | 2 | 61 | 0 |
| ts_nestjs | 325 | 19 | 2 | 0 |

| Technology | Resolution claim | Marked endpoints | Share of code endpoints |
| --- | --- | ---: | ---: |
| go_chi | `handler:heuristic` | 21 | 4.1% |
| go_echo | `handler:heuristic` | 151 | 33.0% |
| go_echo | `prefix:heuristic` | 1 | 0.2% |
| go_echo | `prefix:unresolved` | 4 | 0.9% |
| go_gin | `handler:heuristic` | 8 | 2.8% |
| go_gin | `prefix:unresolved` | 228 | 80.9% |
| go_mux | `prefix:heuristic` | 108 | 24.3% |
| js_express | `prefix:heuristic` | 217 | 32.5% |
| js_express | `prefix:unresolved` | 27 | 4.0% |
| python_django | `prefix:unresolved` | 1 | 0.2% |
| python_fastapi | `prefix:heuristic` | 21 | 4.5% |
| ts_nestjs | `prefix:unresolved` | 522 | 63.1% |

- [InvokeAI](https://github.com/invoke-ai/InvokeAI/tree/9264acf9e542d51a21467013029b755686dee375) · `9264acf9e542d51a21467013029b755686dee375` · `python_fastapi` · scope `invokeai/app` · `invokeai/frontend/api/openapi.json`. openapi-checks.yml regenerates the schema from FastAPI and diffs it. Only invokeai/app is scanned; frontend and other packages are excluded.
- [NodeBB](https://github.com/NodeBB/NodeBB/tree/5456eac373abbc93136fed7b02ce8f58060f14cc) · `5456eac373abbc93136fed7b02ce8f58060f14cc` · `js_express` · scope `.` · `public/openapi/read.yaml`, `public/openapi/write.yaml`. test/api/routes.js:24-86 compares mounted Express routes against both committed contracts, with explicit exclusions at lines 62-81. Together they cover the forum read and write APIs; UI, federation and plugin routes remain in scope as undocumented routes. The real /api/v3 mount is retained. install/web.js:63-68 starts a separate setup server and is excluded. Outside this service: `./install`.
- [answer](https://github.com/apache/answer/tree/6744295fa888e0621fc9f9a8ace04f1a4daf8554) · `6744295fa888e0621fc9f9a8ace04f1a4daf8554` · `go_gin` · scope `.` · `docs/swagger.json`. Makefile generate runs go generate; swag annotations live on the handlers for this Gin service. Known stale annotations: personal question page lacks its service prefix; activation uses plural users instead of user; notification config documents POST instead of GET.
- [auth](https://github.com/supabase/auth/tree/3e79d8513b67d7dc3f234153aacc074daf82db5f) · `3e79d8513b67d7dc3f234153aacc074daf82db5f` · `go_chi` · scope `.` · `openapi.yaml`. Maintained beside internal/api; the hosted prefix is declared at openapi.yaml:38 and absent from the root-local router (api.go:219-222,498,520). Reauthenticate has a stale documented verb. Spec rows are compared without the deployment `/auth/v1` prefix.
- [chatwoot](https://github.com/chatwoot/chatwoot/tree/17b76b7355253480fff81c3fd6eb731d5a09fd1d) · `17b76b7355253480fff81c3fd6eb731d5a09fd1d` · `ruby_rails` · scope `.` · `swagger/swagger.json`. The committed combined Chatwoot contract covers platform, public and application APIs. config/routes.rb registers all three along with undocumented UI and integration routes. The separate Swagger tag-group documents duplicate parts of the combined contract and are not selected.
- [coolify](https://github.com/coollabsio/coolify/tree/0cdea003be0c681baa38021f3e5087125c0ef9d9) · `0cdea003be0c681baa38021f3e5087125c0ef9d9` · `php_laravel` · scope `.` · `openapi.json`. The committed REST contract describes the /api/v1 mount. routes/api.php registers the v1 groups under the application API prefix.
- [daily-rover-api](https://github.com/leeturner/daily-rover-api/tree/906ee8122b80f688003b4c6b1c91dd5e1bf6c248) · `906ee8122b80f688003b4c6b1c91dd5e1bf6c248` · `kotlin_spring` · scope `.` · `openapi.yaml`. The Spring controllers expose the rover and photo endpoints. The checked-in contract targets a mock host without the /daily-rover servlet context configured by the application. That mount difference accounts for the zero matches.
- [deployex](https://github.com/deployex/deployex/tree/a7d2c576c9122cba96e80b43b3bc71f4e9f20639) · `a7d2c576c9122cba96e80b43b3bc71f4e9f20639` · `elixir_phoenix` · scope `apps/deployex_web` · `guides/docs/agent-api/openapi.yaml`. The checked-in agent API contract is served by the Phoenix web application. Its user interface routes remain in the measured web application scope.
- [dobby-core](https://github.com/ALaa13/dobby-core/tree/54911451098372abdfbc28c3c1d49b9a7a4b4ac2) · `54911451098372abdfbc28c3c1d49b9a7a4b4ac2` · `kotlin_spring` · scope `src/main` · `src/main/resources/static/openapi.yaml`. The Kotlin Spring controllers implement the published Dobby backend API. The committed server URLs include the versioned API prefix.
- [dvws-node](https://github.com/snoopysecurity/dvws-node/tree/4221c04f132960a0ccca4bf5aa5f3a9f53172778) · `4221c04f132960a0ccca4bf5aa5f3a9f53172778` · `js_express` · scope `.` · `docs/openapi/openapi.json`. scripts/generate-openapi.js generates this contract with swagger-autogen from src/routes; test/openapi.test.js checks the document.
- [eShop](https://github.com/dotnet/eShop/tree/913acea66708a59595351174cee9b29f37179d29) · `913acea66708a59595351174cee9b29f37179d29` · `cs_aspnet_core_minimal_api` · scope `src/Catalog.API` · `src/Catalog.API/Catalog.API.json`, `src/Catalog.API/Catalog.API_v2.json`. Catalog.API.csproj exports OpenAPI during build with Microsoft.Extensions.ApiDescription.Server. Both API versions are included; query-parameter version distinctions are outside endpoint scoring. Only Catalog.API source is scanned, not other services or shared default endpoints.
- [fanpoll-ops](https://github.com/csieflyman/multi-projects-architecture-with-Ktor/tree/0c42ba5cccd74eec66e7429e9b984e7fc8ff1268) · `0c42ba5cccd74eec66e7429e9b984e7fc8ff1268` · `kotlin_ktor` · scope `projects/ops` · `docs/openapi/ops-openapi.json`. The Fanpoll operations service within projects/ops has its own Ktor routes and exported contract. The separate club service is outside this pin. Project-specific routing helpers leave some documented operations absent from the code report.
- [firezone](https://github.com/firezone/firezone/tree/6fecaf3646c3a238eb6a02eaa7b0226bcbabd924) · `6fecaf3646c3a238eb6a02eaa7b0226bcbabd924` · `elixir_phoenix` · scope `elixir/lib/portal_api` · `elixir/priv/static/openapi.json`. The Mix OpenAPISpex task generates this contract from PortalAPI.ApiSpec. The pin covers the Portal API router and controllers. It excludes the separate Portal web UI, and retains mix.exs for Phoenix detection.
- [flexo-mms-layer1-service](https://github.com/Open-MBEE/flexo-mms-layer1-service/tree/872e2da7fdd0250dd52c8ba44e2e3a52f6df8b0b) · `872e2da7fdd0250dd52c8ba44e2e3a52f6df8b0b` · `kotlin_ktor` · scope `src/main` · `openapi/openapi.yaml`. The service publishes a checked-in OpenAPI contract. Its Ktor route helpers construct service paths from arguments, which the analyzer does not resolve in this snapshot.
- [flowable-engine](https://github.com/flowable/flowable-engine/tree/055f90ad53a581c76ec2a6f4973acd2498c443fd) · `055f90ad53a581c76ec2a6f4973acd2498c443fd` · `java_spring` · scope `modules/flowable-rest/src/main` · `docs/public-api/references/swagger/process/flowable-swagger-process.yaml`. Hand-written process-service controllers. docs/public-api/references/swagger/README.md:7-13 identifies the stable contract as generated from source annotations with manual corrections; docs/public-api/tools/flowable-oas-generator/pom.xml:51-84 selects this package. The application deployment prefix is declared by modules/flowable-app-rest/src/main/resources/flowable-default.properties:2,43; the scoped controller library registers local paths. Spec rows are compared without the deployment `/flowable-rest/service` prefix.
- [forem](https://github.com/forem/forem/tree/c55600f2c57eef6760014ddc914abddb0bea4723) · `c55600f2c57eef6760014ddc914abddb0bea4723` · `ruby_rails` · scope `.` · `swagger/v1/api_v1.json`. The API V1 document is backed by the RSpec OpenAPI request specs under spec/requests/api/v1. UI routes and older API versions remain in scope as undocumented routes.
- [glimmr](https://github.com/d8ahazard/glimmr/tree/73bf12d5f97d710832b617224b987da67432337c) · `73bf12d5f97d710832b617224b987da67432337c` · `cs_aspnet_core_mvc` · scope `src/Glimmr` · `src/Glimmr/swagger.json`. The checked-in Swagger document describes the ASP.NET Core application, including its controller APIs. The application project defines the scan scope.
- [gotify](https://github.com/gotify/server/tree/01086b95a8b69ee87383f6e8bcae601d8c33384b) · `01086b95a8b69ee87383f6e8bcae601d8c33384b` · `go_gin` · scope `.` · `docs/spec.json`. Makefile:41-50 regenerates docs/spec.json from source annotations and fails on a diff. Covers this notification service, including users, clients, applications, messages and plugins; UI and optional transport routes remain in scope. No prefix adjustment. plugin/example/echo/echo.go:74-77 defines an example plugin webhook, not a core service registration, and is excluded. Outside this service: `plugin/example`.
- [gptrouter](https://github.com/Writesonic/GPTRouter/tree/00601732f62a271e063a1341aa1237b37907c5a4) · `00601732f62a271e063a1341aa1237b37907c5a4` · `js_fastify` · scope `src` · `docs/openapi.json`. The published GPTRouter API document covers the Fastify service in src. The root package manifest supplies detector context.
- [halo](https://github.com/halo-dev/halo/tree/1f074391d06f6a0e379925b98a9220756c8510e7) · `1f074391d06f6a0e379925b98a9220756c8510e7` · `java_spring` · scope `application/src/main` · `api-docs/openapi/v3_0/aggregated.json`. The committed aggregate Springdoc contract covers the Halo application API. The application module supplies the WebFlux routes and its Gradle manifest supplies detector context.
- [hyperswitch](https://github.com/juspay/hyperswitch/tree/5ad99ffa351aef7737fbc51d1cd8dbaa8c001d1a) · `5ad99ffa351aef7737fbc51d1cd8dbaa8c001d1a` · `rust_actix_web` · scope `crates/router` · `api-reference/v1/openapi_spec_v1.json`, `api-reference/v2/openapi_spec_v2.json`. The router crate declares Actix services for the v1 and v2 payment APIs. The published contracts are checked by the validate-openapi-spec workflow. Cargo feature selection and the sandbox deployment host are outside endpoint matching.
- [imgforge](https://github.com/ImgForger/imgforge/tree/e7a2abf3fdecff578f6da7776a9b483ebbcebb19) · `e7a2abf3fdecff578f6da7776a9b483ebbcebb19` · `rust_axum` · scope `src` · `openapi.yaml`. The committed contract documents the status, metrics and image endpoints. Image routes use Axum wildcard captures for the full image path.
- [immich](https://github.com/immich-app/immich/tree/e5d6eb7be67834f59d90e4b7a86f5dec7ac9af86) · `e5d6eb7be67834f59d90e4b7a86f5dec7ac9af86` · `ts_nestjs` · scope `server` · `open-api/immich-openapi-specs.json`. Generated from server controllers by the OpenAPI tooling; .github/workflows/check-openapi.yml checks contract changes. Only server is scanned.
- [invoiceshelf](https://github.com/InvoiceShelf/InvoiceShelf/tree/59a418750d0869542a9ddc09d04d095de53a8257) · `59a418750d0869542a9ddc09d04d095de53a8257` · `php_laravel` · scope `.` · `public/openapi.json`. The OpenAPI workflow exports this file with Laravel Scramble. bootstrap/app.php loads routes/api.php, which places API groups under /v1 in addition to Laravel's /api prefix. The committed contract declares /api/v1. Both are retained; the Laravel analyzer currently misses those prefixes on many routes.
- [langflow](https://github.com/langflow-ai/langflow/tree/e8bbae8eeb8729abd650f07bfc55957cbdbc1636) · `e8bbae8eeb8729abd650f07bfc55957cbdbc1636` · `python_fastapi` · scope `src/backend/base` · `docs/openapi/openapi.json`. docs/openapi/generate_openapi.py:83-93 writes create_app().openapi(); lines 96-103 select this committed document. Pinned to the schema-generator introduction, before workflow routes moved into the separate lfx package, so src/backend/base contains all service routers (langflow/main.py:532-534). Component examples, frontend and tests are outside scope. No prefix adjustment.
- [listmonk](https://github.com/knadh/listmonk/tree/878b5313d51942b722c33d33f9d1be955578d7e3) · `878b5313d51942b722c33d33f9d1be955578d7e3` · `go_echo` · scope `cmd` · `docs/swagger/collections.yaml`. .github/workflows/github-pages.yml renders Swagger UI from this hand-maintained collection. cmd/handlers.go registers both the mailing-list API and subscriber-facing pages. Keep its literal /api prefix. The collection omits GET /api/subscribers/:id/activity and the user-management endpoints.
- [meridian](https://github.com/drydocs/meridian/tree/2162d0204822bedb1e64895d50baa512ed994de6) · `2162d0204822bedb1e64895d50baa512ed994de6` · `js_fastify` · scope `apps/api-local` · `docs/openapi.yaml`. The local Fastify service in apps/api-local registers the versioned API routes covered by the committed Meridian API contract.
- [meshery](https://github.com/meshery/meshery/tree/016b42910216f2072b4f6a1527cf3a90f1191c00) · `016b42910216f2072b4f6a1527cf3a90f1191c00` · `go_mux` · scope `server` · `docs/data/openapi.yml`. The Meshery Server contract is bundled from API definitions maintained in meshery/schemas. The contributing-schemas guide describes the OSS bundle. server/router/server.go registers the Gorilla mux routes, including /api/registry and its deprecated /api/meshmodels alias through registerRegistryRoute. The contract includes controller status subscriptions but omits GET /api/system/events/subscribe and the /api/user/prefs routes.
- [miroshark](https://github.com/aeonfun/MiroShark/tree/a75650594184f25d4475056d8244c42ec774cfc6) · `a75650594184f25d4475056d8244c42ec774cfc6` · `python_flask` · scope `backend` · `backend/openapi.yaml`. The committed OpenAPI document covers the HTTP endpoints of the Flask backend. The same backend also exposes MCP capabilities outside this HTTP measurement.
- [nextcloud-dav](https://github.com/nextcloud/server/tree/32cb16c1c7b951fea9ac59d6103044daf528d288) · `32cb16c1c7b951fea9ac59d6103044daf528d288` · `php_nextcloud` · scope `apps/dav` · `apps/dav/openapi.json`. build/openapi-checker.sh regenerates committed app OpenAPI documents and fails when they drift. apps/dav/openapi.json covers the app's OCS operations; appinfo/routes.php also registers undocumented UI routes, which remain code-only rows. Only apps/dav is scanned.
- [novu](https://github.com/novuhq/novu/tree/8d9ccb7135dddc07bb6c57482f6e1f52f55ca896) · `8d9ccb7135dddc07bb6c57482f6e1f52f55ca896` · `ts_nestjs` · scope `apps/api` · `apps/api/swagger-spec.json`. The checked-in Novu API contract covers documented v1 endpoints. The NestJS API service also contains additional controller routes. The pin excludes the web, worker and other monorepo packages.
- [owncast](https://github.com/owncast/owncast/tree/c3a9ac1c46c043358fe7382a6d62d5227e4b2efe) · `c3a9ac1c46c043358fe7382a6d62d5227e4b2efe` · `go_chi` · scope `.` · `openapi.yaml`. Makefile api-generate produces the checked-in chi server from this spec; /api is a real mount, not a prefix to strip.
- [podinfo](https://github.com/stefanprodan/podinfo/tree/fd3a834ed8d14b80ea334cf8a2fddd4597924da6) · `fd3a834ed8d14b80ea334cf8a2fddd4597924da6` · `go_mux` · scope `.` · `pkg/api/http/docs/swagger.json`. Makefile swagger regenerates this document from handler annotations; runtime path helpers remain part of the analyzer task. token/validate is annotated POST although registered GET.
- [pokeapi](https://github.com/PokeAPI/pokeapi/tree/8a92bfa7dab2f12b84b5d151562f9857c133ff30) · `8a92bfa7dab2f12b84b5d151562f9857c133ff30` · `python_django` · scope `.` · `openapi.yml`. Makefile openapi-generate uses Django spectacular; describes the REST API, not the separate GraphQL service.
- [pretalx](https://github.com/pretalx/pretalx/tree/1510dea9aafd580d1b2d7b8466736a09cd0298ec) · `1510dea9aafd580d1b2d7b8466736a09cd0298ec` · `python_django` · scope `src/pretalx` · `doc/api/schema.yml`. justfile:125-128 regenerates this committed schema through Django spectacular; src/pretalx/common/management/commands/spectacular.py:9-16 delegates to drf-spectacular. Covers the complete REST API (src/pretalx/urls.py:42 and api/urls.py); the scoped application also contains organiser, agenda and submission UI routes, which remain visible as code-only rows. No prefix adjustment.
- [qdrant](https://github.com/qdrant/qdrant/tree/9195906acdca6701c8cff9e348e3779ba7be4a9e) · `9195906acdca6701c8cff9e348e3779ba7be4a9e` · `rust_actix_web` · scope `src` · `docs/redoc/master/openapi.json`. The committed master Redoc document describes Qdrant HTTP operations. The src/actix/api modules register the service routes. The pin excludes the separate library, test and documentation source trees. Its root Cargo.toml supplies the Actix dependency for automatic detection.
- [reviewcenter](https://github.com/demaconsulting/ReviewCenter/tree/e6f55d92ad7c256ac79366df26b94ac7196085e5) · `e6f55d92ad7c256ac79366df26b94ac7196085e5` · `cs_aspnet_core_minimal_api` · scope `src/DemaConsulting.ReviewCenter` · `docs/api/openapi.json`. The checked-in ReviewCenter API document covers the ASP.NET Core minimal API endpoints. Other application and infrastructure endpoints remain in code scope.
- [superset](https://github.com/apache/superset/tree/fdfa08339cbb416483bbe942fce191b0959d4ecc) · `fdfa08339cbb416483bbe942fce191b0959d4ecc` · `python_flask` · scope `superset` · `docs/static/resources/openapi.json`. The published Superset REST API contract covers Flask-AppBuilder endpoints under /api/v1. The scan includes API and UI source in the superset package. Parquet demo datasets are outside the source measurement. Outside this service: `*.parquet`.
- [umbraco-cms](https://github.com/umbraco/Umbraco-CMS/tree/9112ac131fa4734cd66d1b6662b7887564fa906c) · `9112ac131fa4734cd66d1b6662b7887564fa906c` · `cs_aspnet_core_mvc` · scope `src/Umbraco.Cms.Api.Management` · `src/Umbraco.Cms.Api.Management/OpenApi.json`. The committed OpenAPI document covers the Management API. Public delivery and other APIs live in separate projects. The scanned controllers inherit custom versioned route attributes. The MVC analyzer reads the action templates without those prefixes, yielding zero matches in this snapshot.
- [velesdb](https://github.com/cyberlife-coder/VelesDB/tree/3823d27c003389821d86ebbd0aefcc1d6c61823b) · `3823d27c003389821d86ebbd0aefcc1d6c61823b` · `rust_axum` · scope `crates/velesdb-server` · `docs/openapi.yaml`. The REST server crate owns the Axum registrations covered by the checked-in contract. Its crate scope provides the manifests and route source for that service.
- [vikunja](https://github.com/go-vikunja/vikunja/tree/293264397571be437c9bc9a32b4c492bd566dbc2) · `293264397571be437c9bc9a32b4c492bd566dbc2` · `go_echo` · scope `pkg` · `pkg/swagger/swagger.json`. magefile.go Generate.SwaggerDocs runs swag; release automation regenerates and commits pkg/swagger. Only pkg is scanned; standalone example plugins and the frontend are outside this service scope. Known stale annotations: singular image instead of images in the Unsplash proxy; PUT rather than POST for label updates.

<!-- /SCOREBOARD -->

## 런타임 라우트 기준

Express, Hono, FastAPI, Gin, Django, NestJS, Spring, Rails, Laravel, ASP.NET Core의 경우 Noir가 찾은 HTTP 엔드포인트를 프레임워크에 등록된 라우트와 대조합니다. 이 소규모 테스트 앱에서 정밀도는 보고된 메서드·경로 쌍 중 라우트 테이블에 등록된 비율이고, 재현율은 등록된 쌍 중 Noir가 찾은 비율입니다. 스코어보드는 실제 저장소의 OpenAPI 명세와 일치하는 정도를 측정하므로 문서에서 빠진 라우트도 실제로 서비스될 수 있습니다. 런타임 앱은 특정 라우팅 기능을 검증할 목적으로 작성했으므로 운영 앱 전반의 정확도를 추정하기에는 표본이 작습니다. 측정 대상은 라우트 등록이며, 파라미터와 가드, GET 핸들러의 암묵적 HEAD 처리 등은 범위에서 제외합니다.

`ruto runtime-reference`는 고정된 런타임에서 라우트 표를 생성합니다. 앱 하나만 갱신하려면 `ruto runtime-reference -- django`를 실행합니다. `routes.json`에는 `method`와 `path` 쌍이 들어가고, `provenance.json`에는 프레임워크, 런타임 버전, 생성 날짜(UTC)를 기록합니다. Express는 라우트의 `.all()`을 `_all`로 기록하며 덤프에는 `ALL`로 표시합니다. Hono는 `ALL`을 보고하며 요청을 다음 핸들러에 넘기는 미들웨어는 제외합니다. FastAPI는 `api_route`에 지정한 메서드를 나열하며 테스트 앱은 자동 문서 경로를 비활성화합니다. Gin은 `Any`가 등록한 메서드를 각각 나열합니다. 비교 시 메서드 표기는 유지하고 양쪽 경로에 Noir의 플레이스홀더 정규화를 적용합니다.

다른 도구로 런타임 결과를 재현하려면 같은 앱의 `src/`를 스캔하고, 정규화한 HTTP 메서드·경로 쌍을 해당 `routes.json`과 비교합니다. 양쪽에 있는 쌍의 개수를 등록된 쌍의 개수로 나누면 재현율, 보고된 쌍의 개수로 나누면 정밀도입니다. 기능 테스트는 각 앱의 `src/`만 스캔합니다. `routes.json`이 없으면 해당 테스트는 대기 상태로 표시됩니다. 각 앱의 `known-gaps.txt`에는 누락되거나 추가로 보고된 쌍이 들어갑니다. 새로운 차이가 생기면 테스트가 실패하며, 해소된 차이도 목록에서 지울 때까지 실패합니다.

## 측정 방법

[`scripts/scoreboard/corpus.json`](https://github.com/owasp-noir/noir/blob/main/scripts/scoreboard/corpus.json)에는 저장소 커밋, 코드 기술, 서비스 범위, 선택한 OpenAPI 파일, 선택적 `support_files`, `spec_prefix`, `exclude_paths`, 짧은 설명만 저장합니다. 제외 경로는 Noir의 기존 `--exclude-path` 옵션으로 전달하는 명시적인 서비스 경계이며 스냅샷 식별자에도 포함됩니다. NodeBB의 별도 웹 설치 서버(`install/web.js:63-68`)와 Gotify의 예제 플러그인(`plugin/example/echo/echo.go:74-77`)은 평가하는 서비스 밖이므로 제외합니다. 실행기는 고정된 커밋을 얕게 가져와 그 서비스와 선택한 명세 및 보조 파일을 임시 공간에 내보냅니다. 루트의 의존성 파일 같은 보조 파일은 기술 탐지에 필요한 정보를 제공합니다. 다른 OpenAPI 진입 문서는 제거합니다. 평가 대상 분석기의 경로 소스가 아닌 WebAssembly(`*.wasm`)와 CSV 데이터셋(`*.csv`)은 제외합니다. 스캔 오류가 있으면 게시용 파일 생성을 중단합니다. 코퍼스 애플리케이션은 빌드하거나 설치하거나 실행하지 않습니다.

기존 엔드포인트 지표는 고정된 코드 분석기를 강제 지정하고 OAS2/OAS3 탐지기를 활성화한 통합 스캔으로 계산합니다. 최적화된 HTTP 행의 `details.technologies`에 평가 대상 코드 기술과 `spec` 기여자가 함께 있으면 **matched**, 코드 기여자만 없으면 **spec-only**, 명세 기여자만 없으면 **code-only**입니다. 단일 기여자는 `details.technology`에서 읽습니다. 기술별 비율은 저장소별 개수를 합산한 뒤 계산합니다.

- **Recall(재현율)** = matched / (matched + spec-only). 문서의 HTTP 동작 중 코드 분석기가 찾은 비율입니다.
- **Agreement(일치도)** = matched / (matched + code-only). 코드 출력 중 명세에도 있는 비율입니다. 일치한 명세 동작이 유효하다는 전제에서 정밀도의 하한이며, 측정된 정밀도는 아닙니다. 실제로 존재하지만 문서화되지 않은 health, admin, UI 경로도 이 값을 낮춥니다.
- **Marked(표시된 행)**는 비어 있지 않은 `resolution` 맵이 있는 코드 엔드포인트를 한 번씩 셉니다. 각 `claim:status`도 같은 코드 분모로 별도 집계하므로 서로 겹칠 수 있습니다. 표시가 없다고 정확성을 보장하지 않습니다. 이 스캔에서는 AI 컨텍스트와 태거를 끕니다.
- 분모가 0이면 결과는 `null`, 표는 `n/a`입니다. Noir가 가져온 HTTP 행만 분모에 들어갑니다. 값, WebSocket 동작, 실제 실행 시 접근 가능성은 측정 범위 밖입니다.

### 다른 도구로 저장소별 결과 재현

해당 행에 표시된 커밋을 체크아웃하고 같은 `exclude_paths`와 `scope`를 적용해 스캔합니다. `specs`에 열거된 파일에서 서버 경로를 포함한 HTTP 동작을 읽고, 행에 `spec_prefix`가 있을 때만 적용합니다. 양쪽에서 경로 세그먼트 전체를 차지하는 파라미터를 `{}`로 바꾼 뒤 메서드와 경로를 비교합니다. 경로의 대소문자와 끝 슬래시는 유지합니다. 일치 행과 명세에만 있는 행, 코드에만 있는 행을 먼저 세고 위의 두 비율을 계산합니다.

### 탐지, 파라미터와 인증 가드

**탐지.** 같은 파일과 제외 경로를 사용해 기술 제한 없이 다시 스캔합니다. 탐지 목록에는 엔드포인트를 하나도 출력하지 않은 기술도 들어갑니다. 저장소와 기술별로 고정된 기술의 탐지 여부와 OpenAPI를 포함해 해당 저장소의 코드 기술 목록 밖에서 탐지된 기술을 기록합니다. 강제 스캔 또는 자동 스캔에만 있는 행은 해당 기술이 기여한 HTTP 행끼리 비교해 셉니다. 메서드, Noir가 경로 세그먼트 전체를 차지하는 변수를 정규화한 URL, 해당 기술의 출처 범위를 사용하며 같은 키가 여러 번 나타나면 각각 셉니다. 차이가 난 메서드, URL, 소스 위치는 `tmp/scoreboard/`의 저장소별 탐지 파일에 있습니다. 기술별 집계는 차이가 난 행 수를 합산하고 다른 탐지 기술의 합집합을 표시합니다. 추가로 탐지된 기술도 실제 서비스에 쓰일 수 있습니다.

**파라미터.** 명세가 보안 스킴으로 선언한 자격 증명(`Authorization` 헤더, API 키 헤더나 쿠키)은 양쪽 모두 이 비교에서 제외하며, 아래 guard 집계가 이를 다룹니다. 기존 통합 스캔에서 일치한 HTTP 행마다 해당 기술만 스캔한 코드 결과와 OAS만 스캔한 명세 결과를 찾습니다. 메서드와 Noir의 경로 변수 정규화를 사용하고, 같은 형태의 후보가 여러 개이면 통합 행에 기록된 소스 위치와 정확한 URL로 구분합니다. 행을 찾을 수 없거나 하나로 특정할 수 없으면 결과 생성을 중단합니다. 각 행에서 (위치, 이름) 쌍의 중복을 제거합니다. 헤더 이름은 대소문자를 무시합니다. 세그먼트 전체를 차지하는 경로 변수는 양쪽 URL에서 차지하는 순서로 비교합니다. 나머지 경로 이름과 쿼리·쿠키 이름은 대소문자까지 같아야 합니다. 요청 본문은 별도로 집계하며 JSON, body, form의 필드 이름이 같으면 인코딩에 관계없이 일치합니다. JSON/body 입력의 이름이 `body`이면 본문 전체와 구별할 수 없어 양쪽 모두에서 제외합니다. 실제 JSON 속성 이름이 `body`인 경우도 해당하며 반대쪽에서 식별한 필드는 그대로 셉니다. Noir는 URL에서 경로 변수를, 보안 스킴에서 인증 입력을 추론할 수 있습니다. 각 집합의 일치 수를 전체 행에 걸쳐 합산한 뒤 명세 쪽 개수로 나누면 recall, 코드 쪽 개수로 나누면 agreement입니다.

**입력 타입.** 별도의 코드 스캔과 OpenAPI 스캔에서 확인한 JSON Schema 타입을 비교합니다. 중첩 속성 및 배열 원소를 포함해 입력의 위치와 이름으로 비교합니다. 한쪽에만 있거나 서로 다른 타입은 각 스캔에서 확인된 쪽에 집계합니다. 경로 파라미터와 자격 증명 입력은 제외합니다.

**인증 가드.** OAS 전용 스캔에서는 `oas2_access` 또는 `oas3_access`가 붙인 `auth` 태그를 읽습니다. 동작에 선언한 `security`가 전역 설정보다 우선합니다. 명시적인 빈 목록, 익명을 허용하는 `{}` 대안, 선언이 없는 경우는 공개로 셉니다. 스킴 목록이 있으면 Noir는 목록에 없는 스킴을 포함한 대안을 제외합니다. 코드 전용 스캔은 `--use-all-taggers`를 켜고 이름이 `_auth`로 끝나는 프레임워크 태거가 엔드포인트에 `auth`를 붙였을 때 가드가 있다고 봅니다. 인가 전용 태그와 인증 정보 파라미터는 이 집계에서 제외합니다. 일치한 행 하나당 명세와 코드의 가드 유무 조합 네 가지 중 하나를 셉니다. 코드 쪽의 공개 판정은 Noir가 인증 가드를 찾지 못했다는 뜻입니다. 오래된 명세나 태거의 탐지 한계로도 차이가 날 수 있습니다.

현재 코퍼스의 저장소마다 고정된 코드 기술이 하나이므로 스캔 횟수는 저장소당 1회에서 4회, 41개 저장소 전체에서 164회로 늘어납니다. 스캔 시간은 약 4배로 예상합니다. 자동 탐지와 태깅에 드는 시간은 서비스마다 다르며 체크아웃과 파일 추출은 한 번만 수행합니다.

### 명시적인 배포 접두사 보정

Supabase Auth는 `spec_prefix: "/auth/v1"`을 선언합니다. `openapi.yaml:37-38`은 호스팅 서버 URL을 `https://{project}.supabase.co/auth/v1`로 지정합니다. 서비스는 로컬 경로를 등록합니다. `internal/api/api.go:219-222`는 `/` 라우터를 열고 `:268`은 `/token`을 등록합니다. `internal/api/router.go:17-31`은 경로를 그대로 chi에 넘깁니다. API는 이 라우터에 직접 전달하고(`api.go:498,520`), `cmd/serve_cmd.go:63-75`는 `/auth/v1` 마운트 없이 API를 HTTP 서버 핸들러로 설치합니다. 따라서 이 접두사는 소스에서 누락된 경로가 아닌 호스팅 배포 경계입니다.

실행기는 이 명세를 가져오기 전에 **임시 복사본의 루트 서버 URL**에서 명시된 접두사만 제거합니다. 그러면 Noir가 자체 병합을 하기 전에 명세 행이 로컬 경로가 됩니다. 선언된 모든 서버 경로가 설정한 접두사와 정확히 같은지 검사하며 경로·동작별 서버 재정의가 있으면 거부합니다. 원본 체크아웃과 코드 행은 바꾸지 않고 별도 엔드포인트 매처도 추가하지 않습니다. 보정한 명세의 행 번호는 임시 복사본을 가리키며, 코드 위치는 고정된 원본 소스를 가리킵니다.

Flowable은 프로세스 컨트롤러 라이브러리에 `spec_prefix: "/flowable-rest/service"`를 선언합니다. 커밋된 Swagger 2 문서의 20행이 이 `basePath`를 지정합니다. 별도 REST 애플리케이션은 `modules/flowable-app-rest/src/main/resources/flowable-default.properties:2`에서 `/flowable-rest` 컨텍스트를, 43행에서 `/service` 서블릿 경로를 설정합니다. Spring Boot 자동 구성 모듈의 `BaseRestApiConfiguration.java:41-48`은 이 서블릿 매핑을 설치합니다. 배포 설정은 스캔 범위인 `modules/flowable-rest/src/main` 라이브러리 밖에 있으며, 직접 작성한 컨트롤러는 로컬 경로를 등록합니다(예: `DeploymentCollectionResource.java:106`). 실행기는 Swagger 2의 `basePath`가 정확히 일치하는지 확인하고 임시 복사본의 값만 `/`로 바꿉니다. 동작 경로는 바꾸지 않습니다.

Owncast는 다릅니다. `webserver/router/router.go:93`은 생성된 API를 `/api/`에 마운트합니다. 명세의 `/api`는 소스에도 있으므로 유지합니다. Supabase Auth와 Flowable에만 접두사 보정이 있습니다. 파라미터 표기는 Noir 자체 정규화를 사용하며 대소문자, 끝 슬래시, `ANY`, 와일드카드, 상수 접두사, 게이트웨이 재작성 매칭을 추가하지 않습니다. 게이트웨이 규칙은 API 동작과 일대일로 대응하지 않아 제외합니다.

### 소스 판정에 따른 추정치

기술별로 코드에만 있는 행과 명세에만 있는 행을 **모두 합쳐 최대 25개**를 검토합니다. 저장소와 양쪽 목록에 표본 수를 배분한 뒤, 정렬한 각 목록에서 일정 간격으로 행을 뽑습니다. 특정 설정에서 실제로 요청을 처리한다는 근거가 있으면 조건부 경로도 `real`로 판정합니다. 라우터가 등록한 메서드는 도달한 핸들러가 그 메서드를 직접 거부하더라도 `real`로 판정합니다. 요청이 라우터에서 핸들러까지 전달되기 때문이며, 아래 런타임 대조와 같은 기준입니다. Noir가 올바르게 보고한 패턴이 명세의 경로를 이미 포함하면 `covered`로 표시합니다. 기존 대조 결과에는 두 표기가 그대로 남습니다.

추정 정밀도는 (일치 행 + 코드에만 있는 실제 경로의 추정 수)를 전체 보고 행 수로 나눈 값입니다. 추정 재현율은 일치 행 수를 (일치 행 + 명세에만 있는 행 중 누락되었거나 주소가 잘못 보고된 경로의 추정 수)로 나눈 값입니다. 저장소별로 판정이 가능한 표본의 비율을 해당 쪽 전체 행 수에 곱한 뒤 합산합니다. 두 지표 모두 일치 행이 유효하다고 가정합니다. 표본을 결정적으로 선택하므로 신뢰 구간을 산출하지 않으며, 코드 분석과 명세에서 모두 빠진 경로는 측정할 수 없습니다. 추정치에는 판정 가능한 표본 수, 미분류 수, 판정 보류 수(`cannot_tell`)가 함께 표시됩니다. 불일치 행이 있는 저장소에서 해당 쪽에 판정 가능한 표본이 하나도 없으면 그 추정치는 제공하지 않습니다. 결과 JSON의 `marked_by_verdict`를 코드 쪽 판정별 개수와 비교하면 오류와 실제 경로에 각각 얼마나 자주 resolution 표시가 붙는지 확인할 수 있습니다.

판정을 추가하려면 워크플로 산출물의 기술별 `*-audit-sample.json`을 열고, 고정 커밋에서 핸들러와 마운트 경로를 확인합니다. `scripts/scoreboard/labels.tsv`에 저장소, 기술, 앱 커밋, 표본의 원래 side·메서드·URL, 판정, 상대 경로와 줄 번호(`file:line`), 한 문장의 근거를 탭으로 구분해 추가합니다. 코드 쪽은 `real`, `false_positive`, `wrong_address`를, 명세 쪽은 `miss`, `not_served`, `covered`, `wrong_address`를 사용합니다. 어느 쪽이든 소스만으로 판단하기 어렵다면 `cannot_tell`과 그 이유를 기록합니다. 커밋이나 표본이 바뀌어 기존 판정이 맞지 않으면 새 근거를 확인한 뒤 갱신합니다.

### 과거 소스 감사

아래 날짜가 있는 표는 측정 스냅샷에 대한 수동 감사입니다. 초기 감사는 기술별로 불일치 행을 최대 25개씩 확인했습니다. 저장소와 spec-only/code-only 조합에 표본 수를 배분하고 정렬된 목록에서 일정 간격으로 선택합니다. 전체 오류 추정치가 아닌 표본 개수이며, 같은 동작이 양쪽 불일치에 포함될 수 있습니다.

분류는 분석기 누락, 분석기 오탐, 오래되거나 잘못된 명세, 문서화되지 않은 경로, 분석기 오류가 아닌 접두사·메서드·끝 슬래시 차이, 기타입니다. 분류는 비율을 바꾸지 않습니다. 이 표는 행별 판정을 저장소에 기록하기 전에 작성했습니다.

<!-- AUDIT -->

감사 날짜: 2026-11-15. 153개 불일치 행을 고정된 소스와 대조했습니다.

| Technology | Audited | Analyzer miss | Stale spec | Undocumented route | Prefix/method/slash | Other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| cs_aspnet_core_minimal_api | 0 | 0 | 0 | 0 | 0 | 0 |
| go_chi | 25 | 1 | 2 | 10 | 11 | 1 |
| go_echo | 25 | 9 | 4 | 12 | 0 | 0 |
| go_gin | 25 | 0 | 4 | 21 | 0 | 0 |
| go_mux | 25 | 0 | 1 | 24 | 0 | 0 |
| js_express | 11 | 0 | 0 | 11 | 0 | 0 |
| python_django | 0 | 0 | 0 | 0 | 0 | 0 |
| python_fastapi | 25 | 25 | 0 | 0 | 0 | 0 |
| ts_nestjs | 17 | 0 | 0 | 17 | 0 | 0 |

이 감사는 분석기 리비전 `8184cd4`에서 했습니다. 여기서 찾은 누락 중 두 가지는 그 뒤 고쳐졌습니다. FastAPI 행의 누락 25건은 모두 InvokeAI의 `/api` 접두사 손실([#3614](https://github.com/owasp-noir/noir/issues/3614))이었고, go_chi의 누락은 supabase/auth의 SCIM 접두사([#3616](https://github.com/owasp-noir/noir/issues/3616))였습니다. FastAPI에 남은 불일치 4건은 다시 감사하지 않았습니다. 나머지 끝 슬래시 차이는 보정하지 않습니다. Express 불일치 11개 행은 모두 감사했습니다.

확장 감사: 2026-11-15, 분석기 리비전 `54ff7225277f691ac19816faad875c52979e39c0`. 새로 고정한 저장소 5개의 불일치 행 137개를 추가로 소스와 대조했습니다. langflow 행은 2026-11-16에 `830b4cfce775d24812f4b0305df6fc24359dcdcb`에서 다시 감사했습니다. 각 저장소의 양쪽을 별도로 표본 추출합니다. 한쪽이 25개 이하면 전부, 더 많으면 정렬된 목록에서 `floor(i * count / 25)` 위치의 25개를 확인합니다. 위의 과거 표는 유지하며 기존 코퍼스를 현재 리비전으로 다시 감사했다는 뜻이 아닙니다. 기존 저장소 10개의 모든 측정값 필드는 커밋된 기준 결과와 같습니다.

| Repository | Spec-only audited | Code-only audited | Analyzer miss | Analyzer false positive | Stale spec | Undocumented route | Prefix/method/slash | Other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| flowable-engine | 2 | 25 | 0 | 0 | 0 | 24 | 0 | 3 |
| NodeBB | 25 | 25 | 23 | 17 | 1 | 8 | 1 | 0 |
| gotify | 0 | 10 | 0 | 0 | 0 | 10 | 0 | 0 |
| langflow | 0 | 25 | 0 | 0 | 0 | 24 | 0 | 1 |
| pretalx | 0 | 25 | 0 | 0 | 0 | 25 | 0 | 0 |

Flowable의 기타 3건은 명세의 리터럴 `users` 동작 2개와 표본에 든 `{family}` 컨트롤러 행 1개입니다. `ProcessInstanceIdentityLinkResource.java:49,73,98-100`은 경로를 등록하고 `users` 또는 `groups`인지 확인합니다. 리터럴과 파라미터의 특수화 차이입니다. 나머지 표본 동작은 실제 등록되어 있지만 계약에는 없습니다. Gotify 표본은 UI·문서, 명시적인 HEAD health, 조건부 MCP 경로입니다. Pretalx 표본은 REST 계약 밖의 주최자·일정·발표 제출 UI 경로입니다.

NodeBB는 라우트 모듈마다 마운트 이름을 인자로 넘깁니다. `src/routes/index.js:236-254`는 기본값이 `admin`, `user`, `tags` 등인 플러그인 훅에서 이름을 받고, `src/routes/admin.js` 같은 모듈은 경로를 `/${name}/...`로 만듭니다. 명세는 기본 이름으로 적혀 있고 Noir는 `/api/{name}/...`와 `/{name}/...`를 출력하므로, 같은 라우트가 불일치 양쪽에 한 번씩 나타납니다. 표본의 누락 23건과 오탐 16건이 이 원인입니다. 추가 오탐 1건은 `index.js:136`의 미들웨어 전용 `router.all` 정규식입니다. `src/middleware/index.js:130-133`은 `next()`만 호출합니다. 오래된 명세 1건은 삭제된 읽기 API의 세션 삭제 경로이며, 대체 경로는 `src/routes/write/users.js:66`에 등록되어 있습니다. 접두사 차이 1건은 `/ping`으로, 소스가 설정 가능한 `relative_path`를 앞에 붙입니다(`src/webserver.js:152,191`).

Langflow는 처음에 명세의 84개 동작 중 4개만 일치했습니다. 패키지 `__init__.py`에서 다시 내보낸 라우터가 `/api/v1`과 `/api/v2`를 잃었기 때문입니다([#3625](https://github.com/owasp-noir/noir/issues/3625)). 이를 고친 뒤에는 84개가 모두 일치합니다. 표본으로 본 코드 전용 25행 중 24행은 프로젝트가 `include_in_schema=False`로 명세에서 숨긴 라우트입니다. 라우터에 지정한 경우(`api/v1/deployments.py:36`, `models.py:24`, `knowledge_bases.py:35`)와 라우트에 지정한 경우가 있습니다. 나머지 1행은 `main.py:584`의 정적 파일 마운트입니다.

<!-- /AUDIT -->

### 다시 실행하기와 산출물

```sh
ruto scoreboard
bash docs/scripts/check_doc_parity.sh
hwaro build -i docs
```

매주 또는 수동 실행 시 워크플로가 기본 브랜치에서 측정하고 행별 결과를 업로드합니다. 저장소별 일치 행이 줄거나 명세에만 있는 행이 늘면 작업이 실패합니다. 레시피는 컴파일 게이트를 거치는 `build-release`에 의존합니다. git, tar, 캐시에 없는 커밋을 가져올 네트워크가 필요합니다. 체크아웃과 복사본은 `$TMPDIR/noir-codex-scoreboard/`에 보관합니다. `TMPDIR`이 없으면 `/tmp/noir-codex-scoreboard/`를 사용합니다. 저장소별 matched/spec-only/code-only 목록과 기술별 감사 표본은 git에서 제외된 `tmp/scoreboard/`에 작성하며 커밋하지 않습니다.

작은 회귀 비교 스냅샷인 [`scripts/scoreboard/results.json`](https://github.com/owasp-noir/noir/blob/main/scripts/scoreboard/results.json)에는 개수, 비율, 표시 개수, 저장소 커밋, 날짜, 분석기 리비전이 있습니다. 분석기 리비전과 코퍼스가 같으면 스냅샷 날짜를 유지합니다. 실행 전에 분석기와 의존성 변경을 커밋해야 합니다. 수정되거나 추적되지 않은 `src` 파일과 변경된 shard 매니페스트가 있으면 거부합니다. 출력은 정렬하며 실행 시간과 절대 임시 경로를 넣지 않습니다.

Hwaro는 커밋된 마크다운 표를 렌더링하고 빌드 시 결과 JSON을 읽지 않습니다. 따라서 결과 파일은 `docs/data/` 대신 코퍼스와 함께 보관합니다. CI의 지원 기술 문서 생성기는 이 레시피를 호출하거나 코퍼스를 가져오지 않습니다. 사이트는 오프라인으로 빌드할 수 있습니다.

### 선택하지 않은 후보

- **spring-petclinic-rest**: 메서드 매핑은 빌드 시 명세에서 생성하며 체크아웃에 없습니다. 그래서 0%가 나와도 분석기 실패가 아닙니다.
- **juice-shop**: 명세는 B2B 주문만 다룹니다. 서비스 전체를 평가하면 일치도가 주로 명세의 좁은 범위를 반영합니다.
- **이전 Spring 대체 후보**: 초기 조사에서 spring-cloud-dataflow, ThingsBoard, Stirling-PDF에는 적합한 커밋된 계약이 없었습니다. 이번 확장에는 동작 15개의 Flowable decision 계약 대신 동작 184개의 process 서비스 Swagger 2 계약을 넣었습니다. OpenAPI 3 대안은 계속 제외합니다. `docs/public-api/references/openapi/README.md:5-7`이 불완전하다고 명시합니다. 안정된 Swagger 문서는 소스 주석에서 생성한 뒤 수동으로 보정한다고 `references/swagger/README.md:7-13`에 설명하며, 생성기의 `tools/flowable-oas-generator/pom.xml:51-84`가 프로세스 컨트롤러 패키지를 지정합니다.
- **두 번째 Express 후보**: Directus의 계약은 넓은 범위를 다루지만 현재 Access, Policies, Panels, Notifications, Deployment API가 없고 오래된 OAuth·관계 경로가 남아 있습니다. 추가하지 않았으며 이번에 NodeBB를 두 번째 Express 데이터 포인트로 넣었습니다. RealWorld Express 앱에는 커밋된 OpenAPI 문서가 없었습니다.
- **OWASP/crAPI**: 공유 명세가 여러 서비스에 걸쳐 있어 한 코드 기술의 별도 분모로 쓸 수 없습니다.
- **spring-petclinic-microservices**: 확인한 커밋에 OpenAPI 문서가 없습니다.
- **VAmPI**: 독립적인 Flask 선언 대신 같은 명세로 Connexion이 경로를 생성합니다.
- **shlink**: 코퍼스가 이미 충분한 기술을 다뤄서 넣지 않았습니다. 명세가 오래됐기 때문은 아닙니다.
- **ASP.NET Core 최소 API** — CleanArchitecture는 빌드할 때 `src/Web/wwwroot/openapi/v1.json`을 생성합니다. 커밋된 NSwag 파일 두 개는 클라이언트 생성 설정입니다. dotnet-starter-kit은 API 버전별 명세를 제공하고, TodoApp은 `Todo.Api/Program.cs`에서 `MapOpenApi()`를 호출합니다. 세 저장소 모두 서비스 명세를 커밋하지 않았습니다.
- **Echo** — Gotenberg는 모듈 라우트를 Echo에 등록하지만, 기여 안내서에 따르면 OpenAPI 생성기와 결과물은 별도 저장소인 gotenberg.dev에 있습니다. Memos의 `proto/gen/openapi.yaml`에는 작업 92개가 있습니다. Protoc이 gRPC-Gateway에서 제공하는 protobuf 정의로부터 이 문서를 생성합니다.
- **Gorilla mux** — Mattermost의 Makefile은 `api/v4/source/`의 조각을 이어 붙입니다. 완성된 v4 문서는 체크아웃에 없습니다. Tyk는 Gateway 작업 66개의 계약을 커밋하지만, `swagger.yml`이 원격 master 브랜치의 스키마를 참조합니다. Noir가 가져오기 오류를 보고하므로 스코어보드 실행이 중단됩니다.
- **Nakadi** — 직접 관리하는 계약은 측정에 적합하며, 메서드와 경로가 일치하는 라우트는 43개입니다. 다만 Gradle 멀티 모듈 빌드에서는 문서와 컨트롤러가 서로 다른 프로젝트에 속합니다. 스코어보드는 병합된 행만 일치로 집계하므로 두 쪽의 행을 짝지을 수 없습니다.
- **Spring** — Halo의 CI는 Spring WebFlux에서 작업 410개의 `aggregated.json`을 다시 생성합니다. `SwaggerConfig.java`는 v1alpha1 API 경로와 일부 로그인 및 초기 설정 경로를 선택합니다. Apollo 포털은 별도 apollo-openapi 저장소의 특정 버전 문서에서 Spring 인터페이스를 생성합니다.
- **NestJS** — NocoDB의 버전별 스키마에는 v3 스크립트와 대시보드 등 라이선스가 필요한 작업이 포함되지만, 커뮤니티 버전 체크아웃에는 해당 컨트롤러가 없습니다. 데이터베이스별 Swagger 엔드포인트는 데이터베이스 하나만 설명합니다. Ghostfolio는 README에 일부 공개 경로를 설명하고, Amplication은 실행 중인 NestJS 서비스에서 Swagger 문서를 생성합니다. 두 저장소 모두 서비스 계약을 커밋하지 않았습니다.

이번 확장에서 확인했지만 넣지 않은 후보는 다음과 같습니다. apache/fineract(Spring 매핑이 아닌 JAX-RS `@Path` 리소스), novuhq/novu(내보내기가 API 키 인증 없는 엔드포인트를 제거), thomiceli/opengist(문서가 토큰 API만 다루고 라우트와 대조하는 검사가 없음), dyrector-io/dyrectorio(Swagger 설정만 커밋되어 있고 생성된 문서는 없음), 그리고 PrefectHQ/prefect, freqtrade/freqtrade, healthchecks/healthchecks, PostHog/posthog, wger-project/wger, statping-ng/statping-ng(커밋된 서비스 OpenAPI 문서 없음)입니다. Langflow는 스키마 생성기를 도입한 커밋에 고정했습니다. 현재 head에서는 워크플로 라우트가 스캔 범위 밖의 별도 `lfx` 패키지에서 옵니다. 이 커밋은 점수를 보기 전에 골랐으며, 현재 Langflow를 측정한 결과는 아닙니다.
