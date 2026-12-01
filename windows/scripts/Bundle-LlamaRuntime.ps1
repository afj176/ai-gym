param([Parameter(Mandatory)][string]$Payload)
$ErrorActionPreference = 'Stop'
$manifest = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'LlamaRuntime.json') | ConvertFrom-Json
$tag = $manifest.Tag
$name = "llama-$tag-bin-win-cpu-x64.zip"
$asset = $manifest.Assets.$name
$cache = Join-Path (Split-Path $PSScriptRoot -Parent) 'artifacts/.llama-cache'
New-Item -ItemType Directory -Path $cache -Force | Out-Null
$archive = Join-Path $cache $name
function Verified($path) {
    (Test-Path -LiteralPath $path -PathType Leaf) -and
    (Get-Item -LiteralPath $path).Length -eq $asset.Size -and
    (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -eq $asset.Sha256
}
if (-not (Verified $archive)) {
    $partial = "$archive.$([guid]::NewGuid().ToString('N')).partial"
    try {
        $url = "https://github.com/ggml-org/llama.cpp/releases/download/$tag/$name"
        curl.exe --fail --silent --show-error --location --proto '=https' --retry 2 --output $partial $url
        if ($LASTEXITCODE -ne 0 -or -not (Verified $partial)) { throw "llama.cpp $tag CPU archive verification failed." }
        Move-Item -LiteralPath $partial -Destination $archive -Force
    }
    finally {
        if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
    }
}
$target = Join-Path $Payload "model-runtime/llama.cpp/$tag-cpu"
Expand-Archive -LiteralPath $archive -DestinationPath $target
if (-not (Test-Path -LiteralPath (Join-Path $target 'llama-server.exe') -PathType Leaf)) {
    throw 'The pinned CPU archive did not have the expected layout.'
}
# Keep the server and libraries it uses. The upstream archive also ships CLI, RPC and benchmark tools.
Get-ChildItem -LiteralPath $target -File | Where-Object {
    ($_.Extension -eq '.exe' -and $_.Name -ne 'llama-server.exe') -or
    ($_.Name -like '*-impl.dll' -and $_.Name -ne 'llama-server-impl.dll') -or $_.Name -eq 'ggml-rpc.dll'
} | Remove-Item
Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'licenses/LICENSE-llama.cpp.txt') -Destination $target
Write-Output "Bundled llama.cpp $tag CPU"
