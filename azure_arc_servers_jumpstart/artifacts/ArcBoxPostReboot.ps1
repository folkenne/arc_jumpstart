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

function Get-ArcBoxRecoveryTrialTarget($Catalog, [string]$Run) {
    $target = $Catalog.target
    if (!$target -or $target.runId -cne $Run -or $Run -cnotmatch '\A[a-f0-9]{32}\z' -or
        $target.group -cnotmatch '\Arg-arcbox-itpro-r[0-9]{4}\z' -or $target.group -ceq 'rg-arcbox-itpro-r0031' -or
        $target.subscription -cnotmatch '\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z' -or $target.region -cne 'swedencentral') {
        throw 'Recovery witness variant has no bound trial target.'
    }
    $scope = Get-ArcBoxDevLiveMachineScope
    if (!$scope.system -or $scope.group -ine $target.group -or $scope.subscription -ine $target.subscription) {
        throw 'Recovery trial is outside its proposed SYSTEM deployment scope.'
    }
    $compute = Read-ArcBoxMetadataJson '/metadata/instance/compute?api-version=2021-11-01'
    if ($compute.subscriptionId -ine $scope.subscription -or $compute.resourceGroupName -ine $scope.group -or
        $compute.location -ine $target.region -or $compute.azEnvironment -ine 'AzurePublicCloud' -or
        $compute.name -ine 'ArcBox-Client' -or $compute.vmId -inotmatch '\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z') {
        throw 'Recovery trial VM metadata does not match the proposed deployment scope.'
    }
    $machine = [guid]::Empty
    $value = Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -ErrorAction Stop
    if (![guid]::TryParse($value,[ref]$machine) -or $machine -eq [guid]::Empty) {
        throw 'Recovery trial machine identity could not be verified.'
    }
    @{group=$scope.group; subscription=$scope.subscription;vmId=([guid]$compute.vmId).ToString('D');
        machineHash=(Get-ArcBoxDevLiveHash ([Text.Encoding]::ASCII.GetBytes($machine.ToString('D'))))}
}

function Test-ArcBoxRecoveryTrialBootFence([ValidatePattern('\A[a-f0-9]{32}\z')][string]$Nonce) {
    $registry = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine','Registry64')
    try {
        $key = $registry.OpenSubKey("SOFTWARE\ArcBox-DeferredReboot-$Nonce")
        if (!$key) { return $false }
        try {
            if ($key.GetValue('Nonce') -cne $Nonce) { throw 'Recovery trial boot fence is inconsistent.' }
            return $true
        } finally { $key.Dispose() }
    } finally { $registry.Dispose() }
}

function Request-ArcBoxRecoveryTrialRestart($Binding) {
    $PSNativeCommandUseErrorActionPreference = $false
    $comment = "ArcBox recovery trial run $($Binding.runId) attempt $($Binding.attemptId)"
    & "$env:SystemRoot\System32\shutdown.exe" /r /t 0 /d p:4:1 /c $comment
    if ($LASTEXITCODE -ne 0) {
        Stop-ArcBoxHostStep reboot-pending "Recovery trial restart request failed (exit $LASTEXITCODE); do not repeat it."
    }
}

function Invoke-ArcBoxRecoveryTrialGate([string]$Work, $Binding, $Technical, $ServerProof, $Target, $Witness) {
    try {
        if (!$Technical -or !$Technical.completedOnBootUtc -or !$Binding.bootUtc -or
            $Binding.attemptId -cnotmatch '\A[a-f0-9]{32}\z' -or $Binding.release -cnotmatch '\A[a-f0-9]{40}\z') {
            throw 'Recovery trial requires bound technical completion and boot evidence.'
        }
        foreach ($field in 'runId','attemptId','release') {
            if ($Binding[$field] -cne $Technical[$field]) { throw 'Recovery trial has foreign technical completion.' }
        }
        if (!(Test-Path -LiteralPath (Join-Path $Work 'servers-proof.json') -PathType Leaf -ErrorAction Stop) -or
            !(Test-Path -LiteralPath (Join-Path $Work 'workbook.ok') -PathType Leaf -ErrorAction Stop) -or
            (Test-Path -LiteralPath (Join-Path $Work 'lab-delivery.json') -ErrorAction Stop)) {
            throw 'Recovery trial requires completed effects and no terminal report.'
        }
        $originalBoot = [datetimeoffset]$Technical.completedOnBootUtc
        if ([datetimeoffset]$Technical.bootUtc -ne $originalBoot -or [datetimeoffset]$ServerProof.bootUtc -ne $originalBoot) {
            throw 'Recovery trial requires servers evidence and technical completion on the same initial boot.'
        }
        $currentBoot = [datetimeoffset]$Binding.bootUtc
        $proofHash = (Get-FileHash -LiteralPath (Join-Path $Work 'post-reboot.ok') -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        $claimPath = Join-Path $Work 'recovery-trial.consumed.json'
        $claim = Read-ArcBoxPrivateRecord $claimPath
        if ($claim) {
            if ($claim.schemaVersion -ne 1 -or $claim.consumed -isnot [bool] -or !$claim.consumed -or
                $claim.runId -cne $Binding.runId -or $claim.attemptId -cne $Binding.attemptId -or $claim.release -cne $Binding.release -or
                $claim.group -ine $target.group -or $claim.subscription -ine $target.subscription -or
                $claim.machineHash -cne $target.machineHash -or $claim.technicalSha256 -cne $proofHash -or
                !$claim.bootUtc -or [datetimeoffset]$claim.bootUtc -ne $originalBoot -or
                $claim.nonce -cnotmatch '\A[a-f0-9]{32}\z') {
                throw 'Recovery trial claim does not match the same machine, attempt, boot and effect.'
            }
            # The fence is never consumed by shutdown. Only a later boot with no fence may deliver.
            if ($currentBoot -le $originalBoot -or (Test-ArcBoxRecoveryTrialBootFence $claim.nonce)) {
                Write-ArcBoxJournal post-reboot WARNING 'Recovery trial already consumed. Delivery waits for a verified later boot.' -Durable
                return $true
            }
        } elseif ($currentBoot -ne $originalBoot) {
            throw 'Recovery trial was not claimed on the boot that completed provisioning.'
        }
        $serversHash = (Get-FileHash -LiteralPath (Join-Path $Work 'servers-proof.json') -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        $workbookHash = (Get-FileHash -LiteralPath (Join-Path $Work 'workbook.dispatch.json') -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        if ($claim) {
            if ($claim.serversProofSha256 -isnot [string] -or $serversHash -cne $claim.serversProofSha256) {
                throw 'Recovery trial servers-proof.json does not match the consumed claim.'
            }
            if ($claim.workbookDispatchSha256 -isnot [string] -or $workbookHash -cne $claim.workbookDispatchSha256) {
                throw 'Recovery trial workbook.dispatch.json does not match the consumed claim.'
            }
            return $claim
        }
        $prefix = Seal-ArcBoxWitness -Witness $Witness -Mode 'before-claim'
        $nonce = [guid]::NewGuid().ToString('N')
        New-ArcBoxRebootWitness $nonce
        $claim = [ordered]@{
            schemaVersion=1; consumed=$true; runId=$Binding.runId; attemptId=$Binding.attemptId; release=$Binding.release
            group=$target.group; subscription=$target.subscription; machineHash=$target.machineHash
            bootUtc=$Technical.completedOnBootUtc; technicalSha256=$proofHash; serversProofSha256=$serversHash
            workbookDispatchSha256=$workbookHash; nonce=$nonce; consumedUtc=[datetime]::UtcNow.ToString('o'); witnessB0=$prefix
        }
        Write-ArcBoxPrivateRecord $claimPath $claim
        Write-ArcBoxJournal post-reboot WARNING 'Recovery trial consumed after durable technical completion; requesting one restart before delivery.' -Durable
        Request-ArcBoxRecoveryTrialRestart $Binding
        return $true
    } catch {
        $_.Exception.Data['ArcBoxRecoveryPending'] = $true
        throw
    }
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
$witness = $null
$original = $null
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
    $witnessScript = Join-Path $work 'ArcBox.RecoveryWitness.ps1'
    Assert-ArcBoxPrivateScript $witnessScript $pins['ArcBox.RecoveryWitness.ps1'].Sha256
    . $witnessScript
    $catalogPath = Join-Path $work 'ArcBox.RecoveryWitness.catalog.json'
    Assert-ArcBoxPrivateScript $catalogPath $pins['ArcBox.RecoveryWitness.catalog.json'].Sha256
    $catalog = Read-ArcBoxWitnessCatalog ([IO.File]::ReadAllBytes($catalogPath))
    $trialTarget = Get-ArcBoxRecoveryTrialTarget $catalog $deliveryBinding.runId
    if ($trialTarget.vmId -ine $admission.vmId) { throw 'Recovery witness VM does not match Bootstrap admission.' }
    $witnessTuple = [ordered]@{vmId=$trialTarget.vmId;machineHash=$trialTarget.machineHash;run=$deliveryBinding.runId
        attempt=$attempt;revision=$release;workbookDeployment="arcbox-workbook-$attempt";hostTask='\ArcBox-PostReboot'}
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
    if ($recovered -and !$technical) { throw 'Recovery witness continuation requires bound technical completion.' }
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
                & $workbookScript -Witness $witness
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
                    Write-ArcBoxWitnessAttempt -Witness $witness -Site 'servers-caller'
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
        $witness = Open-ArcBoxWitness $work -Role 'opening' -Tuple $witnessTuple -MeasuredBoot ([datetimeoffset]$boot) -Sites $catalog.sites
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
    $stopPhase = 'recovery-trial'
    $boundClaim = Invoke-ArcBoxRecoveryTrialGate $work $deliveryBinding $technical $serverProof $trialTarget $witness
    if ($boundClaim -eq $true) { return }
    $stopPhase = 'verify-delivery'
    if ($recovered) {
        $witness = Open-ArcBoxWitness $work -Role 'continuation' -Tuple $witnessTuple -MeasuredBoot ([datetimeoffset]$boot) `
            -Sites $catalog.sites -ClaimPrefix $boundClaim.witnessB0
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
    try {
        if ($witness -and $witness.role -ceq 'continuation') {
            Seal-ArcBoxWitness -Witness $witness -Mode 'exit'
        }
    } catch {
        if (!$original) { throw }
        Write-Warning 'Continuation witness exit seal was not persisted; preserve the original worker failure.' -WarningAction Continue
    } finally {
        try { if ($witness) { $witness.stream.Dispose() } }
        finally {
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
    }
}

