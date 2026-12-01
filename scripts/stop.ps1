$ErrorActionPreference = 'Stop'

$listeners = @(Get-NetTCPConnection -State Listen -LocalPort 8000 -ErrorAction SilentlyContinue)
if (-not $listeners) {
    Write-Host 'Multi Flight Simulation is already stopped.'
    return
}
$ownerIds = @($listeners.OwningProcess | Sort-Object -Unique)
if ($ownerIds.Count -ne 1) {
    throw 'Multiple services use port 8000. Refusing to stop an unidentified process.'
}
$serverId = $ownerIds[0]
$server = Get-CimInstance Win32_Process -Filter "ProcessId = $serverId"
if ($server.Name -notmatch '^python(w)?\.exe$' -or
    $server.CommandLine -notmatch 'uvicorn\s+multiflight\.main:app') {
    throw 'Port 8000 is not owned by the Multi Flight Simulation Python server.'
}
$api = Invoke-RestMethod 'http://127.0.0.1:8000/openapi.json' -TimeoutSec 5
if ($api.info.title -ne 'Multi Flight Simulation Demo') {
    throw 'Unexpected API on port 8000; nothing was stopped.'
}
$health = Invoke-RestMethod 'http://127.0.0.1:8000/health' -TimeoutSec 5
$runs = @(Invoke-RestMethod 'http://127.0.0.1:8000/api/runs?limit=100' -TimeoutSec 5)
if ($health.simulation.active_run_id -or
    @($runs | Where-Object { $_.status -in @('running', 'queued', 'paused') }).Count -gt 0) {
    throw 'An experiment is active or queued. Finish it (or cancel a paused run) before stopping the server.'
}
# Recheck the owner immediately before stopping; never kill processes by name.
$current = Get-CimInstance Win32_Process -Filter "ProcessId = $serverId"
if (-not $current -or $current.CreationDate -ne $server.CreationDate) {
    throw 'The server process changed. Run this script again.'
}
Stop-Process -Id $serverId -ErrorAction Stop
Wait-Process -Id $serverId -Timeout 10 -ErrorAction SilentlyContinue
Write-Host "Stopped Multi Flight Simulation server (PID $serverId)."
Write-Host 'MATLAB desktop sessions were not stopped.'
Write-Host 'Start again with: powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\start.ps1'
