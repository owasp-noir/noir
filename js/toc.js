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

  var active;
  // Scroll only the index, never the article or the surrounding page.
  function revealCurrent() {
    if (!active || panel.hidden) return;
    var scroller = compact.matches ? panel : toc;
    var bounds = scroller.getBoundingClientRect();
    var row = active.getBoundingClientRect();
    if (row.top < bounds.top) scroller.scrollTop += row.top - bounds.top;
    else if (row.bottom > bounds.bottom) scroller.scrollTop += row.bottom - bounds.bottom;
  }

  function expand(open) {
    toggle.setAttribute("aria-expanded", String(open));
    panel.hidden = compact.matches && !open;
    if (open) revealCurrent();
  }

  function layout() {
    if (compact.matches) prose.before(toc);
    else if (toc.parentNode !== rail) rail.appendChild(toc);
    toggle.disabled = !compact.matches;
    expand(!compact.matches);
  }

  layout();
  compact.addEventListener("change", layout);
  toggle.addEventListener("click", function () { expand(panel.hidden); });
  document.addEventListener("click", function (event) {
    if (compact.matches && !panel.hidden && (!toc.contains(event.target) || event.target.closest("a"))) expand(false);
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

  // Only the button changes disclosure state. Navigating an index with hundreds
  // of headings must not open groups or shift other links under the pointer.
  var anchors = panel.querySelectorAll('a[href^="#"]');
  if (anchors.length > 30 || prose.querySelector(".install-picker")) {
    panel.querySelectorAll(":scope > ul > li > ul").forEach(function (list, index) {
      var link = list.previousElementSibling;
      if (!link || !link.matches("a")) return;
      var button = document.createElement("button");
      button.type = "button";
      button.className = "toc-disclosure";
      button.innerHTML = '<svg class="ic" aria-hidden="true"><use href="#i-chevron-right"/></svg>';
      button.setAttribute("aria-label", link.textContent + " · " + panel.dataset.subsections);
      list.id = "toc-section-" + index;
      list.hidden = true;
      button.setAttribute("aria-controls", list.id);
      button.setAttribute("aria-expanded", "false");
      list.parentElement.classList.add("toc-group");
      list.before(button);
    });
    panel.addEventListener("click", function (event) {
      var button = event.target.closest(".toc-disclosure");
      if (!button) return;
      var list = button.nextElementSibling;
      list.hidden = !list.hidden;
      button.setAttribute("aria-expanded", String(!list.hidden));
      paint(lastId);
    });
  }

  var links = Object.create(null);
  anchors.forEach(function (a) {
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
  var lastId = null;

  function paint(id) {
    var link = links[id];
    // A collapsed group represents its active child. Only one visible link
    // carries aria-current, even when the reader closes the current group.
    var closed = link && link.closest("ul[hidden]");
    if (closed) link = closed.parentElement.querySelector("a");
    if (link === active) return;
    if (active) active.removeAttribute("aria-current");
    active = link;
    if (active) active.setAttribute("aria-current", "location");
    if (!compact.matches && !toc.matches(":hover, :focus-within")) revealCurrent();
  }

  var header = document.querySelector(".site-header");
  var inset;

  function updateCurrent() {
    if (visible.size) {
      // Topmost heading currently inside the band wins.
      var topId = null;
      var target = null;
      visible.forEach(function (id) {
        if (topId === null || order[id] < order[topId]) topId = id;
        if (visible.size > 1 && headings[order[id]].matches(":target")) target = headings[order[id]];
      });
      // Two cards can share a row. Prefer the actual anchor when their
      // headings cross the band together, even if the jump did not scroll.
      lastId = topId;
      if (target && target.id !== topId) {
        var first = headings[order[topId]];
        if (target.getBoundingClientRect().top === first.getBoundingClientRect().top) lastId = target.id;
      }
    } else if (headings[0].getBoundingClientRect().top > inset) {
      lastId = null;
    }
    paint(lastId);
  }
  window.addEventListener("hashchange", updateCurrent);

  function onIntersection(entries) {
    entries.forEach(function (e) {
      if (e.isIntersecting) visible.add(e.target.id);
      else visible.delete(e.target.id);
    });

    updateCurrent();
  }

  // Exclude both sticky bars. Keep the band tall enough for anchor jumps on
  // short landscape screens, and rebuild it when the reading layout changes.
  var observer;
  function watchHeadings() {
    inset = header.offsetHeight + (compact.matches ? toggle.offsetHeight : 0);
    var bottom = Math.max(0, Math.min(Math.round(window.innerHeight * 0.72), window.innerHeight - inset - 72));
    var margin = -inset + "px 0px " + -bottom + "px 0px";
    if (observer && observer.rootMargin === margin) return;
    if (observer) observer.disconnect();
    visible.clear();
    observer = new IntersectionObserver(onIntersection, { rootMargin: margin });
    headings.forEach(function (h) { observer.observe(h); });
  }

  // A breakpoint change can fire with resize. Measure the sticky bars
  // once, after the compact toggle has moved into its final position.
  var frame;
  function scheduleWatch() {
    if (frame) return;
    frame = requestAnimationFrame(function () {
      frame = null;
      watchHeadings();
    });
  }
  scheduleWatch();
  compact.addEventListener("change", scheduleWatch);
  window.addEventListener("resize", scheduleWatch);
})();
