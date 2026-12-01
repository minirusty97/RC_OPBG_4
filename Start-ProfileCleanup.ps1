#requires -Version 5.1

<#
.SYNOPSIS
    Console grafica per inventariare e rimuovere in sicurezza i profili
    utente presenti su PC Windows remoti.

.DESCRIPTION
    Metodi supportati:
      1. PowerShell Remoting / WinRM.
      2. PsExec con staging temporaneo via ADMIN$, senza inserire la password
         nella riga di comando.
      3. CIM su DCOM, con lettura registro tramite StdRegProv.

    Active Directory viene interrogata esclusivamente in lettura tramite LDAP.
    La rimozione riguarda solo il profilo locale sul PC selezionato e usa il
    provider Win32_UserProfile. Non vengono mai usati Remove-Item, Set-ADUser
    o CommitChanges.

    Ogni profilo viene ricontrollato sul computer remoto prima della conferma
    e nuovamente subito prima della rimozione.

.NOTES
    Compatibile con Windows PowerShell 5.1.
#>

[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'Questo script puo essere eseguito solo su Windows.'
}

if ([Threading.Thread]::CurrentThread.ApartmentState -ne [Threading.ApartmentState]::STA) {
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        throw 'Avviare lo script con Windows PowerShell in modalita STA.'
    }

    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -STA -File "{0}"' -f $PSCommandPath.Replace('"', '""')
    Start-Process -FilePath $windowsPowerShell -ArgumentList $arguments
    return
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml
Add-Type -AssemblyName System.DirectoryServices

$script:ProfileListSubKey = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
$script:ProfileItems = @()
$script:VisibleItems = @()
$script:TargetCredential = $null
$script:TargetComputer = $null
$script:TargetProfilesRoot = $null
$script:TargetLocalAdminSid = $null
$script:ConnectionMode = $null
$script:PSSession = $null
$script:CimSession = $null
$script:LastAdState = $null
$script:AuditLogPath = $null
$script:IsBusy = $false
$script:InventoryLoaded = $false

function Get-ObjectPropertyValue {
    param(
        [Parameter(Mandatory = $true)]
        $InputObject,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) {
        return $property.Value
    }

    return $null
}

function Convert-ToUInt32Bits {
    param(
        [Parameter(Mandatory = $true)]
        $Value
    )

    if ($Value -is [uint32]) {
        return [uint32]$Value
    }

    if ($Value -is [int32]) {
        return [BitConverter]::ToUInt32(
            [BitConverter]::GetBytes([int32]$Value),
            0
        )
    }

    return [Convert]::ToUInt32($Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Convert-FileTimePartsToInt64 {
    param(
        $LowPart,
        $HighPart
    )

    if ($null -eq $LowPart -or $null -eq $HighPart) {
        return [int64]0
    }

    try {
        [uint64]$low = Convert-ToUInt32Bits -Value $LowPart
        [uint64]$high = Convert-ToUInt32Bits -Value $HighPart
        [uint64]$fileTime = ($high * [uint64]4294967296) + $low

        if ($fileTime -eq 0 -or $fileTime -gt [uint64]([int64]::MaxValue)) {
            return [int64]0
        }

        $date = [DateTime]::FromFileTimeUtc([int64]$fileTime)
        if ($date.Year -lt 1970 -or $date -gt [DateTime]::UtcNow.AddDays(2)) {
            return [int64]0
        }

        return [int64]$fileTime
    }
    catch {
        return [int64]0
    }
}

function Convert-AnyDateToFileTimeUtc {
    param(
        $Value
    )

    if ($null -eq $Value) {
        return [int64]0
    }

    try {
        if ($Value -is [DateTime]) {
            $date = [DateTime]$Value
        }
        elseif ([string]$Value -match '^\d{14}\.\d{6}[\+\-]\d{3}$') {
            $date = [Management.ManagementDateTimeConverter]::ToDateTime([string]$Value)
        }
        else {
            $date = [DateTime]::Parse(
                [string]$Value,
                [Globalization.CultureInfo]::InvariantCulture
            )
        }

        if ($date.Year -lt 1970 -or $date -gt (Get-Date).AddDays(2)) {
            return [int64]0
        }

        return [int64]$date.ToUniversalTime().ToFileTimeUtc()
    }
    catch {
        return [int64]0
    }
}

function Convert-FileTimeToLocalDate {
    param(
        [int64]$FileTimeUtc
    )

    if ($FileTimeUtc -le 0) {
        return $null
    }

    try {
        return [DateTime]::FromFileTimeUtc($FileTimeUtc).ToLocalTime()
    }
    catch {
        return $null
    }
}

function Test-PathInsideRoot {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Root
    )

    try {
        $fullPath = [IO.Path]::GetFullPath(
            [Environment]::ExpandEnvironmentVariables($Path)
        ).TrimEnd('\')

        $fullRoot = [IO.Path]::GetFullPath(
            [Environment]::ExpandEnvironmentVariables($Root)
        ).TrimEnd('\')

        if ($fullPath.Equals($fullRoot, [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }

        return $fullPath.StartsWith(
            $fullRoot + '\',
            [StringComparison]::OrdinalIgnoreCase
        )
    }
    catch {
        return $false
    }
}

function Normalize-ComputerName {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )

    $normalized = $ComputerName.Trim()
    while ($normalized.StartsWith('\')) {
        $normalized = $normalized.Substring(1)
    }

    if ($normalized -eq '.') {
        return $normalized
    }

    if (
        [string]::IsNullOrWhiteSpace($normalized) -or
        $normalized -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,252}$'
    ) {
        throw 'Inserire un nome computer o FQDN valido.'
    }

    return $normalized
}

function Test-IsLocalTarget {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )

    $candidates = @(
        '.',
        'localhost',
        $env:COMPUTERNAME,
        [Net.Dns]::GetHostName()
    )

    try {
        $candidates += [Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName
    }
    catch {
        # Il confronto NetBIOS resta disponibile.
    }

    return @($candidates | Where-Object {
        -not [string]::IsNullOrWhiteSpace($_) -and
        $_.Equals($ComputerName, [StringComparison]::OrdinalIgnoreCase)
    }).Count -gt 0
}

function Get-ComboContent {
    param(
        [Parameter(Mandatory = $true)]
        $ComboBox
    )

    $selected = $ComboBox.SelectedItem
    if ($null -ne $selected -and $null -ne $selected.Content) {
        return [string]$selected.Content
    }

    return ''
}

# Questo blocco viene eseguito direttamente sul computer di destinazione
# tramite WinRM, PsExec o localmente.
$script:RemoteInventoryScript = {
    Set-StrictMode -Version 2.0
    $ErrorActionPreference = 'Stop'

    $profileListPath = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'

    function Get-SafeProperty {
        param($Object, [string]$Name)
        $property = $Object.PSObject.Properties[$Name]
        if ($null -ne $property) {
            return $property.Value
        }
        return $null
    }

    function Convert-UInt32Bits {
        param($Value)
        if ($Value -is [uint32]) {
            return [uint32]$Value
        }
        if ($Value -is [int32]) {
            return [BitConverter]::ToUInt32(
                [BitConverter]::GetBytes([int32]$Value),
                0
            )
        }
        return [Convert]::ToUInt32($Value)
    }

    function Convert-PartsToFileTime {
        param($Low, $High)
        if ($null -eq $Low -or $null -eq $High) {
            return [int64]0
        }

        try {
            [uint64]$lowValue = Convert-UInt32Bits $Low
            [uint64]$highValue = Convert-UInt32Bits $High
            [uint64]$fileTime = ($highValue * [uint64]4294967296) + $lowValue
            if ($fileTime -eq 0 -or $fileTime -gt [uint64]([int64]::MaxValue)) {
                return [int64]0
            }

            $date = [DateTime]::FromFileTimeUtc([int64]$fileTime)
            if ($date.Year -lt 1970 -or $date -gt [DateTime]::UtcNow.AddDays(2)) {
                return [int64]0
            }

            return [int64]$fileTime
        }
        catch {
            return [int64]0
        }
    }

    function Convert-DateToFileTime {
        param($Value)
        if ($null -eq $Value) {
            return [int64]0
        }

        try {
            if ($Value -is [DateTime]) {
                $date = [DateTime]$Value
            }
            elseif ([string]$Value -match '^\d{14}\.\d{6}[\+\-]\d{3}$') {
                $date = [Management.ManagementDateTimeConverter]::ToDateTime([string]$Value)
            }
            else {
                $date = [DateTime]::Parse([string]$Value)
            }

            if ($date.Year -lt 1970 -or $date -gt (Get-Date).AddDays(2)) {
                return [int64]0
            }

            return [int64]$date.ToUniversalTime().ToFileTimeUtc()
        }
        catch {
            return [int64]0
        }
    }

    function Get-LastUse {
        param($Profile)

        $registryPath = Join-Path $profileListPath ([string]$Profile.SID)
        [int64]$loadTime = 0
        [int64]$unloadTime = 0

        try {
            $data = Get-ItemProperty -LiteralPath $registryPath -ErrorAction Stop
            $loadTime = Convert-PartsToFileTime `
                (Get-SafeProperty $data 'LocalProfileLoadTimeLow') `
                (Get-SafeProperty $data 'LocalProfileLoadTimeHigh')
            $unloadTime = Convert-PartsToFileTime `
                (Get-SafeProperty $data 'LocalProfileUnLoadTimeLow') `
                (Get-SafeProperty $data 'LocalProfileUnLoadTimeHigh')
        }
        catch {
            # Si usano le fonti successive.
        }

        if ($unloadTime -gt 0 -and ($loadTime -le 0 -or $unloadTime -ge $loadTime)) {
            return [pscustomobject]@{
                FileTimeUtc = $unloadTime
                Source      = 'Servizio profili: ultimo scaricamento'
            }
        }

        if ($loadTime -gt 0) {
            return [pscustomobject]@{
                FileTimeUtc = $loadTime
                Source      = 'Servizio profili: ultimo caricamento'
            }
        }

        $cimTime = Convert-DateToFileTime $Profile.LastUseTime
        if ($cimTime -gt 0) {
            return [pscustomobject]@{
                FileTimeUtc = $cimTime
                Source      = 'Win32_UserProfile.LastUseTime'
            }
        }

        foreach ($fileName in @('NTUSER.MAN', 'NTUSER.DAT')) {
            try {
                $candidate = Join-Path ([string]$Profile.LocalPath) $fileName
                if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                    $fileTime = [int64](Get-Item -LiteralPath $candidate -Force).LastWriteTimeUtc.ToFileTimeUtc()
                    if ($fileTime -gt 0) {
                        return [pscustomobject]@{
                            FileTimeUtc = $fileTime
                            Source      = "$fileName (ripiego, meno affidabile)"
                        }
                    }
                }
            }
            catch {
                # Data non leggibile.
            }
        }

        return [pscustomobject]@{
            FileTimeUtc = [int64]0
            Source      = 'Data non disponibile'
        }
    }

    function Resolve-AccountName {
        param([string]$Sid, [string]$Path)

        try {
            $sidObject = [Security.Principal.SecurityIdentifier]::new($Sid)
            return $sidObject.Translate([Security.Principal.NTAccount]).Value
        }
        catch {
            if (-not [string]::IsNullOrWhiteSpace($Path)) {
                return Split-Path -Path $Path -Leaf
            }
            return $Sid
        }
    }

    $profilesRootRaw = Get-ItemPropertyValue `
        -LiteralPath $profileListPath `
        -Name ProfilesDirectory `
        -ErrorAction Stop
    $profilesRoot = [IO.Path]::GetFullPath(
        [Environment]::ExpandEnvironmentVariables([string]$profilesRootRaw)
    ).TrimEnd('\')

    $localAdminSid = $null
    try {
        $localAdmin = Get-CimInstance `
            -ClassName Win32_UserAccount `
            -Filter 'LocalAccount=True' `
            -ErrorAction Stop |
            Where-Object { $_.SID -match '-500$' } |
            Select-Object -First 1
        if ($null -ne $localAdmin) {
            $localAdminSid = [string]$localAdmin.SID
        }
    }
    catch {
        $localAdminSid = $null
    }

    $rows = @(
        Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop |
            Where-Object {
                -not [bool]$_.Special -and
                -not [string]::IsNullOrWhiteSpace([string]$_.SID) -and
                -not [string]::IsNullOrWhiteSpace([string]$_.LocalPath)
            } |
            ForEach-Object {
                $lastUse = Get-LastUse $_
                [pscustomobject]@{
                    Account         = Resolve-AccountName ([string]$_.SID) ([string]$_.LocalPath)
                    SID             = [string]$_.SID
                    ProfilePath     = [string]$_.LocalPath
                    LastUseFileTime = [int64]$lastUse.FileTimeUtc
                    LastUseSource   = [string]$lastUse.Source
                    Loaded          = [bool]$_.Loaded
                    RefCount        = if ($null -eq $_.refCount) { 0 } else { [int]$_.refCount }
                    Special         = [bool]$_.Special
                    Status          = if ($null -eq $_.Status) { 0 } else { [int]$_.Status }
                }
            }
    )

    [pscustomobject]@{
        ComputerName  = $env:COMPUTERNAME
        ProfilesRoot  = $profilesRoot
        LocalAdminSid = $localAdminSid
        Profiles      = [object[]]$rows
    }
}

# Validazione e cancellazione vengono eseguite sul target. Lo stesso blocco
# supporta il controllo preliminare e l'azione effettiva.
$script:RemoteProfileActionScript = {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Sid,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedPath,

        [Parameter(Mandatory = $true)]
        [bool]$Delete
    )

    Set-StrictMode -Version 2.0
    $ErrorActionPreference = 'Stop'
    $profileListPath = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'

    function New-ActionResult {
        param(
            [bool]$Success,
            [bool]$Removed,
            [string]$Detail
        )

        return [pscustomobject]@{
            Success = $Success
            Removed = $Removed
            Detail  = $Detail
        }
    }

    function Test-InsideRoot {
        param([string]$Path, [string]$Root)
        try {
            $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd('\')
            $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\')
            if ($fullPath.Equals($fullRoot, [StringComparison]::OrdinalIgnoreCase)) {
                return $false
            }
            return $fullPath.StartsWith(
                $fullRoot + '\',
                [StringComparison]::OrdinalIgnoreCase
            )
        }
        catch {
            return $false
        }
    }

    try {
        $profilesRootRaw = Get-ItemPropertyValue `
            -LiteralPath $profileListPath `
            -Name ProfilesDirectory `
            -ErrorAction Stop
        $profilesRoot = [IO.Path]::GetFullPath(
            [Environment]::ExpandEnvironmentVariables([string]$profilesRootRaw)
        ).TrimEnd('\')

        $profiles = @(
            Get-CimInstance `
                -ClassName Win32_UserProfile `
                -Filter ("SID='{0}'" -f $Sid) `
                -ErrorAction Stop
        )

        if ($profiles.Count -ne 1) {
            return New-ActionResult $false $false 'Il profilo non esiste piu o non e univoco.'
        }

        $profile = $profiles[0]
        $reasons = [Collections.Generic.List[string]]::new()
        $actualPath = [string]$profile.LocalPath

        if ([bool]$profile.Special) {
            $reasons.Add('profilo speciale di Windows')
        }
        if ([bool]$profile.Loaded) {
            $reasons.Add('profilo attualmente caricato')
        }
        if ($null -ne $profile.refCount -and [int]$profile.refCount -gt 0) {
            $reasons.Add('profilo in uso')
        }
        if (-not (Test-InsideRoot $actualPath $profilesRoot)) {
            $reasons.Add('percorso esterno alla radice profili')
        }

        try {
            $actualFull = [IO.Path]::GetFullPath($actualPath).TrimEnd('\')
            $expectedFull = [IO.Path]::GetFullPath($ExpectedPath).TrimEnd('\')
            if (-not $actualFull.Equals($expectedFull, [StringComparison]::OrdinalIgnoreCase)) {
                $reasons.Add('il percorso e cambiato dopo la selezione')
            }
        }
        catch {
            $reasons.Add('percorso profilo non valido')
        }

        $leafName = (Split-Path -Path $actualPath -Leaf).ToLowerInvariant()
        if ($leafName -in @('default', 'default user', 'public', 'all users')) {
            $reasons.Add('cartella di sistema protetta')
        }

        $localAdminSid = $null
        try {
            $localAdmin = Get-CimInstance `
                -ClassName Win32_UserAccount `
                -Filter 'LocalAccount=True' `
                -ErrorAction Stop |
                Where-Object { $_.SID -match '-500$' } |
                Select-Object -First 1
            if ($null -ne $localAdmin) {
                $localAdminSid = [string]$localAdmin.SID
            }
        }
        catch {
            $localAdminSid = $null
        }

        if (
            (-not [string]::IsNullOrWhiteSpace($localAdminSid) -and $Sid -eq $localAdminSid) -or
            ([string]::IsNullOrWhiteSpace($localAdminSid) -and $Sid -match '-500$')
        ) {
            $reasons.Add('amministratore locale incorporato')
        }

        if ($reasons.Count -gt 0) {
            return New-ActionResult $false $false ('Protetto: ' + ($reasons -join '; '))
        }

        if (-not $Delete) {
            return New-ActionResult $true $false 'Controlli remoti superati.'
        }

        Remove-CimInstance -InputObject $profile -ErrorAction Stop

        $remaining = @(
            Get-CimInstance `
                -ClassName Win32_UserProfile `
                -Filter ("SID='{0}'" -f $Sid) `
                -ErrorAction Stop
        )

        if ($remaining.Count -gt 0) {
            return New-ActionResult $false $false 'Il provider Windows non ha rimosso la registrazione del profilo.'
        }

        if (Test-Path -LiteralPath $actualPath) {
            return New-ActionResult $true $true 'Registrazione rimossa; restano elementi nella cartella. Nessuna cancellazione forzata eseguita.'
        }

        return New-ActionResult $true $true 'Profilo rimosso tramite Win32_UserProfile.'
    }
    catch {
        return New-ActionResult $false $false $_.Exception.Message
    }
}

function Find-PsExec {
    $candidates = [Collections.Generic.List[string]]::new()

    if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
        $scriptDirectory = Split-Path -Parent $PSCommandPath
        $candidates.Add((Join-Path $scriptDirectory 'PsExec64.exe'))
        $candidates.Add((Join-Path $scriptDirectory 'PsExec.exe'))
    }

    foreach ($commonPath in @(
        'C:\Sysinternals\PsExec64.exe',
        'C:\Sysinternals\PsExec.exe',
        'C:\Tools\Sysinternals\PsExec64.exe',
        'C:\Tools\Sysinternals\PsExec.exe'
    )) {
        $candidates.Add($commonPath)
    }

    foreach ($commandName in @('PsExec64.exe', 'PsExec.exe')) {
        try {
            $command = Get-Command $commandName -CommandType Application -ErrorAction Stop |
                Select-Object -First 1
            if ($null -ne $command) {
                $candidates.Add($command.Source)
            }
        }
        catch {
            # Non presente nel PATH.
        }
    }

    foreach ($candidate in $candidates) {
        if (
            -not [string]::IsNullOrWhiteSpace($candidate) -and
            (Test-Path -LiteralPath $candidate -PathType Leaf)
        ) {
            return [IO.Path]::GetFullPath($candidate)
        }
    }

    return $null
}

function Invoke-ProcessCaptured {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string]$Arguments,

        [Management.Automation.PSCredential]$Credential,

        [AllowEmptyString()]
        [string]$StandardInputText
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = $Arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.RedirectStandardInput = $PSBoundParameters.ContainsKey('StandardInputText')
    $startInfo.WorkingDirectory = Split-Path -Parent $FilePath

    if ($null -ne $Credential) {
        $credentialName = $Credential.UserName
        if ($credentialName -match '^([^\\]+)\\(.+)$') {
            $startInfo.Domain = $Matches[1]
            $startInfo.UserName = $Matches[2]
        }
        else {
            $startInfo.UserName = $credentialName
        }
        $startInfo.Password = $Credential.Password
        $startInfo.LoadUserProfile = $false
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo

    try {
        if (-not $process.Start()) {
            throw 'Impossibile avviare il processo.'
        }

        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if ($PSBoundParameters.ContainsKey('StandardInputText')) {
            $process.StandardInput.Write($StandardInputText)
            $process.StandardInput.Close()
        }
        $process.WaitForExit()

        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut   = $stdoutTask.Result
            StdErr   = $stderrTask.Result
        }
    }
    finally {
        $process.Dispose()
    }
}

function Invoke-PsExecScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,

        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock,

        [object[]]$ArgumentList = @()
    )

    $psExecPath = $txtPsExecPath.Text.Trim()
    if (
        [string]::IsNullOrWhiteSpace($psExecPath) -or
        -not (Test-Path -LiteralPath $psExecPath -PathType Leaf)
    ) {
        throw 'PsExec non trovato. Indicare il percorso di PsExec.exe o PsExec64.exe.'
    }

    $scriptBytes = [Text.Encoding]::UTF8.GetBytes($ScriptBlock.ToString())
    $scriptBase64 = [Convert]::ToBase64String($scriptBytes)
    $argumentJson = ConvertTo-Json -InputObject @($ArgumentList) -Compress -Depth 8
    $argumentBase64 = [Convert]::ToBase64String(
        [Text.Encoding]::UTF8.GetBytes($argumentJson)
    )

    $launcher = @"
`$ErrorActionPreference = 'Stop'
`$beginMarker = '__PROFILE_TOOL_JSON_BEGIN__'
`$endMarker = '__PROFILE_TOOL_JSON_END__'
try {
    `$scriptText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$scriptBase64'))
    `$argumentText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$argumentBase64'))
    `$parsedArguments = ConvertFrom-Json -InputObject `$argumentText
    [object[]]`$invokeArguments = @(`$parsedArguments)
    `$remoteBlock = [ScriptBlock]::Create(`$scriptText)
    `$data = & `$remoteBlock @invokeArguments
    `$envelope = [pscustomobject]@{ Ok = `$true; Error = `$null; Data = `$data }
}
catch {
    `$envelope = [pscustomobject]@{ Ok = `$false; Error = `$_.Exception.Message; Data = `$null }
}
Write-Output `$beginMarker
ConvertTo-Json -InputObject `$envelope -Compress -Depth 12
Write-Output `$endMarker
"@

    # Lo script completo non viene inserito nella riga di comando: potrebbe
    # superare il limite di CreateProcess. Viene scritto via ADMIN$ in un file
    # temporaneo con nome casuale, eseguito e poi rimosso.
    $stagingName = 'ProfileCleanupTool-{0}.ps1' -f [Guid]::NewGuid().ToString('N')
    $stagingUnc = '\\{0}\ADMIN$\Temp\{1}' -f $ComputerName, $stagingName
    $localPowerShell = Join-Path `
        $env:SystemRoot `
        'System32\WindowsPowerShell\v1.0\powershell.exe'

    $copyLauncher = @"
`$ErrorActionPreference = 'Stop'
`$content = [Console]::In.ReadToEnd()
`$encoding = New-Object Text.UTF8Encoding(`$true)
[IO.File]::WriteAllText('$stagingUnc', `$content, `$encoding)
"@
    $copyEncoded = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($copyLauncher)
    )
    $copyArguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand {0}' -f `
        $copyEncoded

    try {
        $copyResult = Invoke-ProcessCaptured `
            -FilePath $localPowerShell `
            -Arguments $copyArguments `
            -Credential $script:TargetCredential `
            -StandardInputText $launcher
    }
    catch {
        throw (
            'Impossibile copiare lo script temporaneo tramite ADMIN$. ' +
            'Dettaglio: ' + $_.Exception.Message
        )
    }

    if ($copyResult.ExitCode -ne 0) {
        $copyDetail = @(
            [string]$copyResult.StdErr,
            [string]$copyResult.StdOut
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

        throw (
            'Impossibile copiare lo script temporaneo tramite ADMIN$. ' +
            ($copyDetail -join [Environment]::NewLine)
        )
    }

    $remoteRunner = @"
`$remoteScript = Join-Path `$env:SystemRoot 'Temp\$stagingName'
& `$remoteScript
"@
    $runnerEncoded = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($remoteRunner)
    )
    $arguments = '\\{0} -accepteula -nobanner -n 12 -s powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand {1}' -f `
        $ComputerName,
        $runnerEncoded

    $processResult = $null
    try {
        try {
            $processResult = Invoke-ProcessCaptured `
                -FilePath $psExecPath `
                -Arguments $arguments `
                -Credential $script:TargetCredential
        }
        catch {
            if ($null -ne $script:TargetCredential) {
                throw (
                    'Impossibile avviare PsExec con le credenziali alternative. ' +
                    'Per non esporre la password nella riga di comando, PsExec viene eseguito ' +
                    'localmente con tale identita: usare preferibilmente un account DOMINIO\utente ' +
                    'autorizzato anche sul PC da cui si avvia lo strumento. Dettaglio: ' +
                    $_.Exception.Message
                )
            }
            throw
        }
    }
    finally {
        $cleanupLauncher = @"
`$ErrorActionPreference = 'SilentlyContinue'
[IO.File]::Delete('$stagingUnc')
"@
        $cleanupEncoded = [Convert]::ToBase64String(
            [Text.Encoding]::Unicode.GetBytes($cleanupLauncher)
        )
        $cleanupArguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand {0}' -f `
            $cleanupEncoded

        try {
            [void](Invoke-ProcessCaptured `
                -FilePath $localPowerShell `
                -Arguments $cleanupArguments `
                -Credential $script:TargetCredential)
        }
        catch {
            # Pulizia best effort del solo file temporaneo con nome casuale.
        }
    }

    $match = [regex]::Match(
        [string]$processResult.StdOut,
        '(?s)__PROFILE_TOOL_JSON_BEGIN__\s*(.*?)\s*__PROFILE_TOOL_JSON_END__'
    )

    if (-not $match.Success) {
        $detail = @(
            [string]$processResult.StdErr,
            [string]$processResult.StdOut
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

        if ($detail.Count -eq 0) {
            $detail = @("PsExec terminato con codice $($processResult.ExitCode).")
        }

        $message = $detail -join [Environment]::NewLine
        if ($message -match '(?i)\b1219\b|multiple connections|connessioni multiple') {
            $message += (
                [Environment]::NewLine +
                'Esiste probabilmente una sessione SMB verso il target con credenziali diverse. ' +
                'Chiuderla manualmente e riprovare; lo strumento non disconnette condivisioni esistenti.'
            )
        }

        throw $message
    }

    $envelope = ConvertFrom-Json -InputObject $match.Groups[1].Value
    if (-not [bool]$envelope.Ok) {
        throw [string]$envelope.Error
    }

    return $envelope.Data
}

function Disconnect-Target {
    if ($null -ne $script:PSSession) {
        try {
            Remove-PSSession -Session $script:PSSession -ErrorAction SilentlyContinue
        }
        catch {
            # Chiusura best effort.
        }
    }

    if ($null -ne $script:CimSession) {
        try {
            Remove-CimSession -CimSession $script:CimSession -ErrorAction SilentlyContinue
        }
        catch {
            # Chiusura best effort.
        }
    }

    $script:PSSession = $null
    $script:CimSession = $null
    $script:ConnectionMode = $null
}

function New-TargetPSSession {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )

    $sessionOption = New-PSSessionOption `
        -OpenTimeout 8000 `
        -OperationTimeout 60000 `
        -IdleTimeout 180000

    $parameters = @{
        ComputerName  = $ComputerName
        SessionOption = $sessionOption
        ErrorAction   = 'Stop'
    }

    if ($null -ne $script:TargetCredential) {
        $parameters.Credential = $script:TargetCredential
    }

    return New-PSSession @parameters
}

function New-TargetCimSession {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )

    $sessionOption = New-CimSessionOption -Protocol Dcom
    $parameters = @{
        ComputerName       = $ComputerName
        SessionOption      = $sessionOption
        OperationTimeoutSec = 20
        ErrorAction        = 'Stop'
    }

    if ($null -ne $script:TargetCredential) {
        $parameters.Credential = $script:TargetCredential
    }

    return New-CimSession @parameters
}

function Get-DcomRegistryDword {
    param(
        [Parameter(Mandatory = $true)]
        [Microsoft.Management.Infrastructure.CimSession]$Session,

        [Parameter(Mandatory = $true)]
        [string]$SubKey,

        [Parameter(Mandatory = $true)]
        [string]$ValueName
    )

    try {
        $result = Invoke-CimMethod `
            -CimSession $Session `
            -Namespace 'root\default' `
            -ClassName StdRegProv `
            -MethodName GetDWORDValue `
            -Arguments @{
                hDefKey     = [uint32]2147483650
                sSubKeyName = $SubKey
                sValueName  = $ValueName
            } `
            -ErrorAction Stop

        if ([uint32]$result.ReturnValue -eq 0) {
            return $result.uValue
        }
    }
    catch {
        # Valore non disponibile.
    }

    return $null
}

function Get-DcomRegistryExpandedString {
    param(
        [Parameter(Mandatory = $true)]
        [Microsoft.Management.Infrastructure.CimSession]$Session,

        [Parameter(Mandatory = $true)]
        [string]$SubKey,

        [Parameter(Mandatory = $true)]
        [string]$ValueName
    )

    foreach ($methodName in @('GetExpandedStringValue', 'GetStringValue')) {
        try {
            $result = Invoke-CimMethod `
                -CimSession $Session `
                -Namespace 'root\default' `
                -ClassName StdRegProv `
                -MethodName $methodName `
                -Arguments @{
                    hDefKey     = [uint32]2147483650
                    sSubKeyName = $SubKey
                    sValueName  = $ValueName
                } `
                -ErrorAction Stop

            if ([uint32]$result.ReturnValue -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$result.sValue)) {
                return [string]$result.sValue
            }
        }
        catch {
            # Prova il metodo successivo.
        }
    }

    return $null
}

function Resolve-DcomSidName {
    param(
        [Parameter(Mandatory = $true)]
        [Microsoft.Management.Infrastructure.CimSession]$Session,

        [Parameter(Mandatory = $true)]
        [string]$Sid,

        [Parameter(Mandatory = $true)]
        [string]$FallbackPath
    )

    try {
        $sidData = Get-CimInstance `
            -CimSession $Session `
            -ClassName Win32_SID `
            -Filter ("SID='{0}'" -f $Sid) `
            -ErrorAction Stop |
            Select-Object -First 1

        if ($null -ne $sidData -and -not [string]::IsNullOrWhiteSpace([string]$sidData.AccountName)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$sidData.ReferencedDomainName)) {
                return '{0}\{1}' -f $sidData.ReferencedDomainName, $sidData.AccountName
            }
            return [string]$sidData.AccountName
        }
    }
    catch {
        # Si usa il nome cartella.
    }

    return Split-Path -Path $FallbackPath -Leaf
}

function Get-InventoryViaDcom {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )

    $script:CimSession = New-TargetCimSession -ComputerName $ComputerName

    $profilesRoot = Get-DcomRegistryExpandedString `
        -Session $script:CimSession `
        -SubKey $script:ProfileListSubKey `
        -ValueName 'ProfilesDirectory'

    $operatingSystem = Get-CimInstance `
        -CimSession $script:CimSession `
        -ClassName Win32_OperatingSystem `
        -ErrorAction Stop

    $systemDrive = [string](Get-ObjectPropertyValue $operatingSystem 'SystemDrive')
    if ([string]::IsNullOrWhiteSpace($systemDrive)) {
        $systemDrive = [IO.Path]::GetPathRoot(
            [string]$operatingSystem.WindowsDirectory
        ).TrimEnd('\')
    }

    if ([string]::IsNullOrWhiteSpace($profilesRoot)) {
        $profilesRoot = Join-Path $systemDrive 'Users'
    }
    else {
        $profilesRoot = [regex]::Replace(
            $profilesRoot,
            '%SystemDrive%',
            $systemDrive,
            [Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
        $profilesRoot = [regex]::Replace(
            $profilesRoot,
            '%SystemRoot%',
            [string]$operatingSystem.WindowsDirectory,
            [Text.RegularExpressions.RegexOptions]::IgnoreCase
        )
    }

    $profilesRoot = [IO.Path]::GetFullPath($profilesRoot).TrimEnd('\')

    $localAdminSid = $null
    try {
        $localAdmin = Get-CimInstance `
            -CimSession $script:CimSession `
            -ClassName Win32_UserAccount `
            -Filter 'LocalAccount=True' `
            -ErrorAction Stop |
            Where-Object { $_.SID -match '-500$' } |
            Select-Object -First 1
        if ($null -ne $localAdmin) {
            $localAdminSid = [string]$localAdmin.SID
        }
    }
    catch {
        $localAdminSid = $null
    }

    $profiles = @(
        Get-CimInstance `
            -CimSession $script:CimSession `
            -ClassName Win32_UserProfile `
            -ErrorAction Stop |
            Where-Object {
                -not [bool]$_.Special -and
                -not [string]::IsNullOrWhiteSpace([string]$_.SID) -and
                -not [string]::IsNullOrWhiteSpace([string]$_.LocalPath)
            }
    )

    $rows = [Collections.Generic.List[object]]::new()

    foreach ($profile in $profiles) {
        $sid = [string]$profile.SID
        $subKey = '{0}\{1}' -f $script:ProfileListSubKey, $sid
        $loadLow = Get-DcomRegistryDword $script:CimSession $subKey 'LocalProfileLoadTimeLow'
        $loadHigh = Get-DcomRegistryDword $script:CimSession $subKey 'LocalProfileLoadTimeHigh'
        $unloadLow = Get-DcomRegistryDword $script:CimSession $subKey 'LocalProfileUnLoadTimeLow'
        $unloadHigh = Get-DcomRegistryDword $script:CimSession $subKey 'LocalProfileUnLoadTimeHigh'
        $loadTime = Convert-FileTimePartsToInt64 $loadLow $loadHigh
        $unloadTime = Convert-FileTimePartsToInt64 $unloadLow $unloadHigh

        if ($unloadTime -gt 0 -and ($loadTime -le 0 -or $unloadTime -ge $loadTime)) {
            $lastUseFileTime = $unloadTime
            $source = 'Servizio profili: ultimo scaricamento'
        }
        elseif ($loadTime -gt 0) {
            $lastUseFileTime = $loadTime
            $source = 'Servizio profili: ultimo caricamento'
        }
        else {
            $lastUseFileTime = Convert-AnyDateToFileTimeUtc $profile.LastUseTime
            $source = if ($lastUseFileTime -gt 0) {
                'Win32_UserProfile.LastUseTime'
            }
            else {
                'Data non disponibile'
            }
        }

        $rows.Add([pscustomobject]@{
            Account         = Resolve-DcomSidName $script:CimSession $sid ([string]$profile.LocalPath)
            SID             = $sid
            ProfilePath     = [string]$profile.LocalPath
            LastUseFileTime = [int64]$lastUseFileTime
            LastUseSource   = $source
            Loaded          = [bool]$profile.Loaded
            RefCount        = if ($null -eq $profile.refCount) { 0 } else { [int]$profile.refCount }
            Special         = [bool]$profile.Special
            Status          = if ($null -eq $profile.Status) { 0 } else { [int]$profile.Status }
        })
    }

    return [pscustomobject]@{
        ComputerName  = $ComputerName
        ProfilesRoot  = $profilesRoot
        LocalAdminSid = $localAdminSid
        Profiles      = $rows.ToArray()
    }
}

function Get-InventoryViaWinRM {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )

    $script:PSSession = New-TargetPSSession -ComputerName $ComputerName
    return Invoke-Command `
        -Session $script:PSSession `
        -ScriptBlock $script:RemoteInventoryScript `
        -ErrorAction Stop
}

function Get-InventoryViaPsExec {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )

    return Invoke-PsExecScript `
        -ComputerName $ComputerName `
        -ScriptBlock $script:RemoteInventoryScript
}

function Get-InventoryLocal {
    return & $script:RemoteInventoryScript
}

function Test-InventoryEnvelope {
    param(
        [Parameter(Mandatory = $true)]
        $Inventory
    )

    if (
        [string]::IsNullOrWhiteSpace([string]$Inventory.ComputerName) -or
        [string]::IsNullOrWhiteSpace([string]$Inventory.ProfilesRoot) -or
        $null -eq $Inventory.Profiles
    ) {
        throw 'Il computer ha restituito un inventario incompleto.'
    }
}

function Connect-AndGetInventory {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ComputerName
    )

    Disconnect-Target
    $requestedMode = Get-ComboContent $cmbConnectionMethod
    $methods = [Collections.Generic.List[string]]::new()

    if ($requestedMode -eq 'Automatico') {
        if (Test-IsLocalTarget $ComputerName) {
            $methods.Add('Locale')
        }
        else {
            $methods.Add('WinRM')
            if (
                -not [string]::IsNullOrWhiteSpace($txtPsExecPath.Text) -and
                (Test-Path -LiteralPath $txtPsExecPath.Text -PathType Leaf)
            ) {
                $methods.Add('PsExec')
            }
            $methods.Add('DCOM')
        }
    }
    else {
        $methods.Add($requestedMode)
    }

    $errors = [Collections.Generic.List[string]]::new()

    foreach ($method in $methods) {
        try {
            Disconnect-Target

            switch ($method) {
                'Locale' {
                    $inventory = Get-InventoryLocal
                }
                'WinRM' {
                    $inventory = Get-InventoryViaWinRM -ComputerName $ComputerName
                }
                'PsExec' {
                    $inventory = Get-InventoryViaPsExec -ComputerName $ComputerName
                }
                'DCOM' {
                    $inventory = Get-InventoryViaDcom -ComputerName $ComputerName
                }
                default {
                    throw "Metodo non riconosciuto: $method"
                }
            }

            $inventoryObjects = @($inventory)
            if ($inventoryObjects.Count -ne 1) {
                throw (
                    (
                        'Il computer ha restituito {0} oggetti invece di un singolo inventario. ' +
                        'Lettura annullata per evitare di usare dati ambigui.'
                    ) -f $inventoryObjects.Count
                )
            }
            $inventory = $inventoryObjects[0]

            Test-InventoryEnvelope -Inventory $inventory
            $script:ConnectionMode = $method
            return $inventory
        }
        catch {
            $errors.Add(('{0}: {1}' -f $method, $_.Exception.Message))
            Disconnect-Target
        }
    }

    throw (
        "Nessun metodo di connessione ha funzionato su $ComputerName.`r`n`r`n" +
        ($errors -join "`r`n`r`n")
    )
}

function Convert-SidToLdapBinaryFilter {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Sid
    )

    $sidObject = [Security.Principal.SecurityIdentifier]::new($Sid)
    $bytes = New-Object byte[] $sidObject.BinaryLength
    $sidObject.GetBinaryForm($bytes, 0)
    return (($bytes | ForEach-Object { '\{0:X2}' -f $_ }) -join '')
}

function Convert-AdsLargeIntegerToInt64 {
    param($Value)

    if ($null -eq $Value) {
        return [int64]0
    }

    try {
        if ($Value -is [int64] -or $Value -is [int32] -or $Value -is [uint32]) {
            return [Convert]::ToInt64($Value)
        }

        [int64]$highPart = $Value.HighPart
        [uint64]$lowPart = Convert-ToUInt32Bits $Value.LowPart
        return [int64](($highPart * [int64]4294967296) + [int64]$lowPart)
    }
    catch {
        return [int64]0
    }
}

function Convert-AccountExpires {
    param($Value)

    $fileTime = Convert-AdsLargeIntegerToInt64 $Value
    if ($fileTime -le 0 -or $fileTime -eq [int64]::MaxValue) {
        return $null
    }

    try {
        return [DateTime]::FromFileTimeUtc($fileTime).ToLocalTime()
    }
    catch {
        return $null
    }
}

function Get-SearchResultProperty {
    param(
        [Parameter(Mandatory = $true)]
        $SearchResult,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    $values = $SearchResult.Properties[$Name]
    if ($null -ne $values -and $values.Count -gt 0) {
        return $values[0]
    }

    return $null
}

function Get-AdUserDataBySid {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]]$Sids
    )

    $resultMap = @{}
    $rootDse = $null
    $searchRoot = $null

    try {
        # SOLA LETTURA AD: solo DirectorySearcher/SearchResult.
        $rootDse = [DirectoryServices.DirectoryEntry]::new('LDAP://RootDSE')
        $namingContext = [string]$rootDse.Properties['defaultNamingContext'][0]
        if ([string]::IsNullOrWhiteSpace($namingContext)) {
            throw 'Naming context Active Directory non disponibile.'
        }

        $searchRoot = [DirectoryServices.DirectoryEntry]::new("LDAP://$namingContext")
        $uniqueSids = @($Sids | Where-Object { $_ } | Sort-Object -Unique)

        for ($offset = 0; $offset -lt $uniqueSids.Count; $offset += 40) {
            $lastIndex = [Math]::Min($offset + 39, $uniqueSids.Count - 1)
            $chunk = @($uniqueSids[$offset..$lastIndex])
            $sidFilters = [Collections.Generic.List[string]]::new()

            foreach ($sid in $chunk) {
                try {
                    $sidFilters.Add(
                        '(objectSid={0})' -f (Convert-SidToLdapBinaryFilter $sid)
                    )
                }
                catch {
                    # SID non ricercabile in AD.
                }
            }

            if ($sidFilters.Count -eq 0) {
                continue
            }

            $searcher = [DirectoryServices.DirectorySearcher]::new($searchRoot)
            $results = $null

            try {
                $searcher.Filter = '(&(objectCategory=person)(objectClass=user)(|{0}))' -f ($sidFilters -join '')
                $searcher.SearchScope = [DirectoryServices.SearchScope]::Subtree
                $searcher.PageSize = 1000
                $searcher.CacheResults = $false
                $searcher.ReferralChasing = [DirectoryServices.ReferralChasingOption]::None
                $searcher.ServerTimeLimit = [TimeSpan]::FromSeconds(10)
                $searcher.ClientTimeout = [TimeSpan]::FromSeconds(12)

                foreach ($propertyName in @(
                    'objectSid',
                    'sAMAccountName',
                    'userAccountControl',
                    'accountExpires',
                    'whenChanged'
                )) {
                    [void]$searcher.PropertiesToLoad.Add($propertyName)
                }

                $results = $searcher.FindAll()

                foreach ($result in $results) {
                    $sidBytes = Get-SearchResultProperty $result 'objectsid'
                    if ($null -eq $sidBytes) {
                        continue
                    }

                    $sidValue = [Security.Principal.SecurityIdentifier]::new(
                        [byte[]]$sidBytes,
                        0
                    ).Value

                    $uacRaw = Get-SearchResultProperty $result 'useraccountcontrol'
                    $uac = if ($null -eq $uacRaw) { 0 } else { [int]$uacRaw }
                    $disabled = (($uac -band 2) -ne 0)
                    $expires = Convert-AccountExpires (
                        Get-SearchResultProperty $result 'accountexpires'
                    )
                    $expired = ($null -ne $expires -and $expires -le (Get-Date))

                    if ($disabled -and $expired) {
                        $status = 'Disabilitato e scaduto'
                    }
                    elseif ($disabled) {
                        $status = 'Disabilitato'
                    }
                    elseif ($expired) {
                        $status = 'Scaduto'
                    }
                    else {
                        $status = 'Abilitato'
                    }

                    $whenChanged = $null
                    $whenChangedRaw = Get-SearchResultProperty $result 'whenchanged'
                    if ($null -ne $whenChangedRaw) {
                        try {
                            $whenChanged = [DateTime]$whenChangedRaw
                        }
                        catch {
                            $whenChanged = $null
                        }
                    }

                    $resultMap[$sidValue] = [pscustomobject]@{
                        Status         = $status
                        SamAccountName = [string](Get-SearchResultProperty $result 'samaccountname')
                        Expires        = $expires
                        WhenChanged    = $whenChanged
                    }
                }
            }
            finally {
                if ($null -ne $results) {
                    $results.Dispose()
                }
                $searcher.Dispose()
            }
        }

        return [pscustomobject]@{
            Reachable     = $true
            NamingContext = $namingContext
            Message       = 'Consultazione AD completata in sola lettura.'
            Items         = $resultMap
        }
    }
    catch {
        return [pscustomobject]@{
            Reachable     = $false
            NamingContext = $null
            Message       = $_.Exception.Message
            Items         = @{}
        }
    }
    finally {
        if ($null -ne $searchRoot) {
            $searchRoot.Dispose()
        }
        if ($null -ne $rootDse) {
            $rootDse.Dispose()
        }
    }
}

function Get-LocalStatusText {
    param(
        [int]$Status,
        [bool]$Loaded
    )

    $parts = [Collections.Generic.List[string]]::new()

    if (($Status -band 1) -ne 0) {
        $parts.Add('Temporaneo')
    }
    if (($Status -band 2) -ne 0) {
        $parts.Add('Roaming')
    }
    if (($Status -band 4) -ne 0) {
        $parts.Add('Obbligatorio')
    }
    if (($Status -band 8) -ne 0) {
        $parts.Add('Corrotto')
    }
    if ($parts.Count -eq 0) {
        $parts.Add('Locale')
    }
    if ($Loaded) {
        $parts.Add('Caricato')
    }

    return $parts -join ', '
}

function Get-ProfileSafety {
    param(
        [Parameter(Mandatory = $true)]
        $Profile,

        [Parameter(Mandatory = $true)]
        [string]$ProfilesRoot,

        [string]$LocalAdminSid
    )

    $reasons = [Collections.Generic.List[string]]::new()
    $sid = [string]$Profile.SID
    $path = [string]$Profile.ProfilePath

    if ([bool]$Profile.Special) {
        $reasons.Add('profilo speciale')
    }
    if ([bool]$Profile.Loaded) {
        $reasons.Add('profilo attualmente caricato')
    }
    if ([int]$Profile.RefCount -gt 0) {
        $reasons.Add('profilo in uso')
    }
    if (-not (Test-PathInsideRoot $path $ProfilesRoot)) {
        $reasons.Add('percorso esterno alla radice profili')
    }

    if (
        (-not [string]::IsNullOrWhiteSpace($LocalAdminSid) -and $sid -eq $LocalAdminSid) -or
        ([string]::IsNullOrWhiteSpace($LocalAdminSid) -and $sid -match '-500$')
    ) {
        $reasons.Add('amministratore locale incorporato')
    }

    $leafName = (Split-Path -Path $path -Leaf).ToLowerInvariant()
    if ($leafName -in @('default', 'default user', 'public', 'all users')) {
        $reasons.Add('cartella di sistema protetta')
    }

    return [pscustomobject]@{
        CanDelete = ($reasons.Count -eq 0)
        Reason    = if ($reasons.Count -eq 0) {
            'Eliminabile dopo conferma'
        }
        else {
            'Protetto: ' + ($reasons -join '; ')
        }
    }
}

function Convert-InventoryToRows {
    param(
        [Parameter(Mandatory = $true)]
        $Inventory
    )

    $profiles = @($Inventory.Profiles)
    $adState = Get-AdUserDataBySid -Sids @($profiles | ForEach-Object { [string]$_.SID })
    $script:LastAdState = $adState
    $now = Get-Date
    $rows = [Collections.Generic.List[object]]::new()

    foreach ($profile in $profiles) {
        $lastUseFileTime = [int64]$profile.LastUseFileTime
        $lastUseDate = Convert-FileTimeToLocalDate $lastUseFileTime
        $days = if ($null -eq $lastUseDate) {
            -1
        }
        else {
            [int][Math]::Max(0, [Math]::Floor(($now - $lastUseDate).TotalDays))
        }

        $sid = [string]$profile.SID
        $account = [string]$profile.Account

        if ($adState.Reachable -and $adState.Items.ContainsKey($sid)) {
            $adData = $adState.Items[$sid]
            $adStatus = [string]$adData.Status
            $adChanged = $adData.WhenChanged
            $adExpires = $adData.Expires

            if (
                $account -eq (Split-Path -Path ([string]$profile.ProfilePath) -Leaf) -and
                -not [string]::IsNullOrWhiteSpace([string]$adData.SamAccountName)
            ) {
                $account = [string]$adData.SamAccountName
            }
        }
        elseif ($adState.Reachable) {
            $adStatus = 'Non esistente'
            $adChanged = $null
            $adExpires = $null
        }
        else {
            $adStatus = 'Non verificabile'
            $adChanged = $null
            $adExpires = $null
        }

        $safety = Get-ProfileSafety `
            -Profile $profile `
            -ProfilesRoot ([string]$Inventory.ProfilesRoot) `
            -LocalAdminSid ([string]$Inventory.LocalAdminSid)

        $outsideRoot = -not (Test-PathInsideRoot `
            -Path ([string]$profile.ProfilePath) `
            -Root ([string]$Inventory.ProfilesRoot)
        )

        $serviceProfile = (
            $outsideRoot -or
            $account.StartsWith('NT SERVICE\', [StringComparison]::OrdinalIgnoreCase)
        )

        $adChangedKey = if ($null -eq $adChanged) {
            [int64]::MaxValue
        }
        else {
            [int64]([DateTime]$adChanged).ToUniversalTime().Ticks
        }

        $adExpiresKey = if ($null -eq $adExpires) {
            [int64]::MaxValue
        }
        else {
            [int64]([DateTime]$adExpires).ToUniversalTime().Ticks
        }

        $rows.Add([pscustomobject][ordered]@{
            Selected        = $false
            CanDelete       = [bool]$safety.CanDelete
            Account         = $account
            SID             = $sid
            ProfilePath     = [string]$profile.ProfilePath
            LastUseDate     = $lastUseDate
            LastUseDisplay  = if ($null -eq $lastUseDate) { '' } else { $lastUseDate.ToString('dd/MM/yyyy HH:mm') }
            LastUseKey      = if ($lastUseFileTime -le 0) { [int64]::MaxValue } else { $lastUseFileTime }
            DaysValue       = [int]$days
            DaysDisplay     = if ($days -lt 0) { '' } else { [string]$days }
            LastUseSource   = [string]$profile.LastUseSource
            ADStatus        = $adStatus
            ADChanged       = $adChanged
            ADChangedDisplay = if ($null -eq $adChanged) { '' } else { ([DateTime]$adChanged).ToString('dd/MM/yyyy HH:mm') }
            ADChangedKey    = $adChangedKey
            ADExpires       = $adExpires
            ADExpiresDisplay = if ($null -eq $adExpires) { '' } else { ([DateTime]$adExpires).ToString('dd/MM/yyyy HH:mm') }
            ADExpiresKey    = $adExpiresKey
            LocalStatus     = Get-LocalStatusText ([int]$profile.Status) ([bool]$profile.Loaded)
            Protection      = [string]$safety.Reason
            ServiceProfile  = [bool]$serviceProfile
        })
    }

    return $rows.ToArray()
}

function Get-SelectedRows {
    return @($script:ProfileItems | Where-Object { $_.Selected -and $_.CanDelete })
}

function Update-StatusBar {
    $selectedCount = @(Get-SelectedRows).Count
    $txtStatusBar.Text = '{0} visibili su {1} - {2} selezionati - Target: {3} - Metodo: {4}' -f `
        @($script:VisibleItems).Count,
        @($script:ProfileItems).Count,
        $selectedCount,
        $(if ($script:TargetComputer) { $script:TargetComputer } else { '-' }),
        $(if ($script:ConnectionMode) { $script:ConnectionMode } else { '-' })
}

function Refresh-Grid {
    if (-not $script:InventoryLoaded) {
        $script:VisibleItems = @()
        $gridProfiles.ItemsSource = $null
        Update-StatusBar
        return
    }

    $search = $txtSearch.Text.Trim()
    $adFilter = Get-ComboContent $cmbAdStatus
    $minimumDays = 0
    if (-not [int]::TryParse($txtMinimumDays.Text.Trim(), [ref]$minimumDays) -or $minimumDays -lt 0) {
        $minimumDays = 0
    }

    $includeUnknown = [bool]$chkIncludeUnknown.IsChecked
    $showService = [bool]$chkShowService.IsChecked
    $visible = [Collections.Generic.List[object]]::new()

    foreach ($row in $script:ProfileItems) {
        $show = $true

        if (-not $showService -and $row.ServiceProfile) {
            $show = $false
        }

        if ($show -and -not [string]::IsNullOrWhiteSpace($search)) {
            $haystack = '{0} {1} {2}' -f $row.Account, $row.ProfilePath, $row.SID
            if ($haystack.IndexOf($search, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
                $show = $false
            }
        }

        if ($show -and $adFilter -ne 'Tutti' -and $row.ADStatus -ne $adFilter) {
            $show = $false
        }

        if ($show -and $minimumDays -gt 0) {
            if ($row.DaysValue -lt 0) {
                if (-not $includeUnknown) {
                    $show = $false
                }
            }
            elseif ($row.DaysValue -lt $minimumDays) {
                $show = $false
            }
        }

        if ($show) {
            $visible.Add($row)
        }
        elseif ($row.Selected) {
            # Nessun elemento nascosto puo restare selezionato.
            $row.Selected = $false
        }
    }

    $script:VisibleItems = @(
        $visible.ToArray() |
            Sort-Object `
                @{ Expression = { [int64]$_.LastUseKey }; Ascending = $true },
                @{ Expression = { [string]$_.Account }; Ascending = $true }
    )

    # Il riassegnamento evita Predicate/SortDescriptions di WPF che, in
    # Windows PowerShell 5.1, causavano gli errori mostrati nella prima versione.
    $gridProfiles.ItemsSource = $null
    $gridProfiles.ItemsSource = [object[]]$script:VisibleItems
    Update-StatusBar
}

function Set-InterfaceBusy {
    param(
        [Parameter(Mandatory = $true)]
        [bool]$Busy
    )

    $script:IsBusy = $Busy
    $mainWindow.Cursor = if ($Busy) {
        [Windows.Input.Cursors]::Wait
    }
    else {
        [Windows.Input.Cursors]::Arrow
    }

    foreach ($control in @(
        $btnLoad,
        $btnRefresh,
        $btnCredential,
        $btnCurrentCredential,
        $btnBrowsePsExec,
        $btnExport,
        $btnSelectVisible,
        $btnClearSelection,
        $btnDelete,
        $btnOpenAudit
    )) {
        $control.IsEnabled = -not $Busy
    }

    $txtComputer.IsEnabled = -not $Busy
    $cmbConnectionMethod.IsEnabled = -not $Busy
    $txtPsExecPath.IsEnabled = -not $Busy
    $txtSearch.IsEnabled = -not $Busy
    $cmbAdStatus.IsEnabled = -not $Busy
    $txtMinimumDays.IsEnabled = -not $Busy
    $chkIncludeUnknown.IsEnabled = -not $Busy
    $chkShowService.IsEnabled = -not $Busy
    $gridProfiles.IsEnabled = -not $Busy

    if (-not $script:InventoryLoaded) {
        $btnRefresh.IsEnabled = $false
        $btnExport.IsEnabled = $false
        $btnSelectVisible.IsEnabled = $false
        $btnClearSelection.IsEnabled = $false
        $btnDelete.IsEnabled = $false
    }

    $btnOpenAudit.IsEnabled = (
        -not $Busy -and
        -not [string]::IsNullOrWhiteSpace($script:AuditLogPath) -and
        (Test-Path -LiteralPath $script:AuditLogPath -PathType Leaf)
    )
}

function Clear-LoadedInventory {
    Disconnect-Target
    $script:TargetComputer = $null
    $script:TargetProfilesRoot = $null
    $script:TargetLocalAdminSid = $null
    $script:LastAdState = $null
    $script:InventoryLoaded = $false
    $script:ProfileItems = @()
    $script:VisibleItems = @()
    $gridProfiles.ItemsSource = $null
    $txtAdState.Text = 'AD: in attesa'
    $txtAdState.Foreground = [Windows.Media.Brushes]::Black
    $txtAdDetail.Text = ''
    Set-InterfaceBusy $false
    Update-StatusBar
}

function Load-TargetInventory {
    if ($script:IsBusy) {
        return
    }

    try {
        $computer = Normalize-ComputerName $txtComputer.Text
    }
    catch {
        [Windows.MessageBox]::Show(
            $mainWindow,
            $_.Exception.Message,
            'Target non valido',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Warning
        ) | Out-Null
        return
    }

    Set-InterfaceBusy $true
    $txtConnectionState.Text = "Connessione a $computer..."
    $txtConnectionState.Foreground = [Windows.Media.Brushes]::DarkOrange
    $txtStatusBar.Text = 'Lettura profili remoti in corso...'

    try {
        $inventory = Connect-AndGetInventory -ComputerName $computer
        $script:TargetComputer = $computer
        $script:TargetProfilesRoot = [string]$inventory.ProfilesRoot
        $script:TargetLocalAdminSid = [string]$inventory.LocalAdminSid
        $script:ProfileItems = @(Convert-InventoryToRows -Inventory $inventory)
        $script:InventoryLoaded = $true

        $txtConnectionState.Text = '{0} - {1} - {2} profili' -f `
            $computer,
            $script:ConnectionMode,
            $script:ProfileItems.Count
        $txtConnectionState.Foreground = [Windows.Media.Brushes]::DarkGreen

        if ($script:LastAdState.Reachable) {
            $txtAdState.Text = 'AD: sola lettura - {0}' -f $script:LastAdState.NamingContext
            $txtAdState.Foreground = [Windows.Media.Brushes]::DarkGreen
            $txtAdDetail.Text = '"Modifica AD" usa whenChanged sul DC consultato; non e la data specifica di disabilitazione.'
        }
        else {
            $txtAdState.Text = 'AD: non verificabile'
            $txtAdState.Foreground = [Windows.Media.Brushes]::DarkOrange
            $txtAdDetail.Text = 'Nessun account e marcato inesistente quando AD non risponde: {0}' -f $script:LastAdState.Message
        }

        Refresh-Grid
    }
    catch {
        Disconnect-Target
        $script:TargetComputer = $null
        $script:TargetProfilesRoot = $null
        $script:TargetLocalAdminSid = $null
        $script:LastAdState = $null
        $script:InventoryLoaded = $false
        $script:ProfileItems = @()
        $script:VisibleItems = @()
        $gridProfiles.ItemsSource = $null
        $txtConnectionState.Text = 'Connessione non riuscita'
        $txtConnectionState.Foreground = [Windows.Media.Brushes]::DarkRed
        $txtAdState.Text = 'AD: in attesa'
        $txtAdState.Foreground = [Windows.Media.Brushes]::Black
        $txtAdDetail.Text = ''

        [Windows.MessageBox]::Show(
            $mainWindow,
            $_.Exception.Message,
            'Errore connessione/inventario',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Error
        ) | Out-Null
    }
    finally {
        Set-InterfaceBusy $false
        Update-StatusBar
    }
}

function Initialize-AuditLog {
    $directories = @(
        (Join-Path $env:ProgramData 'ProfileCleanupTool\Logs'),
        (Join-Path $env:TEMP 'ProfileCleanupTool\Logs')
    )

    foreach ($directory in $directories) {
        try {
            if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
                [void](New-Item -Path $directory -ItemType Directory -Force)
            }

            $probe = Join-Path $directory ('probe-{0}.tmp' -f [Guid]::NewGuid().ToString('N'))
            [IO.File]::WriteAllText($probe, 'test')
            [IO.File]::Delete($probe)

            $safeTarget = if ([string]::IsNullOrWhiteSpace($script:TargetComputer)) {
                'target'
            }
            else {
                $script:TargetComputer -replace '[^A-Za-z0-9._-]', '_'
            }

            $script:AuditLogPath = Join-Path $directory (
                'ProfileCleanup-{0}-{1}.csv' -f `
                    $safeTarget,
                    (Get-Date -Format 'yyyyMMdd-HHmmss')
            )
            return $script:AuditLogPath
        }
        catch {
            # Prova il percorso successivo.
        }
    }

    throw 'Impossibile creare il registro di audit. Operazione annullata.'
}

function Write-AuditRecord {
    param(
        [Parameter(Mandatory = $true)]
        $Row,

        [Parameter(Mandatory = $true)]
        [string]$Result,

        [string]$Detail
    )

    if ([string]::IsNullOrWhiteSpace($script:AuditLogPath)) {
        [void](Initialize-AuditLog)
    }

    [pscustomobject][ordered]@{
        DataOra          = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        ComputerTarget   = $script:TargetComputer
        Metodo           = $script:ConnectionMode
        OperatoreLocale  = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        CredenzialeRemota = if ($null -eq $script:TargetCredential) {
            'Credenziali correnti'
        }
        else {
            $script:TargetCredential.UserName
        }
        SID              = $Row.SID
        Account          = $Row.Account
        Percorso         = $Row.ProfilePath
        UltimoUtilizzo   = $Row.LastUseDisplay
        FonteUltimoUso   = $Row.LastUseSource
        StatoAD          = $Row.ADStatus
        ModificaAD       = $Row.ADChangedDisplay
        Esito            = $Result
        Dettaglio        = $Detail
    } | Export-Csv `
        -LiteralPath $script:AuditLogPath `
        -NoTypeInformation `
        -Append `
        -Encoding UTF8 `
        -Delimiter ';'
}

function Update-WpfDisplay {
    try {
        [void]$mainWindow.Dispatcher.Invoke(
            [Action]{},
            [Windows.Threading.DispatcherPriority]::Background
        )
    }
    catch {
        try {
            $mainWindow.UpdateLayout()
        }
        catch {
            # Aggiornamento grafico best effort.
        }
    }
}

function Start-OperationProgress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [int]$Total,

        [bool]$ClearLog = $true
    )

    $pnlOperationProgress.Visibility = [Windows.Visibility]::Visible
    $txtOperationTitle.Text = $Title
    $progressOperation.Minimum = 0
    $progressOperation.Maximum = 100
    $progressOperation.Value = 0
    $txtOperationPercent.Text = '0/{0} - 0%' -f $Total
    $txtOperationCurrent.Text = 'Preparazione operazione...'

    if ($ClearLog) {
        $txtOperationLog.Clear()
    }

    if ($ClearLog) {
        $txtAuditPath.Text = 'Audit CSV: verra creato prima della cancellazione'
    }
    elseif ([string]::IsNullOrWhiteSpace($script:AuditLogPath)) {
        $txtAuditPath.Text = 'Audit CSV: non disponibile'
    }
    else {
        $txtAuditPath.Text = 'Audit CSV: {0}' -f $script:AuditLogPath
    }

    Update-WpfDisplay
}

function Set-OperationProgress {
    param(
        [Parameter(Mandatory = $true)]
        [int]$Completed,

        [Parameter(Mandatory = $true)]
        [int]$Total,

        [Parameter(Mandatory = $true)]
        [string]$Current
    )

    $safeTotal = [Math]::Max(0, $Total)
    $safeCompleted = [Math]::Max(0, [Math]::Min($Completed, $safeTotal))
    $percentage = if ($safeTotal -le 0) {
        0
    }
    else {
        [int][Math]::Round(($safeCompleted * 100.0) / $safeTotal, 0)
    }

    $progressOperation.Value = $percentage
    $txtOperationPercent.Text = '{0}/{1} - {2}%' -f `
        $safeCompleted,
        $safeTotal,
        $percentage
    $txtOperationCurrent.Text = $Current
    Update-WpfDisplay
}

function Add-OperationLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Level,

        $Row,

        [Parameter(Mandatory = $true)]
        [string]$Detail
    )

    $account = if ($null -eq $Row) {
        '-'
    }
    else {
        [string]$Row.Account
    }

    $line = '[{0}] [{1}] {2} - {3}' -f `
        (Get-Date -Format 'HH:mm:ss'),
        $Level.ToUpperInvariant(),
        $account,
        $Detail

    $txtOperationLog.AppendText($line + [Environment]::NewLine)
    $txtOperationLog.ScrollToEnd()
    Update-WpfDisplay
}

function Complete-OperationProgress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [string]$Detail
    )

    $txtOperationTitle.Text = $Title
    $txtOperationCurrent.Text = $Detail
    Update-WpfDisplay
}

function Open-AuditLog {
    if (
        [string]::IsNullOrWhiteSpace($script:AuditLogPath) -or
        -not (Test-Path -LiteralPath $script:AuditLogPath -PathType Leaf)
    ) {
        [Windows.MessageBox]::Show(
            $mainWindow,
            'Nessun registro di audit disponibile.',
            'Audit non disponibile',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Information
        ) | Out-Null
        return
    }

    try {
        $startInfo = [Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = $script:AuditLogPath
        $startInfo.UseShellExecute = $true
        [void][Diagnostics.Process]::Start($startInfo)
    }
    catch {
        [Windows.MessageBox]::Show(
            $mainWindow,
            $_.Exception.Message,
            'Impossibile aprire il registro',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Error
        ) | Out-Null
    }
}

function Invoke-DcomProfileAction {
    param(
        [Parameter(Mandatory = $true)]
        $Row,

        [Parameter(Mandatory = $true)]
        [bool]$Delete
    )

    try {
        if ($null -eq $script:CimSession) {
            throw 'Sessione DCOM non disponibile.'
        }

        $profiles = @(
            Get-CimInstance `
                -CimSession $script:CimSession `
                -ClassName Win32_UserProfile `
                -Filter ("SID='{0}'" -f $Row.SID) `
                -ErrorAction Stop
        )

        if ($profiles.Count -ne 1) {
            throw 'Il profilo non esiste piu o non e univoco.'
        }

        $profile = $profiles[0]
        $normalized = [pscustomobject]@{
            SID         = [string]$profile.SID
            ProfilePath = [string]$profile.LocalPath
            Loaded      = [bool]$profile.Loaded
            RefCount    = if ($null -eq $profile.refCount) { 0 } else { [int]$profile.refCount }
            Special     = [bool]$profile.Special
        }

        $safety = Get-ProfileSafety `
            -Profile $normalized `
            -ProfilesRoot $script:TargetProfilesRoot `
            -LocalAdminSid $script:TargetLocalAdminSid

        if (-not $safety.CanDelete) {
            throw $safety.Reason
        }

        $actualPath = [IO.Path]::GetFullPath([string]$profile.LocalPath).TrimEnd('\')
        $expectedPath = [IO.Path]::GetFullPath([string]$Row.ProfilePath).TrimEnd('\')
        if (-not $actualPath.Equals($expectedPath, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Il percorso e cambiato dopo la selezione.'
        }

        if (-not $Delete) {
            return [pscustomobject]@{
                Success = $true
                Removed = $false
                Detail  = 'Controlli remoti DCOM superati.'
            }
        }

        Remove-CimInstance `
            -CimSession $script:CimSession `
            -InputObject $profile `
            -ErrorAction Stop

        $remaining = @(
            Get-CimInstance `
                -CimSession $script:CimSession `
                -ClassName Win32_UserProfile `
                -Filter ("SID='{0}'" -f $Row.SID) `
                -ErrorAction Stop
        )

        if ($remaining.Count -gt 0) {
            throw 'Il provider Windows non ha rimosso la registrazione del profilo.'
        }

        return [pscustomobject]@{
            Success = $true
            Removed = $true
            Detail  = 'Profilo rimosso tramite Win32_UserProfile su DCOM; nessuna cancellazione forzata di eventuali residui.'
        }
    }
    catch {
        return [pscustomobject]@{
            Success = $false
            Removed = $false
            Detail  = $_.Exception.Message
        }
    }
}

function Invoke-TargetProfileAction {
    param(
        [Parameter(Mandatory = $true)]
        $Row,

        [Parameter(Mandatory = $true)]
        [bool]$Delete
    )

    switch ($script:ConnectionMode) {
        'Locale' {
            return & $script:RemoteProfileActionScript `
                ([string]$Row.SID) `
                ([string]$Row.ProfilePath) `
                $Delete
        }
        'WinRM' {
            if ($null -eq $script:PSSession -or $script:PSSession.State -ne 'Opened') {
                throw 'La sessione WinRM non e piu aperta. Aggiornare il target.'
            }

            return Invoke-Command `
                -Session $script:PSSession `
                -ScriptBlock $script:RemoteProfileActionScript `
                -ArgumentList ([string]$Row.SID), ([string]$Row.ProfilePath), $Delete `
                -ErrorAction Stop
        }
        'PsExec' {
            return Invoke-PsExecScript `
                -ComputerName $script:TargetComputer `
                -ScriptBlock $script:RemoteProfileActionScript `
                -ArgumentList @(
                    [string]$Row.SID,
                    [string]$Row.ProfilePath,
                    [bool]$Delete
                )
        }
        'DCOM' {
            return Invoke-DcomProfileAction -Row $Row -Delete $Delete
        }
        default {
            throw 'Nessuna connessione remota attiva.'
        }
    }
}

function Show-TargetCredentialDialog {
    [xml]$credentialXaml = @'
<Window
    xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    Title="Credenziali Windows"
    Width="460"
    SizeToContent="Height"
    ResizeMode="NoResize"
    ShowInTaskbar="False"
    WindowStartupLocation="CenterOwner"
    Background="#F3F6F9"
    FontFamily="Segoe UI">
    <StackPanel Margin="20">
        <Label Content="Utente (DOMINIO\utente o utente@dominio)" Target="{Binding ElementName=UserName}" Padding="0,0,0,4"/>
        <TextBox x:Name="UserName" Height="30" Padding="5,3" Margin="0,0,0,12"/>
        <Label Content="Password" Target="{Binding ElementName=Password}" Padding="0,0,0,4"/>
        <PasswordBox x:Name="Password" Height="30" Padding="5,3" Margin="0,0,0,16"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
            <Button Content="Annulla" IsCancel="True" Width="90" Height="32" Margin="0,0,8,0"/>
            <Button x:Name="UseCredential" Content="Usa credenziali" IsDefault="True" IsEnabled="False" Width="125" Height="32"/>
        </StackPanel>
    </StackPanel>
</Window>
'@

    $reader = [Xml.XmlNodeReader]::new($credentialXaml)
    try { $dialog = [Windows.Markup.XamlReader]::Load($reader) }
    finally { $reader.Dispose() }
    $dialog.Owner = $mainWindow
    $userName = $dialog.FindName('UserName')
    $password = $dialog.FindName('Password')
    $useCredential = $dialog.FindName('UseCredential')

    $userName.Add_TextChanged({
        $useCredential.IsEnabled = -not [string]::IsNullOrWhiteSpace($userName.Text)
    })
    $useCredential.Add_Click({ $dialog.DialogResult = $true })
    $dialog.Add_ContentRendered({ [void]$userName.Focus() })

    try {
        if ($dialog.ShowDialog() -eq $true) {
            return [pscredential]::new($userName.Text.Trim(), $password.SecurePassword)
        }
    }
    finally { $password.Clear() }
}

function Confirm-Deletion {
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$Rows
    )

    [xml]$confirmationXaml = @'
<Window
    xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    Title="Conferma rimozione profili remoti"
    Width="760"
    Height="540"
    MinWidth="650"
    MinHeight="450"
    WindowStartupLocation="CenterOwner"
    Background="#F5F7FA"
    FontFamily="Segoe UI">
    <Grid Margin="20">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <TextBlock
            x:Name="txtTitle"
            Grid.Row="0"
            FontSize="22"
            FontWeight="SemiBold"
            Foreground="#9C2F23"/>

        <TextBlock
            Grid.Row="1"
            Margin="0,8,0,12"
            TextWrapping="Wrap"
            Text="Saranno cancellati solo i profili locali elencati. Active Directory non verra modificata. I controlli verranno ripetuti immediatamente prima di ogni rimozione."/>

        <TextBox
            x:Name="txtProfiles"
            Grid.Row="2"
            IsReadOnly="True"
            AcceptsReturn="True"
            VerticalScrollBarVisibility="Auto"
            HorizontalScrollBarVisibility="Auto"
            FontFamily="Consolas"
            FontSize="12"
            Padding="8"
            Background="White"
            BorderBrush="#CBD3DC"/>

        <StackPanel Grid.Row="3" Margin="0,14,0,0">
            <TextBlock Text="Per confermare, digitare esattamente ELIMINA:" FontWeight="SemiBold"/>
            <TextBox x:Name="txtConfirm" Margin="0,6,0,0" Height="30" FontSize="14" Padding="5,2"/>
        </StackPanel>

        <StackPanel Grid.Row="4" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
            <Button x:Name="btnCancel" Content="Annulla" Width="100" Height="32" Margin="0,0,8,0" IsCancel="True"/>
            <Button x:Name="btnConfirm" Content="Elimina profili" Width="130" Height="32" IsDefault="True" IsEnabled="False" Background="#B33A2B" Foreground="White"/>
        </StackPanel>
    </Grid>
</Window>
'@

    $reader = [Xml.XmlNodeReader]::new($confirmationXaml)
    $dialog = [Windows.Markup.XamlReader]::Load($reader)
    $dialog.Owner = $mainWindow

    $dialog.FindName('txtTitle').Text = 'Target: {0}' -f $script:TargetComputer
    $txtProfiles = $dialog.FindName('txtProfiles')
    $txtConfirm = $dialog.FindName('txtConfirm')
    $btnConfirm = $dialog.FindName('btnConfirm')
    $btnCancel = $dialog.FindName('btnCancel')

    $txtProfiles.Text = @(
        $Rows | ForEach-Object {
            '{0} | Ultimo uso: {1} | AD: {2} | {3} | {4}' -f `
                $_.Account,
                $(if ([string]::IsNullOrWhiteSpace($_.LastUseDisplay)) {
                    'sconosciuto'
                }
                else {
                    $_.LastUseDisplay
                }),
                $_.ADStatus,
                $_.SID,
                $_.ProfilePath
        }
    ) -join [Environment]::NewLine

    $txtConfirm.Add_TextChanged({
        $btnConfirm.IsEnabled = ($txtConfirm.Text -ceq 'ELIMINA')
    })

    $btnCancel.Add_Click({
        $dialog.DialogResult = $false
        $dialog.Close()
    })

    $btnConfirm.Add_Click({
        if ($txtConfirm.Text -ceq 'ELIMINA') {
            $dialog.DialogResult = $true
            $dialog.Close()
        }
    })

    try {
        $dialogResult = $dialog.ShowDialog()
        return ($dialogResult -eq $true)
    }
    catch {
        $showDialogError = $_.Exception.Message
        try {
            $dialog.Close()
        }
        catch {
            # Finestra non aperta o gia chiusa.
        }

        throw (
            'Impossibile aprire la finestra di conferma. ' +
            'Nessuna cancellazione e stata avviata. Dettaglio: ' +
            $showDialogError
        )
    }
}

function Invoke-SelectedDeletion {
    $selected = @(Get-SelectedRows)
    if ($selected.Count -eq 0) {
        [Windows.MessageBox]::Show(
            $mainWindow,
            'Selezionare almeno un profilo eliminabile.',
            'Nessuna selezione',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Information
        ) | Out-Null
        return
    }

    Set-InterfaceBusy $true
    $txtStatusBar.Text = 'Ricontrollo remoto dei profili selezionati...'
    $valid = [Collections.Generic.List[object]]::new()
    $preflightErrors = [Collections.Generic.List[string]]::new()
    $verifiedCount = 0

    Start-OperationProgress `
        -Title ('Verifica preliminare - {0}' -f $script:TargetComputer) `
        -Total $selected.Count `
        -ClearLog $true
    Add-OperationLog `
        -Level 'INFO' `
        -Row $null `
        -Detail ('Avvio verifica remota di {0} profili. Nessuna cancellazione in questa fase.' -f $selected.Count)

    try {
        foreach ($row in $selected) {
            Set-OperationProgress `
                -Completed $verifiedCount `
                -Total $selected.Count `
                -Current ('Verifica in corso: {0}' -f $row.Account)
            Add-OperationLog -Level 'VERIFICA' -Row $row -Detail 'Ricontrollo remoto del profilo.'

            try {
                $check = Invoke-TargetProfileAction -Row $row -Delete $false
                if ([bool]$check.Success) {
                    $valid.Add($row)
                    Add-OperationLog -Level 'IDONEO' -Row $row -Detail ([string]$check.Detail)
                }
                else {
                    $preflightDetail = [string]$check.Detail
                    $preflightErrors.Add(('{0}: {1}' -f $row.Account, $preflightDetail))
                    Add-OperationLog -Level 'ESCLUSO' -Row $row -Detail $preflightDetail
                }
            }
            catch {
                $preflightDetail = $_.Exception.Message
                $preflightErrors.Add(('{0}: {1}' -f $row.Account, $preflightDetail))
                Add-OperationLog -Level 'ERRORE' -Row $row -Detail $preflightDetail
            }
            finally {
                $verifiedCount++
                Set-OperationProgress `
                    -Completed $verifiedCount `
                    -Total $selected.Count `
                    -Current ('Verificati {0} profili su {1}' -f $verifiedCount, $selected.Count)
            }
        }
    }
    finally {
        Set-InterfaceBusy $false
    }

    Complete-OperationProgress `
        -Title 'Verifica preliminare completata' `
        -Detail ('Idonei: {0} - Esclusi: {1}' -f $valid.Count, $preflightErrors.Count)

    if ($valid.Count -eq 0) {
        $txtAuditPath.Text = 'Audit CSV: non creato per questa operazione'
        [Windows.MessageBox]::Show(
            $mainWindow,
            "Nessun profilo ha superato i controlli remoti.`r`n`r`n$($preflightErrors -join "`r`n")",
            'Operazione annullata',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Warning
        ) | Out-Null
        return
    }

    if (-not (Confirm-Deletion -Rows ($valid.ToArray()))) {
        Add-OperationLog `
            -Level 'ANNULLATO' `
            -Row $null `
            -Detail 'Conferma non fornita. Nessun profilo e stato cancellato.'
        Complete-OperationProgress `
            -Title 'Operazione annullata' `
            -Detail 'Nessuna cancellazione eseguita.'
        $txtAuditPath.Text = 'Audit CSV: non creato per questa operazione'
        return
    }

    Set-InterfaceBusy $true

    try {
        [void](Initialize-AuditLog)
        $txtAuditPath.Text = 'Audit CSV: {0}' -f $script:AuditLogPath
        Add-OperationLog `
            -Level 'AUDIT' `
            -Row $null `
            -Detail ('Registro CSV pronto: {0}' -f $script:AuditLogPath)
    }
    catch {
        Add-OperationLog -Level 'ERRORE' -Row $null -Detail $_.Exception.Message
        Complete-OperationProgress `
            -Title 'Operazione annullata' `
            -Detail 'Audit non disponibile: nessuna cancellazione avviata.'
        $txtAuditPath.Text = 'Audit CSV: creazione non riuscita'
        Set-InterfaceBusy $false
        [Windows.MessageBox]::Show(
            $mainWindow,
            $_.Exception.Message,
            'Audit non disponibile',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Error
        ) | Out-Null
        return
    }

    $successes = [Collections.Generic.List[string]]::new()
    $failures = [Collections.Generic.List[string]]::new()
    $processedCount = 0

    Start-OperationProgress `
        -Title ('Cancellazione profili - {0}' -f $script:TargetComputer) `
        -Total $valid.Count `
        -ClearLog $false
    Add-OperationLog `
        -Level 'FASE' `
        -Row $null `
        -Detail ('Inizio cancellazione controllata di {0} profili.' -f $valid.Count)

    try {
        foreach ($row in $valid) {
            $profileRemoved = $false
            Set-OperationProgress `
                -Completed $processedCount `
                -Total $valid.Count `
                -Current ('Cancellazione in corso: {0}' -f $row.Account)
            Add-OperationLog `
                -Level 'INIZIO' `
                -Row $row `
                -Detail 'Registrazione richiesta audit e nuovo controllo remoto.'

            try {
                Write-AuditRecord `
                    -Row $row `
                    -Result 'RICHIESTA' `
                    -Detail 'Conferma ELIMINA acquisita; controllo preliminare remoto superato.'

                $result = Invoke-TargetProfileAction -Row $row -Delete $true
                if ([bool]$result.Success -and [bool]$result.Removed) {
                    $profileRemoved = $true
                    $successDetail = [string]$result.Detail
                    try {
                        Write-AuditRecord -Row $row -Result 'RIUSCITO' -Detail $successDetail
                    }
                    catch {
                        $successDetail += ' Profilo rimosso, ma registrazione finale audit non riuscita.'
                    }
                    $successes.Add(('{0}: {1}' -f $row.Account, $successDetail))
                    Add-OperationLog -Level 'RIUSCITO' -Row $row -Detail $successDetail
                }
                else {
                    throw [string]$result.Detail
                }
            }
            catch {
                $detail = $_.Exception.Message
                if ($profileRemoved) {
                    $removedDetail = 'Profilo rimosso; errore successivo: {0}' -f $detail
                    $successes.Add(('{0}: {1}' -f $row.Account, $removedDetail))
                    Add-OperationLog -Level 'AVVISO' -Row $row -Detail $removedDetail
                }
                else {
                    try {
                        Write-AuditRecord -Row $row -Result 'FALLITO' -Detail $detail
                    }
                    catch {
                        $detail += ' Inoltre non e stato possibile aggiornare il registro di audit.'
                    }
                    $failures.Add(('{0}: {1}' -f $row.Account, $detail))
                    Add-OperationLog -Level 'FALLITO' -Row $row -Detail $detail
                }
            }
            finally {
                $processedCount++
                Set-OperationProgress `
                    -Completed $processedCount `
                    -Total $valid.Count `
                    -Current ('Elaborati {0} profili su {1}' -f $processedCount, $valid.Count)
            }
        }
    }
    finally {
        Set-InterfaceBusy $false
    }

    Complete-OperationProgress `
        -Title 'Cancellazione completata' `
        -Detail ('Riusciti: {0} - Falliti: {1} - Esclusi: {2}' -f `
            $successes.Count,
            $failures.Count,
            $preflightErrors.Count)
    Add-OperationLog `
        -Level 'FINE' `
        -Row $null `
        -Detail ('Riusciti: {0}; falliti: {1}; esclusi: {2}.' -f `
            $successes.Count,
            $failures.Count,
            $preflightErrors.Count)

    $summary = [Text.StringBuilder]::new()
    [void]$summary.AppendLine(('Riusciti: {0}' -f $successes.Count))
    [void]$summary.AppendLine(('Falliti: {0}' -f $failures.Count))
    [void]$summary.AppendLine(('Esclusi nel controllo preliminare: {0}' -f $preflightErrors.Count))
    [void]$summary.AppendLine()
    [void]$summary.AppendLine(('Registro: {0}' -f $script:AuditLogPath))

    if ($failures.Count -gt 0) {
        [void]$summary.AppendLine()
        [void]$summary.AppendLine('Errori:')
        [void]$summary.AppendLine(($failures -join [Environment]::NewLine))
    }

    [Windows.MessageBox]::Show(
        $mainWindow,
        $summary.ToString(),
        'Rimozione completata',
        [Windows.MessageBoxButton]::OK,
        $(if ($failures.Count -gt 0) {
            [Windows.MessageBoxImage]::Warning
        }
        else {
            [Windows.MessageBoxImage]::Information
        })
    ) | Out-Null

    Load-TargetInventory
}

function Export-Inventory {
    $dialog = [Microsoft.Win32.SaveFileDialog]::new()
    $dialog.Title = 'Esporta inventario profili'
    $dialog.Filter = 'File CSV (*.csv)|*.csv'
    $dialog.FileName = 'Profili-{0}-{1}.csv' -f `
        $script:TargetComputer,
        (Get-Date -Format 'yyyyMMdd-HHmm')
    $dialog.DefaultExt = '.csv'
    $dialog.AddExtension = $true

    if ($dialog.ShowDialog($mainWindow) -ne $true) {
        return
    }

    try {
        $script:ProfileItems |
            Select-Object `
                Account,
                SID,
                ProfilePath,
                LastUseDisplay,
                DaysDisplay,
                LastUseSource,
                ADStatus,
                ADChangedDisplay,
                ADExpiresDisplay,
                LocalStatus,
                Protection |
            Export-Csv `
                -LiteralPath $dialog.FileName `
                -NoTypeInformation `
                -Encoding UTF8 `
                -Delimiter ';'

        [Windows.MessageBox]::Show(
            $mainWindow,
            "Inventario esportato in:`r`n$($dialog.FileName)",
            'Esportazione completata',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Information
        ) | Out-Null
    }
    catch {
        [Windows.MessageBox]::Show(
            $mainWindow,
            $_.Exception.Message,
            'Errore esportazione',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Error
        ) | Out-Null
    }
}

[xml]$mainXaml = @'
<Window
    xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    Title="Pulizia remota PC - Assistente IT"
    Width="1480"
    Height="920"
    MinWidth="1180"
    MinHeight="760"
    WindowStartupLocation="CenterScreen"
    Background="#F3F6F9"
    FontFamily="Segoe UI">

    <Window.Resources>
        <Style TargetType="Button">
            <Setter Property="Height" Value="32"/>
            <Setter Property="Padding" Value="13,4"/>
            <Setter Property="Margin" Value="0,0,8,0"/>
            <Setter Property="Background" Value="White"/>
            <Setter Property="BorderBrush" Value="#B9C4CF"/>
            <Setter Property="BorderThickness" Value="1"/>
        </Style>

        <Style x:Key="PrimaryButton" TargetType="Button">
            <Setter Property="Height" Value="34"/>
            <Setter Property="Padding" Value="16,4"/>
            <Setter Property="Background" Value="#1565C0"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderBrush" Value="#1565C0"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
        </Style>

        <Style x:Key="DangerButton" TargetType="Button">
            <Setter Property="Height" Value="34"/>
            <Setter Property="Padding" Value="16,4"/>
            <Setter Property="Background" Value="#B33A2B"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderBrush" Value="#B33A2B"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Margin" Value="8,0,0,0"/>
        </Style>

        <Style TargetType="TextBox">
            <Setter Property="Height" Value="30"/>
            <Setter Property="Padding" Value="6,3"/>
            <Setter Property="BorderBrush" Value="#B9C4CF"/>
        </Style>

        <Style TargetType="ComboBox">
            <Setter Property="Height" Value="30"/>
            <Setter Property="Padding" Value="5,2"/>
            <Setter Property="BorderBrush" Value="#B9C4CF"/>
        </Style>
    </Window.Resources>

    <Grid Margin="18">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Grid Grid.Row="0" Margin="0,0,0,12">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>

            <StackPanel>
                <TextBlock Text="Pulizia profili" FontSize="25" FontWeight="SemiBold" Foreground="#1D2A38"/>
                <TextBlock Text="Seleziona un computer per inventariare i profili e verificarne lo stato in Active Directory." Margin="0,4,0,0" Foreground="#566573"/>
            </StackPanel>

            <Border
                Grid.Column="1"
                Background="#E8F0FA"
                BorderBrush="#B7CCE6"
                BorderThickness="1"
                CornerRadius="4"
                Padding="12,8">
                <StackPanel>
                    <TextBlock x:Name="txtConnectionState" Text="Nessun computer caricato" FontWeight="SemiBold"/>
                    <TextBlock x:Name="txtAdState" Text="AD: in attesa" Margin="0,2,0,0" FontSize="12"/>
                </StackPanel>
            </Border>
        </Grid>

        <Border
            Grid.Row="1"
            Background="White"
            BorderBrush="#D4DCE4"
            BorderThickness="1"
            CornerRadius="4"
            Padding="12"
            Margin="0,0,0,10">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="1.4*"/>
                    <ColumnDefinition Width="1*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>

                <StackPanel Grid.Row="0" Grid.Column="0" Margin="0,0,12,0">
                    <TextBlock Text="Computer di destinazione" FontSize="12" Foreground="#566573"/>
                    <TextBox x:Name="txtComputer" Margin="0,4,0,0"/>
                </StackPanel>

                <StackPanel Grid.Row="0" Grid.Column="1" Margin="0,0,12,0">
                    <TextBlock Text="Metodo di connessione" FontSize="12" Foreground="#566573"/>
                    <ComboBox x:Name="cmbConnectionMethod" Margin="0,4,0,0" SelectedIndex="0">
                        <ComboBoxItem Content="Automatico"/>
                        <ComboBoxItem Content="WinRM"/>
                        <ComboBoxItem Content="PsExec"/>
                        <ComboBoxItem Content="DCOM"/>
                    </ComboBox>
                </StackPanel>

                <Button
                    x:Name="btnCredential"
                    Grid.Row="0"
                    Grid.Column="2"
                    Content="Altre credenziali..."
                    VerticalAlignment="Bottom"/>

                <Button
                    x:Name="btnCurrentCredential"
                    Grid.Row="0"
                    Grid.Column="3"
                    Content="Usa credenziali correnti"
                    VerticalAlignment="Bottom"/>

                <Button
                    x:Name="btnLoad"
                    Grid.Row="0"
                    Grid.Column="4"
                    Content="Carica profili"
                    Style="{StaticResource PrimaryButton}"
                    VerticalAlignment="Bottom"
                    Margin="8,0,0,0"/>

                <Grid Grid.Row="1" Grid.ColumnSpan="5" Margin="0,10,0,0">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="2*"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="1.2*"/>
                    </Grid.ColumnDefinitions>

                    <TextBlock Text="PsExec:" VerticalAlignment="Center" Margin="0,0,8,0" Foreground="#566573"/>
                    <TextBox x:Name="txtPsExecPath" Grid.Column="1" IsReadOnly="True"/>
                    <Button x:Name="btnBrowsePsExec" Grid.Column="2" Content="Sfoglia..." Margin="8,0,16,0"/>
                    <TextBlock x:Name="txtCredentialState" Grid.Column="3" VerticalAlignment="Center" TextAlignment="Right"/>
                </Grid>
            </Grid>
        </Border>

        <Border
            Grid.Row="2"
            Background="White"
            BorderBrush="#D4DCE4"
            BorderThickness="1"
            CornerRadius="4"
            Padding="12"
            Margin="0,0,0,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="2*"/>
                    <ColumnDefinition Width="1.2*"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="80"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>

                <StackPanel Grid.Column="0" Margin="0,0,12,0">
                    <TextBlock Text="Cerca utente, SID o percorso" FontSize="12" Foreground="#566573"/>
                    <TextBox x:Name="txtSearch" Margin="0,4,0,0"/>
                </StackPanel>

                <StackPanel Grid.Column="1" Margin="0,0,12,0">
                    <TextBlock Text="Stato Active Directory" FontSize="12" Foreground="#566573"/>
                    <ComboBox x:Name="cmbAdStatus" Margin="0,4,0,0" SelectedIndex="0">
                        <ComboBoxItem Content="Tutti"/>
                        <ComboBoxItem Content="Abilitato"/>
                        <ComboBoxItem Content="Disabilitato"/>
                        <ComboBoxItem Content="Scaduto"/>
                        <ComboBoxItem Content="Disabilitato e scaduto"/>
                        <ComboBoxItem Content="Non esistente"/>
                        <ComboBoxItem Content="Non verificabile"/>
                    </ComboBox>
                </StackPanel>

                <TextBlock Grid.Column="2" Text="Non usato da almeno" VerticalAlignment="Bottom" Margin="0,0,8,6" Foreground="#566573"/>
                <TextBox x:Name="txtMinimumDays" Grid.Column="3" Text="0" Margin="0,0,8,0"/>
                <TextBlock Grid.Column="4" Text="giorni" VerticalAlignment="Bottom" Margin="0,0,14,6" Foreground="#566573"/>
                <CheckBox x:Name="chkIncludeUnknown" Grid.Column="5" Content="Date sconosciute" VerticalAlignment="Bottom" Margin="0,0,14,7"/>
                <CheckBox x:Name="chkShowService" Grid.Column="6" Content="Profili servizio/fuori radice" VerticalAlignment="Bottom" Margin="0,0,0,7"/>
            </Grid>
        </Border>

        <Border
            Grid.Row="3"
            Background="White"
            BorderBrush="#D4DCE4"
            BorderThickness="1"
            CornerRadius="4">
            <DataGrid
                x:Name="gridProfiles"
                AutoGenerateColumns="False"
                CanUserAddRows="False"
                CanUserDeleteRows="False"
                CanUserReorderColumns="True"
                CanUserResizeColumns="True"
                CanUserSortColumns="True"
                EnableRowVirtualization="True"
                GridLinesVisibility="Horizontal"
                HorizontalGridLinesBrush="#E6EBF0"
                AlternatingRowBackground="#F8FAFC"
                RowBackground="White"
                HeadersVisibility="Column"
                SelectionMode="Extended"
                SelectionUnit="FullRow"
                FrozenColumnCount="2"
                BorderThickness="0">

                <DataGrid.Columns>
                    <DataGridTemplateColumn Header="" Width="42" SortMemberPath="Selected">
                        <DataGridTemplateColumn.CellTemplate>
                            <DataTemplate>
                                <CheckBox
                                    IsChecked="{Binding Selected, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}"
                                    IsEnabled="{Binding CanDelete}"
                                    ToolTip="{Binding Protection}"
                                    HorizontalAlignment="Center"
                                    VerticalAlignment="Center"/>
                            </DataTemplate>
                        </DataGridTemplateColumn.CellTemplate>
                    </DataGridTemplateColumn>

                    <DataGridTextColumn Header="Utente" Binding="{Binding Account}" SortMemberPath="Account" Width="185" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Ultimo utilizzo" Binding="{Binding LastUseDisplay}" SortMemberPath="LastUseKey" Width="140" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Giorni" Binding="{Binding DaysDisplay}" SortMemberPath="DaysValue" Width="65" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Fonte data" Binding="{Binding LastUseSource}" SortMemberPath="LastUseSource" Width="220" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Stato AD" Binding="{Binding ADStatus}" SortMemberPath="ADStatus" Width="145" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Modifica AD" Binding="{Binding ADChangedDisplay}" SortMemberPath="ADChangedKey" Width="135" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Scadenza AD" Binding="{Binding ADExpiresDisplay}" SortMemberPath="ADExpiresKey" Width="135" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Stato locale" Binding="{Binding LocalStatus}" SortMemberPath="LocalStatus" Width="120" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Protezione" Binding="{Binding Protection}" SortMemberPath="Protection" Width="250" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Percorso remoto" Binding="{Binding ProfilePath}" SortMemberPath="ProfilePath" Width="250" IsReadOnly="True"/>
                    <DataGridTextColumn Header="SID" Binding="{Binding SID}" SortMemberPath="SID" Width="245" IsReadOnly="True"/>
                </DataGrid.Columns>
            </DataGrid>
        </Border>

        <Grid Grid.Row="4" Margin="2,8,2,8">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="1.6*"/>
            </Grid.ColumnDefinitions>
            <TextBlock x:Name="txtStatusBar" Foreground="#44515E"/>
            <TextBlock x:Name="txtAdDetail" Grid.Column="1" TextAlignment="Right" TextWrapping="Wrap" Foreground="#6A7682" FontSize="11"/>
        </Grid>

        <Border
            x:Name="pnlOperationProgress"
            Grid.Row="5"
            Visibility="Collapsed"
            Background="#F8FAFC"
            BorderBrush="#B9C9DA"
            BorderThickness="1"
            CornerRadius="4"
            Padding="10"
            Margin="0,0,0,10">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="110"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>

                <Grid Grid.Row="0">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock
                        x:Name="txtOperationTitle"
                        Text="Operazione profili"
                        FontWeight="SemiBold"
                        FontSize="14"
                        Foreground="#1D2A38"
                        VerticalAlignment="Center"/>
                    <Button
                        x:Name="btnOpenAudit"
                        Grid.Column="1"
                        Content="Apri ultimo CSV audit"
                        IsEnabled="False"
                        Margin="8,0,0,0"/>
                </Grid>

                <Grid Grid.Row="1" Margin="0,8,0,0">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="105"/>
                    </Grid.ColumnDefinitions>
                    <ProgressBar
                        x:Name="progressOperation"
                        Height="18"
                        Minimum="0"
                        Maximum="100"
                        Value="0"/>
                    <TextBlock
                        x:Name="txtOperationPercent"
                        Grid.Column="1"
                        Text="0/0 - 0%"
                        TextAlignment="Right"
                        VerticalAlignment="Center"
                        FontWeight="SemiBold"/>
                </Grid>

                <TextBlock
                    x:Name="txtOperationCurrent"
                    Grid.Row="2"
                    Text="In attesa"
                    Margin="0,6,0,6"
                    Foreground="#44515E"/>

                <TextBox
                    x:Name="txtOperationLog"
                    Grid.Row="3"
                    Height="105"
                    IsReadOnly="True"
                    AcceptsReturn="True"
                    TextWrapping="NoWrap"
                    VerticalScrollBarVisibility="Auto"
                    HorizontalScrollBarVisibility="Auto"
                    FontFamily="Consolas"
                    FontSize="11"
                    Background="White"/>

                <TextBlock
                    x:Name="txtAuditPath"
                    Grid.Row="4"
                    Text="Audit CSV: non creato"
                    Margin="0,6,0,0"
                    Foreground="#6A7682"
                    FontSize="11"
                    TextTrimming="CharacterEllipsis"/>
            </Grid>
        </Border>

        <Grid Grid.Row="6">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>

            <StackPanel Orientation="Horizontal">
                <Button x:Name="btnRefresh" Content="Aggiorna target" IsEnabled="False"/>
                <Button x:Name="btnExport" Content="Esporta CSV" IsEnabled="False"/>
            </StackPanel>

            <StackPanel Grid.Column="1" Orientation="Horizontal">
                <Button x:Name="btnSelectVisible" Content="Seleziona visibili" IsEnabled="False"/>
                <Button x:Name="btnClearSelection" Content="Deseleziona tutto" IsEnabled="False"/>
                <Button x:Name="btnDelete" Content="Elimina selezionati" Style="{StaticResource DangerButton}" IsEnabled="False"/>
            </StackPanel>
        </Grid>
    </Grid>
</Window>
'@

$reader = [Xml.XmlNodeReader]::new($mainXaml)
try { $mainWindow = [Windows.Markup.XamlReader]::Load($reader) }
finally { $reader.Dispose() }
$iconPath = Join-Path $PSScriptRoot 'assets/AssistenteIT.ico'
if (Test-Path -LiteralPath $iconPath -PathType Leaf) {
    $mainWindow.Icon = [Windows.Media.Imaging.BitmapFrame]::Create([uri]$iconPath)
}

foreach ($name in @(
    'txtConnectionState',
    'txtAdState',
    'txtComputer',
    'cmbConnectionMethod',
    'btnCredential',
    'btnCurrentCredential',
    'btnLoad',
    'txtPsExecPath',
    'btnBrowsePsExec',
    'txtCredentialState',
    'txtSearch',
    'cmbAdStatus',
    'txtMinimumDays',
    'chkIncludeUnknown',
    'chkShowService',
    'gridProfiles',
    'txtStatusBar',
    'txtAdDetail',
    'pnlOperationProgress',
    'txtOperationTitle',
    'btnOpenAudit',
    'progressOperation',
    'txtOperationPercent',
    'txtOperationCurrent',
    'txtOperationLog',
    'txtAuditPath',
    'btnRefresh',
    'btnExport',
    'btnSelectVisible',
    'btnClearSelection',
    'btnDelete'
)) {
    Set-Variable -Name $name -Value $mainWindow.FindName($name) -Scope Script
}

$detectedPsExec = Find-PsExec
if (-not [string]::IsNullOrWhiteSpace($detectedPsExec)) {
    $txtPsExecPath.Text = $detectedPsExec
}

$txtCredentialState.Text = 'Credenziali Windows: utente corrente'
$txtComputer.Text = ''
Update-StatusBar

$btnCredential.Add_Click({
    try {
        $credential = Show-TargetCredentialDialog
        if ($null -ne $credential) {
            Clear-LoadedInventory
            $script:TargetCredential = $credential
            $txtCredentialState.Text = 'Credenziali Windows: {0}' -f $credential.UserName
            $txtConnectionState.Text = 'Credenziali modificate: caricare un computer'
            $txtConnectionState.Foreground = [Windows.Media.Brushes]::DarkOrange
        }
    }
    catch {
        [Windows.MessageBox]::Show(
            $mainWindow,
            $_.Exception.Message,
            'Errore credenziali',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Error
        ) | Out-Null
    }
})

$btnCurrentCredential.Add_Click({
    $script:TargetCredential = $null
    $txtCredentialState.Text = 'Credenziali Windows: utente corrente'
    Clear-LoadedInventory
    $txtConnectionState.Text = 'Credenziali modificate: caricare un computer'
    $txtConnectionState.Foreground = [Windows.Media.Brushes]::DarkOrange
})

$btnBrowsePsExec.Add_Click({
    $dialog = [Microsoft.Win32.OpenFileDialog]::new()
    $dialog.Title = 'Seleziona PsExec'
    $dialog.Filter = 'PsExec (PsExec*.exe)|PsExec*.exe|Applicazioni (*.exe)|*.exe'
    $dialog.CheckFileExists = $true

    if ($dialog.ShowDialog($mainWindow) -eq $true) {
        $txtPsExecPath.Text = $dialog.FileName
        if ($script:InventoryLoaded) {
            Clear-LoadedInventory
            $txtConnectionState.Text = 'Percorso PsExec modificato: ricaricare il target'
            $txtConnectionState.Foreground = [Windows.Media.Brushes]::DarkOrange
        }
    }
})

$btnLoad.Add_Click({
    Load-TargetInventory
})

$btnRefresh.Add_Click({
    Load-TargetInventory
})

$btnExport.Add_Click({
    Export-Inventory
})

$btnOpenAudit.Add_Click({
    Open-AuditLog
})

$txtSearch.Add_TextChanged({
    if (-not $script:IsBusy) {
        Refresh-Grid
    }
})

$cmbAdStatus.Add_SelectionChanged({
    if (-not $script:IsBusy) {
        Refresh-Grid
    }
})

$txtMinimumDays.Add_TextChanged({
    if (-not $script:IsBusy) {
        Refresh-Grid
    }
})

$chkIncludeUnknown.Add_Click({
    Refresh-Grid
})

$chkShowService.Add_Click({
    Refresh-Grid
})

$gridProfiles.Add_CurrentCellChanged({
    Update-StatusBar
})

$btnSelectVisible.Add_Click({
    foreach ($row in $script:VisibleItems) {
        if ($row.CanDelete -and $row.LastUseKey -ne [int64]::MaxValue) {
            $row.Selected = $true
        }
    }
    $gridProfiles.Items.Refresh()
    Update-StatusBar
})

$btnClearSelection.Add_Click({
    foreach ($row in $script:ProfileItems) {
        $row.Selected = $false
    }
    $gridProfiles.Items.Refresh()
    Update-StatusBar
})

$btnDelete.Add_Click({
    try {
        Invoke-SelectedDeletion
    }
    catch {
        $operationException = $_.Exception
        try {
            Set-InterfaceBusy $false
            Update-StatusBar
        }
        catch {
            # Ripristino interfaccia best effort.
        }

        $messages = [Collections.Generic.List[string]]::new()
        $currentException = $operationException

        while ($null -ne $currentException) {
            if (
                -not [string]::IsNullOrWhiteSpace($currentException.Message) -and
                -not $messages.Contains($currentException.Message)
            ) {
                $messages.Add($currentException.Message)
            }
            $currentException = $currentException.InnerException
        }

        try {
            if ($pnlOperationProgress.Visibility -eq [Windows.Visibility]::Visible) {
                Add-OperationLog `
                    -Level 'FATALE' `
                    -Row $null `
                    -Detail ($messages.ToArray() -join ' | ')
                Complete-OperationProgress `
                    -Title 'Operazione interrotta' `
                    -Detail 'Aggiornare l''inventario e verificare il CSV di audit.'
            }
        }
        catch {
            # Aggiornamento log grafico best effort.
        }

        [Windows.MessageBox]::Show(
            $mainWindow,
            (
                "Operazione interrotta.`r`n`r`n{0}`r`n`r`n" +
                'Aggiornare l''inventario del target prima di riprovare e verificare il registro di audit.'
            ) -f ($messages.ToArray() -join "`r`n"),
            'Errore operazione profili',
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Error
        ) | Out-Null
    }
})

$txtComputer.Add_TextChanged({
    if (
        $script:InventoryLoaded -and
        -not [string]::IsNullOrWhiteSpace($script:TargetComputer) -and
        -not $txtComputer.Text.Trim().Equals(
            $script:TargetComputer,
            [StringComparison]::OrdinalIgnoreCase
        )
    ) {
        Clear-LoadedInventory
        $txtConnectionState.Text = 'Target modificato: premere Carica profili'
        $txtConnectionState.Foreground = [Windows.Media.Brushes]::DarkOrange
    }
})

$cmbConnectionMethod.Add_SelectionChanged({
    if ($script:InventoryLoaded) {
        Clear-LoadedInventory
        $txtConnectionState.Text = 'Metodo modificato: ricaricare il target'
        $txtConnectionState.Foreground = [Windows.Media.Brushes]::DarkOrange
    }
})

$mainWindow.Add_ContentRendered({
    [void]$txtComputer.Focus()
})

$mainWindow.Add_Closing({
    param($sender, $eventArgs)

    if ($script:IsBusy) {
        $eventArgs.Cancel = $true
        $txtStatusBar.Text = 'Operazione in corso: attendere il completamento prima di chiudere.'
    }
})

$mainWindow.Add_Closed({
    Disconnect-Target
    $script:TargetCredential = $null
})

[void]$mainWindow.ShowDialog()
