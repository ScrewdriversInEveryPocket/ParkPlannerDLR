<#
.SYNOPSIS
  The one entry point for refreshing the bundled data. Runs every scripted refresh, imports what changed,
  bumps the version once, adds the CHANGELOG line, runs the tests, and lists what is still due by hand.
.DESCRIPTION
  Steps (pick some with -Only; each one is skipped, with a reason, if its source is blocked):

    calendar   _sources\shows\fetch-shows.ps1 (Disney's day calendar, next 42 days, ~1 request a second)
               then _sources\shows\parse-shows.ps1, which writes the CSVs for
               data\park_hours_published.js and data\disney_showtimes.js. Each is imported (with
               import-dataset.ps1 -NoBump) only if its CSV changed; until = its last date, review = 14 days
               before that. Also compares Disney's "closed for refurbishment" list with data\refurbs.js and
               prints any ride that needs adding or checking (refurbs.js notes are written by hand).
    restrooms  _sources\restrooms\fetch-restrooms.ps1 then parse-restrooms.ps1; imports data\restrooms.js
               if the CSV changed; review = a year from today.
    dining     _sources\dining\fetch-dining.ps1 then parse-dining.ps1 (~150 requests). Not imported:
               data\dining.js uses the app's own lands and kinds, so this prints the restaurants Disney
               lists that dining.js lacks, and the reverse, for the hand step in UPDATING.md (dining).

    (calendar also) compares Disney's ticketed party nights with data\events.js: EVENT TO CHECK lines.
    rides      _sources\rides\check-rides.ps1 (one request): Disney's attraction list against ride_profiles.
               Report only: RIDE: NEW / GONE / HEIGHT / SINGLE RIDER / LIGHTNING LANE lines.
  What to do with every flag line is the table "What each flag in the Summary means" in UPDATING.md.

  Yearly steps, only when named with -Only (several at once: -Only calendar,weather):
    weather        scripts\fetch-weather.ps1 then _sources\weather\build-weather.ps1; imports weather_by_week, _month,
                   _hour and sun_by_week if changed, sets the year range in their headers; review = two years out.
    crowds         _sources\crowds\build-crowds.ps1 on the hand-collected daily Queue-Times file; imports
                   crowd_by_week, _weekday, _month if changed. (Appending the daily file stays by hand: Queue-Times rules.)
    typical-hours  _sources\park_hours\build-typical-hours.ps1 -Year <last year>; imports park_hours_2025 and
                   hours_by_week, sets the year. Refuses unless every day of that year is saved.

  Safety: a new CSV that would cover fewer dates (hours, showtimes) or under 80% of the rows (restrooms)
  than the current file is NOT imported, since that usually means a blocked or partial download.
  If anything was imported: backups go to _BACKUP\<date>-before-<id>\, version.js is bumped once
  (bump-version.ps1) with a CHANGELOG line, and scripts\test.ps1 runs (skip with -NoTest).
  Plan differences after a refresh: if every one is only a data-date note ("published hours through Dec 8" ->
  "Dec 16"), it runs test.ps1 -Update itself and carries on. Any other difference stops it with nothing more
  changed and is listed in the Summary (plan name and what changed); you decide, then run test.ps1 -Update.
  Closures: a ride Disney lists as closed that refurbs.js has no row for is added to refurbs.js automatically
  (REFURB ADDED in the Summary). A ride refurbs.js already has with other dates stays a REFURB TO CHECK flag.

  Last, it reads every data\*.js header and lists datasets whose review date has passed or whose until
  date is within 45 days: those have no script (refurbs, events, ticket prices, ...) and are refreshed
  by hand following UPDATING.md.

  Disney's site can't be reached from a cloud sandbox; run this on the owner's PC. Never get around a block.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\update-data.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\update-data.ps1 -Only calendar
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\update-data.ps1 -NoFetch -NoTest   # re-parse what's already downloaded
#>
param([string[]]$Only = @('calendar', 'restrooms', 'dining', 'rides'),
      [switch]$NoFetch, [switch]$NoTest)
$ErrorActionPreference = 'Stop'
# -File passes "a,b" as one string, so split it here
$Only = @($Only | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$bad = $Only | Where-Object { $_ -notin 'calendar', 'restrooms', 'dining', 'rides', 'weather', 'crowds', 'typical-hours' }
if ($bad) { throw "Unknown -Only step: $bad. Steps: calendar, restrooms, dining, rides (the default), weather, crowds, typical-hours." }
$root = Split-Path $PSScriptRoot -Parent
$src = Join-Path $root '_sources'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$inv = [Globalization.CultureInfo]::InvariantCulture
$today = Get-Date
$ps = { param($file, [object[]]$a) & powershell -NoProfile -ExecutionPolicy Bypass -File $file @a }
$changed = @(); $notes = @(); $summary = @()

function DataFile($id) { Join-Path (Join-Path $root 'data') "$id.js" }
function DataCsv($id) {
  $js = [IO.File]::ReadAllText((DataFile $id), $utf8)
  [regex]::Match($js, '(?s)\}, `(.*?)\r?\n`\);\s*$').Groups[1].Value -replace "`r", ''
}
function Head($id, $key) { [regex]::Match([IO.File]::ReadAllText((DataFile $id), $utf8), "(?m)^\s*$key\s*:\s*""([^""]*)""").Groups[1].Value }
function ReadCsv($f) { ([IO.File]::ReadAllText($f, $utf8).TrimStart([char]0xFEFF) -replace "`r", '').TrimEnd("`n") }
function LastDate($csv) { ($csv -split "`n" | Select-Object -Skip 1 | ForEach-Object { $_.Substring(0, 10) } | Sort-Object)[-1] }
function Nice($d) { ([datetime]::ParseExact($d, 'yyyy-MM-dd', $inv)).ToString('MMM d, yyyy', $inv) }
function Import($id, $csvFile, $until, $review) {
  $a = @($id, '-Csv', $csvFile, '-NoBump'); if ($until) { $a += '-Until', $until }; if ($review) { $a += '-Review', $review }
  & $ps (Join-Path $PSScriptRoot 'import-dataset.ps1') $a | Write-Host
  if ($LASTEXITCODE) { throw "import-dataset.ps1 $id failed." }
}

# ---------- calendar: park hours, showtimes, closures ----------
if ($Only -contains 'calendar') {
  Write-Host "`n=== Disney calendar (hours, showtimes, closures)"
  if (-not $NoFetch) { & $ps (Join-Path $src 'shows\fetch-shows.ps1') @() | Write-Host }
  $parse = & $ps (Join-Path $src 'shows\parse-shows.ps1') @()
  $parse | Select-Object -First 1 | Write-Host
  foreach ($set in @(@{ id = 'park_hours_published'; csv = (Join-Path $src 'park_hours\park_hours_published.csv'); what = 'park hours' },
                     @{ id = 'disney_showtimes'; csv = (Join-Path $src 'shows\disney_showtimes.csv'); what = 'showtimes' })) {
    $new = ReadCsv $set.csv; $old = DataCsv $set.id
    $oldUntil = Head $set.id 'until'
    if (($new -split "`n").Count -lt 2) { $summary += "$($set.what): NOT imported, the download had no dates (blocked?). Still through $(Nice $oldUntil)."; continue }
    # keep the current file's rows from before the first downloaded date (past days; harmless), so a refresh only adds
    $lines = $new -split "`n"; $first = ($lines | Select-Object -Skip 1 | ForEach-Object { $_.Substring(0, 10) } | Sort-Object)[0]
    $keepOld = @($old -split "`n" | Select-Object -Skip 1 | Where-Object { $_.Substring(0, 10) -lt $first })
    if ($keepOld) {
      $byPark = @($keepOld) + @($lines | Select-Object -Skip 1)
      if ($set.id -eq 'park_hours_published') { $byPark = $byPark | Sort-Object @{ e = { $_ -notmatch ',Disneyland,' } }, @{ e = { $_.Substring(0, 10) } } }
      $new = (@($lines[0]) + $byPark) -join "`n"
      $set.csv = Join-Path $src "edit\$($set.id).csv"; New-Item -ItemType Directory -Force (Split-Path $set.csv) | Out-Null
      [IO.File]::WriteAllText($set.csv, $new + "`n", $utf8)
    }
    $until = LastDate $new
    if ($until -lt $oldUntil) { $summary += "$($set.what): NOT imported, the download ends $(Nice $until), before the current $(Nice $oldUntil) (partial download?)."; continue }
    if ($new -eq $old) { $summary += "$($set.what): no change, through $(Nice $until)."; continue }
    $review = ([datetime]::ParseExact($until, 'yyyy-MM-dd', $inv)).AddDays(-14).ToString('yyyy-MM-dd')
    Import $set.id $set.csv $until $review
    $changed += $set.id; $notes += "$($set.what) through $(Nice $until)"; $summary += "$($set.what): updated, now through $(Nice $until)."
  }
  # Disney's closed-for-refurbishment list against refurbs.js (rides only; restaurants are listed for information)
  $rides = @{}; foreach ($r in (DataCsv 'ride_profiles' | ConvertFrom-Csv)) { $rides[($r.park + '|' + $r.ride).ToLower()] = $r.ride }
  $refurbs = @(DataCsv 'refurbs' | ConvertFrom-Csv)
  $closed = $parse | Select-Object -Skip ([array]::IndexOf(@($parse), ($parse | Where-Object { $_ -like '--- closed for*' })) + 1)
  $refAdd = @()
  foreach ($c in $closed) {
    $p = $c -split ' \| '; $name = ($p[1] -replace '"', '' -replace ' - Temporarily Unavailable$', '').Trim()
    $start, $end = $p[2] -split ' to '
    $ride = $rides[($p[0] + '|' + $name).ToLower()]
    if (-not $ride) { $summary += "  closed (not a ride in ride_profiles, no action): $($p[0]) | $name | $($p[2])"; continue }
    $have = $refurbs | Where-Object { $_.ride -eq $ride -and $_.park -eq $p[0] }
    if (-not $have) { $refAdd += [pscustomobject]@{ ride = $ride; park = $p[0]; start = $start; end = $end } }
    elseif (-not ($have | Where-Object { $_.start -le $start -and (-not $_.end -or $_.end -ge $end) })) { $summary += "  REFURB TO CHECK in data\refurbs.js: $ride, Disney says closed $start to $end; refurbs.js has $(($have | ForEach-Object { "$($_.start) to $($_.end)" }) -join ', ')" }
  }
  # rides Disney lists as closed that refurbs.js has no row for: add them (same CSV format, never a duplicate), then import once.
  # Only new rows are added; a ride refurbs.js already has with different dates stays a REFURB TO CHECK flag for a person to judge.
  if ($refAdd) {
    $rcsv = DataCsv 'refurbs'; $rows = @($rcsv -split "`n"); $addedTxt = @()
    foreach ($a in $refAdd) {
      $dup = $rows | Select-Object -Skip 1 | Where-Object { $_.StartsWith("$($a.ride),$($a.park),$($a.start),") -or $_.StartsWith("""$($a.ride)"",$($a.park),$($a.start),") }
      if ($dup) { continue }
      $rn = if ($a.ride -match '[,"]') { """$($a.ride -replace '"', '""')""" } else { $a.ride }
      $note = "Closed per Disney's calendar; reopening not confirmed beyond $($a.end)."
      $rows += "$rn,$($a.park),$($a.start),$($a.end),""$note"""
      $addedTxt += "$($a.ride) ($($a.park)) $($a.start) to $($a.end)"
    }
    if ($addedTxt) {
      $rf = Join-Path $src 'edit\refurbs.csv'; New-Item -ItemType Directory -Force (Split-Path $rf) | Out-Null
      [IO.File]::WriteAllText($rf, ($rows -join "`n") + "`n", $utf8)
      Import 'refurbs' $rf '' ''
      $changed += 'refurbs'; $notes += "refurbs: added $($addedTxt.Count) closure(s) from Disney's calendar"
      foreach ($x in $addedTxt) { $summary += "  REFURB ADDED to data\refurbs.js: $x (Disney's calendar; the end is only as far as the calendar reaches; its note is generic, reword if you know more)" }
    }
  }
}

if ($Only -contains 'calendar') {
  # Ticketed party nights in Disney's hours against events.js (the planner treats those windows as early closes)
  $events = @(DataCsv 'events' | ConvertFrom-Csv | Where-Object kind -like 'Ticketed*')
  $party = ReadCsv (Join-Path $src 'park_hours\park_hours_published.csv') | ConvertFrom-Csv | Where-Object note
  $loose = $party | Where-Object { $r = $_; $md = $r.date.Substring(5)
    -not ($events | Where-Object { $_.park -in $r.park, 'Both' -and $(if ($_.start -le $_.end) { $md -ge $_.start -and $md -le $_.end } else { $md -ge $_.start -or $md -le $_.end }) }) }
  foreach ($g in $loose | Group-Object park, note) {
    $ds = @($g.Group.date | Sort-Object); $nm = $g.Group[0].note -replace ' \(closes.*', ''; $pk = $g.Group[0].park
    $summary += "  EVENT TO CHECK in data\events.js: $pk has '$nm' on $($ds.Count) nights ($($ds[0]) to $($ds[-1])) outside every Ticketed nights row"
  }
}

# ---------- restrooms ----------
if ($Only -contains 'restrooms') {
  Write-Host "`n=== Restrooms"
  if (-not $NoFetch) { & $ps (Join-Path $src 'restrooms\fetch-restrooms.ps1') @() | Write-Host }
  & $ps (Join-Path $src 'restrooms\parse-restrooms.ps1') @() | Write-Host
  $f = Join-Path $src 'restrooms\restrooms.csv'
  $new = ReadCsv $f; $old = DataCsv 'restrooms'
  $nn = ($new -split "`n").Count - 1; $no = ($old -split "`n").Count - 1
  if ($nn -lt 0.8 * $no) { $summary += "restrooms: NOT imported, only $nn rows against $no now (Disney changed the page?)." }
  elseif ($new -eq $old) { $summary += "restrooms: no change ($no)." }
  else {
    Import 'restrooms' $f '' $today.AddYears(1).ToString('yyyy-MM-dd')
    $changed += 'restrooms'; $notes += 'restrooms'; $summary += "restrooms: updated, $no -> $nn."
  }
}

# ---------- dining (report only) ----------
if ($Only -contains 'dining') {
  Write-Host "`n=== Dining (report only)"
  if (-not $NoFetch) { & $ps (Join-Path $src 'dining\fetch-dining.ps1') @() | Select-Object -Last 3 | Write-Host }
  & $ps (Join-Path $src 'dining\parse-dining.ps1') @() | Write-Host
  $disney = @(ReadCsv (Join-Path $src 'dining\disney_dining.csv') | ConvertFrom-Csv)
  $ours = @(DataCsv 'dining' | ConvertFrom-Csv | ForEach-Object name)
  $skip = 'Dining Event|Festival Booths'
  $add = $disney | Where-Object { $_.name -notin $ours -and $_.type -notmatch $skip -and $_.note -notmatch 'Magic Key|Separate-ticket' }
  $gone = $ours | Where-Object { $_ -notin $disney.name }
  if (-not $add -and -not $gone) { $summary += 'dining: Disney''s list matches data\dining.js by name.' }
  foreach ($a in $add) { $summary += "  DINING TO ADD (by hand, see UPDATING.md dining): $($a.park) | $($a.name) | $($a.type) | $($a.note)" }
  foreach ($g in $gone) { $summary += "  DINING NOT ON DISNEY'S LIST (closed or renamed? check): $g" }
}

# ---------- rides (report only) ----------
if ($Only -contains 'rides') {
  Write-Host "`n=== Rides (Disney's attraction list against ride_profiles; report only)"
  $a = @(); if ($NoFetch) { $a += '-NoFetch' }
  $out = @(& $ps (Join-Path $src 'rides\check-rides.ps1') $a)
  $out | Select-Object -First 1 | Write-Host
  $flags = @($out | Select-Object -Skip 1)
  if ($flags) { $summary += $flags | ForEach-Object { "  RIDE: $_" } } else { $summary += 'rides: Disney''s list matches ride_profiles (names, heights, single rider, Multi Pass).' }
}

# ---------- yearly builds (only with -Only): weather, crowds, typical hours ----------
# import each built CSV if it changed; $years rewrites the "2016-2025"-style range (or a single year) in title/about/source
function ImportBuilt($ids, $dir, $review, $what, $years) {
  $did = @()
  foreach ($id in $ids) {
    $f = Join-Path $dir "$id.csv"
    if (-not (Test-Path $f)) { "$id : NOT imported, the build wrote no CSV (see its message above)."; continue }
    if ((ReadCsv $f) -eq (DataCsv $id)) { continue }
    Import $id $f '' $review
    if ($years) {
      $p = DataFile $id; $js = [IO.File]::ReadAllText($p, $utf8)
      $yy = if ($id -eq 'sun_by_week') { $years.Substring($years.Length - 4) } else { $years }   # sun uses one year
      $js = [regex]::Replace($js, '(?m)^(\s*(title|about|source)\s*:\s*".*?)\b(20\d\d(-20\d\d)?)\b', { param($m) $m.Groups[1].Value + $yy })
      [IO.File]::WriteAllText($p, $js, $utf8)
    }
    $did += $id
  }
  if ($did) { $script:changed += $did; $script:notes += $what; "$what : updated ($($did -join ', '))." } else { "$what : no change." }
}
if ($Only -contains 'weather') {
  Write-Host "`n=== Weather (Open-Meteo, ten full years)"
  if (-not $NoFetch) { & $ps (Join-Path $PSScriptRoot 'fetch-weather.ps1') @() | Write-Host }
  & $ps (Join-Path $src 'weather\build-weather.ps1') @() | Write-Host
  $last = (Get-Date).Year - 1
  $summary += ImportBuilt @('weather_by_week', 'weather_by_month', 'weather_by_hour', 'sun_by_week') (Join-Path $src 'weather') $today.AddYears(2).ToString('yyyy-MM-dd') "weather averages $($last - 9)-$last" "$($last - 9)-$last"
}
if ($Only -contains 'crowds') {
  Write-Host "`n=== Crowd ratings (from the hand-collected daily Queue-Times file)"
  & $ps (Join-Path $src 'crowds\build-crowds.ps1') @() | Write-Host
  $summary += ImportBuilt @('crowd_by_week', 'crowd_by_weekday', 'crowd_by_month') (Join-Path $src 'crowds') $today.AddYears(1).ToString('yyyy-MM-dd') 'crowd ratings' ''
}
if ($Only -contains 'typical-hours') {
  $y = (Get-Date).Year - 1
  Write-Host "`n=== Typical hours ($y)"
  & $ps (Join-Path $src 'park_hours\build-typical-hours.ps1') @('-Year', $y) | Write-Host
  if ($LASTEXITCODE) { $summary += "typical hours: NOT built, $y isn't complete in the saved hours (see above)." }
  else { $summary += ImportBuilt @('park_hours_2025', 'hours_by_week') (Join-Path $src 'park_hours') ((Get-Date).AddYears(1).ToString('yyyy') + '-02-01') "typical hours from $y" "$y" }
}

# ---------- version, changelog, tests ----------
$test = 'not run (nothing changed)'
if ($changed) {
  $note = 'Refreshed data: ' + ($notes -join '; ') + '.'
  $v = & $ps (Join-Path $PSScriptRoot 'bump-version.ps1') @('-Note', $note)
  $summary += "version.js is now $v; CHANGELOG line added: $note"
  if (-not $NoTest) {
    Write-Host "`n=== Tests (about two minutes)"
    & $ps (Join-Path $PSScriptRoot 'test.ps1') @() | Write-Host
    if (-not $LASTEXITCODE) { $test = 'passed' }
    else {
      # Plan differences that are only a data-date note (e.g. "published hours through Dec 8" -> "Dec 16") are expected after a refresh:
      # save them as the expected plans and carry on. Any other difference stops here, changes nothing more and is listed.
      $res = Get-Content (Join-Path $root 'tests\results\latest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
      $failedOther = @($res.sections | Where-Object { $_.fail -and $_.name -notlike 'Plans match*' })
      $planSec = $res.sections | Where-Object { $_.name -like 'Plans match*' }
      $real = @(); $dateOnly = 0
      $stripDate = { param($l) ([regex]::Replace(([regex]::Replace($l, '[A-Z][a-z]{2,8}\.? \d{1,2}, \d{4}', '<date>')), '\d{4}-\d{2}-\d{2}', '<date>')).Trim() }
      foreach ($it in @($planSec.items)) {
        if (-not $it.msg -or $it.msg -notmatch '^[-+] ') { $real += "$($it.name): $($it.msg)".Trim(); continue }
        $ls = @($it.msg -split "`n"); $minus = @($ls | Where-Object { $_.StartsWith('- ') } | ForEach-Object { & $stripDate $_.Substring(2) })
        $plus = @($ls | Where-Object { $_.StartsWith('+ ') } | ForEach-Object { & $stripDate $_.Substring(2) })
        # the report keeps at most 6 lines per side, so a full side may be cut short: don't trust it
        $same = ($minus.Count -eq $plus.Count) -and ($minus.Count -lt 6) -and (-not (Compare-Object $minus $plus)) -and ($minus | Where-Object { $_ -like '*<date>*' })
        if ($same) { $dateOnly++ } else { $real += "$($it.name): " + (($ls | Select-Object -First 6) -join ' | ') }
      }
      $oddPlans = $res.golden -and (@($res.golden.added).Count -or @($res.golden.missing).Count)
      if ($failedOther -or $real -or $oddPlans) {
        $test = 'FAILED, nothing more changed. Real differences:'
        foreach ($s in $failedOther) { $test += "`n    [$($s.name)] $($s.fail) failed: " + ((@($s.items) | Select-Object -First 5 | ForEach-Object { $_.name }) -join '; ') }
        foreach ($r in ($real | Select-Object -First 25)) { $test += "`n    plan $r" }
        if ($real.Count -gt 25) { $test += "`n    ...and $($real.Count - 25) more (tests\results\latest.json)" }
        if ($oddPlans) { $test += "`n    the set of plans changed (new: $(@($res.golden.added).Count), no longer made: $(@($res.golden.missing).Count))" }
        if ($dateOnly) { $test += "`n    ($dateOnly other plan(s) differed only in a data-date note)" }
        $test += "`n    If these are meant, save them with .\scripts\test.ps1 -Update"
      } else {
        Write-Host "`n$dateOnly plan(s) differ only in a data-date note: saving them as the expected plans."
        & $ps (Join-Path $PSScriptRoot 'test.ps1') @('-Update') | Write-Host
        $test = if ($LASTEXITCODE) { 'FAILED after saving date-note-only plan changes (see above)' } else { "passed ($dateOnly plan(s) differed only in a data-date note; saved as the expected plans)" }
      }
    }
  } else { $test = 'skipped (-NoTest): run .\scripts\test.ps1' }
}
$summary += "tests: $test"

# ---------- what's due by hand ----------
$due = foreach ($f in Get-ChildItem (Join-Path $root 'data') -Filter '*.js' | Where-Object Name -ne 'manifest.js') {
  $id = $f.BaseName; $u = Head $id 'until'; $r = Head $id 'review'
  if ($id -in 'park_hours_published', 'disney_showtimes', 'restrooms') { continue }   # scripted above; Disney only publishes ~6 weeks ahead
  $why = @()
  if ($r -and $r -le $today.ToString('yyyy-MM-dd')) { $why += "review was $r" }
  if ($u -and $u -le $today.AddDays(45).ToString('yyyy-MM-dd')) { $why += "covers only to $u" }
  if ($why) { "  $id ($($why -join ', '))" }
}
Write-Host "`n=== Summary"
$summary | Write-Host
Write-Host $(if ($due) { "Due by hand (UPDATING.md, each dataset's section):" } else { 'Nothing else is due.' })
$due | Write-Host
