param([Parameter(Mandatory)][ValidateSet("before","after")][string]$Variant)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
$runtime = ".runtime"
$project = (docker compose -f compose.perf.yml config --format json | ConvertFrom-Json).name
if ($project -notmatch '^stinv[a-z0-9]+$') { throw "Use an isolated stinv project (docs/04-inventory.md)" }
$backend = docker compose -f compose.perf.yml ps -q backend
if (!$backend) { throw "No benchmark backend" }
$envs = (docker inspect $backend | ConvertFrom-Json)[0].Config.Env
foreach ($flag in 'STARTICKET_INFRA_ENABLED=false','STARTICKET_REDIS_PRELOCK_ENABLED=false','STARTICKET_DEMO_ENABLED=false') {
    if ($envs -notcontains $flag) { throw "Expected $flag" }
}
$mount = "$((Resolve-Path $runtime).Path):/out"
$dest = "$runtime/final-$Variant"
New-Item -ItemType Directory $dest | Out-Null
# The two existing fixture groups provide disjoint inventory. Both builds use MySQL only.
$group = if ($Variant -eq "before") { "OLD" } else { "NEW" }
function Read-PerfSql([string]$Query) {
    $data = docker compose -f compose.perf.yml exec -T mysql mysql -N -B -ustarticket -pstarticket_dev starticket_perf -e $Query 2>$null
    if ($LASTEXITCODE) { throw "SQL failed" }
    return $data
}
function Read-Counters {
    $map = @{}
    Read-PerfSql "SHOW GLOBAL STATUS WHERE Variable_name IN ('Com_insert','Com_update','Com_select')" | ForEach-Object {
        $key, $value = $_ -split "`t"
        $map[$key] = [long]$value
    }
    if ($map.Count -ne 3) { throw "Missing counters" }
    return $map
}
$sql = @"
SELECT SUBSTRING_INDEX(SUBSTRING_INDEX(f.name,'-',2),'-',-1), SUBSTRING_INDEX(SUBSTRING_INDEX(f.name,'-',3),'-',-1), w.id, f.id,
CASE WHEN f.name LIKE '%-SINGLE-%' THEN 1 WHEN f.name LIKE '%-LIMITED-%' THEN 100 ELSE 1000 END
FROM st_performance f JOIN st_performance w ON w.name=REPLACE(f.name,'FORMAL','WARMUP')
WHERE f.name LIKE '$group-%-FORMAL' ORDER BY 2,5
"@
$matrix = Read-PerfSql $sql | ConvertFrom-Csv -Delimiter "`t" -Header Scenario,Round,WarmupPerformanceId,PerformanceId,ExpectedSold
if ($matrix.Count -ne 9) { throw "Expected nine formal runs" }
foreach ($row in $matrix) {
    $mode = $row.Scenario
    $id = [int]$row.PerformanceId
    $expected = [int]$row.ExpectedSold
    $key = "$mode-$($row.Round)"
    $warm = [int]$row.WarmupPerformanceId
    if ((Read-PerfSql "SELECT COUNT(*) FROM st_performance_seat WHERE performance_id IN ($warm,$id) AND status='AVAILABLE'") -ne '10000') { throw "Used inventory" }
    Get-Content "$runtime/seats.txt" -TotalCount $expected | Set-Content "$runtime/target.txt" -Encoding utf8NoBOM
    docker run --rm --network "${project}_default" -v $mount "${project}-driver" "@/out/warmup-tokens.txt" $warm "@/out/target.txt" 300 300 $mode "/out/final-$Variant/$key-warm.json" | Out-Null
    if ($LASTEXITCODE) { throw "Warmup failed" }
    $w = Get-Content "$dest/$key-warm.json" -Raw | ConvertFrom-Json
    if ($w.successCount -ne [Math]::Min($expected,300) -or $w.successCount + $w.conflictCount -ne 300) {
        throw "$key warmup failed"
    }
    $start = Read-Counters
    docker run --rm --network "${project}_default" -v $mount "${project}-driver" "@/out/tokens.txt" $id "@/out/target.txt" 300 1000 $mode "/out/final-$Variant/$key.json" | Out-Null
    if ($LASTEXITCODE) { throw "Load failed" }
    $end = Read-Counters
    $r = Get-Content "$dest/$key.json" -Raw | ConvertFrom-Json
    $sql = Read-PerfSql @"
SELECT COUNT(*), COUNT(DISTINCT i.seat_id), SUM(ps.status='LOCKED' AND ps.locked_order_no=o.order_no)
FROM st_order o JOIN st_order_item i ON i.order_id=o.id
JOIN st_performance_seat ps ON ps.id=i.performance_seat_id
  AND ps.performance_id=o.performance_id AND ps.seat_id=i.seat_id
WHERE o.performance_id=$id AND o.status='PENDING_PAYMENT'
"@
    $locks = Read-PerfSql "SELECT COUNT(*) FROM st_performance_seat WHERE performance_id=$id AND status='LOCKED'"
    if ($sql -ne "$expected`t$expected`t$expected" -or $locks -ne $expected -or $r.successCount -ne $expected -or $r.conflictCount -ne (1000-$expected)) { throw "$key failed: $sql locks=$locks $r" }
    [pscustomobject]@{
        run=$key; performance=$id; items=($sql -split "`t")[0]; distinctSeats=($sql -split "`t")[1]; matchedLocks=($sql -split "`t")[2]; locks=$locks
        selects=$end.Com_select-$start.Com_select; inserts=$end.Com_insert-$start.Com_insert; updates=$end.Com_update-$start.Com_update
    } | Export-Csv "$dest/checks.csv" -Append -NoTypeInformation
    Write-Host "$key $($r.statuses) $($r.throughput) req/s p95=$($r.p95Ms) p99=$($r.p99Ms)"
}
