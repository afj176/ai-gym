# Install the packaged Windows app and open it, from the installer and from the portable ZIP.
param([Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version)
$ErrorActionPreference='Stop'
$artifacts=Join-Path (Split-Path $PSScriptRoot -Parent) 'artifacts'
$work=Join-Path ([IO.Path]::GetTempPath()) "aigym-release-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $work | Out-Null

function Test-App([string]$Exe,[string]$Name){
    if(-not(Test-Path -LiteralPath $Exe -PathType Leaf)){throw "${Name}: AiGym.exe is missing"}
    $found=(Get-Item -LiteralPath $Exe).VersionInfo.ProductVersion
    if(($found -split '\+')[0] -ne $Version){throw "${Name}: version is $found, not $Version"}
    $profileRoot=Join-Path $work "profile-$Name"
    $env:AIGYM_DATA_HOME=$profileRoot
    $app=Start-Process -FilePath $Exe -PassThru
    try{
        # A window within a minute, and still there ten seconds later.
        $deadline=(Get-Date).AddSeconds(60)
        do{Start-Sleep -Milliseconds 500;$app.Refresh()}until($app.HasExited -or $app.MainWindowHandle -ne 0 -or (Get-Date) -gt $deadline)
        if(-not $app.HasExited){Start-Sleep -Seconds 10;$app.Refresh()}
        $crash=Join-Path $profileRoot 'crash.txt'
        if(Test-Path -LiteralPath $crash){Get-Content -LiteralPath $crash | Out-Host;throw "${Name}: the app reported a crash"}
        if($app.HasExited){throw "${Name}: the app closed by itself (exit $($app.ExitCode))"}
        if($app.MainWindowHandle -eq 0){throw "${Name}: no window opened"}
    }finally{if(-not $app.HasExited){Stop-Process -Id $app.Id -Force;$app.WaitForExit()};$env:AIGYM_DATA_HOME=$null}
    Write-Output "PASS AI Gym $Version opens from the $Name"
}

try{
    $target=Join-Path $work 'installed'
    $setup=Start-Process -FilePath (Join-Path $artifacts "AiGym-$Version-Setup-x64.exe") -ArgumentList '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/NOICONS',"/DIR=`"$target`"","/LOG=`"$work\setup.log`"" -Wait -PassThru
    if($setup.ExitCode){Get-Content -LiteralPath "$work\setup.log" -Tail 40 -ErrorAction SilentlyContinue | Out-Host;throw "Setup failed (exit $($setup.ExitCode))"}
    Test-App (Join-Path $target 'AiGym.exe') 'installer'
    Start-Process -FilePath (Join-Path $target 'unins000.exe') -ArgumentList '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART' -Wait
    # The uninstaller finishes from a copy of itself.
    $deadline=(Get-Date).AddSeconds(60)
    while((Test-Path -LiteralPath (Join-Path $target 'AiGym.exe')) -and (Get-Date) -lt $deadline){Start-Sleep -Seconds 1}
    if(Test-Path -LiteralPath (Join-Path $target 'AiGym.exe')){throw 'Uninstalling left AiGym.exe behind'}

    Expand-Archive -LiteralPath (Join-Path $artifacts "AiGym-$Version-win-x64.zip") -DestinationPath "$work\zip"
    $exe=Get-ChildItem -LiteralPath "$work\zip" -Filter AiGym.exe -Recurse -File | Select-Object -First 1
    if(-not $exe){throw 'The portable ZIP has no AiGym.exe'}
    Test-App $exe.FullName 'portable ZIP'
}finally{Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue}
