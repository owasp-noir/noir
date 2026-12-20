/* Mermaid diagrams, themed from the live palette and re-rendered when the
   visitor flips the theme. The old shortcode hardcoded `theme: "dark"`, which
   rendered black-on-black once light mode existed.

   The renderer is fetched from jsdelivr, the same CDN the current site uses,
   and only on pages that contain a diagram. */
(function () {
  "use strict";

  var nodes = document.querySelectorAll("pre.mermaid");
  if (!nodes.length) return;

  // Keep the source: mermaid replaces the element's contents with an SVG.
  var sources = [];
  nodes.forEach(function (n) { sources.push(n.textContent); });

  /* Custom properties declared with light-dark() do not resolve when read off
     :root, so probe a real element for the computed colors instead. */
  function palette() {
    // Write all probes before reading styles so the browser resolves them
    // in one pass, even for colors shared by several diagram elements.
    var probes = document.createElement("div");
    probes.style.cssText = "position:absolute;visibility:hidden";
    var colors = {};
    ["surface", "heading", "border", "bg-subtle", "text", "border-subtle", "text-muted", "bg"].forEach(function (name) {
      var probe = document.createElement("span");
      probe.dataset.token = name;
      probe.style.color = "var(--" + name + ")";
      probes.appendChild(probe);
    });
    document.body.appendChild(probes);
    Array.from(probes.children).forEach(function (probe) {
      colors[probe.dataset.token] = getComputedStyle(probe).color;
    });
    var body = getComputedStyle(document.body);
    var theme = {
      background: body.backgroundColor,
      primaryColor: colors["surface"],
      primaryTextColor: colors["heading"],
      primaryBorderColor: colors["border"],
      secondaryColor: colors["bg-subtle"],
      secondaryTextColor: colors["text"],
      secondaryBorderColor: colors["border"],
      tertiaryColor: colors["bg-subtle"],
      tertiaryTextColor: colors["text"],
      tertiaryBorderColor: colors["border-subtle"],
      lineColor: colors["text-muted"],
      textColor: body.color,
      mainBkg: colors["surface"],
      nodeBorder: colors["border"],
      clusterBkg: colors["bg-subtle"],
      clusterBorder: colors["border-subtle"],
      titleColor: colors["heading"],
      edgeLabelBackground: colors["bg"],
      fontFamily: getComputedStyle(document.documentElement).getPropertyValue("--font-sans") || "sans-serif"
    };
    probes.remove();
    return theme;
  }

  var mq = window.matchMedia("(prefers-color-scheme: light)");
  var renderedTheme;
  function render() {
    var theme = document.documentElement.getAttribute("data-theme") || (mq.matches ? "light" : "dark");
    if (!window.mermaid || renderedTheme === theme) return;
    renderedTheme = theme;
    nodes.forEach(function (n, i) {
      n.removeAttribute("data-processed");
      n.textContent = sources[i];
    });
    window.mermaid.initialize({
      startOnLoad: false,
      securityLevel: "strict",
      theme: "base",
      themeVariables: palette()
    });
    window.mermaid.run({ nodes: Array.prototype.slice.call(nodes) });
  }

  /* Pinned to an exact version with a subresource integrity hash. A floating
     `mermaid@10` tag resolves to whatever the newest 10.x happens to be, which
     means a third party can change the script this site executes. Bump both
     values together:
       curl -sfL <url> | openssl dgst -sha384 -binary | openssl base64 -A */
  var script = document.createElement("script");
  script.src = "https://cdn.jsdelivr.net/npm/mermaid@10.9.1/dist/mermaid.min.js";
  script.integrity = "sha384-WmdflGW9aGfoBdHc4rRyWzYuAjEmDwMdGdiPNacbwfGKxBW/SO6guzuQ76qjnSlr";
  script.crossOrigin = "anonymous";
  script.referrerPolicy = "no-referrer";
  script.onload = function () {
    render();

    // Re-render on an explicit toggle...
    new MutationObserver(render).observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"]
    });
    // ...and on an OS-level change while the toggle sits at "auto".
    if (mq.addEventListener) mq.addEventListener("change", render);
    else if (mq.addListener) mq.addListener(render);
  };
  script.onerror = function () {
    // Leave the source text visible rather than an empty box.
    nodes.forEach(function (n) { n.classList.add("mermaid-failed"); });
  };
  // Start the download shortly before the first diagram comes into view.
  if ("IntersectionObserver" in window) {
    var observer = new IntersectionObserver(function (entries) {
      if (!entries.some(function (entry) { return entry.isIntersecting; })) return;
      observer.disconnect();
      document.head.appendChild(script);
    }, { rootMargin: "600px 0px" });
    nodes.forEach(function (node) { observer.observe(node); });
  } else {
    document.head.appendChild(script);
  }
})();
