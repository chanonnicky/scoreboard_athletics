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
  function boardHeading(title) {
    return '<div class="holiday-heading"><img class="xmas-brand" src="/christmas-art/thai-color-logo.png" alt=""><h1>' + e(title) + '</h1>' +
      '<div class="holiday-ornaments" aria-hidden="true"><i></i><i></i><i></i></div></div>';
  }
  function lowerThird(label, title, detail, image, number) {
    return '<article class="christmas-lower"><img class="xmas-brand" src="/christmas-art/thai-color-logo.png" alt=""><div class="pine-mark" aria-hidden="true"></div>' +
      (number == null ? '' : '<div class="draw-ticket"><span>หมายเลข</span><strong>' + e(number) + '</strong></div>') +
      '<div class="lower-copy"><div class="lower-label">' + e(label) + '</div>' +
      '<h1>' + e(title) + '</h1>' + (detail ? '<p>' + e(detail) + '</p>' : '') + '</div>' +
      (image ? '<img class="lower-prize" src="' + e(image) + '" alt="">' : '') + '</article>';
  }
  function markup(a) {
    var d = a.data || {};
    if (a.kind === "winner") {
      var p = d.person || {}, r = d.prize || {};
      var activity = d.activity === "stars" ? "สอยดาว" : "SD Charity";
      var group = [p.grade, p.room].filter(Boolean).join("/");
      var detail = [group && "ชั้น " + group, r.name].filter(Boolean).join("  ·  ");
      return lowerThird("ผู้ได้รับรางวัล · " + activity, [p.first,p.last].filter(Boolean).join(" "), detail, r.image || (d.prize || {}).image, drawNumber(d));
    }
    if (a.kind === "table") {
      var rows = Array.isArray(a.data) ? a.data : [], start = Math.max(0, Number(a.page) || 0) * 10;
      return '<article class="board">' + boardHeading("ผู้ได้รับรางวัล") + '<p>' +
        (a.activity === "stars" ? "รางวัลใหญ่สอยดาว" : a.activity === "charity" ? "SD Charity" : "รวมทั้งหมด") +
        '</p><table><thead><tr><th>หมายเลข</th><th>กิจกรรม</th><th>ผู้ได้รับรางวัล</th><th>ชั้น/ห้อง</th><th>รางวัล</th></tr></thead><tbody>' +
        rows.slice(start, start + 10).map(function (r) { var p = r.person || {}; return '<tr><td class="draw-cell">' + e(drawNumber(r)) + '</td><td>' +
          (r.activity === "stars" ? "สอยดาว" : "SD Charity") + '</td><td>' + e((p.first || "") + " " + (p.last || "")) +
          '</td><td>' + e(p.grade) + '/' + e(p.room) + '</td><td>' + e((r.prize || {}).name) + '</td></tr>'; }).join("") +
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
    wrap.className = "xmas-layer " + (a.kind === "table" || (a.kind === "item" && a.data && a.data.type === "schedule") ? "full" : "lower") + (a.kind === "winner" ? " winner-center" : "");
    wrap.innerHTML = html; out.appendChild(wrap); current = wrap; void wrap.offsetWidth;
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
