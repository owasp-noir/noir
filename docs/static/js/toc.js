/* Table-of-contents scroll-spy via IntersectionObserver.
   No scroll listener: headings report themselves as they cross a band just
   below the sticky header. */
(function () {
  "use strict";

  var toc = document.querySelector(".docs-toc");
  var prose = document.querySelector(".prose");
  if (!toc || !prose || !("IntersectionObserver" in window)) return;

  // Move the same list into the article on narrow screens, keeping its
  // keyboard order and anchor targets in sync with the desktop rail.
  var compact = window.matchMedia("(max-width: 1199px)");
  var rail = toc.parentNode;
  var toggle = toc.querySelector(".docs-toc-title");
  var panel = toc.querySelector("#tocLinks");

  var edit = document.querySelector(".docs-article-footer .edit-link");
  if (edit) toc.querySelector(".docs-tools").prepend(edit.cloneNode(true));

  function expand(open) {
    toggle.setAttribute("aria-expanded", String(open));
    panel.hidden = compact.matches && !open;
  }

  function layout() {
    if (compact.matches) prose.before(toc);
    else rail.appendChild(toc);
    toggle.disabled = !compact.matches;
    expand(!compact.matches);
  }

  layout();
  compact.addEventListener("change", layout);
  toggle.addEventListener("click", function () { expand(panel.hidden); });
  document.addEventListener("click", function (event) {
    if (compact.matches && (!toc.contains(event.target) || event.target.closest("a"))) expand(false);
  });
  toc.addEventListener("keydown", function (event) {
    if (compact.matches && event.key === "Escape") {
      expand(false);
      toggle.focus();
    }
  });
  toc.addEventListener("focusout", function (event) {
    if (compact.matches && event.relatedTarget && !toc.contains(event.relatedTarget)) expand(false);
  });

  // Large indexes can have hundreds of children. Keep the parent anchor
  // navigable independently of the native disclosure triangle.
  if (panel.querySelectorAll("a").length > 30 || prose.querySelector(".install-picker")) {
    panel.querySelectorAll(":scope > ul > li > ul").forEach(function (list) {
      var link = list.previousElementSibling;
      if (!link || !link.matches("a")) return;
      var group = document.createElement("details");
      var summary = document.createElement("summary");
      list.before(group);
      summary.appendChild(link);
      group.append(summary, list);
    });
  }

  var links = Object.create(null);
  toc.querySelectorAll('a[href^="#"]').forEach(function (a) {
    links[decodeURIComponent(a.getAttribute("href").slice(1))] = a;
  });

  var headings = Array.prototype.filter.call(
    prose.querySelectorAll("h2[id], h3[id]"),
    function (h) { return Object.prototype.hasOwnProperty.call(links, h.id); }
  );
  if (!headings.length) return;

  var order = Object.create(null);
  headings.forEach(function (h, i) { order[h.id] = i; });

  var visible = new Set();
  var lastId = headings[0].id;

  var active;
  function paint(id) {
    var link = links[id];
    if (!link || link === active) return;
    if (active) {
      active.classList.remove("is-active");
      active.removeAttribute("aria-current");
    }
    active = link;
    link.classList.add("is-active");
    link.setAttribute("aria-current", "location");
    var group = link.closest("details");
    if (group) group.open = true;
  }

  var headerH = document.querySelector(".site-header").offsetHeight;

  var io = new IntersectionObserver(function (entries) {
    entries.forEach(function (e) {
      if (e.isIntersecting) visible.add(e.target.id);
      else visible.delete(e.target.id);
    });

    if (visible.size) {
      // Topmost heading currently inside the band wins.
      var topId = null;
      visible.forEach(function (id) {
        if (topId === null || order[id] < order[topId]) topId = id;
      });
      lastId = topId;
    }
    paint(lastId);
  }, {
    rootMargin: "-" + (headerH + 4) + "px 0px -72% 0px",
    threshold: 0
  });

  headings.forEach(function (h) { io.observe(h); });
  paint(lastId);
})();
