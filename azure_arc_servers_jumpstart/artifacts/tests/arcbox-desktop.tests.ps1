param([hashtable]$GuestStates, [hashtable]$ArcStates)

$guestChecks = @('ArcBox-Win2K25', 'ArcBox-Win2K22', 'ArcBox-SQL',
    'ArcBox-Ubuntu-01', 'ArcBox-Ubuntu-02', 'ArcBox-Proxy') | ForEach-Object {
    @{ GuestName=$_; Observed=$GuestStates[$_] }
}
$arcChecks = @('ArcBox-Win2K25', 'ArcBox-Ubuntu-01') | ForEach-Object {
    @{ GuestName=$_; Observed=$ArcStates[$_] }
}

Describe 'LevelUp desktop readiness snapshot' -ForEach @(@{ Guests=$guestChecks; Connected=$arcChecks }) {
    It '<GuestName> is running in Hyper-V' -ForEach $Guests {
        $Observed | Should -BeExactly 'Running'
    }

    It '<GuestName> was independently verified Connected' -ForEach $Connected {
        $Observed | Should -BeTrue
    }
}
