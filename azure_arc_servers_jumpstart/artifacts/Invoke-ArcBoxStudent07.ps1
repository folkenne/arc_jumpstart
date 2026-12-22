#requires -Version 7.0
param()
$ErrorActionPreference = 'Stop'

function New-ArcBox07Result($State, $Code) {
    [ordered]@{state = $State; proof = [ordered]@{code = $Code}}
}

function Get-ArcBox07PresentationBinding($Context, [datetime]$Boot) {
    $who = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
        if ($session -le 0 -or $who.User.Value -ceq 'S-1-5-18' -or $who.User.Value -cne $Context.studentSid -or
            ([Security.Principal.WindowsPrincipal]::new($who)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
            $Context.labInstanceId -cnotmatch '\A[a-f0-9]{32}\z' -or $Context.release -cnotmatch '\A[a-f0-9]{40}\z') { return }
        if (!('ArcBox.PresentationLogon' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace ArcBox {
    public static class PresentationLogon {
        [StructLayout(LayoutKind.Sequential)] private struct Luid { public uint Low; public int High; }
        [StructLayout(LayoutKind.Sequential)] private struct TokenStatistics {
            public Luid TokenId, AuthenticationId;
            public long ExpirationTime;
            public int TokenType, ImpersonationLevel;
            public uint DynamicCharged, DynamicAvailable, GroupCount, PrivilegeCount;
            public Luid ModifiedId;
        }
        [DllImport("advapi32.dll", SetLastError=true)]
        private static extern bool GetTokenInformation(IntPtr token, int type, out TokenStatistics value, int size, out int returned);
        public static string Read(IntPtr token) {
            TokenStatistics value; int returned, size = Marshal.SizeOf(typeof(TokenStatistics));
            if (!GetTokenInformation(token, 10, out value, size, out returned) || returned != size) return null;
            return value.AuthenticationId.High.ToString("x8") + value.AuthenticationId.Low.ToString("x8");
        }
    }
}
'@ -ErrorAction Stop
        }
        $logon = [ArcBox.PresentationLogon]::Read($who.Token)
        if (!$logon) { return }
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes(
            "$($Context.labInstanceId)|$($Context.release)|$($Boot.ToString('o'))|$session|$logon"))).ToLowerInvariant()
    } finally { $who.Dispose() }
}

function Write-ArcBox07PresentationState([string]$Binding, [ValidateSet('pending','ready','failed')][string]$State,
    [datetimeoffset]$Started) {
    $display = Join-Path $env:LOCALAPPDATA 'ArcBox-Presentation'
    $null = [IO.Directory]::CreateDirectory($display)
    $pending = Join-Path $display ('.07-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $record = @{binding=$Binding;state=$State;startedUtc=$Started.UtcDateTime.ToString('o');atUtc=[datetime]::UtcNow.ToString('o')}
        [IO.File]::WriteAllText($pending, ($record | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($pending,(Join-Path $display 'student07-state.json'),$true)
    } finally { [IO.File]::Delete($pending) }
}

function Get-ArcBox07Inventory {
    if (!(Get-Command Get-VM -Module Hyper-V -ErrorAction Ignore)) { return }
    # The six decisions must share a single observation under this session token.
    [pscustomobject]@{VMs=@(Hyper-V\Get-VM -ErrorAction Stop); observedUtc=[datetime]::UtcNow.ToString('o')}
}

function Get-ArcBox07Terminal([hashtable]$Snapshot) {
    if (!$Snapshot.ContainsKey('terminal')) {
        $Snapshot.terminal = $null
        $Snapshot.terminal = Get-AppxPackage -Name Microsoft.WindowsTerminal -ErrorAction Stop | Select-Object -First 1
    }
    $Snapshot.terminal
}

function Invoke-ArcBox07Probe($Name, $Target, $SessionId, [hashtable]$Snapshot = @{}) {
    switch ($Name) {
        'rdp-session' {
            if (!('ArcBox.Student07Session' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace ArcBox {
    public static class Student07Session {
        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSQuerySessionInformationW(IntPtr server, int session, int type, out IntPtr data, out int bytes);
        [DllImport("wtsapi32.dll")] private static extern void WTSFreeMemory(IntPtr data);
        public static int Protocol(int session) {
            IntPtr data;
            int bytes;
            if (!WTSQuerySessionInformationW(IntPtr.Zero,session,16,out data,out bytes)) { return -1; }
            try { return bytes >= 2 ? Marshal.ReadInt16(data) : -1; }
            finally { WTSFreeMemory(data); }
        }
    }
}
'@
            }
            $protocol = [ArcBox.Student07Session]::Protocol($SessionId)
            if ($protocol -eq 2) { return New-ArcBox07Result passed 'rdp-session-observed' }
            return New-ArcBox07Result not_verified 'rdp-session-not-observed'
        }
        'windows-shortcuts' {
            $programs = [Environment]::GetFolderPath('CommonPrograms')
            $shell = New-Object -ComObject WScript.Shell
            $app = Get-ArcBox07Terminal $Snapshot
            if (!$app.InstallLocation) { return New-ArcBox07Result failed 'shortcut-missing-or-unexpected' }
            $expected = @{
                'ArcBox - PuTTY.lnk' = (Join-Path $env:ProgramFiles 'PuTTY\putty.exe')
                'ArcBox - Windows Terminal.lnk' = (Join-Path $app.InstallLocation 'WindowsTerminal.exe')
            }
            foreach ($name in $expected.Keys) {
                $path = Join-Path $programs $name
                if (!(Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop)) {
                    return New-ArcBox07Result failed 'shortcut-missing-or-unexpected'
                }
                $link = $shell.CreateShortcut($path)
                if ($link.TargetPath -ine $expected[$name] -or $link.Arguments -or
                    !(Test-Path -LiteralPath $expected[$name] -PathType Leaf -ErrorAction Stop)) {
                    return New-ArcBox07Result failed 'shortcut-missing-or-unexpected'
                }
            }
            return New-ArcBox07Result passed 'shortcut-targets-observed'
        }
        'windows-profiles-staged' {
            $required = (Join-Path $PSHOME 'Profile.ps1'),
                        (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Profile.ps1')
            foreach ($path in $required) {
                if (!(Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop)) {
                    return New-ArcBox07Result failed 'profile-file-missing'
                }
                $stream = [IO.File]::OpenRead($path)
                try {
                    if ($stream.Length -eq 0) { return New-ArcBox07Result failed 'profile-file-missing' }
                } finally { $stream.Dispose() }
            }
            return New-ArcBox07Result passed 'profile-files-readable'
        }
        'windows-presentation-settings' {
            $formats = Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\International'
            $desktop = Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Desktop'
            $overlay = Join-Path ([IO.Path]::GetTempPath()) 'BGInfo.bmp'
            if ($formats.sTimeFormat -cne 'HH:mm:ss' -or $formats.sShortTime -cne 'HH:mm' -or
                $desktop.Wallpaper -ine $overlay -or !(Test-Path -LiteralPath $overlay -PathType Leaf -ErrorAction Stop)) {
                return New-ArcBox07Result failed 'expected-presentation-settings-missing'
            }
            return New-ArcBox07Result passed 'profile-presentation-settings-observed'
        }
        'vm-running' {
            if (!$Snapshot.ContainsKey('inventory')) {
                $Snapshot.inventory = $null
                $Snapshot.inventory = Get-ArcBox07Inventory
            }
            if (!$Snapshot.inventory) { return New-ArcBox07Result not_verified 'vm-inventory-unavailable' }
            $vm = @($Snapshot.inventory.VMs | Where-Object { $_.Name -ieq $Target })
            if ($vm.Count -ne 1 -or $vm[0].State -ne 'Running') {
                $result = New-ArcBox07Result failed 'vm-not-running-or-missing'
            } else {
                $result = New-ArcBox07Result passed 'vm-running-observed'
            }
            $result.observedUtc = $Snapshot.inventory.observedUtc
            return $result
        }
        default { throw 'Unknown ArcBox 07 probe.' }
    }
}

function New-ArcBox07Report($Profile, $Context, [int]$SessionId, [bool]$StudentContext, [scriptblock]$Probe) {
    $start = $null
    $checks = @(foreach ($spec in $Profile.checks) {
        foreach ($target in $spec.targets) {
            $began = $ended = $null
            if (!$StudentContext) {
                $result = New-ArcBox07Result not_run 'student-context-not-attested'
            } elseif (!$spec.probe) {
                $result = New-ArcBox07Result not_run 'student-probe-not-implemented'
            } else {
                $began = [datetime]::UtcNow.ToString('o')
                if (!$start) { $start = $began }
                try { $result = & $Probe $spec.probe $target $SessionId }
                catch { $result = New-ArcBox07Result not_verified 'probe-unavailable' }
                $ended = [datetime]::UtcNow.ToString('o')
                if ($spec.probe -ceq 'vm-running' -and $result.observedUtc) { $began = $ended = $result.observedUtc }
            }
            [ordered]@{stageId=$spec.stageId;checkId=$spec.checkId;targetId=$target;startedUtc=$began;
                completedUtc=$ended;state=$result.state;proof=$result.proof}
        }
    })
    $verdict = if ('failed' -cin $checks.state) { 'failed' }
               elseif (@($checks | Where-Object state -CNE 'passed').Count) { 'not_verified' }
               else { 'passed' }
    [ordered]@{schemaVersion=1;kind='arcbox-student-07';profile=$Profile.profile;profileVersion=$Profile.profileVersion;
        labInstanceId=$Context.labInstanceId;release=$Context.release;evaluationId=[guid]::NewGuid().ToString('N');
        perspective=$(if ($StudentContext) {'student-session'} else {'unverified'});
        startedUtc=$start;completedUtc=[datetime]::UtcNow.ToString('o');verdict=$verdict;checks=$checks}
}

function Invoke-ArcBox07Session {
    $context = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'instance.json') | ConvertFrom-Json
    $ready = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'worker-finished.json') | ConvertFrom-Json
    $profile = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'student07-profile.v1.json') | ConvertFrom-Json
    if ($context.labInstanceId -cnotmatch '\A[a-f0-9]{32}\z' -or $context.release -cnotmatch '\A[a-f0-9]{40}\z' -or
        $context.labInstanceId -cne $ready.labInstanceId -or $context.release -cne $ready.release -or
        $profile.profile -cne 'ITPro' -or $profile.profileVersion -cne 'itpro-initial-v1') {
        throw 'ArcBox 07 lab identity or worker checkpoint does not match.'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if ($identity.User.Value -cne $context.studentSid -or $sessionId -le 0 -or
        $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'ArcBox 07 requires the delivered non-elevated interactive lab account.'
    }
    $folder = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ArcBox\Acceptance07'
    $null = [IO.Directory]::CreateDirectory($folder)
    $output = Join-Path $folder "$($context.labInstanceId).json"
    if ([IO.File]::Exists($output)) { return }
    $report = New-ArcBox07Report $profile $context $sessionId $true ${function:Invoke-ArcBox07Probe}
    $temp = Join-Path $folder ('.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temp, (($report | ConvertTo-Json -Depth 10) + "`n"), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temp, $output, $false)
    } finally { [IO.File]::Delete($temp) }
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-ArcBox07Session }
