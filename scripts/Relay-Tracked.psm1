#requires -Version 7.0
<#
Relay-Tracked - the opt-in, tracked half of the relay.

This is a separate trial from the raw one-shot (`Relay-OneShot.ps1`): the raw
path types once, waits for a settled answer and hands it back in the same run.
Nothing here changes that path, and nothing here is used unless a config carries
a `tracking` block and the caller runs `Relay-Tracked.ps1`.

What the trial adds, and what it deliberately does not:

  * Every question carries a unique, unpredictable completion marker, appended
    only in the tracked path. The marker is what makes an answer provably ours:
    reused question text, a stale answer from an earlier request, or a manual
    edit by the operator cannot be mistaken for this request's answer.
  * Request identity, the intended conversation fingerprint, the originating
    chat, the message anchor, the collected replies and the delivery state are
    persisted in a local store, so a process restart resumes instead of
    re-sending.
  * One outstanding request per conversation. A second start in the same
    conversation is refused rather than interleaved.
  * No resend on an uncertain dispatch, and no fallback destination, ever. An
    uncertain dispatch is a terminal, reported state that needs a human.
  * A temporary scheduled Orca automation is planned here (argv only) and is
    removed only after a confirmed handback, or at the documented deadline.

Design rules enforced in this file:
  * Forwarded text is DATA. It is handed to the page over stdin and to the
    reply call through a file. It is never evaluated, never interpolated into a
    command line, and never run.
  * Every side effect is behind an explicit switch. Without it the module only
    reads the store and the page, and returns the exact argv it would run.
  * State changes are written before the side effect they describe (a durable
    "sending" record before the page is touched), so a crash mid-send is
    recoverable as uncertain instead of silently resent.
#>
Set-StrictMode -Version 3.0

Import-Module (Join-Path $PSScriptRoot 'DotRelay.psm1') -Force

$script:TrackingStoreVersion = 1

# A request in one of these states still owns its conversation.
$script:TrackingLiveStates = @('planned', 'sending', 'sent', 'answered')

# Every other state is terminal: it never collects again, never sends again,
# and only finishes housekeeping (removing its temporary automation).
$script:TrackingTerminalStates = @(
    'delivered', 'timed_out', 'send_rejected', 'uncertain_dispatch',
    'manual_intervention', 'superseded', 'abandoned', 'failed',
    # The page accepted the question and then answered it with an explicit limit
    # card instead of an answer. Nothing will arrive by waiting, so the request is
    # closed - but only after a turn-scoped classifier says the card belongs to
    # our own turn, and only with a status notice handed back to the requester.
    'quota_blocked'
)

$script:DefaultTrackingInstruction = 'When you have finished answering, end your reply with this exact line on its own, unchanged, with nothing after it: {marker}'

$script:DefaultTickSchedule = '*/1 * * * *'

function Set-TrackedPath {
    <# Sets one nested field of a record read back from JSON. #>
    param([Parameter(Mandatory)]$Record, [Parameter(Mandatory)][string]$Path, $Value)
    $parts = $Path -split '\.'
    $node = $Record
    for ($i = 0; $i -lt ($parts.Count - 1); $i++) {
        $child = Get-RelayField $node $parts[$i]
        if ($null -eq $child) {
            throw (New-RelayFailure 'RLY425' "the tracking record has no '$($parts[$i])' section; the store was written by an incompatible version or edited by hand")
        }
        $node = $child
    }
    $last = $parts[$parts.Count - 1]
    $prop = $node.PSObject.Properties[$last]
    if ($null -eq $prop) { $node | Add-Member -NotePropertyName $last -NotePropertyValue $Value }
    else { $prop.Value = $Value }
}

function Get-TrackedPath {
    param($Record, [Parameter(Mandatory)][string]$Path)
    $parts = $Path -split '\.'
    $node = $Record
    foreach ($part in $parts) {
        $node = Get-RelayField $node $part
        if ($null -eq $node) { return $null }
    }
    return $node
}

function New-TrackingMarker {
    <#
      A completion marker that is unique per question and unpredictable: 128
      random bits, bracketed so a page never renders it as markdown emphasis.
      A caller may pass the bytes only for tests.
    #>
    param([string]$Prefix = 'RELAY', [byte[]]$Bytes)
    if ([string]::IsNullOrWhiteSpace($Prefix)) {
        throw (New-RelayFailure 'RLY401' 'tracking.markerPrefix is empty; the tracked trial needs a marker word')
    }
    if ($Prefix -notmatch '^[A-Za-z0-9]+$') {
        throw (New-RelayFailure 'RLY401' "tracking.markerPrefix '$Prefix' must be letters and digits only, so the marker survives any page that renders it")
    }
    if ($null -eq $Bytes) {
        $buffer = New-Object byte[] 16
        [System.Security.Cryptography.RandomNumberGenerator]::Fill($buffer)
        $Bytes = $buffer
    }
    if ($Bytes.Length -lt 8) {
        throw (New-RelayFailure 'RLY401' 'a completion marker needs at least 8 random bytes to stay unpredictable')
    }
    $hex = -join ($Bytes | ForEach-Object { $_.ToString('x2') })
    return ('[[{0}-{1}]]' -f $Prefix, $hex)
}

function New-TrackedPrompt {
    <#
      The exact text that goes to the page: the operator's question, unchanged,
      plus the marker instruction. The answer is matched by the marker alone, so
      the question text itself may repeat or be reused without ambiguity.

      `-NoInstruction` is for the destinations that complete on the page's own
      summary instead: nothing is appended there, because the whole point of that
      mode is that the page refuses a marker and must not be asked for one.
    #>
    param([Parameter(Mandatory)][string]$Body, [Parameter(Mandatory)][AllowEmptyString()][string]$Marker, [string]$Instruction, [switch]$NoInstruction)
    if ($NoInstruction) { return $Body }
    if ([string]::IsNullOrWhiteSpace($Instruction)) { $Instruction = $script:DefaultTrackingInstruction }
    if ($Instruction -notmatch '\{marker\}') {
        throw (New-RelayFailure 'RLY401' 'tracking.instruction must contain the literal {marker} placeholder; without it the answer could never be matched to this request')
    }
    $instructionText = $Instruction.Replace('{marker}', $Marker)
    $trimmed = $Body.TrimEnd()
    return ($trimmed + "`n`n" + $instructionText)
}

function ConvertTo-TrackingComparableText {
    <#
      One question, in the form two renders of it can be compared.

      A page may wrap, re-space or re-break the same sentence between the moment
      it was sent and the moment it is read back, so "the turn we typed" is
      compared on its content rather than on its raw bytes: line endings
      normalised, runs of spaces and tabs collapsed, and each line trimmed. What
      it does not do is drop or reorder words, so a different question can never
      match, and an identical question elsewhere in the conversation only matches
      where it already was.
    #>
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $normalised = ([string]$Text).Replace("`r`n", "`n").Replace("`r", "`n")
    $lines = @($normalised -split "`n" | ForEach-Object { (($_ -replace '[ \t]+', ' ').Trim()) })
    return (($lines -join "`n").Trim())
}

function Get-TrackingStorePath {
    <# Local, per-machine store. Never inside the repository, never published. #>
    param($Config)
    $explicit = [string](Get-RelayField $Config 'storePath')
    if (-not [string]::IsNullOrWhiteSpace($explicit)) { return [System.IO.Path]::GetFullPath($explicit) }
    $fromEnv = [string](Get-Item -LiteralPath 'Env:ORCA_RELAY_TRACK_STORE' -ErrorAction SilentlyContinue).Value
    if (-not [string]::IsNullOrWhiteSpace($fromEnv)) { return [System.IO.Path]::GetFullPath($fromEnv) }
    if ($IsWindows) {
        $base = [string](Get-Item -LiteralPath 'Env:LOCALAPPDATA' -ErrorAction SilentlyContinue).Value
        if ([string]::IsNullOrWhiteSpace($base)) { $base = [System.IO.Path]::GetTempPath() }
        return (Join-Path (Join-Path $base 'orca-ai-relay') 'tracked')
    }
    $homeDir = [string]$env:HOME
    return (Join-Path (Join-Path (Join-Path $homeDir '.local') 'state') 'orca-ai-relay-tracked')
}

function Enter-TrackingStoreLock {
    <#
      One machine-wide lock per store, held for the whole read-modify-write.

      Several requests can be in flight at once, and each scheduled tick is its
      own process: every one of them reads the same state.json, changes its own
      record and writes the whole file back. Without a lock the last writer wins
      and silently drops the others' updates — a real eight-site run lost a
      finished request's state that way, after the automation had already
      removed itself. The lock is named from the store path, so two different
      stores never wait on each other, and it is a mutex, not a file, so a
      crashed process never leaves a stale lock behind.
    #>
    param([Parameter(Mandatory)][string]$StorePath, [int]$TimeoutMs = 120000)
    $material = [System.Text.Encoding]::UTF8.GetBytes($StorePath.ToLowerInvariant())
    $hash = [System.Security.Cryptography.SHA256]::HashData($material)
    $suffix = -join ($hash[0..7] | ForEach-Object { $_.ToString('x2') })
    $mutex = New-Object System.Threading.Mutex($false, ('Global\orca-ai-relay-' + $suffix))
    $acquired = $false
    try { $acquired = $mutex.WaitOne($TimeoutMs) }
    catch [System.Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) {
        $mutex.Dispose()
        throw (New-RelayFailure 'RLY427' "the tracking store $StorePath stayed locked for more than $TimeoutMs ms; this run is skipped rather than writing over another run's update, and the next tick retries")
    }
    return [pscustomobject]@{ mutex = $mutex; acquired = $true }
}

function Exit-TrackingStoreLock {
    param($Lock)
    if ($null -eq $Lock) { return }
    if ($Lock.acquired) {
        try { [void]$Lock.mutex.ReleaseMutex() } catch { }
    }
    try { $Lock.mutex.Dispose() } catch { }
}

function Read-TrackingStore {
    <#
      Reads the local store. A missing store is empty; a store that exists but
      cannot be read is a hard stop, never a silent reset: losing request
      identity is exactly how a relay would double-send.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $file = Join-Path $Path 'state.json'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        return [pscustomobject]@{ version = $script:TrackingStoreVersion; requests = @(); path = $Path }
    }
    $raw = Get-Content -LiteralPath $file -Raw
    $doc = $null
    try { $doc = $raw | ConvertFrom-Json -Depth 32 }
    catch { throw (New-RelayFailure 'RLY425' "the tracking store $file is not valid JSON; refusing to run from an unreadable store (its .bak beside it may be the last good copy)") }
    if ($null -eq $doc) {
        throw (New-RelayFailure 'RLY425' "the tracking store $file is empty; refusing to run from an unreadable store")
    }
    $version = [int](Get-RelayField $doc 'version')
    if ($version -gt $script:TrackingStoreVersion) {
        throw (New-RelayFailure 'RLY425' "the tracking store $file was written by a newer version ($version); refusing to touch it")
    }
    return [pscustomobject]@{
        version  = $script:TrackingStoreVersion
        requests = @(Get-RelayField $doc 'requests' | Where-Object { $null -ne $_ })
        path     = $Path
    }
}

function Save-TrackingStore {
    <#
      Writes the store atomically: a temp file, then a rename, with the previous
      copy kept as state.json.bak. A crash never leaves a half-written store.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Store)
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
    $file = Join-Path $Path 'state.json'
    $tmp = "$file.tmp"
    $doc = [ordered]@{
        version  = $script:TrackingStoreVersion
        requests = @(Get-RelayField $Store 'requests')
    }
    $json = $doc | ConvertTo-Json -Depth 24
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $file) { Copy-Item -LiteralPath $file -Destination "$file.bak" -Force }
    Move-Item -LiteralPath $tmp -Destination $file -Force
}

function Get-TrackingRequest {
    param([Parameter(Mandatory)]$Store, [Parameter(Mandatory)][string]$RequestId)
    $hits = @(@(Get-RelayField $Store 'requests') | Where-Object { [string](Get-RelayField $_ 'id') -eq $RequestId })
    if ($hits.Count -eq 0) {
        throw (New-RelayFailure 'RLY422' "no tracked request with id '$RequestId' in the local store")
    }
    return $hits[0]
}

function Find-TrackingOutstanding {
    <#
      Serialises a conversation: at most one live request per conversation
      fingerprint. A terminal request never blocks a new one.
    #>
    param([Parameter(Mandatory)]$Store, [Parameter(Mandatory)][string]$Fingerprint)
    return @(@(Get-RelayField $Store 'requests') | Where-Object {
            ([string](Get-RelayField $_ 'conversationFingerprint') -eq $Fingerprint) -and
            ($script:TrackingLiveStates -contains [string](Get-RelayField $_ 'state'))
        })
}

function Test-TrackingLive {
    param($Record)
    return ($script:TrackingLiveStates -contains [string](Get-RelayField $Record 'state'))
}

function Test-TrackingTerminal {
    param($Record)
    return ($script:TrackingTerminalStates -contains [string](Get-RelayField $Record 'state'))
}

function Add-TrackingEvent {
    param([Parameter(Mandatory)]$Record, [Parameter(Mandatory)][string]$Code, [string]$Detail, [datetime]$Now = (Get-Date))
    $events = @(Get-RelayField $Record 'events')
    $events = @($events + [pscustomobject]@{
            at     = $Now.ToString('o')
            code   = $Code
            detail = $Detail
        })
    if ($events.Count -gt 40) { $events = @($events[($events.Count - 40)..($events.Count - 1)]) }
    Set-TrackedPath -Record $Record -Path 'events' -Value $events
    Set-TrackedPath -Record $Record -Path 'updatedAt' -Value $Now.ToString('o')
}

function Set-TrackingState {
    param([Parameter(Mandatory)]$Record, [Parameter(Mandatory)][string]$State, [string]$Detail, [datetime]$Now = (Get-Date))
    Set-TrackedPath -Record $Record -Path 'state' -Value $State
    Add-TrackingEvent -Record $Record -Code $State -Detail $Detail -Now $Now
}

function Get-TrackingTickSection {
    <#
      The per-request tick heartbeat, added on first use.

      A record written by an earlier build has no `ticks` section, and a tick
      must never refuse such a record as damaged: the heartbeat is observability,
      not identity, so it is created in place the first time a run reads the
      request.
    #>
    param([Parameter(Mandatory)]$Record)
    $ticks = Get-RelayField $Record 'ticks'
    if ($null -eq $ticks) {
        $ticks = [pscustomobject]@{
            count           = 0
            lastAt          = ''
            lastMovedAt     = ''
            silentStreak    = 0
            longestSilence  = 0
            lastReason      = ''
            stalledReported = $false
        }
        $Record | Add-Member -NotePropertyName 'ticks' -NotePropertyValue $ticks -Force
    }
    return $ticks
}

function Get-TrackingLiveFingerprint {
    <#
      Everything about a request that a tick can tell has changed, and none of
      its text: the state, the bound page, the anchor, the candidate the page
      currently reads, the collected answer, delivery and the automation.

      This is what makes "the scheduled run finished without the tracked state
      moving" a measurable fact instead of an impression: two fingerprints that
      match mean that tick read the page and nothing about the request changed.
    #>
    param([Parameter(Mandatory)]$Record)
    $parts = @(
        [string](Get-RelayField $Record 'state'),
        [string](Get-RelayField $Record 'pageId'),
        [string](Get-TrackedPath $Record 'anchor.turnHash'),
        [string](Get-TrackedPath $Record 'collect.candidateHash'),
        [string](Get-TrackedPath $Record 'collect.reason'),
        [string](Get-TrackedPath $Record 'send.status'),
        [string](Get-TrackedPath $Record 'replies.answerHash'),
        [string](Get-TrackedPath $Record 'delivery.confirmed'),
        [string](Get-TrackedPath $Record 'delivery.uncertain'),
        [string](Get-TrackedPath $Record 'automation.id'),
        [string](Get-TrackedPath $Record 'automation.removalConfirmed')
    )
    return (Get-TrackingTextHash ($parts -join "`n"))
}

function Get-TrackingScheduleMinutes {
    <#
      The automation's cadence, in minutes, when the schedule states one plainly.
      A cron expression this cannot read returns 0, and the caller then uses its
      own floor instead of inventing a cadence.
    #>
    param($Config)
    $schedule = [string](Get-RelayField $Config 'schedule')
    if ($schedule -match '^\*/(\d{1,2})\s') { return [int]$Matches[1] }
    if ($schedule -match '^\*\s+\*\s+\*\s+\*\s+\*$') { return 1 }
    if ($schedule -match '^\d{1,2}\s+\*\s+\*\s+\*\s+\*$') { return 60 }
    return 0
}

function ConvertTo-TrackingTime {
    <#
      One stored timestamp, as a time. The store is JSON, and ConvertFrom-Json
      hands an ISO string back as a [datetime] on PowerShell 7, so a value read
      from disk is already a time here; a value that is still text is parsed with
      the invariant culture, which is the culture it was written with.
    #>
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return [datetime]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture) }
    catch { return $null }
}

function Test-TrackingStall {
    <#
      Whether a live request has stopped moving, and why.

      Two different silences are reported as two different things, because they
      need different fixes:

        no_tick_since_created  no scheduled run has read this request since it
                               was created, so the automation never started or
                               never ran at all;
        ticks_stopped          ticks were arriving and then stopped, so the
                               automation was skipped, edited, disabled or
                               removed, or the machine slept through its runs;
        no_progress            ticks keep arriving and the page keeps reading the
                               same thing - the tab may be closed, the page may
                               show another conversation, or the answer may
                               simply still be coming.

      This is an observation only. It never delivers, never closes a request,
      never removes an automation and never moves the deadline: a stalled tick is
      exactly the situation in which guessing would be worst.
    #>
    param([Parameter(Mandatory)]$Record, $Config, [datetime]$Now = (Get-Date))
    $result = [pscustomobject]@{
        stalled             = $false
        reason              = ''
        report              = ''
        tickCount           = 0
        silentTicks         = 0
        minutesSinceTick    = -1
        scheduleMinutes     = 0
        idleMinutes         = 0
    }
    if (-not (Test-TrackingLive -Record $Record)) {
        $result.reason = 'not_live'
        return $result
    }

    $scheduleMinutes = Get-TrackingScheduleMinutes -Config $Config
    $idleMinutes = [int](Get-RelayField $Config 'stallMinutes')
    if ($idleMinutes -le 0) { $idleMinutes = [Math]::Max(3, $scheduleMinutes * 2) }
    $stallTicks = [int](Get-RelayField $Config 'stallTicks')
    if ($stallTicks -le 0) { $stallTicks = 5 }

    $ticks = Get-RelayField $Record 'ticks'
    $count = [int](Get-RelayField $ticks 'count')
    $silent = [int](Get-RelayField $ticks 'silentStreak')
    $result.tickCount = $count
    $result.silentTicks = $silent
    $result.scheduleMinutes = $scheduleMinutes
    $result.idleMinutes = $idleMinutes

    $reference = ConvertTo-TrackingTime (Get-RelayField $ticks 'lastAt')
    if ($null -eq $reference) { $reference = ConvertTo-TrackingTime (Get-RelayField $Record 'createdAt') }
    if ($null -ne $reference) {
        $result.minutesSinceTick = [int][Math]::Floor(($Now - $reference).TotalMinutes)
    }
    $minutes = $result.minutesSinceTick
    $cadence = if ($scheduleMinutes -gt 0) { "schedule every ${scheduleMinutes}m" } else { 'schedule cadence unknown' }

    if ($count -eq 0 -and $minutes -ge $idleMinutes) {
        $result.stalled = $true
        $result.reason = 'no_tick_since_created'
        $result.report = ("no scheduled tick has read this request since it was created {0}m ago ({1}); check that its temporary automation exists, is enabled, and that its precheck exits 0" -f $minutes, $cadence)
    }
    elseif ($count -gt 0 -and $minutes -ge $idleMinutes) {
        $result.stalled = $true
        $result.reason = 'ticks_stopped'
        $result.report = ("the last scheduled tick was {0}m ago ({1}), so the automation is not running; check that it is still listed and that its precheck exits 0" -f $minutes, $cadence)
    }
    elseif ($silent -ge $stallTicks) {
        $result.stalled = $true
        $result.reason = 'no_progress'
        $result.report = ("{0} consecutive ticks read the same page and the request did not move; the tab may be closed or another conversation, or the answer may still be coming" -f $silent)
    }
    elseif ([bool](Get-TrackedPath $Record 'quota.present')) {
        # The page already answered with a limit card. Runs are arriving and the
        # page is not going to change, so "no progress" is the wrong thing to say:
        # the waiting itself is the finding.
        $result.stalled = $true
        $result.reason = 'quota_reported'
        $detail = New-Object System.Collections.Generic.List[string]
        $kind = [string](Get-TrackedPath $Record 'quota.kind')
        $detail.Add(("the page answered this request with a limit card ({0})" -f $(if ($kind) { $kind } else { 'kind not captured' })))
        if ([string](Get-TrackedPath $Record 'quota.model')) { $detail.Add(("model: {0}" -f [string](Get-TrackedPath $Record 'quota.model'))) }
        $resetAt = [string](Get-TrackedPath $Record 'quota.resetAt')
        $resetIn = [string](Get-TrackedPath $Record 'quota.resetIn')
        if ($resetAt) {
            $detail.Add(("resets at {0}" -f $resetAt))
        }
        elseif ($resetIn) {
            # The card's own countdown is text frozen when the error appeared, so it
            # is reported as what it is and never as the time left now.
            $detail.Add(("the card said it resets in {0}, which is a countdown frozen at the error time, not the time left now" -f $resetIn))
        }
        if (-not [bool](Get-TrackedPath $Record 'quota.confirmed')) {
            $detail.Add('the card could not be tied to this request''s own turn, so nothing was closed on it')
        }
        $result.report = ($detail -join '; ')
    }
    return $result
}

function Complete-TrackingTick {
    <#
      One heartbeat for one request, written on every exit path of a tick: proof
      that a scheduled run reached this record, and whether the record moved
      while it did.

      A silent streak that crosses the configured threshold is reported once per
      episode, not on every tick: the event log stays readable, and a repeated
      line would not make the situation any clearer. Movement resets the episode.
    #>
    param(
        [Parameter(Mandatory)]$Record,
        [AllowNull()][AllowEmptyString()][string]$Before = '',
        [datetime]$Now = (Get-Date),
        [AllowNull()]$Config,
        [AllowNull()]$Result
    )
    $ticks = Get-TrackingTickSection -Record $Record
    $moved = (-not [string]::IsNullOrWhiteSpace($Before)) -and ((Get-TrackingLiveFingerprint -Record $Record) -ne $Before)

    Set-TrackedPath -Record $ticks -Path 'count' -Value ([int](Get-RelayField $ticks 'count') + 1)
    Set-TrackedPath -Record $ticks -Path 'lastAt' -Value $Now.ToString('o')
    if ($moved) {
        Set-TrackedPath -Record $ticks -Path 'lastMovedAt' -Value $Now.ToString('o')
        Set-TrackedPath -Record $ticks -Path 'silentStreak' -Value 0
        Set-TrackedPath -Record $ticks -Path 'stalledReported' -Value $false
    }
    else {
        $silent = [int](Get-RelayField $ticks 'silentStreak') + 1
        Set-TrackedPath -Record $ticks -Path 'silentStreak' -Value $silent
        if ($silent -gt [int](Get-RelayField $ticks 'longestSilence')) {
            Set-TrackedPath -Record $ticks -Path 'longestSilence' -Value $silent
        }
    }
    $reason = [string](Get-TrackedPath $Record 'collect.reason')
    if (-not [string]::IsNullOrWhiteSpace($reason)) {
        Set-TrackedPath -Record $ticks -Path 'lastReason' -Value $reason
    }

    $stall = Test-TrackingStall -Record $Record -Config $Config -Now $Now
    if ($stall.stalled -and -not [bool](Get-RelayField $ticks 'stalledReported')) {
        Set-TrackedPath -Record $ticks -Path 'stalledReported' -Value $true
        Add-TrackingEvent -Record $Record -Code 'tick_stalled' -Detail $stall.report -Now $Now
        if ($null -ne $Result -and $Result -is [System.Collections.IDictionary] -and $Result.Contains('note')) {
            $note = [string]$Result['note']
            $Result['note'] = if ([string]::IsNullOrWhiteSpace($note)) { $stall.report } else { "$note; $stall.report" }
        }
    }
    return $stall
}

function Get-TrackingConversationFingerprint {
    <#
      The idea of "which conversation this request belongs to", stored as a hash.

      A destination may name a `observe.conversationRegex`; the captured value is
      that conversation's key inside the page URL. Without one, the URL itself,
      minus query and fragment, is the key. Only this fingerprint is written to
      the store, never the key or the page URL, so a reopened tab re-binds by
      comparison alone and the store holds no conversation URL.
    #>
    param([Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$Url)
    $observe = Get-RelayField $Target 'observe'
    $regex = [string](Get-RelayField $observe 'conversationRegex')
    if ([string]::IsNullOrWhiteSpace($regex)) {
        $key = $Url
        $q = $key.IndexOf('?'); if ($q -ge 0) { $key = $key.Substring(0, $q) }
        $h = $key.IndexOf('#'); if ($h -ge 0) { $key = $key.Substring(0, $h) }
    }
    else {
        $match = [regex]::Match($Url, $regex)
        if (-not $match.Success) {
            throw (New-RelayFailure 'RLY420' 'the tab URL does not match this destination observe.conversationRegex, so the tracked relay cannot tell which conversation it is bound to')
        }
        $group = [int](Get-RelayField $observe 'conversationGroup')
        if ($group -le 0) { $group = if ($match.Groups.Count -gt 1) { 1 } else { 0 } }
        if ($group -ge $match.Groups.Count) {
            throw (New-RelayFailure 'RLY420' "observe.conversationGroup $group is out of range for that conversationRegex")
        }
        $key = $match.Groups[$group].Value
        if ([string]::IsNullOrWhiteSpace($key)) {
            throw (New-RelayFailure 'RLY420' 'observe.conversationRegex matched but captured an empty conversation key')
        }
    }
    $material = ("{0}`n{1}" -f [string](Get-RelayField $Target 'name'), $key)
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($material))
    $hex = -join ($hash[0..9] | ForEach-Object { $_.ToString('x2') })
    return ('conv-' + $hex)
}

function Join-TrackingBlocks {
    <#
      One message rebuilt from the lines its own DOM boundaries imply.

      A virtualised page renders nothing at all for an off-screen turn: the
      element is still there, `innerText` comes back empty, and only
      `textContent` survives - but `textContent` glues neighbouring block
      elements together with no separator whatsoever, so a list of numbered
      items collapses into one enormous line. Measured on a real page: 70 items
      ended up inside a single line of 638 characters.

      The page can still see its own boundaries, so it reports the lines it can
      see (block-level elements and `<br>`) as `blocks`, and this function does
      the joining, which is the part that has to be predictable:

        - one newline between reported lines, never two;
        - a blank block is dropped, so no empty line is invented;
        - each line keeps its own interior spacing and is trimmed only at its
          edges, so nothing is inserted where the page had nothing.

      The page side of that contract is `templates/page-text.js`; the rule it
      implements is "a real block boundary or a `<br>` is a line, ordinary
      whitespace in the source is not".
    #>
    param($Blocks)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($block in @($Blocks)) {
        if ($null -eq $block) { continue }
        $text = if ($block -is [string]) { [string]$block } else { [string](Get-RelayField $block 'text') }
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        $lines.Add($text.Trim())
    }
    return ($lines -join "`n")
}

function ConvertTo-TrackingMessageText {
    <#
      The text of one turn or one answer, from whatever shape the page returned.

      A plain string is taken as-is. An object may carry `text` (what the page
      rendered), `blocks` (the lines it can still separate), or both. Rendered
      text wins when it exists, because that is the browser's own answer; blocks
      are the fallback for a message the page has scrolled out of view.
    #>
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [string]) { return [string]$Value }
    $direct = [string](Get-RelayField $Value 'text')
    if (-not [string]::IsNullOrWhiteSpace($direct)) { return $direct }
    return (Join-TrackingBlocks -Blocks (Get-RelayField $Value 'blocks'))
}

function ConvertTo-TrackingPageModel {
    <#
      Normalises what the page read expression returned. Everything is optional
      except the two message lists, because a page may have no completion
      signal at all; that absence is reported rather than guessed around.
    #>
    param($Value, [Parameter(Mandatory)][string]$What)
    if ($null -eq $Value) {
        throw (New-RelayFailure 'RLY441' "$What returned nothing; the tracking read expression must return an object with turns and answers")
    }
    $doc = $Value
    if ($Value -is [string]) {
        if ([string]::IsNullOrWhiteSpace($Value)) {
            throw (New-RelayFailure 'RLY441' "$What returned an empty string; the tracking read expression must return an object with turns and answers")
        }
        try { $doc = $Value | ConvertFrom-Json -Depth 32 }
        catch { throw (New-RelayFailure 'RLY441' "$What returned text that is not JSON; the tracking read expression must return an object with turns and answers") }
    }
    if ($doc -isnot [System.Management.Automation.PSCustomObject]) {
        throw (New-RelayFailure 'RLY441' "$What returned $($doc.GetType().Name) instead of an object; the tracking read expression must return an object with turns and answers")
    }

    $turns = New-Object System.Collections.Generic.List[string]
    foreach ($item in @(Get-RelayField $doc 'turns')) {
        if ($null -eq $item) { continue }
        $turns.Add((ConvertTo-TrackingMessageText -Value $item))
    }
    $answers = New-Object System.Collections.Generic.List[string]
    foreach ($item in @(Get-RelayField $doc 'answers')) {
        if ($null -eq $item) { continue }
        $answers.Add((ConvertTo-TrackingMessageText -Value $item))
    }

    $complete = Get-RelayField $doc 'complete'
    $streaming = Get-RelayField $doc 'streaming'
    # Optional, and only ever set by a page read that can tell: the newest user
    # turn has no answer of its own yet. A page that says so never completes,
    # whatever an older answer's own state or action bar looks like.
    $pendingTurn = Get-RelayField $doc 'pendingTurn'
    $send = Get-RelayField $doc 'send'
    $sendStatus = [string](Get-RelayField $send 'status')
    if ([string]::IsNullOrWhiteSpace($sendStatus)) { $sendStatus = 'ok' }

    # Which user turn each answer belongs to. Optional, because a page may
    # render one answer per turn (then it adds nothing) or several assistant
    # bubbles for one turn (then it is the only way to join those bubbles back
    # into the single reply the chat actually gave). Missing or short arrays are
    # treated as "unknown", never guessed at.
    $answerTurns = New-Object System.Collections.Generic.List[object]
    foreach ($item in @(Get-RelayField $doc 'answerTurns')) {
        if ($null -eq $item) { $answerTurns.Add($null) }
        else {
            $number = 0
            if ([int]::TryParse([string]$item, [ref]$number)) { $answerTurns.Add($number) } else { $answerTurns.Add($null) }
        }
    }
    if ($answerTurns.Count -ne $answers.Count) { $answerTurns.Clear() }

    # Structural summaries the page rendered for a turn, when it renders any.
    # Each card is `{ turn, title, lists, blocks }`: `turn` is the user turn the
    # card belongs to, `lists` is the ordered content of every list on the card's
    # face, and `blocks` — when the page can report it — is the card in reading
    # order, headings included, with each list's own `<ol>`/`<ul>` semantics. A
    # page that never renders a card returns nothing here, and a destination that
    # does not use native-summary completion ignores it.
    $summaryCards = New-Object System.Collections.Generic.List[object]
    foreach ($item in @(Get-RelayField $doc 'summaryCards')) {
        if ($null -eq $item) { continue }
        $turn = -1
        $turnRaw = Get-RelayField $item 'turn'
        if ($null -ne $turnRaw) { [void][int]::TryParse([string]$turnRaw, [ref]$turn) }
        $lists = New-Object System.Collections.Generic.List[object]
        foreach ($list in @(Get-RelayField $item 'lists')) {
            $items = New-Object System.Collections.Generic.List[string]
            foreach ($entry in @($list)) {
                if ($null -eq $entry) { continue }
                $items.Add((ConvertTo-TrackingMessageText -Value $entry))
            }
            $lists.Add(@($items.ToArray()))
        }
        $blocks = New-Object System.Collections.Generic.List[object]
        foreach ($block in @(Get-RelayField $item 'blocks')) {
            if ($null -eq $block) { continue }
            $kind = [string](Get-RelayField $block 'kind')
            if ($kind -eq 'list') {
                $items = New-Object System.Collections.Generic.List[string]
                foreach ($entry in @(Get-RelayField $block 'items')) {
                    if ($null -eq $entry) { continue }
                    $items.Add((ConvertTo-TrackingMessageText -Value $entry))
                }
                # Per-item values are kept only when the markup really gave them,
                # so a missing one stays "unknown" instead of becoming an index.
                $values = New-Object System.Collections.Generic.List[object]
                foreach ($value in @(Get-RelayField $block 'values')) {
                    $number = 0
                    if ($null -ne $value -and [int]::TryParse([string]$value, [ref]$number)) { $values.Add($number) }
                    else { $values.Add($null) }
                }
                if ($values.Count -ne $items.Count) { $values.Clear() }
                $start = 0
                if (-not [int]::TryParse([string](Get-RelayField $block 'start'), [ref]$start) -or $start -le 0) { $start = 1 }
                $blocks.Add([pscustomobject]@{
                        kind     = 'list'
                        ordered  = [bool](Get-RelayField $block 'ordered')
                        start    = $start
                        numbered = [bool](Get-RelayField $block 'numbered')
                        items    = @($items.ToArray())
                        values   = @($values.ToArray())
                    })
            }
            else {
                $text = ConvertTo-TrackingMessageText -Value $block
                if ([string]::IsNullOrWhiteSpace($text)) { continue }
                $blocks.Add([pscustomobject]@{
                        kind    = 'text'
                        heading = [bool](Get-RelayField $block 'heading')
                        text    = $text.Trim()
                    })
            }
        }
        $summaryCards.Add([pscustomobject]@{
                turn  = $turn
                title = [string](Get-RelayField $item 'title')
                lists = @($lists.ToArray())
                blocks = @($blocks.ToArray())
            })
    }

    return [pscustomobject]@{
        turns        = @($turns.ToArray())
        answers      = @($answers.ToArray())
        answerTurns  = @($answerTurns.ToArray())
        summaryCards = @($summaryCards.ToArray())
        complete     = if ($null -eq $complete) { $null } else { [bool]$complete }
        streaming    = if ($null -eq $streaming) { $null } else { [bool]$streaming }
        pendingTurn  = if ($null -eq $pendingTurn) { $null } else { [bool]$pendingTurn }
        sendStatus   = $sendStatus
        sendDetail   = [string](Get-RelayField $send 'detail')
        hasSignal    = (($null -ne $complete) -or ($null -ne $streaming))
    }
}

function Read-TrackingPageModel {
    param([Parameter(Mandatory)][scriptblock]$Orca, [Parameter(Mandatory)][string]$PageId, [Parameter(Mandatory)][string]$ReadExpression)
    $raw = Invoke-RelayOrca -Orca $Orca -Argv @('eval', '--page', $PageId, '--expression', $ReadExpression, '--json')
    $result = ConvertFrom-RelayEnvelope -Json $raw -What 'orca eval'
    return (ConvertTo-TrackingPageModel -Value (Get-RelayField $result 'result') -What 'orca eval')
}

function Get-TrackingMarkerReport {
    <#
      Where the marker sits. The marker only counts as a completion marker when
      it is exactly one standalone line and it is the last non-empty line: an
      answer that echoes the instruction while still streaming does not qualify.
    #>
    param([string]$Text, [Parameter(Mandatory)][string]$Marker)
    $lines = @()
    if (-not [string]::IsNullOrEmpty($Text)) { $lines = @([string]$Text -split "`r?`n") }
    $count = 0
    $lastMarker = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Trim() -ceq $Marker) { $count++; $lastMarker = $i }
    }
    $lastContent = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if (-not [string]::IsNullOrWhiteSpace($lines[$i])) { $lastContent = $i }
    }
    return [pscustomobject]@{
        count     = $count
        isFinal   = ($count -eq 1 -and $lastMarker -ge 0 -and $lastMarker -eq $lastContent)
        contains  = ($Text -and ([string]$Text).Contains($Marker))
    }
}

function Remove-TrackingMarker {
    param([string]$Text, [Parameter(Mandatory)][string]$Marker)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $kept = @(([string]$Text -split "`r?`n") | Where-Object { $_.Trim() -cne $Marker })
    $joined = ($kept -join "`n").Trim()
    return $joined
}

function Get-TrackingTextHash {
    param([string]$Text)
    if ($null -eq $Text) { $Text = '' }
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes([string]$Text))
    return (-join ($hash[0..7] | ForEach-Object { $_.ToString('x2') }))
}

function Select-TrackingNativeAnchor {
    <#
      Which user turn of a native-summary page is this request's own question.

      The question goes out exactly as written and nothing is appended, so the
      only identity it has is where it sits. Two readings of "where" are honest,
      in this order:

      1. the readable one: a turn beyond the baseline count whose text is this
         question, because that turn did not exist before the send;
      2. the one a sliding window forces: when the page renders no more turns
         than the baseline count, position is gone, so the newest rendered turn
         counts only if it is this question *and* it is not the turn that was
         newest at the baseline (that one is hashed on the record). An identical
         older question therefore cannot be picked: at the baseline it either sat
         below the count or was that newest turn.

      Anything else returns nothing, which the caller turns into "the dispatch is
      uncertain" rather than a guess.
    #>
    param(
        [string[]]$Turns = @(),
        [int]$BaselineTurnCount = -1,
        [string]$BaselineLastTurnHash = '',
        [string]$BodyComparable = ''
    )
    $all = @($Turns)
    $found = @()
    for ($i = [Math]::Max(0, $BaselineTurnCount); $i -lt $all.Count; $i++) {
        if ((ConvertTo-TrackingComparableText -Text ([string]$all[$i])) -ceq $BodyComparable) { $found += $i }
    }
    if ($found.Count -gt 0) { return $found }
    if ($BaselineTurnCount -lt 0 -or $all.Count -eq 0 -or $all.Count -gt $BaselineTurnCount) { return @() }

    $last = $all.Count - 1
    $comparable = ConvertTo-TrackingComparableText -Text ([string]$all[$last])
    if ($comparable -cne $BodyComparable) { return @() }
    # Without the baseline hash there is nothing to prove this turn is new, so the
    # window reading is not available and the caller says so instead of guessing.
    if ([string]::IsNullOrWhiteSpace($BaselineLastTurnHash)) { return @() }
    if ((Get-TrackingTextHash ([string]$all[$last])) -eq $BaselineLastTurnHash) { return @() }
    return @($last)
}

function New-TrackingRecord {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][string]$RequestId,
        [Parameter(Mandatory)][string]$Fingerprint,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Marker,
        [Parameter(Mandatory)][string]$PromptPath,
        [Parameter(Mandatory)][string]$Body,
        [Parameter(Mandatory)][string]$PageId,
        $Origin,
        [int]$DeadlineMs,
        [int]$LateGraceMs,
        # How this request is decided complete. `marker` (the default) needs the
        # marker line; `native-summary` needs a structurally complete card the
        # page rendered for our own turn, and never appends anything to the
        # question. The record keeps its own copy of both, so a later tick
        # validates the request against what was sent rather than against a
        # config somebody may have edited since.
        [string]$CompletionMode = 'marker',
        [int[]]$ExpectedLists = @(),
        [int]$BaselineTurnCount = -1,
        # The newest user turn's hash at the moment the baseline was read. The
        # count alone is not enough on a page that renders a sliding window: once
        # enough old turns are dropped, "beyond the baseline count" is no longer a
        # position, and this hash is what still separates this question from an
        # identical older one.
        [string]$BaselineLastTurnHash = '',
        [datetime]$Now = (Get-Date)
    )
    $deadline = $Now.AddMilliseconds($DeadlineMs)
    return [pscustomobject]@{
        id                      = $RequestId
        createdAt               = $Now.ToString('o')
        updatedAt               = $Now.ToString('o')
        state                   = 'planned'
        destination             = [string](Get-RelayField $Target 'name')
        worktree                = [string](Get-RelayField $Config 'worktree')
        pageId                  = $PageId
        conversationFingerprint = $Fingerprint
        marker                  = $Marker
        completionMode          = $CompletionMode
        summaryExpectation      = @($ExpectedLists)
        promptFile              = $PromptPath
        bodyChars               = $Body.Length
        bodyHash                = (Get-TrackingTextHash $Body)
        origin                  = [pscustomobject]@{
            kind      = [string](Get-RelayField $Origin 'kind')
            messageId = [string](Get-RelayField $Origin 'messageId')
            from      = [string](Get-RelayField $Origin 'from')
            chatId    = [string](Get-RelayField $Origin 'chatId')
        }
        anchor                  = [pscustomobject]@{
            turnIndex   = -1
            turnHash    = ''
            confirmedAt = ''
            baselineTurnCount = $BaselineTurnCount
            baselineLastTurnHash = $BaselineLastTurnHash
        }
        send                    = [pscustomobject]@{
            attempts     = 0
            attemptedAt  = ''
            verifiedEmpty = $false
            status       = ''
            detail       = ''
            # The single attempt's own verdict, so `-Mode status` can say what
            # happened without reading the event log: accepted, the page's own
            # refusal word, an unconfirmed composer, or a turn that could not be
            # told apart. `attempts` stays 1 forever on the failure paths,
            # because this trial never resends.
            outcome      = ''
        }
        collect                 = [pscustomobject]@{
            candidateHash = ''
            seenTicks     = 0
            firstSeenAt   = ''
            reason        = ''
            hasSignal     = $false
            streaming     = $null
            lateReads     = 0
            summaryCards  = 0
            summaryLists  = @()
        }
        replies                 = [pscustomobject]@{
            answerPath  = ''
            answerHash  = ''
            answerChars = 0
            segmentCount = 0
            segments    = @()
            # A status notice is not an answer. It is kept beside the answer file,
            # never in it, so a page that refused the turn can never look like a
            # page that answered it.
            statusPath  = ''
        }
        delivery                = [pscustomobject]@{
            kind        = [string](Get-RelayField $Origin 'kind')
            method      = ''
            verifiable  = $false
            attempts    = 0
            deliveredAt = ''
            receipt     = ''
            confirmed   = $false
            uncertain   = $false
            # What was handed back: a verbatim answer, or a status notice about a
            # page that refused to produce one.
            payload     = ''
            # A status notice that could not be confirmed is never re-sent, so the
            # cleanup waits for the documented deadline instead of removing the
            # rule the moment the handback failed.
            holdReason  = ''
            holdUntil   = ''
        }
        automation              = [pscustomobject]@{
            id                = ''
            name              = ''
            schedule          = ''
            createdConfirmed  = $false
            removedAt         = ''
            removalAttempts   = 0
            removalConfirmed  = $false
        }
        # Proof that scheduled runs are actually arriving, and whether anything
        # moved when they did. Observability only: nothing here decides state.
        ticks                   = [pscustomobject]@{
            count           = 0
            lastAt          = ''
            lastMovedAt     = ''
            silentStreak    = 0
            longestSilence  = 0
            lastReason      = ''
            stalledReported = $false
        }
        # What the page's own limit card said, when one is configured for this
        # destination. `confirmed` is this module's own verdict, not the page's:
        # it is true only when the card sits in the answer our anchored turn owns.
        quota                   = [pscustomobject]@{
            present   = $false
            confirmed = $false
            kind      = ''
            model     = ''
            resetIn   = ''
            resetAt   = ''
            resetBasis = ''
            scope     = ''
            at        = ''
            seenTicks = 0
        }
        deadlineAt              = $deadline.ToString('o')
        lateGraceUntil          = $deadline.AddMilliseconds($LateGraceMs).ToString('o')
        events                  = @()
    }
}

function Get-TrackingAdapterNames {
    <# The adapters this repository ships. A name that is not here is refused. #>
    return @('gemini-dom', 'deepseek-dom')
}

function Get-TrackingAdapter {
    <#
      A shipped, opt-in page adapter: the exact read expression for one known
      page shape, kept in its own file so it can be reviewed, tested against a
      stand-in DOM, and diffed when a page changes.

      An adapter supplies only what an operator would otherwise paste by hand: a
      read expression and, optionally, the conversation key regex. It never
      names a tab, a composer, a route, a cookie or a credential, and it does not
      widen anything: a destination that names one still has to configure its own
      `urlPrefix` and composer like any other.
    #>
    param([Parameter(Mandatory)][string]$Name)
    $shipped = @(Get-TrackingAdapterNames)
    if ($shipped -notcontains $Name) {
        throw (New-RelayFailure 'RLY403' ("observe.adapter '{0}' is not one of the shipped adapters ({1}); an unknown adapter is refused rather than guessed" -f $Name, ($shipped -join ', ')))
    }
    $templateDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'templates'
    $path = Join-Path $templateDir ("{0}.read.js" -f $Name)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw (New-RelayFailure 'RLY403' ("the shipped adapter '{0}' has no read expression at its documented place; reinstall this repository instead of hand-writing one" -f $Name))
    }
    # A conversation key the page's own URL already carries, so a reopened tab
    # re-binds by comparison. Only a hash of it is ever stored. Each adapter names
    # its own shape; an adapter without one simply leaves the destination's own
    # `observe.conversationRegex` in charge.
    $conversationRegexes = @{
        'gemini-dom'   = '/app/([0-9A-Za-z_-]{8,})'
        'deepseek-dom' = '/a/chat/s/([0-9A-Za-z_-]{8,})'
    }
    return [pscustomobject]@{
        name              = $Name
        readExpression    = [System.IO.File]::ReadAllText($path)
        expressionPath    = $path
        conversationRegex = $conversationRegexes[$Name]
        conversationGroup = 1
    }
}

function Get-TrackingQuotaClassifierNames {
    <# The limit-card classifiers this repository ships. Any other name is refused. #>
    return @('agy-quota-card')
}

function Get-TrackingQuotaClassifier {
    <#
      A shipped, opt-in limit-card classifier, with one destination's own answer
      selector written into it.

      The selector is a configuration value, not a shipped guess: only the
      operator can say how that page exposes a single assistant answer. The
      classifier itself is shipped and tested, and it reads exactly one element -
      the newest answer the selector matches - so an older card left in the
      conversation can never be mistaken for the limit in force.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$AnswerSelector,
        [string]$BannerSelector,
        # Optional: the page's own model control, when it does not live inside the
        # answer or the banner. Without it the classifier will still use a single
        # page-wide control whose accessible name names the current model, and
        # report unknown when there is not exactly one.
        [string]$ModelSelector
    )
    $shipped = @(Get-TrackingQuotaClassifierNames)
    if ($shipped -notcontains $Name) {
        throw (New-RelayFailure 'RLY403' ("observe.quota.classifier '{0}' is not one of the shipped classifiers ({1}); an unknown classifier is refused rather than guessed" -f $Name, ($shipped -join ', ')))
    }
    if ([string]::IsNullOrWhiteSpace($AnswerSelector)) {
        throw (New-RelayFailure 'RLY403' 'observe.quota.answerSelector is required: the CSS selector of ONE assistant answer bubble on that page, because the classifier reads the newest answer and never scans the conversation')
    }
    $templateDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'templates'
    $path = Join-Path $templateDir 'agy-quota.read.js'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw (New-RelayFailure 'RLY403' ("the shipped classifier '{0}' has no expression at its documented place; reinstall this repository instead of hand-writing one" -f $Name))
    }
    $source = [System.IO.File]::ReadAllText($path)
    $answerToken = "'__ANSWER_SELECTOR__'"
    $bannerToken = "'__BANNER_SELECTOR__'"
    $modelToken = "'__MODEL_SELECTOR__'"
    if (-not $source.Contains($answerToken) -or -not $source.Contains($bannerToken) -or -not $source.Contains($modelToken)) {
        throw (New-RelayFailure 'RLY403' ("the shipped classifier '{0}' lost one of its substitution tokens; the file in this repository is not the one this build expects" -f $Name))
    }
    # A JSON string literal is a valid JavaScript string literal, so a selector
    # containing a quote or a backslash survives the substitution unchanged.
    $answerLiteral = ConvertTo-Json -InputObject ([string]$AnswerSelector) -Compress
    $bannerLiteral = ConvertTo-Json -InputObject ([string]$BannerSelector) -Compress
    $modelLiteral = ConvertTo-Json -InputObject ([string]$ModelSelector) -Compress
    $expression = $source.Replace($answerToken, $answerLiteral).Replace($bannerToken, $bannerLiteral).Replace($modelToken, $modelLiteral)
    return [pscustomobject]@{
        name           = $Name
        expressionPath = $path
        readExpression = $expression
    }
}

function ConvertTo-TrackingQuotaField {
    <#
      One captured field of a limit card: a fact about the limit, never the
      conversation. One line, bounded, and dropped entirely if it looks like an
      address or a link.
    #>
    param($Value)
    if ($null -eq $Value) { return '' }
    $text = ([string]$Value) -replace '\s+', ' '
    $text = $text.Trim()
    if ($text -eq '' -or $text.Length -gt 48) { return '' }
    if ($text.Contains('@') -or $text -match 'https?://' -or $text -match '(?i)\bwww\.') { return '' }
    return $text
}

function ConvertTo-TrackingQuotaSignal {
    <#
      Normalises what the limit-card classifier returned. Everything is optional
      except its own verdict: a page that says nothing yields `present = false`
      with a reason, which is reported rather than guessed around.
    #>
    param($Value, [Parameter(Mandatory)][string]$What)
    if ($null -eq $Value) {
        throw (New-RelayFailure 'RLY445' "$What returned nothing; the quota classifier must return an object describing the newest answer")
    }
    $doc = $Value
    if ($Value -is [string]) {
        if ([string]::IsNullOrWhiteSpace($Value)) {
            throw (New-RelayFailure 'RLY445' "$What returned an empty string; the quota classifier must return an object describing the newest answer")
        }
        try { $doc = $Value | ConvertFrom-Json -Depth 16 }
        catch { throw (New-RelayFailure 'RLY445' "$What returned text that is not JSON; the quota classifier must return an object describing the newest answer") }
    }
    if ($doc -isnot [System.Management.Automation.PSCustomObject]) {
        throw (New-RelayFailure 'RLY445' "$What returned $($doc.GetType().Name) instead of an object; the quota classifier must return an object describing the newest answer")
    }
    $index = -1
    [void][int]::TryParse([string](Get-RelayField $doc 'index'), [ref]$index)
    $answers = 0
    [void][int]::TryParse([string](Get-RelayField $doc 'answers'), [ref]$answers)
    # `absolute` only when the page stated a clock time next to a reset label;
    # `relative` is the card's frozen countdown and is never presented as the
    # time left now; anything else means the page said nothing usable.
    $basis = [string](Get-RelayField $doc 'resetBasis')
    if ($basis -notin @('absolute', 'relative')) { $basis = '' }
    $resetAt = ConvertTo-TrackingQuotaField -Value (Get-RelayField $doc 'resetAt')
    if ($resetAt -ne '' -and $basis -eq '') { $basis = 'absolute' }
    if ($resetAt -eq '' -and $basis -eq 'absolute') { $basis = '' }
    return [pscustomobject]@{
        present = [bool](Get-RelayField $doc 'present')
        kind    = ConvertTo-TrackingQuotaField -Value (Get-RelayField $doc 'kind')
        model   = ConvertTo-TrackingQuotaField -Value (Get-RelayField $doc 'model')
        resetIn = ConvertTo-TrackingQuotaField -Value (Get-RelayField $doc 'resetIn')
        resetAt = $resetAt
        resetBasis = $basis
        index   = $index
        answers = $answers
        scope   = [string](Get-RelayField $doc 'scope')
        reason  = [string](Get-RelayField $doc 'reason')
    }
}

function Read-TrackingQuotaSignal {
    <# One read-only page read for the limit card, scoped by the page code to the newest answer. #>
    param(
        [Parameter(Mandatory)][scriptblock]$Orca,
        [Parameter(Mandatory)][string]$PageId,
        [Parameter(Mandatory)]$QuotaConfig
    )
    $classifier = Get-TrackingQuotaClassifier -Name ([string](Get-RelayField $QuotaConfig 'classifier')) `
        -AnswerSelector ([string](Get-RelayField $QuotaConfig 'answerSelector')) `
        -BannerSelector ([string](Get-RelayField $QuotaConfig 'bannerSelector')) `
        -ModelSelector ([string](Get-RelayField $QuotaConfig 'modelSelector'))
    $raw = Invoke-RelayOrca -Orca $Orca -Argv @('eval', '--page', $PageId, '--expression', $classifier.readExpression, '--json')
    $result = ConvertFrom-RelayEnvelope -Json $raw -What 'orca eval (quota classifier)'
    return (ConvertTo-TrackingQuotaSignal -Value (Get-RelayField $result 'result') -What 'the quota classifier')
}

function Resolve-TrackingQuota {
    <#
      Whether a limit card the page reported belongs to THIS request.

      The classifier says which answer the card sits in; this function decides
      whether that answer is the one our anchored user turn owns, using the same
      `answerTurns` pairing the multi-bubble join already relies on. A card that
      cannot be tied to our turn is reported as `unconfirmed` and can never close
      a request: a false positive here would end a live question that never
      failed.
    #>
    param(
        [Parameter(Mandatory)]$Model,
        [Parameter(Mandatory)]$Signal,
        [int]$AnchorTurnIndex = -1
    )
    $resolution = [pscustomobject]@{
        present   = $false
        confirmed = $false
        kind      = ''
        model     = ''
        resetIn   = ''
        resetAt   = ''
        resetBasis = ''
        index     = -1
        answers   = 0
        scope     = ''
        reason    = ''
    }
    if (-not $Signal.present) {
        $resolution.reason = $Signal.reason
        return $resolution
    }
    $resolution.present = $true
    $resolution.kind = $Signal.kind
    $resolution.model = $Signal.model
    $resolution.resetIn = $Signal.resetIn
    $resolution.resetAt = $Signal.resetAt
    $resolution.resetBasis = $Signal.resetBasis
    $resolution.index = $Signal.index
    $resolution.answers = $Signal.answers

    $answerTurns = @(Get-RelayField $Model 'answerTurns')
    $answerCount = @(Get-RelayField $Model 'answers').Count
    if ($answerTurns.Count -ne $answerCount -or $answerCount -eq 0) {
        $resolution.scope = 'unconfirmed'
        $resolution.reason = 'the page did not pair its answers with user turns, so the card cannot be tied to this request''s turn'
        return $resolution
    }
    if ($Signal.index -lt 0 -or $Signal.index -ge $answerTurns.Count) {
        $resolution.scope = 'unconfirmed'
        $resolution.reason = 'the card sits in an answer the page cannot place in this conversation'
        return $resolution
    }
    $cardTurn = $answerTurns[$Signal.index]
    if ($null -eq $cardTurn) {
        $resolution.scope = 'unconfirmed'
        $resolution.reason = 'the answer holding the card is not paired with any user turn'
        return $resolution
    }
    if ([int]$cardTurn -ne $AnchorTurnIndex) {
        $resolution.scope = 'another_turn'
        $resolution.reason = 'the card sits in another turn''s answer, not this request''s answer'
        return $resolution
    }
    $resolution.confirmed = $true
    $resolution.scope = 'own_turn'
    $resolution.reason = 'the card sits in this request''s own answer'
    return $resolution
}

function Get-TrackingConfig {
    <#
      Loads the tracked trial's own configuration. The `tracking` block is the
      opt-in switch: no block, no trial, and the raw one-shot still refuses the
      file, so a tracking config can never be run by the wrong entry point by
      accident.

      Policy keys (all optional except the destinations' observe blocks):
        storePath    where the local request store lives
        bot          the Orca bot the temporary automation runs as (required
                     before an automation plan can be built)
        schedule     cron for that automation, default every minute
        deadlineMs   how long an answer is waited for, default 15 minutes
        lateGraceMs  how long a late answer is still collected after the
                     deadline, default 5 minutes
        settleTicks  how many consecutive identical reads prove the answer has
                     stopped changing, default 1
        markerPrefix marker word, default RELAY
        instruction  the appended line; must contain {marker}
        tickCommand  command the automation precheck and prompt use; defaults
                     to this repository's tick, and may use {id} {config}
                     {script} {store}. It must call the entry point's real
                     parameters: `-Mode precheck` and `-Mode tick`, never a
                     made-up `-Precheck` or `-Tick` flag.
        runsIn       where the tick runs, default `new`: a fresh conversation,
                     so a tick never writes into a chat the operator is using
        resultsTo    where a tick's own result goes, default `none`: silent.
                     The answer is handed back by the reply call, not by the
                     scheduled run, so a one-minute tick posts nothing.
    #>
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw (New-RelayFailure 'RLY101' "config file not found: $Path")
    }
    $raw = Get-Content -LiteralPath $Path -Raw
    $doc = $null
    try { $doc = $raw | ConvertFrom-Json -Depth 32 }
    catch { throw (New-RelayFailure 'RLY102' "config file is not valid JSON: $Path") }

    $tracking = Get-RelayField $doc 'tracking'
    if ($null -eq $tracking) {
        throw (New-RelayFailure 'RLY400' 'this config has no tracking block, so it is a raw relay config; the tracked trial is opt-in and needs a tracking block, and the raw one-shot refuses one that has it')
    }
    Assert-RelayAllowedKeys -Object $tracking -Allowed @('storePath', 'bot', 'schedule', 'deadlineMs', 'lateGraceMs',
        'settleTicks', 'markerPrefix', 'instruction', 'tickCommand', 'runsIn', 'resultsTo',
        'stallTicks', 'stallMinutes') -Where 'tracking'

    $base = Get-RelayConfig -Path $Path -ExtraTopLevelKeys @('tracking') -ExtraTargetKeys @('observe')

    $schedule = [string](Get-RelayField $tracking 'schedule')
    if ([string]::IsNullOrWhiteSpace($schedule)) { $schedule = $script:DefaultTickSchedule }

    $runsIn = [string](Get-RelayField $tracking 'runsIn')
    if ([string]::IsNullOrWhiteSpace($runsIn)) { $runsIn = 'new' }
    if ($runsIn -notmatch '^(new|chat|chat:[^\s]+)$') {
        throw (New-RelayFailure 'RLY401' "tracking.runsIn '$runsIn' is not one of new, chat, chat:<id>")
    }

    $resultsTo = [string](Get-RelayField $tracking 'resultsTo')
    if ([string]::IsNullOrWhiteSpace($resultsTo)) { $resultsTo = 'none' }
    if ($resultsTo -notin @('none', 'chat', 'thread')) {
        throw (New-RelayFailure 'RLY401' "tracking.resultsTo '$resultsTo' is not one of none, chat, thread")
    }

    $instruction = [string](Get-RelayField $tracking 'instruction')
    if ([string]::IsNullOrWhiteSpace($instruction)) { $instruction = $script:DefaultTrackingInstruction }
    if ($instruction -notmatch '\{marker\}') {
        throw (New-RelayFailure 'RLY401' 'tracking.instruction must contain the literal {marker} placeholder')
    }

    $markerPrefix = [string](Get-RelayField $tracking 'markerPrefix')
    if ([string]::IsNullOrWhiteSpace($markerPrefix)) { $markerPrefix = 'RELAY' }
    if ($markerPrefix -notmatch '^[A-Za-z0-9]+$') {
        throw (New-RelayFailure 'RLY401' "tracking.markerPrefix '$markerPrefix' must be letters and digits only")
    }

    $deadlineRaw = Get-RelayField $tracking 'deadlineMs'
    $deadlineMs = if ($null -eq $deadlineRaw) { 900000 } else { [int]$deadlineRaw }
    if ($deadlineMs -le 0) { $deadlineMs = 900000 }
    $graceRaw = Get-RelayField $tracking 'lateGraceMs'
    $lateGraceMs = if ($null -eq $graceRaw) { 300000 } else { [int]$graceRaw }
    if ($lateGraceMs -lt 0) { $lateGraceMs = 300000 }
    $settleRaw = Get-RelayField $tracking 'settleTicks'
    $settleTicks = if ($null -eq $settleRaw) { 1 } else { [int]$settleRaw }
    if ($settleTicks -lt 0) { $settleTicks = 1 }

    # Each destination needs its own read expression: only the operator can say
    # how that page exposes its messages.
    foreach ($target in @(Get-RelayField $base 'targets')) {
        $name = [string](Get-RelayField $target 'name')
        $observe = $null
        $targetsNode = Get-RelayField $doc 'targets'
        if ($null -ne $targetsNode) { $observe = Get-RelayField (Get-RelayField $targetsNode $name) 'observe' }
        else { $observe = Get-RelayField (Get-RelayField $doc 'dot') 'observe' }
        if ($null -eq $observe) {
            throw (New-RelayFailure 'RLY402' "destination '$name' has no observe block; the tracked trial needs observe.readExpression for that page, and a destination without one is refused rather than guessed")
        }
        Assert-RelayAllowedKeys -Object $observe -Allowed @('readExpression', 'adapter', 'conversationRegex', 'conversationGroup', 'completion', 'summary', 'quota') -Where "observe of '$name'"
        $readExpression = [string](Get-RelayField $observe 'readExpression')
        $adapterName = [string](Get-RelayField $observe 'adapter')
        if (-not [string]::IsNullOrWhiteSpace($adapterName) -and -not [string]::IsNullOrWhiteSpace($readExpression)) {
            throw (New-RelayFailure 'RLY403' "destination '$name' sets both observe.readExpression and observe.adapter; they are the same setting, so the file is refused rather than one of them silently winning")
        }
        $adapter = $null
        $conversationRegex = [string](Get-RelayField $observe 'conversationRegex')
        $conversationGroupRaw = Get-RelayField $observe 'conversationGroup'
        if (-not [string]::IsNullOrWhiteSpace($adapterName)) {
            # Opt-in, per destination, and only for a page shape this repository
            # ships. The operator still names the tab and the composer; the
            # adapter only replaces the read expression they would otherwise
            # paste themselves.
            $adapter = Get-TrackingAdapter -Name $adapterName
            $readExpression = $adapter.readExpression
            if ([string]::IsNullOrWhiteSpace($conversationRegex)) { $conversationRegex = $adapter.conversationRegex }
        }
        if ([string]::IsNullOrWhiteSpace($readExpression)) {
            throw (New-RelayFailure 'RLY402' "destination '$name' observe.readExpression (or observe.adapter) is required: a page-context expression that returns that conversation's turns and answers")
        }
        $conversationGroup = 0
        if ($null -ne $conversationGroupRaw) { $conversationGroup = [int]$conversationGroupRaw }
        elseif ($null -ne $adapter) { $conversationGroup = [int]$adapter.conversationGroup }

        # How completion is decided for this destination. `marker` is the default
        # and the only mode the rest of this document assumes: the question
        # carries a marker line and the answer must end with it. `native-summary`
        # is the narrow opt-in for a page whose own assistant refuses that marker
        # but renders a structural summary card of its own; see
        # "Native summary completion" below. It never appends anything to the
        # question and it never treats an ordinary answer as finished.
        $completionMode = [string](Get-RelayField $observe 'completion')
        if ([string]::IsNullOrWhiteSpace($completionMode)) { $completionMode = 'marker' }
        if ($completionMode -notin @('marker', 'native-summary')) {
            throw (New-RelayFailure 'RLY403' "destination '$name' observe.completion '$completionMode' is not one of marker, native-summary")
        }
        $summaryNode = Get-RelayField $observe 'summary'
        Assert-RelayAllowedKeys -Object $summaryNode -Allowed @('expectedLists') -Where "observe.summary of '$name'"
        $expectedLists = @()
        foreach ($count in @(Get-RelayField $summaryNode 'expectedLists')) {
            if ($null -eq $count) { continue }
            $number = 0
            if (-not [int]::TryParse([string]$count, [ref]$number) -or $number -le 0) {
                throw (New-RelayFailure 'RLY403' "destination '$name' observe.summary.expectedLists must be positive item counts")
            }
            $expectedLists += $number
        }
        if ($completionMode -eq 'native-summary' -and $expectedLists.Count -eq 0) {
            throw (New-RelayFailure 'RLY403' "destination '$name' completes on a native summary, so observe.summary.expectedLists must give the ordered item count of every section its card must carry")
        }
        if ($completionMode -eq 'marker' -and $expectedLists.Count -gt 0) {
            throw (New-RelayFailure 'RLY403' "destination '$name' carries observe.summary but completes on the marker; the two are separate modes, choose one")
        }

        # An explicit limit card, opt-in per destination. `report` only records
        # what the page said and keeps waiting; `send_rejected` closes the request
        # as quota_blocked, and only when the card sits in this request's own
        # answer. The terminal shape is refused without a shipped classifier,
        # because a hand-rolled match must never be able to end a live request.
        $quotaNode = Get-RelayField $observe 'quota'
        $quota = $null
        if ($null -ne $quotaNode) {
            Assert-RelayAllowedKeys -Object $quotaNode -Allowed @('classifier', 'action', 'answerSelector', 'bannerSelector', 'modelSelector') -Where "observe.quota of '$name'"
            $quotaClassifier = [string](Get-RelayField $quotaNode 'classifier')
            $quotaAction = [string](Get-RelayField $quotaNode 'action')
            if ([string]::IsNullOrWhiteSpace($quotaAction)) { $quotaAction = 'report' }
            if ($quotaAction -notin @('report', 'send_rejected')) {
                throw (New-RelayFailure 'RLY403' "destination '$name' observe.quota.action '$quotaAction' is not one of report, send_rejected")
            }
            if ([string]::IsNullOrWhiteSpace($quotaClassifier)) {
                throw (New-RelayFailure 'RLY403' "destination '$name' has observe.quota without a classifier; name a shipped one ($((Get-TrackingQuotaClassifierNames) -join ', ')) instead of leaving the card unrecognised")
            }
            $quotaAnswerSelector = [string](Get-RelayField $quotaNode 'answerSelector')
            $quotaBannerSelector = [string](Get-RelayField $quotaNode 'bannerSelector')
            $quotaModelSelector = [string](Get-RelayField $quotaNode 'modelSelector')
            # Loading it here validates the name, the selector and the shipped
            # file before a request exists, so a bad quota block cannot be
            # discovered halfway through a live question.
            [void](Get-TrackingQuotaClassifier -Name $quotaClassifier -AnswerSelector $quotaAnswerSelector -BannerSelector $quotaBannerSelector -ModelSelector $quotaModelSelector)
            $quota = [pscustomobject]@{
                classifier     = $quotaClassifier
                action         = $quotaAction
                answerSelector = $quotaAnswerSelector
                bannerSelector = $quotaBannerSelector
                modelSelector  = $quotaModelSelector
            }
        }

        $target | Add-Member -NotePropertyName 'observe' -NotePropertyValue ([pscustomobject]@{
                readExpression    = $readExpression
                adapter           = $adapterName
                conversationRegex = $conversationRegex
                conversationGroup = $conversationGroup
                completion        = $completionMode
                expectedLists     = @($expectedLists)
                quota             = $quota
            })
    }

    return [pscustomobject]@{
        path        = $Path
        worktree    = [string](Get-RelayField $base 'worktree')
        targets     = @(Get-RelayField $base 'targets')
        storePath   = [string](Get-RelayField $tracking 'storePath')
        bot         = [string](Get-RelayField $tracking 'bot')
        schedule    = $schedule
        deadlineMs  = $deadlineMs
        lateGraceMs = $lateGraceMs
        settleTicks = $settleTicks
        markerPrefix = $markerPrefix
        instruction = $instruction
        tickCommand = [string](Get-RelayField $tracking 'tickCommand')
        runsIn      = $runsIn
        resultsTo   = $resultsTo
        # When a silent request is reported as stalled. Both are observations
        # only: see Test-TrackingStall.
        stallTicks  = $(if ($null -eq (Get-RelayField $tracking 'stallTicks')) { 5 } else { [int](Get-RelayField $tracking 'stallTicks') })
        stallMinutes = $(if ($null -eq (Get-RelayField $tracking 'stallMinutes')) { 0 } else { [int](Get-RelayField $tracking 'stallMinutes') })
        raw         = $base
    }
}

function Resolve-TrackingTab {
    <#
      Binds the request to exactly one tab, then proves the tab still shows the
      conversation this request belongs to.

      A reopened tab keeps its conversation but changes its page id, so a stale
      pin is re-bound only after the fingerprint matches again. A tab that now
      shows a different conversation is refused: that is the operator's decision
      to make with an explicit rebind, not something a tick may assume.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][scriptblock]$Orca,
        [string]$PageId,
        [string]$ExpectedFingerprint
    )
    $worktree = [string](Get-RelayField $Config 'worktree')
    $urlPrefix = [string](Get-RelayField $Target 'urlPrefix')
    $worktreePin = [string](Get-RelayField $Target 'worktreeId')

    $tabsRaw = Invoke-RelayOrca -Orca $Orca -Argv @('tab', 'list', '--worktree', $worktree, '--json')
    $tabsResult = ConvertFrom-RelayEnvelope -Json $tabsRaw -What 'orca tab list'
    $tabs = @(Get-RelayField $tabsResult 'tabs')

    $tab = $null
    $rebound = $false
    if (-not [string]::IsNullOrWhiteSpace($PageId)) {
        try {
            $tab = Select-DotTab -Tabs $tabs -UrlPrefix $urlPrefix -PageId $PageId -WorktreeId $worktreePin
        }
        catch {
            $message = $_.Exception.Message
            if (-not $message.StartsWith('RLY010:')) { throw }
            # The pinned page is gone: a reopened tab may still be this
            # conversation, which the fingerprint check below decides.
            $tab = Select-DotTab -Tabs $tabs -UrlPrefix $urlPrefix -WorktreeId $worktreePin
            $rebound = $true
        }
    }
    else {
        $tab = Select-DotTab -Tabs $tabs -UrlPrefix $urlPrefix -WorktreeId $worktreePin
    }

    $pageIdNow = [string](Get-RelayField $tab 'browserPageId')
    if ([string]::IsNullOrWhiteSpace($pageIdNow)) {
        throw (New-RelayFailure 'RLY011' 'the selected tab has no browser page id')
    }

    $showRaw = Invoke-RelayOrca -Orca $Orca -Argv @('tab', 'show', '--page', $pageIdNow, '--json')
    $shown = Get-RelayField (ConvertFrom-RelayEnvelope -Json $showRaw -What 'orca tab show') 'tab'
    $shownUrl = [string](Get-RelayField $shown 'url')
    if (-not $shownUrl.StartsWith($urlPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (New-RelayFailure 'RLY014' "tab $pageIdNow moved to a URL outside $urlPrefix; refusing to type into it")
    }

    $fingerprint = Get-TrackingConversationFingerprint -Target $Target -Url $shownUrl
    if (-not [string]::IsNullOrWhiteSpace($ExpectedFingerprint) -and $fingerprint -ne $ExpectedFingerprint) {
        throw (New-RelayFailure 'RLY424' "the open tab now shows a different conversation than this request is bound to; refusing to collect from it (rebind explicitly if the operator moved the request on purpose)")
    }

    return [pscustomobject]@{
        pageId      = $pageIdNow
        url         = $shownUrl
        worktreeId  = [string](Get-RelayField $shown 'worktreeId')
        fingerprint = $fingerprint
        rebound     = $rebound
    }
}

function Test-TrackingCompletion {
    <#
      Decides whether the collected answers already contain this request's final
      answer.

      Completion needs the marker exactly once, as the last line, in the last
      answer that carries it; plus either a trustworthy page completion signal
      (complete=true and not streaming) or the same read repeated settleTicks
      times unchanged. A page that offers no signal at all is not guessed at:
      the quiescence rule is used and the record carries hasSignal=false so the
      report can say so.
    #>
    param(
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)]$Model,
        [Parameter(Mandatory)][string]$Marker,
        [int]$SettleTicks = 1,
        [int]$AnchorTurnIndex = -1
    )
    $candidates = @(@($Model.answers) | Where-Object { $_ -and ([string]$_).Contains($Marker) })
    if ($candidates.Count -eq 0) {
        return [pscustomobject]@{ complete = $false; reason = 'no_marker_answer'; text = ''; hash = ''; markerCount = 0; seeded = $false; segmentCount = 0; segmentHashes = @() }
    }
    $distinct = @($candidates | ForEach-Object { Get-TrackingTextHash ([string]$_) } | Sort-Object -Unique)
    $candidate = [string]$candidates[$candidates.Count - 1]
    $report = Get-TrackingMarkerReport -Text $candidate -Marker $Marker
    $hash = Get-TrackingTextHash $candidate

    # One reply, several bubbles. A page that renders an answer as several
    # distinct assistant messages (not paragraphs inside one bubble) puts the
    # completion marker on the last of them, and the reply a reader sees is all
    # of them in order. Only an explicit answerTurns list can join them safely:
    # without it every bubble stays its own candidate and the last one wins,
    # exactly as before.
    $segmentIndexes = @()
    $answerTurns = @(Get-RelayField $Model 'answerTurns')
    if ($AnchorTurnIndex -ge 0 -and $answerTurns.Count -eq @($Model.answers).Count) {
        for ($i = 0; $i -lt $answerTurns.Count; $i++) {
            $turn = $answerTurns[$i]
            if ($null -eq $turn) { continue }
            if ([int]$turn -ge $AnchorTurnIndex) { $segmentIndexes += $i }
        }
        if ($segmentIndexes.Count -eq 0) { $segmentIndexes = @() }
    }
    $segments = @()
    if ($segmentIndexes.Count -gt 0) {
        foreach ($i in $segmentIndexes) {
            $text = [string]@($Model.answers)[$i]
            if ([string]::IsNullOrWhiteSpace($text)) { continue }
            $segments += (Remove-TrackingMarker -Text $text -Marker $Marker)
        }
    }
    if ($segments.Count -eq 0) { $segments = @($candidate) }

    $previousHash = [string](Get-TrackedPath $Record 'collect.candidateHash')
    $seen = [int](Get-TrackedPath $Record 'collect.seenTicks')
    if ($hash -eq $previousHash) { $seen = $seen + 1 } else { $seen = 1 }

    $result = [pscustomobject]@{
        complete      = $false
        reason        = ''
        text          = ((Remove-TrackingMarker -Text $candidate -Marker $Marker))
        hash          = $hash
        markerCount   = $report.count
        seeded        = $true
        seenTicks     = $seen
        segmentCount  = $segments.Count
        segmentHashes = @($segments | ForEach-Object { Get-TrackingTextHash $_ })
    }
    if ($segmentIndexes.Count -gt 0 -and $segments.Count -gt 0) {
        $result.text = ($segments -join "`n`n").Trim()
    }

    if ($distinct.Count -gt 1) { $result.reason = 'several_answers_carry_the_marker'; return $result }
    if ($report.count -gt 1) { $result.reason = 'marker_appears_more_than_once'; return $result }
    if ($report.count -lt 1) { $result.reason = 'marker_is_not_standalone'; return $result }
    if (-not $report.isFinal) { $result.reason = 'marker_is_not_the_last_line'; return $result }
    if ($null -ne $Model.streaming -and $Model.streaming) { $result.reason = 'page_reports_streaming'; return $result }
    if ($null -ne $Model.complete -and -not $Model.complete) { $result.reason = 'page_reports_incomplete'; return $result }
    # The page's own pairing says the newest turn has produced nothing yet, so an
    # older answer's completion signal is evidence about the wrong turn.
    if ((Get-RelayField $Model 'pendingTurn') -eq $true) { $result.reason = 'page_reports_pending_turn'; return $result }

    $signalComplete = ($null -ne $Model.complete -and $Model.complete)
    if ($signalComplete -or $seen -gt $SettleTicks) {
        $result.complete = $true
        $result.reason = if ($signalComplete) { 'page_signal_and_marker' } else { 'marker_and_quiescence' }
        return $result
    }
    $result.reason = 'waiting_for_stability'
    return $result
}

function Test-TrackingNativeSummary {
    <#
      Decides whether our own turn has a structurally complete native summary.

      This is the narrow alternative to the marker, for a page whose own
      assistant refuses to echo a marker but does render a summary card of its
      own after the answer. It counts only when every one of these holds:

        - exactly one card belongs to our turn (the recorded anchor index);
        - the card has exactly the sections this request expects, in order;
        - every section has exactly the expected number of items, none of them
          blank (so a heading-only or half-rendered card is not complete);
        - the page either reports its own completion signal, or the same card
          has been read unchanged for `settleTicks` extra reads.

      What it deliberately does not accept: a short "done" bubble with no card, a
      card that belongs to an earlier turn (stale), two cards for one turn
      (ambiguous), or any page that merely stopped talking.
    #>
    param(
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)]$Model,
        [Parameter(Mandatory)][int]$AnchorTurnIndex,
        [int[]]$ExpectedLists = @(),
        [int]$SettleTicks = 1
    )
    $cards = @(@(Get-RelayField $Model 'summaryCards') | Where-Object { $null -ne $_ -and [int](Get-RelayField $_ 'turn') -eq $AnchorTurnIndex })
    $result = [pscustomobject]@{
        complete      = $false
        reason        = ''
        text          = ''
        hash          = ''
        seeded        = $false
        seenTicks     = 0
        segmentCount  = 0
        segmentHashes = @()
        cardCount     = $cards.Count
        listCounts    = @()
    }
    if ($cards.Count -eq 0) { $result.reason = 'no_summary_card'; return $result }
    if ($cards.Count -gt 1) { $result.reason = 'several_summary_cards'; return $result }

    # What the card actually contains. A page that reports its content as
    # `blocks` says more — headings and each list's own `<ol>`/`<ul>` semantics —
    # and its list blocks are what cardinality is validated against. A page that
    # can only report bare `lists` keeps the older behaviour exactly.
    $card = $cards[0]
    $blocks = @(Get-RelayField $card 'blocks')
    $lists = @(Get-RelayField $card 'lists')
    if ($blocks.Count -gt 0) {
        $lists = @(@($blocks) | Where-Object { [string](Get-RelayField $_ 'kind') -eq 'list' } | ForEach-Object { , @(Get-RelayField $_ 'items') })
    }
    $result.listCounts = @($lists | ForEach-Object { @($_).Count })
    if ($ExpectedLists.Count -eq 0) { $result.reason = 'no_expected_summary_shape'; return $result }
    if ($lists.Count -ne $ExpectedLists.Count) { $result.reason = 'summary_section_count_mismatch'; return $result }
    for ($i = 0; $i -lt $lists.Count; $i++) {
        $items = @($lists[$i])
        if ($items.Count -ne $ExpectedLists[$i]) { $result.reason = 'summary_item_count_mismatch'; return $result }
        foreach ($item in $items) {
            if ([string]::IsNullOrWhiteSpace([string]$item)) { $result.reason = 'summary_item_empty'; return $result }
        }
    }

    # What a reader sees for this turn: the assistant bubbles of the turn, then
    # each section of the card with its items on their own lines and a blank line
    # between sections. Boundaries are kept; nothing is re-ordered or trimmed away.
    $parts = New-Object System.Collections.Generic.List[string]
    $answers = @(Get-RelayField $Model 'answers')
    $answerTurns = @(Get-RelayField $Model 'answerTurns')
    if ($answerTurns.Count -eq $answers.Count) {
        for ($i = 0; $i -lt $answers.Count; $i++) {
            if ($null -eq $answerTurns[$i]) { continue }
            if ([int]$answerTurns[$i] -ne $AnchorTurnIndex) { continue }
            $text = [string]$answers[$i]
            if (-not [string]::IsNullOrWhiteSpace($text)) { $parts.Add($text.Trim()) }
        }
    }
    if ($blocks.Count -gt 0) {
        # Headings stay, and an ordered list keeps the numbers a reader sees. The
        # numbers come from the DOM where it gives them (`<ol start>`, `<li value>`)
        # and from the list's own order otherwise; a list that already numbers its
        # own items is left alone rather than numbered twice, and an unordered or
        # unmarked list gets no numbers at all. Nothing is invented.
        foreach ($block in $blocks) {
            if ([string](Get-RelayField $block 'kind') -eq 'text') {
                $text = [string](Get-RelayField $block 'text')
                if (-not [string]::IsNullOrWhiteSpace($text)) { $parts.Add($text.Trim()) }
                continue
            }
            $items = @(Get-RelayField $block 'items')
            $values = @(Get-RelayField $block 'values')
            $ordered = [bool](Get-RelayField $block 'ordered')
            $numbered = [bool](Get-RelayField $block 'numbered')
            $start = [int](Get-RelayField $block 'start')
            if ($start -le 0) { $start = 1 }
            $lines = New-Object System.Collections.Generic.List[string]
            # HTML list semantics, not a guessed index: an explicit <li value>
            # wins, and the next item continues from it; otherwise an ordered list
            # numbers from its <ol start>. A list whose items already carry their
            # own numbers, or one that is not ordered at all, gets no numbers.
            $sequence = ($ordered -and -not $numbered)
            $next = $start
            for ($i = 0; $i -lt $items.Count; $i++) {
                $item = ([string]$items[$i]).Trim()
                if ($item -eq '') { continue }
                $index = $null
                if ($values.Count -eq $items.Count -and $null -ne $values[$i]) { $index = [int]$values[$i] }
                elseif ($sequence) { $index = $next }
                if ($null -ne $index) {
                    $next = $index + 1
                    $lines.Add(("{0}. {1}" -f $index, $item))
                }
                else { $lines.Add($item) }
            }
            if ($lines.Count -gt 0) { $parts.Add(($lines -join "`n")) }
        }
    }
    else {
        foreach ($list in $lists) {
            $lines = @(@($list) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' })
            if ($lines.Count -gt 0) { $parts.Add(($lines -join "`n")) }
        }
    }
    $text = ($parts -join "`n`n").Trim()
    $hash = Get-TrackingTextHash $text
    $previousHash = [string](Get-TrackedPath $Record 'collect.candidateHash')
    $seen = [int](Get-TrackedPath $Record 'collect.seenTicks')
    if ($hash -eq $previousHash) { $seen = $seen + 1 } else { $seen = 1 }
    $result.hash = $hash
    $result.seenTicks = $seen
    $result.text = $text
    $result.seeded = $true

    if ($null -ne (Get-RelayField $Model 'streaming') -and [bool](Get-RelayField $Model 'streaming')) { $result.reason = 'page_reports_streaming'; return $result }
    $signal = Get-RelayField $Model 'complete'
    if ($null -ne $signal -and -not [bool]$signal) { $result.reason = 'page_reports_incomplete'; return $result }
    if (($null -ne $signal -and [bool]$signal) -or $seen -gt $SettleTicks) {
        $result.complete = $true
        $result.reason = if ($null -ne $signal -and [bool]$signal) { 'native_summary_and_page_signal' } else { 'native_summary_and_quiescence' }
        return $result
    }
    $result.reason = 'waiting_for_stability'
    return $result
}

function New-TrackingDeliveryPlan {
    <#
      Where the answer goes back to, from the origin recorded when the request
      was made. `orchestration` and `bot-thread` are machine-verifiable: the
      reply call returns a receipt.

      Any other origin has no reply call this trial can make and confirm. With
      the default silent tick (`resultsTo` = none) the answer is kept in the
      local answer file and reported by `-Mode status`; only an explicit
      `resultsTo` of `chat` routes it through the automation run's own final
      message, which no script can confirm. Either way it is reported as
      unverified instead of claimed.
    #>
    param([Parameter(Mandatory)]$Record, [string]$ResultsTo = 'none')
    $kind = [string](Get-TrackedPath $Record 'origin.kind')
    switch ($kind) {
        'orchestration' {
            $messageId = [string](Get-TrackedPath $Record 'origin.messageId')
            if ([string]::IsNullOrWhiteSpace($messageId)) {
                throw (New-RelayFailure 'RLY030' 'source orchestration needs the original message id so the answer returns to its requester')
            }
            $argv = @('orchestration', 'reply', '--id', $messageId, '--body-file', '<ANSWER_FILE>')
            $from = [string](Get-TrackedPath $Record 'origin.from')
            if (-not [string]::IsNullOrWhiteSpace($from)) { $argv += @('--from', $from) }
            return [pscustomobject]@{ kind = $kind; method = 'orchestration reply'; verifiable = $true; argvTemplate = $argv }
        }
        'bot-thread' {
            return [pscustomobject]@{ kind = $kind; method = 'bot reply'; verifiable = $true; argvTemplate = @('bot', 'reply', '--text-file', '<ANSWER_FILE>') }
        }
        'chat' {
            $method = if ($ResultsTo -eq 'chat') { 'automation run final message (unverified)' } else { 'local answer file only: the tick is silent, so nothing is posted to the chat' }
            return [pscustomobject]@{ kind = $kind; method = $method; verifiable = $false; argvTemplate = @() }
        }
        default {
            return [pscustomobject]@{ kind = 'stdout'; method = 'local answer file only: the caller reads it, nothing is posted'; verifiable = $false; argvTemplate = @() }
        }
    }
}

function Format-TrackedCommandArg {
    <#
      One argument of a command line that a shell will parse later.

      A bare token is left alone; anything with a space or a shell-significant
      character is wrapped in double quotes, which is what both cmd and
      PowerShell accept for a path. A value that itself contains a double quote
      cannot be embedded safely, so it is refused instead of being mangled into
      something that looks right and runs somewhere else.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    if ($Value.Contains('"')) {
        throw (New-RelayFailure 'RLY443' "a command-line value contains a double quote and cannot be embedded safely: $Value")
    }
    if ($Value -match '^[A-Za-z0-9._:/\\-]+$') { return $Value }
    return '"' + $Value + '"'
}

function Get-TrackingEntryCommand {
    <#
      The command line one scheduled run executes: the real entry point, called
      with the parameters the real entry point has.

      `Relay-Tracked.ps1` takes one `-Mode` and separate flags; there is no
      `-Precheck` and no `-Tick` parameter. Both strings below are built here and
      nowhere else, and the test suite binds them back against the entry point so
      a rename of either side cannot pass unnoticed.

      The store path is passed explicitly: the run happens in a fresh
      conversation, so nothing about its working directory or environment may
      decide where the request state lives.
    #>
    param(
        [Parameter(Mandatory)][string]$Script,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$StorePath,
        [Parameter(Mandatory)][string]$RequestId,
        [Parameter(Mandatory)][ValidateSet('precheck', 'tick')][string]$Mode,
        [switch]$Execute,
        [switch]$Json
    )
    $parts = @(
        'pwsh', '-NoProfile', '-File', (Format-TrackedCommandArg $Script),
        '-ConfigPath', (Format-TrackedCommandArg $ConfigPath),
        '-StorePath', (Format-TrackedCommandArg $StorePath),
        '-Mode', $Mode,
        '-RequestId', (Format-TrackedCommandArg $RequestId)
    )
    if ($Execute) { $parts += '-Execute' }
    if ($Json) { $parts += '-Json' }
    return ($parts -join ' ')
}

function Get-TrackingPrecheckCommand {
    param(
        [Parameter(Mandatory)][string]$Script,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$RequestId,
        [Parameter(Mandatory)][string]$StorePath
    )
    return (Get-TrackingEntryCommand -Script $Script -ConfigPath $ConfigPath -StorePath $StorePath -RequestId $RequestId -Mode 'precheck')
}

function Get-TrackingAutomationPlan {
    <#
      The exact argv for the one temporary automation this request gets: a
      scheduled run, every minute by default, that executes exactly one tick.

      The tick runs in a fresh conversation and posts nothing (`--runs-in new`
      plus `--results-to none`, the pair confirmed on a real Orca). That is
      deliberate: a one-minute run that reported into a chat would fill it, and
      the answer is handed back by the reply call to the original message, not
      by whatever the scheduled run says. The run's only jobs are the tick, the
      evidence in the local store, and taking its own automation away.

      Nothing is created here; the caller has to ask for it, and nothing in the
      trial uses a permanent scheduler.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)][string]$Script,
        [string]$StorePath
    )
    $bot = [string](Get-RelayField $Config 'bot')
    if ([string]::IsNullOrWhiteSpace($bot)) {
        throw (New-RelayFailure 'RLY440' 'the trial needs tracking.bot: the Orca bot name the temporary automation runs as')
    }
    $requestId = [string](Get-RelayField $Record 'id')
    $configPath = [string](Get-RelayField $Config 'path')
    $storePath = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $Config } else { [System.IO.Path]::GetFullPath($StorePath) }
    $precheck = Get-TrackingEntryCommand -Script $Script -ConfigPath $configPath -StorePath $storePath `
        -RequestId $requestId -Mode 'precheck'

    $tick = [string](Get-RelayField $Config 'tickCommand')
    if ([string]::IsNullOrWhiteSpace($tick)) {
        $tick = Get-TrackingEntryCommand -Script $Script -ConfigPath $configPath -StorePath $storePath `
            -RequestId $requestId -Mode 'tick' -Execute -Json
    }
    else {
        $tick = $tick.Replace('{id}', $requestId).Replace('{config}', $configPath).Replace('{script}', $Script).Replace('{store}', $storePath)
    }

    # No spaces: the name is what the trial matches on when the create reply
    # carries no readable id, and it is the only part of this argv a human might
    # retype by hand.
    $name = 'relay-' + $requestId
    $runsIn = [string](Get-RelayField $Config 'runsIn')
    if ([string]::IsNullOrWhiteSpace($runsIn)) { $runsIn = 'new' }
    $resultsTo = [string](Get-RelayField $Config 'resultsTo')
    if ([string]::IsNullOrWhiteSpace($resultsTo)) { $resultsTo = 'none' }
    $promptText = ("Run exactly this one relay tick, and do nothing else: {0} . Do not type into any page, do not resend, and do not create or remove any automation yourself beyond what that command does." -f $tick)
    $createParts = @(
        'automations', 'create',
        '--bot', $bot,
        '--name', $name,
        '--trigger', [string](Get-RelayField $Config 'schedule'),
        '--precheck', $precheck,
        '--precheck-timeout', '60',
        '--prompt', $promptText
    )
    $createParts += @('--runs-in', $runsIn, '--results-to', $resultsTo, '--json')

    return [pscustomobject]@{
        name     = $name
        schedule = [string](Get-RelayField $Config 'schedule')
        runsIn   = $runsIn
        resultsTo = $resultsTo
        storePath = $storePath
        precheck = $precheck
        tick     = $tick
        prompt   = $promptText
        create   = $createParts
        remove   = @('automations', 'remove', '<AUTOMATION_ID>', '--json')
        list     = @('automations', 'list', '--json')
    }
}

function Read-TrackingAutomationId {
    <#
      Reads the new automation's id from whatever shape Orca returned. The
      listing envelope is known to carry `result.automations[].id`; the create
      envelope is not, so a few plausible shapes are probed rather than guessed
      once.
    #>
    param($Result)
    foreach ($path in @('automation.id', 'automationId', 'id', 'automation.automationId')) {
        $value = Get-TrackedPath $Result $path
        if (-not [string]::IsNullOrWhiteSpace([string]$value)) { return [string]$value }
    }
    $listed = @(Get-RelayField $Result 'automations')
    if ($listed.Count -ge 1) {
        $value = [string](Get-RelayField $listed[0] 'id')
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $value }
    }
    $items = @(Get-RelayField $Result 'items')
    if ($items.Count -ge 1) {
        $value = [string](Get-RelayField $items[0] 'automationId')
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $value }
    }
    return ''
}

function Invoke-TrackingAutomationCreate {
    <#
      Creates the temporary automation from a plan, then confirms it is really
      listed.

      The create envelope's exact shape is the one thing about this step that was
      not verified at runtime. The listing, by contrast, was: it returns
      `result.automations[].{id,name}`, and a real bot run has removed its own
      automation by an id it took from a listing. So when no id can be read out
      of the create reply, the trial looks the automation up by the unique name
      it owns instead of guessing. Only when that fails too — nothing named it,
      or several automations carry it — does it stop loudly, because an
      automation that exists without a recorded id can never be removed here.
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][scriptblock]$Orca)
    $raw = Invoke-RelayOrca -Orca $Orca -Argv $Plan.create
    $result = ConvertFrom-RelayEnvelope -Json $raw -What 'orca automations create'
    $id = Read-TrackingAutomationId -Result $result
    $viaName = $false
    if ([string]::IsNullOrWhiteSpace($id)) {
        $probeRaw = Invoke-RelayOrca -Orca $Orca -Argv $Plan.list
        $probe = ConvertFrom-RelayEnvelope -Json $probeRaw -What 'orca automations list'
        $named = @(@(Get-RelayField $probe 'automations') | Where-Object { [string](Get-RelayField $_ 'name') -eq [string]$Plan.name })
        if ($named.Count -eq 1) {
            $id = [string](Get-RelayField $named[0] 'id')
            $viaName = $true
        }
        elseif ($named.Count -gt 1) {
            throw (New-RelayFailure 'RLY442' ("the temporary automation was created without a readable id and {0} automations now carry the name '{1}'; remove the extra ones by hand before continuing" -f $named.Count, $Plan.name))
        }
        else {
            throw (New-RelayFailure 'RLY442' 'the temporary automation was created but neither its id nor an automation named for this request could be found; remove it by hand from orca automations list before continuing')
        }
    }
    $listRaw = Invoke-RelayOrca -Orca $Orca -Argv $Plan.list
    $listed = ConvertFrom-RelayEnvelope -Json $listRaw -What 'orca automations list'
    $found = @(@(Get-RelayField $listed 'automations') | Where-Object { [string](Get-RelayField $_ 'id') -eq $id })
    return [pscustomobject]@{ id = $id; confirmed = ($found.Count -eq 1); viaName = $viaName; listed = $listed }
}

function Remove-TrackingAutomation {
    <#
      Removes the temporary automation and confirms it is gone from the listing.
      Called only after a confirmed handback, or at the documented deadline; an
      unconfirmed removal stays recorded so the next tick retries housekeeping.
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Record, [Parameter(Mandatory)][scriptblock]$Orca)
    $id = [string](Get-TrackedPath $Record 'automation.id')
    if ([string]::IsNullOrWhiteSpace($id)) {
        return [pscustomobject]@{ removed = $false; confirmed = $false; note = 'no automation id recorded for this request' }
    }
    $raw = Invoke-RelayOrca -Orca $Orca -Argv @('automations', 'remove', $id, '--json')
    [void](ConvertFrom-RelayEnvelope -Json $raw -What 'orca automations remove')
    $listRaw = Invoke-RelayOrca -Orca $Orca -Argv @('automations', 'list', '--json')
    $listed = ConvertFrom-RelayEnvelope -Json $listRaw -What 'orca automations list'
    $still = @(@(Get-RelayField $listed 'automations') | Where-Object { [string](Get-RelayField $_ 'id') -eq $id })
    return [pscustomobject]@{
        removed   = $true
        confirmed = ($still.Count -eq 0)
        note      = if ($still.Count -eq 0) { 'removed and confirmed absent from orca automations list' } else { 'remove returned ok but the automation is still listed' }
    }
}

function Start-TrackedRequest {
    <#
      Dispatches one tracked request: resolve, fingerprint, refuse a second live
      request in the same conversation, append the marker, send exactly once,
      then confirm the exact user turn by finding the marker in the page's own
      record of it.

      Without -Send nothing is typed: the store is left with a `planned` record
      and the caller gets the marker, the prompt and the automation plan.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Body,
        [string]$Destination,
        [ValidateSet('orchestration', 'bot-thread', 'chat', 'stdout')][string]$Source = 'stdout',
        [string]$MessageId,
        [string]$From,
        [string]$ChatId,
        [string]$StorePath,
        [switch]$Send,
        [datetime]$Now = (Get-Date),
        [scriptblock]$Orca,
        [scriptblock]$Sleep = { param($ms) Start-Sleep -Milliseconds $ms },
        [int]$ConfirmMs = 15000,
        [int]$ConfirmPollMs = 1000,
        # How many reads of the composer may be spent proving it is empty again,
        # and how long to wait between them. A page that clears its box a beat
        # after the submit is not a refusal; a page that keeps the text is.
        [int]$ComposerVerifyPolls = 4,
        [int]$ComposerVerifyPollMs = 400,
        [string]$RequestId,
        [byte[]]$MarkerBytes
    )
    if ([string]::IsNullOrWhiteSpace($Body)) {
        throw (New-RelayFailure 'RLY100' 'the message body is empty; nothing to forward')
    }
    if ($null -eq $Orca) { $Orca = ${function:Invoke-OrcaCommand} }

    $target = Resolve-RelayTarget -Config $Config -Destination $Destination
    if ($Source -eq 'orchestration' -and [string]::IsNullOrWhiteSpace($MessageId)) {
        throw (New-RelayFailure 'RLY030' 'source orchestration needs the original message id (--message-id) so the answer returns to its requester')
    }

    # Which completion this destination uses decides what is typed and how the
    # send is proven. `native-summary` appends nothing at all and proves the send
    # by finding one newly appeared turn whose text is this question, measured
    # against a baseline taken before the send, so an identical question that
    # already existed in the conversation can never be mistaken for ours.
    $observeNode = Get-RelayField $target 'observe'
    $completionMode = [string](Get-RelayField $observeNode 'completion')
    if ([string]::IsNullOrWhiteSpace($completionMode)) { $completionMode = 'marker' }
    $expectedLists = @(Get-RelayField $observeNode 'expectedLists' | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })

    $storePathResolved = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $Config } else { [System.IO.Path]::GetFullPath($StorePath) }
    $storeLock = Enter-TrackingStoreLock -StorePath $storePathResolved
    try {
    $store = Read-TrackingStore -Path $storePathResolved

    $binding = Resolve-TrackingTab -Config $Config -Target $target -Orca $Orca
    $outstanding = @(Find-TrackingOutstanding -Store $store -Fingerprint $binding.fingerprint)
    if ($outstanding.Count -gt 0) {
        $first = $outstanding[0]
        throw (New-RelayFailure 'RLY421' ("this conversation already has an outstanding tracked request ({0}, state {1}); finish or abandon it before sending another, so replies cannot be mixed up" -f [string](Get-RelayField $first 'id'), [string](Get-RelayField $first 'state')))
    }

    $isNativeSummary = ($completionMode -eq 'native-summary')
    $marker = if ($isNativeSummary) { '' } else { New-TrackingMarker -Prefix ([string](Get-RelayField $Config 'markerPrefix')) -Bytes $MarkerBytes }
    $prompt = if ($isNativeSummary) {
        New-TrackedPrompt -Body $Body -Marker '' -NoInstruction
    }
    else {
        New-TrackedPrompt -Body $Body -Marker $marker -Instruction ([string](Get-RelayField $Config 'instruction'))
    }

    # Baseline identity for the native path: how many user turns exist right now,
    # read before anything is typed.
    $baselineTurnCount = -1
    $baselineLastTurnHash = ''
    if ($isNativeSummary) {
        $preRead = [string](Get-RelayField $observeNode 'readExpression')
        $preModel = Read-TrackingPageModel -Orca $Orca -PageId $binding.pageId -ReadExpression $preRead
        $preTurns = @($preModel.turns)
        $baselineTurnCount = $preTurns.Count
        if ($baselineTurnCount -gt 0) { $baselineLastTurnHash = Get-TrackingTextHash ([string]$preTurns[$baselineTurnCount - 1]) }
    }
    $id = if ([string]::IsNullOrWhiteSpace($RequestId)) { 'req-' + [guid]::NewGuid().ToString('n').Substring(0, 20) } else { $RequestId }

    $promptDir = Join-Path $storePathResolved 'prompts'
    if (-not (Test-Path -LiteralPath $promptDir)) { New-Item -ItemType Directory -Path $promptDir -Force | Out-Null }
    $promptPath = Join-Path $promptDir "$id.txt"
    [System.IO.File]::WriteAllText($promptPath, $prompt, [System.Text.UTF8Encoding]::new($false))

    $origin = [pscustomobject]@{ kind = $Source; messageId = $MessageId; from = $From; chatId = $ChatId }
    $record = New-TrackingRecord -Config $Config -Target $target -RequestId $id -Fingerprint $binding.fingerprint `
        -Marker $marker -PromptPath $promptPath -Body $Body -PageId $binding.pageId `
        -Origin $origin -DeadlineMs ([int](Get-RelayField $Config 'deadlineMs')) `
        -LateGraceMs ([int](Get-RelayField $Config 'lateGraceMs')) -Now $Now `
        -CompletionMode $completionMode -ExpectedLists $expectedLists -BaselineTurnCount $baselineTurnCount `
        -BaselineLastTurnHash $baselineLastTurnHash
    Add-TrackingEvent -Record $record -Code 'planned' -Detail ("destination {0}, conversation bound" -f [string](Get-RelayField $target 'name')) -Now $Now

    $storeRequests = @(Get-RelayField $store 'requests')
    Set-TrackedPath -Record $store -Path 'requests' -Value @($storeRequests + $record)
    Save-TrackingStore -Path $storePathResolved -Store $store

    $plan = [ordered]@{
        requestId      = $id
        marker         = $marker
        promptPath     = $promptPath
        destination    = [string](Get-RelayField $target 'name')
        pageId         = $binding.pageId
        url            = $binding.url
        fingerprint    = $binding.fingerprint
        state          = 'planned'
        sendConfirmed  = $false
        sendStatus     = 'not_sent'
        automationPlan = $null
        delivery       = $null
        note           = 'nothing was typed into any page (no -Send)'
    }

    if (-not $Send) {
        $plan.delivery = New-TrackingDeliveryPlan -Record $record -ResultsTo ([string](Get-RelayField $Config 'resultsTo'))
        return [pscustomobject]$plan
    }

    # Durable intent before the page is touched: a crash from here on is
    # recoverable as "sending", never as "nothing happened".
    Set-TrackingState -Record $record -State 'sending' -Detail 'fill and submit attempted once' -Now $Now
    Set-TrackedPath -Record $record -Path 'send.attempts' -Value 1
    Set-TrackedPath -Record $record -Path 'send.attemptedAt' -Value $Now.ToString('o')
    Save-TrackingStore -Path $storePathResolved -Store $store

    $composerRef = $null
    # A destination may pin its message box by an exact DOM selector instead of
    # by role and name: one signed-in page renders the composer as a bare
    # contenteditable div with no accessible role or name, so no snapshot ref
    # can match it and `fill --element <selector>` is the only honest handle.
    $composerSelector = [string](Get-RelayField $target 'composerSelector')
    if (-not [string]::IsNullOrWhiteSpace($composerSelector)) {
        $composerRef = $composerSelector
    }
    else {
        $snapRaw = Invoke-RelayOrca -Orca $Orca -Argv @('snapshot', '--page', $binding.pageId, '--interactive', '--compact', '--json')
        $snapshot = ConvertFrom-RelayEnvelope -Json $snapRaw -What 'orca snapshot'
        $refs = Get-RelayField $snapshot 'refs'
        if ($null -eq $refs) { throw (New-RelayFailure 'RLY023' 'the snapshot contained no element refs') }
        $composer = Select-ComposerRef -Refs $refs `
            -RoleRegex ([string](Get-RelayField $target 'composerRole')) `
            -NameRegex ([string](Get-RelayField $target 'composerName')) `
            -Index (Get-RelayField $target 'composerIndex')
        $composerRef = "@$($composer.ref)"
    }

    $sendKey = [string](Get-RelayField $target 'sendKey')
    $sendRef = [string](Get-RelayField $target 'sendRef')
    $sendSelector = [string](Get-RelayField $target 'sendSelector')
    $submitArgv = if (-not [string]::IsNullOrWhiteSpace($sendSelector)) {
        @('click', '--page', $binding.pageId, '--element', $sendSelector)
    }
    elseif (-not [string]::IsNullOrWhiteSpace($sendRef)) {
        @('click', '--page', $binding.pageId, '--element', $sendRef)
    }
    else {
        @('keypress', '--page', $binding.pageId, '--key', $sendKey)
    }

    [void](Invoke-RelayOrca -Orca $Orca -Argv @('fill', '--page', $binding.pageId, '--element', $composerRef, '--value-stdin') -Stdin $prompt)
    [void](Invoke-RelayOrca -Orca $Orca -Argv $submitArgv)

    # An empty composer is the proof that the submit landed, but a page may clear
    # it a beat after the key press: one read would call that a refusal and close
    # a request whose question is on the page. So it is a short poll. Nothing is
    # ever submitted twice here - the poll reads, it never fills or presses.
    $remaining = ''
    for ($verifyAttempt = 0; $verifyAttempt -lt $ComposerVerifyPolls; $verifyAttempt++) {
        $verifyRaw = Invoke-RelayOrca -Orca $Orca -Argv @('get', '--what', 'value', '--page', $binding.pageId, '--element', $composerRef, '--json')
        $remaining = [string](Get-RelayField (ConvertFrom-RelayEnvelope -Json $verifyRaw -What 'orca get value') 'value')
        if ([string]::IsNullOrWhiteSpace($remaining)) { break }
        if ($verifyAttempt -lt ($ComposerVerifyPolls - 1)) { & $Sleep $ComposerVerifyPollMs }
    }
    if (-not [string]::IsNullOrWhiteSpace($remaining)) {
        Set-TrackedPath -Record $record -Path 'send.detail' -Value 'composer still held text after submit'
        Set-TrackedPath -Record $record -Path 'send.outcome' -Value 'unconfirmed_composer'
        Add-TrackingEvent -Record $record -Code 'send_unconfirmed' -Detail 'composer still holds text' -Now $Now
        Save-TrackingStore -Path $storePathResolved -Store $store
        throw (New-RelayFailure 'RLY200' 'the composer still holds text after submit, so the send is unconfirmed; nothing was resent and nothing will be, and the request is reported as uncertain')
    }
    Set-TrackedPath -Record $record -Path 'send.verifiedEmpty' -Value $true

    # Confirm the exact user turn. Two ways to know it is ours:
    #   marker         - the page's own record of our message carries this
    #                    request's marker (the default, unchanged);
    #   native-summary - nothing was appended, so identity comes from the
    #                    baseline: exactly one turn beyond the recorded count
    #                    whose text is this question. An identical question that
    #                    was already in the conversation sits at or below that
    #                    count and can never be picked.
    # Polling covers a page that renders late.
    $model = $null
    $elapsed = 0
    $turnsFound = 0
    $anchor = -1
    $bodyComparable = ConvertTo-TrackingComparableText -Text $Body
    $readExpression = [string](Get-TrackedPath $target 'observe.readExpression')
    while ($true) {
        $model = Read-TrackingPageModel -Orca $Orca -PageId $binding.pageId -ReadExpression $readExpression
        if ($model.sendStatus -ne 'ok') { break }
        $turns = @($model.turns)
        $turnsFound = 0
        $anchor = -1
        if ($isNativeSummary) {
            $nativeAnchor = @(Select-TrackingNativeAnchor -Turns $turns -BaselineTurnCount $baselineTurnCount `
                    -BaselineLastTurnHash $baselineLastTurnHash -BodyComparable $bodyComparable)
            $turnsFound = $nativeAnchor.Count
            if ($turnsFound -gt 0) { $anchor = [int]$nativeAnchor[-1] }
        }
        else {
            for ($i = 0; $i -lt $turns.Count; $i++) {
                if ([string]$turns[$i] -and ([string]$turns[$i]).Contains($marker)) {
                    $turnsFound++
                    $anchor = $i
                }
            }
        }
        if ($turnsFound -gt 0) { break }
        if ($elapsed -ge $ConfirmMs) { break }
        & $Sleep $ConfirmPollMs
        $elapsed += $ConfirmPollMs
    }

    Set-TrackedPath -Record $record -Path 'send.status' -Value $model.sendStatus
    Set-TrackedPath -Record $record -Path 'send.detail' -Value $model.sendDetail

    if ($model.sendStatus -in @('quota_exceeded', 'disabled', 'ambiguous')) {
        Set-TrackedPath -Record $record -Path 'send.outcome' -Value $model.sendStatus
        Set-TrackingState -Record $record -State 'send_rejected' -Detail ("page reported send status '{0}'" -f $model.sendStatus) -Now $Now
        Save-TrackingStore -Path $storePathResolved -Store $store
        throw (New-RelayFailure 'RLY429' ("the page reported send status '{0}'{1}; nothing was resent and no fallback destination was tried" -f $model.sendStatus, $(if ($model.sendDetail) { ": $($model.sendDetail)" } else { '' })))
    }
    if ($turnsFound -eq 0) {
        $notFoundDetail = if ($isNativeSummary) { 'no newly appeared turn carries this question after submit' } else { 'marker turn not found after submit' }
        Set-TrackedPath -Record $record -Path 'send.outcome' -Value 'turn_not_found'
        Set-TrackingState -Record $record -State 'uncertain_dispatch' -Detail $notFoundDetail -Now $Now
        Save-TrackingStore -Path $storePathResolved -Store $store
        throw (New-RelayFailure 'RLY431' 'the sent turn could not be found in the conversation after submit, so the dispatch is uncertain; nothing was resent and no automation is needed yet')
    }
    if ($turnsFound -gt 1) {
        $ambiguousDetail = if ($isNativeSummary) { 'several newly appeared turns carry this exact question' } else { 'marker appears in more than one user turn' }
        Set-TrackedPath -Record $record -Path 'send.outcome' -Value 'turn_ambiguous'
        Set-TrackingState -Record $record -State 'failed' -Detail $ambiguousDetail -Now $Now
        Save-TrackingStore -Path $storePathResolved -Store $store
        throw (New-RelayFailure 'RLY428' 'the marker appears in more than one user turn, so this request cannot be told apart from another; nothing was resent')
    }

    $sentDetail = if ($isNativeSummary) { 'newly appeared question turn confirmed against the baseline' } else { 'marker turn confirmed' }
    Set-TrackedPath -Record $record -Path 'send.outcome' -Value 'accepted'
    Set-TrackingState -Record $record -State 'sent' -Detail $sentDetail -Now $Now
    Set-TrackedPath -Record $record -Path 'anchor.turnIndex' -Value $anchor
    Set-TrackedPath -Record $record -Path 'anchor.turnHash' -Value (Get-TrackingTextHash ([string]$model.turns[$anchor]))
    Set-TrackedPath -Record $record -Path 'anchor.confirmedAt' -Value $Now.ToString('o')
    Set-TrackedPath -Record $record -Path 'collect.hasSignal' -Value $model.hasSignal
    Save-TrackingStore -Path $storePathResolved -Store $store

    $plan.state = 'sent'
    $plan.sendConfirmed = $true
    $plan.sendStatus = 'accepted'
    $plan.note = if ($isNativeSummary) { 'sent once, nothing appended, and the newly appeared question turn was confirmed against the baseline' } else { 'sent once, and the marker turn was confirmed on the page' }
    $plan.delivery = New-TrackingDeliveryPlan -Record $record -ResultsTo ([string](Get-RelayField $Config 'resultsTo'))
    return [pscustomobject]$plan
    }
    finally { Exit-TrackingStoreLock -Lock $storeLock }
}

function New-TrackingStatusNotice {
    <#
      What a requester is told when the page refused to answer.

      It is a status notice, not an answer: it never repeats page text, never
      quotes the question and never pretends the chat said something it did not.
      It carries only the request's own id, the destination's own name, and the
      limit facts the classifier captured (a kind, and - when the page labels them
      - a model and a reset window).

      This is the "return status to the same original request before cleanup"
      half of the quota path: without it, a requester who asked through an
      orchestration message would hear nothing at all, because the answer is
      never going to arrive.
    #>
    param(
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)]$Quota,
        [string]$Destination
    )
    $id = [string](Get-RelayField $Record 'id')
    $where = if ([string]::IsNullOrWhiteSpace($Destination)) { [string](Get-RelayField $Record 'destination') } else { $Destination }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(("Relay status for request {0} on {1}: no answer was produced." -f $id, $where))
    $lines.Add(("The page answered this request's question with an explicit limit instead of an answer ({0})." -f $(if ($Quota.kind) { $Quota.kind } else { 'a limit card' })))
    if ($Quota.model) { $lines.Add(("The page named the model in effect: {0}." -f $Quota.model)) }
    if ($Quota.resetAt) {
        $lines.Add(("It states the limit resets at {0}." -f $Quota.resetAt))
    }
    elseif ($Quota.resetIn) {
        # A relative window in a card is a countdown frozen into the text when the
        # error appeared. Saying "resets in 3 hours" now would be a claim about the
        # present that nobody measured, so it is reported as what the page said.
        $lines.Add(("The card said it resets in {0}; that is the wording at the moment the page refused, not the time remaining now." -f $Quota.resetIn))
    }
    $lines.Add('Nothing was resent, no other destination was tried, and no automated retry is scheduled.')
    $lines.Add('The request is closed. Ask again once the limit has cleared, as a new request.')
    return ($lines -join "`n")
}

function Send-TrackedStatusNotice {
    <#
      Hand a status notice back to this request's own origin, by the same reply
      call an answer would use, and record what happened.

      The notice lives in its own file (`replies/<id>.status.txt`), never in the
      answer file, and the record marks the handback `payload = status`, so
      nothing downstream can read a refusal as an answer. A failed handback is
      recorded as unconfirmed and is never re-sent automatically.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Record,
        [Parameter(Mandatory)]$Quota,
        [Parameter(Mandatory)][scriptblock]$Orca,
        [Parameter(Mandatory)][string]$StorePath,
        [datetime]$Now = (Get-Date),
        [switch]$Execute
    )
    $notice = New-TrackingStatusNotice -Record $Record -Quota $Quota
    $replyDir = Join-Path $StorePath 'replies'
    if (-not (Test-Path -LiteralPath $replyDir)) { New-Item -ItemType Directory -Path $replyDir -Force | Out-Null }
    $path = Join-Path $replyDir ("{0}.status.txt" -f [string](Get-RelayField $Record 'id'))
    [System.IO.File]::WriteAllText($path, $notice, [System.Text.UTF8Encoding]::new($false))
    Set-TrackedPath -Record $Record -Path 'replies.statusPath' -Value $path

    $plan = New-TrackingDeliveryPlan -Record $Record -ResultsTo ([string](Get-RelayField $Config 'resultsTo'))
    Set-TrackedPath -Record $Record -Path 'delivery.payload' -Value 'status'
    Set-TrackedPath -Record $Record -Path 'delivery.method' -Value $plan.method
    Set-TrackedPath -Record $Record -Path 'delivery.verifiable' -Value ([bool]$plan.verifiable)

    $outcome = [pscustomobject]@{
        method     = $plan.method
        delivered  = $false
        uncertain  = $false
        # Whether this origin has a reply call a script can confirm at all. A
        # chat or stdout origin does not: the notice is simply kept in its file,
        # which is exactly what an answer does there too.
        hasChannel = (@($plan.argvTemplate).Count -gt 0)
        note       = ''
    }
    if (@($plan.argvTemplate).Count -eq 0) {
        Set-TrackedPath -Record $Record -Path 'delivery.deliveredAt' -Value $Now.ToString('o')
        $outcome.note = ('the status notice is in the local reply file ({0}); this origin has no machine-confirmable reply call, so nothing was posted' -f $path)
        return $outcome
    }
    if (-not $Execute) {
        $outcome.note = ("the status notice is ready to hand back via {0} (add -Execute to send it)" -f $plan.method)
        return $outcome
    }

    $argv = @($plan.argvTemplate | ForEach-Object { if ($_ -eq '<ANSWER_FILE>') { $path } else { $_ } })
    try {
        $receipt = Invoke-RelayOrca -Orca $Orca -Argv $argv
        Set-TrackedPath -Record $Record -Path 'delivery.attempts' -Value ([int](Get-TrackedPath $Record 'delivery.attempts') + 1)
        Set-TrackedPath -Record $Record -Path 'delivery.receipt' -Value $receipt
        Set-TrackedPath -Record $Record -Path 'delivery.deliveredAt' -Value $Now.ToString('o')
        Set-TrackedPath -Record $Record -Path 'delivery.confirmed' -Value $true
        $outcome.delivered = $true
        $outcome.note = 'the status notice was handed back to the origin, confirmed by the reply receipt'
    }
    catch {
        Set-TrackedPath -Record $Record -Path 'delivery.attempts' -Value ([int](Get-TrackedPath $Record 'delivery.attempts') + 1)
        Set-TrackedPath -Record $Record -Path 'delivery.uncertain' -Value $true
        Add-TrackingEvent -Record $Record -Code 'status_handback_uncertain' -Detail $_.Exception.Message -Now $Now
        $outcome.uncertain = $true
        $outcome.note = ('the status handback failed, so it is unconfirmed; the notice stays at {0} and is never re-sent automatically' -f $path)
    }
    return $outcome
}

function Invoke-TrackingTick {
    <#
      One idempotent scheduling tick for one request (or all of them).

      Reading is always allowed. Delivering the answer and removing the
      temporary automation happen only with -Execute. Repeated ticks converge:
      a delivered request never delivers again, and a terminal request only
      finishes housekeeping.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [string]$RequestId,
        [string]$StorePath,
        [datetime]$Now = (Get-Date),
        [scriptblock]$Orca,
        [switch]$Execute,
        [switch]$Late
    )
    if ($null -eq $Orca) { $Orca = ${function:Invoke-OrcaCommand} }

    $resolvedStore = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $Config } else { [System.IO.Path]::GetFullPath($StorePath) }
    # The whole tick is one read-modify-write of the shared store, so it runs
    # under the store lock: several scheduled runs can arrive at the same minute.
    $storeLock = Enter-TrackingStoreLock -StorePath $resolvedStore
    try {
    $store = Read-TrackingStore -Path $resolvedStore
    $scriptPath = Join-Path $PSScriptRoot 'Relay-Tracked.ps1'
    $settleTicks = [int](Get-RelayField $Config 'settleTicks')

    $targetsToTick = if ([string]::IsNullOrWhiteSpace($RequestId)) {
        @(@(Get-RelayField $store 'requests') | Where-Object { -not [string]::IsNullOrWhiteSpace([string](Get-RelayField $_ 'id')) })
    }
    else {
        @(Get-TrackingRequest -Store $store -RequestId $RequestId)
    }

    $results = New-Object System.Collections.Generic.List[object]
    $saved = $false

    foreach ($record in $targetsToTick) {
        $result = [ordered]@{
            requestId = [string](Get-RelayField $record 'id')
            state     = [string](Get-RelayField $record 'state')
            changed   = $false
            actions   = @()
            delivery  = ''
            answer    = ''
            note      = ''
        }
        $actions = New-Object System.Collections.Generic.List[string]
        $state = [string](Get-RelayField $record 'state')
        # Proof of life first: a scheduled run that reaches this record writes a
        # heartbeat whatever it finds, so "the automation never ran" and "the
        # automation ran and the page said the same thing again" stay
        # distinguishable in -Mode status instead of looking identical.
        $before = Get-TrackingLiveFingerprint -Record $record
        $saved = $true
        # A late recovery read is a deliberate, manual act: it is the only way
        # an answer that arrived after the record was closed can still be handed
        # back. It is counted and logged so the record shows it was manual.
        $lateRecovery = ($Late -and $state -eq 'timed_out')
        $terminal = $script:TrackingTerminalStates -contains $state

        if ($terminal -and -not ($state -eq 'timed_out' -and $Late)) {
            # A quota close can be finished while its status notice is still
            # unconfirmed. The notice is never re-sent (one route per request), so
            # this branch holds the cleanup instead of removing the rule at once:
            # only a confirmed notice or the documented deadline may end it, and
            # the deadline is the explicit safe timeout that does.
            $noticePending = ([string](Get-TrackedPath $record 'delivery.payload') -eq 'status') -and
                [bool](Get-TrackedPath $record 'delivery.uncertain') -and
                -not [bool](Get-TrackedPath $record 'delivery.confirmed')
            if ($noticePending) {
                $holdUntil = ConvertTo-TrackingTime (Get-RelayField $record 'lateGraceUntil')
                Set-TrackedPath -Record $record -Path 'delivery.holdReason' -Value 'awaiting_status_confirmation'
                if ($null -ne $holdUntil) {
                    Set-TrackedPath -Record $record -Path 'delivery.holdUntil' -Value $holdUntil.ToString('o')
                }
                if ($null -ne $holdUntil -and $Now -le $holdUntil) {
                    $actions.Add('hold-until-safe-timeout')
                    $result.note = ("the status notice was not confirmed, so it is not re-sent; the temporary automation and this record are held until {0} (the documented safe timeout)" -f $holdUntil.ToString('o'))
                    $saved = $true
                    [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
                    $result.actions = @($actions.ToArray())
                    $results.Add([pscustomobject]$result)
                    continue
                }
                # The safe timeout is what closes the loop: the notice stays on
                # disk for a human, and the automation is removed now.
                Add-TrackingEvent -Record $record -Code 'status_handback_expired' -Detail 'the status notice was never confirmed and the deadline passed; the notice stays in the local reply file and the automation is removed now' -Now $Now
                $actions.Add('status-handback-expired')
                $saved = $true
            }
            # Housekeeping only: an automation left behind is retried here.
            $removalDone = [bool](Get-TrackedPath $record 'automation.removalConfirmed')
            $automationId = [string](Get-TrackedPath $record 'automation.id')
            if ($automationId -and -not $removalDone) {
                $actions.Add('remove-automation')
                if ($Execute) {
                    try {
                        # Evidence first: removal deletes the run history.
                        Save-TrackingStore -Path $resolvedStore -Store $store
                        $removal = Remove-TrackingAutomation -Config $Config -Record $record -Orca $Orca
                        Set-TrackedPath -Record $record -Path 'automation.removalAttempts' -Value ([int](Get-TrackedPath $record 'automation.removalAttempts') + 1)
                        Set-TrackedPath -Record $record -Path 'automation.removalConfirmed' -Value ([bool]$removal.confirmed)
                        Set-TrackedPath -Record $record -Path 'automation.removedAt' -Value $Now.ToString('o')
                        Add-TrackingEvent -Record $record -Code 'automation_removed' -Detail $removal.note -Now $Now
                        $result.changed = $true
                        $result.note = $removal.note
                        $saved = $true
                    }
                    catch {
                        Add-TrackingEvent -Record $record -Code 'automation_removal_failed' -Detail $_.Exception.Message -Now $Now
                        $result.note = 'automation removal failed; it is retried on the next tick'
                        $saved = $true
                    }
                }
                else {
                    $result.note = 'a temporary automation is still attached to this finished request; run with -Execute to remove it'
                }
            }
            else {
                $result.note = switch ($state) {
                    'delivered' { 'already delivered; nothing to do' }
                    'timed_out' { 'deadline passed with no answer; terminal (use -Late for one documented recovery read)' }
                    default { "$state; terminal, nothing to do" }
                }
            }
            [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
            $result.actions = @($actions.ToArray())
            $results.Add([pscustomobject]$result)
            continue
        }

        # 1. Bind the tab and prove the conversation.
        $target = $null
        try {
            $target = Resolve-RelayTarget -Config $Config -Destination ([string](Get-RelayField $record 'destination'))
        }
        catch {
            $result.note = 'the destination is no longer configured; the request is kept untouched'
            [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
            $result.actions = @($actions.ToArray())
            $results.Add([pscustomobject]$result)
            continue
        }

        $binding = $null
        try {
            $binding = Resolve-TrackingTab -Config $Config -Target $target -Orca $Orca `
                -PageId ([string](Get-RelayField $record 'pageId')) `
                -ExpectedFingerprint ([string](Get-RelayField $record 'conversationFingerprint'))
        }
        catch {
            $message = $_.Exception.Message
            if ($message.StartsWith('RLY424:') -or $message.StartsWith('RLY012:') -or $message.StartsWith('RLY013:') -or $message.StartsWith('RLY010:')) {
                Add-TrackingEvent -Record $record -Code 'binding_unavailable' -Detail $message -Now $Now
                $result.note = 'the bound conversation is not reachable right now; nothing was sent, nothing was delivered, and the request stays ' + $state
                $saved = $true
            }
            else { throw }
            [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
            $result.actions = @($actions.ToArray())
            $results.Add([pscustomobject]$result)
            continue
        }
        if ($binding.rebound) {
            Set-TrackedPath -Record $record -Path 'pageId' -Value $binding.pageId
            Add-TrackingEvent -Record $record -Code 'tab_rebound' -Detail 'the pinned page id was gone; the same conversation was re-bound on another tab' -Now $Now
            $result.changed = $true
            $saved = $true
        }

        # 2. Read the conversation.
        $readExpression = [string](Get-TrackedPath $target 'observe.readExpression')
        $model = Read-TrackingPageModel -Orca $Orca -PageId $binding.pageId -ReadExpression $readExpression
        Set-TrackedPath -Record $record -Path 'collect.hasSignal' -Value $model.hasSignal
        if ($lateRecovery) {
            Set-TrackedPath -Record $record -Path 'collect.lateReads' -Value ([int](Get-TrackedPath $record 'collect.lateReads') + 1)
            Add-TrackingEvent -Record $record -Code 'late_recovery_read' -Detail 'operator ran one documented late recovery read after the deadline' -Now $Now
            $actions.Add('late-recovery-read')
            $saved = $true
        }

        if ($model.sendStatus -in @('quota_exceeded', 'disabled', 'ambiguous')) {
            Set-TrackedPath -Record $record -Path 'send.status' -Value $model.sendStatus
            Set-TrackedPath -Record $record -Path 'send.detail' -Value $model.sendDetail
            Set-TrackedPath -Record $record -Path 'send.outcome' -Value $model.sendStatus
            Set-TrackingState -Record $record -State 'send_rejected' -Detail ("page reported send status '{0}'" -f $model.sendStatus) -Now $Now
            $result.state = 'send_rejected'
            $result.changed = $true
            $result.note = ("the page reported send status '{0}'; no resend and no fallback, and the record keeps that word beside exactly one attempt" -f $model.sendStatus)
            $actions.Add('remove-automation')
            $saved = $true
            [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
            $result.actions = @($actions.ToArray())
            $results.Add([pscustomobject]$result)
            continue
        }

        # 3. Which user turn is ours?
        $marker = [string](Get-RelayField $record 'marker')
        $completionMode = [string](Get-TrackedPath $record 'completionMode')
        if ([string]::IsNullOrWhiteSpace($completionMode)) { $completionMode = 'marker' }
        $expectedLists = @(@(Get-TrackedPath $record 'summaryExpectation') | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
        $turns = @($model.turns)
        $ours = @()
        $anchorHashRecorded = [string](Get-TrackedPath $record 'anchor.turnHash')
        if ($completionMode -eq 'native-summary') {
            # Nothing was appended to the question, so the anchor is positional
            # and hashed: the recorded index, still carrying the same text. When
            # the send was interrupted before that was recorded, the baseline
            # count is the only other identity we have, so a single turn beyond it
            # is accepted there and nowhere else.
            $recorded = [int](Get-TrackedPath $record 'anchor.turnIndex')
            if ($recorded -ge 0 -and $recorded -lt $turns.Count) {
                if ([string]::IsNullOrWhiteSpace($anchorHashRecorded) -or (Get-TrackingTextHash ([string]$turns[$recorded])) -eq $anchorHashRecorded) {
                    $ours = @($recorded)
                }
            }
            elseif ($state -eq 'sending' -or $state -eq 'planned') {
                $baseline = [int](Get-TrackedPath $record 'anchor.baselineTurnCount')
                $baselineLastHash = [string](Get-TrackedPath $record 'anchor.baselineLastTurnHash')
                $bodyComparable = ConvertTo-TrackingComparableText -Text (([System.IO.File]::ReadAllText([string](Get-RelayField $record 'promptFile'))))
                $ours = @(Select-TrackingNativeAnchor -Turns $turns -BaselineTurnCount $baseline `
                        -BaselineLastTurnHash $baselineLastHash -BodyComparable $bodyComparable)
            }
        }
        else {
            for ($i = 0; $i -lt $turns.Count; $i++) {
                if ([string]$turns[$i] -and ([string]$turns[$i]).Contains($marker)) { $ours += $i }
            }
        }

        if ($ours.Count -eq 0) {
            if ($state -eq 'sending' -or $state -eq 'planned') {
                # A crash between the durable "sending" record and the
                # confirmation: the turn is not on the page, so the send is
                # unproven. Never resend; report it and let a human decide.
                $missing = if ($completionMode -eq 'native-summary') { 'the question turn is not on the page' } else { 'the marker turn is not on the page' }
                Set-TrackingState -Record $record -State 'uncertain_dispatch' -Detail ("recovered a send that was never confirmed; " + $missing) -Now $Now
                $result.state = 'uncertain_dispatch'
                $result.note = 'this request was interrupted while sending and its marker turn is not in the conversation, so the dispatch is uncertain; nothing was resent and nothing will be'
            }
            else {
                $goneDetail = if ($completionMode -eq 'native-summary') { 'the question turn this request was anchored to is gone or was edited' } else { 'the marker turn is no longer in the conversation' }
                Set-TrackingState -Record $record -State 'manual_intervention' -Detail $goneDetail -Now $Now
                $result.state = 'manual_intervention'
                $result.note = 'the question with this request''s marker is gone from the conversation (edited or deleted by hand); the answer is not delivered and the request is closed without resending'
            }
            $result.changed = $true
            $actions.Add('remove-automation')
            $saved = $true
            [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
            $result.actions = @($actions.ToArray())
            $results.Add([pscustomobject]$result)
            continue
        }
        if ($ours.Count -gt 1) {
            Set-TrackingState -Record $record -State 'failed' -Detail 'the marker appears in several user turns' -Now $Now
            $result.state = 'failed'
            $result.changed = $true
            $result.note = 'the marker appears in more than one user turn, so this answer cannot be attributed safely; nothing was delivered'
            $actions.Add('remove-automation')
            $saved = $true
            [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
            $result.actions = @($actions.ToArray())
            $results.Add([pscustomobject]$result)
            continue
        }
        $anchorIndex = $ours[0]
        if ($anchorIndex -lt ($turns.Count - 1)) {
            Set-TrackingState -Record $record -State 'superseded' -Detail 'a later user turn appeared after this request''s turn' -Now $Now
            $result.state = 'superseded'
            $result.changed = $true
            $result.note = 'someone wrote in this conversation after this request, so the pending answer is no longer certainly ours; nothing was delivered'
            $actions.Add('remove-automation')
            $saved = $true
            [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
            $result.actions = @($actions.ToArray())
            $results.Add([pscustomobject]$result)
            continue
        }
        if ($state -eq 'sending' -or $state -eq 'planned') {
            Set-TrackingState -Record $record -State 'sent' -Detail 'marker turn found while recovering a request that had not recorded its confirmation' -Now $Now
            $state = 'sent'
            $result.state = 'sent'
            $result.changed = $true
            $saved = $true
        }
        Set-TrackedPath -Record $record -Path 'anchor.turnIndex' -Value $anchorIndex
        Set-TrackedPath -Record $record -Path 'anchor.turnHash' -Value (Get-TrackingTextHash ([string]$turns[$anchorIndex]))

        # 3b. A page that answers our turn with an explicit limit card instead of
        #     an answer. The classifier reads one answer only; this module then
        #     refuses the card unless that answer is the one our turn owns.
        $quotaConfig = Get-RelayField (Get-RelayField $target 'observe') 'quota'
        $quotaResolution = $null
        if ($null -ne $quotaConfig) {
            $quotaSignal = Read-TrackingQuotaSignal -Orca $Orca -PageId $binding.pageId -QuotaConfig $quotaConfig
            $quotaResolution = Resolve-TrackingQuota -Model $model -Signal $quotaSignal -AnchorTurnIndex $anchorIndex
            Set-TrackedPath -Record $record -Path 'quota.present' -Value ([bool]$quotaResolution.present)
            Set-TrackedPath -Record $record -Path 'quota.confirmed' -Value ([bool]$quotaResolution.confirmed)
            Set-TrackedPath -Record $record -Path 'quota.kind' -Value ([string]$quotaResolution.kind)
            Set-TrackedPath -Record $record -Path 'quota.model' -Value ([string]$quotaResolution.model)
            Set-TrackedPath -Record $record -Path 'quota.resetIn' -Value ([string]$quotaResolution.resetIn)
            Set-TrackedPath -Record $record -Path 'quota.resetAt' -Value ([string]$quotaResolution.resetAt)
            Set-TrackedPath -Record $record -Path 'quota.resetBasis' -Value ([string]$quotaResolution.resetBasis)
            Set-TrackedPath -Record $record -Path 'quota.scope' -Value ([string]$quotaResolution.scope)
            $saved = $true
            if ($quotaResolution.present) {
                $quotaSeen = [int](Get-TrackedPath $record 'quota.seenTicks') + 1
                Set-TrackedPath -Record $record -Path 'quota.seenTicks' -Value $quotaSeen
                Set-TrackedPath -Record $record -Path 'quota.at' -Value $Now.ToString('o')
                if ($quotaSeen -eq 1) {
                    Add-TrackingEvent -Record $record -Code 'quota_card_seen' -Detail (("a limit card ({0}) was read in {1}" -f $quotaResolution.kind, $quotaResolution.scope)) -Now $Now
                }
            }
            $quotaAction = [string](Get-RelayField $quotaConfig 'action')
            if ($quotaResolution.present -and $quotaResolution.confirmed -and $quotaAction -eq 'send_rejected') {
                # The page accepted the question and then refused to answer it.
                # Waiting cannot change that, so the request is closed - evidence
                # first, then the requester is told, then the automation goes.
                Set-TrackingState -Record $record -State 'quota_blocked' -Detail (("the page answered this turn with an explicit limit card ({0})" -f $quotaResolution.kind)) -Now $Now
                $result.state = 'quota_blocked'
                $result.changed = $true
                Set-TrackedPath -Record $record -Path 'collect.reason' -Value 'quota_card_in_answer'
                $handback = Send-TrackedStatusNotice -Config $Config -Record $record -Quota $quotaResolution -Orca $Orca -StorePath $resolvedStore -Now $Now -Execute:$Execute
                $result.delivery = $handback.method
                $result.note = $handback.note
                $actions.Add('status-handback')
                $saved = $true
                # Cleanup happens after a confirmed notice, or after the safe
                # timeout recorded below. An unconfirmed handback is not re-sent
                # (one route per request), so the automation is held instead of
                # being removed the moment the call failed: something has to keep
                # the record watched until the deadline decides.
                $settled = [bool]$handback.delivered -or (-not $handback.hasChannel)
                if (-not $Execute) {
                    $actions.Add('remove-automation')
                }
                elseif (-not $settled) {
                    Set-TrackedPath -Record $record -Path 'delivery.holdReason' -Value 'awaiting_status_confirmation'
                    Set-TrackedPath -Record $record -Path 'delivery.holdUntil' -Value ([string](Get-RelayField $record 'lateGraceUntil'))
                    $actions.Add('hold-until-safe-timeout')
                    $result.note = $result.note + '; the notice is unconfirmed, so the temporary automation is held until the documented deadline instead of being removed now'
                }
                else {
                    $automationId = [string](Get-TrackedPath $record 'automation.id')
                    if ($automationId -and -not [bool](Get-TrackedPath $record 'automation.removalConfirmed')) {
                        try {
                            Save-TrackingStore -Path $resolvedStore -Store $store
                            $removal = Remove-TrackingAutomation -Config $Config -Record $record -Orca $Orca
                            Set-TrackedPath -Record $record -Path 'automation.removalAttempts' -Value ([int](Get-TrackedPath $record 'automation.removalAttempts') + 1)
                            Set-TrackedPath -Record $record -Path 'automation.removalConfirmed' -Value ([bool]$removal.confirmed)
                            Set-TrackedPath -Record $record -Path 'automation.removedAt' -Value $Now.ToString('o')
                            Add-TrackingEvent -Record $record -Code 'automation_removed' -Detail $removal.note -Now $Now
                            $result.note = $result.note + '; ' + $removal.note
                        }
                        catch {
                            Add-TrackingEvent -Record $record -Code 'automation_removal_failed' -Detail $_.Exception.Message -Now $Now
                            $result.note = $result.note + '; the temporary automation could not be removed and stays recorded for the next tick'
                        }
                        $actions.Add('remove-automation')
                        $saved = $true
                    }
                }
                [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
                $result.actions = @($actions.ToArray())
                $results.Add([pscustomobject]$result)
                continue
            }
        }

        # 4. Collect.
        $decision = if ($completionMode -eq 'native-summary') {
            Test-TrackingNativeSummary -Record $record -Model $model -AnchorTurnIndex $anchorIndex -ExpectedLists $expectedLists -SettleTicks $settleTicks
        }
        else {
            Test-TrackingCompletion -Record $record -Model $model -Marker $marker -SettleTicks $settleTicks -AnchorTurnIndex $anchorIndex
        }
        Set-TrackedPath -Record $record -Path 'collect.candidateHash' -Value $decision.hash
        Set-TrackedPath -Record $record -Path 'collect.seenTicks' -Value $(if ($decision.seeded) { $decision.seenTicks } else { 0 })
        Set-TrackedPath -Record $record -Path 'collect.reason' -Value $decision.reason
        Set-TrackedPath -Record $record -Path 'collect.summaryCards' -Value ([int](Get-RelayField $decision 'cardCount'))
        Set-TrackedPath -Record $record -Path 'collect.summaryLists' -Value @(Get-RelayField $decision 'listCounts')
        Set-TrackedPath -Record $record -Path 'replies.segmentCount' -Value ([int]$decision.segmentCount)
        Set-TrackedPath -Record $record -Path 'replies.segments' -Value @($decision.segmentHashes)
        if ($null -ne $model.streaming) { Set-TrackedPath -Record $record -Path 'collect.streaming' -Value $model.streaming }
        $saved = $true
        $result.note = 'waiting: ' + $decision.reason

        if ($null -ne $quotaResolution -and $quotaResolution.present) {
            # In `report` mode a limit card does not close anything: it replaces
            # the waiting reason, so -Mode status says why the page is silent
            # instead of "no marker answer" for the rest of the deadline.
            Set-TrackedPath -Record $record -Path 'collect.reason' -Value 'quota_card_in_answer'
            if ($quotaResolution.confirmed) {
                $result.note = ("the page answered this turn with an explicit limit card ({0}); the request keeps waiting until its deadline, and nothing is resent" -f $quotaResolution.kind)
            }
            else {
                $result.note = ("a limit card ({0}) was read but could not be tied to this request's turn ({1}); nothing is closed on it" -f $quotaResolution.kind, $quotaResolution.scope)
            }
        }

        $deadline = [datetime]::Parse([string](Get-RelayField $record 'lateGraceUntil'), [System.Globalization.CultureInfo]::InvariantCulture)
        if ($decision.complete) {
            $answerPath = [string](Get-TrackedPath $record 'replies.answerPath')
            if ([string]::IsNullOrWhiteSpace($answerPath)) {
                $replyDir = Join-Path $resolvedStore 'replies'
                if (-not (Test-Path -LiteralPath $replyDir)) { New-Item -ItemType Directory -Path $replyDir -Force | Out-Null }
                $answerPath = Join-Path $replyDir ("{0}.txt" -f [string](Get-RelayField $record 'id'))
                [System.IO.File]::WriteAllText($answerPath, $decision.text, [System.Text.UTF8Encoding]::new($false))
                Set-TrackedPath -Record $record -Path 'replies.answerPath' -Value $answerPath
                Set-TrackedPath -Record $record -Path 'replies.answerHash' -Value $decision.hash
                Set-TrackedPath -Record $record -Path 'replies.answerChars' -Value $decision.text.Length
                $saved = $true
            }
            if ($state -ne 'answered') {
                Set-TrackingState -Record $record -State 'answered' -Detail ('answer collected: ' + $decision.reason) -Now $Now
                $state = 'answered'
                $result.state = 'answered'
                $result.changed = $true
            }
            $result.answer = $decision.text
        }
        elseif ($Now -gt $deadline) {
            if ($Late -and $state -eq 'timed_out') {
                $result.note = 'no answer during the documented late recovery read; still timed out'
            }
            else {
                Set-TrackingState -Record $record -State 'timed_out' -Detail 'the documented deadline and late grace both passed with no marker answer' -Now $Now
                $result.state = 'timed_out'
                $result.changed = $true
                $result.note = 'deadline passed with no answer; terminal, no resend, no fallback'
                $actions.Add('remove-automation')
            }
            $saved = $true
        }

        # 5. Deliver, once.
        if ($state -eq 'answered') {
            $deliveryPlan = New-TrackingDeliveryPlan -Record $record -ResultsTo ([string](Get-RelayField $Config 'resultsTo'))
            $result.delivery = $deliveryPlan.method
            $alreadyDelivered = [bool](Get-TrackedPath $record 'delivery.confirmed') -or [bool](Get-TrackedPath $record 'delivery.uncertain')
            if (-not $alreadyDelivered -and $deliveryPlan.argvTemplate.Count -gt 0) {
                $actions.Add('deliver:' + $deliveryPlan.kind)
                if ($Execute) {
                    $answerPath = [string](Get-TrackedPath $record 'replies.answerPath')
                    $argv = @($deliveryPlan.argvTemplate | ForEach-Object { if ($_ -eq '<ANSWER_FILE>') { $answerPath } else { $_ } })
                    try {
                        $receipt = Invoke-RelayOrca -Orca $Orca -Argv $argv
                        Set-TrackedPath -Record $record -Path 'delivery.attempts' -Value ([int](Get-TrackedPath $record 'delivery.attempts') + 1)
                        Set-TrackedPath -Record $record -Path 'delivery.method' -Value $deliveryPlan.method
                        Set-TrackedPath -Record $record -Path 'delivery.verifiable' -Value $deliveryPlan.verifiable
                        Set-TrackedPath -Record $record -Path 'delivery.receipt' -Value $receipt
                        Set-TrackedPath -Record $record -Path 'delivery.deliveredAt' -Value $Now.ToString('o')
                        Set-TrackedPath -Record $record -Path 'delivery.confirmed' -Value $true
                        $detail = 'handed back via ' + $deliveryPlan.method
                        if ($lateRecovery) { $detail = $detail + ' (late recovery read, after the deadline)' }
                        Set-TrackingState -Record $record -State 'delivered' -Detail $detail -Now $Now
                        $state = 'delivered'
                        $result.state = 'delivered'
                        $result.changed = $true
                        $result.note = if ($lateRecovery) {
                            'answer handed back by a manual late recovery read, confirmed by the reply receipt; the scheduled ticks had already closed this request at the deadline'
                        }
                        else {
                            'answer handed back to the originating chat, confirmed by the reply receipt'
                        }
                        $actions.Add('remove-automation')
                        $saved = $true
                    }
                    catch {
                        Set-TrackedPath -Record $record -Path 'delivery.attempts' -Value ([int](Get-TrackedPath $record 'delivery.attempts') + 1)
                        Set-TrackedPath -Record $record -Path 'delivery.uncertain' -Value $true
                        Add-TrackingEvent -Record $record -Code 'delivery_uncertain' -Detail $_.Exception.Message -Now $Now
                        Set-TrackingState -Record $record -State 'delivered' -Detail 'handback attempted but unconfirmed' -Now $Now
                        $result.state = 'delivered'
                        $result.changed = $true
                        $result.note = 'the handback call failed, so delivery is unconfirmed; the answer file is kept and the request is not retried automatically'
                        $saved = $true
                    }
                }
            }
            elseif (-not $alreadyDelivered) {
                $actions.Add('deliver:' + $deliveryPlan.kind + ' (' + $deliveryPlan.method + ')')
                if ($Execute) {
                    Set-TrackedPath -Record $record -Path 'delivery.method' -Value $deliveryPlan.method
                    Set-TrackedPath -Record $record -Path 'delivery.verifiable' -Value $false
                    Set-TrackedPath -Record $record -Path 'delivery.deliveredAt' -Value $Now.ToString('o')
                    Set-TrackingState -Record $record -State 'delivered' -Detail ('answer kept for this origin: ' + $deliveryPlan.method) -Now $Now
                    $state = 'delivered'
                    $result.state = 'delivered'
                    $result.changed = $true
                    $result.note = 'the answer is in the local answer file; this origin has no machine-confirmable reply call, so nothing was posted'
                    $actions.Add('remove-automation')
                    $saved = $true
                }
            }
        }

        # 6. Housekeeping: only after a confirmed handback or a terminal state.
        #    A live request always keeps its automation. The outcome is written
        #    to the store first, on purpose: removing an automation deletes its
        #    run history, so the local record has to hold the evidence before the
        #    rule disappears.
        if ($Execute -and -not (Test-TrackingLive -Record $record)) {
            $automationId = [string](Get-TrackedPath $record 'automation.id')
            if ($automationId -and -not [bool](Get-TrackedPath $record 'automation.removalConfirmed')) {
                try {
                    Save-TrackingStore -Path $resolvedStore -Store $store
                    $removal = Remove-TrackingAutomation -Config $Config -Record $record -Orca $Orca
                    Set-TrackedPath -Record $record -Path 'automation.removalAttempts' -Value ([int](Get-TrackedPath $record 'automation.removalAttempts') + 1)
                    Set-TrackedPath -Record $record -Path 'automation.removalConfirmed' -Value ([bool]$removal.confirmed)
                    Set-TrackedPath -Record $record -Path 'automation.removedAt' -Value $Now.ToString('o')
                    Add-TrackingEvent -Record $record -Code 'automation_removed' -Detail $removal.note -Now $Now
                    $result.note = $result.note + '; ' + $removal.note
                    $saved = $true
                }
                catch {
                    Add-TrackingEvent -Record $record -Code 'automation_removal_failed' -Detail $_.Exception.Message -Now $Now
                    $result.note = $result.note + '; the temporary automation could not be removed and stays recorded for the next tick'
                    $saved = $true
                }
            }
        }

        [void](Complete-TrackingTick -Record $record -Before $before -Now $Now -Config $Config -Result $result)
        $result.actions = @($actions.ToArray())
        $results.Add([pscustomobject]$result)
    }

    if ($saved) { Save-TrackingStore -Path $resolvedStore -Store $store }
    return @($results.ToArray())
    }
    finally { Exit-TrackingStoreLock -Lock $storeLock }
}

function Set-TrackedRequestRebind {
    <#
      Explicit rebind for a request whose conversation moved. Refused unless the
      new conversation actually carries this request's marker turn, so a rebind
      can never attach an outstanding request to somebody else's chat.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$RequestId,
        [string]$StorePath,
        [scriptblock]$Orca,
        [datetime]$Now = (Get-Date),
        [switch]$Execute
    )
    if ($null -eq $Orca) { $Orca = ${function:Invoke-OrcaCommand} }
    $resolvedStore = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $Config } else { [System.IO.Path]::GetFullPath($StorePath) }
    $store = Read-TrackingStore -Path $resolvedStore
    $record = Get-TrackingRequest -Store $store -RequestId $RequestId
    if (Test-TrackingTerminal -Record $record) {
        throw (New-RelayFailure 'RLY423' "request $RequestId is $([string](Get-RelayField $record 'state')); a finished request is never rebound")
    }
    $storeLock = Enter-TrackingStoreLock -StorePath $resolvedStore
    try {
    $target = Resolve-RelayTarget -Config $Config -Destination ([string](Get-RelayField $record 'destination'))
    $binding = Resolve-TrackingTab -Config $Config -Target $target -Orca $Orca
    $current = [string](Get-RelayField $record 'conversationFingerprint')
    if ($binding.fingerprint -eq $current) {
        return [pscustomobject]@{ requestId = $RequestId; changed = $false; note = 'the request is already bound to the open conversation; nothing to rebind' }
    }
    $readExpression = [string](Get-TrackedPath $target 'observe.readExpression')
    $model = Read-TrackingPageModel -Orca $Orca -PageId $binding.pageId -ReadExpression $readExpression
    $marker = [string](Get-RelayField $record 'marker')
    $found = @(@($model.turns) | Where-Object { $_ -and ([string]$_).Contains($marker) })
    if ($found.Count -ne 1) {
        throw (New-RelayFailure 'RLY426' "the open conversation does not carry this request's marker turn exactly once, so a rebind would attach the request to a conversation it does not belong to; refused")
    }
    if (-not $Execute) {
        return [pscustomobject]@{ requestId = $RequestId; changed = $false; note = 'rebind is possible: the open conversation carries this request''s marker turn (run with -Execute to apply)' }
    }
    Set-TrackedPath -Record $record -Path 'conversationFingerprint' -Value $binding.fingerprint
    Set-TrackedPath -Record $record -Path 'pageId' -Value $binding.pageId
    Add-TrackingEvent -Record $record -Code 'rebound' -Detail 'operator rebound this request to another conversation that carries its marker turn' -Now $Now
    Save-TrackingStore -Path $resolvedStore -Store $store
    return [pscustomobject]@{ requestId = $RequestId; changed = $true; note = 'rebound to the open conversation' }
    }
    finally { Exit-TrackingStoreLock -Lock $storeLock }
}

function Set-TrackedRequestAbandoned {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$RequestId,
        [string]$StorePath,
        [datetime]$Now = (Get-Date),
        [switch]$Execute
    )
    $resolvedStore = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $Config } else { [System.IO.Path]::GetFullPath($StorePath) }
    $storeLock = Enter-TrackingStoreLock -StorePath $resolvedStore
    try {
    $store = Read-TrackingStore -Path $resolvedStore
    $record = Get-TrackingRequest -Store $store -RequestId $RequestId
    if (Test-TrackingTerminal -Record $record) {
        return [pscustomobject]@{ requestId = $RequestId; changed = $false; note = ("already {0}" -f [string](Get-RelayField $record 'state')) }
    }
    if (-not $Execute) {
        return [pscustomobject]@{ requestId = $RequestId; changed = $false; note = 'abandon would close this request locally; the page is not touched and nothing is resent (run with -Execute to apply)' }
    }
    Set-TrackingState -Record $record -State 'abandoned' -Detail 'closed by the operator' -Now $Now
    Save-TrackingStore -Path $resolvedStore -Store $store
    return [pscustomobject]@{ requestId = $RequestId; changed = $true; note = 'closed locally; run a tick with -Execute to remove its temporary automation' }
    }
    finally { Exit-TrackingStoreLock -Lock $storeLock }
}

function Test-TrackingAdapterPreflight {
    <#
      Read-only preflight for one destination's page read: bind the tab, run the
      destination's own read expression once, and report what the page actually
      gives back.

      Nothing is typed, nothing is sent, no automation is created, removed or
      edited, and the local store is not written at all - this runs before a
      request exists. That is what makes it safe to run against a signed-in page
      whose conversation must not gain a question from a worker: the preflight
      reads the conversation that is already there.

      What it cannot prove, and does not claim: that a send is accepted, that a
      marker turn appears, or that an answer completes. Those need one live
      request, which is the operator's decision, not this mode's.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [string]$Destination,
        [Parameter(Mandatory)][scriptblock]$Orca
    )
    $target = Resolve-RelayTarget -Config $Config -Destination $Destination
    $name = [string](Get-RelayField $target 'name')
    $observe = Get-RelayField $target 'observe'
    $binding = Resolve-TrackingTab -Config $Config -Target $target -Orca $Orca

    $readExpression = [string](Get-RelayField $observe 'readExpression')
    $raw = Invoke-RelayOrca -Orca $Orca -Argv @('eval', '--page', $binding.pageId, '--expression', $readExpression, '--json')
    $result = ConvertFrom-RelayEnvelope -Json $raw -What 'orca eval'
    $value = Get-RelayField $result 'result'
    $model = ConvertTo-TrackingPageModel -Value $value -What 'orca eval'

    # Adapter diagnostics are optional and additive: a hand-written expression
    # simply has none, and nothing here depends on their shape.
    $diagnostics = $null
    try {
        $doc = if ($value -is [string]) { $value | ConvertFrom-Json -Depth 16 } else { $value }
        $diagnostics = Get-RelayField $doc 'diagnostics'
    }
    catch { $diagnostics = $null }

    $turns = @($model.turns)
    $answers = @($model.answers)
    $known = @(@($model.answerTurns) | Where-Object { $null -ne $_ })
    $completionMode = [string](Get-RelayField $observe 'completion')
    if ([string]::IsNullOrWhiteSpace($completionMode)) { $completionMode = 'marker' }
    $degraded = @(Get-RelayField $diagnostics 'degraded' | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })

    # A configured limit card is measured here too, read-only: what the page says
    # right now is the difference between "this destination does not match yet"
    # and "this destination matches and the page is refusing turns today".
    $quotaConfig = Get-RelayField $observe 'quota'
    $quotaSignal = $null
    if ($null -ne $quotaConfig) {
        $quotaSignal = Read-TrackingQuotaSignal -Orca $Orca -PageId $binding.pageId -QuotaConfig $quotaConfig
    }

    $warnings = New-Object System.Collections.Generic.List[string]
    if ($turns.Count -eq 0) {
        $warnings.Add('the page returned no user turns, so this destination''s read does not match it yet; nothing was typed by this preflight, so nothing was sent')
    }
    if ($answers.Count -eq 0) {
        $warnings.Add('the page returned no assistant messages, so completion cannot be observed on it yet')
    }
    if (-not $model.hasSignal) {
        $warnings.Add('the page exposes no completion signal, so completion falls back to settleTicks quiescence, which is weaker against a streaming pause')
    }
    if ($degraded.Count -gt 0) {
        $warnings.Add(('tier 2/3 selectors matched ({0}), which is upstream DOM drift: update the adapter tiers before relying on them' -f ($degraded -join ', ')))
    }
    if (-not [string]::IsNullOrWhiteSpace($model.sendDetail)) {
        $warnings.Add(('the page reads: {0} - a diagnostic only, never treated as a quota verdict' -f $model.sendDetail))
    }
    if ($answers.Count -gt 0 -and $known.Count -lt $answers.Count) {
        $warnings.Add(('{0} of {1} answers were not paired to a user turn, so a multi-bubble reply cannot be joined back on this page yet' -f ($answers.Count - $known.Count), $answers.Count))
    }
    if ($null -ne $quotaSignal -and $quotaSignal.present) {
        $quotaFacts = New-Object System.Collections.Generic.List[string]
        $quotaFacts.Add(("kind {0}" -f $(if ($quotaSignal.kind) { $quotaSignal.kind } else { 'unknown' })))
        if ($quotaSignal.model) { $quotaFacts.Add(("model {0}" -f $quotaSignal.model)) }
        if ($quotaSignal.resetAt) { $quotaFacts.Add(("resets at {0}" -f $quotaSignal.resetAt)) }
        elseif ($quotaSignal.resetIn) { $quotaFacts.Add(("card wording at the error time: resets in {0}" -f $quotaSignal.resetIn)) }
        # Deliberately not a prediction. A card sitting in a *finished* turn is an
        # observation about the page as it is now, and it is not proof about a
        # future request's own anchored turn - which is exactly why a tick acts on
        # a card only after it has confirmed the card sits in its own answer.
        $warnings.Add(('observed now: the newest answer on this page holds an explicit limit card ({0}); this is the page as it reads at the moment of this preflight, not a forecast about a request that has not been sent, and a tick only acts on a card it has tied to its own anchored turn' -f ($quotaFacts -join ', ')))
    }
    elseif ($null -ne $quotaSignal) {
        $warnings.Add(('the limit classifier was run and found no card in the newest answer ({0})' -f $(if ($quotaSignal.reason) { $quotaSignal.reason } else { 'no card' })))
    }

    if ($turns.Count -eq 0 -and $answers.Count -eq 0) {
        throw (New-RelayFailure 'RLY444' ("the preflight read destination '{0}' and found neither user turns nor assistant messages; the page does not match this destination's read, and nothing was typed" -f $name))
    }

    # A page-level refusal and a browser/transport failure are different things:
    # a transport failure throws (RLY05x) and never reaches a verdict, while a page
    # that reads fine but is refusing turns reads `page_limit` or `page_refusal`.
    $verdict = 'ready'
    if ($null -ne $quotaSignal -and $quotaSignal.present) { $verdict = 'page_limit' }
    elseif (-not [string]::IsNullOrWhiteSpace($model.sendDetail)) { $verdict = 'page_refusal' }

    return [pscustomobject]@{
        destination      = $name
        adapter          = [string](Get-RelayField $observe 'adapter')
        conversation     = $binding.fingerprint
        verdict          = $verdict
        completionMode   = $completionMode
        expectedLists    = @(Get-RelayField $observe 'expectedLists')
        deadlineMs       = [int](Get-RelayField $Config 'deadlineMs')
        turns            = $turns.Count
        answers          = $answers.Count
        pairedAnswers    = $known.Count
        hasSignal        = [bool]$model.hasSignal
        complete         = $model.complete
        streaming        = $model.streaming
        # What the page says about the turn being answered right now, and the stop
        # controls it actually shows: the two facts a selector-only read can miss.
        pendingTurn      = $model.pendingTurn
        stopControls     = $(if ($null -eq (Get-RelayField $diagnostics 'stopControls')) { 0 } else { [int](Get-RelayField $diagnostics 'stopControls') })
        sendStatus       = $model.sendStatus
        sendHint         = $model.sendDetail
        quota            = $(if ($null -ne $quotaSignal) { [pscustomobject]@{
                    configured = $true
                    action     = [string](Get-RelayField $quotaConfig 'action')
                    present    = [bool]$quotaSignal.present
                    kind       = $quotaSignal.kind
                    model      = $quotaSignal.model
                    resetIn    = $quotaSignal.resetIn
                    resetAt    = $quotaSignal.resetAt
                    resetBasis = $quotaSignal.resetBasis
                    scope      = 'newest answer only: a request confirms its own turn'
                } } else { $null })
        slots            = Get-RelayField $diagnostics 'slots'
        degraded         = @($degraded)
        warnings         = @($warnings.ToArray())
        readOnly         = $true
        cannotProve      = 'that a send is accepted, that the question turn appears, that an answer completes, or that a limit card belongs to a future request''s turn; each of those needs one live request'
    }
}

function Get-TrackingStatus {
    param([Parameter(Mandatory)]$Config, [string]$RequestId, [string]$StorePath)
    $resolvedStore = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $Config } else { [System.IO.Path]::GetFullPath($StorePath) }
    $store = Read-TrackingStore -Path $resolvedStore
    $records = if ([string]::IsNullOrWhiteSpace($RequestId)) {
        @(@(Get-RelayField $store 'requests') | Where-Object { -not [string]::IsNullOrWhiteSpace([string](Get-RelayField $_ 'id')) })
    }
    else {
        @(Get-TrackingRequest -Store $store -RequestId $RequestId)
    }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($record in $records) {
        $stall = Test-TrackingStall -Record $record -Config $Config
        $ticks = Get-RelayField $record 'ticks'
        $sendDetail = [string](Get-TrackedPath $record 'send.detail')
        if ($sendDetail.Length -gt 160) { $sendDetail = $sendDetail.Substring(0, 160) }
        $out.Add([pscustomobject]@{
                requestId   = [string](Get-RelayField $record 'id')
                state       = [string](Get-RelayField $record 'state')
                destination = [string](Get-RelayField $record 'destination')
                origin      = [string](Get-TrackedPath $record 'origin.kind')
                # Where the answer goes back to. Kept beside the state so a
                # finished request can still say which message it answered after
                # its automation - and its run history - are gone.
                originMessageId = [string](Get-TrackedPath $record 'origin.messageId')
                createdAt   = [string](Get-RelayField $record 'createdAt')
                updatedAt   = [string](Get-RelayField $record 'updatedAt')
                deadlineAt  = [string](Get-RelayField $record 'deadlineAt')
                hasAnswer   = -not [string]::IsNullOrWhiteSpace([string](Get-TrackedPath $record 'replies.answerPath'))
                answerPath  = [string](Get-TrackedPath $record 'replies.answerPath')
                # How big the handed-back reply is, and how many assistant
                # bubbles it was joined from: a long multi-bubble answer is a
                # normal outcome here, so it is reported rather than assumed.
                answerChars = [int](Get-TrackedPath $record 'replies.answerChars')
                segments    = [int](Get-TrackedPath $record 'replies.segmentCount')
                delivered   = [bool](Get-TrackedPath $record 'delivery.confirmed')
                deliveryUncertain = [bool](Get-TrackedPath $record 'delivery.uncertain')
                deliveryMethod = [string](Get-TrackedPath $record 'delivery.method')
                automation  = [string](Get-TrackedPath $record 'automation.id')
                automationRemoved = [bool](Get-TrackedPath $record 'automation.removalConfirmed')
                reason      = [string](Get-TrackedPath $record 'collect.reason')
                pageSignal  = [bool](Get-TrackedPath $record 'collect.hasSignal')
                lateReads   = [int](Get-TrackedPath $record 'collect.lateReads')
                # The single send attempt's own verdict. `sendAttempts` is the
                # proof that nothing was retried: it only ever counts the one
                # attempt this trial makes.
                sendOutcome = [string](Get-TrackedPath $record 'send.outcome')
                sendStatus  = [string](Get-TrackedPath $record 'send.status')
                sendAttempts = [int](Get-TrackedPath $record 'send.attempts')
                sendHint    = $sendDetail
                # What the page's own limit card said, and whether this module
                # could tie it to the request's own turn. `quotaScope` is the
                # difference between "the page refused us" and "the page shows
                # somebody's older card".
                quotaPresent = [bool](Get-TrackedPath $record 'quota.present')
                quotaConfirmed = [bool](Get-TrackedPath $record 'quota.confirmed')
                quotaKind   = [string](Get-TrackedPath $record 'quota.kind')
                quotaModel  = [string](Get-TrackedPath $record 'quota.model')
                quotaResetIn = [string](Get-TrackedPath $record 'quota.resetIn')
                quotaResetAt = [string](Get-TrackedPath $record 'quota.resetAt')
                quotaResetBasis = [string](Get-TrackedPath $record 'quota.resetBasis')
                quotaScope  = [string](Get-TrackedPath $record 'quota.scope')
                statusPath  = [string](Get-TrackedPath $record 'replies.statusPath')
                payload     = [string](Get-TrackedPath $record 'delivery.payload')
                # A held cleanup: the notice was never confirmed, so the deadline
                # is what releases it.
                holdReason  = [string](Get-TrackedPath $record 'delivery.holdReason')
                holdUntil   = [string](Get-TrackedPath $record 'delivery.holdUntil')
                # Scheduled-run observability: when a tick last arrived, and
                # whether the record has stopped moving.
                tickCount   = [int](Get-RelayField $ticks 'count')
                lastTickAt  = [string](Get-RelayField $ticks 'lastAt')
                movedAt     = [string](Get-RelayField $ticks 'lastMovedAt')
                silentTicks = [int](Get-RelayField $ticks 'silentStreak')
                minutesSinceTick = $stall.minutesSinceTick
                stalled     = [bool]$stall.stalled
                # The reason is reported only while a request is actually
                # stalled; a finished request is simply not live, which is not a
                # finding an operator needs to see.
                stallReason = $(if ($stall.stalled) { [string]$stall.reason } else { '' })
                stallReport = [string]$stall.report
                storePath   = $resolvedStore
            })
    }
    return @($out.ToArray())
}

function Test-TrackingPrecheck {
    <#
      The automation precheck: 0 while the request still needs ticks, 1 once it
      is finished and its housekeeping is done. A leaked automation therefore
      becomes an inert no-op instead of a loop.
    #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$RequestId, [string]$StorePath)
    $resolvedStore = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $Config } else { [System.IO.Path]::GetFullPath($StorePath) }
    $store = Read-TrackingStore -Path $resolvedStore
    $record = Get-TrackingRequest -Store $store -RequestId $RequestId
    if (Test-TrackingLive -Record $record) { return $true }
    $automationId = [string](Get-TrackedPath $record 'automation.id')
    $removed = [bool](Get-TrackedPath $record 'automation.removalConfirmed')
    if ($automationId -and -not $removed) { return $true }
    return $false
}

Export-ModuleMember -Function Set-TrackedPath, Get-TrackedPath, New-TrackingMarker, New-TrackedPrompt,
Get-TrackingStorePath, Enter-TrackingStoreLock, Exit-TrackingStoreLock, Read-TrackingStore, Save-TrackingStore, Get-TrackingRequest, Find-TrackingOutstanding,
Test-TrackingLive, Test-TrackingTerminal, Add-TrackingEvent, Set-TrackingState,
Get-TrackingTickSection, Get-TrackingLiveFingerprint, Get-TrackingScheduleMinutes, ConvertTo-TrackingTime, Test-TrackingStall, Complete-TrackingTick,
Get-TrackingConversationFingerprint, Join-TrackingBlocks, ConvertTo-TrackingMessageText, ConvertTo-TrackingPageModel, Read-TrackingPageModel,
Get-TrackingMarkerReport, Remove-TrackingMarker, Get-TrackingTextHash, New-TrackingRecord,
Get-TrackingConfig, Get-TrackingAdapterNames, Get-TrackingAdapter, Get-TrackingQuotaClassifierNames, Get-TrackingQuotaClassifier, ConvertTo-TrackingQuotaSignal, ConvertTo-TrackingQuotaField, Read-TrackingQuotaSignal, Resolve-TrackingQuota, New-TrackingStatusNotice, Send-TrackedStatusNotice, Resolve-TrackingTab, Test-TrackingCompletion, Test-TrackingNativeSummary, ConvertTo-TrackingComparableText, New-TrackingDeliveryPlan,
Format-TrackedCommandArg, Get-TrackingEntryCommand, Get-TrackingPrecheckCommand,
Get-TrackingAutomationPlan, Read-TrackingAutomationId,
Invoke-TrackingAutomationCreate, Remove-TrackingAutomation, Start-TrackedRequest, Invoke-TrackingTick,
Set-TrackedRequestRebind, Set-TrackedRequestAbandoned, Get-TrackingStatus, Test-TrackingPrecheck, Test-TrackingAdapterPreflight
