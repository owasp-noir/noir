/* Header state, mobile drawer, sidebar collapse.
   No scroll listeners anywhere: the header's "over the hero" state comes from
   an IntersectionObserver, not from reading scrollY on every frame. */
(function () {
  "use strict";

  var root = document.documentElement;
  var header = document.querySelector(".site-header");

  /* ---- Header over the hero -------------------------------------------- */
  /* Transparent, bone ink, only while the page sits at the very top. As soon as
     anything scrolls beneath the bar it takes its background, otherwise hero
     copy passes through it and tangles with the nav links. */
  var sentinel = document.querySelector(".hero-sentinel");
  if (header && sentinel && header.hasAttribute("data-over-hero") && "IntersectionObserver" in window) {
    var headerH = parseInt(getComputedStyle(root).getPropertyValue("--header-h"), 10) || 64;
    var heroWatcher = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (entry.isIntersecting) header.setAttribute("data-over-hero", "");
        else header.removeAttribute("data-over-hero");
      });
    }, { rootMargin: "-" + headerH + "px 0px 0px 0px", threshold: 0 });
    heroWatcher.observe(sentinel);
  }

  /* ---- Mobile drawer ---------------------------------------------------- */
  var toggle = document.getElementById("drawerToggle");
  var scrim = document.getElementById("drawerScrim");
  var sidebar = document.getElementById("sidebar");
  var current = document.querySelector('.docs-sidebar a[aria-current="page"]');
  var mobile = window.matchMedia("(max-width: 900px)");
  var background = document.querySelectorAll(".skip-link, main, .site-footer, .docs-toc");

  function setDrawer(open) {
    if (open) root.setAttribute("data-drawer", "open");
    else root.removeAttribute("data-drawer");
    toggle.setAttribute("aria-expanded", String(open));
    toggle.setAttribute("aria-label", open ? toggle.dataset.closeLabel : toggle.dataset.openLabel);
    sidebar.inert = mobile.matches && !open;
    background.forEach(function (el) { el.inert = open; });
    if (open) {
      var first = current && current.getClientRects().length ? current : sidebar.querySelector("summary, a");
      if (first) first.focus();
    }
  }

  function closeDrawer() {
    if (!root.hasAttribute("data-drawer")) return;
    setDrawer(false);
    toggle.focus();
  }

  if (toggle && sidebar) {
    setDrawer(false);
    mobile.addEventListener("change", function () { setDrawer(false); });
    toggle.addEventListener("click", function () {
      if (root.hasAttribute("data-drawer")) closeDrawer();
      else setDrawer(true);
    });
    if (scrim) scrim.addEventListener("click", closeDrawer);
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape" && !document.querySelector("dialog[open]")) closeDrawer();
    });
    document.getElementById("searchTrigger").addEventListener("click", closeDrawer);
  }

  // Keep auto-generated child links only when the introduction omits them.
  var list = document.querySelector(".section-list");
  if (list) {
    var described = new Set();
    document.querySelectorAll(".prose a[href]").forEach(function (a) { described.add(a.href); });
    list.querySelectorAll("a").forEach(function (a) {
      if (described.has(a.href)) a.closest("li").remove();
    });
    if (!list.children.length) list.remove();
  }

  /* ---- Sidebar ----------------------------------------------------------- */
  // The drawer hides the current branch on small screens. Reuse the parent
  // overview links so the breadcrumb follows the same translated hierarchy.
  if (current) {
    var trail = document.createElement("nav");
    trail.className = "docs-breadcrumb";
    trail.setAttribute("aria-label", window.NOIR_I18N.breadcrumb);
    for (var group = current.closest("details"); group; group = group.parentElement.closest("details")) {
      var parent = group.querySelector(":scope > ul > li > a");
      if (!parent || parent === current) continue;
      var link = parent.cloneNode(false);
      link.textContent = group.querySelector("summary span").textContent;
      trail.prepend(link);
    }
    if (trail.children.length) document.querySelector(".docs-main article").prepend(trail);
  }
  if (current && sidebar && current.offsetTop > sidebar.clientHeight) {
    sidebar.scrollTop = current.offsetTop - sidebar.clientHeight / 2;
  }
})();
