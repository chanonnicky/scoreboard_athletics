#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
CG Live — ระบบ Character Generator สำหรับถ่ายทอดสดงานกีฬาสี (กรีฑา)
ใช้ Python standard library ล้วน ไม่ต้อง pip install อะไรเลย

  python server.py [--port 8080] [--host 0.0.0.0] [--token SECRET]

  Control : http://<ip>:<port>/control     (หน้ากรอกข้อมูล / สั่งขึ้น-ลง CG)
  Overlay : http://<ip>:<port>/overlay     (ใส่ใน OBS Browser Source / vMix Web Browser)
  CG      : http://<ip>:<port>/cg          (คุมช่อง Lower Third / Bar — อิสระจากงานกีฬา)
  CG out  : http://<ip>:<port>/live/cg     (Browser Source ที่ 2 ของช่องนั้น)
  OBS dock: http://<ip>:<port>/obs         (Custom Browser Dock ใน OBS)
"""
import argparse
import base64
import csv
import io
import json
import os
import queue
import re
import socket
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

ROOT = os.path.dirname(os.path.abspath(__file__))
PUBLIC = os.path.join(ROOT, "public")
DATA = os.path.join(ROOT, "data")
STATE_PATH = os.path.join(DATA, "state.json")
DEFAULT_STATE_PATH = os.path.join(DATA, "state.default.json")
DEFAULT_SCHOOL_STATE_PATH = os.path.join(DATA, "state.default.school.json")
DEFAULT_GENERAL_STATE_PATH = os.path.join(DATA, "state.default.general.json")
DEFAULT_CHRISTMAS_STATE_PATH = os.path.join(DATA, "state.default.christmas.json")
DEFAULT_L3_STATE_PATH = os.path.join(DATA, "state.default.l3.json")
UPLOADS = os.path.join(DATA, "uploads")
MEDIAMTX_YML = os.path.join(ROOT, "mediamtx.yml")
MEDIAMTX_API = "http://127.0.0.1:9997/v3/paths/get/live"

# state ที่ active อยู่ที่ top-level key เหล่านี้เสมอ; setMode สลับทั้งชุด
# (โหมดที่ไม่ได้ใช้ถูกเก็บไว้ที่ STATE["parked"][<mode>])
PROFILE_KEYS = ("settings", "events", "results", "onair", "sports", "tally")
MODES = ("house", "school")

# แกน "ผลิตภัณฑ์" (settings.app) — สูงกว่าแกน mode (house/school ซึ่งเป็นแกนของงานกีฬาเท่านั้น)
#   "sports"  = CG งานกีฬา (กรีฑา + โมดูลกีฬา) — ทุกอย่างเดิม
#   "general" = CG งานทั่วไป — ตัวสร้าง Lower Third สด
# ผลิตภัณฑ์ที่ไม่ได้ใช้ถูก park ที่ STATE["parkedApp"][<app>] (คนละตัวกับ STATE["parked"] ของ mode)
APPS = ("sports", "general", "christmas")
# ทุก key ที่อาจเป็นของ profile ผลิตภัณฑ์ใดผลิตภัณฑ์หนึ่ง (setApp เคลียร์ทั้งหมดก่อนโหลดชุดใหม่)
# "parked" (house/school) เป็นส่วนหนึ่งของ profile งานกีฬา จึงเดินทางไปพร้อมกันตอน park งานกีฬา
ALL_PROFILE_KEYS = ("settings", "events", "results", "onair", "sports", "tally", "parked", "lowers", "christmas")

# ช่อง CG ที่สอง (state["l3"]) — Lower Third / Bar แบบ custom
# อยู่ "ขนาน" กับทุกอย่างข้างบน: ไม่อยู่ใน PROFILE_KEYS และไม่อยู่ใน ALL_PROFILE_KEYS จึง
# ไม่ถูก setApp / setMode / resetState แตะเลย (รอดการสลับเหมือน parkedApp) ทำให้งานกีฬากับ
# ช่อง L3 ออกจอพร้อมกันได้ คนละ operator คนละ URL
L3_SLOTS = ("full", "top", "lower", "ticker", "bug")
# กราฟิกหลักของช่อง L3 — ขึ้นได้ทีละช่องเดียว (top/ticker/bug เป็นช่องอิสระ ค้างจอพร้อมกันได้)
L3_MAIN_SLOTS = ("full", "lower")


def _app_profile_keys(app):
    if app == "christmas":
        return ("settings", "onair", "christmas")
    if app == "general":
        return ("settings", "onair", "lowers")
    return ("settings", "events", "results", "onair", "sports", "tally", "parked")


def _app_default_path(app):
    return DEFAULT_CHRISTMAS_STATE_PATH if app == "christmas" else DEFAULT_GENERAL_STATE_PATH if app == "general" else DEFAULT_STATE_PATH
MAX_UPLOAD = 2 * 1024 * 1024
UPLOAD_EXT = {
    "image/png": ".png",
    "image/jpeg": ".jpg",
    "image/jpg": ".jpg",
    "image/webp": ".webp",
    "image/gif": ".gif",
    "image/svg+xml": ".svg",
}
_DATA_URL_RE = re.compile(
    r"^data:(image/(?:png|jpe?g|webp|gif|svg\+xml));base64,(.+)$", re.I | re.S
)

TOKEN = ""

STATE = {}
_state_lock = threading.RLock()
_save_timer = None

_subscribers = []          # list[queue.Queue]
_subscribers_lock = threading.Lock()

CTYPES = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".woff2": "font/woff2",
    ".woff": "font/woff",
    ".ttf": "font/ttf",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".webp": "image/webp",
    ".gif": "image/gif",
    ".svg": "image/svg+xml",
    ".ico": "image/x-icon",
    ".txt": "text/plain; charset=utf-8",
    # สคริปต์ OBS (Tools -> Scripts) — ให้เบราว์เซอร์เปิด/เซฟได้ ไม่ใช่ octet-stream
    ".lua": "text/plain; charset=utf-8",
}


# --------------------------------------------------------------------------- #
#  state load / save
# --------------------------------------------------------------------------- #
def _default_path_for_mode(mode):
    return DEFAULT_SCHOOL_STATE_PATH if mode == "school" else DEFAULT_STATE_PATH


def load_state():
    global STATE
    path = STATE_PATH if os.path.exists(STATE_PATH) else DEFAULT_STATE_PATH
    with open(path, encoding="utf-8") as f:
        STATE = json.load(f)
    # โหมดตั้งต้น (state เดิมทั้งหมด = โหมดสีคณะ)
    changed = False
    if "mode" not in STATE.get("settings", {}):
        STATE.setdefault("settings", {})["mode"] = "house"
        changed = True
    # ผลิตภัณฑ์ตั้งต้น (state เดิมทั้งหมด = งานกีฬา)
    if "app" not in STATE.get("settings", {}):
        STATE.setdefault("settings", {})["app"] = "sports"
        changed = True
    # Earlier Christmas builds kept this data alongside every product. Park it
    # once under the new product profile without losing saved draws or prizes.
    if STATE.get("settings", {}).get("app") != "christmas" and "christmas" in STATE:
        parked = STATE.setdefault("parkedApp", {})
        profile = parked.setdefault("christmas", {})
        profile.setdefault("settings", {"theme": "default", "animMs": 450, "meetTitle": "งานคริสต์มาส"})
        profile.setdefault("onair", {})
        profile["christmas"] = STATE.pop("christmas")
        profile["christmas"]["onair"] = None
        changed = True
    for cx in [STATE.get("christmas")] + [((STATE.get("parkedApp") or {}).get("christmas") or {}).get("christmas")]:
        if _xmas_merge_activities(cx):
            print("  [migrate] รวมรายชื่อ/รางวัลคริสต์มาสทุกกิจกรรมเป็นชุดเดียว")
            changed = True
    # ล้าง id รายการที่ซ้ำกัน (เช่นข้อมูลเก่าที่ import มาก่อนแก้ _new_id)
    # ถ้ามีการแก้ ให้เขียนไฟล์กลับทันที เพื่อไม่ให้ id ซ้ำวนกลับมาอีก
    deduped = dedupe_event_ids(STATE)
    if deduped:
        print("  [migrate] แก้ id รายการที่ซ้ำ %d รายการ" % deduped)
        changed = True
    # ย้ายโครงเก่า football เดี่ยว -> รายการ sports (โมดูลกีฬาแบบใหม่)
    if "football" in STATE and "sports" not in STATE:
        fb = STATE.pop("football") or {}
        STATE["sports"] = [{
            "key": "futsal", "name": "ฟุตซอล", "icon": "⚽",
            "points": fb.get("points", {"win": 3, "draw": 1, "loss": 0}),
            "matches": fb.get("matches", []),
        }]
        print("  [migrate] ย้าย football -> sports")
        changed = True
    # เปลี่ยนกีฬาเดิม football/ฟุตบอล -> futsal/ฟุตซอล (key + ชื่อ + ที่ onair ชี้อยู่)
    # แก้ชื่อแยกจาก key เพราะ state ที่ server.ps1 ย้ายมาก่อนจะเป็น key=futsal/name=Futsal
    for sp in STATE.get("sports", []):
        if sp.get("key") == "football":
            sp["key"] = "futsal"
            print("  [migrate] football -> futsal")
            changed = True
        if sp.get("key") == "futsal" and sp.get("name") in (
            "ฟุตบอล", "Football", "Futsal", "futsal", "", None
        ):
            sp["name"] = "ฟุตซอล"
            changed = True
    for conf in (STATE.get("onair") or {}).values():
        if isinstance(conf, dict) and conf.get("sport") == "football":
            conf["sport"] = "futsal"
            changed = True
    # ช่อง CG ที่สอง (Lower Third / Bar) — เพิ่มล้วน ๆ ไม่ย้าย/ไม่ลบอะไรของเดิม
    # (การนำพรีเซ็ตงานทั่วไปเข้ามาเป็นปุ่มให้ผู้ใช้กดเองในหน้า /cg ไม่ทำอัตโนมัติ)
    if not isinstance(STATE.get("l3"), dict):
        STATE["l3"] = _l3_seed()
        print("  [migrate] เพิ่มช่อง CG ที่สอง (l3)")
        changed = True
    if changed:
        _save_now()


def _l3_seed():
    """โปรไฟล์ตั้งต้นของช่อง L3 — อ่านจาก data/state.default.l3.json"""
    with open(DEFAULT_L3_STATE_PATH, encoding="utf-8") as f:
        seed = json.load(f)
    seed.setdefault("settings", {})
    seed.setdefault("items", [])
    onair = seed.setdefault("onair", {})
    for slot in L3_SLOTS:
        if not isinstance(onair.get(slot), dict):
            onair[slot] = {"visible": False}
    return seed


def _l3():
    """ก้อน state ของช่อง L3 (สร้างให้ถ้ายังไม่มี) — ต้องเรียกใต้ _state_lock"""
    l3 = STATE.get("l3")
    if not isinstance(l3, dict):
        l3 = STATE["l3"] = _l3_seed()
    l3.setdefault("settings", {})
    l3.setdefault("items", [])
    l3.setdefault("onair", {})
    return l3


def _l3_put(l3, slot, type_, item_id, fields, style, until):
    """เขียนกราฟิกลงช่องของ L3 + บังคับกฎ full⇄lower (ใช้ร่วมกันโดย l3Show/l3Air)"""
    l3["onair"][slot] = {
        "type": type_,
        "itemId": item_id,
        "fields": fields or {},
        "style": style or {},
        "until": until or 0,
        "visible": True,
    }
    # กราฟิกหลัก (full/lower) ขึ้นได้ทีละช่องเดียว — top/ticker/bug ไม่ถูกแตะ
    if slot in L3_MAIN_SLOTS:
        for s_key, s_val in l3["onair"].items():
            if s_key in L3_MAIN_SLOTS and s_key != slot and isinstance(s_val, dict):
                s_val["visible"] = False


def _save_now():
    with _state_lock:
        blob = json.dumps(STATE, ensure_ascii=False, indent=2)
    os.makedirs(DATA, exist_ok=True)
    tmp = STATE_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(blob)
    os.replace(tmp, STATE_PATH)


def save_soon():
    """debounce disk writes so a burst of edits = 1 write"""
    global _save_timer
    if _save_timer:
        _save_timer.cancel()
    _save_timer = threading.Timer(0.5, _save_now)
    _save_timer.daemon = True
    _save_timer.start()


# --------------------------------------------------------------------------- #
#  RTMP relay (MediaMTX sidecar) — read-only status for the /control UI.
#  Video never touches this server; we only parse a few values out of
#  mediamtx.yml and poll MediaMTX's localhost API for live status.
# --------------------------------------------------------------------------- #
def _relay_users(txt):
    """(publishUser, publishPass, readUser, readPass) from authInternalUsers.
    readUser is None when no external (non-localhost) read account exists."""
    m = re.search(r"(?ms)^authInternalUsers:[ \t]*\n(.*?)(?=^\S|\Z)", txt)
    sect = m.group(1) if m else ""
    pub = ("publish", "")
    rd = (None, None)
    for chunk in re.split(r"(?m)^[ \t]*-[ \t]*user:[ \t]*", sect)[1:]:
        name = chunk.split(None, 1)[0].strip() if chunk.strip() else ""
        pm = re.search(r"(?m)^[ \t]*pass:[ \t]*([^\s#]*)", chunk)
        pw = pm.group(1) if pm else ""
        localhost_only = "127.0.0.1" in chunk
        if re.search(r"action:[ \t]*publish", chunk):
            pub = (name, pw)
        elif re.search(r"action:[ \t]*read", chunk) and not localhost_only:
            rd = (name, pw)
    return pub[0], pub[1], rd[0], rd[1]


def _relay_config():
    try:
        with open(MEDIAMTX_YML, "r", encoding="utf-8") as f:
            txt = f.read()
    except OSError:
        return None
    m = re.search(r"^\s*rtmpAddress:\s*\S*?:(\d+)", txt, re.M)
    port = int(m.group(1)) if m else 1935
    pm = re.search(r"^\s*#\s*cglive-public-rtmp-port:\s*(\d+)", txt, re.M)
    public_port = int(pm.group(1)) if pm else port
    pu, pp, ru, rp = _relay_users(txt)
    dm = re.search(r"^\s*runOnAvailable:\s*.*\s(\S+)\s*$", txt, re.M)
    dest = dm.group(1) if dm else ""
    pull_key = "live?user=%s&pass=%s" % (ru, rp) if ru else "live"
    return {
        "configured": True,
        "ingestPort": port,
        "publicPort": public_port,
        "publishUser": pu,
        "publishPass": pp,
        "publishKey": "live?user=%s&pass=%s" % (pu, pp),
        "passIsDefault": pp in ("", "CHANGE_ME_PUBLISH_PASSWORD"),
        "readConfigured": bool(ru),
        "readUser": ru or "",
        "readPass": rp or "",
        "pullKey": pull_key,
        "readIsDefault": (rp or "") in ("", "CHANGE_ME_READ_PASSWORD"),
        "pushConfigured": bool(dest),
        "dest": dest,
        "destIsDefault": ("EDIT_ROOM_HOST" in dest or "EDIT_STREAM_KEY" in dest),
        "recording": bool(re.search(r"^\s*record:\s*true\b", txt, re.M)),
    }


_NOPROXY_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def _relay_live():
    try:
        r = _NOPROXY_OPENER.open(MEDIAMTX_API, timeout=1.0)
        d = json.loads(r.read().decode("utf-8"))
        r.close()
    except Exception:
        return (False, None)
    src = d.get("source") or {}
    return (True, {
        "publishing": bool(d.get("ready")),
        "sourceType": src.get("type"),
        "bytesReceived": d.get("bytesReceived") or 0,
        "readers": len(d.get("readers") or []),
    })


def relay_info():
    cfg = _relay_config()
    if cfg is None:
        return {"configured": False}
    running, live = _relay_live()
    cfg["running"] = running
    cfg["live"] = live
    return cfg


def broadcast():
    with _state_lock:
        payload = json.dumps(STATE, ensure_ascii=False)
    with _subscribers_lock:
        dead = []
        for q in _subscribers:
            try:
                q.put_nowait(payload)
            except queue.Full:
                dead.append(q)
        for q in dead:
            _subscribers.remove(q)


# --------------------------------------------------------------------------- #
#  commands (mutations)
# --------------------------------------------------------------------------- #
_id_lock = threading.Lock()
_id_last = 0
_id_seq = 0


def _new_id(prefix="e"):
    # ใช้ timestamp(ms) + ตัวนับกันชน เพื่อให้ไม่ซ้ำแม้ถูกเรียกรัว ๆ ในมิลลิวินาทีเดียว
    # (เช่นตอน import CSV หลายสิบรายการในลูปเดียว)
    global _id_last, _id_seq
    with _id_lock:
        now = int(time.time() * 1000)
        if now == _id_last:
            _id_seq += 1
        else:
            _id_last = now
            _id_seq = 0
        return "%s_%d_%d" % (prefix, now, _id_seq)


def dedupe_event_ids(state):
    """ล้าง id รายการที่ซ้ำ/ว่าง ให้ไม่ซ้ำกัน (self-heal ตอนโหลด)
    เก็บ id แรกไว้เหมือนเดิม (results/onair ที่ชี้อยู่จึงยังใช้ได้) เปลี่ยนเฉพาะตัวที่ซ้ำ
    คืนค่าจำนวน id ที่ถูกแก้ — >0 = ควรบันทึกไฟล์กลับเพื่อไม่ให้กลับมาซ้ำอีก"""
    events = state.get("events") or []
    seen = set()
    changed = 0
    for ev in events:
        eid = ev.get("id")
        if eid and eid not in seen:
            seen.add(eid)
            continue
        # id ซ้ำ หรือว่าง -> สร้างใหม่ให้ไม่ชนกับที่มีอยู่ทั้งหมด
        new = _new_id("e")
        while new in seen:
            new = _new_id("e")
        ev["id"] = new
        seen.add(new)
        changed += 1
    return changed


XMAS_POOL = "stars"


def _xmas_merge_activities(cx):
    """Christmas now has ONE roster/prize list. Fold every other activity
    (e.g. the old "charity") into XMAS_POOL: roster merged by StudentID (the
    pool's entry wins), prizes appended by id, every result re-tagged."""
    if not isinstance(cx, dict):
        return False
    acts = cx.get("activities") or {}
    results = cx.get("results") or []
    extra = [k for k in list(acts) if k != XMAS_POOL]
    if not extra and all(r.get("activity") == XMAS_POOL for r in results):
        return False
    pool = acts.setdefault(XMAS_POOL, {})
    roster = pool.setdefault("roster", [])
    prizes = pool.setdefault("prizes", [])
    nums = {str(p.get("number", "")).strip() for p in roster}
    pids = {p.get("id") for p in prizes}
    for key in extra:
        old = acts.pop(key) or {}
        for p in old.get("roster") or []:
            n = str(p.get("number", "")).strip()
            if n and n not in nums:
                roster.append(p)
                nums.add(n)
        for p in old.get("prizes") or []:
            if p.get("id") not in pids:
                prizes.append(p)
                pids.add(p.get("id"))
    for r in results:
        r["activity"] = XMAS_POOL
    cx["activities"] = acts
    cx["onair"] = None
    return True


def apply_command(cmd):
    action = cmd.get("action")
    with _state_lock:
        onair = STATE.setdefault("onair", {})

        if action and action.startswith("xmas"):
            if STATE.get("settings", {}).get("app") != "christmas":
                raise ValueError("select Christmas product first")
            x = STATE.setdefault("christmas", {"activities": {}, "results": [], "items": [], "onair": None})
            # One shared pool: any activity a (cached/old) client sends lands in it.
            if action != "xmasAir" and "activity" in cmd:
                cmd["activity"] = XMAS_POOL
            activities = x.setdefault("activities", {})
            results = x.setdefault("results", [])
            if action == "xmasSetActivity":
                key = cmd.get("activity")
                if key not in ("stars", "charity"):
                    raise ValueError("bad activity")
                roster = cmd.get("roster", [])
                prizes = cmd.get("prizes", [])
                if not isinstance(roster, list) or not isinstance(prizes, list):
                    raise ValueError("roster and prizes must be lists")
                nums = [str(p.get("number", "")).strip() for p in roster]
                if not all(nums) or len(set(nums)) != len(nums):
                    raise ValueError("numbers must be nonempty and unique")
                if any(r.get("activity") == key for r in results) and cmd.get("replaceRoster"):
                    raise ValueError("cannot replace a roster with saved results")
                old = activities.get(key, {})
                activities[key] = {"roster": roster if cmd.get("replaceRoster") else old.get("roster", []),
                                   "prizes": prizes if cmd.get("replacePrizes") else old.get("prizes", [])}
            elif action == "xmasChangePerson":
                key = cmd.get("activity")
                if key not in ("stars", "charity"):
                    raise ValueError("bad activity")
                roster = activities.setdefault(key, {"roster": [], "prizes": []}).setdefault("roster", [])
                operation = cmd.get("operation")
                old_number = str(cmd.get("originalNumber", "")).strip()
                index = next((i for i, person in enumerate(roster) if str(person.get("number", "")).strip() == old_number), None)
                if operation not in ("add", "edit", "delete") or (operation != "add" and index is None):
                    raise ValueError("participant not found")
                if operation == "delete":
                    del roster[index]
                else:
                    person = cmd.get("person") or {}
                    number = str(person.get("number", "")).strip()
                    cleaned = {field: str(person.get(field) or "").strip() for field in ("title", "first", "last", "grade", "room")}
                    if not number or not cleaned["first"] or not cleaned["last"]:
                        raise ValueError("incomplete participant")
                    if any(i != index and str(existing.get("number", "")).strip() == number for i, existing in enumerate(roster)):
                        raise ValueError("duplicate participant number")
                    entry = dict(number=number, **cleaned)
                    if operation == "add":
                        roster.append(entry)
                    else:
                        roster[index] = entry
            elif action == "xmasSaveResult":
                if cmd.get("requestId") and any(r.get("requestId") == cmd["requestId"] for r in results):
                    return
                key = cmd.get("activity")
                activity = activities.get(key, {})
                person = next((p for p in activity.get("roster", []) if str(p.get("number", "")).strip() == str(cmd.get("number", "")).strip()), None)
                prize = next((p for p in activity.get("prizes", []) if p.get("id") == cmd.get("prizeId")), None)
                original = person
                if "person" in cmd:
                    number = str(cmd.get("number", "")).strip()
                    if not number or not isinstance(cmd["person"], dict):
                        raise ValueError("invalid participant")
                    expected = cmd.get("originalPerson")
                    fields = ("title", "first", "last", "grade", "room")
                    if (person is None) != (expected is None) or (person and (
                            not isinstance(expected, dict) or any(str(person.get(f) or "") != str(expected.get(f) or "") for f in fields))):
                        raise ValueError("participant changed")
                    person = {"number": number}
                    for field in fields:
                        value = cmd["person"].get(field)
                        if value is not None and not isinstance(value, str):
                            raise ValueError("incomplete participant")
                        value = (value or "").strip()
                        if field in ("first", "last") and not value:
                            raise ValueError("incomplete participant")
                        person[field] = value
                if not person or not prize:
                    raise ValueError("person or prize not found")
                existing = next((r for r in results if r.get("id") == cmd.get("id")), None)
                if cmd.get("id") and (not existing or existing["activity"] != key):
                    raise ValueError("result changed")
                used = sum(1 for r in results if r.get("activity") == key and r.get("prizeId") == prize.get("id") and r is not existing)
                if used >= int(prize.get("quantity", 1)):
                    raise ValueError("prize quantity exhausted")
                entry = {"id": existing["id"] if existing else _new_id("x"), "activity": key,
                         "number": str(person["number"]), "person": person.copy(), "prizeId": prize["id"],
                         "prize": prize.copy(), "savedAt": int(time.time() * 1000)}
                entry["requestId"] = cmd.get("requestId")
                if "person" in cmd:
                    roster = activity["roster"]
                    if original is None:
                        roster.append(person)
                    else:
                        roster[roster.index(original)] = person
                if existing:
                    if existing.get("airedAt"):
                        entry["airedAt"] = existing["airedAt"]
                    results[results.index(existing)] = entry
                else:
                    results.append(entry)
            elif action == "xmasDeleteResult":
                x["results"] = [r for r in results if r.get("id") != cmd.get("id")]
            elif action == "xmasChangeItem":
                items = x.setdefault("items", [])
                op = cmd.get("operation")
                item_id = cmd.get("id")
                index = next((i for i, item in enumerate(items) if item.get("id") == item_id), None)
                if op not in ("add", "edit", "delete") or (op != "add" and index is None):
                    raise ValueError("item not found")
                if op == "delete":
                    del items[index]
                else:
                    title = str(cmd.get("title") or "").strip()
                    if not title or cmd.get("type") not in ("host", "show", "schedule"):
                        raise ValueError("invalid item")
                    item = {"id": _new_id("i") if op == "add" else item_id, "type": cmd["type"],
                            "title": title, "subtitle": str(cmd.get("subtitle") or "")}
                    if op == "add":
                        items.append(item)
                    else:
                        items[index] = item
                on = x.get("onair") or {}
                if op != "add" and on.get("kind") == "item" and on["data"].get("id") == item_id:
                    if op == "delete":
                        x["onair"] = None
                    else:
                        on["data"] = item.copy()
            elif action == "xmasSetItems":
                x["items"] = cmd.get("items", [])
            elif action == "xmasSetSettings":
                ms = int(cmd.get("animMs", 450))
                if ms < 0 or ms > 2000:
                    raise ValueError("animMs must be 0..2000")
                x.setdefault("settings", {})["animMs"] = ms
            elif action == "xmasAir":
                kind = cmd.get("kind")
                if kind == "winner":
                    result = next((r for r in results if r.get("id") == cmd.get("id")), None)
                    if not result:
                        raise ValueError("result not found")
                    x["onair"] = {"kind": kind, "data": json.loads(json.dumps(result, ensure_ascii=False))}
                    result["airedAt"] = int(time.time() * 1000)
                elif kind == "table":
                    filt = cmd.get("activity", "all")
                    if filt not in ("all", "stars", "charity"):
                        raise ValueError("bad filter")
                    x["onair"] = {"kind": kind, "data": [r.copy() for r in results if filt == "all" or r.get("activity") == filt], "page": int(cmd.get("page", 0)), "activity": filt}
                elif kind == "item":
                    item = next((i for i in x.get("items", []) if i.get("id") == cmd.get("id")), None)
                    if not item:
                        raise ValueError("item not found")
                    x["onair"] = {"kind": kind, "data": item.copy()}
                else:
                    raise ValueError("bad graphic kind")
                x["onair"]["cue"] = _new_id("air")
            elif action == "xmasHide":
                x["onair"] = None
            else:
                raise ValueError("unknown christmas action")
            save_soon()
            broadcast()
            return

        if action == "show":
            slot = cmd["slot"]
            onair[slot] = {
                "template": cmd.get("template"),
                "eventId": cmd.get("eventId"),
                "sport": cmd.get("sport"),
                "line1": cmd.get("line1"),   # CG งานทั่วไป: ข้อความบรรทัดบน (sports ไม่ใช้)
                "line2": cmd.get("line2"),   # CG งานทั่วไป: ข้อความบรรทัดล่าง
                "visible": True,
            }
            # กราฟิกหลัก (lower/full) แสดงได้ทีละช่องเดียว — ขึ้นช่องนี้ = ซ่อนอีกช่อง
            # 'bug' (score bug) เป็นช่องอิสระ ค้างจอพร้อมกันได้ (hideAll เคลียร์ทั้งหมด)
            if slot in ("lower", "full"):
                for s_key, s_val in onair.items():
                    if s_key in ("lower", "full") and s_key != slot and isinstance(s_val, dict):
                        s_val["visible"] = False

        elif action == "hide":
            slot = cmd["slot"]
            if slot in onair:
                onair[slot]["visible"] = False

        elif action == "hideMain":
            # ซ่อนเฉพาะกราฟิกหลัก (lower/full) — score bug ค้างต่อ
            for k in ("lower", "full"):
                if isinstance(onair.get(k), dict):
                    onair[k]["visible"] = False

        elif action == "hideAll":
            for s in onair.values():
                s["visible"] = False

        elif action == "upsertEvent":
            ev = cmd["event"]
            if not ev.get("id"):
                ev["id"] = _new_id("e")
            events = STATE.setdefault("events", [])
            for i, e in enumerate(events):
                if e["id"] == ev["id"]:
                    events[i] = ev
                    break
            else:
                events.append(ev)

        elif action == "deleteEvent":
            eid = cmd["eventId"]
            STATE["events"] = [e for e in STATE.get("events", []) if e["id"] != eid]
            STATE.get("results", {}).pop(eid, None)
            for s in onair.values():
                if s.get("eventId") == eid:
                    s["eventId"] = None
                    s["visible"] = False

        elif action == "setResults":
            STATE.setdefault("results", {})[cmd["eventId"]] = cmd["results"]

        elif action == "setTally":
            STATE["tally"] = cmd["tally"]

        elif action == "addEventPointsToTally":
            eid = cmd["eventId"]
            pts = STATE.get("settings", {}).get("points", {})
            tally = STATE.setdefault("tally", {})
            for r in STATE.get("results", {}).get(eid, []):
                key = str(r.get("rank"))
                house = r.get("house")
                if house in tally and key in pts:
                    tally[house] = tally.get(house, 0) + pts[key]

        elif action == "setSettings":
            new_settings = cmd["settings"]
            # โลโก้ที่ active อ้างอยู่ "ก่อน" อัปเดต — เผื่อลบโรงเรียน/เปลี่ยนโลโก้ แล้วไฟล์เก่ากลายเป็นขยะ
            gc_candidates = _settings_upload_names(STATE.get("settings")) \
                if any(k in new_settings for k in ("schools", "logo", "houseLogos")) else set()
            STATE.setdefault("settings", {}).update(new_settings)
            _gc_uploads(gc_candidates)

        elif action == "setSport":
            # โมดูลกีฬา: control ส่งก้อนกีฬา 1 ชนิด (key เดียว) มา upsert เข้า list
            sp = cmd["sport"]
            sports = STATE.setdefault("sports", [])
            for i, s in enumerate(sports):
                if s.get("key") == sp.get("key"):
                    sports[i] = sp
                    break
            else:
                sports.append(sp)

        elif action == "deleteSport":
            key = cmd["key"]
            STATE["sports"] = [s for s in STATE.get("sports", []) if s.get("key") != key]

        elif action == "replaceState":
            STATE.clear()
            STATE.update(cmd["state"])

        elif action == "resetState":
            # รีเซ็ตเฉพาะผลิตภัณฑ์ + โหมดที่ active — คง settings.app, และ (เฉพาะงานกีฬา)
            # settings.mode + parked · parkedApp ไม่ถูกแตะเสมอ
            app = STATE.get("settings", {}).get("app") or "sports"
            mode = STATE.get("settings", {}).get("mode") or "house"
            keys = _app_profile_keys(app)
            parked = STATE.get("parked", {})
            parked_app = STATE.get("parkedApp", {})
            gc_candidates = _settings_upload_names(STATE.get("settings"))
            seed_path = _default_path_for_mode(mode) if app == "sports" else _app_default_path(app)
            with open(seed_path, encoding="utf-8") as f:
                seed = json.load(f)
            for k in ALL_PROFILE_KEYS:
                STATE.pop(k, None)
            for k in keys:
                if k in seed:
                    STATE[k] = seed[k]
            STATE.setdefault("settings", {})["app"] = app
            if app == "sports":
                STATE["settings"]["mode"] = mode
                STATE["parked"] = parked
            STATE["parkedApp"] = parked_app
            _gc_uploads(gc_candidates)

        elif action == "setApp":
            new_app = cmd.get("app")
            if new_app not in APPS:
                raise ValueError("bad app: %r" % new_app)
            settings = STATE.setdefault("settings", {})
            old_app = settings.get("app") or "sports"
            if new_app != old_app:
                parked_app = STATE.setdefault("parkedApp", {})
                # snapshot ผลิตภัณฑ์ปัจจุบัน (deep copy, ตัด settings.app ออก)
                snap = json.loads(json.dumps(
                    {k: STATE[k] for k in _app_profile_keys(old_app) if k in STATE}
                ))
                snap.get("settings", {}).pop("app", None)
                parked_app[old_app] = snap
                # โหลดผลิตภัณฑ์ใหม่: จาก parkedApp ถ้ามี ไม่งั้น seed จาก default ของผลิตภัณฑ์นั้น
                if new_app in parked_app:
                    incoming = parked_app.pop(new_app)
                else:
                    with open(_app_default_path(new_app), encoding="utf-8") as f:
                        seed = json.load(f)
                    incoming = {k: seed[k] for k in _app_profile_keys(new_app) if k in seed}
                for k in ALL_PROFILE_KEYS:
                    STATE.pop(k, None)
                for k, v in incoming.items():
                    STATE[k] = v
                STATE.setdefault("settings", {})["app"] = new_app
                # สลับผลิตภัณฑ์: ซ่อนกราฟิกทุก slot กันของเก่าค้างจอ
                for s in STATE.get("onair", {}).values():
                    if isinstance(s, dict):
                        s["visible"] = False
                if new_app == "christmas":
                    STATE.setdefault("christmas", {})["onair"] = None
                _save_now()

        elif action == "setLowers":
            # CG งานทั่วไป: รายการพรีเซ็ต Lower Third (whole-list replace)
            STATE["lowers"] = cmd["lowers"]

        elif action == "setMode":
            new_mode = cmd.get("mode")
            if new_mode not in MODES:
                raise ValueError("bad mode: %r" % new_mode)
            settings = STATE.setdefault("settings", {})
            old_mode = settings.get("mode") or "house"
            keep_app = settings.get("app") or "sports"   # settings swap must not drop the product axis
            if new_mode != old_mode:
                parked = STATE.setdefault("parked", {})
                # snapshot โหมดปัจจุบัน (deep copy, ตัด settings.mode ออก)
                snap = json.loads(json.dumps(
                    {k: STATE[k] for k in PROFILE_KEYS if k in STATE}
                ))
                snap.get("settings", {}).pop("mode", None)
                parked[old_mode] = snap
                # โหลดโหมดใหม่: จาก parked ถ้ามี ไม่งั้น seed จาก default
                if new_mode in parked:
                    incoming = parked.pop(new_mode)
                else:
                    with open(_default_path_for_mode(new_mode), encoding="utf-8") as f:
                        seed = json.load(f)
                    incoming = {k: seed[k] for k in PROFILE_KEYS if k in seed}
                for k in PROFILE_KEYS:
                    STATE.pop(k, None)
                for k, v in incoming.items():
                    STATE[k] = v
                STATE.setdefault("settings", {})["mode"] = new_mode
                STATE["settings"]["app"] = keep_app
                # สลับโหมด: ซ่อนกราฟิกทุก slot กันของเก่าค้างจอ
                for s in STATE.get("onair", {}).values():
                    if isinstance(s, dict):
                        s["visible"] = False
                _save_now()

        # ---- ช่อง CG ที่สอง (l3) — Lower Third / Bar แบบ custom -------------
        # อิสระจากงานกีฬา/งานทั่วไปทั้งหมด: คนละ onair คนละ settings คนละหน้าคุม
        elif action == "l3Show":
            slot = cmd["slot"]
            if slot not in L3_SLOTS:
                raise ValueError("bad l3 slot: %r" % slot)
            _l3_put(_l3(), slot, cmd.get("type"), cmd.get("itemId"),
                    cmd.get("fields"), cmd.get("style"), cmd.get("until"))

        elif action == "l3Air":
            # ขึ้นจอ "ชิ้นงานในคลัง" โดยอ้าง id หรือลำดับที่ (1 = ชิ้นแรก)
            # มีไว้ให้ผู้เรียกที่อ่าน JSON ไม่ได้ (สคริปต์ hotkey ของ OBS) ไม่ต้องรู้
            # โครงของชิ้นงานเลย — เซิร์ฟเวอร์ประกอบ conf ให้จากตัวชิ้นงานเอง
            l3 = _l3()
            items = [x for x in l3["items"] if isinstance(x, dict)]
            found = None
            if cmd.get("itemId"):
                for x in items:
                    if x.get("id") == cmd["itemId"]:
                        found = x
                        break
            elif cmd.get("index") is not None:
                i = int(cmd["index"])
                if 1 <= i <= len(items):
                    found = items[i - 1]
            if found is None:
                raise ValueError("l3 item not found")
            slot = found.get("slot")
            if slot not in L3_SLOTS:
                raise ValueError("l3 item %r has no valid slot" % found.get("id"))
            until = 0
            try:
                sec = float(found.get("auto") or 0)
            except (TypeError, ValueError):
                sec = 0
            if sec > 0:
                until = int(time.time() * 1000) + int(sec * 1000)
            _l3_put(l3, slot, found.get("type"), found.get("id"),
                    found.get("fields"), found.get("style"), until)

        elif action == "l3Hide":
            slot = cmd["slot"]
            if slot not in L3_SLOTS:
                raise ValueError("bad l3 slot: %r" % slot)
            conf = _l3()["onair"].get(slot)
            if isinstance(conf, dict):
                conf["visible"] = False

        elif action == "l3HideAll":
            # keep = ช่องที่ให้ค้างจอต่อ (เช่น ["ticker","bug"]) — ไม่ส่ง = ลงทุกช่อง
            keep = cmd.get("keep") or []
            for s_key, s_val in _l3()["onair"].items():
                if s_key not in keep and isinstance(s_val, dict):
                    s_val["visible"] = False

        elif action == "l3SetItems":
            # คลังชิ้นงานของช่อง L3 (whole-list replace เหมือน setLowers)
            items = cmd["items"]
            if not isinstance(items, list):
                raise ValueError("items must be a list")
            l3 = _l3()
            gc_candidates = _l3_upload_names(STATE)
            l3["items"] = items
            _gc_uploads(gc_candidates)

        elif action == "l3SetSettings":
            new_settings = cmd["settings"]
            l3 = _l3()
            gc_candidates = _l3_upload_names(STATE) if "logo" in new_settings else set()
            l3["settings"].update(new_settings)
            _gc_uploads(gc_candidates)

        elif action == "l3Reset":
            # รีเซ็ตเฉพาะช่อง L3 — ไม่แตะงานกีฬา/งานทั่วไป/parked/parkedApp เลย
            gc_candidates = _l3_upload_names(STATE)
            STATE["l3"] = _l3_seed()
            _gc_uploads(gc_candidates)
            _save_now()

        else:
            raise ValueError("unknown action: %r" % action)

    save_soon()
    broadcast()


def import_csv(kind, text):
    reader = csv.DictReader(io.StringIO(text.lstrip("﻿")))
    fields = [(h or "").strip().lower() for h in (reader.fieldnames or [])]
    reader.fieldnames = fields

    with _state_lock:
        if kind == "events":
            events = STATE.setdefault("events", [])
            # ชื่อซ้ำได้ถ้าระดับชั้นต่างกัน — คีย์ = ชื่อ + ระดับชั้น (แถวที่ตรงทั้งคู่ = รายการเดิม ข้าม)
            def _key(t, l):
                return (t or "").strip() + "\x1f" + (l or "").strip()
            by_key = {_key(e.get("title"), e.get("level") or e.get("ageGroup")): e for e in events}
            seen = 0
            for row in reader:
                title = (row.get("title") or row.get("event") or "").strip()
                if not title:
                    continue
                seen += 1
                lvl = (row.get("level") or row.get("agegroup") or row.get("age") or "").strip()
                k = _key(title, lvl)
                if k not in by_key:
                    ev = {"id": _new_id("e"), "title": title, "level": lvl}
                    events.append(ev)
                    by_key[k] = ev
            return {"events": seen}

        raise ValueError("unknown import kind: %r" % kind)


def _upload_name(url):
    """'/uploads/xxx.png' (หรือมี query) -> 'xxx.png'; อย่างอื่น -> None"""
    if isinstance(url, str) and url.startswith("/uploads/"):
        n = url.split("?", 1)[0].split("#", 1)[0].rsplit("/", 1)[-1].strip()
        if n and "/" not in n and "\\" not in n and n not in (".", ".."):
            return n
    return None


def _settings_upload_names(settings):
    """ชื่อไฟล์ /uploads/ ที่ settings ก้อนหนึ่งอ้างถึง (logo + houseLogos + schools[].logo)"""
    names = set()
    if not isinstance(settings, dict):
        return names
    for v in [settings.get("logo")] + list((settings.get("houseLogos") or {}).values()) + \
             [sc.get("logo") for sc in (settings.get("schools") or []) if isinstance(sc, dict)]:
        n = _upload_name(v)
        if n:
            names.add(n)
    return names


def _fields_upload_names(fields):
    """ชื่อไฟล์ /uploads/ ที่ fields ของชิ้นงาน L3 อ้างถึง (image / logo / logos[])"""
    names = set()
    if not isinstance(fields, dict):
        return names
    vals = [fields.get("image"), fields.get("logo")]
    logos = fields.get("logos")
    if isinstance(logos, list):
        vals += logos
    for v in vals:
        n = _upload_name(v)
        if n:
            names.add(n)
    return names


def _l3_upload_names(state):
    """ไฟล์ /uploads/ ที่ช่อง L3 อ้างถึง — settings.logo + items[].fields + onair[*].fields"""
    l3 = state.get("l3")
    if not isinstance(l3, dict):
        return set()
    names = set()
    n = _upload_name((l3.get("settings") or {}).get("logo"))
    if n:
        names.add(n)
    for it in (l3.get("items") or []):
        if isinstance(it, dict):
            names |= _fields_upload_names(it.get("fields"))
    for conf in (l3.get("onair") or {}).values():
        if isinstance(conf, dict):
            names |= _fields_upload_names(conf.get("fields"))
    return names


def _referenced_upload_names(state):
    """ไฟล์ /uploads/ ที่ยังถูกอ้างถึง — active, โหมดที่ park (house/school), ผลิตภัณฑ์ที่ park
    (parkedApp) และช่อง CG ที่สอง (l3) ซึ่งอยู่ขนานกับทุกอย่าง"""
    profs = [state]
    profs += [p for p in (state.get("parked") or {}).values() if isinstance(p, dict)]
    for app_prof in (state.get("parkedApp") or {}).values():
        if isinstance(app_prof, dict):
            profs.append(app_prof)
            profs += [p for p in (app_prof.get("parked") or {}).values() if isinstance(p, dict)]
    names = set()
    for prof in profs:
        names |= _settings_upload_names(prof.get("settings"))
    names |= _l3_upload_names(state)
    christmas_profiles = [state.get("christmas") or {}]
    christmas_profiles += [p.get("christmas") or {} for p in (state.get("parkedApp") or {}).values() if isinstance(p, dict)]
    for cx in christmas_profiles:
      for activity in (cx.get("activities") or {}).values():
        if isinstance(activity, dict):
            for prize in activity.get("prizes", []):
                n = _upload_name(prize.get("image")) if isinstance(prize, dict) else None
                if n:
                    names.add(n)
      for result in cx.get("results", []):
        n = _upload_name((result.get("prize") or {}).get("image")) if isinstance(result, dict) else None
        if n:
            names.add(n)
      onair_xmas = cx.get("onair") or {}
      if onair_xmas.get("kind") == "winner":
        n = _upload_name(((onair_xmas.get("data") or {}).get("prize") or {}).get("image"))
        if n:
            names.add(n)
    return names


def _gc_uploads(candidate_names):
    """ลบไฟล์ที่เคยถูกอ้างถึง (candidate_names) แต่ตอนนี้ไม่มีใครอ้างแล้ว"""
    if not candidate_names:
        return
    still = _referenced_upload_names(STATE)
    for n in candidate_names - still:
        p = os.path.join(UPLOADS, n)
        try:
            if os.path.isfile(p) and os.path.abspath(p).startswith(os.path.abspath(UPLOADS)):
                os.remove(p)
                print("  [uploads] ลบโลโก้ที่ไม่ใช้แล้ว: %s" % n)
        except OSError:
            pass


def save_upload(data_url):
    """รับ data URL รูปภาพ base64 -> เขียนไฟล์ที่ data/uploads/ -> คืน URL /uploads/<file>"""
    m = _DATA_URL_RE.match((data_url or "").strip())
    if not m:
        raise ValueError("unsupported image type")
    mime = m.group(1).lower()
    try:
        raw = base64.b64decode(m.group(2), validate=False)
    except Exception:
        raise ValueError("bad base64 data")
    if len(raw) > MAX_UPLOAD:
        raise ValueError("file too large (max 2MB)")
    ext = UPLOAD_EXT.get(mime, ".bin")
    name = _new_id("up") + ext
    os.makedirs(UPLOADS, exist_ok=True)
    tmp = os.path.join(UPLOADS, name + ".tmp")
    with open(tmp, "wb") as f:
        f.write(raw)
    os.replace(tmp, os.path.join(UPLOADS, name))
    return "/uploads/" + name


# --------------------------------------------------------------------------- #
#  HTTP
# --------------------------------------------------------------------------- #
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "CGLive"

    def log_message(self, fmt, *args):  # keep the console readable
        if "/api/events" in self.path:
            return
        print("  %s  %s" % (self.command, self.path))

    # -- helpers ---------------------------------------------------------- #
    def _send(self, code, body=b"", ctype="text/plain; charset=utf-8", extra=None):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Access-Control-Allow-Origin", "*")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj, ensure_ascii=False), "application/json; charset=utf-8")

    def _authed(self, qs):
        if not TOKEN:
            return True
        got = self.headers.get("X-Token") or (qs.get("token", [None])[0])
        return got == TOKEN

    def _serve_path(self, path):
        if not os.path.isfile(path):
            return self._send(404, "not found")
        ext = os.path.splitext(path)[1].lower()
        with open(path, "rb") as f:
            data = f.read()
        self._send(200, data, CTYPES.get(ext, "application/octet-stream"))

    # -- GET ------------------------------------------------------------- #
    def do_GET(self):
        u = urlparse(self.path)
        path, qs = u.path, parse_qs(u.query)

        if path == "/" or path == "/home":
            return self._serve_path(os.path.join(PUBLIC, "home.html"))
        # หน้าคุม + จดคะแนน (รวมจดคะแนนแยกกีฬา /score/<sport>)
        if path == "/control" or path == "/score" or path.startswith("/score/"):
            return self._serve_path(os.path.join(PUBLIC, "control.html"))
        # จอ Live (OBS) — /live เป็นชื่อใหม่ของ /overlay
        # /live/cg = ช่อง CG ที่สอง (Lower Third / Bar) คนละ Browser Source กับ /live
        # (เทียบเท่า /live?ch=cg — overlay.js อ่านช่องจาก path หรือ query ก็ได้)
        if path in ("/overlay", "/live", "/live/cg", "/overlay/cg"):
            return self._serve_path(os.path.join(PUBLIC, "overlay.html"))
        # หน้าคุมช่อง CG ที่สอง — แยกจาก /control โดยสิ้นเชิง
        if path == "/cg":
            return self._serve_path(os.path.join(PUBLIC, "cg.html"))
        # Custom Browser Dock ของ OBS (Docks -> Custom Browser Docks)
        if path == "/obs":
            return self._serve_path(os.path.join(PUBLIC, "obs.html"))
        # จอ Scoreboard — /scoreboard (วน) และ /scoreboard/<sport> (สด)
        if path == "/board" or path == "/scoreboard" or path.startswith("/scoreboard/"):
            return self._serve_path(os.path.join(PUBLIC, "board.html"))
        # สรุปการแข่งขันทั้งงาน สำหรับทีมงาน (ดูอย่างเดียว)
        if path == "/summary":
            return self._serve_path(os.path.join(PUBLIC, "summary.html"))
        if path in ("/christmas", "/christmas/results", "/christmas/control", "/christmas/setup", "/christmas/monitor", "/christmas/roster"):
            return self._serve_path(os.path.join(PUBLIC, "christmas.html"))
        if path == "/live/christmas":
            return self._serve_path(os.path.join(PUBLIC, "christmas-live.html"))
        if path == "/api/state":
            with _state_lock:
                body = json.dumps(STATE, ensure_ascii=False)
            return self._send(200, body, "application/json; charset=utf-8")
        if path == "/api/events":
            return self._serve_sse()
        if path == "/healthz":
            return self._send(200, "ok")
        if path == "/api/relay":
            if not self._authed(qs):
                return self._json(401, {"error": "unauthorized"})
            return self._json(200, relay_info())
        if path == "/favicon.ico":
            return self._serve_path(os.path.join(PUBLIC, "pictures", "favicon.png"))
        # โลโก้ที่อัปโหลด (เก็บที่ data/uploads/ นอก public/)
        if path.startswith("/uploads/"):
            rel = os.path.normpath(path[len("/uploads/"):].lstrip("/")).replace("\\", "/")
            full = os.path.join(UPLOADS, rel)
            if not os.path.abspath(full).startswith(os.path.abspath(UPLOADS)):
                return self._send(403, "forbidden")
            return self._serve_path(full)

        rel = os.path.normpath(path.lstrip("/")).replace("\\", "/")
        full = os.path.join(PUBLIC, rel)
        if not os.path.abspath(full).startswith(PUBLIC):
            return self._send(403, "forbidden")
        return self._serve_path(full)

    do_HEAD = do_GET

    # -- SSE ------------------------------------------------------------- #
    def _serve_sse(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "keep-alive")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()

        q = queue.Queue(maxsize=64)
        with _subscribers_lock:
            _subscribers.append(q)
        try:
            with _state_lock:
                init = json.dumps(STATE, ensure_ascii=False)
            self.wfile.write(("retry: 2000\ndata: " + init + "\n\n").encode("utf-8"))
            self.wfile.flush()
            while True:
                try:
                    payload = q.get(timeout=15)
                    chunk = "data: " + payload + "\n\n"
                except queue.Empty:
                    chunk = ": ping\n\n"
                self.wfile.write(chunk.encode("utf-8"))
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            with _subscribers_lock:
                if q in _subscribers:
                    _subscribers.remove(q)

    # -- POST ---------------------------------------------------------- #
    def do_POST(self):
        u = urlparse(self.path)
        path, qs = u.path, parse_qs(u.query)
        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length) if length else b""

        if path in ("/api/command", "/api/import", "/api/upload") and not self._authed(qs):
            return self._json(401, {"error": "unauthorized"})

        try:
            if path == "/api/command":
                apply_command(json.loads(raw.decode("utf-8")))
                return self._json(200, {"ok": True})
            if path == "/api/import":
                body = json.loads(raw.decode("utf-8"))
                info = import_csv(body["kind"], body["csv"])
                save_soon()
                broadcast()
                return self._json(200, {"ok": True, "imported": info})
            if path == "/api/upload":
                body = json.loads(raw.decode("utf-8"))
                return self._json(200, {"ok": True, "url": save_upload(body.get("dataUrl"))})
        except Exception as exc:  # noqa: BLE001 - report back to the operator
            return self._json(400, {"error": str(exc)})

        return self._send(404, "not found")


# --------------------------------------------------------------------------- #
def lan_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except OSError:
        return "127.0.0.1"


def main():
    global TOKEN
    ap = argparse.ArgumentParser(description="CG Live server")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--token", default=os.environ.get("CG_TOKEN", ""))
    args = ap.parse_args()
    TOKEN = args.token

    os.makedirs(DATA, exist_ok=True)
    load_state()
    if not os.path.exists(STATE_PATH):
        _save_now()

    httpd = ThreadingHTTPServer((args.host, args.port), Handler)
    httpd.daemon_threads = True
    ip = lan_ip()

    line = "=" * 60
    print(line)
    print(" CG Live  —  scoreboard_athletics")
    print(line)
    print("  Control  :  http://%s:%d/control            (คุม Live)" % (ip, args.port))
    print("  Score    :  http://%s:%d/score              (จดคะแนน กรีฑา)" % (ip, args.port))
    print("     ฟุตซอล:  http://%s:%d/score/futsal       (จดคะแนน ฟุตซอล)" % (ip, args.port))
    print("     บาส   :  http://%s:%d/score/basketball   (จดคะแนน บาส)" % (ip, args.port))
    print("  Live     :  http://%s:%d/live               << ใส่ใน OBS / vMix" % (ip, args.port))
    print("  Scoreboard: http://%s:%d/scoreboard         (จอวนผลทั้งหมด)" % (ip, args.port))
    print("  สด ฟุตซอล: http://%s:%d/scoreboard/futsal   (สกอร์สด ฟุตซอล)" % (ip, args.port))
    print("     สด บาส: http://%s:%d/scoreboard/basketball (สกอร์สด บาส)" % (ip, args.port))
    print("  Summary  :  http://%s:%d/summary            (สรุปการแข่งขัน ดูอย่างเดียว)" % (ip, args.port))
    print("  CG ทั่วไป :  http://%s:%d/cg                 (คุม Lower Third / Bar)" % (ip, args.port))
    print("  CG Live  :  http://%s:%d/live/cg            << Browser Source ที่ 2" % (ip, args.port))
    print("  Christmas: http://%s:%d/christmas          (กรอกผล / Monitor / คุม Live)" % (ip, args.port))
    print("  Xmas out : http://%s:%d/live/christmas     << ใส่ใน vMix" % (ip, args.port))
    print("  OBS dock :  http://%s:%d/obs                (Custom Browser Dock)" % (ip, args.port))
    print("  Local    :  http://127.0.0.1:%d/control" % args.port)
    if TOKEN:
        print("  Token   :  %s" % TOKEN)
    print(line)
    print("  Ctrl+C เพื่อหยุด")
    print(line, flush=True)

    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        _save_now()
        print("\nบันทึก state แล้ว — ปิดเซิร์ฟเวอร์")


if __name__ == "__main__":
    main()
