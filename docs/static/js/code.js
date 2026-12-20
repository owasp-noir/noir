/* Highlight code, then give every block a language label and a copy button. */
(function () {
  "use strict";

  // Observe the pre, since inline code can span multiple lines. Hidden
  // examples will be highlighted when their tab becomes visible.
  if (window.hljs && typeof window.hljs.highlightElement === "function") {
    var blocks = document.querySelectorAll('pre > code[class*="language-"]');
    if ("IntersectionObserver" in window) {
      var observer = new IntersectionObserver(function (entries) {
        entries.forEach(function (entry) {
          if (!entry.isIntersecting) return;
          observer.unobserve(entry.target);
          window.hljs.highlightElement(entry.target.querySelector("code"));
        });
      }, { rootMargin: "600px 0px" });
      blocks.forEach(function (code) { observer.observe(code.parentElement); });
    } else {
      blocks.forEach(function (code) { window.hljs.highlightElement(code); });
    }
  }

  var COPY_ICON = '<svg class="ic ic-copy" aria-hidden="true"><use href="#i-copy"/></svg>';
  var CHECK_ICON = '<svg class="ic ic-check" aria-hidden="true"><use href="#i-check"/></svg>';

  var T = window.NOIR_I18N || {};
  var COPY = T.copy || "Copy";
  var COPIED = T.copied || "Copied";
  var COPY_MANUAL = T.copyManual || "Press Ctrl C";

  function labelFor(code) {
    var match = /(?:^|\s)language-([\w+#-]+)/.exec(code.className || "");
    if (match) return match[1];
    return "code";
  }

  /* The async Clipboard API rejects on an unfocused document and does not
     exist outside a secure context, so keep the old execCommand path as a
     fallback rather than telling the reader to copy it by hand. */
  function legacyCopy(text) {
    var ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.cssText = "position:absolute;left:-9999px;top:0";
    document.body.appendChild(ta);
    ta.select();
    var ok = false;
    try { ok = document.execCommand("copy"); } catch (e) { ok = false; }
    ta.remove();
    return ok;
  }

  // Resolve the selected block only on click. Each button keeps its own
  // feedback timer so repeated copies restore the original label.
  var timers = new WeakMap();
  document.addEventListener("click", function (event) {
    var btn = event.target.closest("button.code-copy, button.copy-link");
    if (!btn) return;
    var text = location.href;
    if (btn.classList.contains("code-copy")) {
      var pre = btn.closest(".code-block").querySelector("pre");
      var code = pre.querySelector("code") || pre;
      text = btn.hasAttribute("data-copy-code") ? code.textContent : code.innerText;
    }

    function done(ok) {
      var label = btn.querySelector("span");
      var previous = timers.get(btn);
      var initial = previous ? previous.initial : label.textContent;
      if (previous) clearTimeout(previous.timer);
      label.textContent = ok ? COPIED : COPY_MANUAL;
      btn.toggleAttribute("data-copied", ok);
      var timer = setTimeout(function () {
        btn.removeAttribute("data-copied");
        label.textContent = initial;
        timers.delete(btn);
      }, 1800);
      timers.set(btn, { initial: initial, timer: timer });
    }

    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(
        function () { done(true); },
        function () { done(legacyCopy(text)); }
      );
    } else {
      done(legacyCopy(text));
    }
  });

  document.querySelectorAll("[data-copy-code], .copy-link").forEach(function (btn) {
    btn.hidden = false;
  });

  // Parse each header variant once and clone it off the live page.
  var headers = {};
  function blockHeader(icon) {
    if (!headers[icon]) {
      var head = document.createElement("div");
      head.className = "code-block-head";
      head.innerHTML = '<svg class="ic" aria-hidden="true"><use href="#i-' + icon + '"/></svg>' +
        '<span class="code-lang"></span><button type="button" class="code-copy">' +
        COPY_ICON + CHECK_ICON + '<span class="code-copy-label" aria-live="polite"></span></button>';
      head.querySelector(".code-copy-label").textContent = COPY;
      headers[icon] = head;
    }
    return headers[icon].cloneNode(true);
  }

  /* :not(.mermaid) matters. The mermaid shortcode emits <pre class="mermaid">
     inside .prose, so a bare ".prose pre" wraps every diagram in a code block
     with a bogus "CODE" label and a Copy button that copies the rendered SVG's
     node labels. */
  document.querySelectorAll(".prose pre:not(.mermaid)").forEach(function (pre) {
    if (pre.parentElement && pre.parentElement.classList.contains("code-block")) return;

    var code = pre.querySelector("code");
    var syntax = code ? labelFor(code) : "code";
    var icon = /^(bash|sh|shell|console|powershell)$/.test(syntax) ? "terminal-2" : "code";
    var head = blockHeader(icon);
    head.querySelector(".code-lang").textContent = pre.getAttribute("aria-label") || syntax;

    var wrap = document.createElement("div");
    wrap.className = "code-block";
    wrap.appendChild(head);
    pre.replaceWith(wrap);
    wrap.appendChild(pre);
  });

  /* Tables get a horizontal scroller so a wide flag matrix scrolls inside its
     own frame instead of pushing the page out past the viewport on a phone. */
  document.querySelectorAll(".prose > table").forEach(function (table) {
    var wrap = document.createElement("div");
    wrap.className = "table-scroll";
    table.parentNode.insertBefore(wrap, table);
    wrap.appendChild(table);
  });

  /* Anchor links on headings. */
  document.querySelectorAll(".prose h2[id], .prose h3[id], .prose h4[id]").forEach(function (h) {
    if (h.querySelector(".heading-anchor")) return;
    var a = document.createElement("a");
    a.className = "heading-anchor";
    a.href = "#" + h.id;
    a.textContent = "#";
    a.setAttribute("aria-label", T.permalink || "Link to this section");
    h.appendChild(a);
  });
})();
