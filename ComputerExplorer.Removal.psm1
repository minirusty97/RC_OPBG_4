#requires -version 5.1
Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'ComputerExplorer.Core.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'BitLocker.Archive.psm1') -ErrorAction Stop
$script:RemovalPlans = @{}

$script:RemovalReadOnly=$false
function Set-ExplorerRemovalReadOnly {
    param([switch]$ReadOnly)
    if ($ReadOnly) { $script:RemovalReadOnly=$true }
}
function Assert-ExplorerRemovalWriteAccess {
    if ($script:RemovalReadOnly) { throw 'Modulo in sola lettura: eliminazioni e scritture su GLPI non consentite.' }
}

function Get-RemovalValue {
    param($Object, [string]$Name, $Default = $null)
    if ($null -ne $Object) {
        if ($Object -is [Collections.IDictionary]) { if ($Object.Contains($Name)) { return ,$Object[$Name] } }
        else { $property = $Object.PSObject.Properties[$Name];if ($null -ne $property) { return ,$property.Value } }
    }
    return ,$Default
}

function Initialize-RemovalSources {
    param([string[]]$Sources,$ProgressQueue,[switch]$ArchiveOnly,$GraphAuthentication)
    if ($Sources -contains 'AD') { Import-Module ActiveDirectory -ErrorAction Stop }
    $cloud = @($Sources | Where-Object { $_ -in @('Entra', 'Intune') })
    if ($cloud.Count -gt 0) { Connect-ExplorerGraph -Sources $cloud -ForRemoval:(-not $ArchiveOnly) -ForBitLocker -ProgressQueue $ProgressQueue -GraphAuthentication $GraphAuthentication }
}

function Get-RemovalContextKey {
    param([string[]]$Sources)
    if (@($Sources | Where-Object { $_ -in @('Entra', 'Intune') }).Count -eq 0) { return 'AD' }
    $context = Get-MgContext -ErrorAction Stop
    if ($null -eq $context) { throw 'Sessione Graph assente.' }
    return (@('TenantId', 'ClientId', 'Account', 'AuthType', 'Environment') | ForEach-Object { [string](Get-RemovalValue $context $_) }) -join '|'
}

function ConvertTo-RemovalId {
    param($Value,[string]$Context='')
    if ($Value -is [Collections.IList] -and $Value -isnot [byte[]]) { if ($Value.Count -eq 1) { $Value=$Value[0] } }
    if ($Value -is [byte[]] -and $Value.Length -eq 16) { $Value=New-Object guid(,$Value) }
    $id = [guid]::Empty
    if (-not [guid]::TryParse([string]$Value, [ref]$id) -or $id -eq [guid]::Empty) { if ($Context) { throw ('Identificativo oggetto non valido. '+$Context) };throw 'Identificativo oggetto non valido.' }
    return $id.ToString()
}

function Get-RemovalAdChildren {
    param($Computer, [string]$Server,[switch]$RecoveryOnly)
    if (-not $RecoveryOnly -and [bool](Get-RemovalValue $Computer 'ProtectedFromAccidentalDeletion' $false)) {
        throw ('Computer AD protetto da eliminazione accidentale: ' + $Computer.DistinguishedName)
    }
    $rootId = ConvertTo-RemovalId $Computer.ObjectGUID -Context ('AD | DC: '+$Server+' | Computer: '+$Computer.DistinguishedName)
    $rootDn = [string]$Computer.DistinguishedName
    if ([string]::IsNullOrWhiteSpace($rootDn)) { throw 'Percorso del computer AD assente.' }
    # Leggere solo metadati: nessuna password o chiave di recupero BitLocker.
    $filter='(objectClass=*)';if ($RecoveryOnly) { $filter='(objectClass=msFVE-RecoveryInformation)' }
    $properties=@('ObjectGUID');if (-not $RecoveryOnly) { $properties+='ProtectedFromAccidentalDeletion' }
    $records = @(Get-ADObject -Server $Server -SearchBase $rootDn -SearchScope Subtree -LDAPFilter $filter -Properties $properties -ErrorAction Stop)
    $baseSeen = [bool]$RecoveryOnly
    $children = New-Object 'System.Collections.Generic.List[object]';$seenDns=@{};$seenIds=@{}
    foreach ($record in $records) {
        $dn=[string]$record.DistinguishedName
        $isBase=[string]::Equals($dn,$rootDn,[StringComparison]::OrdinalIgnoreCase)
        if (-not $isBase -and -not $dn.EndsWith(','+$rootDn,[StringComparison]::OrdinalIgnoreCase)) { throw 'La lettura AD contiene un oggetto esterno al computer selezionato.' }
        if (-not $RecoveryOnly -and (Get-RemovalValue $record 'ProtectedFromAccidentalDeletion') -eq $true) { throw ('Oggetto AD protetto da eliminazione accidentale: '+$dn) }
        $rawId=Get-RemovalValue $record 'ObjectGUID';$class=[string](Get-RemovalValue $record 'ObjectClass' '')
        $unreadable=-not $isBase -and -not $RecoveryOnly -and ($null -eq $rawId -or [string]::IsNullOrWhiteSpace([string]$rawId) -or -not $class)
        $id=''
        if ($null -ne $rawId -and -not [string]::IsNullOrWhiteSpace([string]$rawId)) { $id=ConvertTo-RemovalId $rawId -Context ('AD | DC: '+$Server+' | Classe: '+$class+' | DN: '+$dn) }
        if ($isBase) {
            if ($id -ne $rootId -or $class -ne 'computer') { throw 'La base della ricerca AD non corrisponde al computer verificato.' }
            $baseSeen=$true;continue
        }
        if ($RecoveryOnly -and $class -ne 'msFVE-RecoveryInformation') { throw 'La risposta AD per l archivio contiene un oggetto non BitLocker.' }
        if (-not $unreadable -and -not $id) { [void](ConvertTo-RemovalId $rawId -Context ('AD | DC: '+$Server+' | DN: '+$dn)) }
        if ($id -eq $rootId -or $seenDns.ContainsKey($dn) -or ($id -and $seenIds.ContainsKey($id))) { throw 'Identita duplicate o discordanti nella risposta degli oggetti figli AD.' }
        $seenDns[$dn]=$true;if ($id) { $seenIds[$id]=$true }
        [void]$children.Add([pscustomobject]@{Id=$id;DistinguishedName=$dn;ObjectClass=$class;Unreadable=$unreadable})
    }
    if (-not $baseSeen) { throw 'Impossibile verificare la base della ricerca degli oggetti figli AD. Ripetere la verifica.' }
    return @($children.ToArray() | Sort-Object DistinguishedName -Unique)
}

function Test-RemovalSameAdChild {
    param($Expected, $Current)
    if ([bool](Get-RemovalValue $Expected 'Unreadable' $false) -ne [bool](Get-RemovalValue $Current 'Unreadable' $false)) { return $false }
    foreach ($field in @('Id', 'DistinguishedName', 'ObjectClass')) {
        if (-not [string]::Equals([string]$Expected.$field, [string]$Current.$field, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

function Read-RemovalAdChildById {
    param($Child, $Target)
    try {
        if ([bool](Get-RemovalValue $Child 'Unreadable' $false)) {
            $live=Read-RemovalTargetById $Target
            if ($null -eq $live) { return $null }
            if (-not (Test-RemovalSameTarget $Target $live)) { throw 'Computer o figli AD cambiati dopo la conferma.' }
            return @($live.AdChildren | Where-Object { $_.DistinguishedName -ieq $Child.DistinguishedName }) | Select-Object -First 1
        }
        $properties=@('ObjectGUID');if (-not [bool](Get-RemovalValue $Target 'RecoveryOnly' $false)) { $properties+='ProtectedFromAccidentalDeletion' }
        $record = Get-ADObject -Server $Target.DomainController -Identity ([guid](ConvertTo-RemovalId $Child.Id)) -Properties $properties -ErrorAction Stop
        if (-not [bool](Get-RemovalValue $Target 'RecoveryOnly' $false) -and [bool]$record.ProtectedFromAccidentalDeletion) { throw ('Oggetto figlio AD protetto da eliminazione accidentale: ' + $record.DistinguishedName) }
        $current = [pscustomobject]@{ Id = ConvertTo-RemovalId $record.ObjectGUID -Context ('AD | DC: '+$Target.DomainController+' | DN: '+$record.DistinguishedName); DistinguishedName = [string]$record.DistinguishedName; ObjectClass = [string]$record.ObjectClass }
        if (-not (Test-RemovalSameAdChild $Child $current) -or
            -not $current.DistinguishedName.EndsWith(',' + $Target.DistinguishedName, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Un oggetto figlio AD ha cambiato identità o percorso. Ripetere la verifica.'
        }
        return $current
    }
    catch { if (Test-RemovalNotFound $_) { return $null }; throw }
}

function Get-RemovalTargets {
    param([string]$Name, [string[]]$Sources, [string[]]$Controllers,[switch]$ArchiveOnly)
    $targets = New-Object 'System.Collections.Generic.List[object]'
    if ($Sources -contains 'AD') {
        if ($Controllers.Count -eq 0) { throw 'Nessun DC configurato.' }
        $escaped = $Name.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29').Replace([string][char]0, '\00')
        foreach ($dc in $Controllers) {
            $properties=@('DistinguishedName','ObjectGUID');if (-not $ArchiveOnly) { $properties+='ProtectedFromAccidentalDeletion' }
            $found = @(Get-ADComputer -Server $dc -LDAPFilter ('(name={0})' -f $escaped) -Properties $properties -ErrorAction Stop)
            foreach ($computer in $found) {
                if (-not [string]::Equals([string]$computer.Name, $Name, [StringComparison]::OrdinalIgnoreCase)) { throw 'Risposta AD estranea al nome esatto richiesto.' }
                [void]$targets.Add([pscustomobject]@{
                    Source = 'AD'; Name = [string]$computer.Name; Id = ConvertTo-RemovalId $computer.ObjectGUID -Context ('AD | DC: '+$dc+' | Computer: '+$Name); DomainController = $dc
                    DistinguishedName = [string]$computer.DistinguishedName; LinkId = ''; SerialNumber = ''; OperatingSystem = ''
                    RecoveryOnly=[bool]$ArchiveOnly; AdChildren = @(Get-RemovalAdChildren -Computer $computer -Server $dc -RecoveryOnly:$ArchiveOnly)
                })
            }
        }
    }
    foreach ($source in @($Sources | Where-Object { $_ -in @('Entra', 'Intune') })) {
        $safeName = $Name.Replace("'", "''")
        if ($source -eq 'Entra') {
            $path = '/v1.0/devices'; $nameProperty = 'displayName'
            $select = 'id,displayName,deviceId,trustType,onPremisesSyncEnabled,isManaged'
        }
        else {
            $path = '/v1.0/deviceManagement/managedDevices'; $nameProperty = 'deviceName'
            $select = 'id,deviceName,azureADDeviceId,serialNumber,operatingSystem'
        }
        $filter = [Uri]::EscapeDataString(("{0} eq '{1}'" -f $nameProperty, $safeName))
        $uri = 'https://graph.microsoft.com{0}?$filter={1}&$select={2}' -f $path, $filter, $select
        $records = @(Get-ExplorerGraphCollection -Uri $uri -ResourcePath $path)
        foreach ($record in $records) {
            $recordName = [string](Get-RemovalValue $record $nameProperty)
            if (-not [string]::Equals($recordName, $Name, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $link = [string](Get-RemovalValue $record 'deviceId')
            $os = ''; $serial = ''
            if ($source -eq 'Intune') {
                $os = [string](Get-RemovalValue $record 'operatingSystem')
                if ($os -ne 'Windows') { continue }
                $link = [string](Get-RemovalValue $record 'azureADDeviceId')
                $serial = [string](Get-RemovalValue $record 'serialNumber')
            }
            [void]$targets.Add([pscustomobject]@{
                Source = $source; Name = $recordName; Id = ConvertTo-RemovalId (Get-RemovalValue $record 'id') -Context ($source+' | Computer: '+$Name+' | Campo: id'); DomainController = ''
                DistinguishedName = ''; LinkId = $link; SerialNumber = $serial; OperatingSystem = $os; TrustType=[string](Get-RemovalValue $record 'trustType' '');OnPremisesSyncEnabled=(Get-RemovalValue $record 'onPremisesSyncEnabled');IsManaged=(Get-RemovalValue $record 'isManaged')
            })
        }
    }
    # Emettere dati solo al termine di tutte le letture per questa macchina.
    return @($targets.ToArray() | Sort-Object Source, DomainController, Id -Unique)
}

function Select-RemovalRegisteredTargets {
    param([object[]]$Targets,[string[]]$RegisteredObjectIds)
    if ($RegisteredObjectIds.Count -eq 0) { return $Targets }
    foreach ($target in $Targets) {
        if ($RegisteredObjectIds -notcontains $target.Id) { continue }
        if ($target.Source -ne 'Entra' -or $target.TrustType -ine 'Workplace' -or $target.OnPremisesSyncEnabled -eq $true) { throw 'La selezione non e piu Workplace oppure e sincronizzata da AD. Ripetere la verifica.' }
        $target | Add-Member -Force NoteProperty RegisteredOnly $true
        $target
    }
}

function Get-RemovalTargetKey {
    param($Target)
    return '{0}|{1}|{2}' -f $Target.Source, $Target.DomainController.ToUpperInvariant(), (ConvertTo-RemovalId $Target.Id)
}

function Test-RemovalSameTarget {
    param($Expected, $Current)
    foreach ($field in @('Source', 'Name', 'Id', 'DomainController', 'DistinguishedName', 'LinkId', 'SerialNumber', 'OperatingSystem')) {
        if (-not [string]::Equals([string]$Expected.$field, [string]$Current.$field, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    if ([bool](Get-RemovalValue $Expected 'RecoveryOnly' $false) -ne [bool](Get-RemovalValue $Current 'RecoveryOnly' $false)) { return $false }
    if ([string](Get-RemovalValue $Expected 'TrustType' '') -ine [string](Get-RemovalValue $Current 'TrustType' '')) { return $false }
    if ([bool](Get-RemovalValue $Expected 'RegisteredOnly' $false)) {
        if ($Current.Source -ne 'Entra' -or $Current.TrustType -ine 'Workplace' -or (Get-RemovalValue $Current 'OnPremisesSyncEnabled') -eq $true -or [string](Get-RemovalValue $Expected 'IsManaged') -ine [string](Get-RemovalValue $Current 'IsManaged')) { return $false }
    }
    if ($Expected.Source -eq 'AD') {
        $expectedChildren = @{}
        foreach ($child in $Expected.AdChildren) { $expectedChildren[$child.DistinguishedName] = $child }
        # Figli già assenti sono ammessi; aggiunte, spostamenti e nuove protezioni bloccano il piano.
        foreach ($child in $Current.AdChildren) {
            if (-not $expectedChildren.ContainsKey($child.DistinguishedName) -or -not (Test-RemovalSameAdChild $expectedChildren[$child.DistinguishedName] $child)) { return $false }
        }
    }
    return $true
}

function Send-RemovalProgress {
    param($Queue, [string]$Message, $Result = $null)
    if ($null -ne $Queue) { $Queue.Enqueue([pscustomobject]@{ Kind = 'RemovalProgress'; Message = $Message; Result = $Result }) }
}

function Get-RemovalBitLockerPreview {
    param([string]$Name,$Targets,$Settings,$Credentials,[switch]$AllowUnmappedGlpi)
    Get-ExplorerBitLockerPreview -Name $Name -Targets $Targets -Settings $Settings -UserToken (Get-RemovalValue $Credentials 'User') -AppToken (Get-RemovalValue $Credentials 'App') -AllowUnmappedGlpi:$AllowUnmappedGlpi
}

function Save-RemovalBitLockerBackup {
    param($Preview,$Targets,$Plan,$ProgressQueue)
    Save-ExplorerBitLockerArchive -Preview $Preview -Targets $Targets -Settings $Plan.GlpiSettings -UserToken (Get-RemovalValue $Plan.Credentials 'User') -AppToken (Get-RemovalValue $Plan.Credentials 'App') -ProgressQueue $ProgressQueue
}

function Test-RemovalBitLockerCoverage {
    param($Target,$Receipt)
    foreach ($key in @(Get-ExplorerBitLockerKeys -Targets @($Target))) {
        $saved=@($Receipt.Keys | Where-Object { $_.KeyId -eq $key.KeyId -and $_.Fingerprint -eq $key.Fingerprint })
        if ($saved.Count -ne 1) {
            if ([bool](Get-RemovalValue $Receipt 'WithoutGlpi' $false)) { throw 'Chiavi BitLocker cambiate dopo la conferma senza archivio GLPI. Ripetere anteprima e conferma.' }
            throw 'Una chiave BitLocker non e coperta dal backup verificato. Ripetere archiviazione e anteprima.'
        }
    }
}

function Get-RemovalHybridIdentity {
    param([string]$Name,[object[]]$Targets,[string[]]$Sources,[string[]]$Controllers)
    $entra=@($Targets | Where-Object Source -eq 'Entra' | ForEach-Object { [pscustomobject]@{Name=$_.Name;ObjectId=$_.Id;DeviceId=$_.LinkId;TrustType=[string](Get-RemovalValue $_ 'TrustType' '')} })
    $ad=@($Targets | Where-Object Source -eq 'AD' | ForEach-Object { [pscustomobject]@{Name=$_.Name;ObjectGUID=$_.Id;DomainController=$_.DomainController;DistinguishedName=$_.DistinguishedName} })
    $hybrids=@($entra | Where-Object TrustType -eq 'ServerAd')
    $complete=$false;$lookupComplete=$false;$lookupError='';$lookupRecords=@()
    if ($hybrids.Count) {
        $ids=@($hybrids | ForEach-Object { $_.DeviceId } | Sort-Object -Unique)
        # Read metadata even if AD is not a deletion destination. This never adds
        # an AD object to Targets or authorizes deletion of a renamed match.
        $lookup=Read-ExplorerHybridAd -DeviceIds $ids -Controllers $Controllers -Name $Name
        $lookupRecords=@($lookup.Records);$complete=$lookup.State -eq 'OK';$lookupComplete=$complete;$lookupError=[string]$lookup.Error
    }
    Get-ExplorerHybridIdentity -Name $Name -AdRecords $ad -AllAdRecords $lookupRecords -EntraRecords $entra -AdComplete:$complete -EntraComplete:($Sources -contains 'Entra') -LookupComplete:$lookupComplete -LookupError:$lookupError
}

function ConvertTo-RemovalHybridView {
    param($Identity)
    if ($null -eq $Identity) { return $null }
    [pscustomobject]@{State=$Identity.State;Color=$Identity.Color;RequiresConfirmation=$Identity.RequiresConfirmation;Records=@($Identity.Records | ForEach-Object {
        $_ | Select-Object EntraObjectId,DeviceId,TrustType,State,Color,Detail,RequiresConfirmation,@{Name='AdMatches';Expression={@($_.AdMatches | Select-Object Name,ObjectGUID,DomainController,DistinguishedName)}}
    })}
}

function New-ExplorerRemovalPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Names,
        [Parameter(Mandatory = $true)][ValidateSet('AD', 'Entra', 'Intune')][string[]]$Sources,
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        $GlpiCredentials,
        [switch]$ArchiveOnly,
        [string[]]$RegisteredObjectIds=@(),
        $ProgressQueue,
        [ValidateNotNull()][Collections.IDictionary]$SearchTargets
    )
    Assert-ExplorerRemovalWriteAccess
    $script:RemovalPlans.Clear()
    $namesToRead = @($Names | ForEach-Object {
        $name = $_.Trim()
        if ($name.Length -eq 0 -or $name.Length -gt 255 -or $name -match '[\x00-\x1f]') { throw 'Nome completo non valido nella selezione.' }
        $name
    } | Sort-Object -Unique)
    $selectedSources = @($Sources | Sort-Object -Unique)
    $registeredIds=@($RegisteredObjectIds | ForEach-Object { ConvertTo-RemovalId $_ } | Sort-Object -Unique)
    if ($registeredIds.Count -gt 0 -and ($selectedSources.Count -ne 1 -or $selectedSources[0] -ne 'Entra' -or $ArchiveOnly)) { throw 'La selezione puntuale Registered ammette soltanto eliminazioni Entra.' }
    if ($namesToRead.Count -eq 0 -or $selectedSources.Count -eq 0) { throw 'Selezionare computer e origini da eliminare.' }
    $useSearchTargets = $PSBoundParameters.ContainsKey('SearchTargets')
    $sourcesByName = @{}
    foreach ($name in $namesToRead) {
        $rowSources = $selectedSources
        if ($useSearchTargets) {
            if (-not $SearchTargets.Contains($name)) { throw 'La selezione è cambiata. Ripetere la ricerca.' }
            $present = @($SearchTargets[$name] | ForEach-Object Source)
            $rowSources = @($selectedSources | Where-Object { $_ -in $present })
        }
        $sourcesByName[$name] = $rowSources
    }
    if ($useSearchTargets) {
        $selectedSources = @($sourcesByName.Values | ForEach-Object { $_ } | Sort-Object -Unique)
        if ($selectedSources.Count -eq 0) { throw 'Nessuna presenza confermata nelle origini selezionate.' }
    }
    $config = Read-ExplorerConfiguration $ConfigPath
    $controllersProperty = $config.Settings.PSObject.Properties['DomainControllers']
    $controllers = @()
    if ($null -ne $controllersProperty) { $controllers = @($controllersProperty.Value | ForEach-Object { ([string]$_).Trim() } | Sort-Object -Unique) }
    if ($selectedSources -contains 'AD' -and ($controllers.Count -eq 0 -or $controllers -contains '')) { throw 'Domain Controller non configurati correttamente.' }
    Initialize-RemovalSources $selectedSources $ProgressQueue -ArchiveOnly:$ArchiveOnly -GraphAuthentication $config.GraphAuthentication
    $contextKey = Get-RemovalContextKey $selectedSources
    $entries = New-Object 'System.Collections.Generic.List[object]'
    foreach ($name in $namesToRead) {
        Send-RemovalProgress $ProgressQueue ("Verifica oggetti: $name")
        $targets = @(); $errorText = $null; $backup=$null;$hybrid=$null
        $rowSources = $sourcesByName[$name]
        try {
            if ($rowSources.Count -eq 0) { throw 'Nessuna presenza confermata per questa riga nelle origini selezionate.' }
            $found = @(Get-RemovalTargets -Name $name -Sources $rowSources -Controllers $controllers -ArchiveOnly:$ArchiveOnly)
            if ($useSearchTargets) {
                $visible = @{}
                foreach ($target in $SearchTargets[$name]) {
                    if ($target.Source -in $rowSources) { $visible[(Get-RemovalTargetKey $target)] = $true }
                }
                foreach ($target in $found) {
                    if (-not $visible.ContainsKey((Get-RemovalTargetKey $target))) { throw 'Gli oggetti sono cambiati rispetto ai risultati mostrati. Ripetere la ricerca.' }
                }
            }
            $targets = @(Select-RemovalRegisteredTargets -Targets $found -RegisteredObjectIds $registeredIds)
            $hybrid=Get-RemovalHybridIdentity -Name $name -Targets $targets -Sources $rowSources -Controllers $controllers
            if ($targets.Count -gt 0) { $backup=Get-RemovalBitLockerPreview -Name $name -Targets $targets -Settings (Get-RemovalValue $config.Settings 'Glpi') -Credentials $GlpiCredentials -AllowUnmappedGlpi:(-not $ArchiveOnly) }
        }
        catch { $errorText = $_.Exception.Message }
        [void]$entries.Add([pscustomobject]@{ Name = $name; Sources = $rowSources; Targets = $targets; Error = $errorText; Backup=$backup; HybridIdentity=$hybrid })
    }
    if ((Get-RemovalContextKey $selectedSources) -ne $contextKey) { throw 'La sessione Graph è cambiata durante la verifica. Ripetere la preparazione.' }
    $planId = [guid]::NewGuid().ToString()
    $created = [datetimeoffset]::UtcNow
    $script:RemovalPlans[$planId] = [pscustomobject]@{
        Id = $planId; CreatedAtUtc = $created; Sources = $selectedSources; Controllers = $controllers
        RegisteredObjectIds=$registeredIds;ContextKey = $contextKey; Entries = $entries.ToArray(); ArchiveOnly=[bool]$ArchiveOnly; GraphAuthentication=$config.GraphAuthentication; GlpiSettings=(Get-RemovalValue $config.Settings 'Glpi'); Credentials=$GlpiCredentials
    }
    # La vista passata alla UI non contiene gli oggetti interni del piano.
    $view = @($entries | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; Error = $_.Error; HybridIdentity=(ConvertTo-RemovalHybridView $_.HybridIdentity); Backup=$_.Backup | Select-Object ComputerId,Name,GlpiName,Serial,EntityId,RequiresMappingConfirmation,Warning,MatchBy,@{Name='ArchiveAvailable';Expression={[bool](Get-RemovalValue $_ 'ArchiveAvailable' $true)}},@{Name='GlpiMatchCount';Expression={[int](Get-RemovalValue $_ 'GlpiMatchCount' 1)}},@{Name='KeyCount';Expression={$_.Keys.Count}},@{Name='Keys';Expression={@($_.Keys | Select-Object KeyId,Volume,CreatedAt,@{Name='Origins';Expression={@($_.Origins | ForEach-Object {[string]$_})}})}}; Targets = @($_.Targets | ForEach-Object {
            $copy = $_ | Select-Object Source, Name, Id, DomainController, DistinguishedName, LinkId, SerialNumber, OperatingSystem, TrustType, RecoveryOnly, RegisteredOnly, OnPremisesSyncEnabled, IsManaged
            $children = @((Get-RemovalValue $_ 'AdChildren' @()) | ForEach-Object { $_ | Select-Object Id, DistinguishedName, ObjectClass, Unreadable })
            $copy | Add-Member -NotePropertyName AdChildren -NotePropertyValue $children
            $copy
        }) }
    })
    [pscustomobject]@{ PlanId = $planId; CreatedAtUtc = $created; Sources = $selectedSources.Clone(); Entries = $view; ArchiveOnly=[bool]$ArchiveOnly }
}

function Test-RemovalNotFound {
    param($ErrorRecord)
    if ($ErrorRecord.Exception.GetType().FullName -like '*ADIdentityNotFoundException' -or
        $ErrorRecord.FullyQualifiedErrorId -like '*ADIdentityNotFoundException*') { return $true }
    $exception = $ErrorRecord.Exception
    while ($null -ne $exception) {
        $response = Get-RemovalValue $exception 'Response'
        foreach ($value in @((Get-RemovalValue $exception 'ResponseStatusCode'), (Get-RemovalValue $exception 'StatusCode'), (Get-RemovalValue $response 'StatusCode'))) {
            if ($null -ne $value) { try { if ([int]$value -eq 404) { return $true } } catch { } }
        }
        $exception = $exception.InnerException
    }
    return $false
}

function Read-RemovalTargetById {
    param($Target)
    try {
        if ($Target.Source -eq 'AD') {
            $properties=@('DistinguishedName','ObjectGUID');if (-not [bool](Get-RemovalValue $Target 'RecoveryOnly' $false)) { $properties+='ProtectedFromAccidentalDeletion' }
            $record = Get-ADComputer -Server $Target.DomainController -Identity ([guid]$Target.Id) -Properties $properties -ErrorAction Stop
            return [pscustomobject]@{
                Source = 'AD'; Name = [string]$record.Name; Id = ConvertTo-RemovalId $record.ObjectGUID -Context ('AD | DC: '+$Target.DomainController+' | Computer: '+$Target.Name); DomainController = $Target.DomainController
                DistinguishedName = [string]$record.DistinguishedName; LinkId = ''; SerialNumber = ''; OperatingSystem = ''
                RecoveryOnly=[bool](Get-RemovalValue $Target 'RecoveryOnly' $false);AdChildren = @(Get-RemovalAdChildren -Computer $record -Server $Target.DomainController -RecoveryOnly:([bool](Get-RemovalValue $Target 'RecoveryOnly' $false)))
            }
        }
        $path = '/v1.0/devices'; $nameField = 'displayName'; $linkField = 'deviceId'; $select = 'id,displayName,deviceId,trustType,onPremisesSyncEnabled,isManaged'
        if ($Target.Source -eq 'Intune') {
            $path = '/v1.0/deviceManagement/managedDevices'; $nameField = 'deviceName'; $linkField = 'azureADDeviceId'
            $select = 'id,deviceName,azureADDeviceId,serialNumber,operatingSystem'
        }
        $uri = 'https://graph.microsoft.com{0}/{1}?$select={2}' -f $path, (ConvertTo-RemovalId $Target.Id), $select
        $record = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType PSObject -ErrorAction Stop
        $os = ''; $serial = ''
        if ($Target.Source -eq 'Intune') { $os = [string](Get-RemovalValue $record 'operatingSystem'); $serial = [string](Get-RemovalValue $record 'serialNumber') }
        return [pscustomobject]@{
            Source = $Target.Source; Name = [string](Get-RemovalValue $record $nameField); Id = ConvertTo-RemovalId (Get-RemovalValue $record 'id') -Context ($Target.Source+' | Computer: '+$Target.Name+' | Campo: id')
            DomainController = ''; DistinguishedName = ''; LinkId = [string](Get-RemovalValue $record $linkField); SerialNumber = $serial; OperatingSystem = $os; TrustType=[string](Get-RemovalValue $record 'trustType' '');OnPremisesSyncEnabled=(Get-RemovalValue $record 'onPremisesSyncEnabled');IsManaged=(Get-RemovalValue $record 'isManaged')
        }
    }
    catch { if (Test-RemovalNotFound $_) { return $null }; throw }
}

function New-RemovalLeafDeleteRequest {
    param([string]$DistinguishedName)
    Add-Type -AssemblyName System.DirectoryServices.Protocols -ErrorAction Stop
    # No subtree control: the DC must reject a non-leaf or an unauthorized delete.
    return (New-Object System.DirectoryServices.Protocols.DeleteRequest($DistinguishedName))
}

function New-RemovalLdapConnection {
    param([string]$Server)
    if ($Server -notmatch '^[a-zA-Z0-9][a-zA-Z0-9.-]*$') { throw 'DC LDAP non valido.' }
    Add-Type -AssemblyName System.DirectoryServices.Protocols -ErrorAction Stop
    $connection=New-Object System.DirectoryServices.Protocols.LdapConnection($Server)
    try {
        $connection.AuthType=[System.DirectoryServices.Protocols.AuthType]::Negotiate
        $connection.Timeout=[timespan]::FromSeconds(20)
        $connection.SessionOptions.ProtocolVersion=3
        $connection.SessionOptions.Signing=$true;$connection.SessionOptions.Sealing=$true
        $connection.SessionOptions.ReferralChasing=[System.DirectoryServices.Protocols.ReferralChasingOptions]::None
        $connection.Bind()
        return $connection
    }
    catch { $connection.Dispose();throw }
}

function Remove-RemovalUnreadableAdLeaf {
    [CmdletBinding(SupportsShouldProcess=$true,ConfirmImpact='High')]
    param($Child,$Target)
    Assert-ExplorerRemovalWriteAccess
    if ($Target.Source -ne 'AD' -or -not [bool](Get-RemovalValue $Child 'Unreadable' $false) -or [bool](Get-RemovalValue $Target 'RecoveryOnly' $false)) { throw 'Eliminazione per DN non autorizzata per questo oggetto.' }
    $live=Read-RemovalTargetById $Target
    if ($null -eq $live) { return $false }
    if (-not (Test-RemovalSameTarget $Target $live) -or -not $Child.DistinguishedName.EndsWith(','+$live.DistinguishedName,[StringComparison]::OrdinalIgnoreCase)) { throw 'Computer o percorso AD cambiati prima della cancellazione del figlio.' }
    $matches=@($live.AdChildren | Where-Object { $_.DistinguishedName -ieq $Child.DistinguishedName })
    if (-not $matches.Count) { return $false }
    if ($matches.Count -ne 1 -or -not (Test-RemovalSameAdChild $Child $matches[0])) { throw 'Oggetto figlio AD cambiato dopo la conferma.' }
    if (-not $PSCmdlet.ShouldProcess(($Target.DomainController+' / '+$Child.DistinguishedName),'Elimina singolo figlio AD non leggibile; chiavi AD non garantite')) { return $false }
    $request=New-RemovalLeafDeleteRequest $Child.DistinguishedName
    if ($request.DistinguishedName -cne $Child.DistinguishedName -or $request.Controls.Count -ne 0) { throw 'Richiesta di cancellazione LDAP non valida.' }
    $connection=$null
    try {
        $connection=New-RemovalLdapConnection $Target.DomainController
        $beforeWrite=Read-RemovalTargetById $Target
        if ($null -eq $beforeWrite -or -not (Test-RemovalSameTarget $Target $beforeWrite)) { throw 'Computer AD cambiato durante la connessione LDAP.' }
        if (-not @($beforeWrite.AdChildren | Where-Object { $_.DistinguishedName -ieq $Child.DistinguishedName }).Count) { return $false }
        [void]$connection.SendRequest($request)
    }
    catch {
        $exception=$_.Exception;$code=-1
        while ($null -ne $exception) {
            $response=Get-RemovalValue $exception 'Response'
            if ($null -ne $response) { $code=[int]$response.ResultCode;break }
            $exception=$exception.InnerException
        }
        if ($code -eq 32) { return $false }
        if ($code -eq 50) { throw 'AD nega l eliminazione del figlio: permessi di cancellazione insufficienti.' }
        if ($code -eq 66) { throw 'Il figlio AD contiene altri oggetti: la cancellazione ordinaria e stata rifiutata. Nessuna eliminazione di sottoalbero tentata.' }
        throw 'Eliminazione LDAP del figlio non confermata. Aggiornare la ricerca prima di riprovare.'
    }
    finally { if ($null -ne $connection) { $connection.Dispose() } }
    $after=Read-RemovalTargetById $Target
    if ($null -ne $after -and @($after.AdChildren | Where-Object { $_.DistinguishedName -ieq $Child.DistinguishedName }).Count) { throw 'Cancellazione del figlio inviata ma assenza non confermata sul DC.' }
    return $true
}

function Remove-RemovalTarget {
    param($Target, $Results, $ProgressQueue)
    Assert-ExplorerRemovalWriteAccess
    if ($Target.Source -eq 'AD') {
        # Singoli figli confermati: per GUID se leggibili, per DN con consenso
        # dedicato se non leggibili. Mai controlli di eliminazione del sottoalbero.
        foreach ($child in @($Target.AdChildren | Sort-Object @{Expression={$_.DistinguishedName.Length};Descending=$true}, Id)) {
            $state = 'Eliminato'; $errorText = ''
            try {
                $live = Read-RemovalAdChildById $child $Target
                if ($null -eq $live) { $state = 'Già assente' }
                else {
                    if ([bool](Get-RemovalValue $child 'Unreadable' $false)) {
                        if (-not (Remove-RemovalUnreadableAdLeaf -Child $child -Target $Target -Confirm:$false)) { $state='Gia assente' }
                    }
                    else {
                        try { Remove-ADObject -Server $Target.DomainController -Identity ([guid]$child.Id) -Confirm:$false -ErrorAction Stop }
                        catch { if (Test-RemovalNotFound $_) { $state = 'Già assente' } else { throw } }
                    }
                }
            }
            catch { $state = 'Errore'; $errorText = $_.Exception.Message }
            $reportId=$child.Id;if ([bool](Get-RemovalValue $child 'Unreadable' $false)) { $reportId=$child.DistinguishedName }
            $result = New-RemovalResult $Target.Name 'AD (figlio)' $Target.DomainController $reportId $state $errorText
            [void]$Results.Add($result); Send-RemovalProgress $ProgressQueue ($Target.Name + ' - AD (figlio): ' + $state) $result
            if ($state -eq 'Errore') { throw ('Rimozione oggetto figlio AD interrotta: ' + $errorText) }
        }
        Remove-ADComputer -Server $Target.DomainController -Identity ([guid](ConvertTo-RemovalId $Target.Id)) -Confirm:$false -ErrorAction Stop
    }
    elseif ($Target.Source -eq 'Intune') {
        if ($Target.OperatingSystem -ne 'Windows') { throw 'Rimozione Intune consentita soltanto per Windows.' }
        $uri = 'https://graph.microsoft.com/v1.0/deviceManagement/managedDevices/{0}' -f (ConvertTo-RemovalId $Target.Id)
        Invoke-MgGraphRequest -Method DELETE -Uri $uri -ErrorAction Stop | Out-Null
    }
    elseif ($Target.Source -eq 'Entra') {
        $uri = 'https://graph.microsoft.com/v1.0/devices/{0}' -f (ConvertTo-RemovalId $Target.Id)
        Invoke-MgGraphRequest -Method DELETE -Uri $uri -ErrorAction Stop | Out-Null
    }
    else { throw 'Origine di rimozione non consentita.' }
}

function New-RemovalResult {
    param([string]$Name, [string]$Source, [string]$Destination, [string]$Id, [string]$State, [string]$ErrorText)
    [pscustomobject]@{ Name = $Name; Source = $Source; Destination = $Destination; Id = $Id; State = $State; Error = $ErrorText }
}

function Invoke-ExplorerRemovalPlan {
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory = $true)][string]$PlanId,
        $ProgressQueue,
        [Threading.CancellationTokenSource]$Cancellation,
        [switch]$IncludeAdChildren,
        [switch]$ConfirmGlpiMapping,
        [string[]]$ConfirmBitLockerLossFor=@(),
        [string[]]$ConfirmHybridMismatchFor=@(),
        [string[]]$ConfirmUnreadableAdChildrenFor=@()
    )
    Assert-ExplorerRemovalWriteAccess
    if (-not $script:RemovalPlans.ContainsKey($PlanId)) { throw 'Anteprima non valida o già utilizzata. Ripetere la verifica.' }
    $plan = $script:RemovalPlans[$PlanId]
    $script:RemovalPlans.Remove($PlanId)
    if (([datetimeoffset]::UtcNow - $plan.CreatedAtUtc).TotalMinutes -gt 5) { throw 'Anteprima scaduta. Ripetere la verifica.' }
    Initialize-RemovalSources $plan.Sources $ProgressQueue -ArchiveOnly:$plan.ArchiveOnly -GraphAuthentication $plan.GraphAuthentication
    if ((Get-RemovalContextKey $plan.Sources) -ne $plan.ContextKey) { throw 'Account o tenant Graph cambiato. Ripetere la verifica.' }
    $results = New-Object 'System.Collections.Generic.List[object]'
    $writesAttempted = $false; $archived=0
    $order = @{ Intune = 0; AD = 1; Entra = 2 }
    try {
        foreach ($entry in $plan.Entries) {
            $reason = $entry.Error
            $state = 'Bloccato'
            if ($null -ne $Cancellation -and $Cancellation.IsCancellationRequested) { $reason = 'Interruzione richiesta prima di questo computer.'; $state = 'Annullato' }
            if ([string]::IsNullOrWhiteSpace($reason) -and -not $IncludeAdChildren -and -not $plan.ArchiveOnly -and
                @($entry.Targets | Where-Object { $_.Source -eq 'AD' -and $_.AdChildren.Count -gt 0 }).Count -gt 0) {
                $reason = 'Il computer contiene oggetti figli AD. Confermare esplicitamente la loro eliminazione nell''anteprima, incluse eventuali informazioni di recupero BitLocker.'
            }
            $unreadableAd=@($entry.Targets | Where-Object Source -eq 'AD' | ForEach-Object { $_.AdChildren } | Where-Object { [bool](Get-RemovalValue $_ 'Unreadable' $false) })
            if ([string]::IsNullOrWhiteSpace($reason) -and $unreadableAd.Count -and ($plan.ArchiveOnly -or $ConfirmUnreadableAdChildrenFor -notcontains $entry.Name)) {
                $reason='Confermare per questo computer la rimozione dei figli AD non leggibili e il rischio di perdita delle chiavi AD non recuperate.'
            }
            $hybrid=Get-RemovalValue $entry 'HybridIdentity' $null
            if ([string]::IsNullOrWhiteSpace($reason) -and -not $plan.ArchiveOnly -and $null -ne $hybrid -and $hybrid.RequiresConfirmation -and $ConfirmHybridMismatchFor -notcontains $entry.Name) {
                $reason='Confermare esplicitamente per questo computer la discordanza tra GUID AD e Device ID Entra hybrid.'
            }
            $withoutGlpi=$null -ne $entry.Backup -and -not [bool](Get-RemovalValue $entry.Backup 'ArchiveAvailable' $true)
            if ([string]::IsNullOrWhiteSpace($reason) -and $withoutGlpi -and ($plan.ArchiveOnly -or $ConfirmBitLockerLossFor -notcontains $entry.Name)) {
                $reason='Confermare esplicitamente per questo computer la cancellazione senza archivio GLPI e il rischio di perdita delle chiavi BitLocker.'
            }
            if ([string]::IsNullOrWhiteSpace($reason) -and $null -ne $entry.Backup -and $entry.Backup.RequiresMappingConfirmation -and -not $ConfirmGlpiMapping) { $reason='Confermare esplicitamente l''abbinamento alla scheda GLPI: le fonti selezionate non consentono un confronto completo dei seriali.' }
            if ([string]::IsNullOrWhiteSpace($reason)) {
                try {
                    if ((Get-RemovalContextKey $plan.Sources) -ne $plan.ContextKey) { throw 'Sessione Graph cambiata.' }
                    Send-RemovalProgress $ProgressQueue ($(if ($plan.ArchiveOnly) { "Rilettura prima di archiviare: " } else { "Rilettura prima di eliminare: " }) + $entry.Name)
                    $current = @(Get-RemovalTargets -Name $entry.Name -Sources $entry.Sources -Controllers $plan.Controllers -ArchiveOnly:$plan.ArchiveOnly)
                    $current=@(Select-RemovalRegisteredTargets -Targets $current -RegisteredObjectIds $plan.RegisteredObjectIds)
                    $expected = @{}
                    foreach ($target in $entry.Targets) { $expected[(Get-RemovalTargetKey $target)] = $target }
                    foreach ($target in $current) {
                        $key = Get-RemovalTargetKey $target
                        if (-not $expected.ContainsKey($key) -or -not (Test-RemovalSameTarget $expected[$key] $target)) {
                            throw 'Gli oggetti sono cambiati dopo la anteprima. Ripetere la verifica.'
                        }
                    }
                    foreach ($target in $entry.Targets) {
                        $live = Read-RemovalTargetById $target
                        if ($null -ne $live -and -not (Test-RemovalSameTarget $target $live)) {
                            throw 'Un oggetto verificato per ID o i suoi figli AD sono cambiati. Ripetere la verifica.'
                        }
                        if ($null -ne $live -and $target.Source -eq 'AD') {
                            foreach ($child in $target.AdChildren) { [void](Read-RemovalAdChildById $child $target) }
                        }
                    }
                    if (-not $plan.ArchiveOnly -and $null -ne $hybrid -and @($hybrid.Records | Where-Object TrustType -eq 'ServerAd').Count) {
                        $freshHybrid=Get-RemovalHybridIdentity -Name $entry.Name -Targets $current -Sources $entry.Sources -Controllers $plan.Controllers
                        if ($hybrid.Signature -ine $freshHybrid.Signature) { throw 'Identita hybrid AD/Entra cambiata dopo l''anteprima. Ripetere verifica e conferma.' }
                    }
                    if ($null -ne $entry.Backup) {
                        $freshBackup=Get-RemovalBitLockerPreview -Name $entry.Name -Targets $current -Settings $plan.GlpiSettings -Credentials $plan.Credentials -AllowUnmappedGlpi:(-not $plan.ArchiveOnly)
                        if (-not (Test-ExplorerBitLockerSnapshot $entry.Backup $freshBackup)) { throw 'Identita GLPI o chiavi BitLocker cambiate dopo l''anteprima.' }
                    }
                    if ((Get-RemovalContextKey $plan.Sources) -ne $plan.ContextKey) { throw 'Sessione Graph cambiata durante la verifica.' }
                }
                catch { $reason = $_.Exception.Message }
            }
            if (-not [string]::IsNullOrWhiteSpace($reason)) {
                $result = New-RemovalResult $entry.Name 'Verifica' '' '' $state $reason
                [void]$results.Add($result); Send-RemovalProgress $ProgressQueue $entry.Name $result
                continue
            }
            if ($entry.Targets.Count -eq 0) {
                $result = New-RemovalResult $entry.Name 'Verifica' '' '' 'Già assente' ''
                [void]$results.Add($result); Send-RemovalProgress $ProgressQueue $entry.Name $result
                continue
            }
            if ($withoutGlpi) {
                if (-not $PSCmdlet.ShouldProcess($entry.Name,'Prosegui senza archivio GLPI dopo conferma del rischio BitLocker')) {
                    foreach ($target in $entry.Targets) { [void]$results.Add((New-RemovalResult $entry.Name $target.Source $target.DomainController $target.Id 'Simulato' '')) }
                    continue
                }
                $receipt=[pscustomobject]@{Count=$entry.Backup.Keys.Count;Keys=$entry.Backup.Keys;WithoutGlpi=$true}
                $backupResult=New-RemovalResult $entry.Name 'BitLocker' '' '' 'Senza archivio GLPI' 'Rischio di perdita chiavi confermato dall''operatore; nessuna nota GLPI creata.'
                [void]$results.Add($backupResult);Send-RemovalProgress $ProgressQueue $entry.Name $backupResult
            }
            else {
                if (-not $PSCmdlet.ShouldProcess(('GLPI: '+$entry.Name+' / '+$entry.Backup.ComputerId), 'Archivia e verifica le chiavi BitLocker')) {
                    foreach ($target in $entry.Targets) { [void]$results.Add((New-RemovalResult $entry.Name $target.Source $target.DomainController $target.Id 'Simulato' '')) }
                    continue
                }
                try {
                    $receipt=Save-RemovalBitLockerBackup -Preview $entry.Backup -Targets $current -Plan $plan -ProgressQueue $ProgressQueue
                    $archived+=$receipt.Count
                    $backupResult=New-RemovalResult $entry.Name 'BitLocker' ('GLPI '+$entry.Backup.ComputerId) '' 'Archiviato' ($receipt.Count.ToString()+' chiavi verificate')
                    [void]$results.Add($backupResult); Send-RemovalProgress $ProgressQueue $entry.Name $backupResult
                }
                catch {
                    $backupResult=New-RemovalResult $entry.Name 'BitLocker' '' '' 'Bloccato' $_.Exception.Message
                    [void]$results.Add($backupResult); Send-RemovalProgress $ProgressQueue $entry.Name $backupResult
                    continue
                }
            }
            if ($plan.ArchiveOnly) { continue }
            if ($unreadableAd.Count) {
                $warning=New-RemovalResult $entry.Name 'AD (avviso)' '' '' 'Avviso' 'Confermata eliminazione dei figli AD non leggibili. Archiviate solo le chiavi recuperate: le eventuali chiavi AD non lette non sono garantite nel backup.'
                [void]$results.Add($warning);Send-RemovalProgress $ProgressQueue $entry.Name $warning
            }
            $blocked = $false
            foreach ($target in @($entry.Targets | Sort-Object @{ Expression = { $order[$_.Source] } }, DomainController, Id)) {
                $errorText = ''; $targetState = 'Eliminato'
                if ($blocked) { $targetState = 'Saltato'; $errorText = 'Interrotto per errore precedente su questo computer.' }
                else {
                    try {
                        $live = Read-RemovalTargetById $target
                        if ($null -eq $live) { $targetState = 'Già assente' }
                        elseif (-not (Test-RemovalSameTarget $target $live)) { throw 'Identità, nome o piattaforma cambiati dopo la verifica.' }
                        elseif ($PSCmdlet.ShouldProcess(('{0}: {1} / {2} / {3}' -f $target.Source, $target.Name, $target.DomainController, $target.Id), 'Elimina registrazione')) {
                            Test-RemovalBitLockerCoverage -Target $live -Receipt $receipt
                            $writesAttempted = $true
                            try { Remove-RemovalTarget -Target $target -Results $results -ProgressQueue $ProgressQueue }
                            catch { if (Test-RemovalNotFound $_) { $targetState = 'Già assente' } else { throw } }
                        }
                        else { $targetState = 'Simulato' }
                    }
                    catch { $targetState = 'Errore'; $errorText = $_.Exception.Message; $blocked = $true }
                }
                $result = New-RemovalResult $entry.Name $target.Source $target.DomainController $target.Id $targetState $errorText
                [void]$results.Add($result); Send-RemovalProgress $ProgressQueue ($entry.Name + ' - ' + $target.Source + ': ' + $targetState) $result
            }
        }
    }
    finally {
        if ($writesAttempted -or @($results | Where-Object { $_.Source -in @('Entra', 'Intune') -and $_.State -eq 'Già assente' }).Count -gt 0) {
            Clear-ExplorerCloudCache
        }
    }
    [pscustomobject]@{
        Results = $results.ToArray(); WritesAttempted = $writesAttempted; Archived=$archived; ArchiveOnly=$plan.ArchiveOnly
        Deleted = @($results | Where-Object { $_.State -eq 'Eliminato' }).Count
        Failed = @($results | Where-Object { $_.State -in @('Errore', 'Bloccato') }).Count
    }
}

function Get-ExplorerRemovalPlanKeys {
    [CmdletBinding()]
    param([Parameter(Mandatory=$true)][string]$PlanId,[Parameter(Mandatory=$true)][string[]]$Names)
    if (-not $script:RemovalPlans.ContainsKey($PlanId)) { throw 'Anteprima non valida. Ripetere la verifica.' }
    $plan=$script:RemovalPlans[$PlanId]
    if (([datetimeoffset]::UtcNow-$plan.CreatedAtUtc).TotalMinutes -gt 5) { throw 'Anteprima scaduta. Ripetere la verifica.' }
    if ((Get-RemovalContextKey $plan.Sources) -ne $plan.ContextKey) { throw 'Sessione cambiata. Ripetere la verifica.' }
    $records=New-Object 'Collections.Generic.List[object]'
    foreach ($name in @($Names | Sort-Object -Unique)) {
        $entries=@($plan.Entries | Where-Object Name -eq $name)
        if ($entries.Count -ne 1 -or $entries[0].Error -or $null -eq $entries[0].Backup -or [bool](Get-RemovalValue $entries[0].Backup 'ArchiveAvailable' $true)) { throw 'Computer non incluso nella conferma senza archivio GLPI.' }
        $entry=$entries[0]
        foreach ($target in $entry.Targets) { $live=Read-RemovalTargetById $target;if ($null -eq $live -or -not (Test-RemovalSameTarget $target $live)) { throw 'Oggetti cambiati dopo l''anteprima. Ripetere la verifica.' } }
        $keys=@(Get-ExplorerBitLockerKeys -Targets $entry.Targets)
        $snapshot=$entry.Backup | Select-Object *;$snapshot.Keys=$keys
        if (-not (Test-ExplorerBitLockerSnapshot $entry.Backup $snapshot)) { throw 'Chiavi BitLocker cambiate. Ripetere anteprima e conferma.' }
        foreach ($key in $keys) { [void]$records.Add([pscustomobject]@{Name=$entry.Name;Serial=$entry.Backup.Serial;KeyId=$key.KeyId;Password=$key.Password;Volume=$key.Volume;Origins=@($key.Origins)}) }
    }
    if ((Get-RemovalContextKey $plan.Sources) -ne $plan.ContextKey) { throw 'Sessione cambiata durante la lettura. Ripetere la verifica.' }
    return $records.ToArray()
}

Export-ModuleMember -Function Get-ExplorerRemovalPlanKeys, Set-ExplorerRemovalReadOnly, New-ExplorerRemovalPlan, Invoke-ExplorerRemovalPlan
