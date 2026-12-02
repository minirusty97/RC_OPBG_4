#requires -version 5.1
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).ProviderPath
$ui = [IO.File]::ReadAllText((Join-Path $root 'Start-ComputerExplorer.ps1'))
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($ui, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) { throw 'Computer Explorer UI does not parse.' }
$searchClick = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Member.Value -eq 'Add_Click' -and $node.Expression.Extent.Text -eq '$searchButton'
}, $true)
if ($null -eq $searchClick) { throw 'Production search action not found.' }
# Keep the real button but replace its handler so even a regression cannot start a real search.
$ui = $ui.Remove($searchClick.Extent.StartOffset, $searchClick.Extent.Text.Length).Insert(
    $searchClick.Extent.StartOffset, '$searchButton.Add_Click({ $script:SearchClicks++ })')
$marker = 'try { [void]$form.ShowDialog() }'
if (-not $ui.Contains($marker)) { throw 'Computer Explorer dialog entry point not found.' }
$probe = @'
try {
    function New-TestId {
        param([int]$Number)
        '{0:x8}-0000-4000-8000-000000000001' -f $Number
    }

    function New-TestResult {
        param($Name, $Source, $Number, $State, $Destination = '')
        [pscustomobject]@{ Name=$Name; Source=$Source; Id=(New-TestId $Number); State=$State; Destination=$Destination; Error='' }
    }

    function Complete-TestRemoval {
        param([object[]]$Results, [switch]$Interrupted, [switch]$WorkerError)
        $script:Operation = 'Remove'; $script:Stopping = [bool]$Interrupted
        $script:RemovalNeedsRefresh = $true
        $removalGrid.Rows.Clear()
        $script:Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
        $script:Pipeline = [PowerShell]::Create()
        $script:Pipeline.Runspace = $script:Worker
        [void]$script:Pipeline.AddScript({
            param($Queue, $Results, $Fail)
            foreach ($result in $Results) { $Queue.Enqueue([pscustomobject]@{Message='Esito di prova'; Result=$result}) }
            if ($Fail) { throw 'Errore sintetico dopo un esito confermato.' }
            [pscustomobject]@{ Results=$Results; Deleted=@($Results | Where-Object State -eq 'Eliminato').Count; Failed=@($Results | Where-Object State -eq 'Errore').Count }
        }.ToString()).AddArgument($script:Queue).AddArgument($Results).AddArgument([bool]$WorkerError)
        Set-SearchBusy $true
        $script:Invocation = $script:Pipeline.BeginInvoke()
        if (-not $script:Invocation.AsyncWaitHandle.WaitOne(5000)) { throw 'Synthetic removal did not finish.' }
        & $testTick
        if ($status.Text -like 'Errore nella visualizzazione:*') { throw $status.Text }
        if ($script:Busy -or $null -ne $script:Pipeline) { throw 'Removal left the UI busy.' }
    }

    $script:SearchClicks = 0
    $body = [Management.Automation.Language.Parser]::ParseInput([IO.File]::ReadAllText($PSCommandPath), [ref]$null, [ref]$null)
    $testTick = $body.Find({
        param($node)
        $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Value -eq 'Add_Tick'
    }, $true).Arguments[0].ScriptBlock.GetScriptBlock()
    $controllers = @('dc1.example.invalid', 'dc2.example.invalid')
    $sources = @{}
    foreach ($name in @('AD','Entra','Intune','GLPI')) {
        $sources[$name] = [pscustomobject]@{ Name=$name; State='OK'; Records=@(); DcSources=@(); CheckedAtUtc=$null; FromCache=$false; Error='' }
    }
    $sources.AD.DcSources = @(foreach ($dc in $controllers) { [pscustomobject]@{DomainController=$dc; Verificato=$true} })
    $sources.AD.Records = @(foreach ($dc in $controllers) {
        [pscustomobject]@{ Name='PC-MISTO'; ObjectGUID=(New-TestId 11); DomainController=$dc; LastModified='2025-01-02';
            ParentPath='OU=Lab'; DistinguishedName='CN=PC-MISTO,OU=Lab'; Enabled=$true; DNSHostName='pc-misto.example.invalid'; SamAccountName='PC-MISTO$' }
    })
    $sources.Entra.Records = @(
        [pscustomobject]@{ Name='PC-MISTO'; ObjectId=(New-TestId 31); DeviceId=(New-TestId 41); TrustType='Workplace'; LastSignIn='2025-02-02' }
        [pscustomobject]@{ Name='PC-ALTRO'; ObjectId=(New-TestId 32); DeviceId=(New-TestId 42); TrustType='Workplace'; LastSignIn='2025-02-01' }
    )
    $sources.Intune.Records = @(
        [pscustomobject]@{ Name='PC-MISTO'; ManagedDeviceId=(New-TestId 21); AzureADDeviceId=(New-TestId 41); SerialNumber='LAB-A'; LastSync='2025-03-02' }
        [pscustomobject]@{ Name='PC-MISTO'; ManagedDeviceId=(New-TestId 22); AzureADDeviceId=(New-TestId 41); SerialNumber='LAB-A'; LastSync='2025-03-01' }
        [pscustomobject]@{ Name='PC-GLPI'; ManagedDeviceId=(New-TestId 23); AzureADDeviceId=''; SerialNumber='LAB-B'; LastSync='2025-03-01' }
        [pscustomobject]@{ Name='PC-SENZA'; ManagedDeviceId=(New-TestId 24); AzureADDeviceId=''; SerialNumber='LAB-C'; LastSync='2025-03-01' }
    )
    $sources.GLPI.Records = @(
        [pscustomobject]@{ Name='INVENTARIO-RINOMINATO'; GlpiId=100; SerialNumber='LAB-B'; GroupVerified=$true; GroupName='CENSITO'; State='Assegnato'; IsDeleted=0; LastInventory='2025-04-01' }
        [pscustomobject]@{ Name='PC-GLPI'; GlpiId=101; SerialNumber='ALTRO-ASSET'; GroupVerified=$true; GroupName='CENSITO'; State='Assegnato'; IsDeleted=0; LastInventory='2025-04-02' }
    )
    $snapshot = [pscustomobject]@{
        Rows = @(Merge-ExplorerResults -Sources $sources -DomainControllers $controllers)
        Sources = @($sources.Values | Select-Object Name, State, CheckedAtUtc, FromCache, Error, DcSources, @{Name='Count'; Expression={$_.Records.Count}})
        DomainControllers = $controllers; Complete = $true; RowsRevision = 1; Message = 'Ricerca completata'
    }
    Show-ExplorerSnapshot $snapshot
    $initial = @{}
    foreach ($row in $grid.Rows) { $initial[$row.Tag.Name] = $row }
    $otherTag = $initial['PC-ALTRO'].Tag
    $grid.ClearSelection()
    foreach ($name in @('PC-MISTO','PC-GLPI','PC-SENZA')) { $initial[$name].Selected = $true }

    Complete-TestRemoval @(
        (New-TestResult PC-MISTO Intune 21 Eliminato)
        (New-TestResult PC-MISTO Intune 22 Simulato)
        (New-TestResult PC-MISTO AD 11 'Già assente' $controllers[0])
        (New-TestResult PC-MISTO AD 11 Errore $controllers[1])
        (New-TestResult PC-MISTO Entra 31 Saltato)
        (New-TestResult PC-GLPI Intune 23 Eliminato)
        (New-TestResult PC-SENZA Intune 24 Eliminato)
    )
    $mixed = $initial['PC-MISTO']
    if ($mixed.Index -lt 0 -or $mixed.Cells['AD'].Value -ne '1/2' -or
        $mixed.Tag.ADRecords[0].DomainController -ne $controllers[1] -or $mixed.Cells['Entra'].Value -ne '1' -or
        $mixed.Cells['Intune'].Value -ne '1' -or $mixed.Tag.IntuneRecords[0].ManagedDeviceId -ne (New-TestId 22) -or
        $mixed.Cells['IntuneLastCheckIn'].Value -ne [datetime]'2025-03-01') { throw 'Partial deletion did not refresh the exact IDs and the remaining dates in place.' }
    $glpi = $initial['PC-GLPI']
    if ($glpi.Index -lt 0 -or $glpi.Cells['Intune'].Value -ne '0' -or $null -ne $glpi.Cells['IntuneLastCheckIn'].Value -or
        $glpi.Cells['SerialCheck'].Value -ne 'Non verificabile' -or $glpi.Cells['GLPI'].Value -ne '1' -or
        $glpi.Tag.GlpiRecords[0].GlpiId -ne 100 -or $glpi.Cells['GlpiLastInventory'].Value -ne [datetime]'2025-04-01') { throw 'A renamed GLPI asset was lost or replaced after its Intune registration was removed.' }
    if ($script:SearchClicks -ne 0 -or $forceRefresh.Checked -or $script:RemovalNeedsRefresh -or -not $deleteButton.Enabled -or
        $initial['PC-SENZA'].Index -ge 0 -or -not [object]::ReferenceEquals($initial['PC-ALTRO'].Tag, $otherTag) -or
        $counterLabel.Text -ne 'Risultati: 3 | Selezionati: 2' -or $snapshot.Rows.Count -ne 3 -or
        $tabs.SelectedTab -ne $removalTab -or $removalGrid.Rows.Count -ne 7) { throw 'Completion restarted the search, replaced unrelated rows or lost the selection/report.' }
    $grid.ClearSelection(); $glpi.Selected = $true
    if ($deleteButton.Enabled -or -not $readArchiveButton.Enabled) { throw 'GLPI-only rows must remain usable for archive reads.' }
    'PASS: native removal completion updates exact IDs, dates and counts in place, retains GLPI and preserves other rows and selection.'

    $grid.ClearSelection(); $mixed.Selected = $true
    Complete-TestRemoval @((New-TestResult PC-MISTO Intune 22 Eliminato)) -Interrupted -WorkerError
    if ($mixed.Cells['Intune'].Value -ne '0' -or -not $script:RemovalNeedsRefresh -or $deleteButton.Enabled -or $script:SearchClicks -ne 0) {
        throw 'Interrupted worker lost a reported success or released the refresh guard.'
    }
    'PASS: an interrupted worker applies reported removals and continues to require a manual search before further changes.'
}
'@
$probePath = Join-Path $root ('removal-ui-' + [guid]::NewGuid().ToString('N') + '.local.ps1')
try {
    [IO.File]::WriteAllText($probePath, $ui.Replace($marker, $probe), (New-Object Text.UTF8Encoding($true)))
    & $probePath -ConfigPath (Join-Path $root 'computer-explorer.config.example.json')
}
finally { [IO.File]::Delete($probePath) }
