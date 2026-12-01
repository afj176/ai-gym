param([Parameter(Mandatory)][string]$Payload)
$ErrorActionPreference = 'Stop'
$appRoot = Split-Path $PSScriptRoot -Parent
$cache = Join-Path $appRoot 'artifacts/.python-bootstrap-cache'
$dest = Join-Path $Payload 'model-runtime/python-bootstrap'
New-Item -ItemType Directory -Path $cache,$dest -Force | Out-Null

function Get-VerifiedAsset([string]$FileName, [string]$Url, [long]$Size, [string]$Sha256) {
    $cached = Join-Path $cache $FileName
    function Match($path) {
        (Test-Path -LiteralPath $path -PathType Leaf) -and
        (Get-Item -LiteralPath $path).Length -eq $Size -and
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -eq $Sha256
    }
    if (-not (Match $cached)) {
        $partial = "$cached.$([guid]::NewGuid().ToString('N')).partial"
        try {
            curl.exe --fail --silent --show-error --location --proto '=https' --retry 2 --output $partial $Url
            if ($LASTEXITCODE -ne 0 -or -not (Match $partial)) { throw "Python bootstrap archive verification failed for $FileName." }
            Move-Item -LiteralPath $partial -Destination $cached -Force
        } finally {
            if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
        }
    }
    $cached
}

$uv = Get-VerifiedAsset 'uv-0.13.5-x64.zip' 'https://github.com/astral-sh/uv/releases/download/0.13.5/uv-x86_64-pc-windows-msvc.zip' 15264056 'a38b8d1902b7cfbc76b423ba1bb456f623f42064cdc72628b6075b89afd1019a'
$python = Get-VerifiedAsset 'cpython-3.12.16-x64.tar.gz' 'https://github.com/astral-sh/python-build-standalone/releases/download/20261124/cpython-3.12.16%2B20261124-x86_64-pc-windows-msvc-install_only_stripped.tar.gz' 22388338 '96694b50dcfde13d56e40346ddaa552a9cd650290e9b933cecf83c1d82226960'
Add-Type -AssemblyName System.IO.Compression
$zip = [IO.Compression.ZipFile]::OpenRead($uv)
try {
    $entry = @($zip.Entries | Where-Object Name -eq 'uv.exe')
    if ($entry.Count -ne 1) { throw 'The pinned uv archive does not have exactly one uv.exe.' }
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry[0], (Join-Path $dest 'uv.exe'))
} finally { $zip.Dispose() }
Copy-Item -LiteralPath $python -Destination (Join-Path $dest 'cpython.tar.gz')
Copy-Item -LiteralPath (Join-Path $appRoot 'licenses/LICENSE-uv-MIT.txt') -Destination $dest
Write-Output 'Bundled verified uv 0.13.5 and CPython 3.12.16'
