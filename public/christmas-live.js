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
  // String of twinkling fairy lights. Deterministic markup (no randomness): the
  // html is part of show()'s signature, so it must not change between polls.
  function lights(n) {
    return '<div class="xmas-lights" aria-hidden="true">' + new Array(n + 1).join("<i></i>") + '</div>';
  }
  function holly(cls) { return '<div class="xmas-holly ' + cls + '" aria-hidden="true"><b></b></div>'; }
  function boardHeading(title) {
    return '<div class="holiday-heading xb-a">' + lights(30) +
      '<img class="xmas-brand" src="/christmas-art/thai-color-logo.png" alt=""><h1>' + e(title) + '</h1>' +
      '<div class="holiday-ornaments" aria-hidden="true"><i></i><i></i><i></i></div></div>';
  }
  // Full-screen Christmas board (schedule + winners table). Rows carry --i so the
  // CSS can stagger them in after the board drops down like a hanging sign.
  function board(cls, title, body) {
    return '<article class="board xb ' + cls + '"><div class="xb-snow" aria-hidden="true"></div>' +
      holly("xb-holly-l") + holly("xb-holly-r") + boardHeading(title) + body + '</article>';
  }
  function scheduleBody(text) {
    var lines = String(text || "").split(/\r?\n/).filter(function (s) { return s.trim(); });
    return '<ol class="xb-schedule-list">' + lines.map(function (line, i) {
      var m = /^\s*(\d{1,2}[:.]\d{2}(?:\s*[-–]\s*\d{1,2}[:.]\d{2})?)\s*(?:น\.)?\s*(.*)$/.exec(line);
      return '<li class="xb-row" style="--i:' + i + '">' + (m ? '<span class="xb-time">' + e(m[1]) + '</span><span class="xb-what">' + e(m[2]) + '</span>'
        : '<span class="xb-star" aria-hidden="true"></span><span class="xb-what">' + e(line.trim()) + '</span>') + '</li>';
    }).join("") + '</ol>';
  }
  // One centred Christmas lower third for winners and host/show items.
  // Children carry .xl3-a so the CSS can stagger them in after the card wipes open.
  function lowerThird(label, title, detail, image, number, prize) {
    return '<article class="xl3' + (number == null ? '' : ' xl3-winner') + '">' +
      '<div class="xl3-snow" aria-hidden="true"></div><div class="xl3-shine" aria-hidden="true"></div>' +
      '<div class="xl3-wreath" aria-hidden="true"></div>' + lights(18) + holly("xl3-holly") +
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
      return board("xb-table", "ผู้ได้รับรางวัล", '<p class="xb-sub xb-a">' +
        (a.activity === "stars" ? "รางวัลใหญ่สอยดาว" : a.activity === "charity" ? "SD Charity" : "รวมทั้งหมด") +
        '</p><table><thead class="xb-a"><tr><th>รหัสประจำตัว</th><th>กิจกรรม</th><th>ผู้ได้รับรางวัล</th><th>รางวัล</th></tr></thead><tbody>' +
        rows.slice(start, start + 10).map(function (r, i) { return '<tr class="xb-row" style="--i:' + i + '"><td class="draw-cell">' + e(drawNumber(r)) + '</td><td>' +
          (r.activity === "stars" ? "สอยดาว" : "SD Charity") + '</td><td>' + e(fullName(r.person)) +
          '</td><td class="xb-gift">' + e((r.prize || {}).name) + '</td></tr>'; }).join("") +
        '</tbody></table><p class="xb-page xb-a">หน้า ' + (Math.floor(start / 10) + 1) + ' / ' + Math.max(1, Math.ceil(rows.length / 10)) + '</p>');
    }
    if (a.kind === "item") return d.type === "schedule"
      ? board("xb-sched", d.title, scheduleBody(d.subtitle))
      : lowerThird("", d.title, d.subtitle);
    return "";
  }
  function show(a, settings) {
    var html = a ? markup(a) : "";
    // No `cue` here on purpose: xmasAir mints a new cue on every press, so pressing
    // "ขึ้นจอ" again on what is already on air must not replay the in-animation.
    // A different graphic / content / table page still animates; hide → air does too.
    var sig = JSON.stringify([a && a.kind, a && a.data && a.data.id, html]);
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
