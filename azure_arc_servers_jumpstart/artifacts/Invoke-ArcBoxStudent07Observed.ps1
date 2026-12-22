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
    $expectedHost = if ($Target -ceq 'arcbox-proxy') { 'proxy' } else { $Target }
    if ($t.address -cnotmatch '\A10\.10\.1\.(?:1[0-9]{2}|200)\z' -or
        $t.hostKey -cnotmatch '\A[A-Za-z0-9+/]{68}\z' -or $t.hostname -ine $expectedHost -or
        @($cfg.hosts | Where-Object address -CEQ $t.address).Count -ne 1) { return }
    $t
}

function Get-ArcBox07StudentIdentity {
    Join-Path ([Environment]::GetFolderPath('UserProfile')) '.ssh\arcbox07'
}

function Confirm-ArcBox07Ubuntu($Name, $Target, $Context) {
    $targetInfo = Get-ArcBox07SshTarget $Context $Target
    $identity = Get-ArcBox07StudentIdentity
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
        if ($Name -cin 'ubuntu-student-tty','proxy-ssh-entry') {
            $command = 'env HISTFILE=/dev/null /usr/bin/timeout 7s bash -ilc ''test -t 0 && test -t 1 && test "$(id -un)" = jumpstart && test "$(id -u)" -ne 0 && printf "ARCBOX07 %s\n" "$(hostname)"'''
            $r = Invoke-ArcBox07Native (Join-Path $bin 'ssh.exe') ($opts + @('-tt',$peer,$command))
            if (!$r -or $r.code -ne 0) { return New-ArcBox07Result not_verified 'student-ssh-session-unavailable' }
            $hostPattern = [regex]::Escape([string]$targetInfo.hostname)
            if ($Name -ceq 'proxy-ssh-entry') {
                if ($r.stdout -match "(?m)^ARCBOX07 $hostPattern`r?$") {
                    return New-ArcBox07Result passed 'student-proxy-tty-observed'
                }
                return New-ArcBox07Result failed 'student-proxy-tty-contract-mismatch'
            }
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
    if ($baseline -and $baseline.observedUtc -and
        [datetimeoffset]$baseline.observedUtc -ge [datetimeoffset]$Ready.bootUtc -and
        [datetimeoffset]$baseline.observedUtc -le [datetimeoffset]$Ready.completedUtc) {
        if ($Name -ceq 'arc-initial-state' -and $Target -cin 'arcbox-win2k25','arcbox-ubuntu-01' -and
            $baseline.arcConnected -is [array] -and $Target -cin $baseline.arcConnected) {
            return New-ArcBox07Result passed 'worker-arc-connected-observed'
        }
        if ($Name -ceq 'arc-initial-state' -and $Target -cin 'arcbox-win2k22','arcbox-ubuntu-02','arcbox-sql' -and
            $baseline.arcUnregistered -is [array] -and $Target -cin $baseline.arcUnregistered) {
            return New-ArcBox07Result passed 'worker-arc-unregistered-observed'
        }
        if ($Name -ceq 'proxy-initial-service' -and $Target -ceq 'arcbox-proxy') {
            if ($baseline.proxyStatus -ceq 'passed') { return New-ArcBox07Result passed 'worker-proxy-check-passed' }
            if ($baseline.proxyStatus -ceq 'failed') { return New-ArcBox07Result failed 'worker-proxy-check-failed' }
        }
    }
    New-ArcBox07Result not_verified 'worker-initial-state-not-observed'
}

function Read-ArcBox07Journey([string]$Path, $Context, $Ready, [string]$SessionRef) {
    # A missing adapter must not block or repeat student actions. Its readback is
    # independently matched to the observer's one-use challenge during collection.
    try {
        $file = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($file.PSIsContainer -or $file.Length -gt 4096 -or $file.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
        $bytes = [IO.File]::ReadAllBytes($file.FullName)
        $w = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json -ErrorAction Stop
        if ($w.labInstanceId -cne $Context.labInstanceId -or $w.release -cne $Context.release -or
            $w.sessionRef -cne $SessionRef -or $w.challenge -cnotmatch '\A[a-f0-9]{32}\z' -or
            !$w.bootUtc -or !$w.observedUtc -or !$w.sessionOpenedUtc -or
            [datetimeoffset]$w.bootUtc -ne [datetimeoffset]$Ready.bootUtc -or
            [datetimeoffset]$w.sessionOpenedUtc -lt [datetimeoffset]$Ready.completedUtc -or
            [datetimeoffset]$w.observedUtc -lt [datetimeoffset]$w.sessionOpenedUtc -or
            [datetimeoffset]$w.observedUtc -gt [datetimeoffset]::UtcNow) { return }
        [pscustomobject]@{facts=$w;sha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()}
    } catch { return }
}

function Confirm-ArcBox07Journey($Name, $Facts) {
    # Only observations, never a success flag or a direct launch, satisfy these checks.
    switch ($Name) {
        'rdp-entry-path' {
            if ($Facts.route -ceq 'rdp-direct' -and $Facts.peerSha256 -cmatch '\A[a-f0-9]{64}\z' -and
                $Facts.eventId -is [long] -and $Facts.eventId -eq 21) {
                return New-ArcBox07Result passed 'student-rdp-entry-observed'
            }
        }
        'initial-boundary' {
            if ($Facts.priorSessions -is [long] -and $Facts.priorSessions -eq 0 -and
                $Facts.initialWindowRef -cmatch '\A[a-f0-9]{32}\z') {
                return New-ArcBox07Result passed 'student-first-session-observed'
            }
        }
        'windows-interactive-tools' {
            if ($Facts.windows.console -ieq 'arcbox-win2k22' -and $Facts.windows.computer -ieq 'arcbox-win2k22' -and
                $Facts.windows.echo -ceq $Facts.challenge -and $Facts.windows.transport -ceq 'vmconnect') {
                return New-ArcBox07Result passed 'student-vmconnect-shell-observed'
            }
        }
        'sql-student-ssms' {
            $sql = $Facts.sql
            if ($sql.console -ieq 'arcbox-sql' -and $sql.transport -ceq 'vmconnect' -and
                $sql.application -ceq 'Microsoft SQL Server Management Studio - Query' -and
                $sql.computer -ieq 'arcbox-sql' -and $sql.database -imatch '\AAdventureWorksLT[0-9]{4}\z' -and
                $sql.echo -ceq $Facts.challenge -and $sql.products -is [long] -and $sql.products -gt 0 -and
                $sql.incremental -is [long] -and $sql.incremental -eq 0) {
                return New-ArcBox07Result passed 'student-ssms-query-observed'
            }
        }
    }
    New-ArcBox07Result not_verified 'student-journey-not-observed'
}

function Initialize-ArcBox07PresentationOracle {
    if ('ArcBox.Student07Presentation' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
namespace ArcBox {
    public static class Student07Presentation {
        private sealed class Bmp {
            public readonly int Width, Height;
            private readonly byte[] data;
            private readonly int offset, stride, bytesPerPixel;
            private readonly bool topDown;
            public Bmp(byte[] b) {
                if (b.Length < 54 || b[0] != 0x42 || b[1] != 0x4d) throw new InvalidDataException();
                int header = BitConverter.ToInt32(b, 14), height = BitConverter.ToInt32(b, 22);
                int bits = BitConverter.ToUInt16(b, 28);
                Width = BitConverter.ToInt32(b, 18);
                if (header < 40 || header > b.Length - 14 || Width <= 0 || Width > 3840 ||
                    height == 0 || height < -2160 || height > 2160 || BitConverter.ToUInt16(b, 26) != 1 ||
                    (bits != 24 && bits != 32) || BitConverter.ToInt32(b, 30) != 0) throw new InvalidDataException();
                Height = Math.Abs(height); topDown = height < 0; bytesPerPixel = bits / 8;
                stride = (Width * bytesPerPixel + 3) & ~3;
                offset = BitConverter.ToInt32(b, 10);
                if (offset < 14 + header || offset > b.Length - stride * Height) throw new InvalidDataException();
                data = b;
            }
            public int At(int x, int y) {
                int pos = offset + (topDown ? y : Height - 1 - y) * stride + x * bytesPerPixel;
                return (data[pos+2] << 16) | (data[pos+1] << 8) | data[pos];
            }
        }
        public sealed class ProbeSet {
            public readonly int Width, Height;
            internal readonly int[] Points;
            internal ProbeSet(int width, int height, int[] points) { Width = width; Height = height; Points = points; }
        }
        private static int Distance(int a, int b) {
            return Math.Max(Math.Abs((a >> 16) - (b >> 16)),
                Math.Max(Math.Abs(((a >> 8) & 255) - ((b >> 8) & 255)), Math.Abs((a & 255) - (b & 255))));
        }
        public static ProbeSet Select(byte[] original, byte[] composed) {
            Bmp plain, overlay;
            try { plain = new Bmp(original); overlay = new Bmp(composed); }
            catch (InvalidDataException) { return null; }
            if (plain.Width != overlay.Width || plain.Height != overlay.Height) return null;
            var points = new List<int>();
            var clock = Stopwatch.StartNew();
            // Select edges from distinct tiles, where the composition adds contrast absent from the static wallpaper.
            for (int bottom = overlay.Height - 1; bottom > 1 && points.Count < 144; bottom -= 48) {
                for (int right = overlay.Width - 2; right > 1 && points.Count < 144; right -= 48) {
                    if (clock.ElapsedMilliseconds > 2000) return null;
                    bool found = false;
                    int top = Math.Max(0, bottom - 47), left = Math.Max(0, right - 47);
                    for (int y = top; y <= bottom && !found; y++) {
                        for (int x = left; x <= right; x++) {
                            int ink = overlay.At(x,y), back = overlay.At(x+1,y);
                            if (Distance(ink, plain.At(x,y)) < 72 || Distance(back, plain.At(x+1,y)) > 16 ||
                                Distance(ink, back) < 72) continue;
                            points.AddRange(new[] {x,y,ink,x+1,y,back});
                            found = true; break;
                        }
                    }
                }
            }
            return points.Count >= 18 ? new ProbeSet(overlay.Width, overlay.Height, points.ToArray()) : null;
        }
        public static bool Matches(ProbeSet probes, int[] colors) {
            if (probes == null || colors == null || colors.Length != probes.Points.Length / 3) return false;
            int seen = 0;
            for (int i = 0; i < probes.Points.Length; i += 6) {
                int a = colors[i/3], b = colors[i/3+1];
                if (a >= 0 && b >= 0 && Distance(a, probes.Points[i+2]) <= 18 &&
                    Distance(b, probes.Points[i+5]) <= 18) seen++;
            }
            return seen >= 3 && seen * 4 >= (colors.Length / 2) * 3;
        }
        [StructLayout(LayoutKind.Sequential)] private struct Point {
            public int X,Y;
            public Point(int x,int y) { X=x; Y=y; }
        }
        [DllImport("advapi32.dll")] private static extern bool GetTokenInformation(
            IntPtr token, int informationClass, out int elevated, int length, out int returned);
        [DllImport("wtsapi32.dll")] private static extern bool WTSQuerySessionInformationW(
            IntPtr server,int session,int type,out IntPtr data,out int bytes);
        [DllImport("wtsapi32.dll")] private static extern void WTSFreeMemory(IntPtr data);
        [DllImport("user32.dll")] private static extern IntPtr OpenInputDesktop(uint flags,bool inherit,uint access);
        [DllImport("user32.dll")] private static extern bool CloseDesktop(IntPtr desktop);
        [DllImport("user32.dll")] private static extern IntPtr GetThreadDesktop(uint thread);
        [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
        [DllImport("user32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
        private static extern bool GetUserObjectInformationW(IntPtr handle,int index,StringBuilder buffer,int bytes,out int needed);
        [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll")] private static extern IntPtr GetShellWindow();
        [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Point point);
        [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr window,uint flags);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window,out uint process);
        [DllImport("user32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
        private static extern int GetClassNameW(IntPtr window,StringBuilder name,int length);
        [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr window);
        [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr window,IntPtr dc);
        [DllImport("gdi32.dll")] private static extern int GetDeviceCaps(IntPtr dc,int index);
        [DllImport("gdi32.dll")] private static extern uint GetPixel(IntPtr dc,int x,int y);
        public static bool TokenNotElevated(IntPtr token) {
            int elevated, bytes;
            return GetTokenInformation(token,20,out elevated,4,out bytes) && bytes == 4 && elevated == 0;
        }
        private static int WtsNumber(int session,int type,int size) {
            IntPtr data; int length;
            if (!WTSQuerySessionInformationW(IntPtr.Zero,session,type,out data,out length) || data == IntPtr.Zero) return -1;
            try { return length < size ? -1 : size == 2 ? Marshal.ReadInt16(data) : Marshal.ReadInt32(data); }
            finally { WTSFreeMemory(data); }
        }
        private static bool DefaultDesktop(IntPtr desk) {
            var name = new StringBuilder(64);
            int needed;
            return desk != IntPtr.Zero && GetUserObjectInformationW(desk,2,name,name.Capacity*2,out needed) &&
                name.ToString() == "Default";
        }
        public static bool ActiveRdpSession(int session) {
            return session > 0 && WtsNumber(session,8,4) == 0 && WtsNumber(session,16,2) == 2;
        }
        private static bool ActiveRdpDesktop(int session) {
            if (!ActiveRdpSession(session)) return false;
            IntPtr desk = OpenInputDesktop(0,false,1);
            if (desk == IntPtr.Zero) return false;
            try { return DefaultDesktop(desk) && DefaultDesktop(GetThreadDesktop(GetCurrentThreadId())); }
            finally { CloseDesktop(desk); }
        }
        private static int ReadDesktopPixel(IntPtr dc,uint shellPid,int x,int y) {
            IntPtr root = GetAncestor(WindowFromPoint(new Point(x,y)),2);
            uint owner;
            if (root == IntPtr.Zero || GetWindowThreadProcessId(root,out owner) == 0 || owner != shellPid) return -1;
            var name = new StringBuilder(32);
            if (GetClassNameW(root,name,name.Capacity) == 0 ||
                (name.ToString() != "Progman" && name.ToString() != "WorkerW")) return -1;
            uint bgr = GetPixel(dc,x,y);
            if (bgr == 0xffffffff) return -1;
            return (int)(((bgr & 255) << 16) | (bgr & 0xff00) | ((bgr >> 16) & 255));
        }
        public static int[] Observe(int session,ProbeSet probes) {
            using (var self = Process.GetCurrentProcess()) { if (self.SessionId != session) return null; }
            if (!ActiveRdpDesktop(session) || GetSystemMetrics(80) != 1) return null;
            IntPtr shell = GetShellWindow();
            uint pid;
            if (shell == IntPtr.Zero || GetWindowThreadProcessId(shell,out pid) == 0 || pid == 0) return null;
            using (var owner = Process.GetProcessById((int)pid)) {
                if (owner.SessionId != session || !string.Equals(owner.MainModule.FileName,
                    Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),"explorer.exe"),
                    StringComparison.OrdinalIgnoreCase)) return null;
            }
            IntPtr dc = GetDC(IntPtr.Zero);
            if (dc == IntPtr.Zero) return null;
            try {
                if (GetDeviceCaps(dc,8) != probes.Width || GetDeviceCaps(dc,10) != probes.Height ||
                    GetDeviceCaps(dc,118) != probes.Width || GetDeviceCaps(dc,117) != probes.Height) return null;
                var colors = new int[probes.Points.Length/3];
                for (int i = 0; i < colors.Length; i++)
                    colors[i] = ReadDesktopPixel(dc,pid,probes.Points[i*3],probes.Points[i*3+1]);
                return ActiveRdpDesktop(session) && GetShellWindow() == shell ? colors : null;
            } finally { ReleaseDC(IntPtr.Zero,dc); }
        }
    }
}
'@ -ErrorAction Stop
}

function Test-ArcBox07PresentationContext($Context, [int]$SessionId) {
    $who = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($who)
        $SessionId -gt 0 -and $who.User.Value -cne 'S-1-5-18' -and $who.User.Value -ceq $Context.studentSid -and
            !$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -and
            [ArcBox.Student07Presentation]::TokenNotElevated($who.Token)
    } finally { $who.Dispose() }
}

function Read-ArcBox07WallpaperBytes([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item -isnot [IO.FileInfo] -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
    $stream = [IO.File]::Open($item.FullName, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        if ($stream.Length -lt 54 -or $stream.Length -gt 32MB) { return }
        $data = [byte[]]::new([int]$stream.Length)
        for ($offset=0; $offset -lt $data.Length; $offset+=$count) {
            $count = $stream.Read($data, $offset, $data.Length-$offset)
            if (!$count) { return }
        }
        if ($stream.Length -eq $data.Length) { return ,$data }
    } finally { $stream.Dispose() }
}

function Get-ArcBox07PresentationReference {
    $base = 'C:\ArcBox\wallpaper.bmp'
    $rendered = Join-Path $env:TEMP 'BGInfo.bmp'
    if (!(Test-Path -LiteralPath $base -PathType Leaf -ErrorAction Stop) -or
        !(Test-Path -LiteralPath $rendered -PathType Leaf -ErrorAction Stop)) { return }
    $plain = Read-ArcBox07WallpaperBytes $base
    $composed = Read-ArcBox07WallpaperBytes $rendered
    if (!$plain -or !$composed) { return }
    [ArcBox.Student07Presentation]::Select($plain,$composed)
}

function Get-ArcBox07VisiblePixels([int]$SessionId, $Probes) {
    [ArcBox.Student07Presentation]::Observe($SessionId,$Probes)
}

function Confirm-ArcBox07DesktopPresentation($Context, [int]$SessionId) {
    Initialize-ArcBox07PresentationOracle
    if (!(Test-ArcBox07PresentationContext $Context $SessionId)) {
        return New-ArcBox07Result not_verified 'student-presentation-session-unverified'
    }
    $probes = Get-ArcBox07PresentationReference
    if (!$probes) { return New-ArcBox07Result not_verified 'student-bginfo-reference-unverified' }
    $observed = @(Get-ArcBox07VisiblePixels $SessionId $probes)
    if ([ArcBox.Student07Presentation]::Matches($probes, [int[]]$observed)) {
        return New-ArcBox07Result passed 'student-bginfo-render-observed'
    }
    New-ArcBox07Result not_verified 'student-bginfo-render-unverified'
}

function Get-ArcBox07CurrentBoot {
    (Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 5 -ErrorAction Stop).LastBootUpTime.ToUniversalTime()
}

function Get-ArcBox07PresentationState([string]$Path, [string]$Binding, [datetime]$HandoffUtc, [datetimeoffset]$Now) {
    if (!$Binding -or !(Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction Stop)) { return 'pending' }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Length -gt 512 -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return 'pending' }
    $options = @{}
    if ($PSVersionTable.PSVersion -ge [version]'7.5') { $options.DateKind = 'String' }
    try { $record = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json @options -ErrorAction Stop }
    catch {
        Write-Warning 'ArcBox 07 presentation handoff is unreadable.'
        return 'pending'
    }
    [datetimeoffset]$seen = [datetimeoffset]::MinValue
    [datetimeoffset]$started = [datetimeoffset]::MinValue
    if ($record.binding -ceq $Binding -and $record.state -cin 'ready','failed' -and
        $record.startedUtc -cmatch '(?:Z|\+00:00)\z' -and [datetimeoffset]::TryParse($record.startedUtc, [ref]$started) -and
        $record.atUtc -cmatch '(?:Z|\+00:00)\z' -and [datetimeoffset]::TryParse($record.atUtc, [ref]$seen) -and
        $started.UtcDateTime -gt $HandoffUtc -and $started -le $seen -and $seen -le $Now) { return $record.state }
    'pending'
}

function Test-ArcBox07PresentationWait([string]$Path, [datetime]$HandoffUtc, [datetimeoffset]$Now) {
    if (!(Test-Path -LiteralPath $Path -ErrorAction Stop)) {
        $bytes = [Text.Encoding]::ASCII.GetBytes($Now.ToString('o'))
        try { $handle = [IO.File]::Open($Path, 'CreateNew', 'Write', 'None') }
        catch [IO.IOException] {
            if (![IO.File]::Exists($Path)) { throw }
            $handle = $null
        }
        if ($handle) {
            try { $handle.Write($bytes,0,$bytes.Length); $handle.Flush($true) }
            finally { $handle.Dispose() }
        }
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Length -gt 64 -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    [datetimeoffset]$first = [datetimeoffset]::MinValue
    $value = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    [datetimeoffset]::TryParse($value,[ref]$first) -and $first.UtcDateTime -ge $HandoffUtc -and
        $first -le $Now -and ($Now-$first).TotalSeconds -lt 90
}

function Get-ArcBox07PresentationResult($Context, [int]$SessionId, [string]$PresentationState) {
    if ($PresentationState -ceq 'failed') { return New-ArcBox07Result failed 'student-presentation-preparation-failed' }
    $result = Confirm-ArcBox07DesktopPresentation $Context $SessionId
    if ($PresentationState -ceq 'timed-out' -and $result.state -ceq 'not_verified') {
        return New-ArcBox07Result not_verified 'student-presentation-preparation-unverified'
    }
    $result
}

function Invoke-ArcBox07Once([string]$CheckpointPath, $Context, [string]$Folder, [scriptblock]$CanObserve,
    [scriptblock]$ReadPresentation, [scriptblock]$RunChecks, [datetimeoffset]$Now = [datetimeoffset]::UtcNow) {
    $output = Join-Path $Folder "$($Context.labInstanceId).json"
    $claim = Join-Path $Folder "$($Context.labInstanceId).started"
    if ([IO.File]::Exists($output)) {
        $prior = Get-Content -Raw -LiteralPath $output -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($prior.labInstanceId -cne $Context.labInstanceId -or $prior.release -cne $Context.release -or
            $prior.kind -cne 'arcbox-student-07' -or !$prior.completedUtc -or
            [datetimeoffset]$prior.completedUtc -gt $Now) { throw 'Foreign or invalid ArcBox 07 local report.' }
        return 'already-reported'
    }
    if ([IO.File]::Exists($claim)) { return 'already-claimed' }
    if (!(Test-Path -LiteralPath $CheckpointPath -ErrorAction Stop)) { return 'waiting-worker' }
    $file = Get-Item -LiteralPath $CheckpointPath -Force -ErrorAction Stop
    if ($file.PSIsContainer -or $file.Length -gt 1024 -or $file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Invalid ArcBox 07 worker checkpoint.'
    }
    $ready = Get-Content -Raw -LiteralPath $CheckpointPath -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($ready.labInstanceId -cne $Context.labInstanceId -or $ready.release -cne $Context.release -or
        !$ready.bootUtc -or !$ready.completedUtc) { throw 'Foreign or undated ArcBox 07 worker checkpoint.' }
    $boot = Get-ArcBox07CurrentBoot
    $completed = [datetimeoffset]$ready.completedUtc
    if (([datetimeoffset]$ready.bootUtc).UtcDateTime -ne $boot -or $completed.UtcDateTime -lt $boot) {
        return 'stale-worker'
    }
    if ($completed -gt $Now) { throw 'Premature ArcBox 07 worker checkpoint.' }
    if (!(& $CanObserve)) { return 'waiting-session' }
    $null = [IO.Directory]::CreateDirectory($Folder)
    $presentation = & $ReadPresentation $boot $file.LastWriteTimeUtc $Now
    # A driver collecting console evidence can share this existing bounded wait.
    $awaitingJourney = [IO.File]::Exists((Join-Path $Folder "$($Context.labInstanceId).journey.pending"))
    if ($presentation -cnotin 'ready','failed' -or $awaitingJourney) {
        # A deferred pass leaves no claim and returns to the existing bounded Scheduler cadence.
        if (Test-ArcBox07PresentationWait (Join-Path $Folder "$($Context.labInstanceId).presentation-wait") $file.LastWriteTimeUtc $Now) {
            return 'waiting-presentation'
        }
        if ($presentation -cnotin 'ready','failed') { $presentation = 'timed-out' }
    }
    # Reserve once before any probe; an interrupted capture must not rerun learner actions.
    try { $handle = [IO.File]::Open($claim, 'CreateNew', 'Write', 'None') }
    catch [IO.IOException] {
        if ([IO.File]::Exists($claim)) { return 'already-claimed' }
        throw
    }
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes((@{labInstanceId=$Context.labInstanceId;release=$Context.release;
            bootUtc=$boot.ToString('o');claimedUtc=[datetime]::UtcNow.ToString('o')} | ConvertTo-Json -Compress))
        $handle.Write($bytes,0,$bytes.Length)
        $handle.Flush($true)
    } finally { $handle.Dispose() }
    & $RunChecks $ready $output $presentation
    'reported'
}

function Invoke-ArcBox07ObservedSession {
    $context = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'instance.json') | ConvertFrom-Json
    $profile = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'student07-profile.v2.json') | ConvertFrom-Json
    $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    if ($context.labInstanceId -cnotmatch '\A[a-f0-9]{32}\z' -or $context.release -cnotmatch '\A[a-f0-9]{40}\z' -or
        $profile.profile -cne 'ITPro' -or $profile.profileVersion -cne 'itpro-initial-v2') {
        throw 'ArcBox 07 requires the matching lab instance and profile.'
    }
    $folder = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ArcBox\Acceptance07'
    Invoke-ArcBox07Once (Join-Path $PSScriptRoot 'worker-finished.json') $context $folder {
        Initialize-ArcBox07PresentationOracle
        (Test-ArcBox07PresentationContext $context $sessionId) -and [ArcBox.Student07Presentation]::ActiveRdpSession($sessionId)
    } {
        param($boot, $handoff, $now)
        $binding = Get-ArcBox07PresentationBinding $context $boot
        Get-ArcBox07PresentationState (Join-Path $env:LOCALAPPDATA 'ArcBox-Presentation\student07-state.json') $binding $handoff $now
    } {
        param($ready, $output, $presentation)
        Write-ArcBox07SessionReport $profile $context $sessionId $ready $output $presentation
    }
}

function Write-ArcBox07SessionReport($Profile, $Context, [int]$SessionId, $Ready, [string]$OutputPath, [string]$Presentation) {
    $folder = Split-Path -Parent $OutputPath
    $snapshot = @{}
    $sid = $sessionId.ToString([Globalization.CultureInfo]::InvariantCulture)
    $sessionRef = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::ASCII.GetBytes("$($context.labInstanceId):$sid"))).ToLowerInvariant()
    $journey = Read-ArcBox07Journey (Join-Path $folder "$($Context.labInstanceId).journey.json") $context $ready $sessionRef
    $report = New-ArcBox07Report $profile $context $sessionId $true {
        param($name,$target,$session)
        switch ($name) {
            { $_ -cin 'rdp-entry-path','initial-boundary','windows-interactive-tools','sql-student-ssms' } {
                return Confirm-ArcBox07Journey $name $journey.facts
            }
            'windows-shell-profiles' { return Confirm-ArcBox07ShellProfiles }
            'windows-interactive-presentation' { return Get-ArcBox07PresentationResult $context $session $presentation }
            { $_ -cin 'arc-initial-state','proxy-initial-service' } {
                return Confirm-ArcBox07WorkerBaseline $name $target $ready
            }
            'windows-tool-windows' {
                $putty = Join-Path $env:ProgramFiles 'PuTTY\putty.exe'
                $app = Get-ArcBox07Terminal $snapshot
                if (!$app.InstallLocation) { return New-ArcBox07Result not_verified 'student-tool-window-or-close-unverified' }
                $terminal = Join-Path $app.InstallLocation 'WindowsTerminal.exe'
                if (!(Test-Path -LiteralPath $putty -PathType Leaf) -or !(Test-Path -LiteralPath $terminal -PathType Leaf)) {
                    return New-ArcBox07Result failed 'student-tool-image-missing'
                }
                $puttySeen = Confirm-ArcBox07ToolWindow $putty $session
                $terminalSeen = Confirm-ArcBox07ToolWindow $terminal $session @('-w','new',(Join-Path $PSHOME 'pwsh.exe'),'-NoProfile')
                if ($puttySeen -and $terminalSeen) { return New-ArcBox07Result passed 'student-tool-windows-observed' }
                return New-ArcBox07Result not_verified 'student-tool-window-or-close-unverified'
            }
            { $_ -in 'ubuntu-student-tty','ubuntu-student-quiet-transfer','proxy-ssh-entry' } {
                return Confirm-ArcBox07Ubuntu $name $target $context
            }
            default { Invoke-ArcBox07Probe $name $target $session $snapshot }
        }
    }
    $report.sessionRef = $sessionRef
    if ($journey) { $report.journeySha256 = $journey.sha256 }
    $temp = Join-Path $folder ('.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temp, (($report | ConvertTo-Json -Depth 10) + "`n"), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temp, $OutputPath, $false)
    } finally { [IO.File]::Delete($temp) }
}

if ($MyInvocation.InvocationName -ne '.') {
    $state = Invoke-ArcBox07ObservedSession
    Write-Output "ArcBox 07: $state"
    switch ($state) {
        'waiting-worker' { exit 3 }
        'stale-worker' { exit 4 }
        'already-claimed' { exit 5 }
        'waiting-session' { exit 6 }
        'waiting-presentation' { exit 7 }
    }
}
