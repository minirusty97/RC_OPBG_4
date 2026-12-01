#requires -version 5.1
$ErrorActionPreference='Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { Write-Host 'SKIP: Graph settings UI requires Windows.';return }
$root=Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'AssistenteIT/AssistenteIT.Core.psm1') -Force
Import-Module (Join-Path $root 'DeviceModules.Core.psm1') -Force
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
. (Join-Path $root 'AssistenteIT/Hub.UI.ps1')
$temporary=Join-Path ([IO.Path]::GetTempPath()) ('graph-settings-'+[guid]::NewGuid().ToString('N'))
$paths=Initialize-AssistenteIT -InstallRoot $root -DataRoot $temporary
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Start-AssistenteIT.ps1'),[ref]$tokens,[ref]$errors)
foreach ($functionName in @('Initialize-AssistenteITSettingsPanel','Set-AssistenteITRingSettingsList')) {
    $definition=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName},$true)
    if ($null -eq $definition) { throw ('Native settings function missing: '+$functionName) }
    Set-Item ('Function:'+$functionName) $definition.Body.GetScriptBlock()
}
function Update-AssistenteITHubConfiguration {}
function Update-AssistenteITModuleAvailability {}
function Start-AssistenteITGlpiCheck {}
function Start-AssistenteITSavedAccessCheck {}
$status=[pscustomobject]@{Text=''}
$form=New-Object Windows.Forms.Form
$form.ClientSize=New-Object Drawing.Size(800,580)
$settingsPage=New-Object Windows.Forms.TabPage('Impostazioni')
$tabs=New-Object Windows.Forms.TabControl
$tabs.Dock='Fill'
$tabs.TabPages.Add($settingsPage)
$form.Controls.Add($tabs)
function Save-TestGraphSettings {
    param([switch]$LegacyCertificate)
    Initialize-AssistenteITSettingsPanel $settingsPage
    $settingsTabs=$settingsPage.Controls.Find('SettingsSections',$true)[0]
    $mode=$settingsPage.Controls.Find('GraphAuthenticationMode',$true)[0]
    $settingsTabs.SelectedTab=$mode.Parent
    [Windows.Forms.Application]::DoEvents()
    if ($mode.Parent.Text -ne 'Microsoft Graph' -or $mode.Items.Count -ne 2 -or
        $settingsPage.Controls.Find('GraphCertificateThumbprint',$true).Count -or
        $settingsPage.Controls.Find('GraphCertificateStore',$true).Count) { throw 'Removed certificate mode or controls are still exposed.' }
    if ($mode.SelectedIndex -ne 0) { throw 'Settings must show the user mode before the operator selects the app.' }
    if ($LegacyCertificate -and $settingsPage.Controls.Find('GraphAuthenticationHint',$true)[0].Text -notlike '*certificato*rimossa*') {
        throw 'Legacy certificate settings need a migration notice.'
    }
    $mode.SelectedIndex=1
    $tenant=$settingsPage.Controls.Find('GraphTenantId',$true)[0]
    $client=$settingsPage.Controls.Find('GraphClientId',$true)[0]
    if (-not $tenant.Enabled -or -not $client.Enabled) { throw 'Delegated identity fields are disabled.' }
    $tenant.Text='11111111-1111-4111-8111-111111111111'
    $client.Text='22222222-2222-4222-8222-222222222222'
    if ($settingsPage.Controls.Find('GraphRestrictionsHint',$true)[0].Text -notlike '*wrapper verifica accesso e permessi*') { throw 'Initial authentication verification is not explained in settings.' }
    $settingsPage.Controls.Find('SaveSettings',$true)[0].PerformClick()
}
try {
    $form.Show()
    Save-TestGraphSettings
    $saved=Get-Content $paths.ConfigPath -Raw | ConvertFrom-Json
    if ($saved.Graph.AuthenticationMode -ne 'Delegated' -or $saved.Graph.TenantId -ne '11111111-1111-4111-8111-111111111111' -or $saved.Graph.ClientId -ne '22222222-2222-4222-8222-222222222222' -or @($saved.Graph.PSObject.Properties).Count -ne 3 -or $saved.DomainControllers.Count -ne 5) { throw 'Native settings changed the delegated identity, retained certificate settings or changed the DCs.' }
    'PASS: the Microsoft Graph settings tab preserves the dedicated app and explains access verification.'
    Save-AssistenteITSettings -Paths $paths -DomainControllers $saved.DomainControllers -GlpiEnabled $false
    $again=Get-Content $paths.ConfigPath -Raw | ConvertFrom-Json
    if ($again.Graph.AuthenticationMode -ne 'Delegated' -or $again.Graph.ClientId -ne $saved.Graph.ClientId) { throw 'Saving unrelated settings erased the delegated configuration.' }
    $before=[Convert]::ToBase64String([IO.File]::ReadAllBytes($paths.ConfigPath))
    foreach ($bad in @(@{AuthenticationMode='Certificate'},@{AuthenticationMode='Delegated';TenantId=$saved.Graph.TenantId},@{AuthenticationMode='Delegated';TenantId=$saved.Graph.TenantId;ClientId='invalid'})) {
        $rejected=$false
        try { Save-AssistenteITSettings -Paths $paths -DomainControllers $saved.DomainControllers -GraphAuthentication $bad -UserToken 'must-not-be-saved' } catch { $rejected=$true }
        if (-not $rejected -or [Convert]::ToBase64String([IO.File]::ReadAllBytes($paths.ConfigPath)) -cne $before -or (Test-Path (Join-Path $paths.ConfigDirectory 'glpi-credentials.dpapi.json'))) { throw 'Invalid or removed authentication changed settings or token storage.' }
    }
    'PASS: delegated settings survive unrelated saves; invalid settings are rejected before writing.'
    $saved.Graph.AuthenticationMode='Certificate'
    $saved.Graph | Add-Member NoteProperty CertificateThumbprint 'obsolete-value'
    $saved.Graph | Add-Member NoteProperty CertificateStore 'obsolete-store'
    $saved | ConvertTo-Json -Depth 20 | Set-Content $paths.ConfigPath -Encoding UTF8
    Save-TestGraphSettings -LegacyCertificate
    $again=Get-Content $paths.ConfigPath -Raw | ConvertFrom-Json
    if ($again.Graph.AuthenticationMode -ne 'Delegated' -or @($again.Graph.PSObject.Properties).Count -ne 3) { throw 'Legacy settings were not replaced by the explicitly saved user mode.' }
    'PASS: a legacy certificate configuration can be replaced in the settings tab.'
}
finally {
    $form.Dispose()
    $resolved=(Resolve-Path -LiteralPath $temporary).ProviderPath
    if ($resolved -ieq [IO.Path]::GetFullPath($temporary)) { Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue }
}
