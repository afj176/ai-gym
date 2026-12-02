// Draws the decorative waves and the illustrative loss chart, picks the visitor's platform in the hero and
// the download section, and fills in the latest release's version and package sizes.
// The page reads fine if any of this fails: every download link is already in the HTML.
(function () {
  var doc = document;
  doc.documentElement.classList.remove("no-js");

  // ---- Decorative oscilloscope waves in the hero ----
  doc.querySelectorAll("[data-wave]").forEach(function (path) {
    var v = path.getAttribute("data-wave").split(",").map(Number);
    var width = v[0], height = v[1], amp = v[2], cycles = v[3], phase = v[4], points = [];
    for (var x = 0; x <= width; x += 12) {
      var t = (x / width) * cycles * Math.PI * 2 + phase;
      var y = height / 2 + Math.sin(t) * amp * (0.75 + 0.25 * Math.sin(t / 3));
      points.push((x === 0 ? "M" : "L") + x + " " + y.toFixed(1));
    }
    path.setAttribute("d", points.join(" "));
  });

  // ---- An illustrative run: loss falls over 12 steps, held-out loss is measured every second step ----
  var lossLine = doc.getElementById("lossLine");
  if (lossLine) {
    var train = [], held = [];
    for (var s = 1; s <= 12; s++) {
      train.push([s, 2.4 * Math.pow(0.9, s) + 0.35 + (s % 3 === 0 ? 0.05 : s % 2 === 0 ? -0.03 : 0)]);
      if (s % 2 === 0) held.push([s, 2.5 * Math.pow(0.92, s) + 0.45]);
    }
    var line = function (points) {
      var w = 640, h = 250, pad = 26, lo = 0.9, hi = 2.6;
      return points.map(function (p, i) {
        var x = pad + (p[0] - 1) / 11 * (w - 2 * pad);
        var y = pad + (hi - p[1]) / (hi - lo) * (h - 2 * pad);
        return (i === 0 ? "M" : "L") + x.toFixed(1) + " " + y.toFixed(1);
      }).join(" ");
    };
    var d = line(train);
    lossLine.setAttribute("d", d);
    doc.getElementById("lossArea").setAttribute("d", d + " L614 224 L26 224 Z");
    doc.getElementById("heldLine").setAttribute("d", line(held));
    doc.getElementById("lossPulse").setAttribute("opacity", "1");
  }

  // ---- Scope's reel loops without a seam: a second, hidden-from-readers copy follows the first ----
  var reel = doc.getElementById("reel");
  var still = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  if (reel && !still) {
    Array.prototype.slice.call(reel.children).forEach(function (tile) {
      var copy = tile.cloneNode(true);
      copy.setAttribute("aria-hidden", "true");
      var img = copy.querySelector("img");
      if (img) img.alt = "";
      reel.appendChild(copy);
    });
  }

  // ---- Platform: the hero buttons and the download tabs stay in step ----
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
  var tabs = Array.prototype.slice.call(doc.querySelectorAll('[role="tab"][data-tab]'));
  var picks = Array.prototype.slice.call(doc.querySelectorAll("[data-pick]"));
  function select(name, focus) {
    tabs.forEach(function (tab) {
      var on = tab.getAttribute("data-tab") === name;
      tab.setAttribute("aria-selected", on ? "true" : "false");
      tab.tabIndex = on ? 0 : -1;
      var panel = doc.getElementById(tab.getAttribute("aria-controls"));
      if (panel) panel.hidden = !on;
      if (on && focus) tab.focus();
    });
    picks.forEach(function (pick) { pick.classList.toggle("on", pick.getAttribute("data-pick") === name); });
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
  picks.forEach(function (pick) {
    pick.addEventListener("click", function () { select(pick.getAttribute("data-pick")); });
  });
  if (tabs.length) select(detect() || "windows");

  // ---- Latest release: version, package sizes, and a build link for a package that is not published yet ----
  if (!window.fetch) return;
  var assets = { setup: "AiGym-Setup-x64.exe", zip: "AiGym-win-x64.zip", macdmg: "AiGym-macOS.dmg", mac: "AiGym-macOS.zip", linux: "AiGym-linux.tar.gz" };
  fetch("https://api.github.com/repos/afj176/ai-gym/releases/latest", { headers: { Accept: "application/vnd.github+json" } })
    .then(function (r) { return r.ok ? r.json() : null; })
    .then(function (release) {
      if (!release || !release.tag_name) return;
      var version = String(release.tag_name).replace(/^v/i, "");
      if (/^\d+\.\d+(\.\d+)?$/.test(version)) {
        doc.querySelectorAll("[data-version]").forEach(function (el) { el.textContent = version; });
        doc.querySelectorAll("[data-version-line]").forEach(function (el) { el.hidden = false; });
      }
      var published = {};
      (release.assets || []).forEach(function (asset) { if (asset.size > 0) published[asset.name] = asset.size; });
      Object.keys(assets).forEach(function (key) {
        var size = published[assets[key]];
        doc.querySelectorAll('[data-size="' + key + '"]').forEach(function (el) {
          el.textContent = size ? "· " + Math.round(size / 1e6) + " MB" : "";
        });
        doc.querySelectorAll('[data-asset="' + key + '"][data-fallback]').forEach(function (el) {
          if (size) return;
          el.setAttribute("href", el.getAttribute("data-fallback"));
          var label = el.querySelector("[data-label]");
          if (label) label.textContent = "Build from source";
        });
      });
      // A release without the Mac disk image: the main button takes the ZIP, and the separate ZIP button goes away.
      if (!published[assets.macdmg]) {
        doc.querySelectorAll('[data-fallback-asset]').forEach(function (el) {
          var other = el.getAttribute("data-fallback-asset");
          var twin = doc.querySelector('[data-asset="' + other + '"]');
          if (!twin) return;
          el.setAttribute("href", twin.getAttribute("href"));
          var size = el.querySelector("[data-size]");
          if (size) size.textContent = published[assets[other]] ? "· " + Math.round(published[assets[other]] / 1e6) + " MB" : "";
          if (!published[assets[other]]) { var label = el.querySelector("[data-label]"); if (label) label.textContent = "Build from source"; }
          twin.hidden = true;
        });
      }
    })
    .catch(function () { /* keep the static links */ });
})();
