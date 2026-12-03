param(
    [Parameter(Mandatory)][string]$SqlHelperPath,
    [Parameter(Mandatory)][string]$SqlHelperSha256,
    [Parameter(Mandatory)][pscredential]$WindowsCredential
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

# Archive exising log file and crate new one
$logFilePath = "$Env:ArcBoxLogsDir\ArcServersLogonScript.log"
if ([System.IO.File]::Exists($logFilePath)) {
    $archivefile = "$Env:ArcBoxLogsDir\ArcServersLogonScript-" + (Get-Date -Format "yyyyMMddHHmmss")
    Rename-Item -Path $logFilePath -NewName $archivefile -Force
}

Start-Transcript -Path $logFilePath -Append | Out-Null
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

# Create the nested VMs if not already created
Write-Header "Create Hyper-V VMs"

# Onboard nested Windows and Linux VMs to Azure Arc
Write-Header "Fetching Nested VMs"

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
foreach ($name in $linuxGuests) {
    Add-VMNetworkAdapterAcl -VMName $name -RemoteIPAddress '169.254.169.254/32' -Direction Outbound -Action Deny
    $acl = @(Get-VMNetworkAdapterAcl -VMName $name | Where-Object {
        [string]$_.Direction -eq 'Outbound' -and [string]$_.Action -eq 'Deny' -and $_.RemoteAddress -eq '169.254.169.254'
    })
    if ($acl.Count -ne 1) { throw "Missing IMDS isolation before starting $name." }
}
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
    foreach ($name in $linuxGuests) {
        Invoke-ArcBoxOperation guest-access 'Copy Linux worker public key' $name -ParentOperationId $accessGroup.operationId -DetailedOnly -Command {
            Copy-VMFile -VMName $name -SourcePath "$privateKey.pub" `
                -DestinationPath "/home/$nestedLinuxUsername/.ssh/authorized_keys" -FileSource Host -CreateFullPath -Force -ErrorAction Stop
        }
    }
    $sshOptions = @{}
    $addresses = [ordered]@{}
    $addresses[$Ubuntu01vmName] = $Ubuntu01VmIp
    $addresses[$Ubuntu02vmName] = $Ubuntu02VmIp
    $addresses[$ProxyvmName] = $ProxyVmIp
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

#Installing Squid proxy on the Proxy VM
Write-Output "Installing Squid proxy on the Proxy VM"

# Load the baseline allowlist; the student still adds the Gateway URL and restarts Squid.
Write-ArcBoxHostEvent proxy start
$proxyGroup = Start-ArcBoxOperation proxy 'Prepare the lab proxy' $ProxyvmName -DetailedOnly
try {
    $ProxySessions = New-PSSession -HostName $ProxyVmIp -KeyFilePath $privateKey -UserName $nestedLinuxUsername -Options $proxySsh -ErrorAction Stop
    Invoke-ArcBoxOperation proxy 'Install Squid package' $ProxyvmName -ParentOperationId $proxyGroup.operationId -DetailedOnly -Command {
      Invoke-Command -Session $ProxySessions -ErrorAction Stop -ScriptBlock {
        $PSNativeCommandUseErrorActionPreference = $false
        $null = sudo -n hostnamectl set-hostname proxy 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Could not set the proxy hostname (exit $LASTEXITCODE)." }
        $null = sudo -n apt-get -o Acquire::Retries=2 update 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Proxy apt-get update failed (exit $LASTEXITCODE)." }
        $null = sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install --yes squid 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Squid package installation failed (exit $LASTEXITCODE)." }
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
} catch {
    Complete-ArcBoxOperation proxy $proxyGroup -Failure $_ -DetailedOnly
    Write-ArcBoxHostEvent proxy failed proxy-config
    throw
}
Complete-ArcBoxOperation proxy $proxyGroup -DetailedOnly
Write-ArcBoxHostEvent proxy ok
Write-ArcBoxJournal proxy INFO 'Proxy: Squid accepted the lab baseline configuration and is active. The lab allowlist changes are a separate student step.' -Milestone -Durable
#Remove-PSSession -Session $ProxySessions

#Install net-tools for ifconfig usage and python 3.10 for hybrid worker on Ubuntu-01 and Ubuntu-02
Write-ArcBoxJournal guest-access INFO 'Opening the Ubuntu-01 SSH session; the Arc installer has not been requested.'
try {
    $Ubuntu1Session = New-PSSession -HostName $Ubuntu01VmIp -KeyFilePath $privateKey -UserName $nestedLinuxUsername -Options $ubuntu01Ssh -ErrorAction Stop
} catch {
    Write-ArcBoxJournal guest-access ERROR 'Ubuntu-01 SSH did not open. The Arc installer was not invoked; check VM readiness, its address and SSH service.' `
        -Failure $_ -Operation 'Open Ubuntu-01 SSH session' -LastConfirmed 'No installer dispatch; no installer log was expected.'
    throw 'Ubuntu-01 SSH did not open. Check the client administrator log.'
}
Write-ArcBoxJournal guest-access INFO 'Ubuntu-01 SSH opened. This confirms session access, not an Arc connection.'
Invoke-JSSudoCommand -Session $Ubuntu1Session -Command "sudo apt-get update"
Invoke-JSSudoCommand -Session $Ubuntu1Session -Command "sudo apt install net-tools -y"
Write-ArcBoxGuestPackageInventory $Ubuntu1Session 'Ubuntu-01' net-tools
# Invoke-JSSudoCommand -Session $Ubuntu1Session -Command "sudo apt install python3.10 -y"
# Invoke-JSSudoCommand -Session $Ubuntu1Session -Command "sudo update-alternatives --install /usr/bin/python3 python3 /usr/bin/python3.10 110"
# Invoke-JSSudoCommand -Session $Ubuntu1Session -Command "sudo update-alternatives --install /usr/bin/python3 python3 /usr/bin/python3.12 120"
# Automatically set Python 3.10 as the default
# Invoke-JSSudoCommand -Session $Ubuntu1Session -Command "sudo update-alternatives --set python3 /usr/bin/python3.10"
#Remove-PSSession -Session $Ubuntu1Session

$Ubuntu2Session = New-PSSession -HostName $Ubuntu02VmIp -KeyFilePath $privateKey -UserName $nestedLinuxUsername -Options $ubuntu02Ssh
Invoke-JSSudoCommand -Session $Ubuntu2Session -Command "sudo apt-get update"
Invoke-JSSudoCommand -Session $Ubuntu2Session -Command "sudo apt install net-tools -y"
Write-ArcBoxGuestPackageInventory $Ubuntu2Session 'Ubuntu-02' net-tools
# Invoke-JSSudoCommand -Session $Ubuntu2Session -Command "sudo apt install python3.10 -y"
# Invoke-JSSudoCommand -Session $Ubuntu2Session -Command "sudo update-alternatives --install /usr/bin/python3 python3 /usr/bin/python3.10 110"
# Invoke-JSSudoCommand -Session $Ubuntu2Session -Command "sudo update-alternatives --install /usr/bin/python3 python3 /usr/bin/python3.12 120"
# Automatically set Python 3.10 as the default
# Invoke-JSSudoCommand -Session $Ubuntu2Session -Command "sudo update-alternatives --set python3 /usr/bin/python3.10"
#Remove-PSSession -Session $Ubuntu2Session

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
    foreach ($ubuntu in @(@{Name=$Ubuntu01vmName; Session=$Ubuntu1Session}, @{Name=$Ubuntu02vmName; Session=$Ubuntu2Session})) {
        $operation = Start-ArcBoxOperation 'guest-access' 'Configure the Ubuntu lab shell' $ubuntu.Name -DetailedOnly
        try {
            Send-ArcBoxLinuxFile -Session $ubuntu.Session -Path $shellPayload -Destination '/usr/local/bin/arc-status' -Mode '0755'
            Invoke-Command -Session $ubuntu.Session -ErrorAction Stop -ScriptBlock {
                $PSNativeCommandUseErrorActionPreference = $true
                & /usr/local/bin/arc-status --install-profile
            }
        } catch {
            Complete-ArcBoxOperation 'guest-access' $operation -Failure $_ -ContinueOnFailure
            continue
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

$arcAttempts = @{}
$registrationLinks = @{}
$arcAttempts[$Win2k25vmName] = Invoke-ArcBoxGuestRegistration $Win2k25vmName {
    try {
        $accessToken = ConvertFrom-SecureString ((Get-AzAccessToken -AsSecureString).Token) -AsPlainText
        Invoke-ArcBoxGuestInstaller 'installArcAgent.ps1' 'Win2K25 Arc onboarding' -Transport 'PowerShell Direct' -NonBlocking -Guest $Win2k25vmName `
        -Group $resourceGroup -Subscription $subscriptionId -Tenant $tenantId -RegistrationLinks $registrationLinks `
        -GuestLog 'Win2K25: %ProgramFiles%\ArcBoxGuestAgent\installationlog.txt (MSI); %ProgramData%\AzureConnectedMachineAgent\Log\azcmagent.log (connect).' -Action {
        Invoke-Command -VMName $Win2k25vmName -Credential $WindowsCredential -ErrorAction Stop -WarningAction SilentlyContinue -InformationAction SilentlyContinue -ScriptBlock {
            & (Join-Path $using:nestedVMArcBoxDir 'installArcAgent.ps1') -AccessToken $using:accessToken `
                -SpnTenantId $using:tenantId -SubscriptionId $using:subscriptionId -ResourceGroup $using:resourceGroup `
                -AzureLocation $using:azureLocation -FilterSource $using:connectFilter
        }
    } -ReadStatus {
        Receive-ArcBoxAgentStatusJob {
            Invoke-Command -VMName $Win2k25vmName -Credential $WindowsCredential -ScriptBlock $agentStatus -AsJob -ErrorAction Stop
        }
        }
    } finally { $accessToken = $null }
}

Write-Output "Onboarding the nested Linux VMs as an Azure Arc-enabled servers"
$ubuntuInstaller = Join-Path $PSScriptRoot 'installArcAgentUbuntu.sh'
$ubuntuAptHelper = Join-Path $PSScriptRoot 'arcbox_apt.py'
$ubuntuPins = Get-ArcBoxScriptPins -TemplateBaseUrl $artifactBase
Assert-ArcBoxPrivateScript $ubuntuInstaller $ubuntuPins['installArcAgentUbuntu.sh'].Sha256
Assert-ArcBoxPrivateScript $ubuntuAptHelper $ubuntuPins['arcbox_apt.py'].Sha256
Send-ArcBoxLinuxFile -Session $Ubuntu1Session -Path $ubuntuAptHelper `
    -Destination '/var/lib/arcbox-provisioning/arcbox_apt.py' -Mode '0600'
Send-ArcBoxLinuxFile -Session $Ubuntu1Session -Path $ubuntuInstaller `
    -Destination '/var/lib/arcbox-provisioning/arcbox-install-agent.sh' -Mode '0600'
$arcAttempts[$Ubuntu01vmName] = Invoke-ArcBoxGuestRegistration $Ubuntu01vmName {
    try {
        $accessToken = ConvertFrom-SecureString ((Get-AzAccessToken -AsSecureString).Token) -AsPlainText
        Invoke-ArcBoxGuestInstaller 'installArcAgentUbuntu.sh' 'Ubuntu-01 Arc onboarding' -Transport 'SSH remoting' -NonBlocking -Guest $Ubuntu01vmName `
        -Group $resourceGroup -Subscription $subscriptionId -Tenant $tenantId -RegistrationLinks $registrationLinks `
        -GuestLog 'Ubuntu-01: /var/log/arcbox-install-agent.log (stage and exit); /var/opt/azcmagent/log/azcmagent.log (connect).' -Action {
        Invoke-Command -Session $Ubuntu1Session -ErrorAction Stop -WarningAction SilentlyContinue -InformationAction SilentlyContinue `
            -ScriptBlock (Get-ArcBoxUbuntuInstallerCommand) -ArgumentList $accessToken, $resourceGroup, $tenantId, $azureLocation, $subscriptionId, $connectFilter, $Ubuntu01vmName
    } -ReadStatus {
        Receive-ArcBoxAgentStatusJob {
            Invoke-Command -Session $Ubuntu1Session -ScriptBlock $agentStatus -AsJob -ErrorAction Stop
        }
        }
    } finally { $accessToken = $null }
}

#WorkshopPlus: adding DCRs and extensins for 2025 and Ubuntu-1
Write-Host "Assigning Data collection rules to Arc-enabled machines"
$baseline = Wait-ArcBoxBaselineRegistration -Group $resourceGroup -Subscription $subscriptionId -NotBefore $onboardingStarted `
    -Attempts $arcAttempts -RegistrationLinks $registrationLinks
if ($baseline.Failures.Count -eq 0) {
    Write-ArcBoxHostEvent arc-connect ok
} else {
    $connectedCount = $baseline.Connected.Count
    Write-ArcBoxJournal arc-connect WARNING "Azure Arc: $connectedCount of 2 expected guests verified Connected. Provisioning continues; affected Arc exercises require recovery." `
        -Milestone -Durable -Detail @{outcome='incomplete'; connected=$connectedCount; expected=2}
    foreach ($guest in ($baseline.Failures.Keys | Sort-Object)) {
        Write-ArcBoxArcFeaturesNotReached $guest $baseline.Failures[$guest]
    }
}
$windowsArcMachine = $baseline.Connected[$Win2k25vmName]
$linuxArcMachine = $baseline.Connected[$Ubuntu01vmName]
if ($baseline.Connected.Count) {
    Write-ArcBoxHostEvent arc-features start
    $previousErrorPreference = $ErrorActionPreference
try {
    # This task runs under verified PowerShell 7; fail on a rejected native CLI request.
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $true
    if ($windowsArcMachine) {
        az monitor data-collection rule association create --name "vmInsighitsWindows" --rule-id $vmInsightsDCR --resource $windowsArcMachine --only-show-errors
        az monitor data-collection rule association create --name "changeTrackingWindows" --rule-id $changeTrackingDCR --resource $windowsArcMachine --only-show-errors
        az connectedmachine extension create --name AzureMonitorWindowsAgent --publisher Microsoft.Azure.Monitor --type AzureMonitorWindowsAgent --machine-name $Win2k25vmName --resource-group $resourceGroup --location $azureLocation --enable-auto-upgrade true --tags createdBy=copilot --no-wait
        Write-ArcBoxJournal arc-features INFO 'Azure Monitor Agent requested on Win2K25. Installation and version were not yet verified.' -DetailedOnly -Durable
        az connectedmachine extension create --name ChangeTracking-Windows --publisher Microsoft.Azure.ChangeTrackingAndInventory --type-handler-version 2.42 --type ChangeTracking-Windows --machine-name $Win2k25vmName --resource-group $resourceGroup --location $azureLocation --enable-auto-upgrade --tags createdBy=copilot --no-wait
        Write-ArcBoxJournal arc-features INFO 'Change Tracking on Win2K25: handler 2.42 requested. Installation and actual version were not yet verified.' -DetailedOnly -Durable
        az connectedmachine assess-patches --resource-group $resourceGroup --name $Win2k25vmName --no-wait
        $dependencyAgentSetting = '{\"enableAMA\":\"true\"}'
        $mapRequested = $false
        try {
            $null = az connectedmachine extension create --name DependencyAgent --publisher Microsoft.Azure.Monitoring.DependencyAgent --type-handler-version 9.10 --type DependencyAgentWindows --machine-name $Win2k25vmName --settings $dependencyAgentSetting --resource-group $resourceGroup --location $azureLocation --enable-auto-upgrade --tags createdBy=copilot --no-wait
            if ($LASTEXITCODE -ne 0) { throw 'Dependency Agent extension request was not accepted.' }
            $mapRequested = $true
        } catch {
            Write-ArcBoxJournal arc-features WARNING 'VM Insights Map: Dependency Agent request failed on Win2K25; other feature requests continue.' `
                -Operation 'Request Dependency Agent' -Failure $_ -Detail @{target=$Win2k25vmName; map='request_failed'; nativeExit=$LASTEXITCODE} -DetailedOnly -Durable
        }
        if ($mapRequested) {
            Write-ArcBoxJournal arc-features INFO 'VM Insights Map: handler 9.10 requested on Win2K25; fresh map data not verified.' `
                -Operation 'Request Dependency Agent' -Detail @{target=$Win2k25vmName; map='requested'} -DetailedOnly -Durable
        }
    }
    if ($linuxArcMachine) {
        az monitor data-collection rule association create --name "vmInsighitsLinux" --rule-id $vmInsightsDCR --resource $linuxArcMachine --only-show-errors
        az monitor data-collection rule association create --name "changeTrackingLinux" --rule-id $changeTrackingDCR --resource $linuxArcMachine --only-show-errors
        az connectedmachine extension create --name AzureMonitorLinuxAgent --publisher Microsoft.Azure.Monitor --type AzureMonitorLinuxAgent --machine-name $Ubuntu01vmName --resource-group $resourceGroup --location $azureLocation --enable-auto-upgrade true --tags createdBy=copilot --no-wait
        Write-ArcBoxJournal arc-features INFO 'Azure Monitor Agent requested on Ubuntu-01. Installation and version were not yet verified.' -DetailedOnly -Durable
        az connectedmachine assess-patches --resource-group $resourceGroup --name $Ubuntu01vmName --no-wait
    }

    Write-ArcBoxHostEvent arc-features requested
} catch {
    Write-ArcBoxHostEvent arc-features failed arc-feature
    throw
} finally {
    $ErrorActionPreference = $previousErrorPreference
    $PSNativeCommandUseErrorActionPreference = $false
}
}

#az connectedmachine extension create --name MDE.Windows --machine-name $machine.name $Win2k25vmName --resource-group $resourceGroup --publisher "Microsoft.Azure.Security" --type "MDE.Windows" --type-handler-version "1.0" --location $azureLocation --enable-auto-upgrade --no-wait

# Prepare the wallpaper without using the service account's desktop settings.
Convert-JSImageToBitMap -SourceFilePath "$Env:ArcBoxDir\wallpaper.png" -DestinationFilePath "$Env:ArcBoxDir\wallpaper.bmp"

} finally {
    Get-PSSession | Remove-PSSession -ErrorAction SilentlyContinue
    try { Stop-Transcript | Out-Null }
    catch { Write-Warning 'Nested setup could not close its transcript; check the administrator journals.' -WarningAction Continue }
}

