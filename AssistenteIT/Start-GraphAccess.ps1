#requires -version 5.1
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
$activity=$null
try {
    if ([string]::IsNullOrWhiteSpace($env:ASSISTENTEIT_ACCESS_DATA_ROOT)) { exit 1 }
    Import-Module (Join-Path $PSScriptRoot 'AssistenteIT.Core.psm1') -ErrorAction Stop
    Enable-AssistenteITDependencies $root
    $activity=Open-AssistenteITActivity
    $paths=Get-AssistenteITPaths $env:ASSISTENTEIT_ACCESS_DATA_ROOT
    $manifest=Read-AssistenteITManifest $root
    $definition=Get-AssistenteITAccessDefinition -Modules $manifest.Modules
    . (Join-Path $PSScriptRoot 'Graph.Access.ps1')
    $verified=Show-AssistenteITModuleAccess -InstallRoot $root -Module $definition -ConfigPath $paths.ConfigPath -VerifyOnly
    if ($null -eq $verified) { exit 2 }
    $reads=@($verified.Permissions | Where-Object Id -in @('entra-read','intune-read','groups-read'))
    if (-not @($reads | Where-Object OperationVerified).Count -or
        @($reads | Where-Object { $_.PSObject.Properties['SessionRejected'] -and $_.SessionRejected }).Count) { exit 1 }
    if (-not (Save-AssistenteITGraphSession -Path $paths.GraphSessionPath -Access $verified)) { exit 1 }
    exit 0
}
catch { exit 1 }
finally { if ($null -ne $activity) { $activity.Dispose() } }
