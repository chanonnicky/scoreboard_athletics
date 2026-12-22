<#
  CG Live - Character Generator server for the athletics (track) scoreboard.
  Pure Windows PowerShell 5.1 - nothing to install.

    powershell -ExecutionPolicy Bypass -File server.ps1 [-Port 8080] [-Token SECRET]

  Control : http://<ip>:<port>/control
  Overlay : http://<ip>:<port>/overlay   (OBS Browser Source / vMix Web Browser)

  overlay/control auto-fall back to polling (SSE is server.py only).
  Requests are handled concurrently on a runspace pool (mirrors server.py's
  ThreadingHTTPServer) so one slow client cannot block the others.
  NOTE: keep this file ASCII-only - PowerShell 5.1 reads BOM-less scripts as ANSI.
#>
param(
  [int]$Port = 8080,
  [string]$Token = $env:CG_TOKEN,
  # binding host: "+" = all interfaces (needs Administrator once / setup.bat).
  # use "localhost" for a quick same-machine test with no elevation.
  [string]$ListenHost = "+"
)

$ErrorActionPreference = "Stop"
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# Also accept start.sh-style flags so start.bat and start.sh take the same
# arguments:  --port N | --port=N | --host H | --token T   (start.bat forwards %*)
for ($i = 0; $i -lt $args.Count; $i++) {
  $a = [string]$args[$i]
  if ($a -match '^--port=(.+)$')       { $Port = [int]$Matches[1] }
  elseif ($a -match '^--host=(.+)$')   { $ListenHost = $Matches[1] }
  elseif ($a -match '^--token=(.+)$')  { $Token = $Matches[1] }
  elseif ($a -eq '--port'  -and $i + 1 -lt $args.Count) { $i++; $Port = [int]$args[$i] }
  elseif ($a -eq '--host'  -and $i + 1 -lt $args.Count) { $i++; $ListenHost = [string]$args[$i] }
  elseif ($a -eq '--token' -and $i + 1 -lt $args.Count) { $i++; $Token = [string]$args[$i] }
}
if (-not $Port) { $Port = 8080 }

$Root        = Split-Path -Parent $MyInvocation.MyCommand.Path
$Public      = Join-Path $Root "public"
$DataDir     = Join-Path $Root "data"
$StatePath   = Join-Path $DataDir "state.json"
$DefaultPath = Join-Path $DataDir "state.default.json"
$DefaultSchoolPath = Join-Path $DataDir "state.default.school.json"
$DefaultGeneralPath = Join-Path $DataDir "state.default.general.json"
$DefaultChristmasPath = Join-Path $DataDir "state.default.christmas.json"
$DefaultL3Path = Join-Path $DataDir "state.default.l3.json"
$UploadsDir  = Join-Path $DataDir "uploads"

# --------------------------------------------------------------------------- #
#  shared, thread-safe state container
#  Every worker runspace gets a reference to this same object. All mutable
#  state lives here (not in per-runspace $script: vars, which are isolated).
# --------------------------------------------------------------------------- #
$G = [hashtable]::Synchronized(@{})
$G.Lock        = New-Object object
$G.State       = $null
$G.Version     = 0
$G.IdLast      = [long]0
$G.IdSeq       = 0
$G.Root        = $Root
$G.Public      = $Public
$G.DataDir     = $DataDir
$G.StatePath   = $StatePath
$G.DefaultPath = $DefaultPath
$G.DefaultSchoolPath = $DefaultSchoolPath
$G.DefaultGeneralPath = $DefaultGeneralPath
$G.DefaultChristmasPath = $DefaultChristmasPath
$G.DefaultL3Path = $DefaultL3Path
$G.UploadsDir  = $UploadsDir
$G.Token       = $Token
$G.ProfileKeys = @("settings", "events", "results", "onair", "sports", "tally")
# product axis (settings.app): "sports" | "general" -- higher than the mode axis.
# The inactive product parks at State.parkedApp[<app>] (distinct from State.parked
# which is the mode axis and belongs to the sports product's own profile).
$G.Apps = @("sports", "general", "christmas")
$G.AllProfileKeys = @("settings", "events", "results", "onair", "sports", "tally", "parked", "lowers", "christmas")
$G.SportsProfileKeys  = @("settings", "events", "results", "onair", "sports", "tally", "parked")
$G.GeneralProfileKeys = @("settings", "onair", "lowers")
$G.ChristmasProfileKeys = @("settings", "onair", "christmas")
# Second CG channel (State.l3) -- custom Lower Third / Bar generator.
# Deliberately NOT in ProfileKeys nor AllProfileKeys, so setApp / setMode /
# resetState never touch it (it survives switches just like parkedApp). That is
# what lets the sports CG and the L3 CG go to air at the same time, from two
# different control pages, driven by two different operators.
$G.L3Slots = @("full", "top", "lower", "ticker", "bug")
# L3 main graphics -- only one of these shows at a time (top/ticker/bug are
# independent slots and stay up alongside a main graphic).
$G.L3MainSlots = @("full", "lower")
$G.CTypes      = @{
  ".html"  = "text/html; charset=utf-8"
  ".css"   = "text/css; charset=utf-8"
  ".js"    = "application/javascript; charset=utf-8"
  ".json"  = "application/json; charset=utf-8"
  ".woff2" = "font/woff2"; ".woff" = "font/woff"; ".ttf" = "font/ttf"
  ".png"   = "image/png"; ".jpg" = "image/jpeg"; ".jpeg" = "image/jpeg"
  ".svg"   = "image/svg+xml"; ".webp" = "image/webp"; ".gif" = "image/gif"
  ".ico"   = "image/x-icon"; ".txt" = "text/plain; charset=utf-8"
  # OBS script (Tools -> Scripts) -- served as text so the browser can show/save it
  ".lua"   = "text/plain; charset=utf-8"
}

# --------------------------------------------------------------------------- #
#  $Lib - every request-handling function. Dot-sourced once in this (main)
#  runspace for startup, and again inside each worker runspace per request.
#  Functions read/write shared state through $script:G (set by the caller).
# --------------------------------------------------------------------------- #
$Lib = {
  Add-Type -AssemblyName System.Web.Extensions
  $script:JS = New-Object System.Web.Script.Serialization.JavaScriptSerializer
  $script:JS.MaxJsonLength = 20971520

  # ----------------------------------------------------------------------- #
  #  state
  # ----------------------------------------------------------------------- #
  function Read-JsonFile($path) {
    $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    return $script:JS.DeserializeObject($raw)
  }

  function Load-State {
    $path = if (Test-Path $script:G.StatePath) { $script:G.StatePath } else { $script:G.DefaultPath }
    return Read-JsonFile $path
  }

  function Save-State {
    $json = $script:JS.Serialize($script:G.State)
    $tmp = "$($script:G.StatePath).tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force -LiteralPath $tmp -Destination $script:G.StatePath
  }

  function State-Json {
    [System.Threading.Monitor]::Enter($script:G.Lock)
    try { return $script:JS.Serialize($script:G.State) }
    finally { [System.Threading.Monitor]::Exit($script:G.Lock) }
  }

  # NOTE: build new nodes as plain @{} hashtables. A New-Object Dictionary that is
  # then filled via PowerShell's indexer gets an ETS wrapper that JavaScriptSerializer
  # chokes on ("circular reference ... PSParameterizedProperty").
  function New-Dict { return @{} }

  function Get-Xmas {
    if (-not $script:G.State.ContainsKey("christmas")) {
      $script:G.State["christmas"] = @{ activities = @{}; results = @(); items = @(); onair = $null }
    }
    return $script:G.State["christmas"]
  }

  # Christmas has ONE roster/prize list (pool key "stars"). Fold every other
  # activity (the old "charity") into it: roster merged by StudentID (pool entry
  # wins), prizes appended by id, every result re-tagged. Mirrors server.py.
  function Merge-XmasActivities($cx) {
    if (-not $cx -or -not ($cx -is [System.Collections.IDictionary])) { return 0 }
    $acts = $cx["activities"]
    if (-not $acts) { return 0 }
    $extra = @()
    foreach ($k in @($acts.Keys)) { if ([string]$k -cne "stars") { $extra += [string]$k } }
    $needRes = $false
    foreach ($r in @($cx["results"])) { if ($r -and [string]$r["activity"] -cne "stars") { $needRes = $true } }
    if ($extra.Count -eq 0 -and -not $needRes) { return 0 }
    $pool = $acts["stars"]
    if (-not $pool) { $pool = New-Dict; $pool["roster"] = @(); $pool["prizes"] = @(); $acts["stars"] = $pool }
    # plain foreach, never a pipeline: pipelines wrap items in PSObjects that
    # JavaScriptSerializer then cannot save (see deleteEvent).
    $roster = New-Object System.Collections.ArrayList
    $prizes = New-Object System.Collections.ArrayList
    foreach ($p in @($pool["roster"])) { if ($p) { [void]$roster.Add($p) } }
    foreach ($p in @($pool["prizes"])) { if ($p) { [void]$prizes.Add($p) } }
    $nums = New-Object 'System.Collections.Generic.HashSet[string]'
    $pids = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($p in $roster) { [void]$nums.Add(([string]$p["number"]).Trim()) }
    foreach ($p in $prizes) { [void]$pids.Add([string]$p["id"]) }
    foreach ($k in $extra) {
      $old = $acts[$k]
      if ($old) {
        foreach ($p in @($old["roster"])) {
          if (-not $p) { continue }
          $n = ([string]$p["number"]).Trim()
          if ($n -and $nums.Add($n)) { [void]$roster.Add($p) }
        }
        foreach ($p in @($old["prizes"])) {
          if (-not $p) { continue }
          if ($pids.Add([string]$p["id"])) { [void]$prizes.Add($p) }
        }
      }
      [void]$acts.Remove($k)
    }
    $pool["roster"] = $roster.ToArray()
    $pool["prizes"] = $prizes.ToArray()
    foreach ($r in @($cx["results"])) { if ($r) { $r["activity"] = "stars" } }
    $cx["onair"] = $null
    return 1
  }

  # profile key set / seed path for a product (settings.app)
  function Get-AppProfileKeys([string]$app) {
    if ($app -eq "christmas") { return $script:G.ChristmasProfileKeys }
    if ($app -eq "general") { return $script:G.GeneralProfileKeys }
    return $script:G.SportsProfileKeys
  }
  function Get-AppDefaultPath([string]$app) {
    if ($app -eq "christmas") { return $script:G.DefaultChristmasPath }
    if ($app -eq "general") { return $script:G.DefaultGeneralPath }
    return $script:G.DefaultPath
  }

  # ---- second CG channel (State.l3) -------------------------------------- #
  # Seed profile for the L3 channel, read from data/state.default.l3.json.
  # All Thai strings live in that data file -- this script stays ASCII-only.
  function New-L3Seed {
    $seed = Read-JsonFile $script:G.DefaultL3Path
    if (-not $seed["settings"]) { $seed["settings"] = New-Dict }
    if (-not $seed["items"])    { $seed["items"] = @() }
    if (-not $seed["onair"])    { $seed["onair"] = New-Dict }
    foreach ($slot in $script:G.L3Slots) {
      if (-not $seed["onair"][$slot]) {
        $d = New-Dict; $d["visible"] = $false
        $seed["onair"][$slot] = $d
      }
    }
    return $seed
  }

  # The L3 state blob, created on demand. Call under the $G.Lock.
  function Get-L3 {
    $l3 = $script:G.State["l3"]
    if (-not $l3) {
      $l3 = New-L3Seed
      $script:G.State["l3"] = $l3
    }
    if (-not $l3["settings"]) { $l3["settings"] = New-Dict }
    if (-not $l3["items"])    { $l3["items"] = @() }
    if (-not $l3["onair"])    { $l3["onair"] = New-Dict }
    return $l3
  }

  # Put a graphic into an L3 slot + enforce the full<->lower rule.
  # Shared by l3Show and l3Air.
  function Set-L3Slot($l3, $slot, $type, $itemId, $fields, $style, $until) {
    $d = New-Dict
    $d["type"] = $type
    $d["itemId"] = $itemId
    $d["fields"] = if ($fields) { $fields } else { New-Dict }
    $d["style"]  = if ($style)  { $style }  else { New-Dict }
    $d["until"]  = if ($until)  { $until }  else { 0 }
    $d["visible"] = $true
    $l3["onair"][$slot] = $d
    # main graphics (full/lower) show one at a time -- top/ticker/bug untouched
    if ($script:G.L3MainSlots -contains $slot) {
      foreach ($k in @($l3["onair"].Keys)) {
        if (($script:G.L3MainSlots -contains $k) -and $k -ne $slot -and $l3["onair"][$k]) {
          $l3["onair"][$k]["visible"] = $false
        }
      }
    }
  }

  # unique id: timestamp(ms) + counter, so a burst of calls in the same ms
  # (e.g. importing many CSV rows) never collides. Monitor is re-entrant, so
  # calling this from inside a locked mutation is fine.
  function New-Id([string]$prefix = "e") {
    [System.Threading.Monitor]::Enter($script:G.Lock)
    try {
      $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
      if ($now -eq $script:G.IdLast) { $script:G.IdSeq = [int]$script:G.IdSeq + 1 }
      else { $script:G.IdLast = $now; $script:G.IdSeq = 0 }
      return "${prefix}_${now}_$($script:G.IdSeq)"
    } finally { [System.Threading.Monitor]::Exit($script:G.Lock) }
  }

  # self-heal duplicate/empty event ids on load (keeps the first, renames the rest)
  function Dedupe-EventIds {
    $seen = @{}
    $changed = 0
    foreach ($ev in @($script:G.State["events"])) {
      $id = [string]$ev["id"]
      if ($id -and -not $seen.ContainsKey($id)) { $seen[$id] = $true; continue }
      $new = New-Id "e"
      while ($seen.ContainsKey($new)) { $new = New-Id "e" }
      $ev["id"] = $new
      $seen[$new] = $true
      $changed++
    }
    return $changed
  }

  # migrate on load: dedupe ids + move legacy single "football" -> "sports" list
  #                  + rename the old "football" sport -> "futsal"
  function Migrate-State {
    $changed = 0
    if ($script:G.State["events"]) { $changed += (Dedupe-EventIds) }
    # default mode (every pre-existing state = house/colour mode)
    $st = $script:G.State["settings"]
    if ($st -and -not $st.ContainsKey("mode")) { $st["mode"] = "house"; $changed++ }
    # default product (every pre-existing state = the sports product)
    if ($st -and -not $st.ContainsKey("app")) { $st["app"] = "sports"; $changed++ }
    if ($st -and [string]$st["app"] -ne "christmas" -and $script:G.State.ContainsKey("christmas")) {
      if (-not $script:G.State["parkedApp"]) { $script:G.State["parkedApp"] = @{} }
      $parked = $script:G.State["parkedApp"]
      if (-not $parked["christmas"]) {
        $parked["christmas"] = @{ settings = @{ theme = "default"; animMs = 450 }; onair = @{} }
      }
      $parked["christmas"]["christmas"] = $script:G.State["christmas"]
      $parked["christmas"]["christmas"]["onair"] = $null
      [void]$script:G.State.Remove("christmas")
      $changed++
    }
    $changed += (Merge-XmasActivities $script:G.State["christmas"])
    $pa = $script:G.State["parkedApp"]
    if ($pa -and $pa["christmas"]) { $changed += (Merge-XmasActivities $pa["christmas"]["christmas"]) }
    # This file must stay ASCII-only (see CLAUDE.md), so the Thai sport names are
    # built from Unicode code points:  0E1F 0E38 0E15 0E0B 0E2D 0E25 = "futsal" in Thai,
    #                                  0E1F 0E38 0E15 0E1A 0E2D 0E25 = "football" in Thai.
    $futsalTh   = -join [char[]](0x0E1F,0x0E38,0x0E15,0x0E0B,0x0E2D,0x0E25)
    $footballTh = -join [char[]](0x0E1F,0x0E38,0x0E15,0x0E1A,0x0E2D,0x0E25)
    if ($script:G.State.ContainsKey("football") -and -not $script:G.State.ContainsKey("sports")) {
      $fb = $script:G.State["football"]
      $sp = New-Dict
      $sp["key"] = "futsal"; $sp["name"] = $futsalTh; $sp["icon"] = ""
      $sp["points"]  = if ($fb -and $fb["points"])  { $fb["points"] }  else { @{ win = 3; draw = 1; loss = 0 } }
      $sp["matches"] = if ($fb -and $fb["matches"]) { $fb["matches"] } else { @() }
      $script:G.State["sports"] = @($sp)
      [void]$script:G.State.Remove("football")
      Write-Host "  [migrate] football -> sports"
      $changed++
    }
    # rename legacy sport football -> futsal + force the Thai display name
    # (name fixed independently of key: a state already moved by an older server.ps1
    #  build has key=futsal/name=Futsal and would otherwise never be repaired)
    if ($script:G.State["sports"]) {
      foreach ($sp in @($script:G.State["sports"])) {
        if (-not $sp) { continue }
        if ([string]$sp["key"] -eq "football") {
          $sp["key"] = "futsal"
          Write-Host "  [migrate] football -> futsal"
          $changed++
        }
        if ([string]$sp["key"] -eq "futsal" -and
            @("Futsal", "Football", "futsal", "", $footballTh) -contains [string]$sp["name"]) {
          $sp["name"] = $futsalTh
          $changed++
        }
      }
    }
    if ($script:G.State["onair"]) {
      foreach ($k in @($script:G.State["onair"].Keys)) {
        $conf = $script:G.State["onair"][$k]
        if ($conf -and [string]$conf["sport"] -eq "football") { $conf["sport"] = "futsal"; $changed++ }
      }
    }
    # Second CG channel (Lower Third / Bar) -- purely additive. Nothing of the
    # existing products is moved or removed; importing the old "general" presets
    # is a button the user presses on /cg, never automatic.
    if (-not $script:G.State["l3"]) {
      $script:G.State["l3"] = New-L3Seed
      Write-Host "  [migrate] added second CG channel (l3)"
      $changed++
    }
    if ($changed -gt 0) { Save-State }
  }

  # ----------------------------------------------------------------------- #
  #  commands
  # ----------------------------------------------------------------------- #
  function Apply-Command($cmd) {
    [System.Threading.Monitor]::Enter($script:G.Lock)
    try {
      $action = [string]$cmd["action"]
      if ($action.StartsWith("xmas") -and [string]$script:G.State["settings"]["app"] -ne "christmas") {
        throw "select Christmas product first"
      }
      # One shared pool: any activity a (cached/old) client sends lands in it.
      if ($action.StartsWith("xmas") -and $action -ne "xmasAir" -and $cmd.ContainsKey("activity")) { $cmd["activity"] = "stars" }
      $onair  = $script:G.State["onair"]

      switch ($action) {
        "show" {
          $slot = [string]$cmd["slot"]
          $d = New-Dict
          $d["template"] = $cmd["template"]; $d["eventId"] = $cmd["eventId"]; $d["sport"] = $cmd["sport"]; $d["visible"] = $true
          # general product: Lower Third text rides here (sports templates ignore it)
          $d["line1"] = $cmd["line1"]; $d["line2"] = $cmd["line2"]
          $onair[$slot] = $d
          # main graphics (lower/full) show one at a time; 'bug' (score bug) is an independent
          # persistent slot (hideAll still clears everything)
          if ($slot -eq "lower" -or $slot -eq "full") {
            foreach ($k in @($onair.Keys)) {
              if (($k -eq "lower" -or $k -eq "full") -and $k -ne $slot) { $onair[$k]["visible"] = $false }
            }
          }
        }
        "hide" {
          $slot = [string]$cmd["slot"]
          if ($onair.ContainsKey($slot)) { $onair[$slot]["visible"] = $false }
        }
        "hideMain" {
          # hide only the main graphics (lower/full) - the score bug stays up
          foreach ($k in @("lower", "full")) { if ($onair.ContainsKey($k)) { $onair[$k]["visible"] = $false } }
        }
        "hideAll" {
          foreach ($k in @($onair.Keys)) { $onair[$k]["visible"] = $false }
        }
        "setResults" {
          $script:G.State["results"][[string]$cmd["eventId"]] = $cmd["results"]
        }
        "upsertEvent" {
          $ev = $cmd["event"]
          if (-not $ev["id"]) { $ev["id"] = New-Id "e" }
          $events = [System.Collections.ArrayList]@($script:G.State["events"])
          $idx = -1
          for ($i = 0; $i -lt $events.Count; $i++) {
            if ([string]$events[$i]["id"] -eq [string]$ev["id"]) { $idx = $i; break }
          }
          if ($idx -ge 0) { $events[$idx] = $ev } else { [void]$events.Add($ev) }
          $script:G.State["events"] = $events.ToArray()
        }
        "deleteEvent" {
          $eid = [string]$cmd["eventId"]
          # NOTE: filter with foreach, not "| Where-Object" - the pipeline re-wraps each
          # dict in a PSObject and JavaScriptSerializer then chokes on it
          # ("circular reference ... PSParameterizedProperty"). Same reason upsertEvent
          # rebuilds via ArrayList.ToArray().
          $kept = [System.Collections.ArrayList]@()
          foreach ($e in @($script:G.State["events"])) {
            if ([string]$e["id"] -ne $eid) { [void]$kept.Add($e) }
          }
          $script:G.State["events"] = $kept.ToArray()
          if ($script:G.State["results"].ContainsKey($eid)) { [void]$script:G.State["results"].Remove($eid) }
          foreach ($k in @($onair.Keys)) {
            if ([string]$onair[$k]["eventId"] -eq $eid) { $onair[$k]["eventId"] = $null; $onair[$k]["visible"] = $false }
          }
        }
        "setTally" { $script:G.State["tally"] = $cmd["tally"] }
        "addEventPointsToTally" {
          $eid = [string]$cmd["eventId"]
          $pts = $script:G.State["settings"]["points"]
          $tally = $script:G.State["tally"]
          if ($script:G.State["results"].ContainsKey($eid)) {
            foreach ($r in $script:G.State["results"][$eid]) {
              $rk = [string]$r["rank"]; $hs = [string]$r["house"]
              if ($tally.ContainsKey($hs) -and $pts.ContainsKey($rk)) {
                $tally[$hs] = [int]$tally[$hs] + [int]$pts[$rk]
              }
            }
          }
        }
        "setSettings" {
          $ns = $cmd["settings"]
          # snapshot logos the active settings reference BEFORE the update, so removing a
          # school / swapping a logo lets the now-orphaned upload file be deleted
          $gcCand = $null
          if ($ns.ContainsKey("schools") -or $ns.ContainsKey("logo") -or $ns.ContainsKey("houseLogos")) {
            $gcCand = Get-SettingsUploadNames $script:G.State["settings"]
          }
          $s = $script:G.State["settings"]
          foreach ($p in $ns.Keys) { $s[$p] = $ns[$p] }
          if ($gcCand) { Invoke-GcUploads $gcCand }
        }
        "setSport" {
          $sp = $cmd["sport"]
          $sports = [System.Collections.ArrayList]@($script:G.State["sports"])
          $idx = -1
          for ($i = 0; $i -lt $sports.Count; $i++) {
            if ([string]$sports[$i]["key"] -eq [string]$sp["key"]) { $idx = $i; break }
          }
          if ($idx -ge 0) { $sports[$idx] = $sp } else { [void]$sports.Add($sp) }
          $script:G.State["sports"] = $sports.ToArray()
        }
        "deleteSport" {
          $key = [string]$cmd["key"]
          # foreach, not "| Where-Object" - see the note in deleteEvent
          $kept = [System.Collections.ArrayList]@()
          foreach ($s in @($script:G.State["sports"])) {
            if ([string]$s["key"] -ne $key) { [void]$kept.Add($s) }
          }
          $script:G.State["sports"] = $kept.ToArray()
        }
        "resetState" {
          # reset only the active product + mode - keep settings.app always, and (sports
          # only) settings.mode + parked. parkedApp is never touched.
          $app  = [string]$script:G.State["settings"]["app"];  if (-not $app)  { $app  = "sports" }
          $mode = [string]$script:G.State["settings"]["mode"]; if (-not $mode) { $mode = "house" }
          $keys = Get-AppProfileKeys $app
          $parked    = $script:G.State["parked"]
          $parkedApp = $script:G.State["parkedApp"]
          $gcCand = Get-SettingsUploadNames $script:G.State["settings"]
          $seedPath = if ($app -eq "christmas") { $script:G.DefaultChristmasPath }
                      elseif ($app -eq "general") { $script:G.DefaultGeneralPath }
                      elseif ($mode -eq "school") { $script:G.DefaultSchoolPath }
                      else { $script:G.DefaultPath }
          $seed = Read-JsonFile $seedPath
          foreach ($k in $script:G.AllProfileKeys) {
            if ($script:G.State.ContainsKey($k)) { [void]$script:G.State.Remove($k) }
          }
          foreach ($k in $keys) {
            if ($seed.ContainsKey($k)) { $script:G.State[$k] = $seed[$k] }
          }
          $script:G.State["settings"]["app"] = $app
          if ($app -eq "sports") {
            $script:G.State["settings"]["mode"] = $mode
            if ($parked) { $script:G.State["parked"] = $parked }
          }
          if ($parkedApp) { $script:G.State["parkedApp"] = $parkedApp }
          Invoke-GcUploads $gcCand
        }
        "setApp" {
          $newApp = [string]$cmd["app"]
          if ($script:G.Apps -notcontains $newApp) { throw "bad app: $newApp" }
          $oldApp = [string]$script:G.State["settings"]["app"]; if (-not $oldApp) { $oldApp = "sports" }
          if ($newApp -ne $oldApp) {
            if (-not $script:G.State.ContainsKey("parkedApp")) { $script:G.State["parkedApp"] = New-Dict }
            $parkedApp = $script:G.State["parkedApp"]
            # snapshot current product (deep copy via serialize round-trip; drop settings.app)
            $snapKeys = @{}
            foreach ($k in (Get-AppProfileKeys $oldApp)) {
              if ($script:G.State.ContainsKey($k)) { $snapKeys[$k] = $script:G.State[$k] }
            }
            $snap = $script:JS.DeserializeObject($script:JS.Serialize($snapKeys))
            if ($snap["settings"] -and $snap["settings"].ContainsKey("app")) { [void]$snap["settings"].Remove("app") }
            $parkedApp[$oldApp] = $snap
            # incoming product: from parkedApp if present, else seed from that product's default
            if ($parkedApp.ContainsKey($newApp)) {
              $incoming = $parkedApp[$newApp]
              [void]$parkedApp.Remove($newApp)
            } else {
              $seed = Read-JsonFile (Get-AppDefaultPath $newApp)
              $incoming = @{}
              foreach ($k in (Get-AppProfileKeys $newApp)) { if ($seed.ContainsKey($k)) { $incoming[$k] = $seed[$k] } }
            }
            foreach ($k in $script:G.AllProfileKeys) {
              if ($script:G.State.ContainsKey($k)) { [void]$script:G.State.Remove($k) }
            }
            foreach ($k in $incoming.Keys) { $script:G.State[$k] = $incoming[$k] }
            $script:G.State["settings"]["app"] = $newApp
            # hide every on-air slot so a stale graphic can't linger after a product switch
            $oa = $script:G.State["onair"]
            if ($oa) { foreach ($sk in @($oa.Keys)) { if ($oa[$sk]) { $oa[$sk]["visible"] = $false } } }
            if ($newApp -eq "christmas") { $script:G.State["christmas"]["onair"] = $null }
          }
        }
        "setLowers" { $script:G.State["lowers"] = $cmd["lowers"] }
        "setMode" {
          $newMode = [string]$cmd["mode"]
          if ($newMode -ne "house" -and $newMode -ne "school") { throw "bad mode: $newMode" }
          $oldMode = [string]$script:G.State["settings"]["mode"]; if (-not $oldMode) { $oldMode = "house" }
          $keepApp = [string]$script:G.State["settings"]["app"]; if (-not $keepApp) { $keepApp = "sports" }
          if ($newMode -ne $oldMode) {
            if (-not $script:G.State.ContainsKey("parked")) { $script:G.State["parked"] = New-Dict }
            $parked = $script:G.State["parked"]
            # snapshot current profile (deep copy via serialize round-trip; drop settings.mode)
            $snapKeys = @{}
            foreach ($k in $script:G.ProfileKeys) {
              if ($script:G.State.ContainsKey($k)) { $snapKeys[$k] = $script:G.State[$k] }
            }
            $snap = $script:JS.DeserializeObject($script:JS.Serialize($snapKeys))
            if ($snap["settings"] -and $snap["settings"].ContainsKey("mode")) { [void]$snap["settings"].Remove("mode") }
            $parked[$oldMode] = $snap
            # incoming profile: from parked if present, else seed from the mode default
            if ($parked.ContainsKey($newMode)) {
              $incoming = $parked[$newMode]
              [void]$parked.Remove($newMode)
            } else {
              $seedPath = if ($newMode -eq "school") { $script:G.DefaultSchoolPath } else { $script:G.DefaultPath }
              $seed = Read-JsonFile $seedPath
              $incoming = @{}
              foreach ($k in $script:G.ProfileKeys) { if ($seed.ContainsKey($k)) { $incoming[$k] = $seed[$k] } }
            }
            foreach ($k in $script:G.ProfileKeys) {
              if ($incoming.ContainsKey($k)) { $script:G.State[$k] = $incoming[$k] }
              elseif ($script:G.State.ContainsKey($k)) { [void]$script:G.State.Remove($k) }
            }
            $script:G.State["settings"]["mode"] = $newMode
            $script:G.State["settings"]["app"] = $keepApp
            # hide every on-air slot so a stale graphic can't linger after a mode switch
            $oa = $script:G.State["onair"]
            if ($oa) { foreach ($sk in @($oa.Keys)) { if ($oa[$sk]) { $oa[$sk]["visible"] = $false } } }
          }
        }
        # ---- second CG channel (l3) -- custom Lower Third / Bar ------------
        # Fully independent of the sports/general products: its own onair, its
        # own settings, its own control page.
        "l3Show" {
          $slot = [string]$cmd["slot"]
          if ($script:G.L3Slots -notcontains $slot) { throw "bad l3 slot: $slot" }
          Set-L3Slot (Get-L3) $slot $cmd["type"] $cmd["itemId"] $cmd["fields"] $cmd["style"] $cmd["until"]
        }
        "l3Air" {
          # Air a library item by id or by 1-based position. For callers that
          # cannot parse JSON (the OBS hotkey script): the server assembles the
          # on-air conf from the item itself, so the caller needs to know nothing
          # about the item's shape.
          $l3 = Get-L3
          $items = @()
          foreach ($x in @($l3["items"])) { if ($x) { $items += $x } }
          $found = $null
          if ($cmd["itemId"]) {
            $wantId = [string]$cmd["itemId"]
            foreach ($x in $items) { if ([string]$x["id"] -eq $wantId) { $found = $x; break } }
          } elseif ($null -ne $cmd["index"]) {
            $i = [int]$cmd["index"]
            if ($i -ge 1 -and $i -le $items.Count) { $found = $items[$i - 1] }
          }
          if (-not $found) { throw "l3 item not found" }
          $slot = [string]$found["slot"]
          if ($script:G.L3Slots -notcontains $slot) { throw "l3 item has no valid slot" }
          $until = 0
          $sec = 0.0
          try { $sec = [double]$found["auto"] } catch { $sec = 0.0 }
          if ($sec -gt 0) {
            $until = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + [long]($sec * 1000))
          }
          Set-L3Slot $l3 $slot $found["type"] $found["id"] $found["fields"] $found["style"] $until
        }
        "l3Hide" {
          $slot = [string]$cmd["slot"]
          if ($script:G.L3Slots -notcontains $slot) { throw "bad l3 slot: $slot" }
          $l3 = Get-L3
          if ($l3["onair"][$slot]) { $l3["onair"][$slot]["visible"] = $false }
        }
        "l3HideAll" {
          # keep = slots that stay up (e.g. @("ticker","bug")); absent = hide all
          $keep = @()
          if ($cmd["keep"]) { $keep = @($cmd["keep"] | ForEach-Object { [string]$_ }) }
          $l3 = Get-L3
          foreach ($k in @($l3["onair"].Keys)) {
            if (($keep -notcontains $k) -and $l3["onair"][$k]) { $l3["onair"][$k]["visible"] = $false }
          }
        }
        "l3SetItems" {
          # L3 item library (whole-list replace, like setLowers)
          $l3 = Get-L3
          $cand = Get-L3UploadNames $script:G.State
          $items = $cmd["items"]
          $l3["items"] = if ($items) { $items } else { @() }
          Invoke-GcUploads $cand
        }
        "l3SetSettings" {
          $new = $cmd["settings"]
          $l3 = Get-L3
          $cand = New-Object 'System.Collections.Generic.HashSet[string]'
          if ($new -and $new.ContainsKey("logo")) { $cand = Get-L3UploadNames $script:G.State }
          if ($new) { foreach ($k in @($new.Keys)) { $l3["settings"][$k] = $new[$k] } }
          Invoke-GcUploads $cand
        }
        "l3Reset" {
          # resets the L3 channel only -- sports / general / parked / parkedApp untouched
          $cand = Get-L3UploadNames $script:G.State
          $script:G.State["l3"] = New-L3Seed
          Invoke-GcUploads $cand
        }
        "xmasSetActivity" {
          $x = Get-Xmas
          $key = [string]$cmd["activity"]
          if ($key -ne "stars" -and $key -ne "charity") { throw "bad activity" }
          $old = $x["activities"][$key]
          if (-not $old) { $old = @{ roster = @(); prizes = @() } }
          if ($cmd["replaceRoster"]) {
            foreach ($r in @($x["results"])) { if ($r["activity"] -eq $key) { throw "cannot replace a roster with saved results" } }
            $old["roster"] = $cmd["roster"]
          }
          if ($cmd["replacePrizes"]) { $old["prizes"] = $cmd["prizes"] }
          $seen = @{}
          foreach ($p in @($old["roster"])) {
            $num = [string]$p["number"]
            if (-not $num.Trim() -or $seen.ContainsKey($num.Trim())) { throw "numbers must be nonempty and unique" }
            $seen[$num.Trim()] = $true
          }
          $x["activities"][$key] = $old
        }
        "xmasChangePerson" {
          $x = Get-Xmas
          $key = [string]$cmd["activity"]
          if ($key -ne "stars" -and $key -ne "charity") { throw "bad activity" }
          $act = $x["activities"][$key]
          if (-not $act) { $act = @{ roster = @(); prizes = @() }; $x["activities"][$key] = $act }
          $roster = [System.Collections.ArrayList]@($act["roster"])
          $operation = [string]$cmd["operation"]
          $oldNumber = ([string]$cmd["originalNumber"]).Trim()
          $index = -1
          for ($i = 0; $i -lt $roster.Count; $i++) { if (([string]$roster[$i]["number"]).Trim() -ceq $oldNumber) { $index = $i; break } }
          if ($operation -cnotin @("add","edit","delete") -or ($operation -ne "add" -and $index -lt 0)) { throw "participant not found" }
          if ($operation -eq "delete") { $roster.RemoveAt($index) }
          else {
            $person = $cmd["person"]
            $number = ([string]$person["number"]).Trim()
            if (-not $number) { throw "incomplete participant" }
            foreach ($field in @("first","last")) { if (-not ([string]$person[$field]).Trim()) { throw "incomplete participant" } }
            for ($i = 0; $i -lt $roster.Count; $i++) { if ($i -ne $index -and ([string]$roster[$i]["number"]).Trim() -ceq $number) { throw "duplicate participant number" } }
            $entry = @{ number=$number; title=([string]$person["title"]).Trim(); first=([string]$person["first"]).Trim(); last=([string]$person["last"]).Trim(); grade=([string]$person["grade"]).Trim(); room=([string]$person["room"]).Trim() }
            if ($operation -eq "add") { [void]$roster.Add($entry) } else { $roster[$index] = $entry }
          }
          $act["roster"] = $roster.ToArray()
        }
        "xmasSaveResult" {
          $x = Get-Xmas
          if ($cmd["requestId"]) {
            foreach ($prior in @($x["results"])) {
              if ([string]$prior["requestId"] -eq [string]$cmd["requestId"]) { return }
            }
          }
          $key = [string]$cmd["activity"]
          $act = $x["activities"][$key]
          if (-not $act) { throw "activity not found" }
          $person = $null; $prize = $null; $existing = $null
          foreach ($p in @($act["roster"])) { if (([string]$p["number"]).Trim() -ceq ([string]$cmd["number"]).Trim()) { $person = $p; break } }
          foreach ($p in @($act["prizes"])) { if ([string]$p["id"] -eq [string]$cmd["prizeId"]) { $prize = $p; break } }
          $original = $person
          if ($cmd.ContainsKey("person")) {
            $number = ([string]$cmd["number"]).Trim()
            $draft = $cmd["person"]
            if (-not $number -or $draft -isnot [System.Collections.IDictionary]) { throw "invalid participant" }
            $expected = $cmd["originalPerson"]
            if (($null -eq $original) -ne ($null -eq $expected)) { throw "participant changed" }
            $person = @{ number = $number }
            foreach ($field in @("title","first","last","grade","room")) {
              if ($original -and ($expected -isnot [System.Collections.IDictionary] -or [string]$original[$field] -cne [string]$expected[$field])) { throw "participant changed" }
              $value = $draft[$field]
              if ($null -ne $value -and $value -isnot [string]) { throw "incomplete participant" }
              $value = ([string]$value).Trim()
              if (($field -eq "first" -or $field -eq "last") -and -not $value) { throw "incomplete participant" }
              $person[$field] = $value
            }
          }
          if (-not $person -or -not $prize) { throw "person or prize not found" }
          $list = [System.Collections.ArrayList]@($x["results"])
          $index = -1; $used = 0
          for ($i = 0; $i -lt $list.Count; $i++) {
            $r = $list[$i]
            if ($cmd["id"] -and [string]$r["id"] -eq [string]$cmd["id"]) { $index = $i }
            elseif ($r["activity"] -eq $key -and [string]$r["prizeId"] -eq [string]$prize["id"]) { $used++ }
          }
          if ($cmd["id"] -and ($index -lt 0 -or $list[$index]["activity"] -ne $key)) { throw "result changed" }
          if ($used -ge [int]$prize["quantity"]) { throw "prize quantity exhausted" }
          $id = if ($index -ge 0) { [string]$list[$index]["id"] } else { New-Id "x" }
          $entry = @{ id = $id; activity = $key; number = [string]$person["number"]; person = $person; prizeId = $prize["id"]; prize = $prize; requestId = $cmd["requestId"]; savedAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
          if ($cmd.ContainsKey("person")) {
            $roster = [System.Collections.ArrayList]@($act["roster"])
            if ($null -eq $original) { [void]$roster.Add($person) }
            else { $roster[$roster.IndexOf($original)] = $person }
            $act["roster"] = $roster.ToArray()
          }
          if ($index -ge 0 -and $list[$index]["airedAt"]) { $entry["airedAt"] = $list[$index]["airedAt"] }
          if ($index -ge 0) { $list[$index] = $entry } else { [void]$list.Add($entry) }
          $x["results"] = $list.ToArray()
        }
        "xmasDeleteResult" {
          $x = Get-Xmas
          # foreach, not "| Where-Object" - see the note in deleteEvent. The pipeline
          # wrapped results in PSObjects and every later state read/save failed.
          $rid = [string]$cmd["id"]
          $kept = [System.Collections.ArrayList]@()
          foreach ($r in @($x["results"])) { if ([string]$r["id"] -ne $rid) { [void]$kept.Add($r) } }
          $x["results"] = $kept.ToArray()
        }
        "xmasChangeItem" {
          $x = Get-Xmas
          $items = [System.Collections.ArrayList]@($x["items"])
          $op = [string]$cmd["operation"]
          $id = [string]$cmd["id"]
          $index = -1
          for ($i = 0; $i -lt $items.Count; $i++) {
            if ($items[$i]["id"] -ceq $id) { $index = $i; break }
          }
          if ($op -cnotin @("add","edit","delete") -or ($op -ne "add" -and $index -lt 0)) { throw "item not found" }
          if ($op -eq "delete") { $items.RemoveAt($index) }
          else {
            $title = ([string]$cmd["title"]).Trim()
            if (-not $title -or $cmd["type"] -cnotin @("host","show","schedule")) { throw "invalid item" }
            if ($op -eq "add") { $id = New-Id "i" }
            $item = @{ id=$id; type=$cmd["type"]; title=$title; subtitle=[string]$cmd["subtitle"] }
            if ($op -eq "add") { [void]$items.Add($item) } else { $items[$index] = $item }
          }
          $x["items"] = $items.ToArray()
          $on = $x["onair"]
          if ($op -ne "add" -and $on -and $on["kind"] -eq "item" -and $on["data"]["id"] -ceq $id) {
            if ($op -eq "delete") { $x["onair"] = $null } else { $on["data"] = $item.Clone() }
          }
        }
        "xmasSetItems" { (Get-Xmas)["items"] = $cmd["items"] }
        "xmasSetSettings" {
          $ms = [int]$cmd["animMs"]
          if ($ms -lt 0 -or $ms -gt 2000) { throw "animMs must be 0..2000" }
          $x = Get-Xmas
          if (-not $x["settings"]) { $x["settings"] = @{} }
          $x["settings"]["animMs"] = $ms
        }
        "xmasAir" {
          $x = Get-Xmas
          $kind = [string]$cmd["kind"]
          if ($kind -eq "winner") {
            $found = $null
            foreach ($r in @($x["results"])) { if ([string]$r["id"] -eq [string]$cmd["id"]) { $found = $r; break } }
            if (-not $found) { throw "result not found" }
            $x["onair"] = @{ kind = $kind; data = $script:JS.DeserializeObject($script:JS.Serialize($found)) }
            $found["airedAt"] = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
          } elseif ($kind -eq "table") {
            $filter = [string]$cmd["activity"]; if (-not $filter) { $filter = "all" }
            if (@("all", "stars", "charity") -notcontains $filter) { throw "bad filter" }
            $rows = [System.Collections.ArrayList]::new()
            foreach ($result in @($x["results"])) {
              if ($filter -eq "all" -or $result["activity"] -eq $filter) {
                [void]$rows.Add($script:JS.DeserializeObject($script:JS.Serialize($result)))
              }
            }
            $x["onair"] = @{ kind = $kind; data = $rows.ToArray(); page = [int]$cmd["page"]; activity = $filter }
          } elseif ($kind -eq "item") {
            $found = $null
            foreach ($i in @($x["items"])) { if ([string]$i["id"] -eq [string]$cmd["id"]) { $found = $i; break } }
            if (-not $found) { throw "item not found" }
            $x["onair"] = @{ kind = $kind; data = $script:JS.DeserializeObject($script:JS.Serialize($found)) }
          } else { throw "bad graphic kind" }
          $x["onair"]["cue"] = New-Id "air"
        }
        "xmasHide" { (Get-Xmas)["onair"] = $null }
        "replaceState" { $script:G.State = $cmd["state"] }
        default { throw "unknown action: $action" }
      }

      $script:G.Version = [int]$script:G.Version + 1
      Save-State
    } finally {
      [System.Threading.Monitor]::Exit($script:G.Lock)
    }
  }

  function Import-CsvText($kind, $text) {
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    $rows = @($text | ConvertFrom-Csv)

    if ($kind -ne "events") { throw "unknown import kind: $kind" }

    [System.Threading.Monitor]::Enter($script:G.Lock)
    try {
      $events = [System.Collections.ArrayList]@($script:G.State["events"])
      $seen = 0
      foreach ($row in $rows) {
        $title = ("" + $row.title).Trim()
        if (-not $title) { $title = ("" + $row.event).Trim() }
        if (-not $title) { continue }
        $seen++
        $lvl = ("" + $row.level).Trim()
        if (-not $lvl) { $lvl = ("" + $row.ageGroup).Trim() }
        if (-not $lvl) { $lvl = ("" + $row.age).Trim() }
        # same title is allowed when the level differs - key = title + level
        # (a row matching both is the existing event -> skip)
        $found = $null
        foreach ($e in $events) {
          $eLvl = ("" + $e["level"]).Trim()
          if (-not $eLvl) { $eLvl = ("" + $e["ageGroup"]).Trim() }
          if ((("" + $e["title"]).Trim() -ceq $title) -and ($eLvl -ceq $lvl)) { $found = $e; break }
        }
        if (-not $found) {
          $d = New-Dict
          $d["id"] = New-Id "e"
          $d["title"] = $title; $d["level"] = $lvl
          [void]$events.Add($d)
        }
      }
      $script:G.State["events"] = $events.ToArray()
      $script:G.Version = [int]$script:G.Version + 1
      Save-State
      return @{ events = $seen }
    } finally {
      [System.Threading.Monitor]::Exit($script:G.Lock)
    }
  }

  # accept a base64 image data URL -> write data/uploads/<id>.<ext> -> return /uploads/<file>
  # (file write only - no state lock; ASCII-only, no Thai on this path)
  function Save-Upload($dataUrl) {
    $s = ("" + $dataUrl).Trim()
    if ($s -notmatch '^data:(image/(png|jpe?g|webp|gif|svg\+xml));base64,(.+)$') { throw "unsupported image type" }
    $mime = $Matches[1].ToLower()
    try { $bytes = [Convert]::FromBase64String(($Matches[3] -replace '\s', '')) }
    catch { throw "bad base64 data" }
    if ($bytes.Length -gt 2097152) { throw "file too large (max 2MB)" }
    $ext = switch -regex ($mime) {
      'png$'    { '.png'; break }
      'jpe?g$'  { '.jpg'; break }
      'webp$'   { '.webp'; break }
      'gif$'    { '.gif'; break }
      'svg'     { '.svg'; break }
      default   { '.bin' }
    }
    $name = (New-Id "up") + $ext
    if (-not (Test-Path $script:G.UploadsDir)) { New-Item -ItemType Directory -Path $script:G.UploadsDir -Force | Out-Null }
    $tmp = Join-Path $script:G.UploadsDir ($name + ".tmp")
    [System.IO.File]::WriteAllBytes($tmp, $bytes)
    Move-Item -Force -LiteralPath $tmp -Destination (Join-Path $script:G.UploadsDir $name)
    return "/uploads/$name"
  }

  # --- uploads garbage-collect: delete logo files nothing references any more --- #
  function Get-UploadName($url) {
    $u = "" + $url
    if ($u.StartsWith("/uploads/")) {
      $n = ($u -split '[?#]', 2)[0]
      $n = $n.Substring($n.LastIndexOf('/') + 1).Trim()
      if ($n -and $n -notmatch '[\\/]' -and $n -ne '.' -and $n -ne '..') { return $n }
    }
    return $null
  }
  function Get-SettingsUploadNames($settings) {
    # NB: return ,$set  -> unary comma stops PowerShell unrolling the HashSet on return
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    if ($settings -isnot [System.Collections.IDictionary]) { return ,$set }
    $vals = New-Object System.Collections.ArrayList
    [void]$vals.Add($settings["logo"])
    $hl = $settings["houseLogos"]
    if ($hl -is [System.Collections.IDictionary]) { foreach ($v in $hl.Values) { [void]$vals.Add($v) } }
    if ($settings["schools"]) {
      foreach ($sc in @($settings["schools"])) {
        if ($sc -is [System.Collections.IDictionary]) { [void]$vals.Add($sc["logo"]) }
      }
    }
    foreach ($v in $vals) { $n = Get-UploadName $v; if ($n) { [void]$set.Add($n) } }
    return ,$set
  }
  function Add-ParkedUploadNames($set, $parked) {
    if ($parked -isnot [System.Collections.IDictionary]) { return }
    foreach ($prof in $parked.Values) {
      if ($prof -is [System.Collections.IDictionary]) {
        foreach ($n in (Get-SettingsUploadNames $prof["settings"])) { [void]$set.Add($n) }
      }
    }
  }
  # /uploads/ names referenced by one L3 item's fields (image / logo / logos[])
  function Add-FieldsUploadNames($set, $fields) {
    if ($fields -isnot [System.Collections.IDictionary]) { return }
    $vals = New-Object System.Collections.ArrayList
    [void]$vals.Add($fields["image"])
    [void]$vals.Add($fields["logo"])
    if ($fields["logos"]) { foreach ($v in @($fields["logos"])) { [void]$vals.Add($v) } }
    foreach ($v in $vals) { $n = Get-UploadName $v; if ($n) { [void]$set.Add($n) } }
  }
  # /uploads/ names the L3 channel references: settings.logo + items[].fields + onair[*].fields
  function Get-L3UploadNames($state) {
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    $l3 = $state["l3"]
    if ($l3 -isnot [System.Collections.IDictionary]) { return ,$set }
    if ($l3["settings"] -is [System.Collections.IDictionary]) {
      $n = Get-UploadName $l3["settings"]["logo"]
      if ($n) { [void]$set.Add($n) }
    }
    if ($l3["items"]) {
      foreach ($it in @($l3["items"])) {
        if ($it -is [System.Collections.IDictionary]) { Add-FieldsUploadNames $set $it["fields"] }
      }
    }
    if ($l3["onair"] -is [System.Collections.IDictionary]) {
      foreach ($conf in $l3["onair"].Values) {
        if ($conf -is [System.Collections.IDictionary]) { Add-FieldsUploadNames $set $conf["fields"] }
      }
    }
    return ,$set
  }
  function Get-ReferencedUploadNames {
    # active + parked modes (house/school) + parked products (parkedApp), incl. each
    # parked product's own nested parked modes, + the second CG channel (l3)
    $set = Get-SettingsUploadNames $script:G.State["settings"]
    Add-ParkedUploadNames $set $script:G.State["parked"]
    foreach ($n in (Get-L3UploadNames $script:G.State)) { [void]$set.Add($n) }
    $x = $script:G.State["christmas"]
    if ($x) {
      foreach ($act in $x["activities"].Values) {
        foreach ($prize in @($act["prizes"])) {
          $n = Get-UploadName $prize["image"]; if ($n) { [void]$set.Add($n) }
        }
      }
      foreach ($result in @($x["results"])) {
        $n = Get-UploadName $result["prize"]["image"]; if ($n) { [void]$set.Add($n) }
      }
      if ($x["onair"] -and $x["onair"]["kind"] -eq "winner") {
        $n = Get-UploadName $x["onair"]["data"]["prize"]["image"]; if ($n) { [void]$set.Add($n) }
      }
    }
    $parkedApp = $script:G.State["parkedApp"]
    if ($parkedApp -is [System.Collections.IDictionary]) {
      foreach ($appProf in $parkedApp.Values) {
        if ($appProf -is [System.Collections.IDictionary]) {
          foreach ($n in (Get-SettingsUploadNames $appProf["settings"])) { [void]$set.Add($n) }
          Add-ParkedUploadNames $set $appProf["parked"]
          $cx = $appProf["christmas"]
          if ($cx -and $cx["activities"]) {
            foreach ($act in $cx["activities"].Values) {
              foreach ($prize in @($act["prizes"])) {
                $n = Get-UploadName $prize["image"]; if ($n) { [void]$set.Add($n) }
              }
            }
            foreach ($result in @($cx["results"])) {
              $n = Get-UploadName $result["prize"]["image"]; if ($n) { [void]$set.Add($n) }
            }
          }
        }
      }
    }
    return ,$set
  }
  function Invoke-GcUploads($candidates) {
    if ($null -eq $candidates -or $candidates.Count -eq 0) { return }
    $still = Get-ReferencedUploadNames
    $baseDir = [System.IO.Path]::GetFullPath($script:G.UploadsDir)
    foreach ($n in @($candidates)) {
      if ($still.Contains($n)) { continue }
      $p = Join-Path $script:G.UploadsDir $n
      try {
        if ((Test-Path -LiteralPath $p -PathType Leaf) -and ([System.IO.Path]::GetFullPath($p)).StartsWith($baseDir)) {
          Remove-Item -LiteralPath $p -Force
          Write-Host ("  [uploads] removed unused logo: " + $n)
        }
      } catch {}
    }
  }

  # ----------------------------------------------------------------------- #
  #  HTTP helpers
  # ----------------------------------------------------------------------- #
  function Send-Bytes($ctx, [int]$code, [byte[]]$body, [string]$ctype) {
    $res = $ctx.Response
    $res.StatusCode = $code
    $res.ContentType = $ctype
    $res.ContentLength64 = $body.Length
    try { $res.Headers["Cache-Control"] = "no-store" } catch {}
    try { $res.Headers["Access-Control-Allow-Origin"] = "*" } catch {}
    $res.OutputStream.Write($body, 0, $body.Length)
    $res.OutputStream.Close()
  }

  function Send-Text($ctx, [int]$code, [string]$text, [string]$ctype = "text/plain; charset=utf-8") {
    Send-Bytes $ctx $code ([System.Text.Encoding]::UTF8.GetBytes($text)) $ctype
  }

  function Serve-File($ctx, $file) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Send-Text $ctx 404 "not found"; return }
    $ext = [System.IO.Path]::GetExtension($file).ToLower()
    $ctype = $script:G.CTypes[$ext]; if (-not $ctype) { $ctype = "application/octet-stream" }
    Send-Bytes $ctx 200 ([System.IO.File]::ReadAllBytes($file)) $ctype
  }

  function Serve-Static($ctx, $path) {
    $rel = $path.TrimStart('/') -replace '/', '\'
    $full = [System.IO.Path]::GetFullPath((Join-Path $script:G.Public $rel))
    if (-not $full.StartsWith($script:G.Public, [StringComparison]::OrdinalIgnoreCase)) { Send-Text $ctx 403 "forbidden"; return }
    Serve-File $ctx $full
  }

  function Test-Token($req) {
    if (-not $script:G.Token) { return $true }
    $t = $req.Headers["X-Token"]
    if (-not $t) { $t = $req.QueryString["token"] }
    return ($t -eq $script:G.Token)
  }

  function Read-Body($req) {
    $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
    try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
  }

  # RTMP relay (MediaMTX sidecar) - read-only status for the /control UI.
  # Video never touches this server; parse a few values from mediamtx.yml and
  # poll MediaMTX's localhost API for live status.
  function Relay-Info {
    $yml = Join-Path $script:G.Root "mediamtx.yml"
    if (-not (Test-Path $yml)) { return @{ configured = $false } }
    $txt = [System.IO.File]::ReadAllText($yml, [System.Text.Encoding]::UTF8)
    $port = 1935
    if ($txt -match '(?m)^\s*rtmpAddress:\s*\S*?:(\d+)') { $port = [int]$Matches[1] }
    $publicPort = $port
    if ($txt -match '(?m)^\s*#\s*cglive-public-rtmp-port:\s*(\d+)') { $publicPort = [int]$Matches[1] }
    # parse authInternalUsers: publish account + external (non-localhost) read account
    $pubUser = 'publish'; $pubPass = ''; $rdUser = ''; $rdPass = ''
    $sect = ''
    if ($txt -match '(?ms)^authInternalUsers:[ \t]*\r?\n(.*?)(?=^\S|\Z)') { $sect = $Matches[1] }
    $chunks = [regex]::Split($sect, '(?m)^[ \t]*-[ \t]*user:[ \t]*')
    foreach ($chunk in $chunks) {
      if ($chunk.Trim() -eq '') { continue }
      $name = ($chunk -split '\s', 2)[0].Trim()
      $cp = ''
      if ($chunk -match '(?m)^[ \t]*pass:[ \t]*([^\s#]*)') { $cp = $Matches[1] }
      $localhostOnly = $chunk.Contains('127.0.0.1')
      if ($chunk -match 'action:[ \t]*publish') { $pubUser = $name; $pubPass = $cp }
      elseif (($chunk -match 'action:[ \t]*read') -and -not $localhostOnly) { $rdUser = $name; $rdPass = $cp }
    }
    $dest = ''
    if ($txt -match '(?m)^\s*runOnAvailable:\s*.*\s(\S+)\s*$') { $dest = $Matches[1] }
    $pullKey = if ($rdUser) { "live?user={0}&pass={1}" -f $rdUser, $rdPass } else { 'live' }
    $info = @{
      configured     = $true
      running        = $false
      live           = $null
      ingestPort     = $port
      publicPort     = $publicPort
      publishUser    = $pubUser
      publishPass    = $pubPass
      publishKey     = ("live?user={0}&pass={1}" -f $pubUser, $pubPass)
      passIsDefault  = ($pubPass -eq '' -or $pubPass -eq 'CHANGE_ME_PUBLISH_PASSWORD')
      readConfigured = [bool]$rdUser
      readUser       = $rdUser
      readPass       = $rdPass
      pullKey        = $pullKey
      readIsDefault  = ($rdPass -eq '' -or $rdPass -eq 'CHANGE_ME_READ_PASSWORD')
      pushConfigured = [bool]$dest
      dest           = $dest
      destIsDefault  = ($dest -like '*EDIT_ROOM_HOST*' -or $dest -like '*EDIT_STREAM_KEY*')
      recording      = [bool]($txt -match '(?m)^\s*record:\s*true\b')
    }
    try {
      # raw HttpWebRequest with Proxy=$null - Invoke-WebRequest can hang on
      # proxy auto-detect inside a runspace even with -TimeoutSec.
      $wr = [System.Net.HttpWebRequest]::Create('http://127.0.0.1:9997/v3/paths/get/live')
      $wr.Proxy = $null
      $wr.Timeout = 1500
      $wr.ReadWriteTimeout = 1500
      $rs = $wr.GetResponse()
      $sr = New-Object System.IO.StreamReader($rs.GetResponseStream())
      $body = $sr.ReadToEnd(); $sr.Close(); $rs.Close()
      $d = $script:JS.DeserializeObject($body)
      $info.running = $true
      $rc = 0; if ($d['readers']) { $rc = @($d['readers']).Count }
      $src = $d['source']
      $info.live = @{
        publishing    = [bool]$d['ready']
        sourceType    = $(if ($src) { [string]$src['type'] } else { $null })
        bytesReceived = $(if ($d.ContainsKey('bytesReceived')) { $d['bytesReceived'] } else { 0 })
        readers       = $rc
      }
    } catch { }
    return $info
  }

  function Handle-Request($ctx) {
    $req = $ctx.Request
    $path = $req.Url.AbsolutePath
    $method = $req.HttpMethod

    if ($path -eq "/" -or $path -eq "/home") { Serve-File $ctx (Join-Path $script:G.Public "home.html"); return }
    if ($path -eq "/healthz") { Send-Text $ctx 200 "ok"; return }
    if ($path -eq "/favicon.ico") { Serve-File $ctx (Join-Path $script:G.Public "pictures\favicon.png"); return }
    # control + score (incl. per-sport score /score/<sport>)
    if ($path -eq "/control" -or $path -eq "/score" -or $path.StartsWith("/score/")) { Serve-File $ctx (Join-Path $script:G.Public "control.html"); return }
    # Live overlay (/live is the new name for /overlay)
    # /live/cg = the second CG channel (Lower Third / Bar), a separate OBS
    # Browser Source from /live (equivalent to /live?ch=cg -- overlay.js reads
    # the channel from either the path or the query)
    if ($path -eq "/overlay" -or $path -eq "/live" -or $path -eq "/live/cg" -or $path -eq "/overlay/cg") {
      Serve-File $ctx (Join-Path $script:G.Public "overlay.html"); return
    }
    # control page of the second CG channel -- fully separate from /control
    if ($path -eq "/cg") { Serve-File $ctx (Join-Path $script:G.Public "cg.html"); return }
    # OBS Custom Browser Dock (Docks -> Custom Browser Docks)
    if ($path -eq "/obs") { Serve-File $ctx (Join-Path $script:G.Public "obs.html"); return }
    # Scoreboard (/scoreboard rotate, /scoreboard/<sport> live)
    if ($path -eq "/board" -or $path -eq "/scoreboard" -or $path.StartsWith("/scoreboard/")) { Serve-File $ctx (Join-Path $script:G.Public "board.html"); return }

    # Competition summary for the crew (view only)
    if ($path -eq "/summary") { Serve-File $ctx (Join-Path $script:G.Public "summary.html"); return }
    if (@("/christmas", "/christmas/results", "/christmas/control", "/christmas/setup", "/christmas/monitor", "/christmas/roster") -contains $path) { Serve-File $ctx (Join-Path $script:G.Public "christmas.html"); return }
    if ($path -eq "/live/christmas") { Serve-File $ctx (Join-Path $script:G.Public "christmas-live.html"); return }

    if ($path -eq "/api/state" -and $method -eq "GET") {
      Send-Text $ctx 200 (State-Json) "application/json; charset=utf-8"; return
    }
    if ($path -eq "/api/events") {
      Send-Text $ctx 404 "SSE not supported by server.ps1 - client falls back to polling"; return
    }
    if ($path -eq "/api/relay" -and $method -eq "GET") {
      if (-not (Test-Token $req)) { Send-Text $ctx 401 '{"error":"unauthorized"}' "application/json; charset=utf-8"; return }
      Send-Text $ctx 200 ($script:JS.Serialize((Relay-Info))) "application/json; charset=utf-8"; return
    }
    if ($path -eq "/api/command" -and $method -eq "POST") {
      if (-not (Test-Token $req)) { Send-Text $ctx 401 '{"error":"unauthorized"}' "application/json; charset=utf-8"; return }
      try {
        $cmd = $script:JS.DeserializeObject((Read-Body $req))
        Apply-Command $cmd
        Send-Text $ctx 200 '{"ok":true}' "application/json; charset=utf-8"
      } catch {
        Send-Text $ctx 400 ($script:JS.Serialize(@{ error = ("" + $_.Exception.Message) })) "application/json; charset=utf-8"
      }
      return
    }
    if ($path -eq "/api/import" -and $method -eq "POST") {
      if (-not (Test-Token $req)) { Send-Text $ctx 401 '{"error":"unauthorized"}' "application/json; charset=utf-8"; return }
      try {
        $payload = $script:JS.DeserializeObject((Read-Body $req))
        $info = Import-CsvText ([string]$payload["kind"]) ([string]$payload["csv"])
        Send-Text $ctx 200 ($script:JS.Serialize(@{ ok = $true; imported = $info })) "application/json; charset=utf-8"
      } catch {
        Send-Text $ctx 400 ($script:JS.Serialize(@{ error = ("" + $_.Exception.Message) })) "application/json; charset=utf-8"
      }
      return
    }
    if ($path -eq "/api/upload" -and $method -eq "POST") {
      if (-not (Test-Token $req)) { Send-Text $ctx 401 '{"error":"unauthorized"}' "application/json; charset=utf-8"; return }
      try {
        $payload = $script:JS.DeserializeObject((Read-Body $req))
        $url = Save-Upload ($payload["dataUrl"])
        Send-Text $ctx 200 ($script:JS.Serialize(@{ ok = $true; url = $url })) "application/json; charset=utf-8"
      } catch {
        Send-Text $ctx 400 ($script:JS.Serialize(@{ error = ("" + $_.Exception.Message) })) "application/json; charset=utf-8"
      }
      return
    }
    # uploaded logos (stored under data/uploads/, outside public/)
    if ($path.StartsWith("/uploads/")) {
      $rel  = ($path.Substring(9)).TrimStart('/') -replace '/', '\'
      $full = [System.IO.Path]::GetFullPath((Join-Path $script:G.UploadsDir $rel))
      $base = [System.IO.Path]::GetFullPath($script:G.UploadsDir)
      if (-not $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { Send-Text $ctx 403 "forbidden"; return }
      Serve-File $ctx $full; return
    }

    Serve-Static $ctx $path
  }
}

# --------------------------------------------------------------------------- #
#  $Worker - runs on a pool runspace, one invocation per request.
#  A scriptblock passed across runspaces stays bound to its origin session
#  state, so $Lib is handed over as text and rebuilt here with
#  [scriptblock]::Create before dot-sourcing.
# --------------------------------------------------------------------------- #
$Worker = @'
param($ctx, $G, $LibText)
$script:G = $G
. ([scriptblock]::Create($LibText))
try { Handle-Request $ctx }
catch { try { Send-Text $ctx 500 "internal error" } catch {} }
finally { try { $ctx.Response.OutputStream.Close() } catch {} }
'@

# --------------------------------------------------------------------------- #
function Get-LanIP {
  try {
    $s = New-Object System.Net.Sockets.Socket('InterNetwork', 'Dgram', 'Udp')
    $s.Connect("8.8.8.8", 80)
    $ip = ([System.Net.IPEndPoint]$s.LocalEndPoint).Address.ToString()
    $s.Close()
    return $ip
  } catch { return "127.0.0.1" }
}

function Show-PortBusy([int]$port) {
  # http.sys owns the socket, so Get-NetTCPConnection usually reports PID 4 (System);
  # only show a pid when it points at a real user process worth killing.
  $who = $null
  try {
    $conn = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop | Select-Object -First 1
    if ($conn -and $conn.OwningProcess -gt 4) {
      $proc = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
      $who = if ($proc) { "PID $($conn.OwningProcess) - $($proc.ProcessName)" } else { "PID $($conn.OwningProcess)" }
    }
  } catch {}
  Write-Host ""
  if ($who) { Write-Host "  Port $port is already in use ($who)" -ForegroundColor Yellow }
  else      { Write-Host "  Port $port is already in use" -ForegroundColor Yellow }
  Write-Host ""
  Write-Host "  Two ways to fix:"
  Write-Host "    1) use another port:  start.bat --port 9000"
  Write-Host "    2) close the other CG Live window (whatever is holding port $port), then start again"
  Write-Host ""
}

function New-StartedListener([string]$bindHost, [int]$port) {
  $prefix = "http://${bindHost}:$port/"
  $l = New-Object System.Net.HttpListener
  $l.Prefixes.Add($prefix)
  try {
    $l.Start()
    return $l
  } catch [System.Net.HttpListenerException] {
    # ErrorCode 5 = access denied (first run: no urlacl yet). Anything else here
    # means the port is taken -- show the same friendly message start.sh does.
    if ($_.Exception.ErrorCode -ne 5) { Show-PortBusy $port; exit 1 }
    if ($bindHost -eq "localhost") { throw }
    Write-Host ""
    Write-Host "  First run needs Administrator once to open port $port ..." -ForegroundColor Yellow
    $acl = "netsh http add urlacl url=http://+:$port/ user=Everyone"
    $fw  = "netsh advfirewall firewall add rule name=" + [char]34 + "CG Live $port" + [char]34 + " dir=in action=allow protocol=TCP localport=$port"
    try {
      Start-Process -Verb RunAs -Wait -FilePath "cmd.exe" -ArgumentList ("/c " + $acl + " & " + $fw)
    } catch {
      throw "Administrator approval is required on first run. Or run setup.bat once, then start again."
    }
    Start-Sleep -Milliseconds 800
    $l2 = New-Object System.Net.HttpListener
    $l2.Prefixes.Add($prefix)
    try {
      $l2.Start()
    } catch [System.Net.HttpListenerException] {
      if ($_.Exception.ErrorCode -ne 5) { Show-PortBusy $port; exit 1 }
      throw
    }
    return $l2
  }
}

# --------------------------------------------------------------------------- #
#  main
# --------------------------------------------------------------------------- #
if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir | Out-Null }

# load + migrate state in this runspace
$script:G = $G
. $Lib
$LibText = $Lib.ToString()   # handed to each worker runspace (see $Worker)
$G.State = Load-State
Migrate-State
if (-not (Test-Path $StatePath)) { Save-State }

$listener = New-StartedListener $ListenHost $Port

# pool of worker runspaces - requests are handled concurrently
$pool = [runspacefactory]::CreateRunspacePool(1, 16)
$pool.Open()
$pending = New-Object System.Collections.ArrayList

$ip = Get-LanIP
$bar = "=" * 60
Write-Host $bar
Write-Host " CG Live  -  scoreboard_athletics  (PowerShell)"
Write-Host $bar
Write-Host "  Control   : http://${ip}:$Port/control              (Live control)"
Write-Host "  Score     : http://${ip}:$Port/score                (score: athletics)"
Write-Host "  Score/futs: http://${ip}:$Port/score/futsal         (score: futsal)"
Write-Host "  Score/bask: http://${ip}:$Port/score/basketball     (score: basketball)"
Write-Host "  Live      : http://${ip}:$Port/live                 <<  put this in OBS / vMix"
Write-Host "  Scoreboard: http://${ip}:$Port/scoreboard           (rotating display)"
Write-Host "  SB/live   : http://${ip}:$Port/scoreboard/futsal    (live match score)"
Write-Host "  Summary   : http://${ip}:$Port/summary              (competition summary, view only)"
Write-Host "  CG ctrl   : http://${ip}:$Port/cg                   (Lower Third / Bar control)"
Write-Host "  CG out    : http://${ip}:$Port/live/cg              <<  2nd Browser Source"
Write-Host "  Christmas : http://${ip}:$Port/christmas            (draw / monitor / live control)"
Write-Host "  Xmas out  : http://${ip}:$Port/live/christmas       <<  put this in vMix"
Write-Host "  OBS dock  : http://${ip}:$Port/obs                  (Custom Browser Dock)"
Write-Host "  Local     : http://127.0.0.1:$Port/control"
if ($Token) { Write-Host "  Token   :  $Token" }
Write-Host $bar
Write-Host "  Ctrl+C to stop"
Write-Host $bar

try {
  while ($listener.IsListening) {
    $ctx = $listener.GetContext()

    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($Worker).AddArgument($ctx).AddArgument($G).AddArgument($LibText)
    $handle = $ps.BeginInvoke()
    [void]$pending.Add([pscustomobject]@{ ps = $ps; handle = $handle })

    # reap finished workers so [powershell] handles don't leak
    for ($i = $pending.Count - 1; $i -ge 0; $i--) {
      if ($pending[$i].handle.IsCompleted) {
        try { $pending[$i].ps.EndInvoke($pending[$i].handle) } catch {}
        $pending[$i].ps.Dispose()
        $pending.RemoveAt($i)
      }
    }
  }
} finally {
  try { $listener.Stop(); $listener.Close() } catch {}
  foreach ($p in $pending) { try { $p.ps.Dispose() } catch {} }
  try { $pool.Close(); $pool.Dispose() } catch {}
  try { Save-State } catch {}
  Write-Host "`nstate saved - server stopped"
}
