param(
    [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{32}\z')][string]$Attempt,
    [ValidateSet('sample','assessment-start','assessment-end','lab-start','lab-end')][string]$Action = 'sample'
)

$ErrorActionPreference = 'Stop'
$run = [Environment]::GetEnvironmentVariable('ArcBoxRunId', 'Machine')
if ($run -cnotmatch '\A[a-f0-9]{32}\z' -or
    $Attempt -cne [Environment]::GetEnvironmentVariable('ArcBoxAttemptId', 'Machine') -or
    $PSScriptRoot -ine "$env:ProgramFiles\ArcBoxPerf\$Attempt") {
    throw 'Performance collection must use the current attempt in its protected installation directory.'
}
. (Join-Path $PSScriptRoot 'ArcBox.Host.ps1')
# Reuse the same Win32_OperatingSystem read as Get-ArcBoxBootTime.
$os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
$boot = $os.LastBootUpTime.ToUniversalTime().ToString('o')
$release = ([Environment]::GetEnvironmentVariable('templateBaseUrl','Machine') -split '/')[5]
Start-ArcBoxJournal -ScriptName 'Measure-ArcBoxHost.ps1' -Boot $boot -Release $release
$deadline = [datetimeoffset]::ParseExact(
    [IO.File]::ReadAllText("$PSScriptRoot\deadline.txt"), 'o', [Globalization.CultureInfo]::InvariantCulture)
if ([datetimeoffset]::UtcNow -ge $deadline) {
    if ($Action -eq 'sample') {
        Write-ArcBoxJournal performance INFO 'Sampler skipped: this attempt window already expired.'
        return
    }
    throw 'This attempt''s sampling window has expired.'
}

if ($Action -ne 'sample') {
    $sample = Get-Item -LiteralPath "$PSScriptRoot\samples.jsonl" -ErrorAction Stop
    if (([datetime]::UtcNow - $sample.LastWriteTimeUtc).TotalSeconds -gt 15) {
        throw 'No recent samples; do not mark this action as measured.'
    }
    $stream = [IO.File]::Open("$PSScriptRoot\$Action.json", 'CreateNew', 'Write', 'None')
    try {
        $row = @{v=1; run=$run; attempt=$Attempt; at=[datetime]::UtcNow.ToString('o'); marker=$Action}
        $bytes = [Text.Encoding]::ASCII.GetBytes(($row | ConvertTo-Json -Compress))
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
    Write-ArcBoxJournal performance INFO "Performance marker $Action recorded; see the protected sample data."
    return
}

$hostCounters = [ordered]@{
    cpuPct = @('Processor','% Processor Time','_Total')
    hypervPct = @('Hyper-V Hypervisor Logical Processor','% Total Run Time','_Total')
    availableMiB = @('Memory','Available MBytes','')
    committedBytes = @('Memory','Committed Bytes','')
    commitLimitBytes = @('Memory','Commit Limit','')
    pageReadsPerSec = @('Memory','Page Reads/sec','')
    pagesInPerSec = @('Memory','Pages Input/sec','')
    pageFilePct = @('Paging File','% Usage','_Total')
    cQueueLength = @('LogicalDisk','Current Disk Queue Length','C:')
    cReadsPerSec = @('LogicalDisk','Disk Reads/sec','C:')
    cWritesPerSec = @('LogicalDisk','Disk Writes/sec','C:')
    cReadBytesPerSec = @('LogicalDisk','Disk Read Bytes/sec','C:')
    cWriteBytesPerSec = @('LogicalDisk','Disk Write Bytes/sec','C:')
    cReadMs = @('LogicalDisk','Avg. Disk sec/Read','C:')
    cWriteMs = @('LogicalDisk','Avg. Disk sec/Write','C:')
}
$diskCounters = [ordered]@{
    fQueueLength = @('LogicalDisk','Current Disk Queue Length','F:')
    fReadsPerSec = @('LogicalDisk','Disk Reads/sec','F:')
    fWritesPerSec = @('LogicalDisk','Disk Writes/sec','F:')
    fReadBytesPerSec = @('LogicalDisk','Disk Read Bytes/sec','F:')
    fWriteBytesPerSec = @('LogicalDisk','Disk Write Bytes/sec','F:')
    fReadMs = @('LogicalDisk','Avg. Disk sec/Read','F:')
    fWriteMs = @('LogicalDisk','Avg. Disk sec/Write','F:')
}

function Read-HostCounter($Key, $Spec, $OpenCounters) {
    try {
        if (-not $OpenCounters.ContainsKey($Key)) {
            # Prime rate counters rather than reporting warm-up values as observations.
            $OpenCounters[$Key] = [Diagnostics.PerformanceCounter]::new($Spec[0], $Spec[1], $Spec[2], $true)
            $null = $OpenCounters[$Key].NextValue()
            return $null
        }
        $value = $OpenCounters[$Key].NextValue()
        if ([double]::IsNaN($value) -or [double]::IsInfinity($value) -or $value -lt 0) { return $null }
        if ($Key -in 'cReadMs','cWriteMs','fReadMs','fWriteMs') { $value *= 1000 }
        [Math]::Round($value, 3)
    } catch [InvalidOperationException], [ComponentModel.Win32Exception], [UnauthorizedAccessException] {
        if ($OpenCounters.ContainsKey($Key)) {
            $OpenCounters[$Key].Dispose()
            $OpenCounters.Remove($Key)
        }
        return $null
    }
}

function Get-ArcBoxNetworkRate($Previous, $Current) {
    if (!$Previous -or !$Current -or $Previous.Adapter -cne $Current.Adapter -or
        $Current.Seconds -le $Previous.Seconds -or $Current.Rx -lt $Previous.Rx -or $Current.Tx -lt $Previous.Tx) {
        return
    }
    $seconds = $Current.Seconds - $Previous.Seconds
    if ($seconds -gt 7.5) { return }
    @{
        netRxBytesPerSec = [Math]::Round(($Current.Rx - $Previous.Rx) / $seconds, 3)
        netTxBytesPerSec = [Math]::Round(($Current.Tx - $Previous.Tx) / $seconds, 3)
    }
}

function Get-ArcBoxDefaultRouteIndex {
    $interfaces = @{}
    foreach ($config in (Get-NetIPInterface -AddressFamily IPv4 -ConnectionState Connected -ErrorAction Stop)) {
        $interfaces[[int]$config.InterfaceIndex] = [int]$config.InterfaceMetric
    }
    $paths = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -PolicyStore ActiveStore `
        -ErrorAction Stop | Where-Object { $interfaces.ContainsKey([int]$_.InterfaceIndex) } | ForEach-Object {
        @{ Index = [int]$_.InterfaceIndex; Metric = [int]$_.RouteMetric + $interfaces[[int]$_.InterfaceIndex] }
    } | Sort-Object { $_.Metric })
    if (!$paths.Count) { return }
    $indices = @($paths | Where-Object { $_.Metric -eq $paths[0].Metric } | ForEach-Object { $_.Index } | Select-Object -Unique)
    if ($indices.Count -eq 1) { $indices[0] }
}

function Find-ArcBoxDefaultRouteAdapter {
    $index = Get-ArcBoxDefaultRouteIndex
    if ($null -eq $index) { return }
    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($adapter.OperationalStatus -ne 'Up' -or $adapter.NetworkInterfaceType -eq 'Loopback' -or
            !$adapter.Supports([Net.NetworkInformation.NetworkInterfaceComponent]::IPv4)) { continue }
        if ($adapter.GetIPProperties().GetIPv4Properties().Index -eq $index) { $adapter; return }
    }
}

$output = "$PSScriptRoot\samples.jsonl"
$openCounters = @{}
$clock = [Diagnostics.Stopwatch]::StartNew()
$samples = 0
$netPrevious = $netAdapter = $null
$networkRefreshAt = 0
$netSeries = 0
$networkNotice = $false
$labNicName = 'vEthernet (InternalNATSwitch)'
$labNicPrevious = $labNic = $null
$labNicRefreshAt = 0
$labNetSeries = 0
$labNicNotice = $guestMemoryNotice = $false
$guestMemoryObserved = $false
$guestNames = @('ArcBox-Win2K25','ArcBox-Win2K22','ArcBox-SQL','ArcBox-Ubuntu-01','ArcBox-Ubuntu-02','ArcBox-Proxy')
$guestSampleAt = 0
$physicalRamBytes = $null
$logicalCpu = $null
try {
    $computer = Get-CimInstance Win32_ComputerSystem -Property TotalPhysicalMemory,NumberOfLogicalProcessors -ErrorAction Stop
    $capacity = $computer.TotalPhysicalMemory
    if ($computer.NumberOfLogicalProcessors -gt 0) { $logicalCpu = [int]$computer.NumberOfLogicalProcessors }
    if ($capacity -gt 0) { $physicalRamBytes = [long]$capacity }
} catch {
    Write-ArcBoxJournal performance WARNING 'Host RAM capacity is unavailable; retain the memory measurements without a percentage.'
}
Write-ArcBoxJournal performance INFO 'Host sampler started on this boot; counters are kept in the protected samples file.'
try {
    for ($tick = 0; [datetimeoffset]::UtcNow -lt $deadline; $tick++) {
        if ($Attempt -cne [Environment]::GetEnvironmentVariable('ArcBoxAttemptId', 'Machine')) { break }
        $row = [ordered]@{v=1; run=$run; attempt=$Attempt; release=$release; boot=$boot; at=[datetime]::UtcNow.ToString('o')}
        foreach ($key in $hostCounters.Keys) { $row[$key] = Read-HostCounter $key $hostCounters[$key] $openCounters }
        if ($row.cReadsPerSec -eq 0) { $row.cReadMs = $null }
        if ($row.cWritesPerSec -eq 0) { $row.cWriteMs = $null }
        $row.physicalRamBytes = $physicalRamBytes
        # A compact inventory on the first sample of each boot, never a deployment check.
        if ($tick -eq 0) {
            $row.host = @{osEdition=[string]$os.Caption; osBuild=[string]$os.BuildNumber; vCpu=$logicalCpu}
            try {
                $ubr = [Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion', 'UBR', $null)
                if ($ubr -is [int] -and $ubr -ge 0 -and $os.BuildNumber) { $row.host.osBuild = "$($os.BuildNumber).$ubr" }
            } catch { Write-Verbose 'Windows update build revision unavailable.' }
        }
        $row.netRxBytesPerSec = $null
        $row.netTxBytesPerSec = $null
        $row.netSeries = $null
        $row.labNatRxBytesPerSec = $null
        $row.labNatTxBytesPerSec = $null
        $row.labNatSeries = $null
        if ($clock.Elapsed.TotalSeconds -ge $guestSampleAt) {
            # Keep slower Hyper-V inventory out of most five-second counter ticks.
            $guestSampleAt = $clock.Elapsed.TotalSeconds + 15
            $row.guestMemoryAssignedBytes = $null
            try {
                # An absent service before Hyper-V installation is normal. Access failures still surface.
                $vmms = Get-Service -Name vmms -ErrorAction Stop
                if ($vmms -and $vmms.Status -eq 'Running') {
                    $memory = [ordered]@{}
                    foreach ($guest in (Get-VM -ErrorAction Stop | Where-Object Name -in $guestNames)) {
                        if ($guest.State -eq 'Running' -and $guest.MemoryAssigned -gt 0) {
                            $memory[$guest.Name] = [long]$guest.MemoryAssigned
                        }
                    }
                    $row.guestMemoryAssignedBytes = $memory
                    if ($memory.Count -gt 0 -and !$guestMemoryObserved) {
                        $guestMemoryObserved = $true
                        Write-ArcBoxJournal performance INFO 'First assigned memory sample for running lab guests on this boot.' -Detail @{outcome='observed'; guestCount=$memory.Count} -DetailedOnly
                    }
                }
            } catch {
                if (!$guestMemoryNotice -and $_.FullyQualifiedErrorId -notlike 'NoServiceFoundForGivenName*') {
                    Write-ArcBoxJournal performance WARNING 'Hyper-V guest memory inventory was unavailable; no assigned values were recorded.'
                    $guestMemoryNotice = $true
                }
            }
        }
        try {
            if ($clock.Elapsed.TotalSeconds -ge $networkRefreshAt) {
                $networkRefreshAt = $clock.Elapsed.TotalSeconds + 30
                $netAdapter = Find-ArcBoxDefaultRouteAdapter
            }
            try {
                if ($clock.Elapsed.TotalSeconds -ge $labNicRefreshAt) {
                    $labNicRefreshAt = $clock.Elapsed.TotalSeconds + 30
                    $labNic = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
                        Where-Object Name -eq $labNicName | Select-Object -First 1
                }
                if ($labNic -and $labNic.OperationalStatus -eq 'Up') {
                    $stats = $labNic.GetIPStatistics()
                    $current = @{Adapter=$labNic.Id; Seconds=$clock.Elapsed.TotalSeconds
                        Rx=$stats.BytesReceived; Tx=$stats.BytesSent}
                    $rates = Get-ArcBoxNetworkRate $labNicPrevious $current
                    if ($rates) {
                        $row.labNatRxBytesPerSec = $rates.netRxBytesPerSec
                        $row.labNatTxBytesPerSec = $rates.netTxBytesPerSec
                        $row.labNatSeries = $labNetSeries
                    } else { $labNetSeries++ }
                    $labNicPrevious = $current
                } else { $labNicPrevious = $null }
            } catch {
                $labNic = $labNicPrevious = $null
                if (!$labNicNotice) {
                    Write-ArcBoxJournal performance WARNING 'Lab NAT host-interface counters were unavailable; no network rate was recorded.'
                    $labNicNotice = $true
                }
            }
            if ($netAdapter -and $netAdapter.OperationalStatus -eq 'Up') {
                $stats = $netAdapter.GetIPStatistics()
                $current = @{ Adapter=$netAdapter.Id; Seconds=$clock.Elapsed.TotalSeconds
                    Rx=$stats.BytesReceived; Tx=$stats.BytesSent }
                $rates = Get-ArcBoxNetworkRate $netPrevious $current
                if (!$rates) { $netSeries++ }
                else {
                    $row.netRxBytesPerSec = $rates.netRxBytesPerSec
                    $row.netTxBytesPerSec = $rates.netTxBytesPerSec
                    $row.netSeries = $netSeries
                }
                $netPrevious = $current
            } else {
                $netPrevious = $null
            }
        } catch {
            $netAdapter = $netPrevious = $null
            if (!$networkNotice) {
                Write-ArcBoxJournal performance WARNING 'Host uplink counters are temporarily unavailable; no network rate was recorded.'
                $networkNotice = $true
            }
        }
        if ([IO.File]::Exists("$PSScriptRoot\disk-ready.txt")) {
            foreach ($key in $diskCounters.Keys) { $row[$key] = Read-HostCounter $key $diskCounters[$key] $openCounters }
            if ($row.fReadsPerSec -eq 0) { $row.fReadMs = $null }
            if ($row.fWritesPerSec -eq 0) { $row.fWriteMs = $null }
        }
        # The snapshot reader rejects the entire file above 8 MiB. Never append a partial record.
        $line = ($row | ConvertTo-Json -Compress) + [Environment]::NewLine
        if ([IO.File]::Exists($output) -and ([IO.FileInfo]::new($output).Length + [Text.Encoding]::UTF8.GetByteCount($line)) -gt 8MB) { break }
        [IO.File]::AppendAllText($output, $line)
        $samples++
        $tick = [Math]::Max($tick, [Math]::Floor($clock.Elapsed.TotalSeconds / 5))
        $wait = [int]([Math]::Max(1, (5000 * ($tick + 1)) - $clock.ElapsedMilliseconds))
        Start-Sleep -Milliseconds $wait
    }
    Write-ArcBoxJournal performance INFO "Host sampler ended this boot with $samples rows written; counter coverage must be checked independently." `
        -ElapsedMs $clock.ElapsedMilliseconds -Detail @{rows=$samples}
} catch {
    Write-ArcBoxJournal performance WARNING 'Host sampler stopped; provisioning is independent. Check the sampler record and partial samples.' `
        -ElapsedMs $clock.ElapsedMilliseconds -Failure $_ -Operation 'Read or record host counters' -Detail @{rows=$samples}
    throw
} finally {
    foreach ($counter in $openCounters.Values) { $counter.Dispose() }
}
