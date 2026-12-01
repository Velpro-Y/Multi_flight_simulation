$ErrorActionPreference = 'Stop'

# Reuse a running workbench instead of starting a second MATLAB/API owner.
$portInUse = @([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() |
    Where-Object { $_.Port -eq 8000 }).Count -gt 0
if ($portInUse) {
    $existingApi = $null
    try {
        $existingApi = Invoke-RestMethod -Uri 'http://127.0.0.1:8000/openapi.json' -TimeoutSec 5
    } catch {
        # A busy or unrelated service must not be terminated automatically.
    }
    if ($existingApi.info.title -eq 'Multi Flight Simulation Demo') {
        Write-Host 'Multi Flight Simulation is already running.'
        Write-Host 'Workbench: http://127.0.0.1:8000/workbench/'
        Write-Host 'Reusing the existing service; no second server was started.'
        Write-Host 'Ctrl+C here cannot stop that background service.'
        Write-Host 'To stop it: powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\stop.ps1'
        return
    }
    throw 'Port 8000 is occupied by another or unresponsive service. Check its owner before restarting; an active simulation may be using it.'
}

$projectRoot = Split-Path -Parent $PSScriptRoot
$pythonExe = $env:MULTIFLIGHT_PYTHON

if ([string]::IsNullOrWhiteSpace($pythonExe)) {
    if ($env:CONDA_PREFIX -and (Test-Path (Join-Path $env:CONDA_PREFIX 'python.exe'))) {
        $pythonExe = Join-Path $env:CONDA_PREFIX 'python.exe'
    } elseif (Test-Path 'D:\Anaconda3\envs\airframe\python.exe') {
        $pythonExe = 'D:\Anaconda3\envs\airframe\python.exe'
    } else {
        $pythonExe = (Get-Command python -ErrorAction Stop).Source
    }
}

if (-not (Test-Path -LiteralPath $pythonExe -PathType Leaf)) {
    throw "未找到 Python：$pythonExe；请先激活 Conda 环境或设置 MULTIFLIGHT_PYTHON"
}

$env:PYTHONPATH = Join-Path $projectRoot 'src'

Set-Location -LiteralPath $projectRoot
Write-Host 'Starting in this terminal. Press Ctrl+C here to stop the server.'
& $pythonExe -m uvicorn multiflight.main:app --host 127.0.0.1 --port 8000

