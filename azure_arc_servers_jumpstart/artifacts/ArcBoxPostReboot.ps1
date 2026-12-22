$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

# The entry receipt must not depend on either helper, the pinned engine, or the journal.
function Save-ArcBoxWorkerEntryReceipt([string]$Directory, [System.Collections.IDictionary]$Receipt) {
    $key = if ($Receipt.bootUtc) {
        ([datetimeoffset]$Receipt.bootUtc).UtcDateTime.ToString('yyyyMMddTHHmmssZ',[Globalization.CultureInfo]::InvariantCulture)
    } else { 'unknown-boot' }
    $path = Join-Path $Directory "worker-entry-failure-$key.json"
    if (Test-Path -LiteralPath $path) { return 'existing-receipt-preserved' }
    if (@(Get-ChildItem -LiteralPath $Directory -Filter '*worker-entry-failure-*' -File -Force -ErrorAction Stop).Count -ge 16) {
        return 'receipt-limit-reached'
    }
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Receipt | ConvertTo-Json -Compress))
    if ($bytes.Length -gt 2048) { throw 'Worker entry receipt exceeds the local limit.' }
    $partial = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    $opened = $false
    try {
        $file = [IO.File]::Open($partial, 'CreateNew', 'Write', 'None')
        $opened = $true
        try { $file.Write($bytes,0,$bytes.Length); $file.Flush($true) }
        finally { $file.Dispose() }
        try { [IO.File]::Move($partial,$path) }
        catch [IO.IOException] {
            if ([IO.File]::Exists($path)) { return 'existing-receipt-preserved' }
            throw
        }
        'receipt-written'
    } finally { if ($opened) { [IO.File]::Delete($partial) } }
}

function Write-ArcBoxWorkerEntryFailure([string]$Phase, [string]$StartedUtc, [string]$Instance, [string]$BootUtc,
    [System.Management.Automation.ErrorRecord]$Failure) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { if ($identity.User.Value -cne 'S-1-5-18') { return 'private-scope-unverified' } }
    finally { $identity.Dispose() }

    $id = [Environment]::GetEnvironmentVariable('ArcBoxAttemptId','Machine')
    if ($id -cnotmatch '\A[a-f0-9]{32}\z') { return 'private-scope-unverified' }
    $dir = Join-Path $env:ProgramFiles "ArcBoxPrivate\$id"
    if ($PSScriptRoot -ine $dir) { return 'private-scope-unverified' }
    $item = Get-Item -LiteralPath $dir -Force -ErrorAction Stop
    if ($item -isnot [IO.DirectoryInfo]) { return 'private-scope-unverified' }
    for ($parent = $item; $parent; $parent = $parent.Parent) {
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { return 'private-scope-unverified' }
    }
    $acl = Get-Acl -LiteralPath $dir -ErrorAction Stop
    $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
    if (!$acl.AreAccessRulesProtected -or @($rules | Where-Object {
            $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -cnotin 'S-1-5-18','S-1-5-32-544'
        }).Count) { return 'private-scope-unverified' }

    if (!$BootUtc) {
        try { $BootUtc = (Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 5 -ErrorAction Stop).LastBootUpTime.ToUniversalTime().ToString('o') }
        catch { $BootUtc = $null }
    }
    $run = [Environment]::GetEnvironmentVariable('ArcBoxRunId','Machine')
    $source = [Environment]::GetEnvironmentVariable('templateBaseUrl','Machine')
    $revision = if ($source -cmatch '\Ahttps://raw\.githubusercontent\.com/folkenne/arc_jumpstart/([a-f0-9]{40})/azure_arc_servers_jumpstart/\z') { $Matches[1] }
    $type = $Failure.Exception.GetType().FullName
    $receipt = [ordered]@{
        schemaVersion=1; kind='arcbox-worker-entry-failure'; phase=$Phase; principal='SYSTEM'; workerInstance=$Instance
        computerName=$(if ($env:COMPUTERNAME -cmatch '\A[A-Za-z0-9-]{1,63}\z') { $env:COMPUTERNAME })
        processId=$PID; startedUtc=$StartedUtc; observedUtc=[datetime]::UtcNow.ToString('o'); bootUtc=$BootUtc
        attemptId=$id; runId=$(if ($run -cmatch '\A[a-f0-9]{32}\z') { $run }); release=$revision
        engineVersion=$PSVersionTable.PSVersion.ToString()
        exceptionType=$(if ($type -cmatch '\A[A-Za-z0-9_.]{1,170}\z') { $type })
        line=$Failure.InvocationInfo.ScriptLineNumber
    }
    Save-ArcBoxWorkerEntryReceipt $dir $receipt
}

$entryPhase = 'load-host-helper'
$entryStarted = [datetime]::UtcNow.ToString('o')
$entryInstance = [guid]::NewGuid().ToString('N')
$boot = $null
$lock = $null
$transcribing = $false
$deliveryBinding = $null
$deliveryFacts = @{}
try {
    . (Join-Path $PSScriptRoot 'ArcBox.Host.ps1')
    $entryPhase = 'load-machine-helper'
    . (Join-Path $PSScriptRoot 'ArcBox.Machine.ps1')

    $entryPhase = 'bind-private-work'
    $attempt = [Environment]::GetEnvironmentVariable('ArcBoxAttemptId', 'Machine')
    $privateScript = Get-ArcBoxPrivateScriptPath -Attempt $attempt
    $work = Split-Path -Parent $privateScript
    $pwsh = Get-ArcBoxMachinePowerShellPath
    $entryPhase = 'verify-worker-runtime'
    if ($PSScriptRoot -ine $work -or [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-18') {
        Stop-ArcBoxHostStep task-dispatch 'Expected the reviewed startup worker in its private directory as SYSTEM.'
    }
    Assert-ArcBoxCurrentPowerShell -Reason task-dispatch
    Assert-ArcBoxPowerShellPublisher $pwsh
    $entryPhase = 'acquire-startup-lock'
    # The file handle is a process-wide gate, not a phase-completion marker. It is released on interruption.
    try { $lock = [IO.File]::Open((Join-Path $work 'startup.lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] { Stop-ArcBoxHostStep checkpoint 'Another startup worker owns the attempt lock.' }
    $entryPhase = 'check-worker-completion'
    if (Test-Path -LiteralPath (Join-Path $work 'post-reboot.ok')) { return }
    $entryPhase = 'start-transcript'
    Start-Transcript -Path "C:\ArcBox\Logs\ArcBoxPostReboot-provisioning-$attempt.log" -Append | Out-Null
    $transcribing = $true
    $entryPhase = 'read-boot-and-release'
    $boot = Get-ArcBoxBootTime
    $artifactBase = [Environment]::GetEnvironmentVariable('templateBaseUrl', 'Machine')
    $release = ($artifactBase -split '/')[5]
    $worker = [ordered]@{
        instance = $entryInstance
        processId = $PID
        startedAt = [datetime]::UtcNow.ToString('o')
        release = $release
    }
    $entryPhase = 'start-journal'
    Start-ArcBoxJournal -ScriptName 'ArcBoxPostReboot.ps1' -Boot $boot -Release $release
    $entryPhase = 'initialize-live-writer'
    Initialize-ArcBoxDevLive -Work $work
    $entryPhase = 'write-entry-journal'
    Write-ArcBoxJournal post-reboot INFO 'SYSTEM startup worker entered. Checking the registered task and Hyper-V reboot.' `
        -Detail @{liveState='start'}
    $entryPhase = $null
    Write-ArcBoxJournal artifacts INFO 'Loading the PowerShell 7 lab profile.' -Owner 'PSProfile.ps1'
    try { . (Join-Path $PSHOME 'Profile.ps1') }
    catch {
        Write-ArcBoxJournal artifacts ERROR 'PowerShell 7 lab profile stopped before the startup worker could continue.' `
            -Owner 'PSProfile.ps1' -Failure $_ -Operation 'Load PowerShell lab profile'
        throw
    }
    Write-ArcBoxJournal artifacts INFO 'PowerShell 7 lab profile loaded.' -Owner 'PSProfile.ps1'
    $task = Get-ScheduledTask -TaskPath '\' -TaskName 'ArcBox-PostReboot'
    $action = @($task.Actions)
    if ($task.Principal.UserId -notin @('SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18') -or
        $action.Count -ne 1 -or $action[0].Execute -ine $pwsh -or
        $action[0].Arguments -cne (Get-ArcBoxStartupArguments $work) -or $action[0].WorkingDirectory -ine $work -or
        $task.Principal.LogonType -ne 'ServiceAccount') {
        Stop-ArcBoxHostStep task-dispatch 'The registered SYSTEM startup task does not match the reviewed worker.'
    }
    $prepared = (Get-Content -LiteralPath (Join-Path $work 'PreparedOnBoot.txt') -Raw).Trim()
    Assert-ArcBoxPostReboot -PreparedOnBoot $prepared -CurrentBoot $boot -HyperVRunning $true
    $resumeEvidence = @{task='ArcBox-PostReboot'; principal='SYSTEM'; workerInstance=$worker.instance;
        preparedBoot=$prepared; state='entry-verified'}
    Write-ArcBoxJournal post-reboot INFO 'Verified SYSTEM startup task and a boot later than Bootstrap preparation.' `
        -Operation 'Verify SYSTEM continuation entry' -Detail $resumeEvidence -Durable -DetailedOnly
    # A failed Hyper-V continuation must be reportable before any guest work.
    $deliveryPins = Get-ArcBoxScriptPins -TemplateBaseUrl $artifactBase
    $deliveryScript = Join-Path $work 'ArcBox.LabDelivery.ps1'
    Assert-ArcBoxPrivateScript $deliveryScript $deliveryPins['ArcBox.LabDelivery.ps1'].Sha256
    . $deliveryScript
    $deliveryBinding = @{runId=[Environment]::GetEnvironmentVariable('ArcBoxRunId','Machine'); attemptId=$attempt;
        release=$release; workerInstance=$worker.instance; bootUtc=$boot}
    try {
        $hyperVStep = Get-ArcBoxHyperVStep -Work $work -Boot $boot -Resume $true
        Write-ArcBoxJournal post-reboot INFO 'Verified the Hyper-V continuation checkpoint for this boot.' `
            -Operation 'Verify SYSTEM continuation checkpoint' -Durable -DetailedOnly -Detail @{
                task='ArcBox-PostReboot'; principal='SYSTEM'; workerInstance=$worker.instance; preparedBoot=$prepared;
                state='checkpoint-verified'; next=$hyperVStep
            }
        if ($hyperVStep -eq 'install') {
            Install-ArcBoxHyperV -Work $work -Boot $boot
            Write-ArcBoxHostEvent features ok
        }
    } catch {
        Write-ArcBoxHostEvent features failed (Get-ArcBoxHostFailureCode $_ 'windows-features') -Failure $_
        throw
    }
    if ($hyperVStep -in 'bcd-reboot','install') {
        $taskName = if ($hyperVStep -eq 'bcd-reboot') {'ArcBoxHyperVBcdReboot'} else {'ArcBoxHyperVReboot'}
        try {
            Invoke-ArcBoxOperation reboot 'Schedule client reboot' $taskName {
                Register-ArcBoxClientReboot -TaskName $taskName
            }
        } catch {
            Write-ArcBoxHostEvent reboot failed (Get-ArcBoxHostFailureCode $_ 'task-register') -Failure $_
            throw
        }
        Write-ArcBoxHostEvent reboot requested
        return
    }
    # Startup can precede vmms; wait only for service readiness, not for a desktop.
    (Get-Service -Name vmms).WaitForStatus('Running', (New-TimeSpan -Minutes 3))
    Assert-ArcBoxPostReboot -PreparedOnBoot $prepared -CurrentBoot $boot -HyperVRunning $true
    Write-ArcBoxHostEvent reboot ok
    Write-ArcBoxWindowsInventory DHCP,'Hyper-V',OpenSSH -AfterReboot
    $inputFile = Get-Content -LiteralPath (Join-Path $work 'Inputs.json') -Raw | ConvertFrom-Json
    $pins = Get-ArcBoxScriptPins -TemplateBaseUrl $artifactBase
    $sqlHelper = Join-Path $work 'testDefenderForSQL.ps1'
    $sqlModule = 'C:\ArcBox\SqlAdvancedThreatProtectionShell.psm1'
    # Revalidate the attachment and already-prepared drive before doing any guest work.
    Initialize-ArcBoxDataDrive -ExpectedId $inputFile.disk -VerifyOnly
    Assert-ArcBoxMachinePackages $inputFile.machinePackages
    Write-ArcBoxHostEvent post-reboot start
    Write-ArcBoxJournal post-reboot INFO 'Reviewed SYSTEM worker instance started on this boot.' `
        -Operation 'SYSTEM worker instance' -Detail $worker -DetailedOnly -Durable
    Invoke-ArcBoxCheckpoint $work dsc-common winget-setup {
        Invoke-ArcBoxLoggedScript 'ArcBox.Machine.ps1' 'Packages' {
            Install-ArcBoxMachinePackages -Packages $inputFile.machinePackages -Work $work
        }
    }
    Invoke-ArcBoxCheckpoint $work dsc-itpro dsc-config {
        Invoke-ArcBoxLoggedScript 'ArcBox.Machine.ps1' 'Hyper-V configuration' { Set-ArcBoxHyperVHost }
    }
    # Rehydrate the machine PATH even when the package checkpoints were already complete.
    $openSsh = Join-Path $env:SystemRoot 'System32\OpenSSH'
    if (-not (Test-Path -LiteralPath (Join-Path $openSsh 'ssh.exe') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $openSsh 'ssh-keygen.exe') -PathType Leaf)) {
        Stop-ArcBoxHostStep guest-access 'Windows OpenSSH Client is missing after reboot.'
    }
    $sshVersion = $null
    try { $sshVersion = Get-ArcBoxToolVersion (Join-Path $openSsh 'ssh.exe') '-V' '\AOpenSSH_for_Windows_(?<version>[0-9.p]+)(?:, [^\r\n]*)?\z' }
    catch { Write-Verbose 'OpenSSH Client version probe failed.' }
    $sshEvidence = if ($sshVersion) { "Installed version: $sshVersion." } else { 'Installed version not observed.' }
    Write-ArcBoxJournal features INFO "Windows OpenSSH Client executable is present after reboot. $sshEvidence" -DetailedOnly -Durable
    $env:Path = "$openSsh;" + [Environment]::GetEnvironmentVariable('Path', 'Machine') + ";$env:ProgramFiles\ArcBoxTools"
    $prepareWorkbook = {
        Invoke-ArcBoxCheckpoint $work workbook workbook {
            Invoke-ArcBoxLoggedScript 'MonitorWorkbookLogonScript.ps1' 'Workbook setup' {
                & (Join-Path $work 'MonitorWorkbookLogonScript.ps1')
            }
        }
    }
    Invoke-ArcBoxCheckpoint $work servers checkpoint {
        . (Join-Path $work 'ArcBox.Modules.ps1')
        $moduleRoot = Join-Path $env:ProgramFiles 'PowerShell\Modules'
        Set-ArcBoxProvisioningModulePath $moduleRoot
        $moduleLock = Read-ArcBoxModuleLock (Join-Path $work 'ArcBox.Modules.lock.json')
        foreach ($pin in Get-ArcBoxProvisioningPins $moduleLock) {
            $manifest = Join-Path $moduleRoot "$($pin.name)\$($pin.version)\$($pin.name).psd1"
            Invoke-ArcBoxOperation modules 'Import locked module' $pin.name {
                Import-ArcBoxProvisioningModule $pin $manifest $moduleRoot
            } -Version $pin.version -Repository 'Verified machine modules'
        }
        # Keep Az imports isolated above; nested setup also uses the inbox Windows modules.
        $windowsModules = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'
        $env:PSModulePath += ';' + $windowsModules
        Invoke-ArcBoxOperation modules 'Import Windows module' 'DhcpServer' {
            $dhcp = Import-Module -Name (Join-Path $windowsModules 'DhcpServer\DhcpServer.psd1') -SkipEditionCheck -PassThru -ErrorAction Stop
            $version = Get-ArcBoxVersionToken ([string]($dhcp | Where-Object Name -EQ DhcpServer).Version)
            $evidence = if ($version) { "Imported version: $version." } else { 'Imported version not observed.' }
            Write-ArcBoxJournal modules INFO "DhcpServer Windows module import returned successfully. $evidence" -DetailedOnly -Durable
        }
        Assert-ArcBoxPrivateScript $privateScript $pins['ArcServersLogonScript.ps1'].Sha256
        Assert-ArcBoxPrivateScript $sqlHelper $pins['testDefenderForSQL.ps1'].Sha256
        Assert-ArcBoxPrivateScript $sqlModule $pins['SqlAdvancedThreatProtectionShell.psm1'].Sha256
        # Preserve the upstream WorkshopPLUS lab credential for nested PowerShell Direct.
        $nestedWindowsUsername = "Administrator"
        $nestedWindowsPassword = "JS123!!"
        $credential = [pscredential]::new($nestedWindowsUsername,
            (ConvertTo-SecureString -String $nestedWindowsPassword -AsPlainText -Force))
        $nestedWindowsPassword = $null
        try {
            Invoke-ArcBoxLoggedScript 'ArcServersLogonScript.ps1' 'Nested guest setup' {
                & $privateScript -SqlHelperPath $sqlHelper -SqlHelperSha256 $pins['testDefenderForSQL.ps1'].Sha256 `
                    -WindowsCredential $credential -PrepareWorkbook $prepareWorkbook -DeliveryFacts $deliveryFacts
            }
        } finally {
            $credential.Password.Dispose()
        }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $work 'workbook.ok') -PathType Leaf)) {
        Stop-ArcBoxHostStep workbook 'Workbook completion checkpoint is missing; do not infer completion from the server checkpoint.'
    }
    $finished = (Get-Date).ToUniversalTime().ToString('o')
    $completion = [ordered]@{
        attempt = $attempt
        run = [Environment]::GetEnvironmentVariable('ArcBoxRunId', 'Machine')
        preparedOnBoot = $prepared
        boot = $boot
        completedAt = $finished
        worker = $worker
    }
    [IO.File]::WriteAllText((Join-Path $work 'post-reboot.pending'), ($completion | ConvertTo-Json -Compress))
    [IO.File]::Move((Join-Path $work 'post-reboot.pending'), (Join-Path $work 'post-reboot.ok'))
    Write-ArcBoxHostEvent post-reboot ok
    Write-ArcBoxJournal post-reboot INFO 'SYSTEM completion marker written for this attempt and boot. The six-guest handoff still requires independent verification.'
    $deliveryFacts.workspace = New-ArcBoxDeliveryObservation passed workspace-and-workbook-observed
    try { Get-ArcBoxDeliveryClientFacts $deliveryFacts }
    catch {
        Write-ArcBoxJournal post-reboot WARNING 'Client observations are incomplete. Missing checks cannot attest delivery.' `
            -Operation 'Collect factory checks' -Failure $_ -Milestone
    }
    try { Complete-ArcBoxLabDelivery $work $deliveryBinding $deliveryFacts 'succeeded' }
    catch {
        Write-ArcBoxJournal post-reboot ERROR 'Lab delivery report unavailable. Do not infer readiness from the SYSTEM completion marker.' `
            -Operation 'Lab delivery report' -Failure $_ -Milestone
    }
} catch {
    if ($entryPhase) {
        $receiptStatus = 'receipt-unavailable'
        try { $receiptStatus = Write-ArcBoxWorkerEntryFailure $entryPhase $entryStarted $entryInstance $boot $_ }
        catch { Write-Warning 'Private worker entry receipt could not be saved.' -WarningAction Continue }
        Write-Warning "SYSTEM worker entry stopped [$entryPhase]; $receiptStatus." -WarningAction Continue
        throw
    }
    Write-ArcBoxJournal post-reboot ERROR 'SYSTEM worker stopped. Unreached or externally dispatched stages are not verified; inspect the worker log and checkpoints.' `
        -Failure $_ -Operation 'SYSTEM startup worker' -LastConfirmed 'See the last completed checkpoint for this attempt.'
    Write-ArcBoxHostEvent post-reboot failed (Get-ArcBoxHostFailureCode $_ 'checkpoint') -Failure $_
    if ($deliveryBinding -and !(Test-Path -LiteralPath (Join-Path $work 'lab-delivery.json'))) {
        try { Complete-ArcBoxLabDelivery $work $deliveryBinding $deliveryFacts 'failed' }
        catch {
            Write-ArcBoxJournal post-reboot ERROR 'The failed provisioning attempt has no delivery report.' `
                -Operation 'Lab delivery report' -Failure $_ -Durable
        }
    }
    throw
} finally {
    if (!$entryPhase) { Invoke-ArcBoxDevLiveFlush }
    if ($lock) { $lock.Dispose() }
    if ($transcribing) {
        if (!$entryPhase) { Write-ArcBoxJournal post-reboot INFO 'End of observed SYSTEM worker activity.' -WorkshopRecap }
        try { Stop-Transcript | Out-Null }
        catch { Write-Warning 'The SYSTEM worker could not close its transcript; check the administrator journals.' -WarningAction Continue }
    }
}

# The local student handoff is published only on the normal path after worker cleanup.
$student07 = 'C:\ArcBox\Student07'
if (Test-Path -LiteralPath (Join-Path $student07 'instance.json') -PathType Leaf) {
    $pending07 = Join-Path $student07 ('.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $instance = Get-Content -Raw -LiteralPath (Join-Path $student07 'instance.json') | ConvertFrom-Json
        if ($instance.release -cne $release -or $instance.labInstanceId -cnotmatch '\A[a-f0-9]{32}\z') {
            throw 'Foreign Student07 instance.'
        }
        $marker07 = @{labInstanceId=$instance.labInstanceId;release=$release;bootUtc=$boot;completedUtc=$finished}
        $baselinePath = Join-Path $work 'student07-baseline.json'
        if (Test-Path -LiteralPath $baselinePath -PathType Leaf) {
            try {
                $file = Get-Item -LiteralPath $baselinePath -Force -ErrorAction Stop
                if ($file.Length -gt 1024 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw 'Unexpected Student07 baseline source.'
                }
                $source = Get-Content -Raw -LiteralPath $baselinePath -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                if ($source.run -cne $completion.run -or $source.attempt -cne $attempt -or $source.release -cne $release -or
                    !$source.observedUtc -or [datetimeoffset]$source.observedUtc -lt [datetimeoffset]$boot -or
                    [datetimeoffset]$source.observedUtc -gt [datetimeoffset]$finished -or $source.proxyActive -isnot [bool] -or
                    $source.arcConnected -isnot [array] -or
                    @($source.arcConnected | Where-Object { $_ -cnotin 'arcbox-win2k25','arcbox-ubuntu-01' }).Count) {
                    throw 'Student07 baseline is foreign or outside this boot.'
                }
                $marker07.baseline = @{
                    observedUtc = ([datetimeoffset]$source.observedUtc).UtcDateTime.ToString('o')
                    proxyActive = $source.proxyActive
                    arcConnected = @($source.arcConnected | Sort-Object -Unique)
                }
            } catch {
                Write-ArcBoxJournal post-reboot WARNING 'Student 07 baseline could not be linked to this worker.' -Durable
            }
        }
        [IO.File]::WriteAllText($pending07, ($marker07 | ConvertTo-Json -Compress))
        [IO.File]::Move($pending07, (Join-Path $student07 'worker-finished.json'), $false)
    } catch {
        Write-ArcBoxJournal post-reboot WARNING 'Student 07 checkpoint unavailable; no learner check is inferred.'
    } finally {
        [IO.File]::Delete($pending07)
    }
}
