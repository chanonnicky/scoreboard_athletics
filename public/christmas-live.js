(function () {
  "use strict";
  var out = document.getElementById("output"), last = "", current = null, seq = 0;
  var preview = new URLSearchParams(location.search).get("preview") === "1";
  function fit() { document.documentElement.style.setProperty("--fit", Math.min(innerWidth / 1920, innerHeight / 1080)); }
  addEventListener("resize", fit); fit();
  function e(v) { return String(v == null ? "" : v).replace(/[&<>"']/g, function (c) { return {"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]; }); }
  function markup(a) {
    var d = a.data || {};
    if (a.kind === "winner") {
      var p = d.person || {}, r = d.prize || {};
      return '<article class="winner"><div class="activity">' + (d.activity === "stars" ? "รางวัลใหญ่สอยดาว" : "SD Charity") +
        '</div><div class="winner-row"><div><div class="eyebrow">ผู้ได้รับรางวัล</div><h1>' + e((p.first || "") + " " + (p.last || "")) +
        '</h1><p>ชั้น ' + e(p.grade) + '/' + e(p.room) + '</p><h2>🎁 ' + e(r.name) + '</h2></div>' +
        (r.image ? '<img src="' + e(r.image) + '" alt="">' : "") + '</div></article>' +
        (preview ? "" : '<div class="xmas-sparkles" aria-hidden="true">✦ ✧ ✦ ✧ ✦</div>');
    }
    if (a.kind === "item") return d.type === "schedule"
      ? '<article class="board"><h1>🎄 ' + e(d.title) + '</h1><div class="schedule">' + e(d.subtitle).replace(/\n/g, "<br>") + '</div></article>'
      : '<article class="winner"><div class="activity">Christmas Live</div><h1>' + e(d.title) + '</h1><h2>' + e(d.subtitle) + '</h2></article>';
    if (a.kind === "table") {
      var rows = a.data || [], start = Math.max(0, a.page || 0) * 10;
      return '<article class="board"><h1>🎄 ผู้ได้รับรางวัล</h1><p>' +
        (a.activity === "stars" ? "รางวัลใหญ่สอยดาว" : a.activity === "charity" ? "SD Charity" : "รวมทั้งหมด") +
        '</p><table><thead><tr><th>กิจกรรม</th><th>ผู้ได้รับรางวัล</th><th>ชั้น/ห้อง</th><th>รางวัล</th></tr></thead><tbody>' +
        rows.slice(start, start + 10).map(function (r) { var p = r.person || {}; return '<tr><td>' +
          (r.activity === "stars" ? "สอยดาว" : "SD Charity") + '</td><td>' + e((p.first || "") + " " + (p.last || "")) +
          '</td><td>' + e(p.grade) + '/' + e(p.room) + '</td><td>' + e((r.prize || {}).name) + '</td></tr>'; }).join("") +
        '</tbody></table><p>หน้า ' + (Math.floor(start / 10) + 1) + ' / ' + Math.max(1, Math.ceil(rows.length / 10)) + '</p></article>';
    }
    return "";
  }
  function show(a, settings) {
    var sig = JSON.stringify(a || null); if (sig === last) return; last = sig;
    var ms = Number((settings || {}).animMs); if (!isFinite(ms) || ms < 0 || ms > 2000) ms = 450;
    out.style.setProperty("--xmas-anim", ms + "ms");
    var old = current, n = ++seq;
    if (old) { old.classList.remove("in"); old.classList.add("out"); current = null;
      setTimeout(function () { if (old.parentNode) old.parentNode.removeChild(old); }, ms + 80); }
    if (!a) return;
    var wrap = document.createElement("div");
    wrap.className = "xmas-layer " + (a.kind === "table" || (a.kind === "item" && a.data && a.data.type === "schedule") ? "full" : "lower");
    wrap.innerHTML = markup(a); out.appendChild(wrap); current = wrap; void wrap.offsetWidth;
    requestAnimationFrame(function () { requestAnimationFrame(function () { if (n === seq && wrap.parentNode) wrap.classList.add("in"); }); });
  }
  window.renderChristmasPreview = function (a) { show(a, {}); };
  if (preview) return;
  function tick() { fetch("/api/state", { cache: "no-store" }).then(function (r) { return r.json(); })
    .then(function (s) { var c = s.christmas || {}; show(c.onair || null, c.settings || {}); }).catch(function () {}); }
  tick(); setInterval(tick, 500);
})();
