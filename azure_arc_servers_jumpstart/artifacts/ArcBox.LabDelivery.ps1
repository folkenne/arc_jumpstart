#requires -Version 7.0
param()

function Get-ArcBoxDeliveryCatalog {
    foreach ($row in @(
        'provisioning|ArcBox-Client|required|01|Normal SYSTEM provisioning completed|ArcBoxPostReboot and post-reboot.ok|Inspect the first failed worker phase.',
        'rdp-local|ArcBox-Client|required|01|RDP enabled with NLA and its own listener on 3389|Terminal Server configuration, TermService and TCP listener|Inspect local RDP policy and TermService; do not open an NSG.',
        'client-tools|ArcBox-Client|required|01,02,04,10,11,13|Core PowerShell, Azure CLI, Hyper-V console and SSH/SCP tools installed|Provisioned machine paths|Verify the pinned machine tools and Hyper-V installation.',
        'guest-vms|Hyper-V|required|01,02,03,04,05,06,07,09,10,11,12,13,14,15,16,17|All six intended nested VMs running|Hyper-V inventory shared with the desktop snapshot|Inspect guest power and disk/boot diagnostics.',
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

function New-ArcBoxDeliveryReport($Binding, [hashtable]$Facts, [ValidateSet('succeeded','failed')][string]$Provisioning) {
    if ($Binding.runId -cnotmatch '\A[a-f0-9]{32}\z' -or $Binding.attemptId -cnotmatch '\A[a-f0-9]{32}\z' -or
        $Binding.release -cnotmatch '\A[a-f0-9]{40}\z' -or $Binding.workerInstance -cnotmatch '\A[a-f0-9]{32}\z' -or
        $Binding.bootUtc -cnotmatch 'Z\z' -or [datetimeoffset]$Binding.bootUtc -gt [datetimeoffset]::UtcNow) {
        throw 'Lab delivery report does not match a valid attempt and boot.'
    }
    $Facts.provisioning = if ($Provisioning -ceq 'succeeded') { New-ArcBoxDeliveryObservation passed worker-completed }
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

function Get-ArcBoxDeliveryClientFacts([hashtable]$Facts) {
    try {
        $key = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -ErrorAction Stop
        $cfg = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -ErrorAction Stop
        $svc = Get-CimInstance Win32_Service -Filter "Name='TermService'" -OperationTimeoutSec 5 -ErrorAction Stop
        $listen = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object {
            $_.LocalPort -eq 3389 -and $_.OwningProcess -eq $svc.ProcessId
        })
        $Facts['rdp-local'] = if ($key.fDenyTSConnections -eq 0 -and $cfg.PortNumber -eq 3389 -and
            $cfg.UserAuthentication -eq 1 -and $svc.State -ceq 'Running' -and $listen.Count) {
            New-ArcBoxDeliveryObservation passed rdp-listener-and-nla
        } else { New-ArcBoxDeliveryObservation failed rdp-local-configuration-or-listener }
    } catch { $Facts['rdp-local'] = New-ArcBoxDeliveryObservation not_verified rdp-local-readback-unavailable }

    try {
        $paths = @(
            (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'),
            (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'),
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

function Invoke-ArcBoxDeliveryGuestReadback([scriptblock]$Start, [int]$Timeout = 16,
        [string]$Task = 'Guest observation', [string]$Target = 'guest') {
    # The proxy repair uses this helper too. Never repeat the caller's command here.
    $job = $null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $detail = @{operationId=[guid]::NewGuid().ToString('N'); target=$Target; startedAt=[datetime]::UtcNow.ToString('o')
        waitLimitSeconds=$Timeout; outcome='unavailable'; phase='dispatch'}
    try {
        $job = & $Start
        $detail.dispatchMs = $clock.ElapsedMilliseconds
        $detail.phase = 'wait'
        $done = Wait-Job -Job $job -Timeout $Timeout
        $detail.waitMs = $clock.ElapsedMilliseconds - $detail.dispatchMs
        $detail.jobState = [string]$job.State
        if (!$done) { $detail.outcome='timeout'; return }
        if ($job.State -ne 'Completed') { $detail.outcome='job-incomplete'; return }
        $detail.phase = 'receive'
        $rows = @(Receive-Job -Job $job -ErrorAction Stop -WarningAction SilentlyContinue)
        if ($rows.Count -ne 1) {
            $detail.outcome = if ($rows.Count) { 'multiple-results' } else { 'empty-result' }
            return
        }
        $detail.outcome = 'response-received'
        return $rows[0]
    } catch {
        $detail.outcome='exception'
        $detail.exceptionType=$_.Exception.GetType().FullName
        Write-Verbose 'Bounded guest readback unavailable; no result is inferred.'
    } finally {
        $beforeCleanup = $clock.ElapsedMilliseconds
        if ($job) { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
        $elapsed = $clock.ElapsedMilliseconds
        $detail.cleanupMs = $elapsed - $beforeCleanup
        if ($script:ArcBoxJournal) {
            try {
                Write-ArcBoxJournal post-reboot INFO "$Task on $Target - $($detail.outcome) (wait limit $Timeout s)." -Operation $Task -Detail $detail -ElapsedMs $elapsed -DetailedOnly
            } catch { Write-Verbose 'Observation timing unavailable.' }
        }
    }
}

function Get-ArcBoxDeliveryLinuxState($Sessions, $Addresses, [hashtable]$Hostnames) {
    $names = 'ArcBox-Ubuntu-01','ArcBox-Ubuntu-02','ArcBox-Proxy'
    $observed = @(foreach ($name in $names) { if ($Addresses[$name]) { $Addresses[$name] } })
    if ($observed.Count -ne 3) { return New-ArcBoxDeliveryObservation not_verified linux-lease-missing }
    if (@($observed | Sort-Object -Unique).Count -ne 3) { return New-ArcBoxDeliveryObservation failed linux-lease-duplicate }
    foreach ($name in $names) {
        if (!$Sessions[$name]) { return New-ArcBoxDeliveryObservation not_verified "ssh-unverified-$($name.ToLowerInvariant())" }
        $observedName = Invoke-ArcBoxDeliveryGuestReadback -Task 'Read Linux hostname' -Target $name -Start {
            Invoke-Command -Session $Sessions[$name] -AsJob -ErrorAction Stop -ScriptBlock { [Net.Dns]::GetHostName() }
        }
        if (!$observedName) { return New-ArcBoxDeliveryObservation not_verified "ssh-unverified-$($name.ToLowerInvariant())" }
        if ($null -ne $Hostnames) { $Hostnames[$name] = $observedName }
    }
    New-ArcBoxDeliveryObservation passed distinct-leases-and-ssh
}

function Test-ArcBoxDeliveryProxy($Session, [string]$Address) {
    $ip = $null
    if (!$Session -or ![Net.IPAddress]::TryParse($Address,[ref]$ip) -or
        $ip.AddressFamily -ne 'InterNetwork' -or $ip.ToString() -cne $Address) {
        return New-ArcBoxDeliveryObservation not_verified proxy-binding-missing
    }
    $state = Invoke-ArcBoxDeliveryGuestReadback -Task 'Check proxy service' -Target 'ArcBox-Proxy' -Start {
        Invoke-Command -Session $Session -AsJob -ErrorAction Stop -ScriptBlock {
            $PSNativeCommandUseErrorActionPreference = $false
            $x = @(systemctl show squid.service --property=LoadState,ActiveState --value 2>$null)
            if ($LASTEXITCODE -eq 0 -and $x -ccontains 'loaded') {
                foreach ($s in 'active','inactive','failed') { if ($x -ccontains $s) { return $s } }
            }
        }
    }
    if ($state -ceq 'inactive') { return New-ArcBoxDeliveryObservation failed proxy-service-inactive }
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
    Invoke-ArcBoxDeliveryGuestReadback -Task 'Start proxy service' -Target 'ArcBox-Proxy' -Start {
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
    } -Timeout 25
}

function Get-ArcBoxDeliverySql($Credential, [string]$Edition) {
    Invoke-ArcBoxDeliveryGuestReadback -Task 'Check SQL sample' -Target 'ArcBox-SQL' -Start {
        Invoke-Command -VMName 'ArcBox-SQL' -Credential $Credential -AsJob -ErrorAction Stop -ArgumentList $Edition -ScriptBlock {
            param($ExpectedEdition)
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
                    $query.CommandText = "SELECT TOP (1) DB_NAME(), ProductID, CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) FROM SalesLT.Product;"
                    $reader = $query.ExecuteReader()
                    try {
                        $state = if ($reader.Read() -and $reader.GetString(0) -ceq 'AdventureWorksLT2022' -and
                            !$reader.IsDBNull(1) -and $reader.GetString(2) -like "$ExpectedEdition*") {
                            'sql-query-and-edition-verified'
                        } else { 'sql-sample-or-edition-unexpected' }
                    } finally { $reader.Dispose() }
                } finally { $query.Dispose() }
            } catch [System.Data.SqlClient.SqlException] {
                $state = 'sql-query-failed'
            } finally { $connection.Dispose() }
            @{state=$state; ssms=$hasSsms}
        }
    }
}

function Get-ArcBoxDeliveryOnboardingState($Sessions, $Credential, [hashtable]$Unregistered) {
    $agentStatus = Get-ArcBoxAgentStatusCommand
    $failureCode = $unknownCode = $null
    foreach ($name in 'ArcBox-Win2K22','ArcBox-Ubuntu-02','ArcBox-SQL') {
        $startArgs = if ($name -ceq 'ArcBox-Ubuntu-02') { @{Session=$Sessions[$name]} }
            else { @{VMName=$name; Credential=$Credential} }
        if (!$startArgs.Values -or $startArgs.Values -contains $null) {
            if (!$unknownCode) { $unknownCode = 'onboarding-session-unavailable' }
            continue
        }
        $result = Invoke-ArcBoxDeliveryGuestReadback -Task 'Read Arc registration' -Target $name -Start {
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
        $role = $name.ToLowerInvariant()
        if ($result -ceq 'registered') {
            if (!$failureCode) { $failureCode = "unexpected-arc-$role" }
        } elseif ($result -cin 'agent-absent','not-registered') {
            if ($null -ne $Unregistered) { $Unregistered[$role] = [datetime]::UtcNow.ToString('o') }
        } elseif (!$unknownCode) { $unknownCode = "arc-state-unverified-$role" }
    }
    # Keep each verified student target, but an observed registration takes precedence in the report.
    if ($failureCode) { return New-ArcBoxDeliveryObservation failed $failureCode }
    if ($unknownCode) { return New-ArcBoxDeliveryObservation not_verified $unknownCode }
    New-ArcBoxDeliveryObservation passed onboarding-targets-unregistered
}

function Complete-ArcBoxLabDelivery([string]$Work, $Binding, [hashtable]$Facts, [string]$Provisioning) {
    $path = Join-Path $Work 'lab-delivery.json'
    if (Test-Path -LiteralPath $path) { throw 'A final lab delivery report already exists for this attempt.' }
    $report = New-ArcBoxDeliveryReport $Binding $Facts $Provisioning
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
        -Operation 'Lab delivery report' -Detail @{sha256=$hash; verdict=$report.verdict; transport=$transport; httpStatus=$status} -DetailedOnly -DeliveryReport $report
}
