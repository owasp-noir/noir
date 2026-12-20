/* Search modal. Reads the fuse_json index hwaro emits at <base>/search.json,
   whose entries are { title, content, url, lang }. */
(function () {
  "use strict";

  var overlay = document.getElementById("searchOverlay");
  var input = document.getElementById("searchInput");
  var results = document.getElementById("searchResults");
  var trigger = document.getElementById("searchTrigger");
  var closeBtn = document.getElementById("searchClose");
  if (!overlay || !input || !results) return;

  var data = null;
  var pending = null;
  var loading = document.getElementById("searchLoading");
  var error = document.getElementById("searchError");
  var retry = document.getElementById("searchRetry");
  var active = -1;
  var empty = document.getElementById("searchEmpty");

  var base = (window.NOIR_BASE || "").replace(/\/+$/, "");
  var T = window.NOIR_I18N || {};

  /* Path component of base_url — "/noir" for https://owasp-noir.github.io/noir,
     "" for the bare host `hwaro serve` hands out. hwaro bakes this prefix into
     the urls it writes to search.json, so results are already root-absolute and
     ready to use; prepending base again produced /noir/noir/… 404s in
     production while staying invisible on a path-less local server. The prefix
     is only added when an entry is genuinely missing it. */
  var basePath = base.replace(/^[a-z][a-z0-9+.-]*:\/\/[^\/]*/i, "").replace(/\/+$/, "");

  function resolve(url) {
    if (!url) return "#";
    if (url.charAt(0) !== "/" || !basePath) return url;
    if (url === basePath || url.indexOf(basePath + "/") === 0) return url;
    return basePath + url;
  }

  // One request owns the loading state. Read the latest query when it
  // settles, even when the reader typed before the first response.
  function load() {
    if (data || pending) return;
    error.hidden = true;
    loading.hidden = false;
    pending = fetch(base + "/search.json")
      .then(function (r) {
        if (!r.ok) throw new Error(r.statusText);
        return r.json();
      })
      .then(function (json) {
        if (!Array.isArray(json)) throw new Error("Invalid search index");
        var lang = document.documentElement.lang;
        data = json.filter(function (item) {
          return !lang || !item.lang || item.lang === lang;
        }).map(function (item) {
          var title = String(item.title || "");
          var content = String(item.content || "");
          // Hwaro normally emits single spaces. Keep raw offsets for ranking
          // if another producer supplies irregular whitespace.
          var snippet = content.replace(/\s+/g, " ").trim();
          return {
            title: title,
            snippet: snippet,
            normalized: snippet === content,
            url: resolve(item.url || item.permalink),
            lowerTitle: title.toLowerCase(),
            lowerContent: content.toLowerCase()
          };
        });
        render(input.value);
      })
      .catch(function () { error.hidden = false; })
      .finally(function () {
        pending = null;
        loading.hidden = true;
      });
  }

  function escapeHtml(s) {
    return String(s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function escapeRe(s) {
    return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  }

  function mark(text, query) {
    var out = escapeHtml(text);
    if (!query) return out;
    return out.replace(new RegExp("(" + escapeRe(escapeHtml(query)) + ")", "gi"), "<mark>$1</mark>");
  }

  function snippet(hit, query) {
    var body = hit.item.snippet;
    var i = hit.item.normalized ? hit.offset : body.toLowerCase().indexOf(query.toLowerCase());
    if (i === -1) return body.slice(0, 160);
    var start = Math.max(0, i - 60);
    var end = Math.min(body.length, i + query.length + 110);
    return (start > 0 ? "…" : "") + body.slice(start, end).trim() + (end < body.length ? "…" : "");
  }

  function render(query) {
    input.removeAttribute("aria-activedescendant");
    input.setAttribute("aria-expanded", "false");
    empty.hidden = true;
    var q = query.trim();
    if (!data || !q) { results.innerHTML = ""; active = -1; return; }

    var ql = q.toLowerCase();
    var hits = [];

    for (var i = 0; i < data.length; i++) {
      var item = data[i];
      var ti = item.lowerTitle.indexOf(ql);
      var ci = item.lowerContent.indexOf(ql);
      if (ti === -1 && ci === -1) continue;
      hits.push({ item: item, offset: ci, score: ti !== -1 ? 1000 - ti : 500 - Math.min(ci, 400) });
    }

    hits.sort(function (a, b) { return b.score - a.score; });
    hits = hits.slice(0, 8);

    if (!hits.length) {
      results.innerHTML = "";
      empty.textContent = (T.noResults || "No results for") + ' "' + q + '"';
      empty.hidden = false;
      active = -1;
      return;
    }

    input.setAttribute("aria-expanded", "true");
    results.innerHTML = hits.map(function (h, n) {
      var url = h.item.url;
      return '<a class="search-result" role="option" aria-selected="false" id="search-result-' + n + '" href="' + escapeHtml(url) + '">' +
        "<strong>" + mark(h.item.title || "Untitled", q) + "</strong>" +
        "<span>" + mark(snippet(h, q), q) + "</span>" +
        "</a>";
    }).join("");
    active = -1;
  }

  function items() { return results.querySelectorAll(".search-result"); }

  function move(delta) {
    var list = items();
    if (!list.length) return;
    active = active < 0 && delta < 0 ? list.length - 1 : (active + delta + list.length) % list.length;
    input.setAttribute("aria-activedescendant", list[active].id);
    for (var i = 0; i < list.length; i++) {
      var on = i === active;
      list[i].classList.toggle("is-active", on);
      list[i].setAttribute("aria-selected", String(on));
      if (on) list[i].scrollIntoView({ block: "nearest" });
    }
  }

  function open() {
    input.value = "";
    render("");
    overlay.showModal();
    load();
  }

  function close() {
    overlay.close();
  }

  if (trigger) trigger.addEventListener("click", open);
  closeBtn.addEventListener("click", close);
  retry.addEventListener("click", function () { input.focus(); load(); });
  overlay.addEventListener("click", function (e) { if (e.target === overlay) close(); });
  overlay.addEventListener("keydown", function (e) {
    if (e.key !== "Tab") return;
    var last = results.lastElementChild || (error.hidden ? closeBtn : retry);
    if (e.shiftKey && e.target === input) {
      e.preventDefault();
      last.focus();
    } else if (!e.shiftKey && e.target === last) {
      e.preventDefault();
      input.focus();
    }
  });
  input.addEventListener("input", function () { render(input.value); });

  input.addEventListener("keydown", function (e) {
    if (e.isComposing) return;
    if (e.key === "ArrowDown") { e.preventDefault(); move(1); }
    else if (e.key === "ArrowUp") { e.preventDefault(); move(-1); }
    else if (e.key === "Enter") {
      var list = items();
      if (!list.length) return;
      e.preventDefault();
      (list[active >= 0 ? active : 0]).click();
    }
  });

  document.addEventListener("keydown", function (e) {
    if ((e.metaKey || e.ctrlKey) && (e.key === "k" || e.key === "K")) {
      e.preventDefault();
      overlay.open ? close() : open();
    } else if (e.key === "Escape" && overlay.open && !e.isComposing) {
      e.preventDefault();
      close();
    }
  });
})();
