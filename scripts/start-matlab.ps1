param(
    [string]$MatlabExe = 'D:\Matlab2022a\bin\matlab.exe'
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$modelDirectory = Join-Path $projectRoot 'simulink'

if (-not (Test-Path -LiteralPath $MatlabExe -PathType Leaf)) {
    throw "MATLAB executable not found: $MatlabExe. Pass its path with -MatlabExe."
}

# Keep temporary model copies and diagnostic files on the project drive.
$tempDirectory = Join-Path $projectRoot ('data\matlab-temp\' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $tempDirectory -Force | Out-Null
$env:TEMP = $tempDirectory
$env:TMP = $tempDirectory
& $MatlabExe -sd $modelDirectory -r 'disp(tempdir); matlab.engine.shareEngine'
