+++
title = "A Noir Workshop at OWASP Korea Day 2026"
description = "Two hours of hands-on contributions to OWASP Noir at OWASP Korea Day."
date = "2026-12-08"
tags = ["community", "events"]
authors = ["hahwul"]
template = "blog_post"
cover = "cover.webp"
image = "/blog/owasp-korea-day-2026/cover.webp"
+++

On November 28, the OWASP Seoul Chapter held OWASP Korea Day 2026 at the SpaceShare Samseong Station Center. Alongside the talks and community sessions on security in the AI era, I ran a two-hour workshop where attendees could contribute to OWASP Noir. [Event program](https://www.owaspkr.org/2026/)

I started by introducing Noir, which finds endpoints in source code. Participants could edit a tagging rule in their browser, run Noir and file an issue about what they found, or work on a code change. The guide showed first-time contributors how to open a pull request with a single file edit on GitHub. [Workshop guide](https://owasp-noir.github.io/owasp-korea-day/)

During the workshop, attendees opened pull requests for both code and documentation. One attendee added a rule that applies the `crypto` tag to endpoints associated with LEA encryption. We merged it that same day. [PR #3949](https://github.com/owasp-noir/noir/pull/3949)

We also confirmed one vulnerability through the workshop's private reporting track. We plan to ship the fix in Noir v1.6.0.

I brought about 300 stickers of each design, one with the Noir logo and one with Hak. Attendees could pick them up throughout the event.

![Noir logo and Hak mascot stickers side by side on a dark surface](./stickers.webp)

## Issues and pull requests

From November 28 through December 8 (Korea Standard Time), we counted public issues labeled `owasp-korea-day` in `owasp-noir/noir`, along with pull requests and commits in that repository that referenced them. [GitHub issue list](https://github.com/owasp-noir/noir/issues?q=is%3Aissue+label%3Aowasp-korea-day+created%3A2026-11-28..2026-12-08)

<div>

| Activity | Count |
| --- | ---: |
| Issues | 66 of 72 closed, 6 open |
| Related PRs | 77, all merged |
| Submitted commits | 104 |
| Commits on `main` | 77 |

</div>

We counted each submitted commit SHA once and excluded branch merge commits. The totals include my 28 follow-up PRs and six issues I closed directly.

{% mermaid() %}
%%{init: {"xyChart": {"width": 430, "height": 255, "xAxis": {"labelFontSize": 15}, "yAxis": {"labelFontSize": 15}}, "themeVariables": {"xyChart": {"plotColorPalette": "var(--heading)"}}}}%%
xychart-beta
    accTitle: Cumulative issue closures
    accDescr: Closures rose from 28 on November 28 to 66 by December 8. Dates are in Korea Standard Time.
    title "Cumulative issue closures"
    x-axis ["11/28", "29", "30", "12/1", "2", "3", "4", "5", "6", "7", "8"]
    y-axis 0 --> 72
    line [28, 31, 31, 33, 33, 38, 61, 62, 62, 62, 66]
{% end %}

During the same period, attendees and other contributors opened plenty of PRs outside the scope of these figures.

Thanks to everyone who took part and contributed, and to the OWASP Seoul Chapter and event staff for making the workshop possible. [Read my personal recap.](https://www.hahwul.com/posts/2026/owasp-korea-day-2026-hands-on/)
