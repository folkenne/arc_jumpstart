#requires -Version 7.0
param()

function Get-ArcBoxDeliveryCatalog {
    foreach ($row in @(
        'provisioning|ArcBox-Client|required|01|Normal SYSTEM provisioning completed|ArcBoxPostReboot and post-reboot.ok|Inspect the first failed worker phase.',
        'rdp-local|ArcBox-Client|required|01|RDP enabled with NLA and its own listener on 3389|Terminal Server configuration, TermService and TCP listener|Inspect local RDP policy and TermService; do not open an NSG.',
        'client-tools|ArcBox-Client|required|01,02,04,10,11,13|Core PowerShell, VS Code, Azure CLI, Hyper-V console and SSH/SCP tools installed|Provisioned machine paths|Verify the required machine tools and Hyper-V installation.',
        'guest-vms|Hyper-V|required|01,02,03,04,05,06,07,09,10,11,12,13,14,15,16,17|All six intended nested VMs running|Bound Hyper-V inventory observed by the factory worker|Inspect guest power and disk/boot diagnostics.',
        'linux-access|Ubuntu-01,Ubuntu-02,Proxy|required|02,11|Distinct leases and a command over each existing pinned SSH session|Hyper-V leases and provisioning SSH sessions|Inspect the guest switch, lease and SSH host-key proof.',
        'proxy|ArcBox-Proxy|required|02|Squid allows the baseline ARM CONNECT and denies an unlisted test destination|Pinned proxy SSH session and bounded host curl CONNECT checks|Inspect the Squid service and baseline ACL; do not add exercise URLs.',
        'arc-connected|Win2K25,Ubuntu-01|required|02,03,04,05,06,07,09,10,11,12|Both designated machines observed Connected in this run|Attempt-bound Azure Arc inventory already verified by the worker|Inspect the two registration operations and Azure inventory.',
        'onboarding-boundary|Win2K22,Ubuntu-02,ArcBox-SQL|required|02,12,13|Exercise targets have no local Arc registration|Agent readback over existing SSH and PowerShell Direct|Compare guest registration with the intended initial profile; do not disconnect or enroll.',
        'sql-engine|ArcBox-SQL|required|12,13,14,15,16,17|Selected SQL edition can read the expected sample row|PowerShell Direct, integrated SQL connection on the local engine|Inspect MSSQLSERVER, selected image and AdventureWorksLT2022.',
        'sql-client|ArcBox-SQL|required|12,13,14,15,16|SSMS installed in the SQL VM|Program Files application paths on the SQL VM|Inspect the SQL image; no interactive outcome is inferred.',
        'sql-helpers|ArcBox-SQL|required|13,16|Offline extension helper staged and the two SQL exercise files verified|Pinned copy and digest readback in ArcServersLogonScript|Inspect missing helper or failed copy; do not run the exercise script.',
        'workspace|Azure Monitor|required|05,06,15,16|Configured workspace resolved and workbook deployment completed|Bound workbook operation and workbook.ok|Inspect MonitorWorkbookLogonScript.log and the named ARM operation.',
        'telemetry|Azure Monitor|warning|05,06,15,16|Ingestion and optional extension completion are distinct from dispatch|Asynchronous extension requests; no end-to-end ingestion assertion|Inspect extension status and recent data on the intended sources.',
        'esu-legacy|Windows 2012/R2|warning|08|ESU needs a legacy target outside the selected ITPro profile|Deployed guest profile contains Win2K22 and Win2K25 instead|Qualify a separately scoped legacy target if Lab 08 is assigned.',
        'external-student|Student routes and desktop|informational|01,02,11,12,13,16|External RDP, interactive VMConnect/SSMS and student identity are not exercised here|Factory checks only; separate student-path evidence|Use a separately authorized representative student route.'
    )) {
        $id,$target,$impact,$labs,$objective,$source,$next = $row.Split('|')
        [ordered]@{id=$id; target=$target; impact=$impact; exercises=@($labs.Split(',')); objective=$objective;
            source=$source; diagnosticAction=$next}
    }
}

function New-ArcBoxDeliveryObservation([ValidateSet('passed','failed','not_verified','not_tested')][string]$Status,
    [ValidatePattern('\A[a-z][a-z0-9-]{1,63}\z')][string]$Code) {
    [ordered]@{status=$Status; code=$Code; observedUtc=[datetime]::UtcNow.ToString('o')}
}

function New-ArcBoxDeliveryReport($Binding, [hashtable]$Facts, [ValidateSet('succeeded','failed')][string]$Provisioning,
    [switch]$Recovered) {
    if ($Binding.runId -cnotmatch '\A[a-f0-9]{32}\z' -or $Binding.attemptId -cnotmatch '\A[a-f0-9]{32}\z' -or
        $Binding.release -cnotmatch '\A[a-f0-9]{40}\z' -or $Binding.workerInstance -cnotmatch '\A[a-f0-9]{32}\z' -or
        $Binding.bootUtc -cnotmatch 'Z\z' -or [datetimeoffset]$Binding.bootUtc -gt [datetimeoffset]::UtcNow) {
        throw 'Lab delivery report does not match a valid attempt and boot.'
    }
    $Facts.provisioning = if ($Provisioning -ceq 'succeeded') {
        New-ArcBoxDeliveryObservation passed $(if ($Recovered) {'technical-completion-proof-verified'} else {'worker-completed'})
    }
        else { New-ArcBoxDeliveryObservation failed worker-failed }
    $checks = @(foreach ($spec in Get-ArcBoxDeliveryCatalog) {
        $fact = switch ($spec.id) {
            'external-student' { New-ArcBoxDeliveryObservation not_tested student-path-not-tested }
            'telemetry' { New-ArcBoxDeliveryObservation not_verified ingestion-not-observed }
            'esu-legacy' { New-ArcBoxDeliveryObservation not_tested legacy-target-outside-profile }
            default {
                if ($Facts.ContainsKey($spec.id)) { $Facts[$spec.id] }
                else { New-ArcBoxDeliveryObservation not_verified no-observation }
            }
        }
        $check = [ordered]@{}
        foreach ($key in $spec.Keys) { $check[$key] = $spec[$key] }
        foreach ($key in $fact.Keys) { $check[$key] = $fact[$key] }
        $check
    })
    $blockers = @($checks | Where-Object { $_.impact -ceq 'required' -and $_.status -cne 'passed' } | ForEach-Object { $_.id })
    [ordered]@{schemaVersion=1; kind='arcbox-lab-delivery'; profile='itpro-factory-v1';
        runId=$Binding.runId; attemptId=$Binding.attemptId; release=$Binding.release; workerInstance=$Binding.workerInstance;
        bootUtc=$Binding.bootUtc; completedUtc=[datetime]::UtcNow.ToString('o');
        provisioning=$Provisioning; verdict=$(if ($blockers.Count) {'blocked'} else {'delivered'});
        blockingChecks=$blockers; studentExperience='not_tested'; checks=$checks}
}

function Get-ArcBoxDeliveryClientFacts([hashtable]$Facts, [switch]$ColdRecovery) {
    try {
        $key = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -ErrorAction Stop
        $cfg = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -ErrorAction Stop
        $svc = Get-CimInstance Win32_Service -Filter "Name='TermService'" -OperationTimeoutSec 5 -ErrorAction Stop
        $listen = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object {
            $_.LocalPort -eq 3389 -and $_.OwningProcess -eq $svc.ProcessId
        })
        $configured = $key.fDenyTSConnections -eq 0 -and $cfg.PortNumber -eq 3389 -and $cfg.UserAuthentication -eq 1
        $Facts['rdp-local'] = if ($configured -and $svc.State -ceq 'Running' -and $listen.Count) {
            New-ArcBoxDeliveryObservation passed rdp-listener-and-nla
        } elseif ($configured -and $ColdRecovery) {
            New-ArcBoxDeliveryObservation not_verified rdp-listener-readback-unavailable
        } else { New-ArcBoxDeliveryObservation failed rdp-local-configuration-or-listener }
    } catch { $Facts['rdp-local'] = New-ArcBoxDeliveryObservation not_verified rdp-local-readback-unavailable }

    try {
        $paths = @(
            (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'),
            (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'),
            (Join-Path $env:ProgramFiles 'Microsoft VS Code\Code.exe'),
            (Join-Path $env:ProgramFiles 'Microsoft SDKs\Azure\CLI2\wbin\az.cmd'),
            (Join-Path $env:SystemRoot 'System32\vmconnect.exe'),
            (Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'),
            (Join-Path $env:SystemRoot 'System32\OpenSSH\scp.exe')
        )
        $Facts['client-tools'] = if (@($paths | Where-Object { !(Test-Path -LiteralPath $_ -PathType Leaf -ErrorAction Stop) }).Count) {
            New-ArcBoxDeliveryObservation failed client-tool-missing
        } else { New-ArcBoxDeliveryObservation passed client-tools-present }
    } catch { $Facts['client-tools'] = New-ArcBoxDeliveryObservation not_verified client-tool-readback-unavailable }
}

function Invoke-ArcBoxDeliveryGuestReadback([scriptblock]$Start, [int]$Timeout = 16) {
    $job = $null
    try {
        $job = & $Start
        if (!(Wait-Job -Job $job -Timeout $Timeout) -or $job.State -ne 'Completed') { return }
        $rows = @(Receive-Job -Job $job -ErrorAction Stop -WarningAction SilentlyContinue)
        if ($rows.Count -eq 1) { return $rows[0] }
    } catch { Write-Verbose 'Bounded guest readback unavailable; no result is inferred.' }
    finally { if ($job) { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } }
}

function Get-ArcBoxDeliveryLinuxState($Sessions, $Addresses) {
    $names = 'ArcBox-Ubuntu-01','ArcBox-Ubuntu-02','ArcBox-Proxy'
    $observed = @(foreach ($name in $names) { if ($Addresses[$name]) { $Addresses[$name] } })
    if ($observed.Count -ne 3) { return New-ArcBoxDeliveryObservation not_verified linux-lease-missing }
    if (@($observed | Sort-Object -Unique).Count -ne 3) { return New-ArcBoxDeliveryObservation failed linux-lease-duplicate }
    foreach ($name in $names) {
        if (!$Sessions[$name] -or (Invoke-ArcBoxDeliveryGuestReadback {
                Invoke-Command -Session $Sessions[$name] -AsJob -ErrorAction Stop -ScriptBlock { 'arcbox-ssh-ready' }
            }) -cne 'arcbox-ssh-ready') { return New-ArcBoxDeliveryObservation not_verified "ssh-unverified-$($name.ToLowerInvariant())" }
    }
    New-ArcBoxDeliveryObservation passed distinct-leases-and-ssh
}

function Test-ArcBoxDeliveryProxy($Session, [string]$Address, [switch]$ColdRecovery) {
    $ip = $null
    if (!$Session -or ![Net.IPAddress]::TryParse($Address,[ref]$ip) -or
        $ip.AddressFamily -ne 'InterNetwork' -or $ip.ToString() -cne $Address) {
        return New-ArcBoxDeliveryObservation not_verified proxy-binding-missing
    }
    $state = Invoke-ArcBoxDeliveryGuestReadback {
        Invoke-Command -Session $Session -AsJob -ErrorAction Stop -ScriptBlock {
            $PSNativeCommandUseErrorActionPreference = $false
            $x = @(systemctl show squid.service --property=LoadState,ActiveState --value 2>$null)
            if ($LASTEXITCODE -eq 0 -and $x -ccontains 'loaded') {
                foreach ($s in 'active','inactive','failed') { if ($x -ccontains $s) { return $s } }
            }
        }
    }
    if ($state -ceq 'inactive') {
        if ($ColdRecovery) { return New-ArcBoxDeliveryObservation not_verified proxy-service-unverified }
        return New-ArcBoxDeliveryObservation failed proxy-service-inactive
    }
    if ($state -ceq 'failed') { return New-ArcBoxDeliveryObservation failed proxy-service-failed }
    if ($state -cne 'active') { return New-ArcBoxDeliveryObservation not_verified proxy-service-unverified }
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (!(Test-Path -LiteralPath $curl -PathType Leaf)) { return New-ArcBoxDeliveryObservation not_verified proxy-curl-missing }
    $PSNativeCommandUseErrorActionPreference = $false
    $argsList = @('-q','--silent','--max-time','7','--noproxy','','--proxy',"http://${Address}:3128",
        '--output','NUL','--write-out','%{http_connect}')
    $allow = & $curl @argsList 'https://management.azure.com/' 2>$null
    $allowExit = $LASTEXITCODE
    $deny = & $curl @argsList 'https://example.invalid/' 2>$null
    if ($allowExit -eq 0 -and $allow -ceq '200' -and $deny -ceq '403') {
        return New-ArcBoxDeliveryObservation passed proxy-allow-and-deny
    }
    if ($ColdRecovery -and $allow -cne '403' -and $deny -cne '200') {
        return New-ArcBoxDeliveryObservation not_verified proxy-connect-readback-unavailable
    }
    New-ArcBoxDeliveryObservation failed proxy-connect-policy-failed
}

function Invoke-ArcBoxDeliveryProxyRepair([string]$Work, [scriptblock]$Probe, [scriptblock]$StartSquid) {
    $first = & $Probe
    if ($first.status -cne 'failed' -or $first.code -cne 'proxy-service-inactive') { return $first }
    $claim = Join-Path $Work 'lab-delivery-squid.claim'
    try { $handle = [IO.File]::Open($claim, 'CreateNew', 'Write', 'None') }
    catch [IO.IOException] {
        if (![IO.File]::Exists($claim)) { throw }
        $first['repair'] = [ordered]@{action='start-existing-squid'; initial=$first.code; initialObservedUtc=$first.observedUtc;
            outcome='already-claimed'; verifiedAfter=$false}
        return $first
    }
    $handle.Dispose()
    try { $outcome = & $StartSquid }
    catch { $outcome = 'uncertain' }
    if ($outcome -cnotin 'started','already-active','not-safe') { $outcome = 'uncertain' }
    # Neither a successful start command nor an uncertain reply is the functional result.
    $after = & $Probe
    $after['repair'] = [ordered]@{action='start-existing-squid'; initial=$first.code; initialObservedUtc=$first.observedUtc; outcome=$outcome;
        retest=$after.code; verifiedAfter=($after.status -ceq 'passed')}
    $after
}

function Start-ArcBoxDeliverySquid($Session) {
    Invoke-ArcBoxDeliveryGuestReadback {
        Invoke-Command -Session $Session -AsJob -ErrorAction Stop -ScriptBlock {
            $PSNativeCommandUseErrorActionPreference = $false
            $values = @(systemctl show squid.service --property=LoadState,ActiveState,UnitFileState --value 2>$null)
            if ($LASTEXITCODE -ne 0 -or $values -cnotcontains 'loaded') { return 'not-safe' }
            if ($values -ccontains 'active') { return 'already-active' }
            if ($values -cnotcontains 'inactive' -or $values -cnotcontains 'enabled') { return 'not-safe' }
            $null = sudo -n timeout -k 2 7 squid -k parse 2>&1
            if ($LASTEXITCODE -ne 0) { return 'not-safe' }
            $null = sudo -n timeout -k 2 10 systemctl start squid.service 2>&1
            if ($LASTEXITCODE -eq 0) { return 'started' }
        }
    } 25
}

function Get-ArcBoxDeliverySql($Credential, [string]$Edition, [switch]$ColdRecovery, [int]$Timeout = 16) {
    Invoke-ArcBoxDeliveryGuestReadback {
        Invoke-Command -VMName 'ArcBox-SQL' -Credential $Credential -AsJob -ErrorAction Stop `
            -ArgumentList $Edition,$ColdRecovery.IsPresent -ScriptBlock {
            param($ExpectedEdition, [bool]$CheckService)
            if ($CheckService -and (Get-Service -Name MSSQLSERVER -ErrorAction Stop).Status -ne 'Running') {
                return @{state='sql-service-not-ready'}
            }
            $hasSsms = $false
            foreach ($root in @($env:ProgramFiles,${env:ProgramFiles(x86)}) | Where-Object { $_ } | Sort-Object -Unique) {
                foreach ($version in 18,19,20,21,22) {
                    $dir = Join-Path $root "Microsoft SQL Server Management Studio $version"
                    foreach ($relative in 'Common7\IDE\Ssms.exe','Release\Common7\IDE\Ssms.exe') {
                        if (Test-Path -LiteralPath (Join-Path $dir $relative) -PathType Leaf) { $hasSsms = $true }
                    }
                }
            }
            $state = 'sql-query-failed'
            $connection = [System.Data.SqlClient.SqlConnection]::new(
                'Data Source=lpc:.;Initial Catalog=AdventureWorksLT2022;Integrated Security=SSPI;Connect Timeout=5')
            try {
                $connection.Open()
                $query = $connection.CreateCommand()
                try {
                    $query.CommandTimeout = 5
                    $query.CommandText = "SELECT TOP (1) DB_NAME(), ProductID, CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) FROM SalesLT.Product ORDER BY ProductID;"
                    $reader = $query.ExecuteReader()
                    try {
                        $state = if ($reader.Read() -and $reader.GetString(0) -ceq 'AdventureWorksLT2022' -and
                            $reader.GetInt32(1) -eq 680 -and $reader.GetString(2) -like "$ExpectedEdition*") {
                            'sql-query-and-edition-verified'
                        } else { 'sql-sample-or-edition-unexpected' }
                    } finally { $reader.Dispose() }
                } finally { $query.Dispose() }
            } catch [System.Data.SqlClient.SqlException] {
                $state = 'sql-query-failed'
            } finally { $connection.Dispose() }
            @{state=$state; ssms=$hasSsms}
        }
    } $Timeout
}

function Get-ArcBoxDeliverySqlFacts($Credential, [string]$Edition, [hashtable]$Facts, [switch]$ColdRecovery,
    [ValidateRange(1,180)][int]$ReadySeconds = 45) {
    if ($ColdRecovery) {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        do {
            $remaining = [Math]::Max(0, $ReadySeconds - $clock.Elapsed.TotalSeconds)
            $sql = Get-ArcBoxDeliverySql $Credential $Edition -ColdRecovery -Timeout ([Math]::Min(16,[Math]::Ceiling($remaining)))
            if ($sql.state -cin 'sql-query-and-edition-verified','sql-sample-or-edition-unexpected' -and $sql.ssms -is [bool]) { break }
            if ($clock.Elapsed.TotalSeconds -ge $ReadySeconds) { break }
            Start-Sleep -Milliseconds ([int][Math]::Max(0,[Math]::Min(3000,($ReadySeconds - $clock.Elapsed.TotalSeconds) * 1000)))
        } while ($clock.Elapsed.TotalSeconds -lt $ReadySeconds)
        if ($sql.state -cnotin 'sql-query-and-edition-verified','sql-sample-or-edition-unexpected') {
            $code = if ($sql.state -ceq 'sql-service-not-ready') {'sql-service-not-ready'} else {'sql-guest-readback-unavailable'}
            $Facts['sql-engine'] = New-ArcBoxDeliveryObservation not_verified $code
            $Facts['sql-client'] = New-ArcBoxDeliveryObservation not_verified sql-guest-readback-unavailable
            return
        }
    } else { $sql = Get-ArcBoxDeliverySql $Credential $Edition }
    if ($sql.state -cin 'sql-query-and-edition-verified','sql-sample-or-edition-unexpected','sql-query-failed' -and $sql.ssms -is [bool]) {
        $Facts['sql-engine'] = New-ArcBoxDeliveryObservation $(if ($sql.state -ceq 'sql-query-and-edition-verified') {'passed'} else {'failed'}) $sql.state
        $Facts['sql-client'] = if ($sql.ssms) { New-ArcBoxDeliveryObservation passed ssms-installed }
            else { New-ArcBoxDeliveryObservation failed ssms-not-found-in-image }
    } else {
        $Facts['sql-engine'] = New-ArcBoxDeliveryObservation not_verified sql-guest-readback-unavailable
        $Facts['sql-client'] = New-ArcBoxDeliveryObservation not_verified sql-guest-readback-unavailable
    }
}

function Get-ArcBoxDeliveryOnboardingState($Sessions, $Credential) {
    $agentStatus = Get-ArcBoxAgentStatusCommand
    foreach ($name in 'ArcBox-Win2K22','ArcBox-Ubuntu-02','ArcBox-SQL') {
        $startArgs = if ($name -ceq 'ArcBox-Ubuntu-02') { @{Session=$Sessions[$name]} }
            else { @{VMName=$name; Credential=$Credential} }
        if (!$startArgs.Values -or $startArgs.Values -contains $null) {
            return New-ArcBoxDeliveryObservation not_verified onboarding-session-unavailable
        }
        $result = Invoke-ArcBoxDeliveryGuestReadback {
            Invoke-Command @startArgs -AsJob -ErrorAction Stop -ScriptBlock {
                param([string]$ReadAgent)
                $windows = $env:OS -ceq 'Windows_NT'
                $path = if ($windows) { Join-Path $env:ProgramW6432 'AzureConnectedMachineAgent\azcmagent.exe' }
                    else { '/opt/azcmagent/bin/azcmagent' }
                if (!(Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop)) {
                    $statePath = if ($windows) { Join-Path $env:ProgramData 'AzureConnectedMachineAgent\Config' }
                        else { '/var/opt/azcmagent' }
                    if (!(Test-Path -LiteralPath $statePath -ErrorAction Stop)) { return 'agent-absent' }
                    return 'unknown'
                }
                $state = & ([scriptblock]::Create($ReadAgent))
                if ($state.ResourceId -or $state.TenantId -or $state.Status -cin 'Connected','Disconnected','Expired') { return 'registered' }
                if ($state.Status -ceq 'Not registered' -and $state.ExitCode -eq 0) { return 'not-registered' }
                'unknown'
            } -ArgumentList ($agentStatus.ToString())
        }
        if ($result -ceq 'registered') { return New-ArcBoxDeliveryObservation failed "unexpected-arc-$($name.ToLowerInvariant())" }
        if ($result -cnotin 'agent-absent','not-registered') {
            return New-ArcBoxDeliveryObservation not_verified "arc-state-unverified-$($name.ToLowerInvariant())"
        }
    }
    New-ArcBoxDeliveryObservation passed onboarding-targets-unregistered
}

function Get-ArcBoxDeliveryGuestInventory {
    Get-VM -Name @('ArcBox-Win2K25','ArcBox-Win2K22','ArcBox-SQL','ArcBox-Ubuntu-01','ArcBox-Ubuntu-02','ArcBox-Proxy') -ErrorAction Stop
}

function Stop-ArcBoxDeliveryPending([string]$Reason) {
    $message = "Delivery remains unverified: $Reason"
    Write-ArcBoxJournal post-reboot WARNING $message -Operation 'Lab delivery report' -Durable
    $pending = [InvalidOperationException]::new($message)
    $pending.Data['ArcBoxRecoveryPending'] = $true
    throw $pending
}

function Wait-ArcBoxDeliveryGuests($Technical, [ValidateRange(0,180)][int]$ReadySeconds = 180) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $vms = @()
        $last = 'vmms is not ready'
        try {
            if ((Get-Service -Name vmms -ErrorAction Stop).Status -eq 'Running') {
                $last = 'the six bound guests are not all Running'
                $vms = @(Get-ArcBoxDeliveryGuestInventory)
            }
        } catch {
            $vms = @()
            $last = 'Hyper-V service or guest readback is unavailable'
        }
        if (@($vms | Where-Object { [string]$_.Id -cne $Technical.guests[$_.Name] }).Count) {
            throw 'The current guest inventory does not match the completed provisioning.'
        }
        if ($vms.Count -eq 6 -and @($vms.Name | Sort-Object -Unique).Count -eq 6 -and
            !@($vms | Where-Object { $_.State -ne 'Running' }).Count) { return }
        if ($clock.Elapsed.TotalSeconds -lt $ReadySeconds) {
            Start-Sleep -Milliseconds ([int][Math]::Max(0,[Math]::Min(3000,($ReadySeconds - $clock.Elapsed.TotalSeconds) * 1000)))
        }
    } while ($clock.Elapsed.TotalSeconds -lt $ReadySeconds)
    Stop-ArcBoxDeliveryPending "$last before the cold recovery deadline."
}

function Read-ArcBoxTechnicalCompletion([string]$Path, $Binding) {
    $record = Read-ArcBoxPrivateRecord $Path
    if (!$record) { return }
    foreach ($key in 'runId','attemptId','release') {
        if ($record[$key] -cne $Binding[$key]) { throw 'Technical completion belongs to another attempt.' }
    }
    if ($record.workerInstance -cnotmatch '\A[a-f0-9]{32}\z' -or
        !$record.bootUtc -or !$record.serverStartedUtc -or !$record.completedUtc -or
        [datetimeoffset]$record.bootUtc -gt [datetimeoffset]$Binding.bootUtc -or
        [datetimeoffset]$record.serverStartedUtc -lt [datetimeoffset]$record.bootUtc -or
        [datetimeoffset]$record.completedUtc -lt [datetimeoffset]$record.serverStartedUtc -or
        [datetimeoffset]$record.completedUtc -gt [datetimeoffset]::UtcNow -or
        $record.guests -isnot [System.Collections.IDictionary] -or $record.guests.Count -ne 6 -or
        @($record.guests.Values | Sort-Object -Unique).Count -ne 6 -or
        @($record.guests.Values | Where-Object { $_ -cnotmatch '\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z' }).Count) {
        throw 'Technical completion is missing its boot, worker or guest identity.'
    }
    $record
}

function Read-ArcBoxServersProof([string]$Path, $Binding) {
    $record = Read-ArcBoxTechnicalCompletion $Path $Binding
    if (!$record) { return }
    if ($record.kind -cne 'arcbox-servers-proof' -or $record.schemaVersion -ne 1 -or
        ($record.processId -isnot [int] -and $record.processId -isnot [long]) -or $record.processId -lt 1 -or
        @('ArcBox-Win2K25','ArcBox-Win2K22','ArcBox-SQL','ArcBox-Ubuntu-01','ArcBox-Ubuntu-02','ArcBox-Proxy' |
            Where-Object { !$record.guests.Contains($_) }).Count) {
        throw 'Invalid terminal servers proof.'
    }
    $record
}

function Get-ArcBoxDeliveryRecoveryFacts([string]$Work, $Technical, [pscredential]$Credential, $Pins,
    [scriptblock]$ObserveWorkbook, [hashtable]$Facts) {
    Wait-ArcBoxDeliveryGuests $Technical
    $Facts['guest-vms'] = New-ArcBoxDeliveryObservation passed six-guests-running
    & $ObserveWorkbook
    $Facts.workspace = New-ArcBoxDeliveryObservation passed workspace-and-workbook-observed
    Get-ArcBoxDeliveryClientFacts $Facts -ColdRecovery
    $sessions = @{}
    $addresses = @{}
    try {
        $key = Join-Path 'C:\ProgramData' ('ArcBoxLinux-' + (Split-Path -Leaf $Work) + '\id_ed25519')
        $keyFile = Get-Item -LiteralPath $key -Force -ErrorAction Stop
        if ($keyFile -isnot [IO.FileInfo] -or $keyFile.Attributes -band [IO.FileAttributes]::ReparsePoint -or
            $keyFile.Directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'The previously staged Linux worker identity cannot be read safely.'
        }
        foreach ($name in 'ArcBox-Ubuntu-01','ArcBox-Ubuntu-02','ArcBox-Proxy') {
            $addresses[$name] = Get-ArcBoxLinuxAddress -Name $name -TimeoutSeconds 10
            $options = New-ArcBoxLinuxSshOptions -Name $name -Address $addresses[$name] -PrivateKey $key -RequireKnownHost
            $sessions[$name] = New-PSSession -HostName $addresses[$name] -UserName jumpstart -KeyFilePath $key `
                -Options $options -ConnectingTimeout 10000 -ErrorAction Stop
        }
        $Facts['linux-access'] = Get-ArcBoxDeliveryLinuxState $sessions $addresses
        $Facts.proxy = Test-ArcBoxDeliveryProxy $sessions['ArcBox-Proxy'] $addresses['ArcBox-Proxy'] -ColdRecovery
        $Facts['onboarding-boundary'] = Get-ArcBoxDeliveryOnboardingState $sessions $Credential
    } finally {
        if ($sessions.Count) { Remove-PSSession -Session @($sessions.Values) }
    }
    Disable-AzContextAutosave -Scope Process -ErrorAction Stop | Out-Null
    Connect-AzAccount -Identity -Tenant $env:spnTenantId -Subscription $env:subscriptionId -ErrorAction Stop | Out-Null
    $connected = @(foreach ($name in 'arcbox-win2k25','arcbox-ubuntu-01') {
        $id = "/subscriptions/$env:subscriptionId/resourceGroups/$env:resourceGroup/providers/Microsoft.HybridCompute/machines/$name"
        $item = Get-ArcBoxGuestArcResource $id ([datetimeoffset]$Technical.serverStartedUtc)
        if ($item.properties.status -ceq 'Connected') { $id }
    })
    $Facts['arc-connected'] = if ($connected.Count -eq 2) { New-ArcBoxDeliveryObservation passed two-arc-connections-observed }
        else { New-ArcBoxDeliveryObservation not_verified expected-arc-connections-missing }
    $edition = if ($env:sqlServerEdition -in 'Standard','Enterprise') { $env:sqlServerEdition } else { 'Developer' }
    Get-ArcBoxDeliverySqlFacts $Credential $edition $Facts -ColdRecovery
    $helperMatches = Invoke-ArcBoxDeliveryGuestReadback {
        Invoke-Command -VMName 'ArcBox-SQL' -Credential $Credential -AsJob -ErrorAction Stop -ScriptBlock {
            param($HelperHash,$ModuleHash)
            (Get-FileHash -LiteralPath 'C:\ArcBox\testDefenderForSQL.ps1' -ErrorAction Stop).Hash -ieq $HelperHash -and
                (Get-FileHash -LiteralPath 'C:\ArcBox\SqlAdvancedThreatProtectionShell.psm1' -ErrorAction Stop).Hash -ieq $ModuleHash
        } -ArgumentList $Pins['testDefenderForSQL.ps1'].Sha256,$Pins['SqlAdvancedThreatProtectionShell.psm1'].Sha256
    }
    $Facts['sql-helpers'] = if ($helperMatches -eq $true -and
        (Test-Path -LiteralPath 'C:\ArcBox\InstallArcSQLExtensionAtScale.ps1' -PathType Leaf -ErrorAction Stop)) {
        New-ArcBoxDeliveryObservation passed sql-helper-staged-and-copy-verified
    } elseif ($helperMatches -is [bool]) { New-ArcBoxDeliveryObservation failed sql-helper-readback-mismatch }
    else { New-ArcBoxDeliveryObservation not_verified sql-helper-readback-unavailable }
}

function Read-ArcBoxTerminalLabDelivery([string]$Work, $Binding) {
    $report = Read-ArcBoxPrivateRecord (Join-Path $Work 'lab-delivery.json') 32768
    if (!$report) { return }
    foreach ($key in 'runId','attemptId','release') {
        if ($report[$key] -cne $Binding[$key]) { throw 'The terminal lab delivery record belongs to another attempt.' }
    }
    $catalog = @(Get-ArcBoxDeliveryCatalog)
    if ($report.schemaVersion -ne 1 -or $report.kind -cne 'arcbox-lab-delivery' -or $report.profile -cne 'itpro-factory-v1' -or
        $report.studentExperience -cne 'not_tested' -or $report.workerInstance -cnotmatch '\A[a-f0-9]{32}\z' -or
        !$report.bootUtc -or !$report.completedUtc -or [datetimeoffset]$report.bootUtc -gt [datetimeoffset]$Binding.bootUtc -or
        [datetimeoffset]$report.completedUtc -lt [datetimeoffset]$report.bootUtc -or
        [datetimeoffset]$report.completedUtc -gt [datetimeoffset]::UtcNow -or $report.checks.Count -ne $catalog.Count -or
        $report.provisioning -cnotin 'succeeded','failed') { throw 'Invalid terminal lab delivery record.' }
    $blockers = @(foreach ($spec in $catalog | Where-Object impact -CEQ required) {
        $rows = @($report.checks | Where-Object id -CEQ $spec.id)
        if ($rows.Count -ne 1 -or $rows[0].impact -cne 'required' -or
            $rows[0].status -cnotin 'passed','failed','not_verified','not_tested') { throw 'Missing required terminal check.' }
        if ($rows[0].status -cne 'passed') { $spec.id }
    })
    $expected = if ($blockers.Count) { 'blocked' } else { 'delivered' }
    if ($report.verdict -cne $expected -or ($report.blockingChecks -join ',') -cne ($blockers -join ',') -or
        ($report.provisioning -ceq 'succeeded') -ne ('provisioning' -cnotin $blockers)) {
        throw 'Inconsistent terminal lab delivery record.'
    }
    $report
}

function Complete-ArcBoxAvailableDelivery([string]$Work, $Binding, [hashtable]$Facts, [switch]$Recovered) {
    $previous = Read-ArcBoxTerminalLabDelivery $Work $Binding
    if ($previous) { return $previous }
    if ([datetimeoffset](Get-ArcBoxBootTime) -ne [datetimeoffset]$Binding.bootUtc) {
        throw 'Delivery observations do not belong to the running boot.'
    }
    $currentFacts = $Facts.Clone()
    $missing = @()
    $confirmedFailure = $false
    foreach ($check in Get-ArcBoxDeliveryCatalog | Where-Object { $_.impact -ceq 'required' -and $_.id -cne 'provisioning' }) {
        $fact = $currentFacts[$check.id]
        $observed = [datetimeoffset]::MinValue
        if (!$fact -or $fact.status -cnotin 'passed','failed','not_verified','not_tested' -or
            ![datetimeoffset]::TryParse([string]$fact.observedUtc,[ref]$observed) -or
            $observed -lt [datetimeoffset]$Binding.bootUtc -or $observed -gt [datetimeoffset]::UtcNow) {
            $currentFacts.Remove($check.id)
            $missing += $check.id
        } elseif ($fact.status -ceq 'failed') { $confirmedFailure = $true }
        elseif ($fact.status -cne 'passed') { $missing += $check.id }
    }
    if ($Recovered -and $missing.Count -and !$confirmedFailure) {
        Stop-ArcBoxDeliveryPending "no definitive current-boot observation for $($missing -join ', ')."
    }
    Complete-ArcBoxLabDelivery $Work $Binding $currentFacts 'succeeded' -Recovered:$Recovered
    Read-ArcBoxTerminalLabDelivery $Work $Binding
}

function Write-ArcBoxStudentCompletion([string]$Work, $Technical, $Report, [string]$Directory = 'C:\ArcBox\Student07') {
    if (!$Report -or $Report.provisioning -cne 'succeeded' -or $Report.verdict -cne 'delivered') { return }
    $target = Join-Path $Directory 'worker-finished.json'
    if (Test-Path -LiteralPath $target) { return }
    try {
        foreach ($key in 'runId','attemptId','release') {
            if ($Report[$key] -cne $Technical[$key]) { throw 'Student07 report belongs to another attempt.' }
        }
        $currentBoot = [datetimeoffset](Get-ArcBoxBootTime)
        if (!$Report.bootUtc -or !$Report.completedUtc -or [datetimeoffset]$Report.bootUtc -ne $currentBoot -or
            [datetimeoffset]$Report.completedUtc -lt $currentBoot -or [datetimeoffset]$Report.completedUtc -gt [datetimeoffset]::UtcNow) {
            Write-ArcBoxJournal post-reboot INFO 'Student 07 projection requires a delivery observation on the running boot.' -DetailedOnly
            return
        }
        $instance = Read-ArcBoxPrivateRecord (Join-Path $Directory 'instance.json')
        if (!$instance) { return }
        if ($instance.release -cne $Technical.release -or $instance.labInstanceId -cnotmatch '\A[a-f0-9]{32}\z') {
            throw 'Foreign Student07 instance.'
        }
        $marker = @{labInstanceId=$instance.labInstanceId;release=$Technical.release;
            bootUtc=$Report.bootUtc;completedUtc=$Report.completedUtc}
        try {
            $source = Read-ArcBoxPrivateRecord (Join-Path $Work 'student07-baseline.json') 1024
            if ($source) {
                if ($source.run -cne $Technical.runId -or $source.attempt -cne $Technical.attemptId -or
                    $source.release -cne $Technical.release -or !$source.observedUtc -or
                    [datetimeoffset]$source.observedUtc -lt $currentBoot -or
                    [datetimeoffset]$source.observedUtc -gt [datetimeoffset]$Report.completedUtc -or
                    $source.proxyActive -isnot [bool] -or $source.arcConnected -isnot [array] -or
                    @($source.arcConnected | Where-Object { $_ -cnotin 'arcbox-win2k25','arcbox-ubuntu-01' }).Count) {
                    throw 'Student07 baseline is foreign or outside the technical completion window.'
                }
                $marker.baseline = @{observedUtc=$source.observedUtc;proxyActive=$source.proxyActive;
                    arcConnected=@($source.arcConnected | Sort-Object -Unique)}
            }
        } catch { Write-ArcBoxJournal post-reboot WARNING 'Student 07 baseline could not be linked to this worker.' -Durable }
        Write-ArcBoxPrivateRecord $target $marker
    } catch {
        Write-ArcBoxJournal post-reboot WARNING 'Student 07 checkpoint unavailable; no learner check is inferred.'
    }
}

function Update-ArcBoxDesktopDelivery([string]$Work, $Report, [string]$WrittenSha256,
    [string]$Directory = 'C:\ArcBox') {
    Invoke-ArcBoxOperation post-reboot 'Project factory report to desktop' 'ArcBox status' -Optional {
        $receiptPath = Join-Path $Work 'lab-delivery.desktop.json'
        if ($WrittenSha256) {
            # Only the report writer may attest the original bytes, not a later reader.
            Write-ArcBoxPrivateRecord $receiptPath @{runId=$Report.runId; attemptId=$Report.attemptId
                release=$Report.release; bootUtc=$Report.bootUtc; sha256=$WrittenSha256}
        }
        $receipt = Read-ArcBoxPrivateRecord $receiptPath
        if (!$receipt -or @('runId','attemptId','release','bootUtc' |
                Where-Object { $receipt[$_] -cne $Report[$_] }).Count -or
            $receipt.sha256 -cnotmatch '\A[a-f0-9]{64}\z' -or
            (Get-FileHash -LiteralPath (Join-Path $Work 'lab-delivery.json') -Algorithm SHA256 -ErrorAction Stop).Hash -ine $receipt.sha256) {
            throw 'Desktop projection requires the original report provenance and digest.'
        }
        foreach ($path in $Directory,(Join-Path $Directory 'Status'),(Join-Path $Directory 'Tests')) {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
            if ($item -isnot [IO.DirectoryInfo] -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Desktop projection target is not a regular directory.'
            }
        }
        $required = @($Report.checks | Where-Object impact -CEQ required)
        $passed = @($required | Where-Object status -CEQ passed).Count
        $failed = @($required | Where-Object status -CEQ failed).Count
        $observed = if ([datetimeoffset]$Report.bootUtc -eq [datetimeoffset](Get-ArcBoxBootTime)) {
            'Recorded on this boot'
        } else { 'Recorded on an earlier boot' }
        $entries = [ordered]@{
            'Status\DeploymentStatus.txt' = ("Verified factory report: $($Report.verdict)`r`n" +
                "$observed at $($Report.completedUtc).`r`n" +
                "Required checks: $passed/$($required.Count) passed; $failed failed; $($required.Count-$passed-$failed) not verified.`r`n" +
                "SHA-256: $($receipt.sha256)`r`n" +
                "Current availability and the external student path are not established by this report.`r`n")
            'Tests\arcbox-tests-succeeded.txt' = "$passed (recorded)"
            'Tests\arcbox-tests-failed.txt' = "$failed (recorded)"
        }
        foreach ($entry in $entries.GetEnumerator()) {
            $dest = Join-Path $Directory $entry.Key
            $temp = Join-Path (Split-Path -Parent $dest) ('.'+[guid]::NewGuid().ToString('N')+'.tmp')
            try {
                [IO.File]::WriteAllText($temp,[string]$entry.Value,[Text.Encoding]::ASCII)
                [IO.File]::Move($temp,$dest,$true)
            } finally { [IO.File]::Delete($temp) }
        }
    }
}

function Complete-ArcBoxLabDelivery([string]$Work, $Binding, [hashtable]$Facts, [string]$Provisioning, [switch]$Recovered) {
    $path = Join-Path $Work 'lab-delivery.json'
    if (Test-Path -LiteralPath $path) { throw 'A final lab delivery report already exists for this attempt.' }
    $report = New-ArcBoxDeliveryReport $Binding $Facts $Provisioning -Recovered:$Recovered
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($report | ConvertTo-Json -Depth 9 -Compress))
    if ($bytes.Length -gt 32768) { throw 'Lab delivery report exceeds the transport limit.' }
    Write-ArcBoxDevLiveBytes $path $bytes -RequireNew
    $hash = Get-ArcBoxDevLiveHash $bytes
    $live = $script:ArcBoxDevLive
    $transport = 'not-configured'
    $status = $null
    if ($live) {
        $transport = 'write-unverified'
        try {
            if ($live.run -cne $report.runId -or $live.attempt -cne $report.attemptId -or $live.release -cne $report.release) {
                throw 'Foreign delivery transport binding.'
            }
            $token = Get-ArcBoxDevLiveStorageToken
            $status = Send-ArcBoxDevLiveBlob $live "lab-delivery-$hash.json" $bytes $token
            if ($status -eq 201) { $transport = 'created' }
            elseif ($status -eq 412) { $transport = 'already-present-unverified' }
            else { Write-ArcBoxDevLiveWarning "lab-delivery-blob-http-$status" $live.root }
        } catch { Write-ArcBoxDevLiveWarning 'lab-delivery-report-upload-unverified' $live.root }
        finally { $token = $null }
    }
    Write-ArcBoxJournal post-reboot INFO "Factory lab delivery report written: $($report.verdict). Blob transport: $transport." `
        -Operation 'Lab delivery report' -Detail @{sha256=$hash; verdict=$report.verdict; transport=$transport; httpStatus=$status} -DetailedOnly -Durable
    Update-ArcBoxDesktopDelivery $Work $report -WrittenSha256 $hash
}
