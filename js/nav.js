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
  // Keep one version literal for the release script in partials/nav.html.
  var release = document.querySelector(".docs-release");
  if (release) {
    var version = document.createElement("b");
    version.textContent = document.querySelector(".header-version").textContent;
    release.querySelector("span").before(version);
  }

  // The chapter is rendered with the heading. Add a nested overview only
  // when the current page is inside a subgroup.
  var subgroup = current && current.closest(".sidebar-subgroup");
  if (subgroup) {
    var parent = subgroup.querySelector(".sidebar-sub a");
    if (parent && parent !== current) {
      var trail = document.querySelector(".docs-breadcrumb");
      var link = parent.cloneNode(false);
      link.textContent = subgroup.querySelector("summary span").textContent;
      link.prepend(trail.querySelector(".ic").cloneNode(true));
      trail.append(link);
    }
  }

  if (current && sidebar) {
    // Let deferred scripts finish building the article before measuring it.
    requestAnimationFrame(function () {
      var top = current.offsetTop;
      var height = sidebar.clientHeight;
      if (top > height) sidebar.scrollTop = top - height / 2;
    });
  }
})();
