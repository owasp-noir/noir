+++
title = "OWASP Korea Day 2026에서 함께한 Noir 핸즈온"
description = "OWASP Korea Day에서 참가자들과 OWASP Noir에 직접 기여해 본 두 시간."
date = "2026-12-08"
tags = ["community", "events"]
authors = ["hahwul"]
template = "blog_post"
cover = "cover.webp"
image = "/blog/owasp-korea-day-2026/cover.webp"
+++

11월 28일, OWASP 서울 챕터가 스페이스쉐어 삼성역센터에서 OWASP Korea Day 2026을 열었습니다. AI 시대의 보안을 주제로 발표와 커뮤니티 세션이 이어졌고, 저는 두 시간 동안 참가자들과 함께 OWASP Noir에 직접 기여하는 핸즈온 랩을 진행했습니다. [행사 프로그램](https://www.owaspkr.org/2026/)

먼저 소스 코드에서 엔드포인트를 찾아 주는 도구인 Noir를 소개했습니다. 참가자들은 각자 해 보고 싶은 일을 골랐습니다. 브라우저에서 태그 규칙을 고쳐도 되고, Noir를 쓰다가 발견한 문제를 이슈로 올리거나 코드를 직접 수정해도 됐습니다. 오픈소스 기여가 처음인 분도 GitHub에서 파일 하나를 고쳐 PR을 올릴 수 있도록 예제를 준비했습니다. [핸즈온 가이드](https://owasp-noir.github.io/owasp-korea-day/)

현장에서 코드와 문서를 개선하는 PR이 올라왔습니다. 한 참가자분이 LEA 암호화 관련 엔드포인트에 `crypto` 태그를 붙이는 규칙을 보내 주셨고, 그날 바로 머지했습니다. [PR #3949](https://github.com/owasp-noir/noir/pull/3949)

취약점 제보 트랙에서 받은 비공개 제보를 검토해 Noir의 취약점 한 건을 확인했습니다. 수정 사항은 Noir v1.6.0에 담아 릴리스할 예정입니다.

Noir 로고와 Hak 스티커도 각각 300장 정도 준비했습니다. 참가자들이 행사 중에 자유롭게 가져갈 수 있도록 놓아뒀습니다.

![검은 바탕 위에 놓인 Noir 로고 스티커와 Hak 캐릭터 스티커](./stickers.webp)

## 이슈와 PR 집계

11월 28일부터 12월 8일까지 한국 시간 기준으로 `owasp-noir/noir`에서 `owasp-korea-day` 라벨이 붙은 공개 이슈와 같은 저장소에서 해당 이슈를 참조한 PR·커밋을 집계했습니다. [GitHub 이슈 목록](https://github.com/owasp-noir/noir/issues?q=is%3Aissue+label%3Aowasp-korea-day+created%3A2026-11-28..2026-12-08)

<div>

| 항목 | 집계 |
| --- | ---: |
| 이슈 | 72건 중 66건 종료 (6건 열림) |
| 관련 PR | 77건, 모두 머지 |
| PR에 제출된 커밋 | 104개 |
| `main` 반영 커밋 | 77개 |

</div>

제출 커밋은 SHA당 한 번만 세고 브랜치 병합 커밋은 제외했습니다. 제가 작성한 후속 PR 28건과 직접 닫은 이슈 6건도 집계에 포함했습니다.

{% mermaid() %}
%%{init: {"xyChart": {"width": 430, "height": 255, "xAxis": {"labelFontSize": 15}, "yAxis": {"labelFontSize": 15}}, "themeVariables": {"xyChart": {"plotColorPalette": "var(--heading)"}}}}%%
xychart-beta
    accTitle: 날짜별 누적 이슈 종료 건수
    accDescr: 11월 28일 28건에서 12월 8일 66건으로 늘었습니다. 날짜는 한국 시간 기준입니다.
    title "날짜별 누적 이슈 종료 건수"
    x-axis ["11/28", "29", "30", "12/1", "2", "3", "4", "5", "6", "7", "8"]
    y-axis 0 --> 72
    line [28, 31, 31, 33, 33, 38, 61, 62, 62, 62, 66]
{% end %}

같은 기간 행사 참가자와 프로젝트 기여자들이 이 집계 범위 밖에서도 일반 PR을 여럿 올렸습니다.

함께 실습하고 기여해 주신 참가자분들, 그리고 자리를 마련해 주신 OWASP 서울 챕터와 행사 스태프에게 감사드립니다. [개인 후기는 여기에서 읽을 수 있습니다.](https://www.hahwul.com/ko/posts/2026/owasp-korea-day-2026-hands-on/)
