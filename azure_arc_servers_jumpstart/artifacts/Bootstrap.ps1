param (
    [string]$adminUsername,
    [string]$spnTenantId,
    [string]$spnAuthority,
    [string]$subscriptionId,
    [string]$resourceGroup,
    [string]$acceptEula,
    [string]$azureLocation,
    [string]$stagingStorageAccountName,
    [string]$workspaceName,
    [string]$templateBaseUrl,
    [string]$rdpPort,
    [string]$sshPort,
    [string]$changeTrackingDCR,
    [string]$vmInsightsDCR,
    [string]$dataDiskIdBase64,
    [string]$bootstrapOptionsBase64
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$PSDefaultParameterValues['Invoke-WebRequest:UseBasicParsing'] = $true
$PSDefaultParameterValues['Invoke-WebRequest:TimeoutSec'] = 120
$earlyStage = 'reviewed source and access checks'
$startupRun = $env:ARCBOX_CSE_STARTUP_RUN
$startupAttempt = $env:ARCBOX_CSE_STARTUP_ATTEMPT
$resume = $env:ARCBOX_BOOTSTRAP_RESUME -ceq '1'
$startupRoot = $null
$lock = $null
try {
if ($startupRun -cnotmatch '\A[a-f0-9]{32}\z' -or $startupAttempt -cnotmatch '\A[a-f0-9]{32}\z' -or
    [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-18') {
    throw 'Bootstrap requires an admitted SYSTEM startup.'
}
Remove-Item Env:ARCBOX_CSE_STARTUP_RUN, Env:ARCBOX_CSE_STARTUP_ATTEMPT
if ($resume) { Remove-Item Env:ARCBOX_BOOTSTRAP_RESUME }
if ($templateBaseUrl -cnotmatch '\Ahttps://raw\.githubusercontent\.com/folkenne/arc_jumpstart/[a-f0-9]{40}/azure_arc_servers_jumpstart/\z') {
    throw 'Supply the full commit SHA of the reviewed Level Up artifacts.'
}
if ($rdpPort -ne '3389') { throw 'Workshop access requires RDP port 3389.' }
$earlyStage = 'loading the shared helper'
. (Join-Path $PSScriptRoot 'ArcBox.Host.ps1')
$earlyStage = 'checking and claiming the attempt'
$attempt = $startupAttempt
$work = Split-Path -Parent (Get-ArcBoxPrivateScriptPath -Attempt $attempt)
$startupRoot = Split-Path -Parent $work
if ($PSScriptRoot -ine $work) { Stop-ArcBoxHostStep private-config 'Bootstrap is outside the private attempt.' }
$lock = Enter-ArcBoxWorkerLock $work
$admission = Read-ArcBoxPrivateRecord (Join-Path $work 'bootstrap-admission.json') 16384
$clientBoot = Get-ArcBoxBootTime
if (!$admission -or $admission.runId -cne $startupRun -or $admission.attemptId -cne $attempt -or
    $admission.release -cne $templateBaseUrl.Split('/')[5] -or !$admission.bootUtc -or
    (Read-ArcBoxBootstrapReady $work $admission)) {
    Stop-ArcBoxHostStep checkpoint 'Bootstrap input or prior completion does not match the admission.'
}
foreach ($arg in $PSBoundParameters.Keys) {
    if ($admission.arguments.$arg -cne $PSBoundParameters[$arg]) {
        Stop-ArcBoxHostStep checkpoint 'Bootstrap arguments differ from the admitted input.'
    }
}
Assert-ArcBoxStartupTask $work
$resumeClaim = Read-ArcBoxPrivateRecord (Join-Path $work 'bootstrap-resume.json')
if (($resume -and (!$resumeClaim -or $resumeClaim.runId -cne $startupRun -or $resumeClaim.attemptId -cne $attempt -or
        $resumeClaim.release -cne $admission.release -or $resumeClaim.bootUtc -cne $clientBoot -or
        [datetimeoffset]$clientBoot -le [datetimeoffset]$admission.bootUtc)) -or
    (!$resume -and ($resumeClaim -or $clientBoot -cne $admission.bootUtc))) {
    Stop-ArcBoxHostStep checkpoint 'Bootstrap resume requires a consumed admission on a later boot.'
}
$recordedAttempt = [Environment]::GetEnvironmentVariable('ArcBoxAttemptId', 'Machine')
if ($recordedAttempt -and (!$resume -or $recordedAttempt -cne $attempt)) {
    Stop-ArcBoxHostStep checkpoint 'A foreign or already claimed Bootstrap attempt exists.'
}
$claim = Join-Path (Split-Path -Parent $work) 'bootstrap.started'
foreach ($record in @(@{path=$claim; text=$attempt},@{path=(Join-Path $startupRoot "bootstrap-entry-$attempt"); text="$startupRun/$attempt"})) {
    if ($resume -and (Test-Path -LiteralPath $record.path -ErrorAction Stop)) {
        $file = Get-Item -LiteralPath $record.path -Force -ErrorAction Stop
        if ($file -isnot [IO.FileInfo] -or $file.Attributes -band [IO.FileAttributes]::ReparsePoint -or
            $file.Length -ne $record.text.Length -or [IO.File]::ReadAllText($file.FullName) -cne $record.text) {
            Stop-ArcBoxHostStep checkpoint 'An existing Bootstrap receipt does not match the admission.'
        }
    } else {
        Write-ArcBoxDevLiveBytes $record.path ([Text.Encoding]::ASCII.GetBytes($record.text)) -RequireNew
    }
}
[Environment]::SetEnvironmentVariable('ArcBoxAttemptId', $attempt, 'Machine')

$earlyStage = 'preparing protected paths and the transcript'
[System.Environment]::SetEnvironmentVariable('adminUsername', $adminUsername, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('spnTenantId', $spnTenantId, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('spnAuthority', $spnAuthority, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('SPN_TENANT_ID', $spnTenantId, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('SPN_AUTHORITY', $spnAuthority, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('resourceGroup', $resourceGroup, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('ACCEPT_EULA', $acceptEula, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('subscriptionId', $subscriptionId, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('azureLocation', $azureLocation, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('stagingStorageAccountName', $stagingStorageAccountName, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('workspaceName', $workspaceName, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('templateBaseUrl', $templateBaseUrl, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('ArcBoxDir', "C:\ArcBox", [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('changeTrackingDCR', $changeTrackingDCR, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable('vmInsightsDCR', $vmInsightsDCR, [System.EnvironmentVariableTarget]::Machine)

# Creating ArcBox path
Write-Output "Creating ArcBox path"
$Env:ArcBoxDir = "C:\ArcBox"
$Env:ArcBoxDscDir = "$Env:ArcBoxDir\DSC"
$Env:ArcBoxLogsDir = "$Env:ArcBoxDir\Logs"
$Env:ArcBoxVMDir = "F:\Virtual Machines"
$Env:ArcBoxKVDir = "$Env:ArcBoxDir\KeyVault"
$Env:ArcBoxIconDir = "$Env:ArcBoxDir\Icons"
$Env:agentScript = "$Env:ArcBoxDir\agentScript"
$Env:ToolsDir = "C:\Tools"
$Env:tempDir = "C:\Temp"

New-Item -Path $Env:ArcBoxDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxDscDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxLogsDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxKVDir -ItemType directory -Force
New-Item -Path $Env:ArcBoxIconDir -ItemType directory -Force
New-Item -Path $Env:ToolsDir -ItemType Directory -Force
New-Item -Path $Env:tempDir -ItemType directory -Force
New-Item -Path $Env:agentScript -ItemType directory -Force

$hostHelper = Join-Path $Env:ArcBoxDir 'ArcBox.Host.ps1'
Protect-ArcBoxDirectory -Path $Env:ArcBoxDir -LabRead
Protect-ArcBoxDirectory -Path $Env:ArcBoxLogsDir
Initialize-ArcBoxJournalLayout -Root $Env:ArcBoxLogsDir
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'ArcBox.Host.ps1') -Destination $hostHelper -Force

[Environment]::SetEnvironmentVariable('ArcBoxRunId', $null, 'Machine')
$transcript = Join-Path $Env:ArcBoxLogsDir 'Bootstrap.log'
Start-Transcript -Path $transcript -Append | Out-Null
} catch {
    if ($lock) { $lock.Dispose() }
    $type = $_.Exception.GetType().Name
    $line = $_.InvocationInfo.ScriptLineNumber
    if ($startupRoot) {
        try {
            [IO.File]::WriteAllText((Join-Path $startupRoot "bootstrap-early-$startupAttempt.log"),
                "Bootstrap stopped during $earlyStage ($type, line $line).")
        } catch { Write-Warning 'The private early startup detail could not be written.' -WarningAction Continue }
    }
    Write-Warning "Bootstrap stopped before the journal initialized: $earlyStage ($type, line $line). Check the Bootstrap extension handler output; do not replay an existing claim." -WarningAction Continue
    throw "Bootstrap could not initialize ($earlyStage). See the Bootstrap extension handler output."
}
$stage = 'bootstrap'
$fallback = 'artifact-download'
$profileLoadFailed = $false
try {
Start-ArcBoxJournal -ScriptName 'Bootstrap.ps1' -Boot $clientBoot -Release ($templateBaseUrl.Split('/')[5])
$stage = 'artifacts'
$fallback = 'artifact-pin'
$options = ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($bootstrapOptionsBase64)))
Assert-ArcBoxSuccessorOptions $options
if ($startupRun -and $options.runId -cne $startupRun) {
    throw 'Bootstrap options do not match the startup run identity.'
}
if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-18') {
    Stop-ArcBoxHostStep task-dispatch 'Expected SYSTEM Bootstrap.'
}
if (($options.PSObject.Properties['performance'] -and $options.performance -isnot [bool]) -or
    ($options.PSObject.Properties['runId'] -and $options.runId -cnotmatch '\A[a-f0-9]{32}\z') -or
    ($options.performance -and -not $options.runId)) {
    throw 'Performance requires a boolean opt-in and a 32-character lowercase hexadecimal run ID.'
}
$runId = if ($options.runId) { $options.runId } else { $attempt }
[Environment]::SetEnvironmentVariable('ArcBoxRunId', $runId, 'Machine')
$script:ArcBoxJournal.run = $runId
Initialize-ArcBoxDevLive -Work $work -Enable $options.devLiveBlob -StorageAccount $stagingStorageAccountName
Write-ArcBoxHostEvent bootstrap start
$stage = 'tasks'
$fallback = 'task-register'
Invoke-ArcBoxOperation tasks 'Enable task execution evidence' 'TaskScheduler/Operational' {
    $history = [System.Diagnostics.Eventing.Reader.EventLogConfiguration]::new('Microsoft-Windows-TaskScheduler/Operational')
    try {
        if (-not $history.IsEnabled) {
            $history.IsEnabled = $true
            $history.SaveChanges()
        }
    } finally {
        $history.Dispose()
    }
}
$performanceDir = $null
if ($options.performance -and !$resume) {
    try {
        $performanceDir = Start-ArcBoxHostBaseline -TemplateBaseUrl $templateBaseUrl -Attempt $attempt
        Write-ArcBoxHostEvent performance requested
    } catch {
        Write-ArcBoxJournal performance WARNING 'Host sampler dispatch failed; Bootstrap will continue without verified samples.' `
            -Failure $_ -Operation 'Stage and request ArcBox-HostBaseline'
        Write-ArcBoxHostEvent performance failed performance
    }
} elseif (!$options.performance) {
    Write-ArcBoxJournal performance INFO 'Host sampler skipped: performance collection was not requested.'
} else {
    Write-ArcBoxJournal performance INFO 'Bootstrap resume leaves the original optional sampler task unchanged.'
}
$stage = 'artifacts'
$privateScript = Get-ArcBoxPrivateScriptPath -Attempt $attempt
$fallback = 'artifact-download'
function Save-ArcBoxBootstrapArtifact([string]$RelativePath,[string]$Destination,[switch]$Optional) {
    Invoke-ArcBoxOperation artifacts 'Download artifact' $RelativePath -Optional:$Optional {
        Invoke-WebRequest ($templateBaseUrl + "artifacts/$RelativePath") -OutFile $Destination
    }
}
Save-ArcBoxBootstrapArtifact 'ArcBox.Machine.ps1' (Join-Path $work 'ArcBox.Machine.ps1')
Receive-ArcBoxPinnedScript $templateBaseUrl 'ArcBox.LabDelivery.ps1' (Join-Path $work 'ArcBox.LabDelivery.ps1')
. (Join-Path $work 'ArcBox.Machine.ps1')
Write-ArcBoxJournal artifacts INFO 'Machine package helper loaded; no installer has been dispatched.' -Owner 'ArcBox.Machine.ps1'
$fallback = 'winget-setup'
Assert-ArcBoxMachinePackages $options.machinePackages
$fallback = 'artifact-download'
$bootMarker = Join-Path $work 'PreparedOnBoot.txt'
Invoke-ArcBoxOperation artifacts 'Receive pinned script' 'ArcServersLogonScript.ps1' {
    Receive-ArcBoxPinnedScript $templateBaseUrl 'ArcServersLogonScript.ps1' $privateScript
}
Invoke-ArcBoxOperation artifacts 'Receive pinned script' 'testDefenderForSQL.ps1' {
    Receive-ArcBoxPinnedScript $templateBaseUrl 'testDefenderForSQL.ps1' (Join-Path $work 'testDefenderForSQL.ps1')
}
Invoke-ArcBoxOperation artifacts 'Receive pinned script' 'SqlAdvancedThreatProtectionShell.psm1' {
    Receive-ArcBoxPinnedScript $templateBaseUrl 'SqlAdvancedThreatProtectionShell.psm1' (Join-Path $Env:ArcBoxDir 'SqlAdvancedThreatProtectionShell.psm1')
}
Invoke-ArcBoxOperation artifacts 'Save protected worker inputs' 'Inputs.json' {
    [IO.File]::WriteAllText((Join-Path $work 'Inputs.json'), ([ordered]@{
        disk = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($dataDiskIdBase64))
        machinePackages = $options.machinePackages
    } | ConvertTo-Json -Depth 6 -Compress))
}
# The startup worker is a service task, not a desktop logon.
$winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Invoke-ArcBoxOperation bootstrap 'Disable automatic logon' 'Winlogon' {
    Set-ItemProperty -LiteralPath $winlogon -Name AutoAdminLogon -Value '0'
}
if ((Get-Item -LiteralPath $winlogon).Property -contains 'DefaultPassword') {
    Invoke-ArcBoxOperation bootstrap 'Remove obsolete automatic logon value' 'Winlogon' {
        Remove-ItemProperty -LiteralPath $winlogon -Name DefaultPassword
    }
}

# Copy PowerShell Profile and Reload
$stage = 'artifacts'
$fallback = 'artifact-download'
$profileFile = Join-Path $PSHOME 'Profile.ps1'
Save-ArcBoxBootstrapArtifact 'PSProfile.ps1' $profileFile
Write-ArcBoxJournal artifacts INFO 'Loading the lab PowerShell profile.' -Owner 'PSProfile.ps1'
$profileOperation = Start-ArcBoxOperation artifacts 'Load Windows PowerShell profile' 'PSProfile.ps1'
try { . $profileFile }
catch {
    $profileLoadFailed = $true
    $profileFailure = $_
    try { Complete-ArcBoxOperation artifacts $profileOperation -Failure $profileFailure }
    catch { Write-Warning 'Profile load failed; paired operation result was not verified.' }
    Write-ArcBoxJournal artifacts ERROR 'The Windows PowerShell lab profile could not load. Bootstrap stopped before PowerShell installation or reboot; check the profile source and Bootstrap transcript.' `
        -Owner 'PSProfile.ps1' -Failure $profileFailure -Operation 'Load Windows PowerShell lab profile' `
        -Detail @{profile='Profile.ps1'; engine='Windows PowerShell 5.1'; outcome='load-failed'} -LastConfirmed 'The profile was staged; it did not finish loading.'
    throw $profileFailure
}
Complete-ArcBoxOperation artifacts $profileOperation
Write-ArcBoxJournal artifacts INFO 'Lab PowerShell profile loaded.' -Owner 'PSProfile.ps1'

# Extending C:\ partition to the maximum size
$stage = 'features'
$fallback = 'windows-features'
$stage = 'os-volume'
$osWatch = [Diagnostics.Stopwatch]::StartNew()
$osPartition = Get-Partition -DriveLetter C
$osSize = (Get-PartitionSupportedSize -DriveLetter C).SizeMax
if ($osSize -gt $osPartition.Size) {
    Write-ArcBoxJournal os-volume INFO 'Expanding C: separately from lab disk initialization.' `
        -Operation 'Resize-Partition C:' -Detail @{currentBytes=$osPartition.Size; requestedBytes=$osSize}
    $afterSize = Invoke-ArcBoxOperation os-volume 'Resize and verify OS partition' 'C:' {
        Resize-Partition -DriveLetter C -Size $osSize
        $size = (Get-Partition -DriveLetter C -ErrorAction Stop).Size
        if ($size -ne $osSize) { throw 'C: expansion returned but the requested capacity did not verify.' }
        $size
    }
    Write-ArcBoxJournal os-volume INFO 'OS volume C: expansion verified.' -ElapsedMs $osWatch.ElapsedMilliseconds `
        -Detail @{previousBytes=$osPartition.Size; observedBytes=$afterSize}
} else {
    Write-ArcBoxJournal os-volume INFO 'C: expansion skipped: Windows reports no additional supported capacity.' `
        -ElapsedMs $osWatch.ElapsedMilliseconds -Detail @{currentBytes=$osPartition.Size; supportedBytes=$osSize}
}

$stage = 'powershell'
$fallback = 'ps-probe'
Write-ArcBoxHostEvent powershell start
$pwsh = Get-ArcBoxMachinePowerShellPath
$recoveryVersion = (Get-ArcBoxPowerShellRelease).installVersion
Install-ArcBoxPowerShell -Executable $pwsh -RecoveryMsi (Join-Path $Env:ArcBoxDir "PowerShell-$recoveryVersion-win-x64.msi")
Invoke-ArcBoxOperation powershell 'Install lab profile' 'PowerShell 7 Profile.ps1' {
    Copy-Item -LiteralPath $profileFile -Destination (Join-Path (Split-Path -Parent $pwsh) 'Profile.ps1') -Force
}
Write-ArcBoxHostEvent powershell ok

$stage = 'modules'
$fallback = 'module-setup'
Write-ArcBoxHostEvent modules start
$moduleHelper = Join-Path $work 'ArcBox.Modules.ps1'
$moduleLock = Join-Path $work 'ArcBox.Modules.lock.json'
Save-ArcBoxBootstrapArtifact 'ArcBox.Modules.ps1' $moduleHelper
Save-ArcBoxBootstrapArtifact 'ArcBox.Modules.lock.json' $moduleLock
. $moduleHelper
Install-ArcBoxLockedModules -LockPath $moduleLock -ScratchRoot $Env:ArcBoxDir -Pwsh $pwsh
Write-ArcBoxHostEvent modules ok

$stage = 'disk'
$fallback = 'disk-discovery'
Write-ArcBoxHostEvent disk start
$diskId = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($dataDiskIdBase64))
Initialize-ArcBoxDataDrive -ExpectedId $diskId
Invoke-ArcBoxOperation disk 'Create guest storage directory' 'F: Virtual Machines' {
    New-Item -Path $Env:ArcBoxVMDir -ItemType directory -Force | Out-Null
}
Invoke-ArcBoxOperation disk 'Protect guest storage directory' 'F: Virtual Machines' {
    Protect-ArcBoxDirectory -Path $Env:ArcBoxVMDir
}
Write-ArcBoxHostEvent disk ok
if ($performanceDir) {
    try { [IO.File]::WriteAllText("$performanceDir\disk-ready.txt", 'F:') }
    catch { Write-ArcBoxHostEvent performance failed performance }
}

# Installing DHCP service
$stage = 'features'
$fallback = 'windows-features'
Write-Output "Installing DHCP service"
Invoke-ArcBoxOperation features 'Install Windows feature' 'DHCP' {
    $result = Install-WindowsFeature -Name DHCP -IncludeManagementTools
    if (-not $result.Success) {
        throw 'DHCP feature installation failed.'
    }
    Write-ArcBoxWindowsInventory DHCP -RestartHint $result.RestartNeeded
}
# PowerShell SSH remoting needs a machine client, not one registered in a student profile.
$openSsh = 'OpenSSH.Client~~~~0.0.1.0'
if ((Get-WindowsCapability -Online -Name $openSsh).State -ne 'Installed') {
    Invoke-ArcBoxOperation features 'Install Windows capability' 'OpenSSH.Client' {
        $result = Add-WindowsCapability -Online -Name $openSsh
        Write-ArcBoxWindowsInventory OpenSSH -RestartHint $result.RestartNeeded
    }
} else {
    Write-ArcBoxWindowsFeatureState 'OpenSSH.Client' 'Installed' 'already present before reboot'
}

$stage = 'artifacts'
$fallback = 'artifact-download'
Write-ArcBoxHostEvent artifacts start
Write-Header "Fetching GitHub Artifacts"

# All flavors
Write-Host "Fetching Artifacts for All Flavors"
$testsDir = Join-Path $Env:ArcBoxDir 'Tests'
$desktopDirectoriesReady = Invoke-ArcBoxOperation artifacts 'Prepare the lab desktop assets' 'ArcBox-Client' -Optional {
    $statusDir = Join-Path $Env:ArcBoxDir 'Status'
    foreach ($directory in $testsDir,$statusDir) {
        New-Item -Path $directory -ItemType Directory -Force -ErrorAction Stop | Out-Null
        Protect-ArcBoxDirectory -Path $directory -LabRead
    }
    Set-Content -LiteralPath (Join-Path $statusDir 'DeploymentStatus.txt') -Encoding ASCII -ErrorAction Stop `
        -Value 'No verified factory report projected. Current availability is not established.'
    foreach ($name in 'arcbox-tests-succeeded.txt','arcbox-tests-failed.txt') {
        Set-Content -LiteralPath (Join-Path $testsDir $name) -Value 'Not observed' -Encoding ASCII -ErrorAction Stop
    }
    $true
}
Invoke-ArcBoxOperation artifacts 'Download lab wallpaper' 'arcbox_wallpaper_dark.png' -Optional {
    Invoke-WebRequest 'https://raw.githubusercontent.com/azure/arc_jumpstart_docs/main/img/wallpaper/arcbox_wallpaper_dark.png' -OutFile $Env:ArcBoxDir\wallpaper.png
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    $wallpaper = [Drawing.Image]::FromFile((Join-Path $Env:ArcBoxDir 'wallpaper.png'))
    try { $wallpaper.Save((Join-Path $Env:ArcBoxDir 'wallpaper.bmp'), [Drawing.Imaging.ImageFormat]::Bmp) }
    finally { $wallpaper.Dispose() }
}
if ($desktopDirectoriesReady -eq $true) {
    foreach ($leaf in 'arcbox-bginfo.bgi','arcbox-bginfo-levelup.bgi','arcbox-desktop.tests.ps1') {
        Save-ArcBoxBootstrapArtifact "tests/$leaf" (Join-Path $testsDir $leaf) -Optional
    }
}
Receive-ArcBoxPinnedScript $templateBaseUrl 'MonitorWorkbookLogonScript.ps1' (Join-Path $work 'MonitorWorkbookLogonScript.ps1')
Save-ArcBoxBootstrapArtifact 'mgmtMonitorWorkbook.parameters.json' (Join-Path $work 'mgmtMonitorWorkbook.parameters.json')
Save-ArcBoxBootstrapArtifact 'monitoring/arc-inventory-workbook.json' "$Env:ArcBoxDir\arc-inventory-workbook.json"
Save-ArcBoxBootstrapArtifact 'monitoring/arc-osperformance-workbook.json' "$Env:ArcBoxDir\arc-osperformance-workbook.json"
Save-ArcBoxBootstrapArtifact 'LogInstructions.txt' "$Env:ArcBoxLogsDir\LogInstructions.txt"
Save-ArcBoxBootstrapArtifact 'dsc/common.dsc.yml' "$Env:ArcBoxDscDir\common.dsc.yml"
Receive-ArcBoxPinnedScript $templateBaseUrl 'ArcBoxPostReboot.ps1' (Join-Path $work 'ArcBoxPostReboot.ps1')
Receive-ArcBoxPinnedScript $templateBaseUrl 'ArcBox.RecoveryWitness.ps1' (Join-Path $work 'ArcBox.RecoveryWitness.ps1')
Receive-ArcBoxPinnedScript $templateBaseUrl 'ArcBox.RecoveryWitness.catalog.json' (Join-Path $work 'ArcBox.RecoveryWitness.catalog.json')
Save-ArcBoxBootstrapArtifact 'squid.conf' "$Env:ArcBoxDir\squid.conf"
Save-ArcBoxBootstrapArtifact 'whitelist.txt' "$Env:ArcBoxDir\whitelist.txt"
Save-ArcBoxBootstrapArtifact 'ct.txt' "$Env:ArcBoxDir\ct.txt"

# Workbook template
Save-ArcBoxBootstrapArtifact 'mgmtMonitorWorkbookITPro.json' (Join-Path $work 'mgmtMonitorWorkbook.json')

Write-Host "Fetching Artifacts"
Save-ArcBoxBootstrapArtifact 'installArcAgent.ps1' "$Env:ArcBoxDir\agentScript\installArcAgent.ps1"
Receive-ArcBoxPinnedScript $templateBaseUrl 'installArcAgentUbuntu.sh' (Join-Path $work 'installArcAgentUbuntu.sh')
Receive-ArcBoxPinnedScript $templateBaseUrl 'arcbox_apt.py' (Join-Path $work 'arcbox_apt.py')
Save-ArcBoxBootstrapArtifact 'testDefenderForServers.cmd' "$Env:ArcBoxDir\agentScript\testDefenderForServers.cmd"
Save-ArcBoxBootstrapArtifact 'InstallArcSQLExtensionAtScale.ps1' "$Env:ArcBoxDir\InstallArcSQLExtensionAtScale.ps1"
Save-ArcBoxBootstrapArtifact 'AdventureWorksLT2019.bak' "$Env:ArcBoxDir\AdventureWorksLT2019.bak"
Save-ArcBoxBootstrapArtifact 'dsc/itpro.dsc.yml' "$Env:ArcBoxDscDir\itpro.dsc.yml"
Save-ArcBoxBootstrapArtifact 'dsc/virtual_machines_itpro.dsc.yml' "$Env:ArcBoxDscDir\virtual_machines_itpro.dsc.yml"
Write-ArcBoxHostEvent artifacts ok

$stage = 'features'
$fallback = 'windows-features'
$RegistryPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
if (-not (Test-Path -LiteralPath $RegistryPath)) {
    Invoke-ArcBoxOperation features 'Create browser policy key' 'Microsoft Edge' {
        New-Item -Path $RegistryPath -Force | Out-Null
    }
}
Invoke-ArcBoxOperation features 'Disable browser sidebar' 'Microsoft Edge' {
    New-ItemProperty -Path $RegistryPath -Name HubsSidebarEnabled -Value '00000000' -PropertyType DWORD -Force | Out-Null
}
Invoke-ArcBoxOperation features 'Hide browser first-run experience' 'Microsoft Edge' {
    New-ItemProperty -Path $RegistryPath -Name HideFirstRunExperience -Value '00000001' -PropertyType DWORD -Force | Out-Null
}
$serverManagerTask = Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue
if ($serverManagerTask) {
    Invoke-ArcBoxOperation tasks 'Disable scheduled task' 'ServerManager' {
        $serverManagerTask | Disable-ScheduledTask | Out-Null
    }
}

$stage = 'tasks'
$fallback = 'task-register'
Write-ArcBoxHostEvent tasks start
Invoke-ArcBoxOperation tasks 'Verify startup task' 'ArcBox-PostReboot' {
    Assert-ArcBoxStartupTask $work
}
# Presentation only; this logon task cannot provision or determine readiness.
$labUser = "$env:COMPUTERNAME\$adminUsername"
$desktopCommand = @'
$ErrorActionPreference = 'Stop'
$binding07 = $null
$student07 = 'C:\ArcBox\Student07'
if (Test-Path -LiteralPath (Join-Path $student07 'instance.json') -PathType Leaf) {
    try {
        . (Join-Path $student07 'Invoke-ArcBoxStudent07.ps1')
        $instance07 = Get-Content -Raw -LiteralPath (Join-Path $student07 'instance.json') | ConvertFrom-Json
        $boot07 = (Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 5).LastBootUpTime.ToUniversalTime()
        $binding07 = Get-ArcBox07PresentationBinding $instance07 $boot07
    } catch { Write-Warning 'ArcBox 07 presentation handoff could not be opened.' }
}
function Invoke-ArcBoxDesktopPresentation {
try {
    Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace ArcBox {
    public static class SessionLocale {
        private const uint UserDefaultLocale = 0x0400;
        public const uint LongTime = 0x1003;
        public const uint ShortTime = 0x0079;
        private const uint SettingChange = 0x001A;
        private const uint AbortIfHung = 0x0002;
        private static readonly IntPtr Broadcast = new IntPtr(0xFFFF);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern bool SetLocaleInfoW(uint locale, uint type, string value);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern IntPtr SendMessageTimeoutW(IntPtr window, uint message, UIntPtr wParam,
            string area, uint flags, uint timeout, out UIntPtr result);

        public static void SetFormat(uint type, string pattern) {
            if (!SetLocaleInfoW(UserDefaultLocale, type, pattern)) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
        }

        public static bool Refresh() {
            UIntPtr result;
            return SendMessageTimeoutW(Broadcast, SettingChange, UIntPtr.Zero, "intl",
                AbortIfHung, 250, out result) != IntPtr.Zero;
        }
    }
}
"@ -ErrorAction Stop
    try {
        [ArcBox.SessionLocale]::SetFormat([ArcBox.SessionLocale]::LongTime, 'HH:mm:ss')
        [ArcBox.SessionLocale]::SetFormat([ArcBox.SessionLocale]::ShortTime, 'HH:mm')
    } finally {
        if (-not [ArcBox.SessionLocale]::Refresh()) {
            Write-Warning 'Some applications might not refresh the clock until the next sign-in.'
        }
    }
} finally {
    & {
        $status = 'C:\ArcBox\Status\DeploymentStatus.txt'
        if (Test-Path -LiteralPath $status -PathType Leaf) {
            $desktop = [Environment]::GetFolderPath('DesktopDirectory')
            if ($desktop -and (Test-Path -LiteralPath $desktop -PathType Container)) {
                $linkPath = Join-Path $desktop 'ArcBox Status.lnk'
                if (!(Test-Path -LiteralPath $linkPath)) {
                    $shell = New-Object -ComObject WScript.Shell
                    $link = $shell.CreateShortcut($linkPath)
                    $link.TargetPath = $status
                    $link.Save()
                }
            }
        }
        $bmp = 'C:\ArcBox\wallpaper.bmp'
        if (!(Test-Path -LiteralPath $bmp -PathType Leaf)) { return }
        $tests = 'C:\ArcBox\Tests'
        $profile = Join-Path $tests 'arcbox-bginfo-levelup.bgi'
        $bginfo = Join-Path $env:ProgramFiles 'ArcBoxTools\Bginfo64.exe'
        $display = Join-Path $env:LOCALAPPDATA 'ArcBox-Presentation'
        $stamp = Join-Path $display 'applied.txt'
        $background = (Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop' -Name Wallpaper -ErrorAction SilentlyContinue).Wallpaper
        $inputs = @($bmp)
        $fields = @(Join-Path $tests 'arcbox-tests-succeeded.txt'; Join-Path $tests 'arcbox-tests-failed.txt')
        $overlayReady = (Test-Path -LiteralPath $bginfo -PathType Leaf) -and (Test-Path -LiteralPath $profile -PathType Leaf) -and
            @($fields | Where-Object { !(Test-Path -LiteralPath $_ -PathType Leaf) }).Count -eq 0
        if ($overlayReady) { $inputs += $profile, $bginfo; $inputs += $fields }
        $digest = ((Get-FileHash -LiteralPath $inputs -Algorithm SHA256 -ErrorAction Stop).Hash -join ':')
        $expected = if ($overlayReady) { Join-Path $env:TEMP 'BGInfo.bmp' } else { $bmp }
        if ($background -ieq $expected -and (Test-Path -LiteralPath $expected -PathType Leaf) -and
            (Test-Path -LiteralPath $stamp -PathType Leaf) -and
            (Get-Content -LiteralPath $stamp -Raw).Trim() -ceq $digest) {
            if ($overlayReady) { 'ready' }
            return
        }
        # A cache hit must not hide a ready handoff from the concurrent 07 pass.
        if ($binding07) {
            try { Write-ArcBox07PresentationState $binding07 'pending' $started07 }
            catch { Write-Warning 'ArcBox 07 presentation handoff could not be opened.' }
        }
        Import-Module Azure.Arc.Jumpstart.Common -ErrorAction Stop
        Set-JSDesktopBackground -ImagePath $bmp
        if ($overlayReady) {
            $render = Start-Process -FilePath $bginfo -ArgumentList @($profile, '/timer:0', '/nolicprompt', '/silent') -PassThru
            if (!$render.WaitForExit(20000) -or $render.ExitCode -ne 0) { throw 'BGInfo did not complete successfully.' }
            if (!(Test-Path -LiteralPath $expected -PathType Leaf)) { throw 'BGInfo did not produce the configured wallpaper.' }
        }
        New-Item -Path $display -ItemType Directory -Force -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath $stamp -Value $digest -Encoding ASCII -ErrorAction Stop
        if ($overlayReady) { 'ready' }
    }
}
}
$state07 = 'failed'
$started07 = [datetimeoffset]::UtcNow
try {
    $presentation07 = Invoke-ArcBoxDesktopPresentation
    $state07 = if ($presentation07 -ceq 'ready') { 'ready' } else { 'pending' }
} finally {
    if ($binding07) {
        try { Write-ArcBox07PresentationState $binding07 $state07 $started07 }
        catch { Write-Warning 'ArcBox 07 presentation handoff could not be saved.' }
    }
}
'@
Invoke-ArcBoxOperation tasks 'Register student presentation task' 'ArcBox-Presentation' -Optional {
    $desktopPayload = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($desktopCommand))
    $desktop = New-ScheduledTaskAction -Execute $pwsh -Argument "-NoProfile -NonInteractive -EncodedCommand $desktopPayload"
    $signIn = New-ScheduledTaskTrigger -AtLogOn -User $labUser
    # A finite second trigger catches the arrival of BGInfo and test results in an already-open session.
    $refresh = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration (New-TimeSpan -Hours 5)
    Register-ScheduledTask -TaskName 'ArcBox-Presentation' -TaskPath '\' `
        -Principal (New-ScheduledTaskPrincipal -UserId $labUser -LogonType Interactive -RunLevel Limited) `
        -Trigger @($signIn,$refresh) -Action $desktop `
        -Settings (New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 1)) `
        -ErrorAction Stop | Out-Null
}
try {
    $student07 = Join-Path $Env:ArcBoxDir 'Student07'
    $null = New-Item -Path $student07 -ItemType Directory -ErrorAction Stop
    Protect-ArcBoxDirectory -Path $student07 -LabRead
    $probePath = Join-Path $student07 'Invoke-ArcBoxStudent07Observed.ps1'
    Receive-ArcBoxPinnedScript $templateBaseUrl 'Invoke-ArcBoxStudent07Observed.ps1' $probePath
    Receive-ArcBoxPinnedScript $templateBaseUrl 'Invoke-ArcBoxStudent07.ps1' (Join-Path $student07 'Invoke-ArcBoxStudent07.ps1')
    Receive-ArcBoxPinnedScript $templateBaseUrl 'student07-profile.v2.json' (Join-Path $student07 'student07-profile.v2.json')
    $studentSid = [Security.Principal.NTAccount]::new($labUser).Translate([Security.Principal.SecurityIdentifier]).Value
    $instance = @{labInstanceId=[guid]::NewGuid().ToString('N'); release=($templateBaseUrl.Split('/')[5]); studentSid=$studentSid}
    [IO.File]::WriteAllText((Join-Path $student07 'instance.json'), ($instance | ConvertTo-Json -Compress))
    $trigger07 = New-ScheduledTaskTrigger -AtLogOn -User $labUser
    $trigger07.Delay = 'PT1M'
    # A late logon must still revisit the 90-second presentation wait after the fixed timer expires.
    $trigger07.Repetition = New-CimInstance -Namespace 'root\Microsoft\Windows\TaskScheduler' `
        -ClassName MSFT_TaskRepetitionPattern -ClientOnly `
        -Property @{Interval='PT1M'; Duration='PT4M'; StopAtDurationEnd=$false} -ErrorAction Stop
    $rendezvous07 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration (New-TimeSpan -Hours 5)
    $action07 = New-ScheduledTaskAction -Execute $pwsh -Argument ('-NoProfile -NonInteractive -File "{0}"' -f $probePath)
    Register-ScheduledTask -TaskName 'ArcBox-Student07' -TaskPath '\' -Action $action07 -Trigger @($trigger07,$rendezvous07) `
        -Principal (New-ScheduledTaskPrincipal -UserId $labUser -LogonType Interactive -RunLevel Limited) `
        -Settings (New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2)) `
        -ErrorAction Stop | Out-Null
    Write-ArcBoxJournal tasks INFO 'Student 07 observation task registered; no learner check has run.'
} catch {
    Write-ArcBoxJournal tasks WARNING 'Student 07 collector is not available; student acceptance remains unverified.' -Milestone
}
Write-ArcBoxHostEvent tasks ok

$stage = 'features'
$fallback = 'windows-features'
Write-Header "Preparing Hyper-V"
Write-ArcBoxHostEvent features start
Write-ArcBoxJournal features INFO 'Windows Containers: not applicable on the ITPro Windows Server 2025 Datacenter Azure Edition host.'
Write-ArcBoxJournal features INFO 'VirtualMachinePlatform is not required for this ITPro lab and was not requested.'
if ((Get-ArcBoxHyperVStep -Work $work -Boot $clientBoot -Resume $false) -eq 'install') {
    Install-ArcBoxHyperV -Work $work -Boot $clientBoot
    Write-ArcBoxHostEvent features ok
}

$stage = 'reboot'
$fallback = 'task-register'
# A separate one-shot task gives CSE time to return; the startup worker independently checks the subsequent boot.
Invoke-ArcBoxOperation reboot 'Save prepared boot checkpoint' 'PreparedOnBoot.txt' {
    Write-ArcBoxDevLiveBytes $bootMarker ([Text.Encoding]::ASCII.GetBytes($clientBoot)) -RequireNew
    $workerPath = Join-Path $work 'ArcBoxPostReboot.ps1'
    Write-ArcBoxPrivateRecord (Join-Path $work 'bootstrap-ready.json') @{
        runId=$runId; attemptId=$attempt; release=$admission.release; bootUtc=$clientBoot
        workerSha256=(Get-FileHash -LiteralPath $workerPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    }
}
Invoke-ArcBoxOperation reboot 'Schedule client reboot' 'ArcBoxClientReboot' {
    Register-ArcBoxClientReboot -TaskName 'ArcBoxClientReboot' -Work $work -Boot $clientBoot
}
Write-ArcBoxHostEvent reboot requested
if (Test-Path -LiteralPath (Join-Path $work 'hyperv-servicing.json')) {
    Write-ArcBoxJournal bootstrap INFO 'Bootstrap staged the SYSTEM continuation after a pre-install reboot; Hyper-V installation and lab readiness are not yet verified.' `
        -Detail @{liveState='requested'} -Durable
} else {
    Write-ArcBoxHostEvent bootstrap ok
}
} catch {
    $reason = Get-ArcBoxHostFailureCode $_ $fallback
    if (-not $profileLoadFailed) {
        Write-ArcBoxJournal $stage ERROR "Bootstrap stopped in $stage ($reason). $($script:ArcBoxHostReasons[$reason])" `
            -Failure $_ -Operation $stage -LastConfirmed 'Bootstrap has not reached a verified handoff.' `
            -Milestone -StudentHeadline 'ArcBox-Client preparation stopped.' `
            -LabImpact 'Automated guest preparation is not verified for this attempt.' -NextCheck $script:ArcBoxHostReasons[$reason]
    }
    $failure = $_
    if ($stage -ceq 'modules') {
        Write-ArcBoxJournal bootstrap ERROR 'Bootstrap stopped at the blocking module gate. The startup task cannot enter the SYSTEM worker without a handoff.' `
            -Operation 'Stop at module gate' -Detail @{terminalGate='modules'; notReached=@('bcd','system-resume','hyperv')} `
            -Failure $failure -DetailedOnly
    }
    try {
        $detail = "Bootstrap stage: $stage; decision: $reason; error: $($failure.Exception.GetType().FullName); line: $($failure.InvocationInfo.ScriptLineNumber). See the paired administrator log."
        Set-Content -LiteralPath (Join-Path $Env:ArcBoxLogsDir "Bootstrap-error-$attempt.log") -Value $detail -ErrorAction Stop
    } catch { Write-Warning 'Bootstrap failure receipt could not be written; check the administrator log and extension output.' -WarningAction Continue }
    if ($stage -eq 'disk') {
        Write-ArcBoxJournal bootstrap INFO 'The lab data disk did not verify. Hyper-V reboot and the SYSTEM worker were not reached in this attempt.'
    }
    if ($stage -eq 'os-volume') { $stage = 'features' }
    Write-ArcBoxHostEvent $stage failed $reason -LegacyOnly:$profileLoadFailed -Failure $failure
    Write-ArcBoxJournal bootstrap INFO 'End of observed Bootstrap activity after failure.' -WorkshopRecap
    throw "ArcBox bootstrap failed [$reason]. See the local Bootstrap transcript."
} finally {
    Invoke-ArcBoxDevLiveFlush
    try { Stop-Transcript | Out-Null }
    catch { Write-Warning 'Bootstrap could not close its transcript. Check the journal and extension output.' -WarningAction Continue }
    $lock.Dispose()
}
# The CSE child returns the script's exit, not the last incidental native tool exit.
exit 0