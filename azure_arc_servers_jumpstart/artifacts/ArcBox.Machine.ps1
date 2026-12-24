# Application policy lives here. WinGet selects the latest applicable release on ArcBox-Client.
$script:ArcBoxRequiredPackages = @(
    'Git.Git', 'Microsoft.VisualStudioCode', 'Microsoft.AzureCLI',
    'Microsoft.Azure.AZCopy.10', 'Microsoft.DotNet.SDK.8', 'FireDaemon.OpenSSL'
)
$script:ArcBoxOptionalPackages = @('Microsoft.Sysinternals.BGInfo', 'PuTTY.PuTTY', 'Microsoft.WindowsTerminal')

function Get-ArcBoxSystemWinGetSettingsPath {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        if ($identity.User.Value -cne 'S-1-5-18') {
            Stop-ArcBoxHostStep winget-setup 'WinGet archive settings must be prepared as SYSTEM.'
        }
    } finally { $identity.Dispose() }
    $localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ($localAppData -notmatch '\A[A-Za-z]:\\') {
        Stop-ArcBoxHostStep winget-setup 'SYSTEM LocalAppData is not a local absolute path.'
    }
    Join-Path $localAppData 'Microsoft\WinGet\Settings\defaultState\settings.json'
}

function Set-ArcBoxWinGetTarExtraction {
    $path = Get-ArcBoxSystemWinGetSettingsPath
    $directory = [IO.Path]::GetDirectoryName($path)
    $pending = $null
    $step = 'check settings path'
    try {
        for ($parent = [IO.DirectoryInfo]::new($directory); $parent; $parent = $parent.Parent) {
            try { $attributes = [IO.File]::GetAttributes($parent.FullName) }
            catch [IO.DirectoryNotFoundException], [IO.FileNotFoundException] { continue }
            if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or
                !($attributes -band [IO.FileAttributes]::Directory)) {
                throw [IO.IOException]::new('WinGet settings directory is redirected or is not a directory.')
            }
        }
        $exists = $true
        try { $attributes = [IO.File]::GetAttributes($path) }
        catch [IO.DirectoryNotFoundException], [IO.FileNotFoundException] { $exists = $false }
        if ($exists -and ($attributes -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory))) {
            throw [IO.IOException]::new('WinGet settings must be an ordinary file.')
        }

        $step = 'read and validate existing settings'
        $encoding = [Text.UTF8Encoding]::new($false, $true)
        $settings = if ($exists) {
            [IO.File]::ReadAllText($path, $encoding) |
                ConvertFrom-Json -AsHashtable -DateKind String -NoEnumerate -ErrorAction Stop
        } else { [ordered]@{} }
        if ($settings -isnot [System.Collections.IDictionary]) {
            throw [IO.InvalidDataException]::new('WinGet settings must be a JSON object.')
        }
        if (!$settings.Contains('installBehavior')) { $settings['installBehavior'] = [ordered]@{} }
        $behavior = $settings['installBehavior']
        if ($behavior -isnot [System.Collections.IDictionary]) {
            throw [IO.InvalidDataException]::new('WinGet installBehavior must be a JSON object.')
        }
        $method = $behavior['archiveExtractionMethod']
        if ($method -is [string] -and $method -ceq 'tar') { return }
        $behavior['archiveExtractionMethod'] = 'tar'

        $step = 'replace settings'
        $bytes = $encoding.GetBytes(($settings | ConvertTo-Json -Depth 100 -WarningAction Stop) + [Environment]::NewLine)
        $null = [IO.Directory]::CreateDirectory($directory)
        $temporary = Join-Path $directory "settings-$([guid]::NewGuid().ToString('N')).tmp"
        $stream = [IO.File]::Open($temporary, 'CreateNew', 'Write', 'None')
        $pending = $temporary
        try { $stream.Write($bytes, 0, $bytes.Length) }
        finally { $stream.Dispose() }
        if ($exists) { [IO.File]::Replace($pending, $path, [NullString]::Value) }
        else { [IO.File]::Move($pending, $path) }
        $pending = $null
    } catch {
        Stop-ArcBoxHostStep winget-setup "Could not $step for SYSTEM WinGet archive extraction ($($_.Exception.GetType().Name))."
    } finally {
        if ($pending) {
            try { [IO.File]::Delete($pending) }
            catch { Write-Warning 'The WinGet settings staging file could not be removed.' }
        }
    }
}

function Initialize-ArcBoxWinGet {
    # Under LocalSystem use the supported client module, not the current user's winget.exe alias.
    # Its in-process settings are cached, so merge them before module initialization.
    Set-ArcBoxWinGetTarExtraction
    if (!(Get-Module -ListAvailable -Name Microsoft.WinGet.Client)) {
        Install-PSResource -Name Microsoft.WinGet.Client -Repository PSGallery -Scope AllUsers -TrustRepository -AuthenticodeCheck -Quiet -ErrorAction Stop
    }
    $module = Import-Module Microsoft.WinGet.Client -PassThru -ErrorAction Stop
    $version = [string]$module.Version
    Write-ArcBoxJournal packages INFO "WinGet client module version $version." -Owner 'ArcBoxPostReboot.ps1' -DetailedOnly -Detail @{
        action='module-loaded'; moduleVersion=$version
    }
}

function Invoke-ArcBoxWinGetById {
    param([string]$CommandName, [hashtable]$Options)
    $command = Get-Command -Name $CommandName -Module Microsoft.WinGet.Client -ErrorAction Stop
    $agreements = @('AcceptSourceAgreements')
    if ($CommandName -in 'Install-WinGetPackage','Update-WinGetPackage') {
        $agreements += 'AcceptPackageAgreements'
    }
    # Agreements must not select a different set or fall into WinGet's remaining-argument query.
    $sets = @($command.ParameterSets | Where-Object {
        $parameters = $_.Parameters
        $names = $parameters.Name
        !@($Options.Keys | Where-Object { $_ -notin $names }).Count -and
            !@($parameters | Where-Object {
                $_.IsMandatory -and !$Options.ContainsKey($_.Name) -and $_.Name -notin $agreements
            }).Count
    })
    $set = if ($sets.Count -eq 1) { $sets[0] } else { $sets | Where-Object IsDefault }
    if ($set) {
        $names = $set.Parameters.Name
        foreach ($name in $agreements) {
            if ($name -in $names) { $Options[$name] = $true }
        }
    }
    & $command @Options
}

function Get-ArcBoxWinGetPackage {
    param([string]$Id)
    $options = @{Id=$Id; Source='winget'; MatchOption='EqualsCaseInsensitive'; ErrorAction='Stop'}
    $found = @(Invoke-ArcBoxWinGetById 'Get-WinGetPackage' $options)
    if ($found.Count -gt 1 -or ($found.Count -eq 1 -and $found[0].Id -ine $Id)) {
        throw "Ambiguous installed package for $Id."
    }
    if ($found.Count) { return $found[0] }
}

function Write-ArcBoxToolInventory {
    param([string]$Id,[string]$OperationId,[string]$Presence,[string]$Status,$Package,[hashtable]$Diagnostics)
    $version = $null
    if ($Presence -eq 'installed') {
        try {
            $value = [string]$Package.InstalledVersion
            if ($value -cmatch '\A[0-9][A-Za-z0-9._+~-]{0,79}\z') { $version = $value }
        } catch { Write-Verbose "No version metadata for $Id." }
    }
    $headline = "$Id / $Status / $Presence"
    if ($version) { $headline += " / $version" }
    $detail = @{
        action='inventory'; package=$Id; operationId=$OperationId; presence=$Presence
        installedVersion=$version; installationStatus=$Status
    }
    if ($Diagnostics) {
        foreach ($key in $Diagnostics.Keys) { $detail[$key] = $Diagnostics[$key] }
        foreach ($key in 'failurePhase','winGetStatus','installerErrorCode','extendedHResult','rebootRequired','archiveExtractionRequested') {
            if ($Diagnostics.ContainsKey($key)) { $headline += " / $key=$($Diagnostics[$key])" }
        }
    }
    Write-ArcBoxJournal packages INFO $headline -Owner 'ArcBoxPostReboot.ps1' -DetailedOnly -Detail $detail
}

function Get-ArcBoxWinGetFailureDetail {
    param([string]$Phase,$Result)
    # Whitelist result metadata. Do not copy exception text, URLs or package output.
    $detail = @{failurePhase=$Phase; archiveExtractionRequested='tar'}
    if ($null -eq $Result) { return $detail }
    $status = [string]$Result.Status
    if ($status -cin 'Ok','BlockedByPolicy','CatalogError','InternalError','InvalidOptions','DownloadError',
        'InstallError','ManifestError','NoApplicableInstallers','NoApplicableUpgrade','PackageAgreementsNotAccepted') {
        $detail.winGetStatus = $status
    } else { $detail.winGetStatus = 'Unknown' }
    $code = $Result.InstallerErrorCode
    if ($code -is [int] -or $code -is [uint32]) { $detail.installerErrorCode = $code }
    if ($Result.RebootRequired -is [bool]) { $detail.rebootRequired = $Result.RebootRequired }
    $extended = $Result.ExtendedErrorCode
    if ($extended -is [Exception]) { $extended = $extended.HResult }
    if ($extended -is [int] -or $extended -is [uint32]) {
        $detail.extendedHResult = '0x{0:X8}' -f $extended
    }
    return $detail
}

function Read-ArcBoxAzCopyArchiveTrace {
    param([IO.TextReader]$Reader,[string]$Tar,[datetimeoffset]$From,[datetimeoffset]$To,[Diagnostics.Stopwatch]$Clock)
    $starts = $lines = 0
    $pending = $native = $null
    $formats = [string[]]@('yyyy-MM-dd HH:mm:ss','yyyy-MM-dd HH:mm:ss.FFFFFFF')
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    while (($line = $Reader.ReadLine()) -ne $null) {
        if (++$lines -gt 24000 -or $line.Length -gt 32768 -or $Clock.ElapsedMilliseconds -gt 2000) {
            throw [IO.IOException]::new('WinGet observation bound reached.')
        }
        # FileLogger's sys_time is UTC; its filename clock is local and is not used for correlation.
        if ($line -cnotmatch '\A(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(?:\.\d{1,7})?) <I> \[(CLI|CORE)\s*\]\s+(.+)\z') { continue }
        $stamp, $channel, $text = $Matches[1], $Matches[2], $Matches[3]
        $time = [datetime]::MinValue
        if (![datetime]::TryParseExact($stamp,$formats,[Globalization.CultureInfo]::InvariantCulture,$styles,[ref]$time)) { continue }
        $at = [datetimeoffset]$time
        if ($at -lt $From -or $at -gt $To) { continue }
        if ($channel -ceq 'CORE' -and $text -ceq '--- log file has wrapped ---') {
            throw [IO.IOException]::new('WinGet log rotated during the invocation.')
        }
        if ($channel -cne 'CLI') { continue }
        if ($text.StartsWith('Starting: ',[StringComparison]::Ordinal)) {
            $pending = $null
            if ($text -cnotmatch '\AStarting: ''(?<exe>[^'']+)'' with arguments ''-xf "(?<archive>[^"]+)" -C "(?<dest>[^"]+)"''\z') { continue }
            $exe,$archive,$dest = $Matches.exe,$Matches.archive,$Matches.dest
            if ($exe -ine $Tar -or $archive -notmatch '\A[A-Za-z]:[\\/]') { continue }
            $version = $null
            if ($archive -match '[\\/]Microsoft\.Azure\.AZCopy\.10\.(?<version>[0-9][A-Za-z0-9._+~-]{0,79})[\\/]') { $version = $Matches.version }
            if (!$version -or $dest -ine (Join-Path ([IO.Path]::GetDirectoryName($archive)) 'extracted')) { continue }
            $starts++
            $pending = $at
            $native = @{extractor='tar.exe'; version=$version; result='launch-observed'; startedUtc=$at.UtcDateTime.ToString('o')}
        } elseif ($pending -and $at -ge $pending) {
            if ($text -ceq 'Successfully extracted archive') {
                $native.result = 'extracted'
            } elseif ($text -cmatch '\AFailed to extract archive with exit code ([0-9]{1,10})\z') {
                $native.result = 'failed'
                $native.exitCode = [long]$Matches[1]
            } elseif ($text -cmatch '\A(?:Terminating context:|Failed to extract archive)') {
                $pending = $null
                continue
            } else { continue }
            $native.endedUtc = $at.UtcDateTime.ToString('o')
            $pending = $null
        }
    }
    @{starts=$starts; native=$native}
}

function Get-ArcBoxAzCopyLogRoots {
    $roots = @([IO.Path]::GetTempPath(), (Join-Path $env:SystemRoot 'SystemTemp'), (Join-Path $env:SystemRoot 'Temp')) |
        ForEach-Object { Join-Path $_ 'WinGet\defaultState' }
    $local = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    if ($local) { $roots += Join-Path $local 'Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\DiagOutputDir' }
    $roots | Sort-Object -Unique
}

function Get-ArcBoxAzCopyArchiveObservation {
    param([datetimeoffset]$From,[datetimeoffset]$To)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
    $trusted = @('S-1-5-18','S-1-5-32-544')
    $write = [Security.AccessControl.FileSystemRights]'WriteData, AppendData, Delete, ChangePermissions, TakeOwnership'
    $sid = [Security.Principal.SecurityIdentifier]
    $starts = $read = 0
    $native = $null
    foreach ($root in (Get-ArcBoxAzCopyLogRoots)) {
        if ($root -notmatch '\A[A-Za-z]:\\' -or $clock.ElapsedMilliseconds -gt 2000) { return @{state='source-limited'; filesRead=$read} }
        try { $directory = Get-Item -LiteralPath $root -ErrorAction Stop }
        catch [System.Management.Automation.ItemNotFoundException] { continue }
        if ($directory -isnot [IO.DirectoryInfo]) { return @{state='source-limited'; filesRead=$read} }
        for ($parent = $directory; $parent; $parent = $parent.Parent) {
            if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { return @{state='source-limited'; filesRead=$read} }
        }
        $files = @(Get-ChildItem -LiteralPath $root -File -Filter 'WinGet*.log' -ErrorAction Stop | Where-Object {
            ($_.LastWriteTimeUtc -ge $From.UtcDateTime -or $_.CreationTimeUtc -ge $From.UtcDateTime) -and
                $_.Name -match '\AWinGet(?:COM)?-[0-9][0-9.-]{7,46}\.log\z'
        } | Select-Object -First 9)
        if ($read + $files.Count -gt 8) { return @{state='source-limited'; filesRead=$read} }
        foreach ($file in $files) {
            if ($clock.ElapsedMilliseconds -gt 2000 -or $file.Length -gt 3MB -or
                $file.Attributes -band [IO.FileAttributes]::ReparsePoint) { return @{state='source-limited'; filesRead=$read} }
            $acl = Get-Acl -LiteralPath $file.FullName -ErrorAction Stop
            if ($acl.GetOwner($sid).Value -notin $trusted -or @($acl.GetAccessRules($true,$true,$sid) | Where-Object {
                $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band $write) -and $_.IdentityReference.Value -notin $trusted
            }).Count) { return @{state='source-limited'; filesRead=$read} }
            $reader = [IO.StreamReader]::new($file.Open('Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)),[Text.UTF8Encoding]::new($false,$true))
            try { $observed = Read-ArcBoxAzCopyArchiveTrace $reader $tar $From $To $clock }
            finally { $reader.Dispose() }
            $read++
            $starts += $observed.starts
            if ($observed.native) {
                $native = $observed.native
                $native.family = if ($file.Name -match '\AWinGetCOM-') { 'WinGetCOM' } else { 'WinGet' }
            }
        }
    }
    if ($starts -gt 1) { return @{state='ambiguous'; filesRead=$read} }
    if ($starts -ne 1 -or !$native) { return @{state='not-observed'; filesRead=$read} }
    $native.state = 'observed'
    $native.filesRead = $read
    $native
}

function Install-ArcBoxMachinePackage {
    param([string]$Id)
    Invoke-ArcBoxOperation packages 'Prepare machine software' $Id -DetailedOnly -Optional:($Id -cin $script:ArcBoxOptionalPackages) -Command {
        $operationId = $op.operationId
        $status = 'failed'
        $presence = 'unknown'
        $current = $null
        $phase = 'inventory-before'
        $result = $null
        try {
            $before = Get-ArcBoxWinGetPackage $Id
            if ($before -and !$before.IsUpdateAvailable) {
                $current = $before
                $status = 'already-present'
                $presence = 'installed'
            } else {
                $options = @{
                    Id=$Id; Source='winget'; MatchOption='EqualsCaseInsensitive'; Mode='Silent'
                    Scope='SystemOrUnknown'; ErrorAction='Stop'
                }
                if ($Id -eq 'Microsoft.VisualStudioCode') { $options.Scope = 'System' }
                $commandName = if ($before) { 'Update-WinGetPackage' } else { 'Install-WinGetPackage' }
                $phase = if ($before) { 'update' } else { 'install' }
                if ($Id -ceq 'Microsoft.Azure.AZCopy.10') {
                    $invokedAt = [datetimeoffset]::UtcNow
                    try { $result = Invoke-ArcBoxWinGetById $commandName $options }
                    finally {
                        # The native file can rotate; collect only the original command's window, before the next WinGet call.
                        $returnedAt = [datetimeoffset]::UtcNow
                        $native = @{state='source-limited'}
                        try { $native = Get-ArcBoxAzCopyArchiveObservation $invokedAt $returnedAt }
                        catch { Write-Warning 'AzCopy native observation was limited.' -WarningAction Continue }
                        $detail = @{
                            action='azcopy-archive-evidence'; package=$Id; operationId=$operationId; invocation=$commandName
                            invokedUtc=$invokedAt.UtcDateTime.ToString('o'); returnedUtc=$returnedAt.UtcDateTime.ToString('o'); native=$native
                        }
                        try {
                            $metadata = Get-ArcBoxWinGetFailureDetail $phase $result
                            foreach ($key in 'winGetStatus','installerErrorCode','extendedHResult','rebootRequired') {
                                if ($metadata.ContainsKey($key)) { $detail[$key] = $metadata[$key] }
                            }
                        } catch { Write-Warning 'AzCopy result metadata was unavailable.' -WarningAction Continue }
                        try {
                            Write-ArcBoxJournal packages INFO 'Original AzCopy archive observation.' `
                                -Owner 'ArcBoxPostReboot.ps1' -DetailedOnly -Detail $detail
                        } catch { Write-Warning 'AzCopy native observation could not be journaled.' -WarningAction Continue }
                    }
                } else {
                    $result = Invoke-ArcBoxWinGetById $commandName $options
                }
                if ($result.RebootRequired -or $result.InstallerErrorCode -in 1641,3010) {
                    Stop-ArcBoxHostStep machine-reboot-required "WinGet reported a restart for $Id."
                }
                if (!$result -or $result.Status -ne 'Ok') {
                    Stop-ArcBoxHostStep winget-setup "WinGet failed for $Id ($($result.Status), $($result.InstallerErrorCode))."
                }
                $phase = 'inventory-after'
                $current = Get-ArcBoxWinGetPackage $Id
                if (!$current) {
                    $presence = 'absent'
                    Stop-ArcBoxHostStep winget-setup "$Id was not found after WinGet completed."
                }
                $presence = 'installed'
                $status = if (!$before) { 'installed' }
                    elseif ($current.IsUpdateAvailable -eq $false) { 'updated' }
                    else { 'unknown' }
            }
        } finally {
            try {
                if ($presence -eq 'unknown') {
                    try {
                        $current = Get-ArcBoxWinGetPackage $Id
                        $presence = if ($current) { 'installed' } else { 'absent' }
                    } catch { $presence = 'unknown' }
                }
                $diagnostics = $null
                if ($status -eq 'failed') {
                    try { $diagnostics = Get-ArcBoxWinGetFailureDetail $phase $result }
                    catch { $diagnostics = @{failurePhase=$phase} }
                }
                Write-ArcBoxToolInventory $Id $operationId $presence $status $current $diagnostics
            } catch { Write-Warning "Software inventory unavailable for $Id." }
        }
        if ($Id -eq 'PuTTY.PuTTY') {
            Set-ArcBoxDesktopToolShortcut 'PuTTY' (Join-Path $env:ProgramFiles 'PuTTY\putty.exe')
        } elseif ($Id -eq 'Microsoft.WindowsTerminal') {
            $app = Get-AppxPackage -AllUsers -Name Microsoft.WindowsTerminal -ErrorAction Stop |
                Where-Object { !$_.IsFramework -and $_.InstallLocation } | Select-Object -First 1
            if (!$app) { Stop-ArcBoxHostStep winget-setup 'Windows Terminal package was not provisioned.' }
            Set-ArcBoxDesktopToolShortcut 'Windows Terminal' (Join-Path $app.InstallLocation 'WindowsTerminal.exe')
        }
    }
}

function Install-ArcBoxMachinePackages {
    Initialize-ArcBoxWinGet
    foreach ($id in ($script:ArcBoxRequiredPackages + $script:ArcBoxOptionalPackages)) {
        Install-ArcBoxMachinePackage -Id $id
    }
}

function Set-ArcBoxDesktopToolShortcut {
    param([string]$Display,[string]$Expected)
    if (-not (Test-Path -LiteralPath $Expected -PathType Leaf -ErrorAction Stop)) {
        Stop-ArcBoxHostStep winget-setup "Executable unavailable for the $Display shortcut."
    }
    $programs = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)
    if (-not $programs -or -not (Test-Path -LiteralPath $programs -PathType Container)) {
        Stop-ArcBoxHostStep winget-setup 'The shared Start menu could not be located.'
    }
    $shortcut = Join-Path $programs "ArcBox - $Display.lnk"
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($shortcut)
    if (-not (Test-Path -LiteralPath $shortcut)) {
        $link.TargetPath = $Expected
        $link.WorkingDirectory = Split-Path -Parent $Expected
        $link.Save()
    }
    $observed = $shell.CreateShortcut($shortcut)
    if (-not (Test-Path -LiteralPath $shortcut -PathType Leaf) -or $observed.TargetPath -ine $Expected -or $observed.Arguments) {
        Stop-ArcBoxHostStep winget-setup "Shared Start menu shortcut for $Display did not verify."
    }
}

function Set-ArcBoxHyperVHost {
    if ((Get-Service -Name vmms).Status -ne 'Running') { Stop-ArcBoxHostStep dsc-config 'Hyper-V service is not running.' }
    if (-not (Get-VMHost).EnableEnhancedSessionMode) { Set-VMHost -EnableEnhancedSessionMode $true }
    $switch = Get-VMSwitch -Name 'InternalNATSwitch' -ErrorAction SilentlyContinue
    if (-not $switch) { $switch = New-VMSwitch -Name 'InternalNATSwitch' -SwitchType Internal }
    if ($switch.SwitchType -ne 'Internal') { Stop-ArcBoxHostStep dsc-config 'Existing switch is not internal.' }
    $alias = 'vEthernet (InternalNATSwitch)'
    $ips = @(Get-NetIPAddress -InterfaceAlias $alias -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object IPAddress -NotLike '169.254.*')
    if ($ips.Count -eq 0) { New-NetIPAddress -InterfaceAlias $alias -IPAddress '10.10.1.1' -PrefixLength 24 | Out-Null }
    elseif ($ips.Count -ne 1 -or $ips[0].IPAddress -ne '10.10.1.1' -or $ips[0].PrefixLength -ne 24) {
        Stop-ArcBoxHostStep dsc-config 'Existing switch IPv4 configuration differs from the workshop.'
    }
    if (-not (Get-VMHost).EnableEnhancedSessionMode -or
        -not (Get-NetIPAddress -InterfaceAlias $alias -IPAddress '10.10.1.1' -PrefixLength 24 -ErrorAction Stop)) {
        Stop-ArcBoxHostStep dsc-config 'Hyper-V host configuration did not converge.'
    }
    Write-ArcBoxJournal 'Hyper-V configuration' INFO 'ArcBox-Client: enhanced sessions, internal lab switch and host IPv4 configuration verified.' `
        -Owner 'ArcBox.Machine.ps1' -DetailedOnly -Durable
}

function Initialize-ArcBoxGuests {
    param([string]$Root)
    # Keep the six image, memory, CPU and secure-boot settings of the nested-VM DSC.
    $layout = [ordered]@{
        'ArcBox-Win2K25' = @(4, 8GB, $true)
        'ArcBox-Win2K22' = @(1, 8GB, $true)
        'ArcBox-SQL' = @(2, 8GB, $true)
        'ArcBox-Ubuntu-01' = @(1, 4GB, $false)
        'ArcBox-Ubuntu-02' = @(1, 2GB, $false)
        'ArcBox-Proxy' = @(1, 2GB, $false)
    }
    if (@(Get-VM | Where-Object { $_.Name -notin $layout.Keys }).Count) {
        Stop-ArcBoxHostStep dsc-config 'An unrelated VM exists on the workshop host.'
    }
    foreach ($name in $layout.Keys) {
        $cpu, $memory, $secureBoot = $layout[$name]
        $path = Join-Path $Root "VBD-$name.vhdx"
        $vm = Get-VM -Name $name -ErrorAction SilentlyContinue
        $newGuest = !$vm
        if ($newGuest) {
            $vm = Invoke-ArcBoxOperation servers 'Create guest VM' $name -Command {
                New-VM -Name $name -Path $Root -VHDPath $path -Generation 2 `
                    -MemoryStartupBytes $memory -SwitchName 'InternalNATSwitch' -ErrorAction Stop
            }
            # Isolate the new guest before enabling automatic startup. Never alter an unverified existing VM.
            Add-VMNetworkAdapterAcl -VMName $name -RemoteIPAddress '169.254.169.254/32' -Direction Outbound -Action Deny -ErrorAction Stop
        }
        $acl = @(Get-VMNetworkAdapterAcl -VMName $name -ErrorAction Stop | Where-Object {
            [string]$_.Direction -eq 'Outbound' -and [string]$_.Action -eq 'Deny' -and
            [string]$_.RemoteAddress -in '169.254.169.254','169.254.169.254/32'
        })
        if ($acl.Count -ne 1) { throw "Missing IMDS isolation before starting $name." }
        if ($newGuest) {
            Set-VM -VM $vm -ProcessorCount $cpu -StaticMemory `
                -AutomaticStartAction Start -AutomaticStopAction ShutDown
            Set-VMFirmware -VM $vm -EnableSecureBoot $(if ($secureBoot) { 'On' } else { 'Off' })
            Get-VMIntegrationService -VM $vm -Name 'Guest Service Interface' | Enable-VMIntegrationService
        }
        $vm = Get-VM -Name $name
        $drives = @($vm | Get-VMHardDiskDrive)
        $adapters = @($vm | Get-VMNetworkAdapter)
        if ($vm.Generation -ne 2 -or $drives.Count -ne 1 -or $drives[0].Path -ine $path -or
            $adapters.Count -ne 1 -or $adapters[0].SwitchName -ne 'InternalNATSwitch' -or
            $vm.ProcessorCount -ne $cpu -or $vm.MemoryStartup -ne $memory -or $vm.DynamicMemoryEnabled -or
            $vm.AutomaticStartAction -ne 'Start' -or $vm.AutomaticStopAction -ne 'ShutDown' -or
            [string](Get-VMFirmware -VM $vm).SecureBoot -ne $(if ($secureBoot) { 'On' } else { 'Off' }) -or
            -not (Get-VMIntegrationService -VM $vm -Name 'Guest Service Interface').Enabled) {
            Stop-ArcBoxHostStep dsc-config "Unexpected configuration for $name; preserve its state."
        }
        Write-ArcBoxJournal 'Nested guest setup' INFO "${name}: generation, CPU, memory, disk, switch, secure boot and guest file integration verified. Guest readiness is a separate check." `
            -Owner 'ArcBox.Machine.ps1' -DetailedOnly -Durable
    }
}
