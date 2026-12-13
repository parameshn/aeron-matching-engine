# run-failover.ps1
# Runs the whole failover scenario in this one terminal and prints PASS/FAIL per check.
# Run from the repository root:   .\docs\evidence\run-failover.ps1
#
# Phases: A baseline, B force-kill the leader, C old leader rejoins, snapshot on the
# current leader, D stop everything and restart with data kept.
# Expected hashes below are for v4.0.x (the v4.0 state hash). For v4.1 replace them with:
#   A cbbb52ce1dd0e198 (128)   B eed2d60df49f8cde (267)   C 10015a775a475abd (389)   D = run once to get it
# (the v4.1 hash for 4000 ops is not computed yet; see the README).

$ErrorActionPreference = 'Continue'
$Seed = 7
$Expect = @(
    @{ Phase = 'A'; From = 0;    To = 1000; Hash = 'ecc17e9e63989f2a'; Resting = 128 },
    @{ Phase = 'B'; From = 1000; To = 2000; Hash = '8e19089bb80fa2c2'; Resting = 267 },
    @{ Phase = 'C'; From = 2000; To = 3000; Hash = '52d5620609cec139'; Resting = 389 },
    @{ Phase = 'D'; From = 3000; To = 4000; Hash = '7c510803b1ac9ed9'; Resting = 490 }
)

$Root = (Get-Location).Path
if (-not (Test-Path (Join-Path $Root 'settings.gradle.kts'))) {
    throw "Run this from the repository root (settings.gradle.kts not found in $Root)"
}
$Evidence = Join-Path $Root 'docs\evidence'
$D = Join-Path $Evidence 'failover'
$Results = New-Object System.Collections.ArrayList

# ---------- helpers ----------
function Check($name, $ok, $detail) {
    $status = if ($ok) { 'PASS' } else { 'FAIL' }
    $line = "{0}  {1}  {2}" -f $status, $name, $detail
    [void]$Results.Add($line)
    if ($ok) { Write-Host $line -ForegroundColor Green } else { Write-Host $line -ForegroundColor Red }
}

function Get-NodeProcs($id) {
    $pattern = if ($null -eq $id) { 'engine\.cluster\.ClusterNode' } else { "engine\.cluster\.ClusterNode\s+$id\s*$" }
    Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'java.exe' -and $_.CommandLine -match $pattern }
}

function Stop-Node($id) {
    Get-NodeProcs $id | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Start-Node($id, $logName) {
    $log = Join-Path $D "$logName.log"
    Start-Process -FilePath cmd.exe -WindowStyle Hidden `
        -ArgumentList '/c', "gradle --console=plain :cluster:runNode -Pnode=$id -Plog=true" `
        -RedirectStandardOutput $log -RedirectStandardError "$log.err" | Out-Null
}

function Has-Leader($log) {
    (Test-Path $log) -and (Select-String -Path $log -Pattern 'role is now LEADER' -Quiet)
}

# Returns the id of the first node whose log shows LEADER, or $null on timeout.
function Wait-Leader($ids, $suffix, $timeoutSec) {
    $end = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $end) {
        foreach ($i in $ids) {
            if (Has-Leader (Join-Path $D "node$i$suffix.log")) { return $i }
        }
        Start-Sleep -Milliseconds 200
    }
    return $null
}

function Last-Hash($log) {
    if (-not (Test-Path $log)) { return '(no log)' }
    $m = Select-String -Path $log -Pattern 'hash=([0-9a-f]{16})' | Select-Object -Last 1
    if ($m) { return $m.Matches[0].Groups[1].Value } else { return '(none)' }
}

# Waits until the log's last hash equals $hash. Returns the last hash seen.
function Wait-Hash($log, $hash, $timeoutSec) {
    $end = (Get-Date).AddSeconds($timeoutSec)
    $h = Last-Hash $log
    while ($h -ne $hash -and (Get-Date) -lt $end) {
        Start-Sleep -Milliseconds 500
        $h = Last-Hash $log
    }
    return $h
}

function Stop-Stray-Clients {
    Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'VerifyingClient' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

# Runs VerifyingClient through Gradle without blocking on a lingering process.
# Retries only when the client could not connect (nothing was sent), never mid-stream.
# Returns a hashtable: Ok, Hash, Resting, Text.
function Invoke-Verify($from, $to, $name) {
    $log = Join-Path $D "$name.log"
    $result = @{ Ok = $false; Hash = ''; Resting = -1; Text = '' }
    for ($try = 1; $try -le 3; $try++) {
        Remove-Item $log, "$log.err" -ErrorAction SilentlyContinue
        $p = Start-Process -FilePath cmd.exe -WindowStyle Hidden -PassThru `
            -ArgumentList '/c', "gradle --console=plain :cluster:runVerify -Pseed=$Seed -Pfrom=$from -Pto=$to" `
            -RedirectStandardOutput $log -RedirectStandardError "$log.err"
        $end = (Get-Date).AddSeconds(300)
        $text = ''
        while ((Get-Date) -lt $end) {
            Start-Sleep -Seconds 1
            $text = ((Get-Content $log -Raw -ErrorAction SilentlyContinue) + (Get-Content "$log.err" -Raw -ErrorAction SilentlyContinue))
            if ($text -match 'VERIFIED seed|MISMATCH|TIMEOUT|FAILED|Exception|BUILD FAILED') { break }
            if ($p.HasExited) { break }
        }
        # Give Gradle a moment to exit by itself, then clean up whatever is left.
        if (-not $p.WaitForExit(20000)) {
            & taskkill /PID $p.Id /T /F 2>&1 | Out-Null
        }
        Stop-Stray-Clients
        $text = ((Get-Content $log -Raw -ErrorAction SilentlyContinue) + (Get-Content "$log.err" -Raw -ErrorAction SilentlyContinue))
        $result.Text = $text
        $m = [regex]::Match($text, 'VERIFIED seed=\d+ ops=\[(\d+),(\d+)\) replies matched=(\d+) reference hash=([0-9a-f]{16}) resting=(\d+)')
        if ($m.Success) {
            $result.Ok = $true
            $result.Hash = $m.Groups[4].Value
            $result.Resting = [int]$m.Groups[5].Value
            return $result
        }
        if ($text -match 'cluster connect timeout') {
            Write-Host "  client could not connect (try $try of 3), waiting 10 s and retrying" -ForegroundColor Yellow
            Start-Sleep -Seconds 10
            continue
        }
        break   # MISMATCH or mid-stream TIMEOUT: do not resend
    }
    return $result
}

function Check-Verify($phaseIndex, $res, $name) {
    $e = $Expect[$phaseIndex]
    $ok = $res.Ok -and $res.Hash -eq $e.Hash -and $res.Resting -eq $e.Resting
    $detail = "client $name ops [$($e.From),$($e.To)): got hash=$($res.Hash) resting=$($res.Resting), expected hash=$($e.Hash) resting=$($e.Resting)"
    Check "Phase $($e.Phase): every reply matched the reference book" $ok $detail
    if (-not $res.Ok) { Write-Host $res.Text }
}

# ---------- 0. clean start ----------
Write-Host "== Phase 0: clean start ==" -ForegroundColor Cyan
Get-NodeProcs $null | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Stop-Stray-Clients
Start-Sleep -Seconds 2
Remove-Item (Join-Path $Root 'cluster\cluster-data') -Recurse -Force -ErrorAction SilentlyContinue
if (Test-Path $D) {
    $old = Join-Path $Evidence ("failover-old-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Move-Item $D $old
    Write-Host "previous logs moved to $old"
}
New-Item -ItemType Directory -Force $D | Out-Null
if (Test-Path (Join-Path $Evidence 'record-environment.ps1')) {
    & (Join-Path $Evidence 'record-environment.ps1')
}

# ---------- A. baseline ----------
Write-Host "== Phase A: baseline ==" -ForegroundColor Cyan
0, 1, 2 | ForEach-Object { Start-Node $_ "node$_" }
$leader = Wait-Leader @(0, 1, 2) '' 120
if ($null -eq $leader) {
    Check 'Phase A: a leader was elected' $false "no LEADER line after 120 s; see $D\*.log.err"
    Get-NodeProcs $null | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    $Results | Out-File (Join-Path $D 'summary.txt') -Encoding utf8
    return
}
Start-Sleep -Seconds 5
$leaders = @(0, 1, 2 | Where-Object { Has-Leader (Join-Path $D "node$_.log") })
Check 'Phase A: exactly one leader' ($leaders.Count -eq 1) "leader nodes: $($leaders -join ',')"
$res = Invoke-Verify $Expect[0].From $Expect[0].To 'client-A'
Check-Verify 0 $res 'client-A'
foreach ($i in 0, 1, 2) {
    $h = Wait-Hash (Join-Path $D "node$i.log") $Expect[0].Hash 30
    Check "Phase A: node $i ends on the reference hash" ($h -eq $Expect[0].Hash) "node$i last hash=$h"
}

# ---------- B. force-kill the leader ----------
Write-Host "== Phase B: force-kill leader node $leader ==" -ForegroundColor Cyan
$survivors = @(0, 1, 2 | Where-Object { $_ -ne $leader })
$t0 = Get-Date
Stop-Node $leader
Start-Sleep -Milliseconds 500
$alive = @(Get-NodeProcs $leader)
Check "Phase B: node $leader JVM is dead" ($alive.Count -eq 0) "processes still running: $($alive.Count)"
$newLeader = Wait-Leader $survivors '' 90
$secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
Check 'Phase B: a survivor became leader' ($null -ne $newLeader) "new leader: node $newLeader, $secs s after the kill (one run)"
$res = Invoke-Verify $Expect[1].From $Expect[1].To 'client-B'
Check-Verify 1 $res 'client-B'
foreach ($i in $survivors) {
    $h = Wait-Hash (Join-Path $D "node$i.log") $Expect[1].Hash 30
    Check "Phase B: survivor node $i ends on the reference hash" ($h -eq $Expect[1].Hash) "node$i last hash=$h"
}
$claimants = @($survivors | Where-Object { Has-Leader (Join-Path $D "node$_.log") })
Check 'Phase B: exactly one survivor claims leader' ($claimants.Count -eq 1) "claimants: $($claimants -join ',')"

# ---------- C. old leader rejoins ----------
Write-Host "== Phase C: node $leader rejoins ==" -ForegroundColor Cyan
Start-Node $leader "node$leader-rejoin"
Start-Sleep -Seconds 15
$res = Invoke-Verify $Expect[2].From $Expect[2].To 'client-C'
Check-Verify 2 $res 'client-C'
$rejoinLog = Join-Path $D "node$leader-rejoin.log"
$h = Wait-Hash $rejoinLog $Expect[2].Hash 60
Check "Phase C: rejoined node $leader ends on the reference hash" ($h -eq $Expect[2].Hash) "node$leader-rejoin last hash=$h"
Check "Phase C: rejoined node $leader never logs LEADER" (-not (Has-Leader $rejoinLog)) "LEADER lines in $rejoinLog"
foreach ($i in $survivors) {
    $h = Wait-Hash (Join-Path $D "node$i.log") $Expect[2].Hash 30
    Check "Phase C: survivor node $i ends on the reference hash" ($h -eq $Expect[2].Hash) "node$i last hash=$h"
}

# ---------- snapshot on the current leader ----------
Write-Host "== Snapshot on node $newLeader ==" -ForegroundColor Cyan
& cmd.exe /c "gradle --console=plain :cluster:snapshot -Pnode=$newLeader" 2>&1 | Tee-Object (Join-Path $D 'snapshot.log') | Out-Null
$logsNow = @((Join-Path $D "node$leader-rejoin.log")) + @($survivors | ForEach-Object { Join-Path $D "node$_.log" })
$end = (Get-Date).AddSeconds(60)
$written = 0
while ((Get-Date) -lt $end) {
    $written = @($logsNow | Where-Object { (Test-Path $_) -and (Select-String -Path $_ -Pattern 'snapshot written' -Quiet) }).Count
    if ($written -ge 3) { break }
    Start-Sleep -Seconds 1
}
Check 'Snapshot: all three nodes wrote it' ($written -ge 3) "nodes with 'snapshot written': $written of 3"
$snapHashOk = @($logsNow | Where-Object { (Test-Path $_) -and (Select-String -Path $_ -Pattern "snapshot written.*hash=$($Expect[2].Hash)" -Quiet) }).Count
Check 'Snapshot: written at the phase C hash' ($snapHashOk -ge 3) "nodes whose snapshot hash=$($Expect[2].Hash): $snapHashOk of 3"

# ---------- D. full restart, data kept ----------
Write-Host "== Phase D: stop everything, restart with data kept ==" -ForegroundColor Cyan
0, 1, 2 | ForEach-Object { Stop-Node $_ }
Start-Sleep -Seconds 20
Check 'Phase D: all node JVMs stopped' (@(Get-NodeProcs $null).Count -eq 0) 'ClusterNode processes after stop'
0, 1, 2 | ForEach-Object { Start-Node $_ "node$_-restart" }
$l2 = Wait-Leader @(0, 1, 2) '-restart' 120
Check 'Phase D: a leader was elected after the restart' ($null -ne $l2) "leader: node $l2"
Start-Sleep -Seconds 10
$res = Invoke-Verify $Expect[3].From $Expect[3].To 'client-D'
Check-Verify 3 $res 'client-D'
foreach ($i in 0, 1, 2) {
    $h = Wait-Hash (Join-Path $D "node$i-restart.log") $Expect[3].Hash 30
    Check "Phase D: node $i ends on the reference hash" ($h -eq $Expect[3].Hash) "node$i-restart last hash=$h"
}
$loaded = @(0, 1, 2 | Where-Object { Select-String -Path (Join-Path $D "node$_-restart.log") -Pattern 'snapshot loaded' -Quiet }).Count
Write-Host "info: nodes that logged 'snapshot loaded' after the restart: $loaded of 3"

# ---------- wrap up ----------
Get-NodeProcs $null | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Select-String -Path (Join-Path $D 'node*.log') -Pattern 'role is now' | ForEach-Object { "$($_.Filename): $($_.Line)" } |
    Out-File (Join-Path $D 'roles.txt') -Encoding utf8
$Results | Out-File (Join-Path $D 'summary.txt') -Encoding utf8

$failed = @($Results | Where-Object { $_ -like 'FAIL*' }).Count
Write-Host ""
Write-Host "== Summary ==" -ForegroundColor Cyan
$Results | ForEach-Object { Write-Host $_ }
if ($failed -eq 0) {
    Write-Host "ALL $($Results.Count) CHECKS PASSED. Logs: $D" -ForegroundColor Green
} else {
    Write-Host "$failed of $($Results.Count) CHECKS FAILED. Logs: $D" -ForegroundColor Red
}
