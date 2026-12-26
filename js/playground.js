/* Hwaro renders all the scans so they are still readable without scripts. */
(function () {
  "use strict";

  var form = document.getElementById("playground");
  var url = new URL(location.href);
  var projects = form.querySelectorAll("[data-project]");
  var formats = form.querySelectorAll("[data-format]");

  // Match against the available choices. Unknown values keep the defaults.
  form.querySelectorAll("input").forEach(function (input) {
    if (url.searchParams.get(input.name) === input.value) input.checked = true;
  });

  form.querySelectorAll(".playground-source pre").forEach(function (pre) {
    var lines = pre.textContent.split("\n");
    pre.dataset.lines = lines.map(function (_, i) { return i + 1; }).join("\n");
  });

  function render() {
    var project = form.elements.project.value;
    var format = form.elements.format.value;
    projects.forEach(function (el) { el.hidden = el.dataset.project !== project; });
    formats.forEach(function (el) { el.hidden = el.dataset.format !== format; });

    // Keep the current comparison when switching languages.
    url.searchParams.set("project", project);
    url.searchParams.set("format", format);
    document.querySelectorAll(".lang-switcher a").forEach(function (a) {
      a.search = url.search;
    });
  }

  render();
  form.querySelectorAll("fieldset").forEach(function (el) { el.hidden = false; });
  form.addEventListener("change", function () {
    render();
    history.replaceState(null, "", url);
  });
})();
