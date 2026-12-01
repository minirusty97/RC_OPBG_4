#requires -version 5.1
$ErrorActionPreference='Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { Write-Host 'SKIP: native hub workflow requires Windows.';return }
$root=Split-Path $PSScriptRoot -Parent
$source=[IO.File]::ReadAllText((Join-Path $root 'Start-AssistenteIT.ps1'))
$temporary=Join-Path ([IO.Path]::GetTempPath()) ('hub-ui-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($temporary)
$probePath=Join-Path $root ('hub-ui-'+[guid]::NewGuid().ToString('N')+'.local.ps1')
function Replace-HubTestCall([string]$Old,[string]$New) {
    if (-not $source.Contains($Old)) { throw ('Hub workflow entry point not found: '+$Old) }
    $script:source=$source.Replace($Old,$New)
}
$restoreCall='            Initialize-AssistenteITModuleAccess -Module $Definition -ConfigPath $Config -SessionPath $SessionPath -WindowHandle $WindowHandle'
$fixtureRestore=@'
            & (Get-Module AssistenteIT.Core) {
                function script:Restore-AssistenteITGraphContext {
                    param($Path,$Authentication,$WindowHandle)
                    if (-not [IO.File]::Exists($Path) -or $WindowHandle -eq [IntPtr]::Zero) { throw 'The wrapper lost the session path or window handle.' }
                    [HubUiFixture]::Restores++
                    if ([HubUiFixture]::RestoreValid) {
                        Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
                        return [HubUiFixture]::Context
                    }
                }
            }
'@
Replace-HubTestCall $restoreCall ($fixtureRestore+[Environment]::NewLine+$restoreCall)
Replace-HubTestCall 'Start-AssistenteITGraphAccessProcess -InstallRoot $PSScriptRoot' 'Start-AssistenteITGraphAccessProcess -InstallRoot $fixtureAccessRoot'
Replace-HubTestCall '                ''Check'' { Get-AssistenteITUpdateStatus -CurrentVersion $Version }' '                ''Check'' { Get-Content -LiteralPath (Join-Path (Split-Path $Directory -Parent) ''fixture-update.json'') -Raw | ConvertFrom-Json }'
Replace-HubTestCall 'Get-AssistenteITAdStatus -ConfigPath $Config' '[pscustomobject]@{State=''Ready'';Text=''OK'';Detail=''Synthetic connection''}'
Replace-HubTestCall 'Get-AssistenteITGlpiStatus -ConfigPath $Config -EnvPath $EnvPath' @'
& {
    $fixture=Join-Path (Split-Path $Config -Parent) 'fixture-glpi.json'
    if ([IO.File]::Exists($fixture)) { Get-Content -LiteralPath $fixture -Raw | ConvertFrom-Json }
    else { [pscustomobject]@{State='NotConfigured';Detail='Synthetic GLPI settings'} }
}
'@
$probe=@'
        Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class HubUiFixture { public static object Context; public static int Restores; public static bool RestoreValid; public static bool RejectIntune; [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr handle,uint message,IntPtr w,IntPtr l); }'
        $sdkDirectory=Join-Path $paths.DataRoot 'FakeSdk/Microsoft.Graph.Authentication'
        [void][IO.Directory]::CreateDirectory($sdkDirectory)
        $fixtureSdk=[string]::Join([Environment]::NewLine,@(
            'function Get-MgContext { [CmdletBinding()]param() return [HubUiFixture]::Context }',
            'function Connect-MgGraph { throw "Interactive access must run in another process." }',
            'function Invoke-MgGraphRequest {',
            ' [CmdletBinding()]param($Method,$Uri,$OutputType,$Headers)',
            ' if ($Method -ne "GET") { throw "Unexpected write in hub verification." }',
            ' if ([HubUiFixture]::RejectIntune -and $Uri -like "*managedDevices?*") {',
            '   $failure=[InvalidOperationException]::new("Synthetic token rejection.")',
            '   $failure.Data["AssistenteIT.HttpStatus"]=401; throw $failure',
            ' }',
            ' [pscustomobject]@{value=@()}',
            '}',
            'Export-ModuleMember -Function Get-MgContext,Connect-MgGraph,Invoke-MgGraphRequest'
        ))
        [IO.File]::WriteAllText((Join-Path $sdkDirectory 'Microsoft.Graph.Authentication.psm1'),$fixtureSdk)
        $env:PSModulePath=(Split-Path $sdkDirectory -Parent)+[IO.Path]::PathSeparator+$env:PSModulePath
        $fixtureAccessRoot=Join-Path $paths.DataRoot 'access-host'
        [void][IO.Directory]::CreateDirectory((Join-Path $fixtureAccessRoot 'AssistenteIT'))
        $fixtureLogin=[string]::Join([Environment]::NewLine,@(
            '$ErrorActionPreference="Stop"',
            '$data=$env:ASSISTENTEIT_ACCESS_DATA_ROOT',
            'if ([IO.File]::Exists((Join-Path $data "block-access.txt"))) { Start-Sleep -Seconds 30; exit 2 }',
            '[IO.File]::WriteAllText((Join-Path $data "Config/graph-session.json"),"{}")',
            'exit 0'
        ))
        [IO.File]::WriteAllText((Join-Path $fixtureAccessRoot 'AssistenteIT/Start-GraphAccess.ps1'),$fixtureLogin)
        [HubUiFixture]::Context=[pscustomobject]@{
            AuthType='Delegated';TenantId='11111111-1111-4111-8111-111111111111';ClientId='22222222-2222-4222-8222-222222222222'
            Environment='Global';ContextScope='CurrentUser';Account='synthetic@example.invalid';AppName='Synthetic app'
            Scopes=@('Device.Read.All','DeviceManagementManagedDevices.Read.All','BitlockerKey.Read.All')
        }
        $configuration=Get-Content $paths.ConfigPath -Raw | ConvertFrom-Json
        $configuration.Graph.AuthenticationMode='Delegated'
        $configuration.Graph.TenantId=[HubUiFixture]::Context.TenantId
        $configuration.Graph.ClientId=[HubUiFixture]::Context.ClientId
        $configuration | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $paths.ConfigPath -Encoding UTF8
        $prerequisites.GraphAvailable=$true
        Set-AssistenteITHubStatus GraphSdk Ready 'Disponibile'
        function Wait-HubTest([scriptblock]$Done,[string]$Operation) {
            $clock=[Diagnostics.Stopwatch]::StartNew()
            do {
                [Windows.Forms.Application]::DoEvents()
                if (& $Done) { return }
                Start-Sleep -Milliseconds 30
            } until ($clock.Elapsed.TotalSeconds -ge 12)
            throw ('Hub test timed out: '+$Operation)
        }
        function Test-RoundedHubButton([Windows.Forms.Button]$Button) {
            $bitmap=[Drawing.Bitmap]::new($Button.Width,$Button.Height)
            try {
                $Button.DrawToBitmap($bitmap,$Button.ClientRectangle)
                $surface=[AssistenteIT.HubTheme]::Surface.ToArgb()
                foreach ($x in @(0,($bitmap.Width-1))) {
                    foreach ($y in @(0,($bitmap.Height-1))) {
                        if ($bitmap.GetPixel($x,$y).ToArgb() -ne $surface) { throw ('Button corner does not blend into the action band: '+$Button.Text) }
                    }
                }
            }
            finally { $bitmap.Dispose() }
        }
        $form.Show()
        try {
            [Windows.Forms.Application]::DoEvents()
            if ([AssistenteIT.WindowIdentity]::CurrentId() -ne 'AssistenteIT.Desktop' -or
                [AssistenteIT.WindowIdentity]::WindowId($form.Handle) -ne 'AssistenteIT.Desktop' -or $null -eq $form.Icon) { throw 'Stable window identity or icon is missing.' }
            $tabNames=@($moduleTabs.TabPages | ForEach-Object {$_.Name})
            if (($tabNames -join ',') -ne 'Category-Inventory,Category-Intune,Category-Maintenance,Category-Remote,Category-Settings' -or
                $moduleTabs.SelectedTab.Name -ne 'Category-Inventory' -or @($moduleTabs.TabPages | Where-Object Glyph -eq ([char]0)).Count) { throw 'The tool tabs, order or icons are incorrect.' }
            $moduleTabs.SelectedTab=$moduleTabs.TabPages['Category-Remote']
            if ($moduleTabs.SelectedTab.Name -ne 'Category-Inventory') { throw 'The coming-soon tab opened.' }
            if ($accessPanel.Parent -ne $components.Parent -or $accessPanel.Bottom -gt $components.Top -or $accessPanel.Width -ne $components.Width -or
                -not $accessPanel.GetControlFromPosition(0,0).Controls[0].Font.Equals($components.GetControlFromPosition(0,0).Controls[0].Font) -or
                $script:StatusRows.AD.Dot.Parent.Parent -ne $script:StatusRows['entra-read'].Dot.Parent.Parent -or
                $script:StatusRows.GLPI.Dot.Parent.Parent -ne $script:StatusRows['intune-read'].Dot.Parent.Parent) { throw 'Access and Components must be separate rows with matching fonts and access entries on a common background.' }
            $moduleTabs.SelectedTab=$settingsPage
            $searchDc=$settingsPage.Controls.Find('ExplorerSearchDc',$true)[0]
            $settings=$settingsPage.Controls.Find('SettingsSections',$true)[0]
            $settings.SelectedTab=$searchDc.Parent
            [Windows.Forms.Application]::DoEvents()
            if ($settings.SelectedTab.Text -ne 'Ricerca PC' -or $settingsPage.Controls.Find('ExplorerAllSearchDcs',$true).Count) { throw 'Search settings cannot select the main DC for the all-controller search.' }
            foreach ($id in @('OpenDataFolder','CancelSettings','SaveSettings')) { Test-RoundedHubButton $settingsPage.Controls.Find($id,$true)[0] }
            Test-RoundedHubButton $releaseButton
            $searchDc.Text='dc1.example.invalid'
            $settingsPage.Controls.Find('SaveSettings',$true)[0].PerformClick()
            $saved=Get-Content -LiteralPath $paths.ConfigPath -Raw | ConvertFrom-Json
            if ($saved.Search.DomainController -ne 'dc1.example.invalid' -or -not $saved.Search.AllDomainControllers) { throw 'Primary DC or multi-DC mode was not saved.' }
            $moduleTabs.SelectedTab=$moduleTabs.TabPages['Category-Inventory']
            $inventory=$script:ModuleButtons['computer-explorer']
            Start-AssistenteITSavedAccessCheck
            if ($inventory.Enabled -or -not $script:ModuleButtons['profile-cleanup'].Enabled -or $null -ne $script:LoginProcess -or
                $script:StatusRows['entra-read'].Value.Text -ne 'Accesso richiesto' -or [HubUiFixture]::Restores -ne 0) { throw 'A missing session started login, enabled Graph tools or disabled Windows tools.' }
            Write-Host 'PASS: native tabs, embedded settings, status rows, rounded controls and signed-out access.'

            [HubUiFixture]::RestoreValid=$true
            $accessButton.Enabled=$true
            $accessButton.PerformClick()
            if ($null -eq $script:LoginProcess -or $script:LoginProcess.Id -eq $PID) { throw 'Accesso did not launch a separate process.' }
            Wait-HubTest { $null -eq $script:LoginProcess -and $null -eq $script:AccessTask } 'confirmed access'
            if (-not $inventory.Enabled -or $script:ModuleAccessLabels['computer-explorer'].Text -ne 'Sola lettura' -or
                $script:Access.Account -ne 'synthetic@example.invalid' -or [HubUiFixture]::Restores -ne 1 -or
                $script:StatusRows['entra-read'].Value.Text -ne 'Scrittura negata' -or
                $script:StatusRows['intune-read'].Value.Text -ne 'Scrittura negata' -or
                $script:ModuleButtons['ring-manager'].Enabled) { throw 'The completed child did not restore the expected read-only access.' }
            foreach ($case in @(@{Restore=$false;Reject=$false;Enabled=$false},@{Restore=$true;Reject=$true;Enabled=$false},@{Restore=$true;Reject=$false;Enabled=$true})) {
                [HubUiFixture]::RestoreValid=$case.Restore
                [HubUiFixture]::RejectIntune=$case.Reject
                Start-AssistenteITSavedAccessCheck
                if ($inventory.Enabled -or $script:StatusRows['entra-read'].Value.Text -ne 'In verifica') { throw 'Old permissions were retained while checking the saved session.' }
                Wait-HubTest { $null -eq $script:AccessTask } 'silent restore'
                if ($inventory.Enabled -ne $case.Enabled -or $null -ne $script:LoginProcess -or [Windows.Forms.Application]::OpenForms.Count -ne 1) {
                    throw 'Silent startup opened login or mismatched the verified permissions.'
                }
            }
            if ([HubUiFixture]::Restores -ne 4) { throw 'The wrapper did not verify the saved session once per check.' }
            Write-Host 'PASS: separate login, silent restore and rejected sessions through the native wrapper.'

            Wait-HubTest { $null -eq $script:GlpiTask } 'initial GLPI status'
            if ($script:StatusRows.GLPI.Value.Text -ne 'Non configurato') { throw 'Unconfigured GLPI showed an available status.' }
            '{"State":"Ready","Account":"inventario.test","Detail":""}' | Set-Content -LiteralPath (Join-Path $paths.ConfigDirectory 'fixture-glpi.json') -Encoding UTF8
            Start-AssistenteITGlpiCheck
            Wait-HubTest { $null -eq $script:GlpiTask } 'GLPI status'
            if ($script:StatusRows.GLPI.Value.Text -ne 'OK' -or $hubToolTip.GetToolTip($script:StatusRows.GLPI.Value) -notlike '*inventario.test' -or
                $script:StatusRows.AD.Value.Text -ne 'OK') { throw 'GLPI account or AD status did not reach the access row.' }
            [IO.File]::WriteAllText((Join-Path $paths.ConfigDirectory 'fixture-glpi.json'),'invalid json')
            Start-AssistenteITGlpiCheck
            Wait-HubTest { $null -eq $script:GlpiTask } 'failed GLPI check'
            if ($script:StatusRows.AD.Value.Text -ne 'OK' -or $script:StatusRows.GLPI.Value.Text -ne 'Non disponibile') {
                throw 'An error checking GLPI replaced the verified AD status.'
            }
            foreach ($case in @(@{State='Closed';Text='Chiusa'},@{State='Offline';Text='Nessuna connessione'},@{State='Available';Text='Disponibile'})) {
                $update=$null
                if ($case.State -eq 'Available') { $update=@{Available=$true;Version='9.0.0'} }
                @{RepositoryState=$case.State;RepositoryDetail='Synthetic probe';Update=$update;UpdateDetail='Synthetic feed status'} |
                    ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $paths.DataRoot 'fixture-update.json') -Encoding UTF8
                Start-AssistenteITUpdateOperation Check
                Wait-HubTest { $null -eq $script:UpdateInvocation } 'stable repository and OTA status'
                if ($script:StatusRows.Repository.Value.Text -ne $case.Text -or $installUpdateButton.Visible -ne ($case.State -eq 'Available')) {
                    throw 'Repository and updater states are not independent or the stable update is missing.'
                }
            }
            Write-Host 'PASS: access and components report independent AD, GLPI, repository and stable update states.'

            $inventory.PerformClick()
            Wait-HubTest { @([Windows.Forms.Application]::OpenForms | Where-Object Text -like 'Computer Explorer*').Count -gt 0 } 'read-only inventory'
            $moduleWindow=[Windows.Forms.Application]::OpenForms | Where-Object Text -like 'Computer Explorer*' | Select-Object -First 1
            if ($moduleWindow.Text -notlike '*Sola lettura*' -or $accessButton.Enabled -or
                $moduleWindow.Controls.Find('DeleteComputers',$true)[0].Enabled -or $moduleWindow.Controls.Find('ArchiveBitLocker',$true)[0].Enabled) {
                throw 'Read-only inventory enables a write or an identity change.'
            }
            [void][HubUiFixture]::PostMessage($moduleWindow.Handle,0x0010,[IntPtr]::Zero,[IntPtr]::Zero)
            Wait-HubTest { (Get-AssistenteITOpenModules) -eq 0 } 'inventory cleanup'
            [IO.File]::Delete($paths.GraphSessionPath)
            [IO.File]::WriteAllText((Join-Path $paths.DataRoot 'block-access.txt'),'hold')
            $accessButton.Enabled=$true;$accessButton.PerformClick()
            $script:LoginProcess.Kill()
            Wait-HubTest { $null -eq $script:LoginProcess } 'interrupted child'
            if (-not $form.Visible -or $status.Text -notlike 'Accesso interrotto*') { throw 'Interrupting the child closed the wrapper or lost the outcome.' }
            Write-Host 'PASS: a read-only module preserves the verified session and closing Accesso leaves the wrapper open.'
        }
        finally { $form.Close() }
'@
Replace-HubTestCall '        $form.CreateControl(); $form.PerformLayout()' $probe
try {
    [IO.File]::WriteAllText($probePath,$source,[Text.UTF8Encoding]::new($true))
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell/v1.0/powershell.exe'
    $info.Arguments='-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "{0}" -DataRoot "{1}" -SmokeTestOutput "{2}"' -f $probePath,(Join-Path $temporary 'user'),(Join-Path $temporary 'ignored.json')
    $info.UseShellExecute=$false;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true;$info.CreateNoWindow=$true
    $info.EnvironmentVariables.Remove('ASSISTENTEIT_PREVIEW')
    $process=[Diagnostics.Process]::Start($info)
    try {
        $stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) { $process.Kill();throw 'Native hub workflow timed out.' }
        $out=$stdout.GetAwaiter().GetResult();$err=$stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw ('Hub workflow failed: '+$err+$out) }
        Write-Host $out
    }
    finally { $process.Dispose() }
}
finally {
    [IO.File]::Delete($probePath)
    $resolved=(Resolve-Path -LiteralPath $temporary).ProviderPath
    if ($resolved -ieq [IO.Path]::GetFullPath($temporary)) { Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue }
}
