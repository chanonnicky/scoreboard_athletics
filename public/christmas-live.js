(function () {
  "use strict";
  var out = document.getElementById("output"), last = "", current = null, seq = 0;

  function fit() { document.documentElement.style.setProperty("--fit", Math.min(innerWidth / 1920, innerHeight / 1080)); }
  addEventListener("resize", fit); fit();
  function e(v) { return String(v == null ? "" : v).replace(/[&<>"']/g, function (c) { return {"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]; }); }
  function drawNumber(result) {
    var value = result.number == null ? (result.person || {}).number : result.number;
    return value == null || value === "" ? "—" : String(value);
  }
  function fullName(p) {
    p = p || {};
    return ([String(p.title || "").trim() + String(p.first || "").trim(), String(p.last || "").trim()])
      .filter(Boolean).join(" ");
  }
  function boardHeading(title) {
    return '<div class="holiday-heading"><img class="xmas-brand" src="/christmas-art/thai-color-logo.png" alt=""><h1>' + e(title) + '</h1>' +
      '<div class="holiday-ornaments" aria-hidden="true"><i></i><i></i><i></i></div></div>';
  }
  // One centred Christmas lower third for winners and host/show items.
  // Children carry .xl3-a so the CSS can stagger them in after the card wipes open.
  function lowerThird(label, title, detail, image, number, prize) {
    return '<article class="xl3' + (number == null ? '' : ' xl3-winner') + '">' +
      '<div class="xl3-snow" aria-hidden="true"></div><div class="xl3-shine" aria-hidden="true"></div>' +
      '<div class="xl3-wreath" aria-hidden="true"></div>' +
      (number == null ? '' : '<div class="xl3-ticket xl3-a"><span>รหัสประจำตัว</span><strong>' + e(number) + '</strong></div>') +
      '<div class="xl3-copy">' + (label ? '<div class="xl3-label xl3-a">' + e(label) + '</div>' : '') +
      '<h1 class="xl3-a">' + e(title) + '</h1>' +
      (detail ? '<p class="xl3-a' + (prize ? ' xl3-gift' : '') + '">' + e(detail) + '</p>' : '') + '</div>' +
      (image ? '<img class="xl3-prize xl3-a" src="' + e(image) + '" alt="">' : '') +
      '<img class="xl3-brand xl3-a" src="/christmas-art/thai-color-logo.png" alt=""></article>';
  }
  // Long Thai names: shrink the name/detail line until it fits instead of wrapping.
  function fitText(root) {
    var lines = root.querySelectorAll ? root.querySelectorAll(".xl3-copy h1, .xl3-copy p") : [];
    for (var i = 0; i < lines.length; i++) {
      var el = lines[i], size = parseFloat(getComputedStyle(el).fontSize) || 40, min = size * 0.6;
      while (el.scrollWidth > el.clientWidth + 1 && size > min) { size -= 1; el.style.fontSize = size + "px"; }
    }
  }
  function markup(a) {
    var d = a.data || {};
    if (a.kind === "winner") {
      var p = d.person || {}, r = d.prize || {};
      var activity = d.activity === "stars" ? "สอยดาว" : "SD Charity";
      return lowerThird("ผู้ได้รับรางวัล · " + activity, fullName(p), r.name || "", r.image || "", drawNumber(d), true);
    }
    if (a.kind === "table") {
      var rows = Array.isArray(a.data) ? a.data : [], start = Math.max(0, Number(a.page) || 0) * 10;
      return '<article class="board">' + boardHeading("ผู้ได้รับรางวัล") + '<p>' +
        (a.activity === "stars" ? "รางวัลใหญ่สอยดาว" : a.activity === "charity" ? "SD Charity" : "รวมทั้งหมด") +
        '</p><table><thead><tr><th>รหัสประจำตัว</th><th>กิจกรรม</th><th>ผู้ได้รับรางวัล</th><th>รางวัล</th></tr></thead><tbody>' +
        rows.slice(start, start + 10).map(function (r) { return '<tr><td class="draw-cell">' + e(drawNumber(r)) + '</td><td>' +
          (r.activity === "stars" ? "สอยดาว" : "SD Charity") + '</td><td>' + e(fullName(r.person)) +
          '</td><td>' + e((r.prize || {}).name) + '</td></tr>'; }).join("") +
        '</tbody></table><p>หน้า ' + (Math.floor(start / 10) + 1) + ' / ' + Math.max(1, Math.ceil(rows.length / 10)) + '</p></article>';
    }
    if (a.kind === "item") return d.type === "schedule"
      ? '<article class="board">' + boardHeading(d.title) + '<div class="schedule">' + e(d.subtitle).replace(/\n/g, "<br>") + '</div></article>'
      : lowerThird("", d.title, d.subtitle);
    return "";
  }
  function show(a, settings) {
    var html = a ? markup(a) : "";
    var sig = JSON.stringify([a && a.kind, a && a.cue, a && a.data && a.data.id, html]);
    var ms = Number((settings || {}).animMs); if (!isFinite(ms) || ms < 0 || ms > 2000) ms = 450;
    out.style.setProperty("--xmas-anim", ms + "ms");
    if (sig === last) return;
    last = sig;
    var old = current, n = ++seq;
    if (old) { old.classList.remove("in"); old.classList.add("out"); current = null;
      setTimeout(function () { if (old.parentNode) old.parentNode.removeChild(old); }, ms + 80); }
    if (!a) return;
    var wrap = document.createElement("div");
    wrap.className = "xmas-layer " + (a.kind === "table" || (a.kind === "item" && a.data && a.data.type === "schedule") ? "full" : "lower");
    wrap.innerHTML = html; out.appendChild(wrap); current = wrap; if (typeof getComputedStyle === "function") fitText(wrap); void wrap.offsetWidth;
    requestAnimationFrame(function () { requestAnimationFrame(function () { if (n === seq && wrap.parentNode) wrap.classList.add("in"); }); });
  }
  function tick() {
    fetch("/api/state", {cache:"no-store"}).then(function (r) { return r.json(); })
      .then(function (s) {
        var c = s.christmas || {};
        show(window.christmasOnAir(c), c.settings || {});
      }).catch(function () {}).then(function () { setTimeout(tick, 350); });
  }
  tick();
})();
