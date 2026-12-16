#requires -Version 7.0
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Invoke-ArcBoxStudent07.ps1')

function Confirm-ArcBox07ToolWindow([string]$Image, [int]$SessionId, [string[]]$Arguments = @()) {
    $start = [Diagnostics.ProcessStartInfo]::new($Image)
    $start.UseShellExecute = $false
    foreach ($arg in $Arguments) { $start.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($start)
    if (!$process) { return $false }
    try {
        $seen = $false
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (!$process.HasExited -and $watch.ElapsedMilliseconds -lt 6000) {
            $process.Refresh()
            if ($process.SessionId -eq $SessionId -and $process.MainWindowHandle -ne [IntPtr]::Zero) {
                $seen = $true
                break
            }
            Start-Sleep -Milliseconds 150
        }
        # A broker or an existing window never satisfies this check.
        if ($process.HasExited) { return $false }
        if (!$process.CloseMainWindow() -or !$process.WaitForExit(3000)) { return $false }
        return $seen
    } finally { $process.Dispose() }
}

function Invoke-ArcBox07Native([string]$Executable, [string[]]$Arguments, [string]$OutputFile) {
    if (!('ArcBox.Student07Output' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Threading.Tasks;
namespace ArcBox {
    public static class Student07Output {
        public static async Task<string> Drain(StreamReader stream) {
            var buf = new char[1024];
            var text = new StringBuilder();
            bool excess = false;
            int n;
            while ((n = await stream.ReadAsync(buf, 0, buf.Length).ConfigureAwait(false)) != 0) {
                if (text.Length + n <= 12000 && !excess) text.Append(buf, 0, n);
                else excess = true;
            }
            return excess ? null : text.ToString();
        }
    }
}
'@
    }
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $proc = [Diagnostics.Process]::Start($info)
    if (!$proc) { return }
    try {
        $proc.StandardInput.Close()
        $out = [ArcBox.Student07Output]::Drain($proc.StandardOutput)
        $err = [ArcBox.Student07Output]::Drain($proc.StandardError)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (!$proc.WaitForExit(100)) {
            if ($clock.ElapsedMilliseconds -gt 10000 -or
                ($OutputFile -and [IO.File]::Exists($OutputFile) -and [IO.FileInfo]::new($OutputFile).Length -gt 4096)) {
                $proc.Kill($true)
                $null = $proc.WaitForExit(1000)
                return
            }
        }
        if (!$out.Wait(1000) -or !$err.Wait(1000) -or $null -eq $out.Result -or $null -eq $err.Result) { return }
        [pscustomobject]@{code=$proc.ExitCode; stdout=$out.Result; stderr=$err.Result}
    } finally { $proc.Dispose() }
}

function Get-ArcBox07SshTarget($Context, [string]$Target) {
    $path = Join-Path $PSScriptRoot 'student-ssh.json'
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $cfg = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    if ($cfg.labInstanceId -cne $Context.labInstanceId -or $cfg.release -cne $Context.release) { return }
    $rows = @($cfg.hosts | Where-Object role -CEQ $Target)
    if ($rows.Count -ne 1) { return }
    $t = $rows[0]
    if ($t.address -cnotmatch '\A10\.10\.1\.(?:1[0-9]{2}|200)\z' -or
        $t.hostKey -cnotmatch '\A[A-Za-z0-9+/]{68}\z' -or $t.hostname -ine $Target -or
        @($cfg.hosts | Where-Object address -CEQ $t.address).Count -ne 1) { return }
    $t
}

function Confirm-ArcBox07Ubuntu($Name, $Target, $Context) {
    $targetInfo = Get-ArcBox07SshTarget $Context $Target
    $identity = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.ssh\arcbox07'
    if (!$targetInfo -or !(Test-Path -LiteralPath $identity -PathType Leaf) -or
        (Get-Item -LiteralPath $identity -Force).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        return New-ArcBox07Result not_verified 'student-ssh-context-unavailable'
    }
    $bin = Join-Path $env:SystemRoot 'System32\OpenSSH'
    $scratch = [IO.Directory]::CreateTempSubdirectory('arcbox-07-')
    try {
        $known = Join-Path $scratch.FullName 'known_hosts'
        [IO.File]::WriteAllText($known, "$($targetInfo.address) ssh-ed25519 $($targetInfo.hostKey)`n")
        # No discovery, TOFU, password prompt, proxy or reuse of the provisioning private key.
        $opts = @('-F','none','-i',$identity,'-o',('UserKnownHostsFile="{0}"' -f $known),'-o','GlobalKnownHostsFile=none',
                  '-o','StrictHostKeyChecking=yes','-o','UpdateHostKeys=no','-o','BatchMode=yes',
                  '-o','IdentitiesOnly=yes','-o','IdentityAgent=none','-o','HostKeyAlgorithms=ssh-ed25519',
                  '-o','ConnectTimeout=5','-o','NumberOfPasswordPrompts=0')
        $peer = "jumpstart@$($targetInfo.address)"
        if ($Name -eq 'ubuntu-student-tty') {
            $command = 'env HISTFILE=/dev/null /usr/bin/timeout 7s bash -ilc ''test -t 0 && test -t 1 && test "$(id -un)" = jumpstart && test "$(id -u)" -ne 0 && printf "ARCBOX07 %s\n" "$(hostname)"'''
            $r = Invoke-ArcBox07Native (Join-Path $bin 'ssh.exe') ($opts + @('-tt',$peer,$command))
            if (!$r -or $r.code -ne 0) { return New-ArcBox07Result not_verified 'student-ssh-session-unavailable' }
            $hostPattern = [regex]::Escape([string]$targetInfo.hostname)
            $expectedArc = if ($Target -eq 'arcbox-ubuntu-01') { 'Connected' }
                           else { 'Not registered|Unavailable \(local tool not found\)' }
            if ($r.stdout -notmatch "(?m)^ARCBOX07 $hostPattern`r?$" -or
                $r.stdout -notmatch "(?m)^Welcome to $hostPattern \| [^|\r\n]+ \| jumpstart`r?$" -or
                $r.stdout -notmatch "(?m)^Arc connection\s+(?:$expectedArc)`r?$" -or
                ($Target -eq 'arcbox-ubuntu-02' -and $r.stdout -match 'Unavailable \(local tool not found\)' -and
                    $r.stdout -notmatch '(?m)^Arc agent\s+Not installed')) {
                return New-ArcBox07Result failed 'student-ubuntu-tty-contract-mismatch'
            }
            return New-ArcBox07Result passed 'student-ubuntu-tty-observed'
        }
        $r = Invoke-ArcBox07Native (Join-Path $bin 'ssh.exe') ($opts + @('-T',$peer,'printf "%s\n" ARCBOX07-quiet'))
        if (!$r -or $r.code -ne 0) { return New-ArcBox07Result not_verified 'student-ssh-session-unavailable' }
        if ($r.stdout -cnotin "ARCBOX07-quiet`n","ARCBOX07-quiet`r`n" -or $r.stderr) {
            return New-ArcBox07Result failed 'student-ubuntu-transfer-contract-mismatch'
        }
        $download = Join-Path $scratch.FullName 'hostname'
        $r = Invoke-ArcBox07Native (Join-Path $bin 'scp.exe') ($opts + @('-q', "${peer}:/etc/hostname", $download)) $download
        if (!$r -or $r.code -ne 0) { return New-ArcBox07Result not_verified 'student-scp-unavailable' }
        if ($r.stdout -or $r.stderr -or ![IO.File]::Exists($download) -or
            [IO.FileInfo]::new($download).Length -gt 255 -or
            ([IO.File]::ReadAllText($download).TrimEnd("`r","`n")) -ine $targetInfo.hostname) {
            return New-ArcBox07Result failed 'student-ubuntu-transfer-contract-mismatch'
        }
        return New-ArcBox07Result passed 'student-ubuntu-quiet-transfer-observed'
    } finally {
        foreach ($name in 'known_hosts','hostname') { [IO.File]::Delete((Join-Path $scratch.FullName $name)) }
        [IO.Directory]::Delete($scratch.FullName, $false)
    }
}

function Confirm-ArcBox07ShellProfiles {
    $command = @'
$expected = Join-Path $PSHOME 'Profile.ps1'
$loaded = @(Get-Command -Name Write-Header,exec -CommandType Function -ErrorAction SilentlyContinue |
    Where-Object { $_.ScriptBlock.File -ieq $expected })
if ($loaded.Count -eq 2) { [Console]::Write('ARCBOX07-PROFILES-LOADED'); exit 0 }
[Console]::Write('ARCBOX07-PROFILES-NOT-LOADED'); exit 1
'@
    $checks = @(foreach ($image in (Join-Path $PSHOME 'pwsh.exe'),
                                    (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')) {
        if (!(Test-Path -LiteralPath $image -PathType Leaf)) {
            'profile-file-missing'
            continue
        }
        $probe = Invoke-ArcBox07Native $image @('-NoLogo','-NonInteractive','-Command',$command)
        if ($probe -and $probe.code -eq 0 -and $probe.stdout -ceq 'ARCBOX07-PROFILES-LOADED' -and !$probe.stderr) {
            'loaded'
        } elseif ($probe -and $probe.code -eq 1 -and $probe.stdout -ceq 'ARCBOX07-PROFILES-NOT-LOADED' -and !$probe.stderr) {
            'student-shell-profile-not-loaded'
        } else { 'unverified' }
    })
    foreach ($failure in 'profile-file-missing','student-shell-profile-not-loaded') {
        if ($failure -cin $checks) { return New-ArcBox07Result failed $failure }
    }
    if ($checks.Count -eq 2 -and 'unverified' -cnotin $checks) {
        return New-ArcBox07Result passed 'student-shell-profiles-loaded'
    }
    New-ArcBox07Result not_verified 'student-shell-profile-launch-unverified'
}

function Confirm-ArcBox07WorkerBaseline($Name, $Target, $Ready) {
    $baseline = $Ready.baseline
    if ($baseline -and $baseline.observedUtc) {
        if ($Name -ceq 'arc-initial-state' -and $Target -cin 'arcbox-win2k25','arcbox-ubuntu-01' -and
            $baseline.arcConnected -is [array] -and $Target -cin $baseline.arcConnected) {
            return New-ArcBox07Result passed 'worker-arc-connected-observed'
        }
        if ($Name -ceq 'proxy-initial-service' -and $Target -ceq 'arcbox-proxy' -and
            $baseline.proxyActive -is [bool] -and $baseline.proxyActive) {
            return New-ArcBox07Result passed 'worker-proxy-active-observed'
        }
    }
    New-ArcBox07Result not_verified 'worker-initial-state-not-observed'
}

function Wait-ArcBox07WorkerCheckpoint {
    param([string]$Path, $Context, [TimeSpan]$Timeout = [TimeSpan]::FromSeconds(45))
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (Test-Path -LiteralPath $Path) {
            $file = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
            if ($file.PSIsContainer -or $file.Length -gt 1024 -or
                $file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Invalid ArcBox 07 worker checkpoint.'
            }
            $ready = Get-Content -Raw -LiteralPath $Path -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($ready.labInstanceId -cne $Context.labInstanceId -or $ready.release -cne $Context.release -or
                !$ready.completedUtc -or ([datetimeoffset]$ready.completedUtc).Offset -ne [TimeSpan]::Zero) {
                throw 'Foreign or undated ArcBox 07 worker checkpoint.'
            }
            return $ready
        }
        $remaining = ($Timeout - $clock.Elapsed).TotalMilliseconds
        if ($remaining -le 0) { break }
        Start-Sleep -Milliseconds ([int][Math]::Min(250, [Math]::Ceiling($remaining)))
    } while ($clock.Elapsed -lt $Timeout)
    throw 'ArcBox 07 worker checkpoint not observed; learner checks did not start.'
}

function Invoke-ArcBox07ObservedSession {
    $context = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'instance.json') | ConvertFrom-Json
    $profile = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'student07-profile.v2.json') | ConvertFrom-Json
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if ($context.labInstanceId -cnotmatch '\A[a-f0-9]{32}\z' -or $context.release -cnotmatch '\A[a-f0-9]{40}\z' -or
        $profile.profile -cne 'ITPro' -or $profile.profileVersion -cne 'itpro-initial-v2' -or
        $identity.User.Value -cne $context.studentSid -or $sessionId -le 0 -or
        $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'ArcBox 07 requires the matching lab instance and non-elevated student session.'
    }
    # The factory can observe post-reboot.ok before the separate learner checkpoint is published.
    $ready = Wait-ArcBox07WorkerCheckpoint (Join-Path $PSScriptRoot 'worker-finished.json') $context
    $folder = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ArcBox\Acceptance07'
    $null = [IO.Directory]::CreateDirectory($folder)
    $output = Join-Path $folder "$($context.labInstanceId).json"
    if ([IO.File]::Exists($output)) { return }
    $report = New-ArcBox07Report $profile $context $sessionId $true {
        param($name,$target,$session)
        switch ($name) {
            'windows-shell-profiles' { return Confirm-ArcBox07ShellProfiles }
            { $_ -cin 'arc-initial-state','proxy-initial-service' } {
                return Confirm-ArcBox07WorkerBaseline $name $target $ready
            }
            'windows-tool-windows' {
                $putty = Join-Path $env:ProgramFiles 'ArcBox PuTTY\putty.exe'
                $terminal = Join-Path $env:ProgramFiles 'ArcBox Windows Terminal\WindowsTerminal.exe'
                if (!(Test-Path -LiteralPath $putty -PathType Leaf) -or !(Test-Path -LiteralPath $terminal -PathType Leaf)) {
                    return New-ArcBox07Result failed 'student-tool-image-missing'
                }
                $puttySeen = Confirm-ArcBox07ToolWindow $putty $session
                $terminalSeen = Confirm-ArcBox07ToolWindow $terminal $session @('-w','new',(Join-Path $PSHOME 'pwsh.exe'),'-NoProfile')
                if ($puttySeen -and $terminalSeen) { return New-ArcBox07Result passed 'student-tool-windows-observed' }
                return New-ArcBox07Result not_verified 'student-tool-window-or-close-unverified'
            }
            { $_ -in 'ubuntu-student-tty','ubuntu-student-quiet-transfer' } {
                return Confirm-ArcBox07Ubuntu $name $target $context
            }
            default { Invoke-ArcBox07Probe $name $target $session }
        }
    }
    $sid = $sessionId.ToString([Globalization.CultureInfo]::InvariantCulture)
    $report.sessionRef = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::ASCII.GetBytes("$($context.labInstanceId):$sid"))).ToLowerInvariant()
    $temp = Join-Path $folder ('.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temp, (($report | ConvertTo-Json -Depth 10) + "`n"), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temp, $output, $false)
    } finally { [IO.File]::Delete($temp) }
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-ArcBox07ObservedSession }
