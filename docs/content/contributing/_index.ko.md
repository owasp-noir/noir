+++
title = "기여 가이드"
description = "버그를 제보하거나 문서를 다듬고 코드를 개선하는 등 다양한 방법으로 OWASP Noir에 기여할 수 있습니다."
toc = true

[cascade]
toc = true
+++

## 버그 제보하기

먼저 [GitHub 이슈](https://github.com/owasp-noir/noir/issues)에서 같은 문제가 이미 보고됐는지 확인하세요. 같은 이슈가 없다면 운영체제, Noir 버전, 재현 절차, 예상한 결과와 실제 결과를 적어 버그를 제보하세요.

## 문서 개선하기

각 가이드에서 **GitHub에서 이 페이지 수정**을 누르면 오타를 고치거나 예시를 보완할 수 있습니다. 설명을 바꿀 때는 `docs/content/`의 영어와 한국어 문서를 함께 수정하세요. `just docs-i18n-check`를 실행하면 번역본이 빠진 페이지를 찾을 수 있습니다.

## 풀 리퀘스트 보내기

1. [Noir 저장소](https://github.com/owasp-noir/noir)를 포크하고 `main`에서 새 브랜치를 만드세요.
2. 문서를 수정했다면 `just docs-serve`로 두 언어의 페이지를 미리 확인하세요. 코드를 수정했다면 [빌드 방법](@/development/how_to_build/index.ko.md)에 따라 빌드한 뒤 `just test`와 `just check`를 실행하세요.
3. 원본 저장소의 `main` 브랜치로 풀 리퀘스트를 보내세요. 무엇을 왜 바꿨는지, 어떻게 확인했는지 적어 주세요.

테스트 방법과 블로그 기고 절차는 [저장소 기여 지침](https://github.com/owasp-noir/noir/blob/main/.github/CONTRIBUTING.md)에서 확인할 수 있습니다.
