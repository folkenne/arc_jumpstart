$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

# The entry receipt must not depend on either helper, the pinned engine, or the journal.
function Save-ArcBoxWorkerEntryReceipt([string]$Directory, [System.Collections.IDictionary]$Receipt, [switch]$Unhandled) {
    $key = if ($Receipt.bootUtc) {
        ([datetimeoffset]$Receipt.bootUtc).UtcDateTime.ToString('yyyyMMddTHHmmssZ',[Globalization.CultureInfo]::InvariantCulture)
    } else { 'unknown-boot' }
    $entryPath = Join-Path $Directory "worker-entry-failure-$key.json"
    if ($Unhandled -and (Test-Path -LiteralPath $entryPath)) { return 'existing-entry-receipt-preserved' }
    $path = if ($Unhandled) { Join-Path $Directory "worker-stop-$key.json" } else { $entryPath }
    if (Test-Path -LiteralPath $path) { return 'existing-receipt-preserved' }
    if (@(Get-ChildItem -LiteralPath $Directory -Filter 'worker-*.json' -File -Force -ErrorAction Stop |
        Where-Object Name -Match '\Aworker-(entry-failure|stop)-').Count -ge 16) {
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
    [System.Management.Automation.ErrorRecord]$Failure, [switch]$Unhandled) {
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
        schemaVersion=1; kind=$(if ($Unhandled) {'arcbox-worker-stop'} else {'arcbox-worker-entry-failure'});
        phase=$Phase; principal='SYSTEM'; workerInstance=$Instance
        computerName=$(if ($env:COMPUTERNAME -cmatch '\A[A-Za-z0-9-]{1,63}\z') { $env:COMPUTERNAME })
        processId=$PID; startedUtc=$StartedUtc; observedUtc=[datetime]::UtcNow.ToString('o'); bootUtc=$BootUtc
        attemptId=$id; runId=$(if ($run -cmatch '\A[a-f0-9]{32}\z') { $run }); release=$revision
        engineVersion=$PSVersionTable.PSVersion.ToString()
        exceptionType=$(if ($type -cmatch '\A[A-Za-z0-9_.]{1,170}\z') { $type })
        line=$Failure.InvocationInfo.ScriptLineNumber
    }
    if ($Unhandled) { $receipt.reason = Get-ArcBoxHostFailureCode $Failure 'checkpoint' }
    Save-ArcBoxWorkerEntryReceipt $dir $receipt -Unhandled:$Unhandled
}

$entryPhase = 'load-host-helper'
$stopPhase = 'startup'
$entryStarted = [datetime]::UtcNow.ToString('o')
$entryInstance = [guid]::NewGuid().ToString('N')
$boot = $null
$lock = $null
$transcribing = $false
$deliveryBinding = $null
$deliveryFacts = @{}
$serverProof = $null
$serversDispatched = $false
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
    $lock = Enter-ArcBoxWorkerLock $work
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
    $stopPhase = 'verify-startup'
    Assert-ArcBoxStartupTask $work
    $admission = Read-ArcBoxPrivateRecord (Join-Path $work 'bootstrap-admission.json') 16384
    $ready = Read-ArcBoxBootstrapReady $work $admission
    if (!$ready -or $ready.attemptId -cne $attempt -or $ready.release -cne $release -or
        $ready.runId -cne [Environment]::GetEnvironmentVariable('ArcBoxRunId','Machine')) {
        Stop-ArcBoxHostStep task-dispatch 'Bootstrap did not hand off this worker attempt.'
    }
    $prepared = $ready.bootUtc
    Assert-ArcBoxPostReboot -PreparedOnBoot $prepared -CurrentBoot $boot -HyperVRunning $true
    $resumeEvidence = @{task='ArcBox-PostReboot'; principal='SYSTEM'; workerInstance=$worker.instance;
        preparedBoot=$prepared; state='entry-verified'}
    Write-ArcBoxJournal post-reboot INFO 'Verified SYSTEM startup task and a boot later than Bootstrap preparation.' `
        -Operation 'Verify SYSTEM continuation entry' -Detail $resumeEvidence -Durable -DetailedOnly
    $pins = Get-ArcBoxScriptPins -TemplateBaseUrl $artifactBase
    $deliveryScript = Join-Path $work 'ArcBox.LabDelivery.ps1'
    Assert-ArcBoxPrivateScript $deliveryScript $pins['ArcBox.LabDelivery.ps1'].Sha256
    . $deliveryScript
    $deliveryBinding = @{runId=[Environment]::GetEnvironmentVariable('ArcBoxRunId','Machine'); attemptId=$attempt;
        release=$release; workerInstance=$worker.instance; bootUtc=$boot}
    $stopPhase = 'read-completion'
    $terminal = Read-ArcBoxTerminalLabDelivery $work $deliveryBinding
    $technicalPath = Join-Path $work 'post-reboot.ok'
    $technical = Read-ArcBoxTechnicalCompletion $technicalPath $deliveryBinding
    $serverProofPath = Join-Path $work 'servers-proof.json'
    $serversIntentPath = Join-Path $work 'servers.started'
    $serverProof = Read-ArcBoxServersProof $serverProofPath $deliveryBinding
    $serversDone = [bool]$serverProof
    $serversInterrupted = !$serversDone -and (Test-Path -LiteralPath $serversIntentPath -ErrorAction Stop)
    if ($technical -and !$serversDone) {
        throw 'Technical completion or the required servers checkpoint is missing its bound proof.'
    }
    if ($technical -and ($technical.workerInstance -cne $serverProof.workerInstance -or
        $technical.serverStartedUtc -cne $serverProof.serverStartedUtc -or
        @($serverProof.guests.Keys | Where-Object { $technical.guests[$_] -cne $serverProof.guests[$_] }).Count)) {
        throw 'The worker completion does not match the bound server result.'
    }
    if ($terminal) {
        Update-ArcBoxDesktopDelivery $work $terminal
        if ($technical) { Write-ArcBoxStudentCompletion $work $technical $terminal }
        return
    }
    $recovered = $serversDone
    if (!$recovered -and !$serversInterrupted) {
        $stopPhase = 'hyperv-transition'
        Write-ArcBoxJournal artifacts INFO 'Loading the PowerShell 7 lab profile.' -Owner 'PSProfile.ps1'
        try { . (Join-Path $PSHOME 'Profile.ps1') }
        catch {
            Write-ArcBoxJournal artifacts ERROR 'PowerShell 7 lab profile stopped before the startup worker could continue.' `
                -Owner 'PSProfile.ps1' -Failure $_ -Operation 'Load PowerShell lab profile'
            throw
        }
        Write-ArcBoxJournal artifacts INFO 'PowerShell 7 lab profile loaded.' -Owner 'PSProfile.ps1'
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
        if ($hyperVStep -ceq 'servicing-pending') {
            Write-ArcBoxJournal reboot WARNING 'Servicing remains pending. Observe a later boot; no second servicing restart was requested.' -Durable
            return
        }
        if ($hyperVStep -in 'bcd-reboot','install') {
            $taskName = if ($hyperVStep -eq 'bcd-reboot') {'ArcBoxHyperVBcdReboot'} else {'ArcBoxHyperVReboot'}
            try {
                Invoke-ArcBoxOperation reboot 'Schedule client reboot' $taskName {
                    Register-ArcBoxClientReboot -TaskName $taskName -Work $work -Boot $boot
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
        Write-ArcBoxHostEvent reboot ok
        Write-ArcBoxWindowsInventory DHCP,'Hyper-V',OpenSSH -AfterReboot
        $inputFile = Get-Content -LiteralPath (Join-Path $work 'Inputs.json') -Raw | ConvertFrom-Json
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
    $stopPhase = 'workbook-and-servers'
    $workbookScript = Join-Path $work 'MonitorWorkbookLogonScript.ps1'
    Assert-ArcBoxPrivateScript $workbookScript $pins['MonitorWorkbookLogonScript.ps1'].Sha256
    $workbookProgress = @{invoked=$false}
    $prepareWorkbook = {
        $workbookProgress.invoked = $true
        try {
            Invoke-ArcBoxLoggedScript 'MonitorWorkbookLogonScript.ps1' 'Workbook setup' {
                & $workbookScript
            }
        } catch {
            $workbookProgress.failure = $_
            Write-ArcBoxJournal workbook WARNING 'Workbook is not verified; independent guest work is not replayed.' -Failure $_ -Durable
        }
    }
    $observeWorkbook = { & $workbookScript -ObserveOnly }
    $sqlHelper = Join-Path $work 'testDefenderForSQL.ps1'
    $sqlModule = 'C:\ArcBox\SqlAdvancedThreatProtectionShell.psm1'
    $serverAction = {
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
            if ($recovered) {
                Get-ArcBoxDeliveryRecoveryFacts $work $technical $credential $pins $observeWorkbook $deliveryFacts
            } else {
                Invoke-ArcBoxLoggedScript 'ArcServersLogonScript.ps1' 'Nested guest setup' {
                    & $privateScript -SqlHelperPath $sqlHelper -SqlHelperSha256 $pins['testDefenderForSQL.ps1'].Sha256 `
                        -WindowsCredential $credential -PrepareWorkbook $prepareWorkbook -DeliveryFacts $deliveryFacts
                }
                $guestIds = @{}
                foreach ($guest in Get-ArcBoxDeliveryGuestInventory) { $guestIds[$guest.Name] = ([guid]$guest.Id).ToString('D') }
                if ($guestIds.Count -ne 6) { throw 'Cannot bind technical completion to the six provisioned guests.' }
                $proof = $deliveryBinding.Clone()
                $proof.kind = 'arcbox-servers-proof'
                $proof.schemaVersion = 1
                $proof.serverStartedUtc = $worker.startedAt
                $proof.processId = $worker.processId
                $proof.completedUtc = [datetime]::UtcNow.ToString('o')
                $proof.guests = $guestIds
                if ($deliveryFacts.proxy.repair) { $proof.proxyRepair = $deliveryFacts.proxy.repair }
                Write-ArcBoxPrivateRecord $serverProofPath $proof
            }
        } finally {
            $credential.Password.Dispose()
        }
    }
    if ($serversInterrupted) {
        try {
            $dispatch = Read-ArcBoxPrivateRecord (Join-Path $work 'workbook.dispatch.json')
            if ($dispatch) {
                if ($dispatch.run -cne $deliveryBinding.runId -or $dispatch.attempt -cne $deliveryBinding.attemptId -or
                    $dispatch.release -cne $deliveryBinding.release) {
                    Stop-ArcBoxHostStep workbook 'The workbook dispatch is not bound to this attempt.'
                }
                & $observeWorkbook
            }
        } catch {
            Write-ArcBoxJournal workbook WARNING 'The workbook dispatch could not be read or verified; servers will not be replayed.' `
                -Failure $_ -Durable
        }
        Stop-ArcBoxHostStep servers-intent-without-proof 'Servers intent has no bound terminal proof. Do not replay servers.'
    }
    if (!$recovered) {
        Write-ArcBoxPrivateRecord $serversIntentPath $deliveryBinding
        Write-ArcBoxHostEvent servers start
        $serversDispatched = $true
        try {
            & $serverAction
            $serverProof = Read-ArcBoxServersProof $serverProofPath $deliveryBinding
            if (!$serverProof) { throw 'Nested guest setup did not publish its bound terminal proof.' }
            Write-ArcBoxHostEvent servers ok
        } catch {
            Write-ArcBoxHostEvent servers failed (Get-ArcBoxHostFailureCode $_ 'checkpoint') -Failure $_
            throw
        }
    }
    if (!$technical) {
        if (!$workbookProgress.invoked) { & $prepareWorkbook }
        if ($workbookProgress.failure) { throw $workbookProgress.failure }
        if (!$serverProof -or !(Test-Path -LiteralPath (Join-Path $work 'workbook.ok') -PathType Leaf)) {
            Stop-ArcBoxHostStep workbook 'Technical completion requires both the bound server result and the exact workbook.'
        }
        $technical = @{} + $serverProof
        $technical.completedUtc = [datetime]::UtcNow.ToString('o')
        # Preserve the fields consumed by readers of the technical checkpoint.
        $technical.attempt = $technical.attemptId
        $technical.run = $technical.runId
        $technical.boot = $technical.bootUtc
        $technical.completedAt = $technical.completedUtc
        $technical.preparedOnBoot = $prepared
        $technical.worker = @{instance=$technical.workerInstance; processId=$serverProof.processId;
            startedAt=$technical.serverStartedUtc; release=$technical.release}
        $technical.completedOnBootUtc = $boot
        Write-ArcBoxPrivateRecord $technicalPath $technical
        Write-ArcBoxHostEvent post-reboot ok
    }
    $stopPhase = 'verify-delivery'
    if ($recovered) {
        Write-ArcBoxJournal post-reboot INFO 'Re-observing factory checks on the current boot; historical technical completion keeps its original time.' `
            -Detail @{technicalBoot=$technical.bootUtc;technicalCompletedUtc=$technical.completedUtc;observationBoot=$boot} -DetailedOnly -Durable
        & $serverAction
    }
    else {
        $deliveryFacts.workspace = New-ArcBoxDeliveryObservation passed workspace-and-workbook-observed
        Get-ArcBoxDeliveryClientFacts $deliveryFacts
    }
    $report = Complete-ArcBoxAvailableDelivery $work $deliveryBinding $deliveryFacts -Recovered:$recovered
    if ($report) { Write-ArcBoxStudentCompletion $work $technical $report }
} catch {
    $original = $_
    $failedPhase = if ($entryPhase) { $entryPhase } else { $stopPhase }
    $receiptStatus = 'receipt-unavailable'
    try { $receiptStatus = Write-ArcBoxWorkerEntryFailure $failedPhase $entryStarted $entryInstance $boot $original -Unhandled:(!$entryPhase) }
    catch { Write-Warning 'Private worker receipt could not be saved.' -WarningAction Continue }
    Write-Warning "SYSTEM worker stopped [$failedPhase]; $receiptStatus." -WarningAction Continue
    if (!$entryPhase) {
        try {
            $mayRecover = $original.Exception.Data['ArcBoxRecoveryPending'] -or [bool]$serverProof
            $level = if ($mayRecover) { 'WARNING' } else { 'ERROR' }
            Write-ArcBoxJournal post-reboot $level 'SYSTEM worker stopped. The report or dependent stages are not verified.' `
                -Failure $original -Operation 'SYSTEM startup worker' -LastConfirmed 'See the last completed checkpoint for this attempt.' -Durable
            if (!$mayRecover) {
                Write-ArcBoxHostEvent post-reboot failed (Get-ArcBoxHostFailureCode $original 'checkpoint') -Failure $original
                if ($deliveryBinding -and $serversDispatched -and
                    !(Test-Path -LiteralPath (Join-Path $work 'lab-delivery.json'))) {
                    Complete-ArcBoxLabDelivery $work $deliveryBinding $deliveryFacts 'failed'
                }
            }
        } catch {
            Write-Warning 'Worker stop diagnostics could not be completed; preserve the original error.' -WarningAction Continue
        }
    }
    throw
} finally {
    if (!$entryPhase) {
        try { Invoke-ArcBoxDevLiveFlush }
        catch { Write-Warning 'The worker could not flush optional Live evidence.' -WarningAction Continue }
    }
    if ($lock) { $lock.Dispose() }
    if ($transcribing) {
        try {
            if (!$entryPhase) { Write-ArcBoxJournal post-reboot INFO 'End of observed SYSTEM worker activity.' -WorkshopRecap }
            Stop-Transcript | Out-Null
        }
        catch { Write-Warning 'The SYSTEM worker could not close its transcript; check the administrator journals.' -WarningAction Continue }
    }
}

