#requires -version 5.1
[CmdletBinding()]
param([string]$DataRoot, [string]$SmokeTestOutput)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or [Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Avviare la suite su Windows con powershell.exe -STA.' }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
. (Join-Path $PSScriptRoot 'AssistenteIT/Hub.UI.ps1')
Import-Module (Join-Path $PSScriptRoot 'AssistenteIT/AssistenteIT.Core.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'AssistenteIT/AssistenteIT.Update.psm1') -ErrorAction Stop
Enable-AssistenteITDependencies $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'DeviceModules.Core.psm1') -ErrorAction Stop
. (Join-Path $PSScriptRoot 'AssistenteIT/GroupPicker.UI.ps1')
$manifest = Read-AssistenteITManifest $PSScriptRoot
$isPreview=$env:ASSISTENTEIT_PREVIEW -eq '1'
$activity = Open-AssistenteITActivity
$paths = Initialize-AssistenteIT -InstallRoot $PSScriptRoot -DataRoot $DataRoot
Initialize-AssistenteITWindowIdentity -InstallRoot $PSScriptRoot
$prerequisites = Get-AssistenteITPrerequisites

function Initialize-AssistenteITSettingsPanel {
    param([Windows.Forms.TabPage]$Page)
    $settings = Get-Content -LiteralPath $paths.ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $dcLabel = New-Object Windows.Forms.Label; $dcLabel.Text='Domain Controller, uno per riga'; $dcLabel.SetBounds(18, 16, 580, 24)
    $dcBox = New-Object Windows.Forms.TextBox; $dcBox.Multiline=$true; $dcBox.ScrollBars='Vertical'; $dcBox.SetBounds(18, 44, 590, 105)
    $dcBox.Lines = [string[]]@($settings.DomainControllers)
    $glpiCheck = New-Object Windows.Forms.CheckBox; $glpiCheck.Text='Abilita GLPI'; $glpiCheck.Checked=[bool]$settings.Glpi.Enabled; $glpiCheck.SetBounds(18, 163, 180, 25)
    $urlLabel = New-Object Windows.Forms.Label; $urlLabel.Text='URL API GLPI (esempio: https://server/glpi/apirest.php)'; $urlLabel.SetBounds(18, 198, 590, 24)
    $urlBox = New-Object Windows.Forms.TextBox; $urlBox.Text=[string]$settings.Glpi.BaseUri; $urlBox.SetBounds(18, 225, 590, 25)
    $appCheck = New-Object Windows.Forms.CheckBox; $appCheck.Text='Usa App token'; $appCheck.Checked=[bool]$settings.Glpi.UseAppToken; $appCheck.SetBounds(18, 263, 220, 25)
    $userLabel = New-Object Windows.Forms.Label; $userLabel.Text='User token GLPI'; $userLabel.SetBounds(18, 306, 145, 24)
    $userBox = New-Object Windows.Forms.TextBox; $userBox.UseSystemPasswordChar=$true; $userBox.SetBounds(170, 303, 438, 25)
    $appLabel = New-Object Windows.Forms.Label; $appLabel.Text='App token GLPI'; $appLabel.SetBounds(18, 348, 145, 24)
    $appBox = New-Object Windows.Forms.TextBox; $appBox.UseSystemPasswordChar=$true; $appBox.SetBounds(170, 345, 438, 25)
    $hint = New-Object Windows.Forms.Label; $hint.Text='Lascia vuoti i token per conservare quelli salvati. I token sono cifrati da Windows per il tuo account su questo PC.'; $hint.SetBounds(18, 393, 590, 42)
    $graphProperty=$settings.PSObject.Properties['Graph']
    $graphSettings=$null;if ($null -ne $graphProperty) { $graphSettings=$graphProperty.Value }
    # Let old certificate configurations be edited without authenticating as
    # another identity. The operator must explicitly select and save a user mode.
    $removedCertificate=$false
    if ($null -ne $graphSettings) {
        $oldMode=$graphSettings.PSObject.Properties['AuthenticationMode']
        if ($null -ne $oldMode -and $oldMode.Value -eq 'Certificate') {
            $removedCertificate=$true
            $graphSettings=$graphSettings | Select-Object AuthenticationMode,TenantId,ClientId
            $graphSettings.AuthenticationMode='Interactive'
        }
    }
    $graph=ConvertTo-ExplorerGraphAuthentication $graphSettings
    $settingsTabs=New-AssistenteITHubTabs -Secondary;$settingsTabs.Name='SettingsSections'
    $generalPage=New-AssistenteITHubPage 'GLPI / AD' 0xE968
    $graphPage=New-AssistenteITHubPage 'Microsoft Graph' 0xE753
    $settingsTabs.TabPages.AddRange(@($generalPage,$graphPage))
    $modeLabel=New-Object Windows.Forms.Label;$modeLabel.Text='Autenticazione Microsoft Graph';$modeLabel.SetBounds(18,18,550,24)
    $modeBox=New-Object Windows.Forms.ComboBox;$modeBox.Name='GraphAuthenticationMode';$modeBox.DropDownStyle='DropDownList';$modeBox.SetBounds(18,44,550,25)
    [void]$modeBox.Items.Add('Accesso utente (app Microsoft)');[void]$modeBox.Items.Add('Accesso delegato (app dedicata)')
    $modeBox.SelectedIndex=0;if ($graph.AuthenticationMode -eq 'Delegated') { $modeBox.SelectedIndex=1 }
    $tenantLabel=New-Object Windows.Forms.Label;$tenantLabel.Text='Directory (Tenant) ID';$tenantLabel.SetBounds(18,88,550,24)
    $tenantBox=New-Object Windows.Forms.TextBox;$tenantBox.Name='GraphTenantId';$tenantBox.Text=$graph.TenantId;$tenantBox.SetBounds(18,112,550,25)
    $clientLabel=New-Object Windows.Forms.Label;$clientLabel.Text='Application (Client) ID';$clientLabel.SetBounds(18,150,550,24)
    $clientBox=New-Object Windows.Forms.TextBox;$clientBox.Name='GraphClientId';$clientBox.Text=$graph.ClientId;$clientBox.SetBounds(18,174,550,25)
    $graphHint=New-Object Windows.Forms.Label;$graphHint.Name='GraphAuthenticationHint';$graphHint.SetBounds(18,220,550,100)
    $modeBox.Tag=@{Tenant=$tenantBox;Client=$clientBox;Hint=$graphHint;RemovedCertificate=$removedCertificate}
    $updateGraphMode={
        param($sender)
        $fields=$sender.Tag
        $fields.Tenant.Enabled=$sender.SelectedIndex -eq 1
        $fields.Client.Enabled=$fields.Tenant.Enabled
        if ($sender.SelectedIndex -eq 1) {
            $fields.Hint.Text='Accedi con l''account aziendale e con gli ambiti delegati dell''app dedicata. Le operazioni dipendono dai ruoli Entra e Intune del tecnico.'
        }
        else {
            $fields.Hint.Text='Accesso con l''app Microsoft Graph PowerShell e la cache del profilo Windows.'
        }
        if ($fields.RemovedCertificate) { $fields.Hint.Text='La modalità con certificato è stata rimossa. '+$fields.Hint.Text }
    }
    $modeBox.Add_SelectedIndexChanged($updateGraphMode)
    & $updateGraphMode $modeBox
    $restrictionsHint=New-Object Windows.Forms.Label;$restrictionsHint.Name='GraphRestrictionsHint';$restrictionsHint.Text='Il wrapper verifica accesso e permessi prima di aprire ogni modulo. Con l''app dedicata vengono usati i consensi gia concessi; nessuna funzione richiede nuovi permessi durante l''uso.';$restrictionsHint.SetBounds(18,340,550,70)
    $graphPage.Controls.AddRange(@($modeLabel,$modeBox,$tenantLabel,$tenantBox,$clientLabel,$clientBox,$graphHint,$restrictionsHint))
    $hybridSettings=(Read-DmSettings $paths.ConfigPath HybridJoin -SettingsOnly).Options
    $ringSettings=(Read-DmSettings $paths.ConfigPath RingManager -SettingsOnly).Options
    $hybridPage=New-AssistenteITHubPage 'Hybrid Join' 0xE71B
    $ringPage=New-AssistenteITHubPage 'Ring Intune' 0xE8FD
    $settingsTabs.TabPages.AddRange(@($hybridPage,$ringPage))
    $searchSettings=Get-DmValue $settings 'Search'
    $searchPage=New-AssistenteITHubPage 'Ricerca PC' 0xE721
    [void]$settingsTabs.TabPages.Add($searchPage)
    $searchDcLabel=New-Object Windows.Forms.Label;$searchDcLabel.Text='DC principale (uno dei DC configurati in GLPI / AD)';$searchDcLabel.SetBounds(18,18,560,30)
    $searchDc=New-Object Windows.Forms.TextBox;$searchDc.Name='ExplorerSearchDc';$searchDc.Text=[string](Get-DmValue $searchSettings 'DomainController' '');$searchDc.SetBounds(18,55,560,25)
    $searchHint=New-Object Windows.Forms.Label;$searchHint.Text='La ricerca consulta tutti i DC configurati. Il DC principale viene interrogato per primo e fornisce i dati per il confronto dei GUID Hybrid. Lasciare vuoto per scegliere automaticamente dc1 o srvdc1, oppure il primo DC dell''elenco.';$searchHint.SetBounds(18,100,560,110)
    $searchPage.Controls.AddRange(@($searchDcLabel,$searchDc,$searchHint))
    $hybridServerLabel=New-Object Windows.Forms.Label;$hybridServerLabel.Text='Server AD (vuoto: primo DC configurato)';$hybridServerLabel.SetBounds(18,18,560,24)
    $hybridServer=New-Object Windows.Forms.TextBox;$hybridServer.Name='HybridAdServer';$hybridServer.Text=[string]$hybridSettings.AdServer;$hybridServer.SetBounds(18,44,560,25)
    $scopeLabel=New-Object Windows.Forms.Label;$scopeLabel.Text='Profondita ricerca OU';$scopeLabel.SetBounds(18,84,560,24)
    $scopeBox=New-Object Windows.Forms.ComboBox;$scopeBox.Name='HybridSearchScope';$scopeBox.DropDownStyle='DropDownList';$scopeBox.SetBounds(18,110,560,25)
    [void]$scopeBox.Items.AddRange(@('Subtree','OneLevel','Base'));$scopeBox.SelectedItem=[string]$hybridSettings.SearchScope
    $ouLabel=New-Object Windows.Forms.Label;$ouLabel.Text='OU, una per riga (DN relativo al dominio oppure completo)';$ouLabel.SetBounds(18,151,325,24)
    $ouBox=New-Object Windows.Forms.TextBox;$ouBox.Name='HybridTargetOus';$ouBox.Multiline=$true;$ouBox.ScrollBars='Vertical';$ouBox.SetBounds(18,178,560,230);$ouBox.Lines=[string[]]$hybridSettings.TargetOus
    $hybridHint=New-Object Windows.Forms.Label;$hybridHint.Text='La lettura AD usa l''account Windows corrente. Le registrazioni Hybrid sono confrontate anche tramite GUID; la pulizia seleziona solo Workplace.';$hybridHint.SetBounds(18,423,560,52)
    $importOus=New-Object Windows.Forms.Button;$importOus.Name='ImportHybridOus';$importOus.Text='Importa OU dallo script';$importOus.SetBounds(360,145,218,30)
    $importOus.Tag=@{Ous=$ouBox;Server=$hybridServer}
    $importOus.Add_Click({
        param($sender)
        $openScript=New-Object Windows.Forms.OpenFileDialog
        $openScript.Filter='Script PowerShell (*.ps1)|*.ps1'
        $openScript.Title='Seleziona lo script Hybrid Join originale'
        try {
            if ($openScript.ShowDialog($form) -eq 'OK') {
                $imported=Read-DmHybridScriptDefaults -Path $openScript.FileName
                $sender.Tag.Ous.Lines=[string[]]$imported.TargetOus
                if ($imported.AdServer) { $sender.Tag.Server.Text=$imported.AdServer }
            }
        }
        catch { [void][Windows.Forms.MessageBox]::Show($form,$_.Exception.Message,'Importazione OU','OK','Error') }
        finally { $openScript.Dispose() }
    })
    $hybridPage.Controls.AddRange(@($hybridServerLabel,$hybridServer,$scopeLabel,$scopeBox,$ouLabel,$ouBox,$importOus,$hybridHint))
    $ringSelection=@{Groups=@($ringSettings.Groups)}
    $groupHint=New-Object Windows.Forms.Label;$groupHint.Text='Scegliere i gruppi da controllare e quelli modificabili (inserimenti e rimozioni confermate). I gruppi scelti vengono salvati per ID. Nessun gruppo e preselezionato; includi solo quelli che vuoi controllare.';$groupHint.SetBounds(18,18,560,65)
    $chooseGroups=New-Object Windows.Forms.Button;$chooseGroups.Name='ChooseRingGroups';$chooseGroups.Text='Seleziona gruppi da Entra';$chooseGroups.SetBounds(18,94,270,34)
    $selectedGroups=New-Object Windows.Forms.TextBox;$selectedGroups.Name='SelectedRingGroups';$selectedGroups.Multiline=$true;$selectedGroups.ReadOnly=$true;$selectedGroups.ScrollBars='Vertical';$selectedGroups.SetBounds(18,145,560,300)
    $chooseGroups.Tag=@{Selection=$ringSelection;Display=$selectedGroups}
    Set-AssistenteITRingSettingsList $chooseGroups.Tag
    $chooseGroups.Add_Click({
        param($sender)
        $entry=@($manifest.Modules | Where-Object Id -eq 'ring-manager')[0]
        $verified=Get-AssistenteITModuleAccess -Module $entry -Access $script:Access
        $picked=Show-AssistenteITGroupPicker -Configured $sender.Tag.Selection.Groups -Access $verified -Owner $form -InstallRoot $PSScriptRoot
        if ($null -ne $picked) { $sender.Tag.Selection.Groups=@($picked);Set-AssistenteITRingSettingsList $sender.Tag }
    })
    $ringPage.Controls.AddRange(@($groupHint,$chooseGroups,$selectedGroups))
    $save=New-AssistenteITHubButton 'Salva' 95 -Primary;$save.Name='SaveSettings'
    $cancel=New-AssistenteITHubButton 'Annulla' 95;$cancel.Name='CancelSettings'
    $dataButton=New-AssistenteITHubButton 'Cartella dati' 125
    $dataButton.Name='OpenDataFolder'
    $dataButton.Add_Click({ [void][Diagnostics.Process]::Start('explorer.exe', ('"'+$paths.DataRoot+'"')) })
    $cancel.Add_Click({
        $moduleTabs.SelectedIndex=0
        Initialize-AssistenteITSettingsPanel $settingsPage
    })
    $save.Tag=@{
        Mode=$modeBox;Tenant=$tenantBox;Client=$clientBox;SearchDc=$searchDc;HybridServer=$hybridServer
        Scope=$scopeBox;Ous=$ouBox;Rings=$ringSelection;DomainControllers=$dcBox;Url=$urlBox
        GlpiEnabled=$glpiCheck;UseAppToken=$appCheck;UserToken=$userBox;AppToken=$appBox
    }
    $save.Add_Click({
        param($sender)
        $fields=$sender.Tag
        try {
            $before=[IO.File]::ReadAllText($paths.ConfigPath)
            $mode='Interactive';if ($fields.Mode.SelectedIndex -eq 1) { $mode='Delegated' }
            $settingsArgs=@{
                Paths=$paths;DomainControllers=$fields.DomainControllers.Lines;GlpiBaseUri=$fields.Url.Text
                GlpiEnabled=$fields.GlpiEnabled.Checked;UseAppToken=$fields.UseAppToken.Checked
                UserToken=$fields.UserToken.Text;AppToken=$fields.AppToken.Text
                GraphAuthentication=[pscustomobject]@{AuthenticationMode=$mode;TenantId=$fields.Tenant.Text;ClientId=$fields.Client.Text}
                SearchSettings=[pscustomobject]@{DomainController=$fields.SearchDc.Text;AllDomainControllers=$true}
                HybridJoinSettings=[pscustomobject]@{AdServer=$fields.HybridServer.Text;SearchScope=[string]$fields.Scope.SelectedItem;TargetOus=@($fields.Ous.Lines | Where-Object { $_.Trim() })}
                RingManagerSettings=[pscustomobject]@{Groups=@($fields.Rings.Groups)}
            }
            Save-AssistenteITSettings @settingsArgs
            $fields.UserToken.Clear();$fields.AppToken.Clear()
            Update-AssistenteITHubConfiguration
            Update-AssistenteITModuleAvailability
            Start-AssistenteITGlpiCheck
            if ($before -cne [IO.File]::ReadAllText($paths.ConfigPath)) { Start-AssistenteITSavedAccessCheck }
            $status.Text='Impostazioni salvate.'
        }
        catch { [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Impostazioni', 'OK', 'Error') }
    })
    $generalPage.Controls.AddRange(@($dcLabel,$dcBox,$glpiCheck,$urlLabel,$urlBox,$appCheck,$userLabel,$userBox,$appBox,$hint))
    foreach ($subpage in $settingsTabs.TabPages) { $subpage.AutoScroll=$true;$subpage.BackColor=$hubColors.Surface }
    $settingsLayout=New-Object Windows.Forms.TableLayoutPanel
    $settingsLayout.Dock='Fill';$settingsLayout.ColumnCount=1;$settingsLayout.RowCount=2
    [void]$settingsLayout.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',100)))
    [void]$settingsLayout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Percent',100)))
    [void]$settingsLayout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute',54)))
    $actions=New-Object AssistenteIT.HubSurface
    $actions.Dock='Fill';$actions.DividerAbove=$true
    $actions.Margin=New-Object Windows.Forms.Padding(0)
    $actions.Padding=New-Object Windows.Forms.Padding(9,5,9,5)
    $actions.ColumnCount=2;$actions.RowCount=1
    [void]$actions.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',100)))
    [void]$actions.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('AutoSize')))
    $dataButton.Anchor='Left'
    $saveButtons=New-Object Windows.Forms.FlowLayoutPanel
    $saveButtons.AutoSize=$true;$saveButtons.WrapContents=$false;$saveButtons.BackColor=[Drawing.Color]::Transparent
    $saveButtons.Margin=New-Object Windows.Forms.Padding(0)
    $saveButtons.Controls.AddRange(@($cancel,$save))
    $actions.Controls.Add($dataButton,0,0);$actions.Controls.Add($saveButtons,1,0)
    $settingsLayout.Controls.Add($settingsTabs,0,0);$settingsLayout.Controls.Add($actions,0,1)
    foreach ($control in @($Page.Controls)) { $control.Dispose() }
    $Page.Controls.Add($settingsLayout)
}

function Set-AssistenteITRingSettingsList {
    param($Fields)
    $Fields.Display.Text=(@($Fields.Selection.Groups | ForEach-Object {
        $mode='solo controllo';if ($_.CanAssign) { $mode='controllo e modifica' }
        $_.Label+' | '+$_.Name+' | '+$mode
    }) -join [Environment]::NewLine)
}

function Update-AssistenteITHubConfiguration {
    $script:ModuleConfiguration=@{}
    try {
        $hybrid=(Read-DmSettings $paths.ConfigPath HybridJoin -SettingsOnly).Options
        $ring=(Read-DmSettings $paths.ConfigPath RingManager -SettingsOnly).Options
        if (-not $prerequisites.ActiveDirectoryAvailable) { $script:ModuleConfiguration['hybrid-join']='RSAT AD mancante' }
        elseif (-not @($hybrid.TargetOus | Where-Object { $_ }).Count) { $script:ModuleConfiguration['hybrid-join']='OU non configurate' }
        if (-not @($ring.Groups | Where-Object { $_ }).Count) { $script:ModuleConfiguration['ring-manager']='Gruppi ring non configurati' }
    }
    catch {
        $script:ModuleConfiguration['hybrid-join']='Configurazione non valida'
        $script:ModuleConfiguration['ring-manager']='Configurazione non valida'
    }
}

$script:UpdateWorker=$null; $script:UpdatePipeline=$null; $script:UpdateInvocation=$null
$script:UpdateInfo=$null; $script:DownloadedUpdate=$null; $script:UpdateOperation=''
$script:UpdateQueue=New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$script:ModuleTasks=New-Object 'System.Collections.Generic.List[object]'
$script:Access=$null
$script:AccessTask=$null
$script:AccessChecking=$false
$script:GlpiTask=$null
$script:GlpiRecheck=$false
$script:LoginProcess=$null
$accessItems=[ordered]@{AD='Connessione AD';'entra-read'='Entra ID';'intune-read'='Intune';GLPI='GLPI'}
Update-AssistenteITHubConfiguration
$script:ModuleButtons=@{}
$script:ModuleAccessLabels=@{}

function Get-AssistenteITOpenModules {
    $running=0
    foreach ($task in @($script:ModuleTasks.ToArray())) {
        if ($task.Invocation.IsCompleted) {
            [void]$script:ModuleTasks.Remove($task)
            try { $null=$task.Pipeline.EndInvoke($task.Invocation);if ($task.Pipeline.Streams.Error.Count) { throw $task.Pipeline.Streams.Error[0] } }
            catch { $status.Text='Modulo '+$task.ModuleId+': '+$_.Exception.Message }
            finally { $task.Pipeline.Dispose();$task.Runspace.Close();$task.Runspace.Dispose() }
        }
        else { $running++ }
    }
    return $running
}

function Update-AssistenteITModuleAvailability {
    foreach ($entry in $manifest.Modules) {
        $verified=Get-AssistenteITModuleAccess -Module $entry -Access $script:Access
        $button=$script:ModuleButtons[$entry.Id]
        $label=$script:ModuleAccessLabels[$entry.Id]
        $problem=$script:ModuleConfiguration[$entry.Id]
        if (-not $prerequisites.GraphAvailable -and $verified.AccessMode -ne 'Windows') { $problem='SDK Graph mancante' }
        $button.Enabled=$verified.CanOpen -and -not $problem
        $state='Error'
        $detail=''
        if ($problem) { $label.Text=$problem }
        elseif ($verified.AccessMode -eq 'Windows') {
            $state='Ready';$label.Text='Accesso Windows'
            $detail='Usa l''account Windows corrente o credenziali amministrative per il PC remoto.'
        }
        elseif ($script:AccessChecking) { $state='Pending';$label.Text='Verifica in corso' }
        elseif ($verified.CanOpen) {
            $state='Ready';$label.Text='Sola lettura'
            if ($verified.AccessMode -eq 'ReadWrite') {
                $label.Text='Lettura e scrittura'
                $detail='Ambiti di scrittura concessi. Il servizio verifica i diritti durante l''operazione.'
            }
        }
        else { $label.Text=$verified.Reason }
        if (-not $detail) { $detail=$label.Text }
        $label.ForeColor=$hubColors[$state]
        $hubToolTip.SetToolTip($label,$detail)
    }
}

function Set-AssistenteITAccessStatus {
    param($Access,[string]$Detail,[switch]$Checking)
    $script:AccessChecking=[bool]$Checking
    $script:Access=$null
    $permissions=@()
    if ($null -ne $Access) { $permissions=@($Access.Permissions) }
    $reads=@($permissions | Where-Object Id -in @('entra-read','intune-read','groups-read'))
    $rejected=@($reads | Where-Object { $_.PSObject.Properties['SessionRejected'] -and $_.SessionRejected }).Count -gt 0
    if (-not $Checking -and -not $rejected -and @($reads | Where-Object OperationVerified).Count -gt 0) {
        $script:Access=$Access
        $Detail='Account Microsoft: '+$Access.Account
    }
    elseif ($rejected) { $Detail='Sessione da rinnovare. Seleziona Accesso.' }
    $hubToolTip.SetToolTip($accessButton,$Detail)
    foreach ($source in @(@{Read='entra-read';Write='entra-remove'},@{Read='intune-read';Write='intune-remove'})) {
        $read=$reads | Where-Object Id -eq $source.Read | Select-Object -First 1
        $write=$permissions | Where-Object Id -eq $source.Write | Select-Object -First 1
        if ($Checking) { Set-AssistenteITHubStatus $source.Read Pending 'In verifica' $Detail }
        elseif ($rejected -or $null -eq $read) { Set-AssistenteITHubStatus $source.Read Pending 'Accesso richiesto' $Detail }
        elseif (-not $read.OperationVerified) {
            $caption='Non disponibile'
            if ($read.Verification -eq 'MissingScope' -or $read.Detail -match '403|Authorization_RequestDenied|AccessDenied|Forbidden') {
                $caption='Lettura negata'
            }
            Set-AssistenteITHubStatus $source.Read Error $caption $read.Detail
        }
        elseif ($null -ne $write -and -not $write.ScopeGranted) {
            Set-AssistenteITHubStatus $source.Read Pending 'Scrittura negata' ('Lettura OK. '+$write.Detail)
        }
        else {
            $help=$read.Detail
            if ($null -ne $write -and $write.ScopeGranted) { $help+=' Scrittura: ambito concesso; i diritti sono verificati durante l''operazione.' }
            Set-AssistenteITHubStatus $source.Read Ready 'Lettura OK' $help
        }
    }
    Update-AssistenteITModuleAvailability
}

function Start-AssistenteITSavedAccessCheck {
    if ($null -ne $script:AccessTask) { return }
    if (-not $prerequisites.GraphAvailable) {
        Set-AssistenteITAccessStatus $null 'Microsoft Graph non disponibile.'
        return
    }
    if (-not [IO.File]::Exists($paths.GraphSessionPath)) {
        Set-AssistenteITAccessStatus $null 'Premi Accesso per collegare l''account Microsoft.'
        return
    }

    $pipeline=[PowerShell]::Create()
    try {
        $worker={
            param($Root,$Definition,$Config,$SessionPath,$WindowHandle)
            $ErrorActionPreference='Stop'
            Import-Module (Join-Path $Root 'AssistenteIT/AssistenteIT.Core.psm1') -ErrorAction Stop
            Initialize-AssistenteITModuleAccess -Module $Definition -ConfigPath $Config -SessionPath $SessionPath -WindowHandle $WindowHandle
        }
        $definition=Get-AssistenteITAccessDefinition -Modules $manifest.Modules
        [void]$pipeline.AddScript($worker.ToString()).AddArgument($PSScriptRoot).AddArgument($definition).AddArgument($paths.ConfigPath).AddArgument($paths.GraphSessionPath).AddArgument($form.Handle)
        $invocation=$pipeline.BeginInvoke()
        $script:AccessTask=@{Pipeline=$pipeline;Invocation=$invocation;Stop=$null;Deadline=[datetime]::UtcNow.AddSeconds(45)}
        Set-AssistenteITAccessStatus $null 'Ripristino silenzioso dell''account Microsoft salvato.' -Checking
        $accessButton.Enabled=$false
        $settingsPage.Enabled=$false
        $accessTimer.Start()
    }
    catch {
        $pipeline.Dispose()
        $script:AccessTask=$null
        Set-AssistenteITAccessStatus $null 'Verifica della sessione non riuscita. Usa Accesso.'
    }
}

function Start-AssistenteITGlpiCheck {
    Set-AssistenteITHubStatus AD Pending 'In verifica'
    Set-AssistenteITHubStatus GLPI Pending 'In verifica'
    if ($null -ne $script:GlpiTask) { $script:GlpiRecheck=$true; return }
    $pipeline=[PowerShell]::Create()
    try {
        [void]$pipeline.AddScript({
            param($Core,$Config,$EnvPath)
            $ErrorActionPreference='Stop'
            Import-Module $Core -ErrorAction Stop
            $ad=$null
            $glpi=$null
            try { $ad=Get-AssistenteITAdStatus -ConfigPath $Config } catch { }
            try { $glpi=Get-AssistenteITGlpiStatus -ConfigPath $Config -EnvPath $EnvPath } catch { }
            [pscustomobject]@{AD=$ad;GLPI=$glpi}
        }.ToString()).AddArgument((Join-Path $PSScriptRoot 'AssistenteIT/AssistenteIT.Core.psm1')).AddArgument($paths.ConfigPath).AddArgument($paths.EnvPath)
        $script:GlpiTask=@{Pipeline=$pipeline;Invocation=$pipeline.BeginInvoke()}
        $glpiTimer.Start()
    }
    catch {
        $pipeline.Dispose()
        $script:GlpiTask=$null
        Set-AssistenteITHubStatus AD Error 'Non disponibile' 'Verifica AD non avviata.'
        Set-AssistenteITHubStatus GLPI Error 'Non disponibile' 'Impossibile avviare la verifica di GLPI.'
    }
}

function Install-AssistenteITDownloadedUpdate {
    if ($null -eq $script:DownloadedUpdate) { return }
    if ((Get-AssistenteITOpenModules) -gt 0) {
        $status.Text='Aggiornamento scaricato. Chiudi i moduli aperti e premi Installa.'
        $installUpdateButton.Text='Installa'
        [void][Windows.Forms.MessageBox]::Show($form,$status.Text,'Aggiornamento Assistente IT','OK','Information')
        return
    }
    try { Start-AssistenteITUpdateOperation Install }
    catch {
        $status.Text=$_.Exception.Message
        [void][Windows.Forms.MessageBox]::Show($form,$status.Text,'Aggiornamento Assistente IT','OK','Error')
    }
}

function Start-AssistenteITUpdateOperation {
    param([ValidateSet('Check','Download','Install')][string]$Operation)
    if ($isPreview -and $Operation -ne 'Check') { throw 'Usa il pacchetto di prova per aggiornare questa installazione.' }
    if ($null -ne $script:UpdatePipeline) { return }
    $script:UpdateOperation=$Operation
    $releaseButton.Enabled=$false; $installUpdateButton.Enabled=$false
    if ($Operation -eq 'Check') {
        Set-AssistenteITHubStatus Repository Pending 'In verifica'
        Set-AssistenteITHubStatus Update Pending 'In verifica'
        $script:DownloadedUpdate=$null; $script:UpdateInfo=$null; $installUpdateButton.Visible=$false
    }
    elseif ($Operation -eq 'Download') {
        Set-AssistenteITHubStatus Update Pending ('Download v'+$script:UpdateInfo.Version)
    }
    else {
        Set-AssistenteITHubStatus Update Pending 'Installazione in corso'
        $form.Enabled=$false
    }
    try {
        if ($null -eq $script:UpdateWorker) {
            $worker=[RunspaceFactory]::CreateRunspace()
            try {
                $worker.ApartmentState='STA'; $worker.ThreadOptions='ReuseThread'; $worker.Open()
                $script:UpdateWorker=$worker
            }
            catch { $worker.Dispose(); throw }
        }
        $script:UpdatePipeline=[PowerShell]::Create(); $script:UpdatePipeline.Runspace=$script:UpdateWorker
        $code={
            param($Module,$Operation,$Version,$Update,$Directory,$Queue,$Downloaded,$InstallRoot)
            $ErrorActionPreference='Stop'
            Import-Module $Module -ErrorAction Stop
            switch ($Operation) {
                'Check' { Get-AssistenteITUpdateStatus -CurrentVersion $Version }
                'Download' { Save-AssistenteITUpdate -Update $Update -CacheDirectory $Directory -ProgressQueue $Queue }
                'Install' {
                    Start-AssistenteITUpdateHandoff -PlanPath $Downloaded.PlanPath -InstallRoot $InstallRoot
                    $true
                }
            }
        }
        [void]$script:UpdatePipeline.AddScript($code.ToString()).AddArgument((Join-Path $PSScriptRoot 'AssistenteIT/AssistenteIT.Update.psm1')).AddArgument($Operation).AddArgument($manifest.Version).AddArgument($script:UpdateInfo).AddArgument((Join-Path $paths.DataRoot 'Updates')).AddArgument($script:UpdateQueue).AddArgument($script:DownloadedUpdate).AddArgument($PSScriptRoot)
        $script:UpdateInvocation=$script:UpdatePipeline.BeginInvoke(); $updateTimer.Start()
    }
    catch {
        if ($null -ne $script:UpdatePipeline) { $script:UpdatePipeline.Dispose() }
        $script:UpdatePipeline=$null; $script:UpdateInvocation=$null
        $form.Enabled=$true; $releaseButton.Enabled=$true
        $installUpdateButton.Enabled=$null -ne $script:UpdateInfo -and $script:UpdateInfo.Available
        Set-AssistenteITHubStatus Update Error 'Operazione non riuscita'
        if ($Operation -eq 'Check') { Set-AssistenteITHubStatus Repository Error 'Nessuna connessione' 'Verifica GitHub non avviata.' }
        throw
    }
}

$form = New-Object AssistenteIT.HubWindow
$applicationIcon = New-Object Drawing.Icon((Join-Path $PSScriptRoot 'assets/AssistenteIT.ico'))
$form.Icon=$applicationIcon
$form.Text='{0} - {1}' -f $manifest.Product,$manifest.Version
if ($isPreview) { $form.Text+=' · Prova' }
$workArea=[Windows.Forms.Screen]::FromPoint([Windows.Forms.Cursor]::Position).WorkingArea
$openWidth=[Math]::Min(1240,[Math]::Max(1,$workArea.Width-24))
$openHeight=[Math]::Min(700,[Math]::Max(1,$workArea.Height-24))
$form.MinimumSize=New-Object Drawing.Size(([Math]::Min(930,$openWidth)),([Math]::Min(490,$openHeight)))
$form.Size=New-Object Drawing.Size($openWidth,$openHeight)
$form.StartPosition='CenterScreen'
$form.Font=New-Object Drawing.Font('Segoe UI',10.5)
$form.BackColor=$hubColors.Canvas
$form.ForeColor=$hubColors.Ink
$form.Padding=New-Object Windows.Forms.Padding(14)

$layout=New-Object AssistenteIT.HubSurface
$layout.Dock='Fill'
$layout.Fill=$hubColors.Surface;$layout.Outline=$hubColors.Border;$layout.Radius=14
$layout.Padding=New-Object Windows.Forms.Padding(1)
$layout.Margin=New-Object Windows.Forms.Padding(0)
$layout.ColumnCount=1;$layout.RowCount=5
[void]$layout.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',100)))
[void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute',62)))
[void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Percent',100)))
[void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('AutoSize')))
[void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute',43)))
[void]$layout.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute',43)))

$header=New-Object AssistenteIT.HubSurface
$header.Dock='Fill';$header.ColumnCount=3;$header.RowCount=1
$header.DividerBelow=$true
$header.Radius=13;$header.Corners='Top'
$header.Margin=New-Object Windows.Forms.Padding(0)
$header.Padding=New-Object Windows.Forms.Padding(17,10,17,10)
[void]$header.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Absolute',40)))
[void]$header.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',100)))
[void]$header.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Absolute',155)))
$brand=New-Object AssistenteIT.HubGlyph
$brand.Anchor='Left'
$brand.Size=New-Object Drawing.Size(38,38)
$brand.Margin=New-Object Windows.Forms.Padding(0)
$brand.Text=[string][char]0xE821
$brand.Font=New-Object Drawing.Font('Segoe MDL2 Assets',16)
$title=New-AssistenteITHubLabel $manifest.Product
$title.Font=$hubTitleFont
$title.Margin=New-Object Windows.Forms.Padding(10,0,0,0)
$versionText='Versione '+$manifest.Version
if ($isPreview) { $versionText+=' · Prova' }
$versionLabel=New-AssistenteITHubLabel $versionText $hubColors.Muted
$versionLabel.TextAlign='MiddleRight'
$header.Controls.Add($brand,0,0);$header.Controls.Add($title,1,0);$header.Controls.Add($versionLabel,2,0)

$moduleTabs=New-AssistenteITHubTabs;$moduleTabs.Name='ToolCategories'
$categoryNames=[ordered]@{Inventory='Inventario PC';Intune='Gestione Intune';Maintenance='Manutenzione PC';Remote='Assistenza remota · In arrivo';Settings='Impostazioni'}
$modulePanels=@{}
$categoryGlyphs=@{Inventory=0xE7F8;Intune=0xE8FD;Maintenance=0xE90F;Remote=0xE7F6;Settings=0xE713}
foreach ($category in $categoryNames.Keys) {
    $page=New-AssistenteITHubPage $categoryNames[$category] $categoryGlyphs[$category]
    $page.Name='Category-'+$category
    $page.Padding=New-Object Windows.Forms.Padding(17,16,17,15)
    [void]$moduleTabs.TabPages.Add($page)
    if ($category -eq 'Settings') { $settingsPage=$page;continue }
    if ($category -eq 'Remote') { $page.Tag='ComingSoon';continue }
    $panel=New-Object Windows.Forms.FlowLayoutPanel
    $panel.Dock='Fill';$panel.AutoScroll=$true
    $panel.BackColor=$hubColors.Surface
    $panel.Tag=1
    if ($category -eq 'Intune') { $panel.Tag=2 }
    $panel.Add_SizeChanged({
        param($sender)
        $available=$sender.ClientSize.Width
        $columns=[int]$sender.Tag
        $width=[Math]::Max(260,[int][Math]::Floor(($available-12*$columns)/$columns))
        foreach ($card in $sender.Controls) { $card.Width=$width }
    })
    $page.Controls.Add($panel);$modulePanels[$category]=$panel
}
$moduleTabs.Add_Selecting({
    param($sender,$eventArgs)
    if ($null -ne $eventArgs.TabPage -and $eventArgs.TabPage.Tag -eq 'ComingSoon') { $eventArgs.Cancel=$true }
})
$moduleTabs.Add_Selected({
    param($sender,$eventArgs)
    if ($eventArgs.TabPage -eq $settingsPage -and $settingsPage.Controls.Count -eq 0) {
        try { Initialize-AssistenteITSettingsPanel $settingsPage }
        catch { [void][Windows.Forms.MessageBox]::Show($form,$_.Exception.Message,'Impostazioni','OK','Error') }
    }
})
$moduleCategories=@{'computer-explorer'='Inventory';'ring-manager'='Intune';'hybrid-join'='Intune';'profile-cleanup'='Maintenance'}
$moduleIcons=@{'computer-explorer'=0xE721;'ring-manager'=0xE8FD;'hybrid-join'=0xE968;'profile-cleanup'=0xE90F}
$moduleIconFont=New-Object Drawing.Font('Segoe MDL2 Assets',16)

foreach ($module in $manifest.Modules) {
    $category=$moduleCategories[$module.Id]
    if (-not $category) { $category='Inventory' }
    $modulePanel=$modulePanels[$category]
    $card=New-Object AssistenteIT.HubSurface
    $card.Name='ModuleCard-'+$module.Id
    $card.Size=New-Object Drawing.Size(360,138)
    $card.Margin=New-Object Windows.Forms.Padding(0,0,12,12)
    $card.Padding=New-Object Windows.Forms.Padding(17,12,17,12)
    $card.Outline=$hubColors.Border;$card.Radius=12
    $card.ColumnCount=3;$card.RowCount=3
    [void]$card.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Absolute',52)))
    [void]$card.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Percent',100)))
    [void]$card.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle('Absolute',120)))
    [void]$card.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute',28)))
    [void]$card.RowStyles.Add((New-Object Windows.Forms.RowStyle('Percent',100)))
    [void]$card.RowStyles.Add((New-Object Windows.Forms.RowStyle('Absolute',36)))
    $name=New-AssistenteITHubLabel $module.Name;$name.Font=$hubCardTitleFont
    $glyph=New-Object AssistenteIT.HubGlyph
    $glyph.Text=[string][char]$moduleIcons[$module.Id]
    $glyph.Font=$moduleIconFont;$glyph.Anchor='Top,Left'
    $glyph.Size=New-Object Drawing.Size(39,39)
    $glyph.Margin=New-Object Windows.Forms.Padding(0,5,0,0)
    $description=New-AssistenteITHubLabel $module.Description $hubColors.Muted
    $description.TextAlign='TopLeft'
    $hubToolTip.SetToolTip($description,$module.Description)
    $accessLabel=New-AssistenteITHubLabel ''
    $accessLabel.Name='ModuleAccess-'+$module.Id
    $open=New-AssistenteITHubButton 'Apri modulo' 120 -Primary
    $open.Name='OpenModule-'+$module.Id;$open.Dock='Fill'
    $open.Margin=New-Object Windows.Forms.Padding(0)
    $open.Tag=$module.Id;$open.Enabled=$false
    $script:ModuleButtons[$module.Id]=$open
    $script:ModuleAccessLabels[$module.Id]=$accessLabel
    $open.Add_Click({
        param($sender, $eventArgs)
        try {
            $task=Start-AssistenteITModule -InstallRoot $PSScriptRoot -ModuleId ([string]$sender.Tag) -Paths $paths -Access $script:Access
            [void]$script:ModuleTasks.Add($task)
            $accessButton.Enabled=$false; $settingsPage.Enabled=$false
        }
        catch { [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Avvio modulo', 'OK', 'Error') }
    })
    $card.Controls.Add($glyph,0,0);$card.SetRowSpan($glyph,2)
    $card.Controls.Add($name,1,0);$card.SetColumnSpan($name,2)
    $card.Controls.Add($description,1,1);$card.SetColumnSpan($description,2)
    $card.Controls.Add($accessLabel,1,2)
    $card.Controls.Add($open,2,2)
    $modulePanel.Controls.Add($card)
}

$accessButton=New-AssistenteITHubButton 'Accesso' 94
$accessButton.Name='SignIn'
$releaseButton=New-AssistenteITHubButton 'Cerca aggiornamenti' 166
$releaseButton.Name='CheckUpdates'
$installUpdateButton=New-AssistenteITHubButton 'Installa aggiornamento' 174 -Primary
$installUpdateButton.Visible=$false
$accessButton.Add_Click({
    if ((Get-AssistenteITOpenModules) -gt 0) { $status.Text='Chiudi i moduli prima di cambiare accesso.';return }
    if ($null -ne $script:AccessTask -or $null -ne $script:LoginProcess) { return }
    if (-not $prerequisites.GraphAvailable) { return }
    try {
        $script:LoginProcess=Start-AssistenteITGraphAccessProcess -InstallRoot $PSScriptRoot -DataRoot $paths.DataRoot
        $accessButton.Enabled=$false;$settingsPage.Enabled=$false
        Set-AssistenteITAccessStatus $null 'Completa l''accesso nella finestra Microsoft.' -Checking
        $accessTimer.Start()
    }
    catch { Set-AssistenteITAccessStatus $null 'Impossibile aprire il componente Accesso.' }
})

$releaseButton.Add_Click({ try { Start-AssistenteITUpdateOperation Check } catch { $status.Text=$_.Exception.Message; $releaseButton.Enabled=$true } })
$installUpdateButton.Add_Click({
    if ($null -ne $script:DownloadedUpdate) { Install-AssistenteITDownloadedUpdate; return }
    if ($null -eq $script:UpdateInfo -or -not $script:UpdateInfo.Available) { return }
    $notes=[string]$script:UpdateInfo.Notes
    if ($notes.Length -gt 1400) { $notes=$notes.Substring(0,1400)+'...' }
    $message='Versione installata: '+$manifest.Version+[Environment]::NewLine+'Nuova versione: '+$script:UpdateInfo.Version+[Environment]::NewLine+[Environment]::NewLine+$notes+[Environment]::NewLine+[Environment]::NewLine+'Scaricare e installare? La finestra si chiudera per completare l''aggiornamento; i moduli aperti devono essere chiusi prima dell''installazione.'
    if ([Windows.Forms.MessageBox]::Show($form,$message,'Aggiorna Assistente IT','YesNo','Question') -eq 'Yes') {
        try { Start-AssistenteITUpdateOperation Download } catch { $status.Text=$_.Exception.Message; $releaseButton.Enabled=$true; $installUpdateButton.Enabled=$true }
    }
})
$accessPanel=New-AssistenteITStatusSection GraphSessionPanel 'Stato accesso' $accessItems @($accessButton)
$components=New-AssistenteITStatusSection ComponentsPanel 'Componenti' ([ordered]@{
    GraphSdk='SDK Graph'; ActiveDirectory='RSAT AD'; Repository='GitHub'; Update='Aggiornamento'
}) @($releaseButton,$installUpdateButton)
$components.Radius=13;$components.Corners='Bottom'
if ($isPreview) { Set-AssistenteITHubStatus Update Pending 'Prova' 'Installazione di prova: aggiornamento automatico escluso.' }

foreach ($item in @(@{Id='GraphSdk';Available=$prerequisites.GraphAvailable},@{Id='ActiveDirectory';Available=$prerequisites.ActiveDirectoryAvailable})) {
    if ($item.Available) { Set-AssistenteITHubStatus $item.Id Ready 'Disponibile' }
    else { Set-AssistenteITHubStatus $item.Id Error 'Componente mancante' }
}
$status=New-AssistenteITHubLabel '' $hubColors.Muted
$status.AutoSize=$true;$status.Visible=$false
$status.Margin=New-Object Windows.Forms.Padding(17,4,17,6)
$status.Add_TextChanged({param($sender) $sender.Visible=-not [string]::IsNullOrWhiteSpace($sender.Text)})
$status.Name='HubMessage'
$layout.Controls.Add($header,0,0)
$layout.Controls.Add($moduleTabs,0,1)
$layout.Controls.Add($status,0,2)
$layout.Controls.Add($accessPanel,0,3)
$layout.Controls.Add($components,0,4)
$form.Controls.Add($layout)
Initialize-AssistenteITWindowIdentity -InstallRoot $PSScriptRoot -Window $form
Set-AssistenteITAccessStatus $null 'Verifica automatica all''apertura.' -Checking
$accessTimer=New-Object Windows.Forms.Timer;$accessTimer.Interval=100
$accessTimer.Add_Tick({
    if ($null -ne $script:LoginProcess) {
        if (-not $script:LoginProcess.HasExited) { return }
        $accessTimer.Stop()
        $code=$script:LoginProcess.ExitCode
        $script:LoginProcess.Dispose();$script:LoginProcess=$null
        if ($code -ne 0) {
            $status.Text='Accesso interrotto o non completato.'
            Set-AssistenteITAccessStatus $null $status.Text
        }
        if ($code -eq 0 -or [IO.File]::Exists($paths.GraphSessionPath)) { Start-AssistenteITSavedAccessCheck }
        return
    }
    $task=$script:AccessTask
    if ($null -eq $task) { return }
    if (-not $task.Invocation.IsCompleted) {
        if ($null -eq $task.Stop -and [datetime]::UtcNow -gt $task.Deadline) {
            Set-AssistenteITAccessStatus $null 'Tempo di verifica scaduto. Premi Accesso per riprovare.'
            $task.Stop=$task.Pipeline.BeginStop($null,$null)
        }
        return
    }
    $accessTimer.Stop()
    $script:AccessTask=$null
    $result=$null
    $message='Sessione non convalidata. Seleziona Accesso.'
    try {
        if ($null -ne $task.Stop) { $task.Pipeline.EndStop($task.Stop) }
        $output=@($task.Pipeline.EndInvoke($task.Invocation))
        if ($task.Pipeline.Streams.Error.Count -gt 0 -or $output.Count -gt 1) { throw 'Verifica sessione incompleta.' }
        if ($output.Count -eq 1 -and $null -eq $task.Stop) { $result=$output[0] }
    }
    catch { $message='Verifica della sessione non riuscita. Usa Accesso.' }
    finally { $task.Pipeline.Dispose() }
    Set-AssistenteITAccessStatus $result $message
})
$glpiTimer=New-Object Windows.Forms.Timer
$glpiTimer.Interval=200
$glpiTimer.Add_Tick({
    $task=$script:GlpiTask
    if ($null -eq $task -or -not $task.Invocation.IsCompleted) { return }
    $glpiTimer.Stop()
    $script:GlpiTask=$null
    $report=$null
    try {
        $output=@($task.Pipeline.EndInvoke($task.Invocation))
        if ($output.Count -eq 1) { $report=$output[0] }
    }
    catch { }
    finally { $task.Pipeline.Dispose() }
    if ($script:GlpiRecheck) {
        $script:GlpiRecheck=$false
        Start-AssistenteITGlpiCheck
        return
    }
    if ($null -eq $report -or $null -eq $report.AD) { Set-AssistenteITHubStatus AD Error 'Non disponibile' 'Verifica AD non completata.' }
    else { Set-AssistenteITHubStatus AD $report.AD.State $report.AD.Text $report.AD.Detail }
    if ($null -ne $report) { $report=$report.GLPI }
    if ($null -eq $report) { Set-AssistenteITHubStatus GLPI Error 'Non disponibile' 'Verifica GLPI non completata.' }
    elseif ($report.State -eq 'Ready') { Set-AssistenteITHubStatus GLPI Ready 'OK' ('Utente API: '+$report.Account) }
    elseif ($report.State -eq 'NotConfigured') { Set-AssistenteITHubStatus GLPI Pending 'Non configurato' $report.Detail }
    else { Set-AssistenteITHubStatus GLPI Error 'Non disponibile' $report.Detail }
})
$moduleTimer=New-Object Windows.Forms.Timer;$moduleTimer.Interval=300
$moduleTimer.Add_Tick({
    $idle=(Get-AssistenteITOpenModules) -eq 0 -and $null -eq $script:AccessTask -and $null -eq $script:LoginProcess
    $accessButton.Enabled=$idle -and $prerequisites.GraphAvailable
    $settingsPage.Enabled=$idle
})
$moduleTimer.Start()
$form.Add_FormClosing({
    param($sender,$eventArgs)
    if ($script:UpdateOperation -eq 'Install' -and $null -ne $script:UpdateInvocation) { $eventArgs.Cancel=$true;return }
    if ((Get-AssistenteITOpenModules) -gt 0) { $eventArgs.Cancel=$true;$status.Text='Chiudi i moduli aperti prima di uscire da Assistente IT.' }
})
$updateTimer=New-Object Windows.Forms.Timer; $updateTimer.Interval=250
$updateTimer.Add_Tick({
    $progress=$null
    while ($script:UpdateQueue.TryDequeue([ref]$progress)) {
        $status.Text='Download aggiornamento: {0:N1} MB' -f ($progress.Bytes/1MB)
    }
    if ($null -eq $script:UpdateInvocation -or -not $script:UpdateInvocation.IsCompleted) { return }
    $operation=$script:UpdateOperation; $success=$false; $installError=''
    try {
        $output=@($script:UpdatePipeline.EndInvoke($script:UpdateInvocation))
        if ($script:UpdatePipeline.Streams.Error.Count -gt 0) { throw $script:UpdatePipeline.Streams.Error[0] }
        if ($output.Count -ne 1) { throw 'Risposta aggiornamento incompleta.' }
        if ($operation -eq 'Check') {
            $report=$output[0]
            switch ($report.RepositoryState) {
                'Available' { Set-AssistenteITHubStatus Repository Ready 'Disponibile' $report.RepositoryDetail }
                'Closed' { Set-AssistenteITHubStatus Repository Error 'Chiusa' $report.RepositoryDetail }
                default { Set-AssistenteITHubStatus Repository Error 'Nessuna connessione' $report.RepositoryDetail }
            }
            $script:UpdateInfo=$report.Update
            if ($isPreview) { $script:UpdateInfo=$null }
            $installUpdateButton.Visible=$null -ne $script:UpdateInfo -and $script:UpdateInfo.Available
            $installUpdateButton.Text='Installa aggiornamento'
            if ($isPreview) { Set-AssistenteITHubStatus Update Pending 'Prova' 'Gli aggiornamenti di prova si installano da un pacchetto dedicato.' }
            elseif ($null -eq $script:UpdateInfo) {
                Set-AssistenteITHubStatus Update Error 'Verifica non riuscita' $report.UpdateDetail
            }
            elseif ($script:UpdateInfo.Available) {
                Set-AssistenteITHubStatus Update Pending ('Disponibile v'+$script:UpdateInfo.Version)
            }
            else {
                Set-AssistenteITHubStatus Update Ready ('Aggiornata · v'+$manifest.Version) ('Assistente IT è aggiornato (versione '+$manifest.Version+').')
            }
        }
        elseif ($operation -eq 'Download') { $script:DownloadedUpdate=$output[0]; $installUpdateButton.Text='Installa'; $status.Text='Download verificato. Preparazione installazione...' }
        $success=$true
    }
    catch {
        Set-AssistenteITHubStatus Update Error 'Operazione non riuscita' $_.Exception.Message
        if ($operation -eq 'Check') { Set-AssistenteITHubStatus Repository Error 'Nessuna connessione' 'Verifica GitHub non completata.' }
        $status.Text='Aggiornamento — '+$_.Exception.Message
        if ($operation -eq 'Install') { $installError=$_.Exception.Message }
    }
    finally {
        $updateTimer.Stop(); $script:UpdatePipeline.Dispose(); $script:UpdatePipeline=$null; $script:UpdateInvocation=$null
        if ($operation -eq 'Install') { $form.Enabled=$true }
        $releaseButton.Enabled=$true; $installUpdateButton.Enabled=$null -ne $script:UpdateInfo -and $script:UpdateInfo.Available
    }
    if ($installError) { [void][Windows.Forms.MessageBox]::Show($form,$installError,'Aggiornamento Assistente IT','OK','Error') }
    elseif ($success -and $operation -eq 'Download') { Install-AssistenteITDownloadedUpdate }
    elseif ($success -and $operation -eq 'Install') { $form.Close() }
})
$form.Add_Shown({
    if (-not $SmokeTestOutput) {
        Start-AssistenteITSavedAccessCheck
        Start-AssistenteITGlpiCheck
        try { Start-AssistenteITUpdateOperation Check } catch { $status.Text=$_.Exception.Message; $releaseButton.Enabled=$true }
    }
})
try {
    if ($SmokeTestOutput) {
        $form.CreateControl(); $form.PerformLayout()
        [pscustomobject]@{Product=$manifest.Product;Version=$manifest.Version;WindowTitle=$form.Text;ModuleCount=$script:ModuleButtons.Count;GraphAvailable=$prerequisites.GraphAvailable;LoginButton=$accessButton.Text;UpdateButton=$releaseButton.Text;ModulesEnabled=@($script:ModuleButtons.Values | Where-Object Enabled).Count;AppUserModelId=[AssistenteIT.WindowIdentity]::CurrentId();DataRoot=$paths.DataRoot;ConfigPath=$paths.ConfigPath;EnvPath=$paths.EnvPath} | ConvertTo-Json | Set-Content -LiteralPath $SmokeTestOutput -Encoding UTF8
    }
    else { [void]$form.ShowDialog() }
}
finally {
    $updateTimer.Stop(); $updateTimer.Dispose()
    if ($null -ne $script:UpdatePipeline) { $script:UpdatePipeline.Stop(); $script:UpdatePipeline.Dispose() }
    if ($null -ne $script:UpdateWorker) { $script:UpdateWorker.Close(); $script:UpdateWorker.Dispose() }
    $accessTimer.Stop();$accessTimer.Dispose()
    if ($null -ne $script:LoginProcess) {
        try { if (-not $script:LoginProcess.HasExited) { $script:LoginProcess.Kill() } } catch { }
        $script:LoginProcess.Dispose()
    }
    if ($null -ne $script:AccessTask) {
        $script:AccessTask.Pipeline.Stop()
        $script:AccessTask.Pipeline.Dispose()
    }
    $glpiTimer.Stop();$glpiTimer.Dispose()
    if ($null -ne $script:GlpiTask) { $script:GlpiTask.Pipeline.Stop(); $script:GlpiTask.Pipeline.Dispose() }
    $moduleTimer.Stop();$moduleTimer.Dispose()
    $brand.Font.Dispose();$form.Dispose();$applicationIcon.Dispose();$activity.Dispose()
    $hubToolTip.Dispose();$hubBold.Dispose();$hubStatusFont.Dispose();$hubTitleFont.Dispose();$hubCardTitleFont.Dispose();$moduleIconFont.Dispose()
}
