param(
    [Parameter(Mandatory)][string]$SqlHelperPath,
    [Parameter(Mandatory)][string]$SqlHelperSha256,
    [Parameter(Mandatory)][pscredential]$WindowsCredential,
    [Parameter(Mandatory)][scriptblock]$PrepareWorkbook,
    [hashtable]$DeliveryFacts
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$Env:ArcBoxDir = "C:\ArcBox"
$Env:ArcBoxLogsDir = "$Env:ArcBoxDir\Logs"
$Env:ArcBoxVMDir = "F:\Virtual Machines"
$Env:ArcBoxIconDir = "$Env:ArcBoxDir\Icons"
$Env:ArcBoxDscDir = "$Env:ArcBoxDir\DSC"
$agentScript = "$Env:ArcBoxDir\agentScript"
. (Join-Path $PSScriptRoot 'ArcBox.Host.ps1')
Start-ArcBoxJournal -ScriptName 'ArcServersLogonScript.ps1' -Boot (Get-ArcBoxBootTime) `
    -Release (([Environment]::GetEnvironmentVariable('templateBaseUrl','Machine') -split '/')[5])
Import-Module Azure.Arc.Jumpstart.Common -ErrorAction Stop

# Set variables to execute remote powershell scripts on guest VMs
$nestedVMArcBoxDir = $Env:ArcBoxDir
$tenantId = $env:spnTenantId
$subscriptionId = $env:subscriptionId
$azureLocation = $env:azureLocation
$resourceGroup = $env:resourceGroup
$changeTrackingDCR = $env:changeTrackingDCR
$vmInsightsDCR = $env:vmInsightsDCR

# Moved VHD storage account details here to keep only in place to prevent duplicates.
$vhdSourceFolder = "https://jumpstartprodsg.blob.core.windows.net/arcbox/vbd/"

# Preserve the preceding operator log. The journal helper writes this attempt's summary.
$logFilePath = "$Env:ArcBoxLogsDir\ArcServersLogonScript.log"
if ([System.IO.File]::Exists($logFilePath)) {
    $archivefile = 'ArcServersLogonScript-' + [datetime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ') + '.log'
    Rename-Item -LiteralPath $logFilePath -NewName $archivefile -ErrorAction Stop
}

$pendingGuests = @{}
$guestSessions = @{}
try {

################################################
# Setup Hyper-V server before deploying VMs for each flavor
################################################
# Install and configure DHCP service (used by Hyper-V nested VMs)
Write-Host "Configuring DHCP Service"
$dnsClient = Get-DnsClient | Where-Object { $_.InterfaceAlias -eq "Ethernet" }
$dhcpScope = Get-DhcpServerv4Scope
if ($dhcpScope.Name -ne "ArcBox") {
    Invoke-ArcBoxOperation 'host-network' 'Create the DHCP scope' 'ArcBox' -DetailedOnly -Command {
        Add-DhcpServerv4Scope -Name "ArcBox" `
            -StartRange 10.10.1.100 `
            -EndRange 10.10.1.200 `
            -SubnetMask 255.255.255.0 `
            -LeaseDuration 1.00:00:00 `
            -State Active
    }
} else {
    Write-ArcBoxJournal host-network INFO 'The ArcBox DHCP scope was already present.' -DetailedOnly
}

$dhcpOptions = Get-DhcpServerv4OptionValue
if ($dhcpOptions.Count -lt 3) {
    Invoke-ArcBoxOperation 'host-network' 'Set DHCP options' 'ArcBox' -DetailedOnly -Command {
        Set-DhcpServerv4OptionValue -ComputerName localhost `
            -DnsDomain $dnsClient.ConnectionSpecificSuffix `
            -DnsServer 168.63.129.16, 10.16.2.100 `
            -Router 10.10.1.1 `
            -Force
    }
} else {
    Write-ArcBoxJournal host-network INFO 'The DHCP options change was skipped by the existing option count check.' -DetailedOnly
}

# Create the NAT network
Write-Host "Creating Internal NAT"
$natName = "InternalNat"
$netNat = Get-NetNat
if ($netNat.Name -ne $natName) {
    Invoke-ArcBoxOperation 'host-network' 'Create the lab NAT' $natName -DetailedOnly -Command {
        New-NetNat -Name $natName -InternalIPInterfaceAddressPrefix 10.10.1.0/24
    }
} else {
    Write-ArcBoxJournal host-network INFO 'The named lab NAT was already present.' -DetailedOnly
}

# Creating Hyper-V Manager desktop shortcut
Write-Host "Creating Hyper-V Shortcut"
Invoke-ArcBoxOperation 'host-network' 'Copy the shared Hyper-V shortcut' 'ArcBox-Client' -DetailedOnly -Command {
    Copy-Item -Path "C:\ProgramData\Microsoft\Windows\Start Menu\Programs\Administrative Tools\Hyper-V Manager.lnk" -Destination "C:\Users\All Users\Desktop" -Force
}
Write-ArcBoxJournal host-network INFO 'DHCP and NAT setup returned on ArcBox-Client. Guest network readiness is checked separately.' -Milestone

$cliDir = New-Item -Path (Join-Path $PSScriptRoot 'servers-cli') -ItemType Directory -Force -ErrorAction Stop
$env:AZURE_CONFIG_DIR = $cliDir.FullName
if (-not $($cliDir.Parent.Attributes.HasFlag([System.IO.FileAttributes]::Hidden))) {
    $folder = Get-Item $cliDir.Parent.FullName -ErrorAction SilentlyContinue
    $folder.Attributes += [System.IO.FileAttributes]::Hidden
}

# Install Azure CLI extensions
Write-Header "Az CLI extensions"

az config set extension.use_dynamic_install=yes_without_prompt --only-show-errors

foreach ($extension in 'ssh', 'log-analytics-solution', 'connectedmachine', 'monitor-control-service') {
    Invoke-ArcBoxOperation packages 'Add Azure CLI extension' $extension {
        Invoke-ArcBoxAz @('extension','add','--name',$extension,'--yes','--only-show-errors')
        $version = $null
        try {
            $observed = @(Invoke-ArcBoxAz @('extension','show','--name',$extension,'--query','version','--output','tsv','--only-show-errors'))
            if ($observed.Count -eq 1) { $version = Get-ArcBoxVersionToken $observed[0] }
        } catch { Write-Verbose "Could not read the installed Azure CLI extension version for $extension." }
        $evidence = if ($version) { "Installed version: $version." } else { 'Installed version not observed.' }
        Write-ArcBoxJournal packages INFO "Azure CLI extension ${extension}: add command completed. $evidence" -DetailedOnly -Durable
    }
}

# Required for CLI commands
Write-Header "Az CLI Login"
Invoke-ArcBoxOperation identity 'Sign in with managed identity' 'Azure CLI' -DetailedOnly -Command {
    Invoke-ArcBoxAz @('login', '--identity', '--output', 'none')
}
Invoke-ArcBoxOperation identity 'Select the deployment subscription' 'Azure CLI' -DetailedOnly -Command {
    Invoke-ArcBoxAz @('account', 'set', '--subscription', $subscriptionId)
}

Write-Header "Az PowerShell Login"
Invoke-ArcBoxOperation identity 'Sign in with managed identity' 'Azure PowerShell' -DetailedOnly -Command {
    Disable-AzContextAutosave -Scope Process -ErrorAction Stop | Out-Null
    Connect-AzAccount -Identity -Tenant $tenantId -Subscription $subscriptionId -ErrorAction Stop | Out-Null
}

# Fail before staging guests if the scope already holds a different cohort's Arc resources.
if (@(Get-AzConnectedMachine -ResourceGroupName $resourceGroup -SubscriptionId $subscriptionId -ErrorAction Stop).Count) {
    Write-ArcBoxHostEvent arc-connect failed arc-inventory
    throw 'The first workshop provisioning requires an empty Arc machine inventory in its resource group.'
}

# Enable defender for cloud for SQL Server
# Get workspace information
$workspaceResourceID = (az monitor log-analytics workspace show --resource-group $resourceGroup --workspace-name $Env:workspaceName --query "id" -o tsv)

# Before deploying ArcBox SQL set resource group tag ArcSQLServerExtensionDeployment=Disabled to opt out of automatic SQL onboarding
#az tag create --resource-id "/subscriptions/$subscriptionId/resourceGroups/$resourceGroup" --tags ArcSQLServerExtensionDeployment=Disabled

$vhdImageToDownload = "VBD-ArcBox-SQL-DEV.vhdx"
if ($Env:sqlServerEdition -eq "Standard") {
    $vhdImageToDownload = "VBD-ArcBox-SQL-STD.vhdx"
}
elseif ($Env:sqlServerEdition -eq "Enterprise") {
    $vhdImageToDownload = "VBD-ArcBox-SQL-ENT.vhdx"
}

$SQLvmvhdPath = "$Env:ArcBoxVMDir\VBD-ArcBox-SQL.vhdx"
$SQLvmName = "ArcBox-SQL"
        
$Win2k25vmName = "ArcBox-Win2K25"
$win2k25vmvhdPath = "${Env:ArcBoxVMDir}\VBD-ArcBox-Win2K25.vhdx"

$Win2k22vmName = "ArcBox-Win2K22"
$Win2k22vmvhdPath = "${Env:ArcBoxVMDir}\VBD-ArcBox-Win2K22.vhdx"

$Ubuntu01vmName = "ArcBox-Ubuntu-01"
$Ubuntu02vmName = "ArcBox-Ubuntu-02"
$ProxyvmName = "ArcBox-Proxy"
$linuxGuests = @($Ubuntu01vmName, $Ubuntu02vmName, $ProxyvmName)
$ubuntu01Disk = Join-Path $Env:ArcBoxVMDir 'VBD-ArcBox-Ubuntu-01.vhdx'
$ubuntu02Disk = Join-Path $Env:ArcBoxVMDir 'VBD-ArcBox-Ubuntu-02.vhdx'

# The script reads credentials later; do not broaden its artifact publication scope.
$Env:AZCOPY_BUFFER_GB = 8
$azcopy = (Get-Command azcopy.exe -CommandType Application -ErrorAction Stop).Source
$images = [ordered]@{
    $SQLvmvhdPath = $vhdImageToDownload
    $win2k25vmvhdPath = 'VBD-ArcBox-Win2K25.vhdx'
    $Win2k22vmvhdPath = 'VBD-ArcBox-Win2K22.vhdx'
    $ubuntu01Disk = 'VBD-ArcBox-Ubuntu-01.vhdx'
    $ubuntu02Disk = 'VBD-ArcBox-Ubuntu-02.vhdx'
}
$linuxImageSha256 = @{
    'VBD-ArcBox-Ubuntu-01.vhdx' = 'aeab00bd3879a63e82229f7601a9edc2216b3a7cefee032d547106927fe1a2d1'
    'VBD-ArcBox-Ubuntu-02.vhdx' = '15ed06dc85e58068ea14a460652bf9bd88cfbead0fed9815d2c5217d02cf475f'
}
$diskGroup = Start-ArcBoxOperation servers 'Prepare guest disk images' 'ArcBox-Client' -DetailedOnly
try {
    Receive-ArcBoxVhdBatch -Images $images -SourceFolder $vhdSourceFolder -AzCopy $azcopy -ImageHashes $linuxImageSha256
    Invoke-ArcBoxOperation servers 'Copy the Proxy disk' $ProxyvmName -ParentOperationId $diskGroup.operationId -DetailedOnly -Command {
        Copy-ArcBoxProxyDisk -Root $Env:ArcBoxVMDir
    }
} catch {
    Complete-ArcBoxOperation servers $diskGroup -Failure $_ -DetailedOnly
    throw
}
Complete-ArcBoxOperation servers $diskGroup -DetailedOnly
Write-Header "Create Hyper-V VMs"
$sshDir = Join-Path 'C:\ProgramData' ('ArcBoxLinux-' + (Split-Path -Leaf $PSScriptRoot))
$null = New-Item -Path $sshDir -ItemType Directory
Protect-ArcBoxDirectory $sshDir
$privateKey = Join-Path $sshDir 'id_ed25519'
$keygen = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe'
& $keygen -q -t ed25519 -N '' -f $privateKey
if ($LASTEXITCODE -ne 0) { throw 'Could not generate the protected Linux worker key.' }
[IO.File]::WriteAllText((Join-Path $sshDir 'empty-ssh-config'), '', [Text.Encoding]::ASCII)
$artifactBase = [Environment]::GetEnvironmentVariable('templateBaseUrl','Machine')
Initialize-ArcBoxGuests -Root $Env:ArcBoxVMDir
if ((Invoke-WebRequest -Uri 'http://169.254.169.254/metadata/instance?api-version=2021-02-01' `
    -Headers @{ Metadata = 'true' } -NoProxy -MaximumRedirection 0 -TimeoutSec 5).StatusCode -ne 200) {
    throw 'Host IMDS positive control failed.'
}

Write-Host "Starting VMs"
foreach ($vm in (Get-VM -Name @($Win2k25vmName, $Win2k22vmName, $Ubuntu01vmName, $Ubuntu02vmName, $SQLvmName, $ProxyvmName))) {
    if ($vm.State -eq 'Off') {
        Invoke-ArcBoxOperation servers 'Request VM startup' $vm.Name -DetailedOnly -Command { $vm | Start-VM -ErrorAction Stop }
    } else {
        Write-ArcBoxJournal servers INFO "$($vm.Name): startup skipped; Hyper-V reported $($vm.State)." -DetailedOnly
    }
}
Write-ArcBoxJournal servers INFO 'Nested VM configuration and startup dispatch are complete. Guest access is checked next.' -Milestone
foreach ($name in @($Win2k25vmName, $Win2k22vmName, $Ubuntu01vmName, $Ubuntu02vmName, $SQLvmName, $ProxyvmName)) {
    $check = Start-ArcBoxOperation servers 'Verify VM running' $name -DetailedOnly
    try {
        $state = (Get-VM -Name $name -ErrorAction Stop).State
        if ($state -ne 'Running') { throw "Hyper-V reported $state for $name; Running was not observed." }
    } catch {
        Complete-ArcBoxOperation servers $check -Failure $_ -ContinueOnFailure -DetailedOnly
        continue
    }
    Complete-ArcBoxOperation servers $check -DetailedOnly
}


# Hard-coded username and password for the nested VMs
$nestedLinuxUsername = "jumpstart"

# Restarting Windows VM Network Adapters
Write-Header "Restarting Network Adapters"
foreach ($name in $Win2k25vmName, $Win2k22vmName, $SQLvmName) {
    Write-ArcBoxJournal guest-access INFO "Opening PowerShell Direct to $name."
    $vmSession = Invoke-ArcBoxOperation guest-access 'Open PowerShell Direct' $name -DetailedOnly -Command {
        Wait-ArcBoxWindowsSession -Name $name -Credential $WindowsCredential
    }
    Write-ArcBoxJournal guest-access INFO "PowerShell Direct authenticated to $name; adapter restart is separate."
    try {
        Invoke-ArcBoxOperation guest-access 'Restart guest network adapters' $name -DetailedOnly -Command {
            Invoke-Command -Session $vmSession -ScriptBlock { Get-NetAdapter | Restart-NetAdapter -ErrorAction Stop }
        }
    }
    finally { Remove-PSSession -Session $vmSession }
}

# Resolve usable addresses on the exact switch and never provision two guests through the same address.
Write-ArcBoxHostEvent guest-access start
$accessGroup = Start-ArcBoxOperation guest-access 'Prepare Linux guest access' 'ArcBox-Client' -DetailedOnly
try {
    $Ubuntu01VmIp = Get-ArcBoxLinuxAddress -Name $Ubuntu01vmName
    $Ubuntu02VmIp = Get-ArcBoxLinuxAddress -Name $Ubuntu02vmName
    $ProxyVmIp = Get-ArcBoxLinuxAddress -Name $ProxyvmName
    if (@(@($Ubuntu01VmIp, $Ubuntu02VmIp, $ProxyVmIp) | Sort-Object -Unique).Count -ne 3) {
        throw 'Ubuntu and Proxy addresses are not distinct.'
    }
    $addresses = [ordered]@{}
    $addresses[$Ubuntu01vmName] = $Ubuntu01VmIp
    $addresses[$Ubuntu02vmName] = $Ubuntu02VmIp
    $addresses[$ProxyvmName] = $ProxyVmIp
    foreach ($name in $linuxGuests) {
        Invoke-ArcBoxOperation guest-access 'Copy Linux worker public key' $name -ParentOperationId $accessGroup.operationId -DetailedOnly -Command {
            Copy-ArcBoxLinuxWorkerPublicKey -Name $name -PublicKey "$privateKey.pub" -User $nestedLinuxUsername
        }
    }
    $sshOptions = @{}
    foreach ($name in $addresses.Keys) {
        $sshOptions[$name] = Invoke-ArcBoxOperation guest-access 'Verify guest SSH access' $name -ParentOperationId $accessGroup.operationId -DetailedOnly -Command {
            New-ArcBoxLinuxSshOptions -Name $name -Address $addresses[$name] -PrivateKey $privateKey
        }
    }
    $ubuntu01Ssh = $sshOptions[$Ubuntu01vmName]
    $ubuntu02Ssh = $sshOptions[$Ubuntu02vmName]
    $proxySsh = $sshOptions[$ProxyvmName]
    Invoke-ArcBoxOperation guest-access 'Reserve the proxy DHCP lease' $ProxyvmName -ParentOperationId $accessGroup.operationId -DetailedOnly -Command {
        $lease = @(Get-DhcpServerv4Lease -IPAddress $ProxyVmIp -ErrorAction Stop)
        if ($lease.Count -ne 1 -or !$lease[0].ClientId) { throw 'Proxy DHCP lease could not be identified.' }
        $lease[0] | Add-DhcpServerv4Reservation -ErrorAction Stop
        $reservation = @(Get-DhcpServerv4Reservation -IPAddress $ProxyVmIp -ErrorAction Stop)
        if ($reservation.Count -ne 1 -or $reservation[0].ClientId -ne $lease[0].ClientId) {
            throw 'Proxy DHCP reservation did not match the client.'
        }
    }
} catch {
    Complete-ArcBoxOperation guest-access $accessGroup -Failure $_ -DetailedOnly
    Write-ArcBoxHostEvent guest-access failed guest-access
    throw
}
Complete-ArcBoxOperation guest-access $accessGroup -DetailedOnly
Write-ArcBoxHostEvent guest-access ok

# Copy installation script to nested Windows VMs
Write-Output "Transferring installation script to nested Windows VMs..."
Invoke-ArcBoxOperation servers 'Copy the Arc agent installer' $Win2k25vmName -DetailedOnly -Command {
    Copy-VMFile $Win2k25vmName -SourcePath "$agentScript\installArcAgent.ps1" -DestinationPath "$Env:ArcBoxDir\installArcAgent.ps1" -CreateFullPath -FileSource Host -Force
}

# Copy Change tracking text file to 2025 and 2022 machines
foreach ($name in $Win2k25vmName,$Win2k22vmName) {
    Invoke-ArcBoxOperation servers 'Copy the change tracking file' $name -DetailedOnly -Command {
        Copy-VMFile $name -SourcePath "$Env:ArcBoxDir\ct.txt" -DestinationPath "$Env:ArcBoxDir\ct.txt" -CreateFullPath -FileSource Host -Force
    }
}

# Copy required SQL scripts to SQL VM
$sqlModule = Join-Path $Env:ArcBoxDir 'SqlAdvancedThreatProtectionShell.psm1'
Invoke-ArcBoxOperation servers 'Copy and verify SQL lab files' $SQLvmName -DetailedOnly -Command {
    Assert-ArcBoxPrivateScript $SqlHelperPath $SqlHelperSha256
    Copy-VMFile $SQLvmName -SourcePath $SqlHelperPath -DestinationPath "$Env:ArcBoxDir\testDefenderForSQL.ps1" -CreateFullPath -FileSource Host -Force
    $moduleHash = (Get-FileHash -LiteralPath $sqlModule -Algorithm SHA256).Hash
    Copy-VMFile $SQLvmName -SourcePath $sqlModule -DestinationPath $sqlModule -CreateFullPath -FileSource Host -Force
    Invoke-Command -VMName $SQLvmName -Credential $WindowsCredential -ErrorAction Stop -ArgumentList $SqlHelperSha256,$moduleHash -ScriptBlock {
        param($ExpectedHash,$ExpectedModuleHash)
        if ((Get-FileHash -LiteralPath 'C:\ArcBox\testDefenderForSQL.ps1' -Algorithm SHA256 -ErrorAction Stop).Hash -ine $ExpectedHash) {
            throw 'SQL lab helper copy failed its digest check.'
        }
        if ((Get-FileHash -LiteralPath 'C:\ArcBox\SqlAdvancedThreatProtectionShell.psm1' -Algorithm SHA256 -ErrorAction Stop).Hash -ine $ExpectedModuleHash) {
            throw 'SQL lab module copy failed its digest check.'
        }
    }
}



function Write-ArcBoxGuestPackageInventory {
    param($Session, [ValidateSet('Proxy','Ubuntu-01','Ubuntu-02')][string]$Guest,
        [ValidateSet('squid','net-tools')][string]$Package)
    $probe = $null
    try {
        $probe = @(Invoke-Command -Session $Session -ArgumentList $Package -ErrorAction Stop -ScriptBlock {
            param($Name)
            $PSNativeCommandUseErrorActionPreference = $false
            $result = & /usr/bin/timeout 5s /usr/bin/dpkg-query -W '-f=${Status}\t${Version}' $Name 2>$null
            if ($LASTEXITCODE -eq 0) { $result }
        })
    } catch { Write-Verbose "Guest package inventory was unavailable for $Guest." }
    if ($probe.Count -eq 1 -and $probe[0] -is [string] -and
        $probe[0] -cmatch '\Ainstall ok installed\t(?<version>(?:[0-9]+:)?[0-9][0-9A-Za-z.+~:-]{0,79})\z') {
        $message = "Package is installed according to dpkg. Installed version: $($Matches['version'])."
    } else {
        $message = 'Installed state and version not observed.'
    }
    Write-ArcBoxJournal packages INFO "${Guest}: $Package. $message" -DetailedOnly -Durable
}

$ubuntuAptHelper = Join-Path $PSScriptRoot 'arcbox_apt.py'
$ubuntuPins = Get-ArcBoxScriptPins -TemplateBaseUrl $artifactBase
Assert-ArcBoxPrivateScript $ubuntuAptHelper $ubuntuPins['arcbox_apt.py'].Sha256
function Start-ArcBoxGuestLabPackage {
    param($Session,[string]$Target,[ValidateSet('squid','net-tools')][string]$Package,[string]$ParentOperationId)
    $stage = if ($Package -ceq 'squid') { 'proxy' } else { 'packages' }
    $action = if ($Package -ceq 'squid') { 'Install Squid package' } else { 'Install Ubuntu package' }
    $parent = if ($ParentOperationId) { @{ParentOperationId=$ParentOperationId} } else { @{} }
    $operation = Start-ArcBoxOperation $stage $action $Target -DetailedOnly @parent
    try {
        Send-ArcBoxLinuxFile -Session $Session -Path $ubuntuAptHelper -Destination '/var/lib/arcbox-provisioning/arcbox_apt.py' -Mode '0600'
        $job = Invoke-Command -Session $Session -ArgumentList $Package -AsJob -ErrorAction Stop -ScriptBlock {
            param($Name)
            $PSNativeCommandUseErrorActionPreference = $false
            $lines = @(& sudo -n /usr/bin/python3 -I -B /var/lib/arcbox-provisioning/arcbox_apt.py `
                install-lab-package /var/lib/arcbox-provisioning $Name 2>$null)
            @{exit=$LASTEXITCODE; lines=$lines}
        }
        [pscustomobject]@{Phase='package'; Stage=$stage; Target=$Target; Package=$Package; Operation=$operation; Job=$job}
    } catch {
        Complete-ArcBoxOperation $stage $operation -Failure $_ -DetailedOnly
        throw
    }
}

function Receive-ArcBoxGuestJob {
    param($Job)
    try {
        $result = @(Receive-Job -Job $Job -Wait -ErrorAction Stop -WarningAction SilentlyContinue -InformationAction SilentlyContinue)
        if ($Job.State -ne 'Completed') { throw 'The guest job did not reach Completed.' }
        $result
    } finally {
        if ($Job.State -in 'Completed','Failed','Stopped') { Remove-Job -Job $Job -ErrorAction Stop }
    }
}

function Complete-ArcBoxGuestLabPackage {
    param($Branch)
    $Target = $Branch.Target
    $Package = $Branch.Package
    try {
        $result = @(Receive-ArcBoxGuestJob $Branch.Job)
        if ($result.Count -ne 1 -or $result[0].exit -isnot [int]) {
            throw 'Expected one terminal APT result for this guest.'
        }
        $receipt = $result[0]
        $ref = @($receipt.lines | Where-Object { $_ -is [string] -and $_ -cmatch '\AArcBoxAptCapture:package\.[A-Za-z0-9]{10}\z' })
        $marker = @($receipt.lines | Where-Object { $_ -is [string] -and $_ -clike 'ArcBoxAptWait:v1:*' })
        $wait = if ($marker.Count -eq 1) { ConvertFrom-ArcBoxAptWait $marker[0] $Target $receipt.exit }
        if ($wait) {
            Write-ArcBoxJournal packages INFO "$Target APT lock observation recorded." -Detail $wait -DetailedOnly -Durable
        }
        if ($receipt.exit -ne 0 -or $ref.Count -ne 1) {
            $capture = if ($ref.Count -eq 1) { $ref[0] } else { 'unverified' }
            Write-ArcBoxJournal $Branch.Stage INFO "$Target APT failure receipt recorded." `
                -Detail @{target=$Target; nativeExit=$receipt.exit; captureRef=($capture -replace '^ArcBoxAptCapture:', '')} -DetailedOnly -Durable
            $failure = [InvalidOperationException]::new("APT $Package failed on $Target (exit $($receipt.exit)); private diagnostic: $capture.")
            $failure.Data['ArcBoxNativeExit'] = $receipt.exit
            if ($receipt.exit -eq 124) { $failure.Data['ArcBoxReason'] = 'apt-lock-timeout' }
            throw $failure
        }
        Complete-ArcBoxOperation $Branch.Stage $Branch.Operation -DetailedOnly
    } catch {
        Complete-ArcBoxOperation $Branch.Stage $Branch.Operation -Failure $_ -DetailedOnly
        throw
    }
}

$packageFailures = @{}
$proxyGroup = $null
foreach ($guest in @(
    @{Name=$ProxyvmName; Address=$ProxyVmIp; Options=$proxySsh; Package='squid'},
    @{Name=$Ubuntu01vmName; Address=$Ubuntu01VmIp; Options=$ubuntu01Ssh; Package='net-tools'},
    @{Name=$Ubuntu02vmName; Address=$Ubuntu02VmIp; Options=$ubuntu02Ssh; Package='net-tools'}
)) {
    try {
        $session = New-PSSession -HostName $guest.Address -KeyFilePath $privateKey -UserName $nestedLinuxUsername -Options $guest.Options -ErrorAction Stop
        $guestSessions[$guest.Name] = $session
        $proxyParent = $null
        if ($guest.Package -ceq 'squid') {
            Write-ArcBoxHostEvent proxy start
            $proxyGroup = Start-ArcBoxOperation proxy 'Prepare the lab proxy' $ProxyvmName -DetailedOnly
            $proxyParent = $proxyGroup.operationId
        }
        $pendingGuests[$guest.Name] = Start-ArcBoxGuestLabPackage $session $guest.Name $guest.Package $proxyParent
    } catch {
        $packageFailures[$guest.Name] = $_
        Write-ArcBoxJournal packages ERROR "$($guest.Name): package dispatch failed; other guests continue." `
            -Failure $_ -Operation 'Dispatch guest APT' -Durable
        if ($guest.Package -ceq 'squid' -and $proxyGroup) {
            Complete-ArcBoxOperation proxy $proxyGroup -Failure $_ -DetailedOnly
            Write-ArcBoxHostEvent proxy failed proxy-config -Failure $_
        }
    }
}

# The completion callback runs in a child scope; both consumers need its baseline observation.
$proxy07 = @{ baselineActive = $false }
# Load the baseline allowlist; the student still adds the Gateway URL and restarts Squid.
function Complete-ArcBoxProxySetup {
    param($ProxySessions)
    Invoke-ArcBoxOperation proxy 'Set proxy hostname' $ProxyvmName -ParentOperationId $proxyGroup.operationId -DetailedOnly -Command {
      Invoke-Command -Session $ProxySessions -ErrorAction Stop -ScriptBlock {
        $PSNativeCommandUseErrorActionPreference = $false
        $null = sudo -n hostnamectl set-hostname proxy 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Could not set the proxy hostname (exit $LASTEXITCODE)." }
      }
    }
    Write-ArcBoxGuestPackageInventory $ProxySessions Proxy squid
    Invoke-ArcBoxOperation proxy 'Stage Squid configuration' $ProxyvmName -ParentOperationId $proxyGroup.operationId -DetailedOnly -Command {
        Send-ArcBoxLinuxFile -Session $ProxySessions -Path "$Env:ArcBoxDir\whitelist.txt" -Destination '/etc/squid/whitelist.txt' -Mode '0644'
        Send-ArcBoxLinuxFile -Session $ProxySessions -Path "$Env:ArcBoxDir\squid.conf" -Destination '/var/lib/arcbox-provisioning/squid.conf' -Mode '0600'
    }
    Invoke-ArcBoxOperation proxy 'Validate Squid configuration' $ProxyvmName -ParentOperationId $proxyGroup.operationId -DetailedOnly -Command {
      Invoke-Command -Session $ProxySessions -ErrorAction Stop -ScriptBlock {
        $PSNativeCommandUseErrorActionPreference = $false
        $null = sudo -n squid -f '/var/lib/arcbox-provisioning/squid.conf' -k parse 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Squid rejected the staged baseline configuration (exit $LASTEXITCODE)." }
      }
    }
    Invoke-ArcBoxOperation proxy 'Activate Squid configuration' $ProxyvmName -ParentOperationId $proxyGroup.operationId -DetailedOnly -Command {
      Invoke-Command -Session $ProxySessions -ErrorAction Stop -ScriptBlock {
        $PSNativeCommandUseErrorActionPreference = $false
        if (!(Test-Path -LiteralPath /etc/squid/squid.conf.default)) {
            sudo -n cp -- /etc/squid/squid.conf /etc/squid/squid.conf.default
            if ($LASTEXITCODE -ne 0) { throw "Squid could not preserve the default configuration (exit $LASTEXITCODE)." }
        }
        sudo -n install -m 0644 '/var/lib/arcbox-provisioning/squid.conf' /etc/squid/squid.conf
        if ($LASTEXITCODE -ne 0) { throw 'Squid could not install the verified configuration.' }
        sudo -n systemctl reload squid
        if ($LASTEXITCODE -ne 0) { throw 'Squid could not reload the baseline configuration.' }
        sudo -n systemctl is-active --quiet squid
        if ($LASTEXITCODE -ne 0) { throw 'Squid is not active.' }
      }
    }
    Complete-ArcBoxOperation proxy $proxyGroup -DetailedOnly
    Write-ArcBoxHostEvent proxy ok
    Write-ArcBoxJournal proxy INFO 'Proxy: Squid accepted the lab baseline configuration and is active. The lab allowlist changes are a separate student step.' -Milestone -Durable
}

$shellPayload = Join-Path $PSScriptRoot 'ArcBox.LinuxShell.sh'
$shellOperation = Start-ArcBoxOperation 'guest-access' 'Stage Ubuntu lab shell enhancement' 'ArcBox.LinuxShell.sh' -DetailedOnly
$shellStaged = $false
try {
    Receive-ArcBoxPinnedScript $artifactBase 'ArcBox.LinuxShell.sh' $shellPayload
    $shellStaged = $true
} catch {
    Complete-ArcBoxOperation 'guest-access' $shellOperation -Failure $_ -ContinueOnFailure
}
if ($shellStaged) {
    Complete-ArcBoxOperation 'guest-access' $shellOperation -DetailedOnly
}

function Complete-ArcBoxUbuntuSetup {
    param([string]$Name,$Session)
    $label = if ($Name -ceq $Ubuntu01vmName) { 'Ubuntu-01' } else { 'Ubuntu-02' }
    Write-ArcBoxGuestPackageInventory $Session $label net-tools
    if ($shellStaged) {
        $operation = Start-ArcBoxOperation 'guest-access' 'Configure the Ubuntu lab shell' $Name -DetailedOnly
        try {
            Send-ArcBoxLinuxFile -Session $Session -Path $shellPayload -Destination '/usr/local/bin/arc-status' -Mode '0755'
            Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock {
                $PSNativeCommandUseErrorActionPreference = $true
                & /usr/local/bin/arc-status --install-profile
            }
        } catch {
            Complete-ArcBoxOperation 'guest-access' $operation -Failure $_ -ContinueOnFailure
            return
        }

        Complete-ArcBoxOperation 'guest-access' $operation -DetailedOnly
    }
}

Write-Header "Onboarding Arc-enabled servers"

Write-ArcBoxHostEvent arc-connect start
$onboardingStarted = [datetimeoffset]::UtcNow

# Onboarding the nested VMs as Azure Arc-enabled servers
$connectFilter = (Get-ArcBoxConnectOutputFilter).ToString()
$agentStatus = Get-ArcBoxAgentStatusCommand
Write-Output "Onboarding the nested Windows VMs as Azure Arc-enabled servers"

$arcFailures = @{}
$arcConnected = @{}
$pendingArcInventory = @{}
$arcFeatures = @{Started=$false; Failures=@{}}
$registrationLinks = @{}
function Start-ArcBoxGuestArcJob {
    param([string]$Name)
    $failure = Invoke-ArcBoxGuestRegistration $Name {
        $windows = $Name -ceq $Win2k25vmName
        if (!$windows) {
            $ubuntuInstaller = Join-Path $PSScriptRoot 'installArcAgentUbuntu.sh'
            Assert-ArcBoxPrivateScript $ubuntuInstaller $ubuntuPins['installArcAgentUbuntu.sh'].Sha256
            Send-ArcBoxLinuxFile -Session $guestSessions[$Name] -Path $ubuntuInstaller `
                -Destination '/var/lib/arcbox-provisioning/arcbox-install-agent.sh' -Mode '0600'
        }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        Write-ArcBoxJournal arc-connect INFO "${Name}: requesting Arc installer; guest execution is not yet confirmed." -Detail @{target=$Name; outcome='dispatch'}
        try {
            $accessToken = ConvertFrom-SecureString ((Get-AzAccessToken -AsSecureString).Token) -AsPlainText
            if ($windows) {
                $job = Invoke-Command -VMName $Name -Credential $WindowsCredential -AsJob -ErrorAction Stop -ScriptBlock {
                    & (Join-Path $using:nestedVMArcBoxDir 'installArcAgent.ps1') -AccessToken $using:accessToken `
                        -SpnTenantId $using:tenantId -SubscriptionId $using:subscriptionId -ResourceGroup $using:resourceGroup `
                        -AzureLocation $using:azureLocation -FilterSource $using:connectFilter
                }
            } else {
                $job = Invoke-Command -Session $guestSessions[$Name] -AsJob -ErrorAction Stop `
                    -ScriptBlock (Get-ArcBoxUbuntuInstallerCommand) -ArgumentList $accessToken, $resourceGroup, $tenantId, $azureLocation, $subscriptionId, $connectFilter, $Name
            }
            $pendingGuests[$Name] = @{Phase='arc'; Job=$job; Watch=$watch}
        } finally { $accessToken = $null }
    }
    if ($failure) { $arcFailures[$Name] = $failure }
}

function Complete-ArcBoxGuestArcJob {
    param([string]$Name,$Branch)
    $vmTarget = $Name
    $windows = $Name -ceq $Win2k25vmName
    $installer = if ($windows) { 'installArcAgent.ps1' } else { 'installArcAgentUbuntu.sh' }
    $stage = if ($windows) { 'Win2K25 Arc onboarding' } else { 'Ubuntu-01 Arc onboarding' }
    $transport = if ($windows) { 'PowerShell Direct' } else { 'SSH remoting' }
    $log = if ($windows) {
        'Win2K25: %ProgramFiles%\ArcBoxGuestAgent\installationlog.txt (MSI); %ProgramData%\AzureConnectedMachineAgent\Log\azcmagent.log (connect).'
    } else {
        'Ubuntu-01: /var/log/arcbox-install-agent.log (stage and exit); /var/opt/azcmagent/log/azcmagent.log (connect).'
    }
    $failure = Invoke-ArcBoxGuestRegistration $Name {
        Invoke-ArcBoxGuestInstaller $installer $stage -Transport $transport -NonBlocking -Guest $Name `
            -Group $resourceGroup -Subscription $subscriptionId -Tenant $tenantId -RegistrationLinks $registrationLinks `
            -GuestLog $log -DispatchedWatch $Branch.Watch -Action { Receive-ArcBoxGuestJob $Branch.Job } -ReadStatus {
            Receive-ArcBoxAgentStatusJob {
                if ($windows) {
                    Invoke-Command -VMName $vmTarget -Credential $WindowsCredential -ScriptBlock $agentStatus -AsJob -ErrorAction Stop
                } else {
                    Invoke-Command -Session $guestSessions[$vmTarget] -ScriptBlock $agentStatus -AsJob -ErrorAction Stop
                }
            }
        }
    }
    if ($failure) {
        $arcFailures[$Name] = $failure
    } else {
        $pendingArcInventory[$Name] = @{Clock=[Diagnostics.Stopwatch]::StartNew(); NextRead=0}
    }
}

function Start-ArcBoxUbuntuMaintenance {
    param([string]$Name,$Session)
    $queueInitial = $Name -ceq $Ubuntu02vmName
    $operation = Start-ArcBoxOperation packages 'Configure Ubuntu maintenance' $Name -DetailedOnly
    try {
        $job = Invoke-Command -Session $Session -AsJob -ErrorAction Stop -ArgumentList $queueInitial -ScriptBlock {
            param([bool]$Queue)
            $ErrorActionPreference = 'Stop'
            $PSNativeCommandUseErrorActionPreference = $false
            # systemctl enable reports created symlinks on stderr even on success.
            & sudo -n /usr/bin/python3 -I -B /var/lib/arcbox-provisioning/arcbox_apt.py `
                configure-maintenance /var/lib/arcbox-provisioning 2>$null
            if ($LASTEXITCODE -ne 0) { throw "Ubuntu maintenance configuration failed (exit $LASTEXITCODE)." }
            if ($Queue) {
                & sudo -n /usr/bin/systemctl --no-block start arcbox-maintenance.service 2>$null
                if ($LASTEXITCODE -ne 0) { throw "Ubuntu maintenance request failed (exit $LASTEXITCODE)." }
            }
        }
        $pendingGuests[$Name] = @{Phase='maintenance'; Job=$job; Operation=$operation; QueueInitial=$queueInitial}
    } catch {
        Complete-ArcBoxOperation packages $operation -Failure $_ -ContinueOnFailure
    }
}

function Request-ArcBoxGuestArcFeatures {
    param([string]$Name,[string]$ResourceId)
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $true
    if ($Name -ceq $Win2k25vmName) {
        az monitor data-collection rule association create --name "vmInsighitsWindows" --rule-id $vmInsightsDCR --resource $ResourceId --only-show-errors
        az monitor data-collection rule association create --name "changeTrackingWindows" --rule-id $changeTrackingDCR --resource $ResourceId --only-show-errors
        az connectedmachine extension create --name AzureMonitorWindowsAgent --publisher Microsoft.Azure.Monitor --type AzureMonitorWindowsAgent --machine-name $Name --resource-group $resourceGroup --location $azureLocation --enable-auto-upgrade true --tags createdBy=copilot --no-wait
        Write-ArcBoxJournal arc-features INFO 'Azure Monitor Agent requested on Win2K25. Installation and version were not yet verified.' -DetailedOnly -Durable
        az connectedmachine extension create --name ChangeTracking-Windows --publisher Microsoft.Azure.ChangeTrackingAndInventory --type-handler-version 2.42 --type ChangeTracking-Windows --machine-name $Name --resource-group $resourceGroup --location $azureLocation --enable-auto-upgrade --tags createdBy=copilot --no-wait
        Write-ArcBoxJournal arc-features INFO 'Change Tracking on Win2K25: handler 2.42 requested. Installation and actual version were not yet verified.' -DetailedOnly -Durable
        az connectedmachine assess-patches --resource-group $resourceGroup --name $Name --no-wait
        $dependencyAgentSetting = '{\"enableAMA\":\"true\"}'
        try {
            $null = az connectedmachine extension create --name DependencyAgent --publisher Microsoft.Azure.Monitoring.DependencyAgent --type-handler-version 9.10 --type DependencyAgentWindows --machine-name $Name --resource-group $resourceGroup --location $azureLocation --settings $dependencyAgentSetting --enable-auto-upgrade --tags createdBy=copilot --no-wait
            if ($LASTEXITCODE -ne 0) { throw 'Dependency Agent extension request was not accepted.' }
        } catch {
            Write-ArcBoxJournal arc-features WARNING 'VM Insights Map: Dependency Agent request failed on Win2K25; other feature requests continue.' `
                -Operation 'Request Dependency Agent' -Failure $_ -Detail @{target=$Name; map='request_failed'; nativeExit=$LASTEXITCODE} -DetailedOnly -Durable
            return
        }
        Write-ArcBoxJournal arc-features INFO 'VM Insights Map: handler 9.10 requested on Win2K25; fresh map data not verified.' `
            -Operation 'Request Dependency Agent' -Detail @{target=$Name; map='requested'} -DetailedOnly -Durable
    } elseif ($Name -ceq $Ubuntu01vmName) {
        az monitor data-collection rule association create --name "vmInsighitsLinux" --rule-id $vmInsightsDCR --resource $ResourceId --only-show-errors
        az monitor data-collection rule association create --name "changeTrackingLinux" --rule-id $changeTrackingDCR --resource $ResourceId --only-show-errors
        az connectedmachine extension create --name AzureMonitorLinuxAgent --publisher Microsoft.Azure.Monitor --type AzureMonitorLinuxAgent --machine-name $Name --resource-group $resourceGroup --location $azureLocation --enable-auto-upgrade true --tags createdBy=copilot --no-wait
        Write-ArcBoxJournal arc-features INFO 'Azure Monitor Agent requested on Ubuntu-01. Installation and version were not yet verified.' -DetailedOnly -Durable
        az connectedmachine assess-patches --resource-group $resourceGroup --name $Name --no-wait
    } else {
        throw 'Unexpected guest for Arc feature requests.'
    }
}

function Update-ArcBoxGuestArcBranches {
    foreach ($name in @($pendingArcInventory.Keys)) {
        $probe = $pendingArcInventory[$name]
        if ($probe.Clock.Elapsed.TotalSeconds -lt $probe.NextRead) { continue }
        $result = Read-ArcBoxGuestArcInventory $name $resourceGroup $subscriptionId $onboardingStarted $probe.Clock $registrationLinks
        $probe.NextRead = [Math]::Min(600, $probe.Clock.Elapsed.TotalSeconds + 10)
        if (!$result) { continue }
        $pendingArcInventory.Remove($name)
        if ($result.Failure) {
            $arcFailures[$name] = $result.Failure
        } else {
            $arcConnected[$name] = [datetime]::UtcNow.ToString('o')
            if (!$arcFeatures.Started) {
                Write-ArcBoxHostEvent arc-features start
                $arcFeatures.Started = $true
            }
            try { Request-ArcBoxGuestArcFeatures $name $result.Id }
            catch {
                $arcFeatures.Failures[$name] = $_
                Write-ArcBoxJournal arc-features ERROR "${name}: a required Arc feature request failed; other guests continue." `
                    -Failure $_ -Detail @{target=$name} -Operation 'Request guest Arc features' -Durable
            }
        }
        if ($name -ceq $Ubuntu01vmName) {
            Start-ArcBoxUbuntuMaintenance $name $guestSessions[$name]
        }
    }
}

function Receive-ArcBoxGuestBranches {
    param([hashtable]$Pending,[scriptblock]$CompleteBranch)
    while ($Pending.Count -or $pendingArcInventory.Count) {
        Update-ArcBoxGuestArcBranches
        if (!$Pending.Count) {
            if ($pendingArcInventory.Count) { Start-Sleep -Seconds 5 }
            continue
        }
        $jobs = @($Pending.Values | ForEach-Object { $_.Job })
        $completed = Wait-Job -Job $jobs -Any -Timeout 5 -ErrorAction Stop
        if (!$completed) { continue }
        $name = @($Pending.Keys | Where-Object { $Pending[$_].Job.InstanceId -eq $completed.InstanceId })[0]
        if (!$name) { throw 'Completed guest job could not be bound to a guest.' }
        $branch = $Pending[$name]
        $Pending.Remove($name)
        & $CompleteBranch $name $branch
    }
}

Start-ArcBoxGuestArcJob $Win2k25vmName
# Keep one host journal writer while the independent remote jobs run.
$workbookFailure = $null
$previousAzConfig = $env:AZURE_CONFIG_DIR
try { & $PrepareWorkbook }
catch { $workbookFailure = $_ }
finally { $env:AZURE_CONFIG_DIR = $previousAzConfig }

Receive-ArcBoxGuestBranches $pendingGuests {
    param($Name,$Branch)
    $session = $guestSessions[$Name]
    switch ($Branch.Phase) {
        'package' {
            try {
                Complete-ArcBoxGuestLabPackage $Branch
                if ($Name -ceq $ProxyvmName) {
                    Complete-ArcBoxProxySetup $session
                    $proxy07.baselineActive = $true
                } else {
                    Complete-ArcBoxUbuntuSetup $Name $session
                }
            } catch {
                $packageFailures[$Name] = $_
                Write-ArcBoxJournal packages ERROR "${Name}: package branch failed; other guests continue." `
                    -Failure $_ -Operation 'Complete guest APT and setup' -Durable
                if ($Name -ceq $ProxyvmName) {
                    Complete-ArcBoxOperation proxy $proxyGroup -Failure $_ -DetailedOnly
                    Write-ArcBoxHostEvent proxy failed proxy-config -Failure $_
                }
                break
            }
            if ($Name -ceq $Ubuntu01vmName) { Start-ArcBoxGuestArcJob $Name }
            if ($Name -ne $ProxyvmName -and !$pendingGuests.ContainsKey($Name)) {
                Start-ArcBoxUbuntuMaintenance $Name $session
            }
        }
        'arc' {
            Complete-ArcBoxGuestArcJob $Name $Branch
            if ($Name -ceq $Ubuntu01vmName -and $arcFailures.ContainsKey($Name)) {
                Start-ArcBoxUbuntuMaintenance $Name $session
            }
        }
        'maintenance' {
            try { Receive-ArcBoxGuestJob $Branch.Job | Out-Null }
            catch {
                Complete-ArcBoxOperation packages $Branch.Operation -Failure $_ -ContinueOnFailure
                break
            }
            Complete-ArcBoxOperation packages $Branch.Operation -DetailedOnly
            if ($Branch.QueueInitial) {
                Write-ArcBoxJournal packages INFO "${Name}: initial Ubuntu maintenance requested; completion not verified." `
                    -Operation 'Queue Ubuntu maintenance' -Detail @{target=$Name; outcome='requested'} -DetailedOnly
            }
        }
        default { throw 'Unexpected guest job phase.' }
    }
}
if ($packageFailures.ContainsKey($Ubuntu01vmName)) {
    $arcFailures[$Ubuntu01vmName] = $packageFailures[$Ubuntu01vmName]
    Write-ArcBoxJournal arc-connect WARNING 'Ubuntu-01 onboarding not dispatched because its package prerequisites failed.' `
        -Failure $packageFailures[$Ubuntu01vmName] -Detail @{target=$Ubuntu01vmName; outcome='not-reached'} -Milestone -Durable
}

$expectedGuests = $Win2k25vmName,$Win2k22vmName,$SQLvmName,$Ubuntu01vmName,$Ubuntu02vmName,$ProxyvmName
$guestStates = @{}
try {
    Get-VM -Name $expectedGuests -ErrorAction Stop | ForEach-Object { $guestStates[$_.Name] = [string]$_.State }
} catch {
    Write-ArcBoxJournal servers WARNING 'Nested VM inventory is incomplete; missing observations are not credited.' -Failure $_ -Milestone
}
$missingGuests = @($expectedGuests | Where-Object { !$guestStates.ContainsKey($_) }).Count
$stoppedGuests = @($expectedGuests | Where-Object { $guestStates.ContainsKey($_) -and $guestStates[$_] -cne 'Running' }).Count
$expectedArc = $Win2k25vmName,$Ubuntu01vmName
$connected = @($expectedArc | Where-Object { $arcConnected.ContainsKey($_) }).Count
try {
    $tests = Join-Path $Env:ArcBoxDir 'Tests'
    $running = $expectedGuests.Count - $missingGuests - $stoppedGuests
    $observedOk = $running + $connected
    $notObserved = $missingGuests + $expectedArc.Count - $connected
    # The existing BGInfo profile still reads these two filenames.
    $readback = [ordered]@{
        (Join-Path $tests 'arcbox-tests-succeeded.txt') = "$observedOk/8 observed OK"
        (Join-Path $tests 'arcbox-tests-failed.txt') = "$stoppedGuests ($notObserved unverified)"
        (Join-Path $Env:ArcBoxDir 'Status\DeploymentStatus.txt') =
            "LevelUp desktop snapshot ($( [datetime]::UtcNow.ToString('u') ))`r`n" +
            "VMs running: $running/6; not running: $stoppedGuests; not observed: $missingGuests.`r`n" +
            "Azure Arc: $connected/2 expected connections verified.`r`n" +
            "This is not a student readiness verdict.`r`n"
    }
    foreach ($entry in $readback.GetEnumerator()) {
        $dest = $entry.Key
        $temp = Join-Path (Split-Path -Parent $dest) ([guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [IO.File]::WriteAllText($temp, [string]$entry.Value, [Text.Encoding]::ASCII)
            [IO.File]::Move($temp, $dest, $true)
        } finally { [IO.File]::Delete($temp) }
    }
} catch {
    Write-ArcBoxJournal servers WARNING 'LevelUp desktop snapshot could not be published. Provisioning continues.' -Failure $_ -Milestone
}
if ($arcFailures.Count -eq 0) {
    Write-ArcBoxHostEvent arc-connect ok
} else {
    $connectedCount = $arcConnected.Count
    Write-ArcBoxJournal arc-connect WARNING "Azure Arc: $connectedCount of 2 expected guests verified Connected. Provisioning continues; affected Arc exercises require recovery." `
        -Milestone -Durable -Detail @{outcome='incomplete'; connected=$connectedCount; expected=2}
    foreach ($guest in ($arcFailures.Keys | Sort-Object)) {
        Write-ArcBoxArcFeaturesNotReached $guest $arcFailures[$guest]
    }
}
$featureFailure = $null
if ($arcFeatures.Failures.Count) {
    $featureFailure = $arcFeatures.Failures[(@($arcFeatures.Failures.Keys | Sort-Object)[0])]
    Write-ArcBoxHostEvent arc-features failed arc-feature -Failure $featureFailure
} elseif ($arcFeatures.Started) {
    Write-ArcBoxHostEvent arc-features requested
}

#az connectedmachine extension create --name MDE.Windows --machine-name $machine.name $Win2k25vmName --resource-group $resourceGroup --publisher "Microsoft.Azure.Security" --type "MDE.Windows" --type-handler-version "1.0" --location $azureLocation --enable-auto-upgrade --no-wait

if ($null -ne $DeliveryFacts) {
    $arcUnregistered = @{}
    try {
        if ($workbookFailure) { $DeliveryFacts.workspace = New-ArcBoxDeliveryObservation failed workspace-or-workbook-failed }
        elseif (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'workbook.ok') -PathType Leaf) {
            $DeliveryFacts.workspace = New-ArcBoxDeliveryObservation passed workspace-and-workbook-observed
        }
        $DeliveryFacts['guest-vms'] = if ($missingGuests) {
            New-ArcBoxDeliveryObservation not_verified guest-inventory-incomplete
        } elseif ($stoppedGuests) {
            New-ArcBoxDeliveryObservation failed guest-not-running
        } else { New-ArcBoxDeliveryObservation passed six-guests-running }
        $guestHostnames = @{}
        $DeliveryFacts['linux-access'] = Get-ArcBoxDeliveryLinuxState $guestSessions $addresses $guestHostnames
        $DeliveryFacts['onboarding-boundary'] = Get-ArcBoxDeliveryOnboardingState $guestSessions $WindowsCredential $arcUnregistered
        $DeliveryFacts['arc-connected'] = if ($connected -eq $expectedArc.Count) {
            New-ArcBoxDeliveryObservation passed two-arc-connections-observed
        } else { New-ArcBoxDeliveryObservation not_verified expected-arc-connections-missing }
        $DeliveryFacts['sql-helpers'] = if (Test-Path -LiteralPath (Join-Path $env:ArcBoxDir 'InstallArcSQLExtensionAtScale.ps1') -PathType Leaf) {
            New-ArcBoxDeliveryObservation passed sql-helper-staged-and-copy-verified
        } else { New-ArcBoxDeliveryObservation failed sql-offline-helper-missing }
        $edition = if ($env:sqlServerEdition -in 'Standard','Enterprise') { $env:sqlServerEdition } else { 'Developer' }
        $sql = Get-ArcBoxDeliverySql $WindowsCredential $edition
        if ($sql.state -cin 'sql-query-and-edition-verified','sql-sample-or-edition-unexpected','sql-query-failed' -and $sql.ssms -is [bool]) {
            $DeliveryFacts['sql-engine'] = New-ArcBoxDeliveryObservation $(if ($sql.state -ceq 'sql-query-and-edition-verified') {'passed'} else {'failed'}) $sql.state
            $DeliveryFacts['sql-client'] = if ($sql.ssms) { New-ArcBoxDeliveryObservation passed ssms-installed }
                else { New-ArcBoxDeliveryObservation failed ssms-not-found-in-image }
        } else {
            $DeliveryFacts['sql-engine'] = New-ArcBoxDeliveryObservation not_verified sql-guest-readback-unavailable
            $DeliveryFacts['sql-client'] = New-ArcBoxDeliveryObservation not_verified sql-guest-readback-unavailable
        }
        $proxyProbe = { Test-ArcBoxDeliveryProxy $guestSessions[$ProxyvmName] $addresses[$ProxyvmName] }
        try {
            if ($proxy07.baselineActive) {
                $DeliveryFacts.proxy = Invoke-ArcBoxDeliveryProxyRepair $PSScriptRoot $proxyProbe { Start-ArcBoxDeliverySquid $guestSessions[$ProxyvmName] }
            } else { $DeliveryFacts.proxy = & $proxyProbe }
        } catch {
            $DeliveryFacts.proxy = New-ArcBoxDeliveryObservation not_verified proxy-probe-unavailable
            Write-ArcBoxJournal proxy WARNING 'Factory proxy check could not complete; no remediation success is inferred.' -Failure $_ -Milestone
        }
    } catch {
        Write-ArcBoxJournal servers WARNING 'Factory observations are incomplete. Missing checks block delivery, not technical provisioning.' `
            -Failure $_ -Operation 'Collect factory checks' -Milestone
    }
}

if ($packageFailures.Count) {
    throw $packageFailures[(@($packageFailures.Keys | Sort-Object)[0])]
}
if ($featureFailure) { throw $featureFailure }
if ($workbookFailure) { throw $workbookFailure }

if ($null -ne $DeliveryFacts) {
    try {
        # Carry only observations from this invocation. The private report lists its own fixed catalog.
        $boundary = $DeliveryFacts['onboarding-boundary']
        $times = @($arcConnected.Values) + @($arcUnregistered.Values) + @($boundary.observedUtc, $DeliveryFacts.proxy.observedUtc)
        $DeliveryFacts.studentBaseline = @{
            observedUtc = $times | Where-Object { $_ } | Sort-Object | Select-Object -First 1
            proxyStatus = if ($DeliveryFacts.proxy) { $DeliveryFacts.proxy.status } else { 'not_verified' }
            arcConnected = @($arcConnected.Keys | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object)
            arcUnregistered = @($arcUnregistered.Keys | Sort-Object)
        }
        # Reuse the host keys pinned by the worker. Never copy its private authentication key.
        $DeliveryFacts.studentSshHosts = @(foreach ($name in $linuxGuests) {
            $role = $name.ToLowerInvariant()
            $expected = if ($name -ceq $ProxyvmName) { 'proxy' } else { $role }
            $ip = $addresses[$name]
            if ($guestHostnames[$name] -ine $expected -or $ip -cnotmatch '\A10\.10\.1\.(?:1[0-9]{2}|200)\z') { continue }
            $key = Get-ArcBoxLinuxKnownHost $name $ip $sshOptions[$name].UserKnownHostsFile
            if ($key) { @{role=$role; hostname=$expected; address=$ip; hostKey=$key} }
        })
    } catch {
        Write-Warning 'Student 07 baseline or SSH host pins could not be collected.' -WarningAction Continue
    }
}

} finally {
    foreach ($branch in $pendingGuests.Values) {
        try { Receive-ArcBoxGuestJob $branch.Job | Out-Null }
        catch {
            Write-ArcBoxJournal servers WARNING 'A dispatched guest job could not be drained after interruption.' `
                -Failure $_ -Operation 'Drain guest job' -Durable
        }
    }
    if ($guestSessions.Count) {
        try { Remove-PSSession -Session @($guestSessions.Values) -ErrorAction Stop }
        catch {
            Write-ArcBoxJournal servers WARNING 'One or more owned guest sessions could not be closed.' `
                -Failure $_ -Operation 'Close guest sessions' -Durable
        }
    }
}
