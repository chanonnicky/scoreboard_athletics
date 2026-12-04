(function(){"use strict";var app=document.getElementById("app"),notice=document.getElementById("notice"),token=document.getElementById("token"),state={},activity=sessionStorage.getItem("xmasActivity")==="charity"?"charity":"stars",selected="",tableActivity=activity,tablePage=1;function setMenu(open) {
  document.body.classList.toggle("sb-open",open);
  document.getElementById("sbToggle").setAttribute("aria-expanded",String(open));
}
document.getElementById("sbToggle").onclick=function(){setMenu(!document.body.classList.contains("sb-open"));};
document.getElementById("sbBackdrop").onclick=function(){setMenu(false);};
document.addEventListener("keydown",function(ev){if(ev.key==="Escape")setMenu(false);});
token.value=localStorage.getItem("cg_token")||"";token.oninput=function(){localStorage.setItem("cg_token",token.value)};function e(v){return String(v==null?"":v).replace(/[&<>"']/g,function(c){return{"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","'":"&#39;"}[c]})}function msg(t){notice.textContent=t;notice.style.display="block";setTimeout(function(){notice.style.display="none"},3500)}function post(o){var h={"Content-Type":"application/json"};if(token.value)h["X-Token"]=token.value;return fetch("/api/command",{method:"POST",headers:h,body:JSON.stringify(o)}).then(function(r){return r.json().then(function(b){if(!r.ok)throw Error(({"prize quantity exhausted":"รางวัลนี้แจกครบแล้ว กรุณาเลือกรางวัลอื่น","participant changed":"รายชื่อนี้เปลี่ยนจากอีกเครื่อง กรุณาค้นหมายเลขอีกครั้ง","incomplete participant":"กรุณากรอกชื่อ นามสกุล ชั้น และห้องให้ครบ","result changed":"ผลนี้ถูกลบหรือเปลี่ยนกิจกรรมแล้ว"})[b.error]||b.error||"บันทึกไม่สำเร็จ");return b})}).then(function(b){return refresh().then(function(){return b;})}).catch(function(err){msg(err.message);throw err})}function x(){return state.christmas||{activities:{},results:[],items:[]}}function act(){return(x().activities||{})[activity]||{roster:[],prizes:[]}}function rows(){return x().results||[]}function tabs(){return'<div class="card"><label>กิจกรรม<select id="activity"><option value="stars"'+(activity==="stars"?" selected":"")+'>รางวัลใหญ่สอยดาว</option><option value="charity"'+(activity==="charity"?" selected":"")+'>SD Charity</option></select></label></div>'}function status(r){
  var on = x().onair;
  if (on && on.kind === "winner" && on.data.id === r.id) return '<span class="pill onair">กำลังออกจอ</span>';
  return r.airedAt ? '<span class="pill">เคยขึ้นจอแล้ว</span>' : '<span class="pill wait">ยังไม่เคยขึ้นจอ</span>';
}
function resultTable(arr,buttons){
  if (!arr.length) return '<p>' + (buttons ? 'รอผลจากโต๊ะจับฉลาก' : 'ยังไม่มีผลจับฉลากของกิจกรรมนี้') + '</p>' +
    (buttons ? '<a href="/christmas/results">ไปบันทึกผลจับฉลาก</a>' : '');
  return'<table><thead><tr><th>หมายเลข</th><th>ชื่อ</th><th>ชั้น/ห้อง</th><th>รางวัล</th><th>สถานะ</th><th></th></tr></thead><tbody>'+arr.map(function(r){var p=r.person||{};return'<tr><td>'+e(r.number)+'</td><td>'+e((p.first||"")+" "+(p.last||""))+'</td><td>'+e(p.grade)+'/'+e(p.room)+'</td><td>'+e((r.prize||{}).name)+'</td><td>'+status(r)+'</td><td>'+(buttons?'<button data-air="'+e(r.id)+'">ขึ้นจอ</button>':'<button data-edit="'+e(r.id)+'">แก้ไข</button> <button data-delete="'+e(r.id)+'">ยกเลิก</button>')+'</td></tr>'}).join("")+'</tbody></table>'}function results() {
  var current = act(), records = rows().filter(function (r) { return r.activity === activity; });
  var editing = records.find(function (r) { return r.id === selected; });
  var options = current.prizes.map(function (p) {
    var used = records.filter(function (r) { return r.prizeId === p.id && r.id !== selected; }).length;
    return '<option value="' + e(p.id) + '"' + (used >= p.quantity ? ' disabled' : '') +
      (editing && editing.prizeId === p.id ? ' selected' : '') + '>' + e(p.name) +
      ' · เหลือ ' + Math.max(0, p.quantity - used) + '</option>';
  }).join("");
  app.innerHTML = tabs() + '<form class="card" id="resultForm"><h2>' +
    (editing ? 'แก้ไขผลจับฉลาก' : 'บันทึกผลจับฉลาก') + '</h2><div class="grid">' +
    '<label>หมายเลขที่จับได้<input id="number" autocomplete="off" required></label>' +
    '<label>รางวัล<select id="prize" required>' + options + '</select></label></div>' +
    (options ? '' : '<p>ยังไม่มีรางวัลในกิจกรรมนี้ <a href="/christmas/setup">เพิ่มรางวัล</a></p>') +
    '<p id="lookup" aria-live="polite"></p><button type="button" id="changePerson" hidden></button>' +
    '<div id="personFields" hidden></div><p><button class="primary" id="save">บันทึกผล</button> ' +
    (editing ? '<button type="button" id="cancelEdit">ยกเลิกการแก้ไข</button>' : '') +
    '</p></form><div class="card"><h2>ผลที่บันทึกแล้ว</h2>' + resultTable(records.slice().reverse(),false) + '</div>';
  var form = document.getElementById("resultForm"), number = form.elements.number;
  var prize = form.elements.prize, save = form.elements.save;
  var change = form.elements.changePerson, fields = document.getElementById("personFields");
  var names = ["first","last","grade","room"], labels = ["ชื่อ","นามสกุล","ชั้น","ห้อง"];
  var original, requestId, busy = false;
  function lookup() {
    var value = number.value.trim();
    original = act().roster.find(function (p) { return String(p.number).trim() === value; });
    document.getElementById("lookup").textContent = !value ? "กรอกหมายเลขเพื่อค้นชื่อ" :
      original ? [original.first,original.last,original.grade + "/" + original.room].join(" ") :
      "ไม่พบหมายเลข " + value + " ในกิจกรรมนี้";
    change.hidden = !value;
    change.textContent = original ? "แก้ข้อมูลผู้ร่วมกิจกรรม" : "เพิ่มผู้ร่วมกิจกรรม";
    fields.innerHTML = "";
    fields.hidden = true;
    save.disabled = !original || !prize.value;
    save.textContent = editing ? "บันทึกผลที่แก้ไข" : "บันทึกผล";
  }
  change.onclick = function () {
    fields.innerHTML = '<div class="grid">' + names.map(function (key,i) {
      return '<label>' + labels[i] + '<input required name="' + key + '" value="' +
        e(original && original[key]) + '"></label>';
    }).join("") + '</div>';
    fields.hidden = false;
    change.hidden = true;
    save.disabled = !prize.value;
    save.textContent = original ? "บันทึกข้อมูลและผล" : "เพิ่มรายชื่อและบันทึกผล";
    form.elements.first.focus();
  };
  number.oninput = lookup;
  form.oninput = function () { requestId = null; };
  number.value = editing ? editing.number : "";
  lookup();
  number.focus();
  if (editing) form.elements.cancelEdit.onclick = function () { selected = ""; render(); };
  form.onsubmit = function (ev) {
    ev.preventDefault();
    if (busy || save.disabled) return;
    var option = prize.options[prize.selectedIndex];
    if (!option || option.disabled) return msg("กรุณาเลือกรางวัลที่ยังเหลือ");
    var command = {action:"xmasSaveResult", activity:activity, number:number.value.trim(),
      prizeId:prize.value, id:selected || undefined,
      requestId:requestId || (requestId = "req_" + Date.now() + "_" + Math.random())};
    if (!fields.hidden) {
      command.originalPerson = original || null;
      command.person = {};
      names.forEach(function (key) { command.person[key] = form.elements[key].value.trim(); });
    }
    busy = true;
    save.disabled = true;
    var prizeName = current.prizes.find(function (p) { return p.id === prize.value; }).name;
    post(command).then(function () {
      selected = "";
      render();
      msg("บันทึกหมายเลข " + command.number + " · " + prizeName + " แล้ว");
    }).catch(function () { busy = false; save.disabled = false; });
  };
}
function monitor(){var a=act(),r=rows().filter(function(z){return z.activity===activity}),slots=[];a.prizes.forEach(function(p){for(var i=0;i<Number(p.quantity||0);i++){var z=r.filter(function(t){return t.prizeId===p.id})[i];slots.push('<tr><td>'+e(p.name)+' '+(i+1)+'/'+e(p.quantity)+'</td><td>'+(z?e((z.person.first||"")+" "+(z.person.last||""))+" · "+e(z.person.grade)+"/"+e(z.person.room):"—")+'</td><td>'+(z?(z.person.first&&z.person.last&&z.person.grade&&z.person.room?'<span class="pill">พร้อมขึ้น Live</span>':'<span class="pill wait">ต้องตรวจข้อมูล</span>'):'<span class="pill wait">รอกรอกผล</span>')+'</td><td>'+(z?status(z):"—")+'</td></tr>')}});app.innerHTML=tabs()+'<div class="card"><h2>ติดตามผลการจับฉลาก · '+r.length+'/'+slots.length+' รายการ</h2><p>แจกรางวัลแล้ว '+r.length+' · คงเหลือ '+Math.max(0,slots.length-r.length)+' · อัปเดตอัตโนมัติ</p><table><thead><tr><th>รางวัล</th><th>ผู้ได้รับรางวัล</th><th>ข้อมูล</th><th>Live</th></tr></thead><tbody>'+slots.join("")+'</tbody></table></div>'}function control() {
  var records = rows().filter(function (r) { return r.activity === activity; });
  records.sort(function (a,b) { return b.savedAt - a.savedAt; });
  var items = x().items || [];
  app.innerHTML = tabs() + '<div class="card"><button id="hide">ลงจอ</button> ' +
    '<a href="/live/christmas" target="_blank">เปิดจอ Live ↗</a></div>' +
    '<div class="card"><h2>Lower Third และกำหนดการ</h2>' +
    (items.length ? items.map(function (item) {
      return '<p><button class="primary" data-item="' + e(item.id) + '">ขึ้นจอ · ' + e(item.title) + '</button></p>';
    }).join("") : '<p>ยังไม่มีข้อความ <a href="/christmas/setup">เพิ่มข้อความ</a></p>') + '</div>' +
    '<div class="card"><h2>ผู้ชนะรางวัล</h2>' + resultTable(records,true) + '</div>' +
    '<div class="card"><h2>ตารางรางวัล</h2><div class="grid"><label>แสดงกิจกรรม<select id="filter">' +
    '<option value="stars">สอยดาว</option><option value="charity">SD Charity</option>' +
    '<option value="all">รวมทั้งหมด</option></select></label><label>หน้าตาราง<select id="page"></select></label></div>' +
    '<button class="primary" id="table">ขึ้นจอตารางรางวัล</button></div>';
  var filter = document.getElementById("filter"), page = document.getElementById("page");
  function pages() {
    var count = rows().filter(function (r) { return tableActivity === "all" || r.activity === tableActivity; }).length;
    var max = Math.max(1, Math.ceil(count / 10));
    tablePage = Math.min(tablePage,max);
    page.innerHTML = "";
    for (var i=1; i<=max; i++) page.add(new Option(i + " / " + max, i));
    page.value = tablePage;
  }
  filter.value = tableActivity;
  filter.onchange = function () { tableActivity = filter.value; tablePage = 1; pages(); };
  page.onchange = function () { tablePage = Number(page.value); };
  pages();
  document.getElementById("table").onclick = function () {
    post({action:"xmasAir",kind:"table",activity:tableActivity,page:tablePage-1});
  };
  document.getElementById("hide").onclick = function () { post({action:"xmasHide"}); };
  app.querySelectorAll("[data-item],[data-air]").forEach(function (button) {
    button.onclick = function () {
      var item = button.getAttribute("data-item");
      post({action:"xmasAir",kind:item ? "item" : "winner",id:item || button.getAttribute("data-air")});
    };
  });
}
function parseCSV(text){var lines=text.replace(/^\uFEFF/,"").trim().split(/\r?\n/);return lines.map(function(l){return l.split(",").map(function(v){return v.trim().replace(/^"|"$/g,"")})})}function setup(){var a=act(),items=x().items||[];app.innerHTML=tabs()+'<div class="card"><h2>นำเข้ารายชื่อ</h2><p>เลือกไฟล์ CSV หรือ XLSX ที่เรียงคอลัมน์ตามนี้<br>หมายเลข · ชื่อ · นามสกุล · ชั้น · ห้อง</p><input type="file" id="rosterfile" accept=".csv,.xlsx,text/csv"><button id="import">นำเข้าไฟล์</button><p>รายชื่อปัจจุบัน '+a.roster.length+' คน</p></div><div class="card"><h2>รางวัล</h2><div class="grid"><label>ชื่อรางวัล<input id="pname"></label><label>จำนวนที่แจก<input id="pqty" type="number" min="1" value="1"></label><label>ภาพรางวัล (ถ้ามี)<input id="pimage" type="file" accept="image/*"></label></div><button id="addprize">เพิ่มรางวัล</button><ul>'+a.prizes.map(function(p){return'<li>'+e(p.name)+' × '+e(p.quantity)+'</li>'}).join("")+'</ul></div><div class="card"><h2>Lower third / กำหนดการ</h2><div id="itemEditor"></div></div><div class="card"><h2>แอนิเมชันภาพ Live</h2><label>ความเร็ว (มิลลิวินาที) <input id="animMs" type="number" min="0" max="2000" step="50" value="'+e((x().settings||{}).animMs==null?450:x().settings.animMs)+'"></label><button id="saveAnim">บันทึกความเร็ว</button></div>';document.getElementById("saveAnim").onclick=function(){post({action:"xmasSetSettings",animMs:Number(document.getElementById("animMs").value)})};document.getElementById("import").onclick=function(){var f=document.getElementById("rosterfile").files[0];if(!f)return msg("เลือกไฟล์รายชื่อ CSV หรือ XLSX ก่อน");window.parseXmasFile(f).then(function(list){if(list[0]&&list[0][0].includes("หมายเลข"))list.shift();var roster=list.map(function(v){return{number:String(v[0]||"").trim(),first:v[1]||"",last:v[2]||"",grade:v[3]||"",room:v[4]||""}}),seen={},errors=[];roster.forEach(function(p,i){if(!p.number||seen[p.number])errors.push("แถว "+(i+2)+": หมายเลขว่างหรือซ้ำ");seen[p.number]=true});if(errors.length)return msg(errors.slice(0,3).join("; "));var sample=roster.slice(0,5).map(function(p){return p.number+" "+p.first+" "+p.last}).join("\n");if(!confirm("ใช้รายชื่อชุดนี้ "+roster.length+" คน แทนรายชื่อเดิมของกิจกรรมที่เลือก?\nตัวอย่าง:\n"+sample))return;post({action:"xmasSetActivity",activity:activity,roster:roster,replaceRoster:true}).then(function(){msg("นำเข้าแล้ว")})}).catch(function(err){msg(err.message)})};document.getElementById("addprize").onclick=function(){var name=document.getElementById("pname").value.trim(),qty=Number(document.getElementById("pqty").value);if(!name||qty<1)return msg("กรอกชื่อและจำนวนรางวัล");var f=document.getElementById("pimage").files[0];var done=function(url){var list=a.prizes.slice();list.push({id:"p_"+Date.now(),name:name,quantity:qty,image:url||""});post({action:"xmasSetActivity",activity:activity,prizes:list,replacePrizes:true})};if(!f)return done("");var rd=new FileReader();rd.onload=function(){var h={"Content-Type":"application/json"};if(token.value)h["X-Token"]=token.value;fetch("/api/upload",{method:"POST",headers:h,body:JSON.stringify({dataUrl:rd.result})}).then(function(r){return r.json()}).then(function(o){if(!o.url)throw Error(o.error);done(o.url)}).catch(function(err){msg(err.message)})};rd.readAsDataURL(f)};bindItemEditor(items);bindPrizeEditor(a.prizes);}
function bindRosterManager(roster) {
  var host = document.createElement("section");
  host.id = "rosterManager";
  host.innerHTML = '<h3>จัดการรายชื่อ (' + roster.length + ' คน)</h3><form class="grid"><label>หมายเลข<input name="number" required></label><label>ชื่อ<input name="first" required></label><label>นามสกุล<input name="last" required></label><label>ชั้น<input name="grade" required></label><label>ห้อง<input name="room" required></label><div><button class="primary" type="submit">เพิ่มรายชื่อ</button> <button type="button" data-cancel-person hidden>ยกเลิก</button></div></form><div class="roster-list"></div>';
  document.getElementById("import").parentNode.appendChild(host);
  var form = host.querySelector("form"), editingNumber = null;
  var fields = form.elements;
  var list = host.querySelector(".roster-list");
  function draw() {
    list.innerHTML = roster.map(function (person) {
      return '<div class="item-actions"><div><strong>' + e(person.number) + ' · ' + e(person.first) + ' ' + e(person.last) + '</strong><small>' + e(person.grade) + '/' + e(person.room) + '</small></div><button type="button" data-edit-person="' + e(person.number) + '">แก้ไข</button><button type="button" data-delete-person="' + e(person.number) + '">ลบ</button></div>';
    }).join("");
  }
  function clearForm() { form.reset(); editingNumber = null; form.querySelector('[type="submit"]').textContent = "เพิ่มรายชื่อ"; form.querySelector("[data-cancel-person]").hidden = true; }
  form.querySelector("[data-cancel-person]").onclick = clearForm;
  form.onsubmit = function (event) {
    event.preventDefault();
    var person = {number:fields.number.value.trim(),first:fields.first.value.trim(),last:fields.last.value.trim(),grade:fields.grade.value.trim(),room:fields.room.value.trim()};
    if (!person.number || !person.first || !person.last || !person.grade || !person.room) return msg("กรอกข้อมูลผู้เข้าร่วมให้ครบ");
    post({action:"xmasChangePerson",activity:activity,operation:editingNumber ? "edit" : "add",originalNumber:editingNumber,person:person})
      .then(function () { clearForm(); msg("บันทึกรายชื่อแล้ว"); });
  };
  list.onclick = function (event) {
    var button = event.target.closest("[data-edit-person],[data-delete-person]");
    if (!button) return;
    var number = button.getAttribute("data-edit-person") || button.getAttribute("data-delete-person");
    var person = roster.find(function (item) { return String(item.number) === number; });
    if (!person) return;
    if (button.hasAttribute("data-delete-person")) {
      if (!confirm("ลบรายชื่อ " + person.first + " " + person.last + " (" + person.number + ") หรือไม่? ผลรางวัลที่บันทึกแล้วจะยังคงอยู่")) return;
      post({action:"xmasChangePerson",activity:activity,operation:"delete",originalNumber:number});
      return;
    }
    editingNumber = number;
    ["number","first","last","grade","room"].forEach(function (field) { fields[field].value = person[field] || ""; });
    form.querySelector('[type="submit"]').textContent = "บันทึกการแก้ไข";
    form.querySelector("[data-cancel-person]").hidden = false;
    form.scrollIntoView({behavior:"smooth",block:"center"});
  };
  draw();
}
function rosterPage() {
  var roster = act().roster || [], page = 0, pageSize = 50, editingNumber = null;
  app.innerHTML = tabs() + '<section class="card"><h2>จัดการรายชื่อ</h2><p>ทั้งหมด ' + roster.length + ' คน</p><label>ค้นหาหมายเลข ชื่อ ชั้น หรือห้อง<input id="rosterSearch" type="search" autocomplete="off"></label><form id="rosterForm" class="grid"><label>หมายเลข<input name="number" required></label><label>ชื่อ<input name="first" required></label><label>นามสกุล<input name="last" required></label><label>ชั้น<input name="grade" required></label><label>ห้อง<input name="room" required></label><div><button type="submit" class="primary" id="savePerson">เพิ่มรายชื่อ</button> <button type="button" id="cancelPerson" hidden>ยกเลิก</button></div></form><div id="rosterRows"></div><div class="roster-pager"><button type="button" id="rosterPrev">ก่อนหน้า</button><span id="rosterPageLabel"></span><button type="button" id="rosterNext">ถัดไป</button></div></section>';
  var form = document.getElementById("rosterForm"), fields = form.elements, search = document.getElementById("rosterSearch");
  var rowsHost = document.getElementById("rosterRows"), pageLabel = document.getElementById("rosterPageLabel");
  function draw() {
    var query = search.value.trim().toLowerCase();
    var matches = roster.filter(function(person){return !query || [person.number,person.first,person.last,person.grade,person.room].join(" ").toLowerCase().indexOf(query)>=0;});
    matches.sort(function(a,b){return String(a.number).localeCompare(String(b.number),"th",{numeric:true});});
    var pages = Math.max(1,Math.ceil(matches.length/pageSize)); page = Math.min(page,pages-1);
    var visible = matches.slice(page*pageSize,(page+1)*pageSize);
    rowsHost.innerHTML = visible.length ? '<table><thead><tr><th>หมายเลข</th><th>ชื่อ-นามสกุล</th><th>ชั้น/ห้อง</th><th></th></tr></thead><tbody>' + visible.map(function(person){return '<tr><td>'+e(person.number)+'</td><td>'+e(person.first)+' '+e(person.last)+'</td><td>'+e(person.grade)+'/'+e(person.room)+'</td><td><button type="button" data-edit-person="'+e(person.number)+'">แก้ไข</button> <button type="button" data-delete-person="'+e(person.number)+'">ลบ</button></td></tr>';}).join("") + '</tbody></table>' : '<p>ไม่พบรายชื่อ</p>';
    pageLabel.textContent=(page+1)+" / "+pages+" · พบ "+matches.length+" คน";
    document.getElementById("rosterPrev").disabled=page<=0; document.getElementById("rosterNext").disabled=page>=pages-1;
  }
  function clearForm(){form.reset();editingNumber=null;document.getElementById("savePerson").textContent="เพิ่มรายชื่อ";document.getElementById("cancelPerson").hidden=true;}
  search.oninput=function(){page=0;draw();};
  document.getElementById("rosterPrev").onclick=function(){page--;draw();};
  document.getElementById("rosterNext").onclick=function(){page++;draw();};
  document.getElementById("cancelPerson").onclick=clearForm;
  form.onsubmit=function(event){event.preventDefault();var person={number:fields.number.value.trim(),first:fields.first.value.trim(),last:fields.last.value.trim(),grade:fields.grade.value.trim(),room:fields.room.value.trim()};if(!person.number||!person.first||!person.last||!person.grade||!person.room)return msg("กรอกข้อมูลให้ครบทุกช่อง");post({action:"xmasChangePerson",activity:activity,operation:editingNumber?"edit":"add",originalNumber:editingNumber,person:person}).then(function(){clearForm();msg("บันทึกรายชื่อแล้ว");});};
  rowsHost.onclick=function(event){var button=event.target.closest("[data-edit-person],[data-delete-person]");if(!button)return;var number=button.getAttribute("data-edit-person")||button.getAttribute("data-delete-person");var person=roster.find(function(item){return String(item.number)===number;});if(!person)return;if(button.hasAttribute("data-delete-person")){if(confirm("ลบรายชื่อ "+person.first+" "+person.last+" ("+person.number+")? ผลรางวัลที่บันทึกแล้วจะยังอยู่"))post({action:"xmasChangePerson",activity:activity,operation:"delete",originalNumber:number});return;}editingNumber=number;["number","first","last","grade","room"].forEach(function(field){fields[field].value=person[field]||"";});document.getElementById("savePerson").textContent="บันทึกการแก้ไข";document.getElementById("cancelPerson").hidden=false;form.scrollIntoView({behavior:"smooth",block:"center"});};
  draw();
}
var resultsWithoutRosterPage = results;
results = function(){if(location.pathname==="/christmas/roster")return rosterPage();return resultsWithoutRosterPage();};
var setupWithoutRosterManager = setup;
setup = function () {
  setupWithoutRosterManager();
};
function bindPrizeEditor(prizes) {
  var list = document.querySelector("#addprize + ul");
  if (!list) return;
  list.innerHTML = prizes.map(function (prize) {
    return '<li><strong>' + e(prize.name) + '</strong> × ' + e(prize.quantity) +
      ' <button type="button" data-edit-prize="' + e(prize.id) + '">แก้ไข</button>' +
      ' <button type="button" data-delete-prize="' + e(prize.id) + '">ลบ</button></li>';
  }).join("");
  var form = document.createElement("div");
  form.id = "prizeEditForm";
  form.hidden = true;
  form.innerHTML = '<div class="grid"><label>ชื่อรางวัล<input name="name"></label><label>จำนวนที่แจก<input name="quantity" type="number" min="1"></label><label>ภาพรางวัล<input name="image" type="file" accept="image/*"></label></div><button type="button" class="primary" data-save-prize>บันทึกการแก้ไข</button> <button type="button" data-cancel-prize>ยกเลิก</button>';
  list.parentNode.insertBefore(form, list.nextSibling);
  var editingPrize = null;
  function savePrize() {
    var name = form.querySelector('[name="name"]').value.trim();
    var quantity = Number(form.querySelector('[name="quantity"]').value);
    if (!name || !Number.isInteger(quantity) || quantity < 1) return msg("กรอกชื่อและจำนวนรางวัลให้ถูกต้อง");
    var activityResults = rows().filter(function (result) { return result.activity === activity && result.prizeId === editingPrize.id; });
    if (quantity < activityResults.length) return msg("จำนวนรางวัลน้อยกว่าจำนวนที่แจกไปแล้ว");
    var file = form.querySelector('[name="image"]').files[0];
    var commit = function (image) {
      var updated = prizes.map(function (item) { return item.id === editingPrize.id ? {id:item.id,name:name,quantity:quantity,image:image} : item; });
      post({action:"xmasSetActivity",activity:activity,prizes:updated,replacePrizes:true});
    };
    if (!file) return commit(editingPrize.image || "");
    var reader = new FileReader();
    reader.onload = function () {
      var headers = {"Content-Type":"application/json"};
      if (token.value) headers["X-Token"] = token.value;
      fetch("/api/upload",{method:"POST",headers:headers,body:JSON.stringify({dataUrl:reader.result})})
        .then(function (response) { return response.json(); })
        .then(function (result) { if (!result.url) throw Error(result.error || "อัปโหลดภาพไม่สำเร็จ"); commit(result.url); })
        .catch(function (error) { msg(error.message); });
    };
    reader.readAsDataURL(file);
  }
  form.querySelector("[data-save-prize]").onclick = savePrize;
  form.querySelector("[data-cancel-prize]").onclick = function () { form.hidden = true; editingPrize = null; };
  list.onclick = function (event) {
    var button = event.target.closest("[data-edit-prize],[data-delete-prize]");
    if (!button) return;
    var id = button.getAttribute("data-edit-prize") || button.getAttribute("data-delete-prize");
    var prize = prizes.find(function (item) { return item.id === id; });
    if (!prize) return;
    var activityResults = rows().filter(function (result) { return result.activity === activity && result.prizeId === id; });
    if (button.hasAttribute("data-delete-prize")) {
      if (activityResults.length) return msg("ลบรางวัลนี้ไม่ได้ เพราะมีผู้ได้รับรางวัลแล้ว");
      if (!confirm("ลบรางวัล “" + prize.name + "” หรือไม่?")) return;
      post({action:"xmasSetActivity",activity:activity,prizes:prizes.filter(function (item) { return item.id !== id; }),replacePrizes:true});
      return;
    }
    editingPrize = prize;
    form.querySelector('[name="name"]').value = prize.name;
    form.querySelector('[name="quantity"]').value = prize.quantity;
    form.querySelector('[name="image"]').value = "";
    form.hidden = false;
    form.scrollIntoView({behavior:"smooth",block:"center"});
  };
}
function bindItemEditor(items) {
  var editor = document.getElementById("itemEditor");
  var types = {host:"Lower third", show:"Lower third", schedule:"กำหนดการ"};
  var editing = null;
  function onAir(id) {
    var on = window.christmasOnAir(x());
    return on && on.kind === "item" && on.data.id === id;
  }
  editor.innerHTML = '<form><div class="grid"><label>ประเภท<select name="kind"><option value="host">Lower third</option><option value="schedule">กำหนดการ</option></select></label>' +
    '<label>ชื่อ / หัวข้อ<input name="title" required></label></div>' +
    '<label>คำบรรยาย / กำหนดการ<textarea name="subtitle" rows="3"></textarea></label>' +
    '<p><button class="primary" type="submit">เพิ่มรายการ</button> <button type="button" id="cancelItem" hidden>ยกเลิกการแก้ไข</button></p></form>' +
    (items.length ? '<div class="item-bulk-actions"><label><input type="checkbox" id="selectAllItems"> เลือกทั้งหมด</label><button type="button" id="deleteSelected">ลบรายการที่เลือก</button></div>' : '') +
    items.map(function(item){
      return '<div class="item-actions"><label class="item-select"><input type="checkbox" data-select-item="'+e(item.id)+'"><span>เลือก</span></label><div><strong>'+e(item.title)+'</strong><small>'+e(item.type === "schedule" ? types.schedule : types.host)+
        (onAir(item.id) ? ' · กำลังออกจอ' : '')+'</small></div><button data-edit-item="'+e(item.id)+'">แก้ไข</button>' +
        '<button data-delete-item="'+e(item.id)+'">ลบ</button></div>';
    }).join("");
  var form = editor.querySelector("form"), fields = form.elements;
  var submit = form.querySelector("[type=submit]"), cancel = document.getElementById("cancelItem");
  var deleteSelected = document.getElementById("deleteSelected");
  var selectAll = document.getElementById("selectAllItems");
  if (selectAll) selectAll.onchange = function () {
    Array.prototype.forEach.call(editor.querySelectorAll("[data-select-item]"), function (input) { input.checked = selectAll.checked; });
  };
  if (deleteSelected) deleteSelected.onclick = function () {
    var ids = Array.prototype.map.call(editor.querySelectorAll("[data-select-item]:checked"), function (input) { return input.getAttribute("data-select-item"); });
    if (!ids.length) return msg("เลือกรายการที่ต้องการลบก่อน");
    if (!confirm("ลบรายการที่เลือก " + ids.length + " รายการหรือไม่?")) return;
    deleteSelected.disabled = true;
    Promise.all(ids.map(function (id) { return post({action:"xmasChangeItem",operation:"delete",id:id}); }))
      .then(function () { render(); msg("ลบรายการที่เลือกแล้ว"); })
      .catch(function () { deleteSelected.disabled = false; });
  };
  form.oninput = function () { editor.dataset.dirty = "1"; };
  cancel.onclick = function () { render(); };
  form.onsubmit = function (ev) {
    ev.preventDefault();
    if (!fields.title.value.trim()) return msg("กรุณากรอกชื่อรายการ");
    submit.disabled = true;
    post({action:"xmasChangeItem",operation:editing ? "edit" : "add",id:editing,
      type:fields.kind.value,title:fields.title.value.trim(),subtitle:fields.subtitle.value})
      .then(function(){render();msg("บันทึกรายการแล้ว");},function(){submit.disabled=false;});
  };
  editor.onclick = function (ev) {
    var button = ev.target.closest("button[data-edit-item],button[data-delete-item]");
    if (!button) return;
    var id = button.dataset.editItem || button.dataset.deleteItem;
    var item = (x().items || []).find(function(i){return i.id === id;});
    if (!item) return msg("รายการนี้ถูกลบแล้ว");
    if (button.dataset.deleteItem) {
      if (confirm("ลบ “"+item.title+"” หรือไม่?" + (onAir(id) ? " รายการนี้กำลังออกจอ เมื่อลบแล้วภาพจะลงจอทันที" : ""))) {
        button.disabled = true;
        post({action:"xmasChangeItem",operation:"delete",id:id}).then(function(){render();msg("ลบรายการแล้ว");},function(){button.disabled=false;});
      }
      return;
    }
    editing=id;
    editor.dataset.dirty="1";
    fields.kind.value=item.type;
    fields.title.value=item.title;
    fields.subtitle.value=item.subtitle || "";
    submit.textContent="บันทึกการแก้ไข";
    cancel.hidden=false;
    fields.title.focus();
  };
}
function updateProgramMonitor() {
  var path = location.pathname;
  var visible = state.settings && state.settings.app === "christmas" &&
    (path === "/christmas" || path === "/christmas/control");
  var panel = document.getElementById("programMonitor");
  var frame = document.getElementById("programFrame");
  panel.hidden = !visible;
  document.getElementById("workspace").classList.toggle("with-program", !!visible);
  if (!visible) {
    if (frame.hasAttribute("src")) frame.removeAttribute("src");
    return;
  }
  if (!frame.hasAttribute("src")) frame.src = "/live/christmas?v=winner-balanced-2";
  var graphic = window.christmasOnAir(x()), caption = "จอว่าง";
  if (graphic && graphic.kind === "winner") {
    var person = graphic.data.person || {};
    caption = "ผู้ชนะ · " + [person.first, person.last].filter(Boolean).join(" ") +
      " · " + (graphic.data.prize || {}).name;
  } else if (graphic && graphic.kind === "item") {
    caption = graphic.data.title;
  } else if (graphic && graphic.kind === "table") {
    var labels = {all:"ทุกกิจกรรม", stars:"สอยดาว", charity:"SD Charity"};
    caption = "ตารางรางวัล · " + labels[graphic.activity] + " · หน้า " + (graphic.page + 1);
  }
  var label = document.getElementById("programCaption");
  if (label.textContent !== caption) label.textContent = caption;
}
function render(){updateProgramMonitor();if(state.settings&&state.settings.app!=="christmas"){app.innerHTML="<div class='card'><h2>เลือกผลิตภัณฑ์งานคริสต์มาสก่อน</h2><p>ข้อมูลจะกลับมาเมื่อสลับเข้าผลิตภัณฑ์นี้</p><button class='primary' id='activateChristmas'>สลับไปงานคริสต์มาส</button></div>";document.getElementById("activateChristmas").onclick=function(){post({action:"setApp",app:"christmas"})};document.getElementById("onairStatus").textContent="— ยังไม่ใช้งานคริสต์มาส —";return}var path=location.pathname;if(path==="/christmas"){history.replaceState(null,"","/christmas/control"+location.search+location.hash);path="/christmas/control";}var oa=window.christmasOnAir(x())||{};document.getElementById("onairStatus").textContent=oa.kind==="winner"?"● กำลังออก: "+((oa.data||{}).person||{}).first:oa.kind==="item"?"● กำลังออก: "+((oa.data||{}).title||""):oa.kind==="table"?"● ตารางรวมกำลังออก":"— จอว่าง —";Array.prototype.forEach.call(document.querySelectorAll("nav a"),function(a){a.classList.toggle("active",a.pathname===path)});if(path.endsWith("/setup"))setup();else if(path.endsWith("/monitor"))monitor();else if(path.endsWith("/control"))control();else results();document.getElementById("activity").onchange=function(){activity=this.value;sessionStorage.setItem("xmasActivity",activity);selected="";tableActivity=activity;tablePage=1;render()};Array.prototype.forEach.call(document.querySelectorAll("[data-delete]"),function(b){b.onclick=function(){if(confirm("ยกเลิกผลรายการนี้?"))post({action:"xmasDeleteResult",id:b.getAttribute("data-delete")})}});Array.prototype.forEach.call(document.querySelectorAll("[data-edit]"),function(b){b.onclick=function(){var r=rows().find(function(z){return z.id===b.getAttribute("data-edit")});selected=r.id;render();window.scrollTo(0,0)}})}var lastState="";function refresh(){return fetch("/api/state",{cache:"no-store"}).then(function(r){return r.json()}).then(function(s){var signature=JSON.stringify([(s.settings||{}).app,s.christmas||{}]);state=s;
    if(signature!==lastState){
      var num=document.getElementById("number");
      var setupField=location.pathname.endsWith("/setup") && app.contains(document.activeElement) &&
        ["INPUT","TEXTAREA","SELECT"].includes(document.activeElement.tagName);
      if(s.settings.app==="christmas" && ((num && (num.value || selected)) || setupField || document.querySelector("#itemEditor[data-dirty]"))) return;
      lastState=signature;
      render();
    }}).catch(function(){msg("เชื่อมต่อเซิร์ฟเวอร์ไม่ได้")})}refresh();setInterval(refresh,1500)})();
