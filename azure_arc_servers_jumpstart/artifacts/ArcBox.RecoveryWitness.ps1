#requires -Version 5.1

function Get-ArcBoxWitnessHash([byte[]]$Bytes) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-','').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-ArcBoxWitnessFields($Object) {
    if ($Object -is [Collections.IDictionary]) { $Object.Keys }
    elseif ($Object -is [pscustomobject]) { $Object.PSObject.Properties.Name }
}

function Assert-ArcBoxWitnessShape($Object,[string[]]$Fields,[string]$Reason) {
    $keys=@(Get-ArcBoxWitnessFields $Object)
    if ($keys.Count -ne $Fields.Count -or @($keys|Where-Object { $_ -cnotin $Fields }).Count) { throw $Reason }
}

function Assert-ArcBoxWitnessTuple($Actual,$Expected) {
    $fields='vmId','machineHash','run','attempt','revision','workbookDeployment','hostTask'
    Assert-ArcBoxWitnessShape $Actual $fields 'foreign-witness-tuple'
    Assert-ArcBoxWitnessShape $Expected $fields 'foreign-witness-tuple'
    foreach ($key in $fields) {
        if ($Actual.$key -isnot [string] -or $Expected.$key -isnot [string] -or $Actual.$key -cne $Expected.$key) { throw 'foreign-witness-tuple' }
    }
}

function Read-ArcBoxWitnessUtc($Value) {
    $at=[datetimeoffset]::MinValue
    if ($Value -isnot [string] -or $Value -cnotmatch '\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|\+00:00)\z' -or
        ![datetimeoffset]::TryParse($Value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None,[ref]$at)) {
        throw 'invalid-witness-time'
    }
    $at
}

function Read-ArcBoxWitnessCatalog([byte[]]$Bytes) {
    if (!$Bytes -or $Bytes.Length -gt 16384) { throw 'invalid-witness-catalog' }
    $doc=[Text.UTF8Encoding]::new($false,$true).GetString($Bytes)|ConvertFrom-Json -ErrorAction Stop
    Assert-ArcBoxWitnessShape $doc @('schemaVersion','target','artifacts','anchors','sites') 'invalid-witness-catalog'
    Assert-ArcBoxWitnessShape $doc.sites @('servers-caller','workbook-submit') 'invalid-witness-catalog'
    if ($doc.schemaVersion -ne 1 -or @($doc.sites.PSObject.Properties.Value|Where-Object { $_ -isnot [string] -or $_ -cnotmatch '\A[a-f0-9]{64}\z' }).Count) {
        throw 'invalid-witness-catalog'
    }
    $doc
}

function Read-ArcBoxWitnessFrames([byte[]]$Bytes) {
    if (!$Bytes -or $Bytes.Length -gt 65536) { throw 'invalid-witness-size' }
    $utf8=[Text.UTF8Encoding]::new($false,$true)
    $lines=$utf8.GetString($Bytes) -split "`n"
    if ($lines.Count -gt 65 -or $lines[-1]) { throw 'broken-witness-chain' }
    $json=@{ErrorAction='Stop'}
    if ((Get-Command Microsoft.PowerShell.Utility\ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $json.DateKind='String' }
    $prev='0'*64
    $offset=0
    for ($i=0;$i -lt $lines.Count-1;$i++) {
        $frame=$lines[$i]|Microsoft.PowerShell.Utility\ConvertFrom-Json @json
        Assert-ArcBoxWitnessShape $frame @('sequence','previous','payload','hash') 'broken-witness-chain'
        if (($frame.sequence -isnot [int] -and $frame.sequence -isnot [long]) -or $frame.sequence -ne $i+1 -or
            $frame.previous -cne $prev -or $frame.payload -isnot [string] -or
            $frame.hash -cne (Get-ArcBoxWitnessHash $utf8.GetBytes("$($i+1)`n$prev`n$($frame.payload)"))) { throw 'broken-witness-chain' }
        $offset+=$utf8.GetByteCount($lines[$i])+1
        [ordered]@{body=($frame.payload|Microsoft.PowerShell.Utility\ConvertFrom-Json @json);hash=$frame.hash;previous=$prev;end=$offset}
        $prev=$frame.hash
    }
}

function Read-ArcBoxWitnessStream([IO.Stream]$Stream) {
    if ($Stream.Length -gt 65536) { throw 'invalid-witness-size' }
    $bytes=[byte[]]::new([int]$Stream.Length)
    $Stream.Position=0
    for ($offset=0;$offset -lt $bytes.Length;$offset+=$n) {
        $n=$Stream.Read($bytes,$offset,$bytes.Length-$offset)
        if ($n -lt 1) { throw 'incomplete-witness-read' }
    }
    ,$bytes
}

function Add-ArcBoxWitnessFrame([IO.Stream]$Stream,$Frames,$Body) {
    $n=@($Frames).Count+1
    if ($n -gt 64) { throw 'witness-writer-full' }
    $prev=if ($n -eq 1) { '0'*64 } else { $Frames[-1].hash }
    $utf8=[Text.UTF8Encoding]::new($false,$true)
    $payload=ConvertTo-Json -InputObject $Body -Compress -Depth 7
    $frame=[ordered]@{sequence=$n;previous=$prev;payload=$payload;hash=(Get-ArcBoxWitnessHash $utf8.GetBytes("$n`n$prev`n$payload"))}
    $bytes=$utf8.GetBytes((ConvertTo-Json -InputObject $frame -Compress)+"`n")
    if ($Stream.Length+$bytes.Length -gt 65536) { throw 'witness-writer-full' }
    $Stream.Position=$Stream.Length
    $Stream.Write($bytes,0,$bytes.Length)
    if ($Stream -is [IO.FileStream]) { $Stream.Flush($true) } else { $Stream.Flush() }
}

function Confirm-ArcBoxWitnessPrefix([byte[]]$Bytes,$Frames,$ClaimPrefix) {
    $seals=@($Frames|Where-Object { $_.body.kind -ceq 'seal' -and $_.body.mode -ceq 'before-claim' })
    if ($seals.Count -ne 1 -or !$ClaimPrefix -or $seals[0].end -ne $ClaimPrefix.prefixBytes -or
        $seals[0].hash -cne $ClaimPrefix.tip) { throw 'foreign-witness-prefix' }
    $prefix=[byte[]]::new($seals[0].end)
    [Array]::Copy($Bytes,$prefix,$prefix.Length)
    if ((Get-ArcBoxWitnessHash $prefix) -cne $ClaimPrefix.prefixSha256) { throw 'foreign-witness-prefix' }
}

function New-ArcBoxWitnessWriter([IO.Stream]$Stream,[ValidateSet('opening','continuation')][string]$Role,$Tuple,$Passport,$Sites,$ClaimPrefix) {
    Assert-ArcBoxWitnessTuple $Tuple $Tuple
    $boot=Read-ArcBoxWitnessUtc $Passport.bootUtc
    $native=Read-ArcBoxWitnessUtc $Passport.nativeBootUtc
    $action=Read-ArcBoxWitnessUtc $Passport.actionUtc
    if ([Math]::Abs(($boot-$native).TotalSeconds) -gt 2 -or $action -lt $native -or $action -lt $boot -or
        $Passport.instance -cnotmatch '\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z' -or $Passport.bootRecord -lt 1 -or
        $Passport.startRecord -lt 1 -or $Passport.actionRecord -le $Passport.startRecord) { throw 'invalid-witness-passport' }
    $frames=@()
    if ($Role -ceq 'continuation') {
        $bytes=Read-ArcBoxWitnessStream $Stream
        $frames=@(Read-ArcBoxWitnessFrames $bytes)
        Confirm-ArcBoxWitnessPrefix $bytes $frames $ClaimPrefix
        Assert-ArcBoxWitnessTuple $frames[0].body.tuple $Tuple
        if ($frames[0].body.role -cne 'opening' -or $frames[-1].body.mode -cne 'before-claim' -or
            $frames[0].body.instance -ceq $Passport.instance -or (Read-ArcBoxWitnessUtc $frames[0].body.bootUtc) -ge $boot) {
            throw 'invalid-witness-continuation'
        }
        foreach ($site in 'servers-caller','workbook-submit') {
            if ($frames[0].body.sites.$site -cne $Sites.$site) { throw 'foreign-witness-site' }
        }
    } elseif ($Stream.Length) { throw 'witness-opening-already-exists' }
    Add-ArcBoxWitnessFrame $Stream $frames ([ordered]@{kind='header';role=$Role;tuple=$Tuple;bootUtc=$boot.ToString('o')
        instance=$Passport.instance;bootRecord=$Passport.bootRecord;startRecord=$Passport.startRecord;actionRecord=$Passport.actionRecord;sites=$Sites})
    [ordered]@{stream=$Stream;role=$Role;tuple=$Tuple;passport=$Passport;sites=$Sites;sealed=$false}
}

function Get-ArcBoxWitnessWriterFrames($Witness,[datetimeoffset]$At) {
    if (!$Witness -or $Witness.sealed -or $Witness.stream -isnot [IO.Stream]) { throw 'witness-writer-closed' }
    $frames=@(Read-ArcBoxWitnessFrames (Read-ArcBoxWitnessStream $Witness.stream))
    $last=$frames[-1].body
    if ($last.instance -cne $Witness.passport.instance -or $last.kind -cnotin 'header','attempt' -or
        $At -lt (Read-ArcBoxWitnessUtc $Witness.passport.actionUtc) -or
        ($last.kind -ceq 'attempt' -and $At -lt (Read-ArcBoxWitnessUtc $last.utc))) { throw 'unbound-witness-writer' }
    $frames
}

function Write-ArcBoxWitnessAttempt($Witness,[ValidateSet('servers-caller','workbook-submit')][string]$Site,
    [datetimeoffset]$At=[datetimeoffset]::UtcNow) {
    $frames=@(Get-ArcBoxWitnessWriterFrames $Witness $At)
    $target=if ($Site -ceq 'servers-caller') { 'nested-servers' } else { $Witness.tuple.workbookDeployment }
    Add-ArcBoxWitnessFrame $Witness.stream $frames ([ordered]@{kind='attempt';instance=$Witness.passport.instance
        utc=$At.ToString('o');site=$Site;siteProof=$Witness.sites.$Site;target=$target})
}

function Seal-ArcBoxWitness($Witness,[ValidateSet('before-claim','exit')][string]$Mode,
    [datetimeoffset]$At=[datetimeoffset]::UtcNow) {
    $frames=@(Get-ArcBoxWitnessWriterFrames $Witness $At)
    $attempts=@($frames|Where-Object { $_.body.kind -ceq 'attempt' -and $_.body.instance -ceq $Witness.passport.instance })
    if ($Mode -ceq 'before-claim') {
        if ($Witness.role -cne 'opening' -or @($attempts|Where-Object {$_.body.site -ceq 'servers-caller'}).Count -ne 1 -or
            @($attempts|Where-Object {$_.body.site -ceq 'workbook-submit'}).Count -ne 1) { throw 'opening-effects-not-bound' }
    } elseif ($Witness.role -cne 'continuation') { throw 'invalid-witness-seal-mode' }
    Add-ArcBoxWitnessFrame $Witness.stream $frames ([ordered]@{kind='seal';mode=$Mode;instance=$Witness.passport.instance
        utc=$At.ToString('o');attempts=$attempts.Count;tip=$frames[-1].hash})
    $Witness.sealed=$true
    if ($Mode -ceq 'before-claim') {
        $bytes=Read-ArcBoxWitnessStream $Witness.stream
        $verified=@(Read-ArcBoxWitnessFrames $bytes)
        [ordered]@{prefixBytes=$bytes.Length;prefixSha256=(Get-ArcBoxWitnessHash $bytes);tip=$verified[-1].hash}
    }
}

function Select-ArcBoxWitnessTaskData([int]$Id,$Data) {
    $copy=[ordered]@{TaskName=$Data.TaskName}
    if ($Id -in 100,102) {
        $copy.InstanceId=$Data.InstanceId
        if ($Id -eq 100 -or $null -ne $Data.UserContext) { $copy.UserContext=$Data.UserContext }
    } elseif ($Id -in 200,201) {
        $copy.TaskInstanceId=$Data.TaskInstanceId
        $copy.ActionName=$Data.ActionName
        if ($Id -eq 201) { $copy.ResultCode=$Data.ResultCode }
    } else { throw 'foreign-task-provider' }
    $copy
}

function Get-ArcBoxWitnessLogMetadata([string]$Log) {
    $cfg=[Diagnostics.Eventing.Reader.EventLogConfiguration]::new($Log)
    try { $enabled=$cfg.IsEnabled;$mode=[string]$cfg.LogMode;$bytes=$cfg.MaximumSizeInBytes }
    finally { $cfg.Dispose() }
    $old=Get-WinEvent -LogName $Log -Oldest -MaxEvents 1 -ErrorAction Stop
    try {
        $stats=[Diagnostics.Eventing.Reader.EventLogSession]::GlobalSession.GetLogInformation($Log,[Diagnostics.Eventing.Reader.PathType]::LogName)
        [ordered]@{enabled=$enabled;mode=$mode;maximumBytes=$bytes;recordCount=$stats.RecordCount
            oldestRecordNumber=$old.RecordId;oldestUtc=$old.TimeCreated.ToUniversalTime().ToString('o')}
    } finally { $old.Dispose() }
}

function Read-ArcBoxWitnessWindow([ValidateSet('arcbox-task-lifecycle','kernel12-user32-1074')][string]$Selector,
    [datetimeoffset]$From,[datetimeoffset]$Through) {
    if ($From -ge $Through) { throw 'invalid-witness-event-range' }
    $lo=$From.UtcDateTime.ToString('o')
    $hi=$Through.UtcDateTime.ToString('o')
    $time="TimeCreated[@SystemTime >= '$lo' and @SystemTime <= '$hi']"
    $scheduler=$Selector -ceq 'arcbox-task-lifecycle'
    if ($scheduler) {
        $log='Microsoft-Windows-TaskScheduler/Operational'
        $query="*[System[Provider[@Name='Microsoft-Windows-TaskScheduler'] and (EventID=100 or EventID=200 or EventID=201 or EventID=102) and $time] and EventData[Data[@Name='TaskName']='\ArcBox-PostReboot']]"
    } else {
        $log='System'
        $query="*[System[((Provider[@Name='Microsoft-Windows-Kernel-General'] and EventID=12) or (Provider[@Name='User32'] and EventID=1074)) and $time]]"
    }
    $before=Get-ArcBoxWitnessLogMetadata $log
    $fields='TaskName','InstanceId','TaskInstanceId','UserContext','ActionName','ResultCode'
    $pick=$null
    $all=@()
    try {
        try { $all=@(Get-WinEvent -LogName $log -FilterXPath $query -MaxEvents 65 -ErrorAction Stop) }
        catch { if ($_.FullyQualifiedErrorId -cne 'NoMatchingEventsFound,Microsoft.PowerShell.Commands.GetWinEventCommand') { throw } }
        if ($scheduler) {
            $pick=[Diagnostics.Eventing.Reader.EventLogPropertySelector]::new([string[]]@($fields|ForEach-Object {"Event/EventData/Data[@Name='$_']"}))
        }
        $rows=@(foreach ($event in $all) {
            $row=[ordered]@{Id=$event.Id;RecordId=$event.RecordId;ProviderName=$event.ProviderName;TimeCreated=$event.TimeCreated}
            if ($scheduler) {
                $values=$event.GetPropertyValues($pick)
                if ($values.Count -ne $fields.Count) { throw 'foreign-task-provider' }
                $data=[ordered]@{}
                for ($i=0;$i -lt $fields.Count;$i++) { $data[$fields[$i]]=$values[$i] }
                $row.Data=Select-ArcBoxWitnessTaskData $event.Id $data
            } else {
                $row.Properties=@($event.Properties)
                $row.UserId=$event.UserId
            }
            $row
        })
    } finally {
        if ($pick) { $pick.Dispose() }
        foreach ($event in $all) { $event.Dispose() }
    }
    [ordered]@{channel=$log;selector=$Selector;fromUtc=$From.ToString('o');throughUtc=$Through.ToString('o');limit=65
        matchedCount=$all.Count;before=$before;after=(Get-ArcBoxWitnessLogMetadata $log);rows=$rows}
}

function Get-ArcBoxWitnessPassport([datetimeoffset]$MeasuredBoot) {
    $from=$MeasuredBoot.AddSeconds(-2)
    $until=[datetimeoffset]::UtcNow
    $boots=Read-ArcBoxWitnessWindow 'kernel12-user32-1074' $from $until
    $task=Read-ArcBoxWitnessWindow 'arcbox-task-lifecycle' $from $until
    foreach ($window in $boots,$task) {
        if ($window.matchedCount -ge $window.limit -or !$window.before.enabled -or !$window.after.enabled -or
            $window.before.oldestRecordNumber -ne $window.after.oldestRecordNumber -or $window.before.oldestUtc -cne $window.after.oldestUtc -or
            (Read-ArcBoxWitnessUtc $window.before.oldestUtc) -gt $from) { throw 'witness-passport-window-uncovered' }
    }
    $os=@($boots.rows|Where-Object {$_.Id -eq 12})
    if ($os.Count -ne 1 -or $os[0].Properties.Count -lt 7 -or $os[0].Properties[6].Value -isnot [datetime] -or
        $os[0].Properties[6].Value.Kind -eq [DateTimeKind]::Unspecified) { throw 'invalid-witness-passport' }
    $rows=@($task.rows|Sort-Object RecordId)
    if (($rows.Id -join ',') -cne '100,200' -or $rows[0].Data.UserContext -notin 'SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18' -or
        $rows[1].Data.ActionName -ine (Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe')) { throw 'invalid-witness-passport' }
    $guid=[guid]::Empty
    $actionGuid=[guid]::Empty
    if (![guid]::TryParse([string]$rows[0].Data.InstanceId,[ref]$guid) -or $guid -eq [guid]::Empty -or
        ![guid]::TryParse([string]$rows[1].Data.TaskInstanceId,[ref]$actionGuid) -or $guid -ne $actionGuid -or
        $rows[0].TimeCreated -gt $rows[1].TimeCreated -or ([datetimeoffset]$rows[0].TimeCreated) -lt $MeasuredBoot) { throw 'invalid-witness-passport' }
    [ordered]@{bootUtc=$MeasuredBoot.ToString('o');nativeBootUtc=$os[0].Properties[6].Value.ToUniversalTime().ToString('o')
        instance=$guid.ToString('D');bootRecord=$os[0].RecordId;startRecord=$rows[0].RecordId;actionRecord=$rows[1].RecordId
        actionUtc=$rows[1].TimeCreated.ToUniversalTime().ToString('o')}
}

function Assert-ArcBoxWitnessPrivateItem($Item) {
    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'unsafe-witness-path' }
    $acl=Get-Acl -LiteralPath $Item.FullName -ErrorAction Stop
    $allow=@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object AccessControlType -EQ Allow)
    if (($Item -is [IO.DirectoryInfo] -and !$acl.AreAccessRulesProtected) -or $allow.IdentityReference.Value -notcontains 'S-1-5-18' -or
        @($allow|Where-Object { $_.IdentityReference.Value -cnotin 'S-1-5-18','S-1-5-32-544' }).Count) { throw 'unsafe-witness-path' }
}

function Open-ArcBoxWitness([string]$Work,[ValidateSet('opening','continuation')][string]$Role,$Tuple,
    [datetimeoffset]$MeasuredBoot,$Sites,$ClaimPrefix) {
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    try { if (!$identity.IsSystem) { throw 'unsafe-witness-path' } } finally { $identity.Dispose() }
    $item=Get-Item -LiteralPath $Work -Force -ErrorAction Stop
    if ($Tuple.attempt -cnotmatch '\A[a-f0-9]{32}\z' -or $item -isnot [IO.DirectoryInfo] -or
        $item.FullName -ine (Join-Path $env:ProgramFiles "ArcBoxPrivate\$($Tuple.attempt)")) { throw 'unsafe-witness-path' }
    for ($node=$item;$node;$node=$node.Parent) {
        if ($node.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'unsafe-witness-path' }
    }
    Assert-ArcBoxWitnessPrivateItem $item
    $passport=Get-ArcBoxWitnessPassport $MeasuredBoot
    $leaf=Join-Path $Work 'recovery-witness.jsonl'
    $mode=[IO.FileMode]::CreateNew
    if ($Role -ceq 'continuation') {
        $file=Get-Item -LiteralPath $leaf -Force -ErrorAction Stop
        if ($file -isnot [IO.FileInfo]) { throw 'unsafe-witness-path' }
        Assert-ArcBoxWitnessPrivateItem $file
        $mode=[IO.FileMode]::Open
    }
    $stream=[IO.FileStream]::new($leaf,$mode,[IO.FileAccess]::ReadWrite,[IO.FileShare]::Read,4096,[IO.FileOptions]::WriteThrough)
    try { New-ArcBoxWitnessWriter $stream $Role $Tuple $passport $Sites $ClaimPrefix }
    catch { $stream.Dispose();throw }
}
