(function(){"use strict";
function csv(s){var rows=[],row=[],cell="",q=false;for(var i=0;i<s.length;i++){var c=s[i];if(c==='"'){if(q&&s[i+1]==='"'){cell+='"';i++}else q=!q}else if(c===','&&!q){row.push(cell);cell=""}else if((c==='\n'||c==='\r')&&!q){if(c==='\r'&&s[i+1]==='\n')i++;row.push(cell);if(row.some(function(v){return v.trim()}))rows.push(row);row=[];cell=""}else cell+=c}row.push(cell);if(row.some(function(v){return v.trim()}))rows.push(row);if(rows[0]&&rows[0][0])rows[0][0]=rows[0][0].replace(/^\uFEFF/,"");return rows}
function col(ref){var n=0,m=/^[A-Z]+/.exec(ref);if(!m)return 0;for(var i=0;i<m[0].length;i++)n=n*26+m[0].charCodeAt(i)-64;return n-1}
async function xlsx(file){var ab=await file.arrayBuffer(),b=new Uint8Array(ab),v=new DataView(ab),dec=new TextDecoder(),files={};for(var i=0;i<b.length-46;i++){if(v.getUint32(i,true)!==0x02014b50)continue;var method=v.getUint16(i+10,true),size=v.getUint32(i+20,true),nl=v.getUint16(i+28,true),ex=v.getUint16(i+30,true),comment=v.getUint16(i+32,true),offset=v.getUint32(i+42,true),name=dec.decode(b.slice(i+46,i+46+nl)),start=offset+30+v.getUint16(offset+26,true)+v.getUint16(offset+28,true),raw=b.slice(start,start+size);if(name==='xl/sharedStrings.xml'||/^xl\/worksheets\/sheet\d+\.xml$/.test(name)){if(method===8){var stream=new Blob([raw]).stream().pipeThrough(new DecompressionStream('deflate-raw'));files[name]=await new Response(stream).text()}else if(method===0)files[name]=dec.decode(raw);else throw Error('รูปแบบ Excel ไม่รองรับ')}i+=45+nl+ex+comment}var sheet=files['xl/worksheets/sheet1.xml']||files[Object.keys(files).filter(function(k){return /worksheets/.test(k)}).sort()[0]];if(!sheet)throw Error('ไม่พบ Sheet1');var parser=new DOMParser(),shared=[],ss=files['xl/sharedStrings.xml'];if(ss){var sn=parser.parseFromString(ss,'application/xml').getElementsByTagName('si');for(var j=0;j<sn.length;j++)shared.push(sn[j].textContent)}var nodes=parser.parseFromString(sheet,'application/xml').getElementsByTagName('row'),rows=[];for(var r=0;r<nodes.length;r++){var cells=nodes[r].getElementsByTagName('c'),line=[];for(var c=0;c<cells.length;c++){var cell=cells[c],index=col(cell.getAttribute('r')||''),type=cell.getAttribute('t'),val=cell.getElementsByTagName('v')[0],inline=cell.getElementsByTagName('is')[0],value=val?val.textContent:inline?inline.textContent:'';if(type==='s')value=shared[Number(value)]||'';line[index]=value}if(line.some(function(z){return z!=null&&z!==''}))rows.push(line)}return rows}
window.parseXmasFile=function(file){return /\.xlsx$/i.test(file.name)?xlsx(file):file.text().then(csv)};

// Turn spreadsheet rows into a roster. Built for exports shaped like
// CharitySD2026 (StudentID, TitleName, FirstNameThai, LastNameThai, ...more
// columns), but tolerant: the header row may sit anywhere in the first 20 rows,
// columns may be in any order and named in English or Thai, extra columns are
// ignored, and one student appearing on many rows (one row per ticket/order)
// collapses to one person. With no recognisable header the columns are taken
// as: ID, title, first name, last name.
var ALIASES = {
  number: ["studentid","studentno","studentnumber","studentcode","stdid","id","code","number","no",
    "รหัสประจำตัว","รหัสนักเรียน","รหัสประจำตัวนักเรียน","เลขประจำตัว","เลขประจำตัวนักเรียน","รหัส","หมายเลข","เลขที่"],
  title: ["titlename","titlenamethai","titlethai","title","prefix","prefixname","prefixthai","nametitle",
    "คำนำหน้า","คำนำหน้าชื่อ"],
  first: ["firstnamethai","firstnameth","firstname","first","name","namethai","givenname",
    "ชื่อ","ชื่อจริง","ชื่อไทย"],
  last: ["lastnamethai","lastnameth","lastname","last","surname","surnamethai","familyname",
    "นามสกุล","สกุล","นามสกุลไทย"],
  full: ["fullname","fullnamethai","namesurname","studentname","ชื่อนามสกุล","ชื่อสกุล","ชื่อนักเรียน"]
};
function norm(v){return String(v==null?"":v).replace(/^﻿/,"").toLowerCase().replace(/[\s_\-.()\/:]+/g,"")}
function findHeader(rows){
  for(var r=0;r<Math.min(rows.length,20);r++){
    var row=rows[r]||[],map={},score=0;
    Object.keys(ALIASES).forEach(function(field){
      var best=-1,rank=99;
      for(var c=0;c<row.length;c++){var i=ALIASES[field].indexOf(norm(row[c]));if(i>=0&&i<rank&&!Object.keys(map).some(function(f){return map[f]===c})){best=c;rank=i}}
      if(best>=0){map[field]=best;score++}
    });
    if(map.number!=null&&(map.first!=null||map.full!=null)&&score>=2)return{row:r,map:map};
  }
  return null;
}
// Excel stores numeric IDs as numbers: "18468", sometimes "18468.0" or "1.8468E4".
function cleanId(v){var s=String(v==null?"":v).trim();if(/^\d+(\.0+)?$/.test(s))return s.replace(/\.0+$/,"");if(/^\d+(\.\d+)?e\+?\d+$/i.test(s)){var n=Number(s);if(isFinite(n)&&n===Math.floor(n))return String(n)}return s}
function cell(v){return String(v==null?"":v).replace(/\s+/g," ").trim()}
window.xmasRosterFromRows=function(rows){
  rows=rows||[];
  var head=findHeader(rows),map=head?head.map:{number:0,title:1,first:2,last:3},start=head?head.row+1:0;
  var roster=[],byId={},errors=[],dataRows=0,skipped=0;
  for(var r=start;r<rows.length;r++){
    var row=rows[r]||[];
    if(!row.some(function(v){return cell(v)}))continue;
    dataRows++;
    var p={number:cleanId(row[map.number]),title:map.title==null?"":cell(row[map.title]),
      first:map.first==null?"":cell(row[map.first]),last:map.last==null?"":cell(row[map.last])};
    if(map.first==null&&map.full!=null){var full=cell(row[map.full]),sp=full.indexOf(" ");p.first=sp<0?full:full.slice(0,sp);p.last=sp<0?"":full.slice(sp+1)}
    if(!p.number){skipped++;continue}
    if(!p.first&&!p.last){errors.push("แถว "+(r+1)+": รหัส "+p.number+" ไม่มีชื่อ");continue}
    var prev=byId[p.number];
    if(prev){
      if(prev.first!==p.first||prev.last!==p.last||(p.title&&prev.title&&prev.title!==p.title))
        errors.push("แถว "+(r+1)+": รหัส "+p.number+" ชื่อไม่ตรงกับแถวก่อนหน้า ("+prev.title+prev.first+" "+prev.last+" / "+p.title+p.first+" "+p.last+")");
      else if(!prev.title&&p.title)prev.title=p.title;
      continue;
    }
    if(!p.last)p.last="-";
    byId[p.number]=p;roster.push(p);
  }
  return{roster:roster,rows:dataRows,skipped:skipped,errors:errors,header:!!head};
};
})();
