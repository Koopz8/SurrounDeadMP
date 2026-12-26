<#
SurrounDeadMP dev loop: deploy, run automated two-player tests, read results.
One command instead of copy + double-click + open the log + grep.

  powershell -ExecutionPolicy Bypass -File tools\sdmp.ps1 <command> [args]

  deploy                 copy the repo's main.lua into the game and check the hash
  test <name> [-Stay]    deploy, run one automated test, print PASS/FAIL, exit code
                         (0 = all pass, 1 = a FAIL, 2 = no result / timeout / crash)
  suite [names...]       run every automated test back to back, write a report
  watch                  poll research\stage\run_next.txt and run what's written
                         there (replaces testrunner.bat; lets file-only access
                         drive tests). Result goes to research\stage\last_result.txt
  logs [pattern]         grep both instance logs from the last run (default RESULT)
  kill                   close every running game instance

Each run's logs are kept in research\stage\runs\<time>-<test>\ (gitignored).
Tests: downed door persist well cloth quest loot build pick vehicle skills apart walk bunker zombie combat
(combat and loot have hand-only halves; steam needs Steam and runs host only).
#>
param(
    [Parameter(Position = 0)][string]$Command = "help",
    [Parameter(Position = 1, ValueFromRemainingArguments = $true)][string[]]$Rest,
    [switch]$Stay,
    [int]$TimeoutSec = 600,
    [string]$Lua = "",      # test another main.lua (an older version, to compare)
    [string]$Save = "",     # start every test from this kept joiner save (a folder)
    [string]$GameDir = "C:\Program Files (x86)\Steam\steamapps\common\SurrounDead\SurrounDead\Binaries\Win64"
)

$ErrorActionPreference = "Stop"
$Root     = Split-Path -Parent $PSScriptRoot
$SrcLua   = if ($Lua) { $Lua } else { Join-Path $Root "mods\SDMPDiag\Scripts\main.lua" }
$Exe      = Join-Path $GameDir "SurrounDead-Win64-Shipping.exe"
$ModDir   = Join-Path $GameDir "ue4ss\Mods\SDMPDiag"
$DstLua   = Join-Path $ModDir "Scripts\main.lua"
$Stage    = Join-Path $Root "research\stage"
$RunsDir  = Join-Path $Stage "runs"
$Crashes  = Join-Path $env:LOCALAPPDATA "SurrounDead\Saved\Crashes"
$ProcName = "SurrounDead-Win64-Shipping"

# Tests the suite runs by default. Order: quick + independent first; downed
# last because dying empties the test joiner's inventory.
$SuiteTests = @("walk", "door", "bunker", "well", "cloth", "quest", "build", "persist", "pick", "vehicle", "skills", "apart", "zombie", "loot", "downed")

function Say($msg, $color = "Gray") { Write-Host $msg -ForegroundColor $color }

function Get-Hash($path) { (Get-FileHash -Algorithm MD5 -LiteralPath $path).Hash.ToLower() }

function Invoke-Deploy {
    if (-not (Test-Path $Exe)) { throw "Game not found at $Exe (pass -GameDir)" }
    New-Item -ItemType Directory -Force -Path (Split-Path $DstLua) | Out-Null
    Copy-Item -LiteralPath $SrcLua -Destination $DstLua -Force
    # a crash reporter left over from a crashed game keeps this file locked: only copy a changed one
    $lan = Join-Path $PSScriptRoot "release\sdmp_lan.dll"; $lanDst = Join-Path $ModDir "sdmp_lan.dll"
    if (-not (Test-Path $lanDst) -or (Get-FileHash $lan).Hash -ne (Get-FileHash $lanDst).Hash) { Copy-Item -LiteralPath $lan -Destination $lanDst -Force }
    $a = Get-Hash $SrcLua; $b = Get-Hash $DstLua
    if ($a -ne $b) { throw "Deploy hash mismatch: repo $a, game $b" }
    $ver = (Select-String -LiteralPath $SrcLua -Pattern 'local SDMP_VERSION = "([^"]+)"' |
            Select-Object -First 1).Matches[0].Groups[1].Value
    Say "deployed main.lua $ver (md5 $a)" Green
}

function Stop-Game {
    $p = Get-Process -Name $ProcName -ErrorAction SilentlyContinue
    if ($p) { $p | Stop-Process -Force; Start-Sleep -Seconds 2; Say "closed $($p.Count) game instance(s)" }
}

function Reset-Handoff {
    foreach ($f in "sdmp_ready.txt", "sdmp_done.txt", "sdmp_phase.txt") {
        Set-Content -LiteralPath (Join-Path $ModDir $f) -Value "0" -Encoding Ascii
    }
    # Old logs would otherwise be read back as this run's results if the mod
    # never loads (e.g. UE4SS fails to start after a game update).
    # (and the co-op party quest list, so test quests don't pile up)
    $saved = "$env:LOCALAPPDATA\SurrounDead\Saved"
    foreach ($p in "$ModDir\sdmp_host.log", "$ModDir\sdmp_client.log", "$ModDir\sdmp_party_quests.txt", "$saved\sdmp_party_quests.txt") {
        if (Test-Path $p) { Remove-Item -LiteralPath $p -Force }
    }
    # the test joiner as kept with the last world save: a test has to start from
    # the joiner's own save (the cloth fixture), not from that
    Remove-Item "$saved\sdmp_world_SDMP-$env:COMPUTERNAME-$($env:USERNAME)_*" -Force -ErrorAction SilentlyContinue
}

# UE4SS writes one shared log; a fatal init error there means no mod loaded.
function Get-Ue4ssFatal {
    $log = Join-Path $GameDir "ue4ss\UE4SS.log"
    if (-not (Test-Path $log)) { return $null }
    $fatal = Select-String -LiteralPath $log -Pattern "Fatal error!" | Select-Object -Last 1
    if (-not $fatal) { return $null }
    $wait = Select-String -LiteralPath $log -Pattern "Still waiting for required object '([^']+)'" | Select-Object -Last 1
    $obj = if ($wait) { " (never found '$($wait.Matches[0].Groups[1].Value)')" } else { "" }
    return "$($fatal.Line.Trim())$obj - likely a game update UE4SS doesn't support yet"
}

function Get-CrashDirs {
    if (Test-Path $Crashes) { Get-ChildItem -LiteralPath $Crashes -Directory | Select-Object -ExpandProperty FullName }
    else { @() }
}

# Classify one RESULT line. Most say "-> PASS" / "-> FAIL"; DT RESULT is a list
# of key=true/false; anything else is informational.
function Get-Verdict([string]$line) {
    if ($line -match "FAIL") { return "FAIL" }
    if ($line -match "PASS") { return "PASS" }
    if ($line -match "no-forward|nothing fired") { return "FAIL" }
    if ($line -match "forward-ok") { return "PASS" }
    if ($line -match "DT RESULT") { if ($line -match "=false") { return "FAIL" } else { return "PASS" } }
    return "INFO"
}

function Read-Results($dir) {
    $out = @()
    foreach ($role in "host", "client") {
        $log = Join-Path $dir "sdmp_$role.log"
        if (-not (Test-Path $log)) { continue }
        foreach ($m in Select-String -LiteralPath $log -Pattern "RESULT") {
            $out += [pscustomobject]@{ Role = $role; Verdict = (Get-Verdict $m.Line); Line = $m.Line.Trim() }
        }
    }
    return $out
}

# The test joiner's save: the .sav in the game's save folder plus a small text
# file in the game's Saved folder. The cloth test only means something from one state (boots
# on, no shirt, a jacket in the pocket), so it starts from a kept copy in
# research\stage\fixtures\cloth and the joiner's own save goes back afterwards.
# No copy there: the test runs from whatever the last test left.
$ClothFixture = Join-Path $RunsDir "..\fixtures\cloth"
function Copy-JoinerSave([string]$from, [string]$to) {
    $id = "SDMP-$env:COMPUTERNAME-$env:USERNAME"
    $live = @{ "SDMP_$id.sav" = "$env:LOCALAPPDATA\SurrounDead\Saved\SaveGames"; "sdmp_save_$id.txt" = "$env:LOCALAPPDATA\SurrounDead\Saved" }
    foreach ($f in $live.Keys) {
        $src = Join-Path $(if ($from) { $from } else { $live[$f] }) $f
        $dst = Join-Path $(if ($to) { $to } else { $live[$f] }) $f
        if (Test-Path -LiteralPath $src) {
            New-Item -ItemType Directory -Force -Path (Split-Path $dst) | Out-Null
            Copy-Item -LiteralPath $src -Destination $dst -Force
        }
    }
}

function Invoke-Test([string]$name, [bool]$stay) {
    if ($Save) { Stop-Game; Copy-JoinerSave $Save ""; return (Invoke-TestRun $name $stay) }
    if ($name -ne "cloth" -or $stay -or -not (Test-Path $ClothFixture)) { return (Invoke-TestRun $name $stay) }
    Stop-Game
    $keep = Join-Path $RunsDir "..\fixtures\before-cloth"
    Copy-JoinerSave "" $keep
    Copy-JoinerSave $ClothFixture ""
    try { return (Invoke-TestRun $name $stay) }
    finally { Copy-JoinerSave $keep "" }
}

function Invoke-TestRun([string]$name, [bool]$stay) {
    Invoke-Deploy
    Stop-Game
    Reset-Handoff
    $before = @(Get-CrashDirs)
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $runDir = Join-Path $RunsDir "$stamp-$name"
    New-Item -ItemType Directory -Force -Path $runDir | Out-Null

    $common = @("-windowed", "-ResX=960", "-ResY=540", "-sdmpauto", "-sdmptest=$name")
    if (-not $stay) { $common += "-sdmpquit" }
    $start = Get-Date
    Say "[$name] starting host" Cyan
    if ($name -eq "steam") {
        # Steam has to launch it, or the Steam API isn't initialised for the game.
        Start-Process "C:\Program Files (x86)\Steam\steam.exe" -ArgumentList (@("-applaunch", "1645820", "-WinX=0", "-WinY=40", "-sdmprole=host") + $common)
    } else {
        # -WindowStyle Normal matters: a minimized host never leaves the loading screen.
        Start-Process $Exe -WindowStyle Normal -ArgumentList (@("-WinX=0", "-WinY=40", "-sdmprole=host") + $common) | Out-Null
        Start-Sleep -Seconds 20
        Say "[$name] starting client" Cyan
        Start-Process $Exe -WindowStyle Normal -ArgumentList (@("-WinX=980", "-WinY=40", "-sdmprole=client") + $common) | Out-Null
    }

    if ($stay) {
        Say "[$name] running with -Stay: windows stay open. Run 'sdmp.ps1 logs' for results, 'sdmp.ps1 kill' to close." Yellow
        return 0
    }

    # Wait for both instances to quit on their own (auto mode quits when done).
    $timedOut = $false
    Start-Sleep -Seconds 10
    while (Get-Process -Name $ProcName -ErrorAction SilentlyContinue) {
        if (((Get-Date) - $start).TotalSeconds -gt $TimeoutSec) { $timedOut = $true; break }
        Start-Sleep -Seconds 3
    }
    if ($timedOut) { Say "[$name] timed out after $TimeoutSec s, closing" Yellow; Stop-Game }
    $secs = [int]((Get-Date) - $start).TotalSeconds

    foreach ($f in "sdmp_host.log", "sdmp_client.log") {
        $p = Join-Path $ModDir $f
        if (Test-Path $p) { Copy-Item -LiteralPath $p -Destination $runDir }
    }
    $newCrashes = @(Get-CrashDirs | Where-Object { $before -notcontains $_ })
    foreach ($c in $newCrashes) {
        $ctx = Join-Path $c "CrashContext.runtime-xml"
        $who = "?"; $err = ""
        if (Test-Path $ctx) {
            $x = Get-Content -LiteralPath $ctx -Raw
            if ($x -match "sdmprole=host") { $who = "host" } elseif ($x -match "sdmprole=client") { $who = "client" }
            $err = [regex]::Match($x, "<ErrorMessage>(.*?)</ErrorMessage>", "Singleline").Groups[1].Value
            Copy-Item -LiteralPath $ctx -Destination (Join-Path $runDir "crash-$who.xml")
        }
        Say "[$name] CRASH ($who): $err" Red
    }

    $results = @(Read-Results $runDir)
    if (-not (Get-ChildItem -LiteralPath $runDir -Filter "sdmp_*.log")) {
        $fatal = Get-Ue4ssFatal
        if ($fatal) { Say "[$name] mod never loaded - UE4SS failed to start: $fatal" Red }
        else { Say "[$name] mod wrote no logs (did UE4SS load SDMPDiag?)" Red }
        $ue = Join-Path $GameDir "ue4ss\UE4SS.log"
        if (Test-Path $ue) { Copy-Item -LiteralPath $ue -Destination $runDir }
    }
    foreach ($r in $results) {
        $c = @{ PASS = "Green"; FAIL = "Red"; INFO = "Gray" }[$r.Verdict]
        Say ("  {0,-4} {1,-6} {2}" -f $r.Verdict, $r.Role, $r.Line) $c
    }
    $code = 0
    if ($results | Where-Object Verdict -eq "FAIL") { $code = 1 }
    elseif ($results.Count -eq 0 -or $newCrashes.Count -gt 0 -or $timedOut) { $code = 2 }
    $status = @{ 0 = "PASS"; 1 = "FAIL"; 2 = "NO RESULT" }[$code]
    if ($code -eq 2 -and $results.Count -gt 0 -and -not ($results | Where-Object Verdict -eq "FAIL")) { $status = "PASS?" }
    $summary = "[$name] $status in ${secs}s" + $(if ($newCrashes.Count) { ", $($newCrashes.Count) crash(es)" } else { "" }) +
               $(if ($timedOut) { ", timed out" } else { "" }) + " - logs in $runDir"
    Say $summary $(if ($code -eq 0) { "Green" } elseif ($code -eq 1) { "Red" } else { "Yellow" })
    ($summary, ($results | ForEach-Object { "$($_.Verdict) $($_.Role) $($_.Line)" })) |
        Out-File -LiteralPath (Join-Path $runDir "summary.txt") -Encoding utf8
    $script:LastSummary = $summary
    $script:LastResults = $results
    return $code
}

function Invoke-Suite([string[]]$names) {
    if (-not $names -or $names.Count -eq 0) { $names = $SuiteTests }
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $report = Join-Path $RunsDir "suite-$stamp.md"
    New-Item -ItemType Directory -Force -Path $RunsDir | Out-Null
    $lines = @("# Suite $stamp", "", "| Test | Result |", "|---|---|")
    $detail = @()
    $worst = 0
    foreach ($n in $names) {
        $code = Invoke-Test $n $false
        $lines += "| $n | $($script:LastSummary -replace '^\[\w+\] ', '' -replace ' - logs in .*$', '') |"
        $detail += "", "## $n", ""
        $detail += $script:LastResults | ForEach-Object { "- $($_.Verdict) ($($_.Role)) ``$($_.Line)``" }
        if ($code -gt $worst) { $worst = $code }
    }
    ($lines + $detail) | Out-File -LiteralPath $report -Encoding utf8
    Say "suite report: $report" Cyan
    Get-Content -LiteralPath $report | Select-Object -First ($names.Count + 4) | ForEach-Object { Say $_ }
    return $worst
}

function Invoke-Watch {
    $next = Join-Path $Stage "run_next.txt"
    $last = Join-Path $Stage "last_result.txt"
    New-Item -ItemType Directory -Force -Path $Stage | Out-Null
    Say "watching $next (Ctrl+C to stop). Write e.g. 'door', 'loot stay', 'suite', 'deploy', 'kill'." Cyan
    while ($true) {
        if (Test-Path $next) {
            $cmd = (Get-Content -LiteralPath $next -Raw).Trim()
            Remove-Item -LiteralPath $next -Force
            if ($cmd) {
                $parts = $cmd -split "\s+"
                Say "run_next: $cmd" Cyan
                try {
                    switch ($parts[0]) {
                        "deploy" { Invoke-Deploy; "deployed" | Out-File $last -Encoding utf8 }
                        "kill"   { Stop-Game; "killed" | Out-File $last -Encoding utf8 }
                        "suite"  { Invoke-Suite ($parts | Select-Object -Skip 1) | Out-Null
                                   Get-ChildItem $RunsDir -Filter "suite-*.md" | Sort-Object Name | Select-Object -Last 1 |
                                       Get-Content | Out-File $last -Encoding utf8 }
                        default  { Invoke-Test $parts[0] ($parts -contains "stay") | Out-Null
                                   if ($parts -contains "stay") { "started $cmd (stay)" | Out-File $last -Encoding utf8 }
                                   else { ($script:LastSummary, ($script:LastResults | ForEach-Object { "$($_.Verdict) $($_.Role) $($_.Line)" })) |
                                          Out-File $last -Encoding utf8 } }
                    }
                } catch { "ERROR $_" | Out-File $last -Encoding utf8; Say "ERROR $_" Red }
            }
        }
        Start-Sleep -Seconds 1
    }
}

switch ($Command.ToLower()) {
    "deploy" { Invoke-Deploy; exit 0 }
    "kill"   { Stop-Game; exit 0 }
    "test"   {
        if (-not $Rest -or -not $Rest[0]) { throw "usage: sdmp.ps1 test <name> [-Stay]" }
        $stayArg = $Stay -or ($Rest -contains "stay")
        exit (Invoke-Test $Rest[0] $stayArg)
    }
    "suite"  { exit (Invoke-Suite $Rest) }
    "watch"  { Invoke-Watch }
    "logs"   {
        $pat = if ($Rest -and $Rest[0]) { $Rest[0] } else { "RESULT" }
        foreach ($role in "host", "client") {
            $p = Join-Path $ModDir "sdmp_$role.log"
            if (Test-Path $p) { Select-String -LiteralPath $p -Pattern $pat | ForEach-Object { "$role  $($_.Line)" } }
        }
        exit 0
    }
    default  { Get-Content -LiteralPath $PSCommandPath -TotalCount 22 | Select-Object -Skip 1 | Write-Host }
}
