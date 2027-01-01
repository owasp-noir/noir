+++
title = "API agreement scoreboard"
description = "Code analyzer recall and agreement against pinned repositories' own API specifications."
weight = 2
+++

This source-only measurement compares code analyzers with the OpenAPI contracts kept in real repositories. It pins two repositories for each of 20 technologies and one for Nextcloud, for 41 pins total. The expansion introduces Flask, ASP.NET Core MVC, Ktor, Kotlin Spring, Fastify and Axum, and adds a second repository wherever the corpus previously had one. The corpus prioritizes inspectable contracts, so its numbers cannot be generalized to all projects using a framework.

<!-- SCOREBOARD -->

Measured: 2026-12-09. Analyzer source: `40f25afed8bd82695f9634c2548bf5613e627846`.

A technology measured on one repository is a single data point.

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

## Runtime route reference

For Express, Hono, FastAPI, Gin, Django, NestJS, Spring, Rails, Laravel and ASP.NET Core, Noir also compares its HTTP endpoints with the framework's registered routes. On these small purpose-written apps, precision is the share of reported method/path pairs in the route table. Recall is the share of registered pairs Noir finds. The scoreboard measures agreement with real repositories’ OpenAPI contracts, where an undocumented route can still be live. The runtime corpus covers selected routing features and cannot estimate accuracy across production applications. It scores registration only. Parameters, guards and implicit dispatch such as HEAD falling back to GET are outside the comparison.

Run `ruto runtime-reference` to generate the sorted tables from the pinned runtimes. Use `ruto runtime-reference -- django` to refresh one application. Each `routes.json` lists `method` and `path` pairs. Its `provenance.json` records the framework, its runtime version and the UTC generation date. Express records a route-level `.all()` as `_all`, rendered as `ALL`. Hono reports `ALL` and its pass-through middleware is excluded. FastAPI lists the methods supplied to `api_route` and the reference app disables automatic docs. Gin lists each verb registered by `Any`. The comparison preserves these method differences and applies Noir’s placeholder normalization on both sides.

To reproduce a runtime row with another tool, scan the same app’s `src/` and compare its normalized HTTP method/path pairs to the matching `routes.json`. Use the intersection over the registered pairs for recall and over the reported pairs for precision. The functional suite scans only each app’s `src/`. A missing `routes.json` makes that example pending. Each app’s `known-gaps.txt` records missed and extra pairs. A new difference fails the spec, and a resolved difference fails until its entry is removed.

## Method

Each entry in [`scripts/scoreboard/corpus.json`](https://github.com/owasp-noir/noir/blob/main/scripts/scoreboard/corpus.json) contains only its repository pin, code technology, service scope, selected in-tree OpenAPI files, optional `support_files`, `spec_prefix` and `exclude_paths`, and a short note. Exclusions are explicit service boundaries passed to Noir's existing `--exclude-path` option and included in snapshot identity: NodeBB's separate web installer (`install/web.js:63-68`) and Gotify's example plugin (`plugin/example/echo/echo.go:74-77`) are outside their scored services. The runner shallow-fetches the pinned object and exports that service and the selected spec and support files into scratch space. Supporting files such as a root dependency manifest supply detector context. Other OpenAPI entry documents are removed. Compiled WebAssembly (`*.wasm`) and CSV datasets (`*.csv`) are excluded; neither is route source for a scored analyzer. Scanner errors stop publication. Corpus applications are never built, installed, or run.

The original endpoint series uses a combined scan with the pinned code analyzers forced and the OAS2/OAS3 detectors enabled. The counts use its optimized HTTP rows: **matched** has both the scored code technology and a `spec` contributor in `details.technologies`; **spec-only** lacks the scored code contributor; **code-only** lacks a spec contributor. A singleton contributor comes from `details.technology`. Technology totals sum repository counts before computing ratios.

- **Recall** = matched / (matched + spec-only), the share of documented HTTP operations found by the code analyzer.
- **Agreement** = matched / (matched + code-only), the share of code output also documented. It is a lower bound on precision if matched spec operations are valid, not measured precision. Real undocumented health, admin and UI routes lower it.
- **Marked** counts code endpoints carrying any nonempty `resolution` map once. Each `claim:status` is also counted separately against the same code denominator; claims can overlap. Unmarked does not mean verified correct. This scan runs with taggers and AI context disabled.
- Empty denominators are `null` in results and `n/a` in tables. Only HTTP rows that Noir imports can enter the denominators. Values, WebSocket operations and runtime reachability are outside these measurements.

### Reproduce a repository row with another tool

Check out the commit listed for the row and scan its `scope` with the same `exclude_paths`. Read HTTP operations from the listed `specs`, including their server paths. Apply `spec_prefix` only when the row declares it. Match by method and path, replacing whole-segment path parameters with `{}` on both sides. Keep literal path case and trailing slashes. Report the matched, spec-only and code-only counts before applying the two ratios above.

### Detection, parameters and guards

**Detection.** An unrestricted scan of the same staged files and exclusions supplies the technology inventory, including detectors that emitted no endpoints. Each repository/technology row records whether Noir detected that pin and lists every detected technology outside the repository’s code pins, including OpenAPI. Forced-only and automatic-only count HTTP rows carrying the scored contributor in just one scan. The comparison uses the method, Noir’s normalized whole-segment placeholders and the contributor’s origin scope. Equal keys retain their multiplicity. The per-repository detection files in `tmp/scoreboard/` list the differing methods, URLs and locations. Technology totals sum the differences and list the union of other technologies. Additional detections can be legitimate.

**Parameters.** Credentials a document declares through its security schemes (an `Authorization` header, an API-key header or cookie) are left out of this comparison on both sides; the guard counts below cover them. For each HTTP row matched by the original combined scan, the runner looks up its independent rows in a code-only scan for that technology and an OAS-only scan. It uses the same method and Noir’s placeholder normalization, then the merged row’s source locations and exact URL to distinguish same-shaped candidates. A missing or ambiguous join stops publication. Each side contributes a set of (location, name) pairs per row. Header names are case-insensitive. Whole-segment path parameters compare by slot in their respective URLs. Other path names, query names and cookie names compare literally, including case. A separate set compares JSON, body and form fields by exact name across encodings. A JSON/body input named `body` supplies no identifiable field and is omitted on either side, including a literal JSON property of that name. Named fields on the other side still count. Noir can infer path parameters from URLs and credentials from security schemes, so these counts describe its imported reports. For each set, recall divides the shared count by the document count, and agreement divides it by the code count, after summing across rows.

**Typed inputs.** The scoreboard compares declared JSON Schema types from independent code and OpenAPI scans. It matches each type by input location and name, including nested properties and array items. Missing or differing types appear on the side that reported each type. It excludes path parameters and credentials.

**Guards.** The OAS-only scan retains the importer’s `auth` tag from `oas2_access` or `oas3_access`. Operation-level `security` overrides the root declaration. An explicit empty list, an anonymous `{}` alternative or no declaration counts as open. The importer filters unknown schemes when a scheme registry exists. The code-only scan enables `--use-all-taggers` and counts an endpoint as guarded when a framework tagger ending in `_auth` emits the endpoint tag `auth`. Authorization-only and credential parameter tags supply no authentication signal. Each matched row contributes to one of four counts according to those two signals. Open on the code side means Noir found no authentication guard. A stale document or a guard beyond the tagger’s coverage can produce a disagreement.

The current corpus has one code technology per repository. It therefore takes four scans per repository instead of one (164 scans across the 41 pins). Allow roughly four times the scanning time as a planning estimate. Automatic detection and tagging costs depend on the service, and each checkout and export is shared.

### Explicit deployment-prefix adjustment

Supabase Auth declares `spec_prefix: "/auth/v1"`. Its `openapi.yaml:37-38` declares the hosted server URL `https://{project}.supabase.co/auth/v1`. The service itself registers root-local routes: `internal/api/api.go:219-222` opens the `/` router, and `:268` registers `/token`. `internal/api/router.go:17-31` passes these paths directly to chi. The API forwards directly to that router (`api.go:498,520`), and `cmd/serve_cmd.go:63-75` installs the API as the HTTP server handler without an `/auth/v1` mount. So the prefix is a hosted deployment boundary, not a missing source prefix.

Before importing that spec, the runner removes the explicitly declared prefix from its **staged copy's root server URLs**, which makes its spec rows local before Noir joins them. It validates that every declared server path exactly equals the configured prefix, and rejects scoped server overrides. The original checkout and code rows stay unchanged. Spec line numbers for adjusted documents refer to the retained staged copy; code locations refer to the pinned source. No endpoint matcher is added.

Flowable declares `spec_prefix: "/flowable-rest/service"` for its process-controller library. The committed Swagger 2 document declares that `basePath` at line 20. The separate REST application supplies `/flowable-rest` through `modules/flowable-app-rest/src/main/resources/flowable-default.properties:2` and the `/service` servlet path at line 43. `BaseRestApiConfiguration.java:41-48` in the Spring Boot autoconfigure module installs that servlet mapping. These deployment settings are outside the scoped `modules/flowable-rest/src/main` library; its hand-written controllers register local paths (for example, `DeploymentCollectionResource.java:106`). The runner requires an exact Swagger 2 `basePath` match and changes only the staged value to `/`. It does not alter operation paths.

Owncast is different: `webserver/router/router.go:93` mounts the generated API at `/api/`. Its spec's `/api` is in the source and is retained. Only Supabase Auth and Flowable have prefix adjustments. Noir's own normalization still handles placeholder spellings; this recipe adds no case, slash, `ANY`, wildcard, constant-prefix or gateway-rewrite matching. Gateway technologies are excluded because coverage rules are not one-to-one API operations.

### Source-labelled estimates

Each technology contributes at most 25 unmatched rows **across both sides combined**. The sampler shares those slots among repositories and sides, then takes evenly spaced rows from each sorted list. A conditional registration counts as real when the code shows a configuration that serves it. A method the router registers also counts as real when the handler it reaches then rejects that method itself, as the runtime comparison below does: the router dispatches the request. A documented spelling already served by a correctly reported pattern is `covered`. The original join still shows both spellings.

Estimated precision is (matched + estimated real code-only rows) / all reported rows. Estimated recall is matched / (matched + estimated document-only misses and wrong addresses). Each repository projects its decided sample share onto its own unmatched count before the scoreboard sums across repositories. Both estimates assume matched rows are valid. The deterministic sample gives no confidence interval and cannot measure routes absent from both sources. Each estimate includes its decided sample size, unlabelled count and `cannot_tell` count. A nonempty side with no decided sample makes the corresponding estimate unavailable. In the JSON, compare `marked_by_verdict` with each code verdict count to see how often resolution marks identify errors or appear on real routes.

To label a row, open the technology’s `*-audit-sample.json` in the scoreboard artifact. Trace the handler and its mounts in the pinned source. Add one tab-separated line to `scripts/scoreboard/labels.tsv` with the repository, technology, application commit, exact side, method, URL, verdict, relative `file:line` and a sentence of evidence. Use `real`, `false_positive` or `wrong_address` on the code side and `miss`, `not_served`, `covered` or `wrong_address` on the document side. Use `cannot_tell` on either side and record what the source leaves unresolved. A changed pin or sample can leave a label stale. Check the new evidence before updating it.

### Historical source audits

The dated table below records a manual audit of the measured snapshot. The initial audit sampled up to 25 unmatched rows per technology. Slots are allocated across repository/side buckets, then evenly spaced positions are taken within each sorted bucket. These are sample counts, not estimated totals. An operation can appear on both unmatched sides.

Classifications are analyzer miss, analyzer false positive, stale or wrong spec, undocumented route, prefix/method/slash difference that is not an analyzer error, and other. They do not change the ratios. These historical counts predate the checked-in row labels.

<!-- AUDIT -->

Audit date: 2026-11-15. 153 unmatched rows checked against the pinned sources.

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

This audit was taken at analyzer revision `8184cd4`. Two of the misses it found have since been fixed: the FastAPI row's 25 misses were all InvokeAI's dropped `/api` prefix ([#3614](https://github.com/owasp-noir/noir/issues/3614)), and the go_chi miss was supabase/auth's SCIM prefix ([#3616](https://github.com/owasp-noir/noir/issues/3616)). FastAPI's remaining 4 unmatched rows have not been re-audited. Residual slash differences are left visible. All 11 unmatched Express rows were audited.

Expansion audit: 2026-11-15, analyzer revision `54ff7225277f691ac19816faad875c52979e39c0`. Another 137 unmatched rows were checked against the five new pinned repositories; the langflow row was re-audited on 2026-11-16 at `830b4cfce775d24812f4b0305df6fc24359dcdcb`. Each side is sampled separately: all rows if there are at most 25, otherwise 25 evenly spaced rows from the sorted list, at index `floor(i * count / 25)`. The historical table above is retained; it is not a current re-audit of the original corpus. All metric fields for the ten original repositories are unchanged from the committed baseline.

| Repository | Spec-only audited | Code-only audited | Analyzer miss | Analyzer false positive | Stale spec | Undocumented route | Prefix/method/slash | Other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| flowable-engine | 2 | 25 | 0 | 0 | 0 | 24 | 0 | 3 |
| NodeBB | 25 | 25 | 23 | 17 | 1 | 8 | 1 | 0 |
| gotify | 0 | 10 | 0 | 0 | 0 | 10 | 0 | 0 |
| langflow | 0 | 25 | 0 | 0 | 0 | 24 | 0 | 1 |
| pretalx | 0 | 25 | 0 | 0 | 0 | 25 | 0 | 0 |

Flowable's three “other” rows are two documented literal `users` operations and one sampled controller row with `{family}`. `ProcessInstanceIdentityLinkResource.java:49,73,98-100` registers and validates `users` or `groups`; this is a literal-versus-parameter specialization. Its other sampled operations are real registrations absent from the contract. Gotify's sample contains UI/docs, explicit HEAD health and conditional MCP routes. Pretalx's sample contains organiser, agenda and submission UI routes outside its REST contract.

NodeBB passes each route module its mount name as an argument. `src/routes/index.js:236-254` takes the names from a plugin hook whose defaults are `admin`, `user`, `tags` and so on, and modules such as `src/routes/admin.js` build their paths as `/${name}/...`. The spec documents the default names; Noir emits `/api/{name}/...` and `/{name}/...`, so one route shows up on both unmatched sides. This accounts for 23 sampled misses and 16 false positives. One further false positive is the middleware-only `router.all` regex at `index.js:136`; `src/middleware/index.js:130-133` only calls `next()`. The stale row documents the removed read-API session-delete path; `src/routes/write/users.js:66` registers its replacement. The prefix row is `/ping`, whose source prepends configurable `relative_path` (`src/webserver.js:152,191`).

Langflow first matched 4 of its 84 documented operations: routers re-exported through package `__init__.py` files lost `/api/v1` and `/api/v2` ([#3625](https://github.com/owasp-noir/noir/issues/3625)). With that fixed, all 84 match. Of the 25 sampled code-only rows, 24 are routes the project hides from its contract with `include_in_schema=False`, on the router (`api/v1/deployments.py:36`, `models.py:24`, `knowledge_bases.py:35`) or on the route; the other is the static-file mount at `main.py:584`.

<!-- /AUDIT -->

### Re-run and artifacts

```sh
ruto scoreboard
bash docs/scripts/check_doc_parity.sh
hwaro build -i docs
```

The weekly and manually dispatched scoreboard workflow runs this recipe on the default branch. It uploads the row reports and flags repositories with fewer matches or more document-only rows than the committed snapshot. The recipe uses `build-release` through the compile gate. It needs git, tar, and network access for uncached pins. Checkouts and exports live under `$TMPDIR/noir-codex-scoreboard/` (or `/tmp/noir-codex-scoreboard/`). Per-repository matched/spec-only/code-only lists and per-technology audit samples are written to ignored `tmp/scoreboard/`; they are not committed.

The compact regression snapshot is [`scripts/scoreboard/results.json`](https://github.com/owasp-noir/noir/blob/main/scripts/scoreboard/results.json). It contains counts, ratios, marks, repository pins, date and analyzer revision. The snapshot date is preserved when analyzer revision and corpus pins are unchanged. Commit analyzer/dependency changes before running; dirty or untracked `src` files and modified shard manifests are rejected. Output is sorted and excludes durations and absolute scratch paths.

Hwaro renders the committed Markdown tables. It does not read the results file at build time, so the file lives with the corpus rather than in `docs/data/`. CI's supported-doc generator does not call this recipe or fetch the corpus. Site builds work offline.

### Candidates not selected

- **spring-petclinic-rest**: method mappings are generated from its spec during build and absent from the checkout, so a 0% score would not be an analyzer failure.
- **juice-shop**: its spec intentionally covers B2B orders only; scoring the entire service made agreement primarily a measure of that limited scope.
- **Earlier Spring replacements**: spring-cloud-dataflow, ThingsBoard and Stirling-PDF had no suitable committed contract in the initial investigation. This expansion admits Flowable's 184-operation process-service Swagger 2 contract instead of its 15-operation decision contract. Its OpenAPI 3 alternatives remain excluded: `docs/public-api/references/openapi/README.md:5-7` explicitly says they are incomplete. The stable Swagger documents are identified as generated from source annotations with manual corrections in `references/swagger/README.md:7-13`; the generator selects the process-controller package at `tools/flowable-oas-generator/pom.xml:51-84`.
- **Second Express candidate**: Directus has a broad contract, but it omits current Access, Policies, Panels, Notifications and Deployment APIs and retains obsolete OAuth/relation paths. It was not added; NodeBB now provides the second Express data point. The RealWorld Express app had no committed OpenAPI document.
- **OWASP/crAPI**: its shared contract spans several services and cannot supply a separate denominator for one code technology.
- **spring-petclinic-microservices**: no checked-in OpenAPI document at the inspected pin.
- **VAmPI**: Connexion constructs routes from the same spec rather than independent Flask declarations.
- **shlink**: left out because the corpus already covered enough technologies, not because its contract is stale.
- **ASP.NET Core minimal APIs** — CleanArchitecture builds `src/Web/wwwroot/openapi/v1.json`. Its two committed NSwag files configure client generation. dotnet-starter-kit serves a document per API version, and TodoApp calls `MapOpenApi()` in `Todo.Api/Program.cs`. None of the three commits its service document.
- **Echo** — Gotenberg registers module routes on Echo, but its contributing guide places the OpenAPI generator and its output in the separate gotenberg.dev repository. Memos commits 92 operations in `proto/gen/openapi.yaml`. Protoc generates them from protobuf definitions served through gRPC-Gateway.
- **Gorilla mux** — Mattermost's Makefile concatenates `api/v4/source/` fragments. The checkout lacks the assembled v4 document. Tyk commits a 66-operation Gateway contract, but `swagger.yml` references a schema on the remote master branch. Noir reports an incomplete import, which stops the scoreboard.
- **Nakadi** — Its hand-maintained contract is suitable, and 43 routes agree by method and path. The multi-module Gradle build places the document and controllers in different projects, so the scoreboard cannot pair their rows under its merged-row matching rule.
- **Spring** — Halo's CI regenerates the 410-operation `aggregated.json` from Spring WebFlux. `SwaggerConfig.java` selects v1alpha1 API paths and specific login and setup paths. Apollo's portal generates Spring interfaces from a versioned document in the separate apollo-openapi repository.
- **NestJS** — NocoDB's versioned schemas include licensed operations, such as v3 scripts and dashboards, whose controllers are absent from the community checkout. Its per-base Swagger endpoint describes a single database. Ghostfolio documents selected public routes in its README. Amplication creates Swagger documents from running NestJS services. Neither commits a service contract.

Also inspected for this expansion and not added: apache/fineract (JAX-RS `@Path` resources, not Spring mappings); novuhq/novu (its export removes endpoints without API-key authentication); thomiceli/opengist (the document covers only the token API and nothing checks it against the routes); dyrector-io/dyrectorio (the Swagger configuration is committed, the generated document is not); and PrefectHQ/prefect, freqtrade/freqtrade, healthchecks/healthchecks, PostHog/posthog, wger-project/wger and statping-ng/statping-ng (no committed service OpenAPI document). Langflow is pinned to the commit that introduced its schema generator: at its current head the workflow routes come from the separate `lfx` package, outside the scanned scope. The pin was chosen before its score was seen and does not measure current Langflow.
