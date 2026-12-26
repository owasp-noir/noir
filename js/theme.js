/* Theme toggle: auto -> light -> dark -> auto.
   The pinned value is read back in header.html before first paint, so there is
   no flash. "auto" means: remove the attribute and let color-scheme decide,
   which resolves to dark when the visitor has no OS preference. */
(function () {
  "use strict";

  var KEY = "noir-theme";
  var MODES = ["auto", "light", "dark"];
  var root = document.documentElement;
  var btn = document.getElementById("themeToggle");
  if (!btn) return;

  var T = window.NOIR_I18N || {};
  var LABEL = {
    auto: T.themeAuto || "auto",
    light: T.themeLight || "light",
    dark: T.themeDark || "dark"
  };

  function updateButton(mode) {
    btn.setAttribute("data-mode", mode);
    var text = (T.theme || "Theme") + ": " + LABEL[mode];
    btn.setAttribute("aria-label", text);
    btn.title = text;
  }

  // The inline bootstrap has already read the preference before first paint.
  updateButton(root.getAttribute("data-theme") || "auto");

  btn.addEventListener("click", function () {
    var next = MODES[(MODES.indexOf(btn.getAttribute("data-mode")) + 1) % MODES.length];
    if (next === "auto") {
      root.removeAttribute("data-theme");
      try { localStorage.removeItem(KEY); } catch (e) {}
    } else {
      root.setAttribute("data-theme", next);
      try { localStorage.setItem(KEY, next); } catch (e) {}
    }
    updateButton(next);
  });
})();
