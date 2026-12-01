// Points the main download button at the visitor's platform, highlights that platform's card, and
// fills in the latest release's version and package sizes. The static page works if any of this fails.
(function () {
  var REPO = "https://github.com/afj176/ai-gym";
  var assets = { setup: "AiGym-Setup-x64.exe", zip: "AiGym-win-x64.zip", mac: "AiGym-macOS.zip", linux: "AiGym-linux.tar.gz" };
  var platforms = {
    windows: { label: "Download for Windows", asset: "setup" },
    mac: { label: "Download for Mac", asset: "mac" },
    linux: { label: "Download for Linux", asset: "linux" }
  };

  function detect() {
    var ua = navigator.userAgent || "";
    var hint = (navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || "";
    var text = (hint + " " + ua).toLowerCase();
    if (/android|iphone|ipad|ipod/.test(text)) return null;
    if (text.indexOf("win") !== -1) return "windows";
    if (text.indexOf("mac") !== -1) return "mac";
    if (text.indexOf("linux") !== -1 || text.indexOf("x11") !== -1) return "linux";
    return null;
  }

  var os = detect();
  var hero = document.getElementById("hero-download");
  var heroLabel = document.getElementById("hero-download-label");

  function link(key) {
    var el = document.querySelector('[data-asset="' + key + '"]');
    return el ? el.getAttribute("href") : "#download";
  }

  if (os && hero && heroLabel) {
    heroLabel.textContent = platforms[os].label;
    hero.setAttribute("href", link(platforms[os].asset));
  }

  // The download section's platform switch: one panel at a time, starting with the visitor's platform.
  document.documentElement.classList.remove("no-js");
  var tabs = Array.prototype.slice.call(document.querySelectorAll('[role="tab"][data-tab]'));
  function select(name, focus) {
    tabs.forEach(function (tab) {
      var on = tab.getAttribute("data-tab") === name;
      tab.setAttribute("aria-selected", on ? "true" : "false");
      tab.tabIndex = on ? 0 : -1;
      var panel = document.getElementById(tab.getAttribute("aria-controls"));
      if (panel) panel.hidden = !on;
      if (on && focus) tab.focus();
    });
  }
  tabs.forEach(function (tab, i) {
    tab.addEventListener("click", function () { select(tab.getAttribute("data-tab")); });
    tab.addEventListener("keydown", function (e) {
      var step = e.key === "ArrowRight" ? 1 : e.key === "ArrowLeft" ? -1 : 0;
      if (!step) return;
      e.preventDefault();
      select(tabs[(i + step + tabs.length) % tabs.length].getAttribute("data-tab"), true);
    });
  });
  if (tabs.length) select(os || "windows");

  if (!window.fetch) return;
  fetch("https://api.github.com/repos/afj176/ai-gym/releases/latest", { headers: { Accept: "application/vnd.github+json" } })
    .then(function (r) { return r.ok ? r.json() : null; })
    .then(function (release) {
      if (!release || !release.tag_name) return;
      var version = String(release.tag_name).replace(/^v/i, "");
      if (/^\d+\.\d+(\.\d+)?$/.test(version)) {
        document.querySelectorAll("[data-version]").forEach(function (el) { el.textContent = version; });
      }
      var published = {};
      (release.assets || []).forEach(function (asset) { if (asset.size > 0) published[asset.name] = asset.size; });
      Object.keys(assets).forEach(function (key) {
        var size = published[assets[key]];
        document.querySelectorAll('[data-size="' + key + '"]').forEach(function (el) {
          el.textContent = size ? "· " + Math.round(size / 1e6) + " MB" : "";
        });
        // A platform whose package is not in the latest release yet links to its build instructions instead.
        document.querySelectorAll('[data-asset="' + key + '"][data-fallback]').forEach(function (el) {
          if (size) return;
          el.setAttribute("href", el.getAttribute("data-fallback"));
          el.firstChild.textContent = "Build from source ";
        });
      });
      if (os && hero) hero.setAttribute("href", link(platforms[os].asset));
    })
    .catch(function () { /* keep the static links */ });
})();
