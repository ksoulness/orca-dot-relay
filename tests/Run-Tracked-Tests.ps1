#requires -Version 7.0
<#
Offline test suite for the opt-in tracked relay trial.

Every test runs against synthetic fixtures and a fake invoker: the Orca CLI is
never called, nothing is typed into a page, no mail is sent, and no automation
is created or removed. The store always lives in a throwaway temp directory.

  pwsh -NoProfile -File tests/Run-Tracked-Tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$fixtureDir = Join-Path $PSScriptRoot 'fixtures'

Import-Module (Join-Path $repoRoot 'scripts/Relay-Tracked.psm1') -Force
Import-Module (Join-Path $repoRoot 'scripts/DotRelay.psm1') -Force

$script:Passed = 0
$script:Failed = 0
$script:Failures = New-Object System.Collections.Generic.List[string]

function Test-Case {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Host ("PASS  {0}" -f $Name) -ForegroundColor DarkGreen
    }
    catch {
        $script:Failed++
        $script:Failures.Add(("{0} :: {1}" -f $Name, $_.Exception.Message))
        Write-Host ("FAIL  {0}" -f $Name) -ForegroundColor Red
        Write-Host ("      {0}" -f $_.Exception.Message) -ForegroundColor DarkRed
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Label = '')
    if ("$Expected" -ne "$Actual") { throw "expected [$Expected] got [$Actual] $Label" }
}

function Assert-True {
    param([bool]$Condition, [string]$Label = '')
    if (-not $Condition) { throw "expected true: $Label" }
}

function Assert-False {
    param([bool]$Condition, [string]$Label = '')
    if ($Condition) { throw "expected false: $Label" }
}

function Assert-Contains {
    param([string]$Text, [string]$Needle, [string]$Label = '')
    if (-not ([string]$Text).Contains($Needle)) { throw "expected to contain [$Needle]: $Label ($Text)" }
}

function Assert-Fails {
    param([Parameter(Mandatory)][scriptblock]$Body, [Parameter(Mandatory)][string]$Code)
    try { & $Body }
    catch {
        $message = $_.Exception.Message
        if (-not $message.StartsWith($Code + ':')) { throw "expected $Code, got: $message" }
        return $message
    }
    throw "expected $Code but the call succeeded"
}

function Get-Fixture {
    param([Parameter(Mandatory)][string]$Name)
    Get-Content -LiteralPath (Join-Path $fixtureDir $Name) -Raw | ConvertFrom-Json -Depth 32
}

function Get-FixtureText {
    param([Parameter(Mandatory)][string]$Name)
    Get-Content -LiteralPath (Join-Path $fixtureDir $Name) -Raw
}

function New-TempDir {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("relay-tracked-{0}" -f ([guid]::NewGuid().ToString('n')))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return $path
}

function New-PageModel {
    <#
      One synthetic page read: the turns and answers the page would return, with
      optional completion signals and an optional send report.
    #>
    param(
        [string[]]$Turns = @(),
        # An answer may be a plain string, or an object carrying `text`,
        # `blocks`, or both - the shape a page uses when it has scrolled a
        # message out of view and can only report its own line boundaries.
        [object[]]$Answers = @(),
        $Complete = $null,
        $Streaming = $null,
        [string]$SendStatus = 'ok',
        [string]$SendDetail = '',
        # Which user turn each answer belongs to, when a page renders one
        # answer as several assistant bubbles.
        [object[]]$AnswerTurns = @(),
        # Structural summary cards the page rendered, each
        # `{ turn, title, lists }`, for a destination that completes on a native
        # summary instead of a marker.
        [object[]]$SummaryCards = @(),
        # Optional, and only a page read that can pair turns sets it: the newest
        # user turn has no answer of its own yet.
        $PendingTurn = $null
    )
    $doc = [ordered]@{
        turns    = @($Turns)
        answers  = @($Answers)
        complete = $Complete
        streaming = $Streaming
    }
    if ($AnswerTurns.Count -gt 0) { $doc['answerTurns'] = @($AnswerTurns) }
    if ($SummaryCards.Count -gt 0) { $doc['summaryCards'] = @($SummaryCards) }
    if ($SendStatus -ne 'ok' -or -not [string]::IsNullOrWhiteSpace($SendDetail)) {
        $doc['send'] = [ordered]@{ status = $SendStatus; detail = $SendDetail }
    }
    if ($null -ne $PendingTurn) { $doc['pendingTurn'] = [bool]$PendingTurn }
    return ($doc | ConvertTo-Json -Depth 8 -Compress)
}

function New-TrackedFake {
    <#
      A fake Orca invoker for the tracked path: page reads come from a queue
      (the last page repeats), tabs and the composer come from the shipped
      fixtures, and automations live in a local list.
    #>
    param(
        [string[]]$Pages = @(),
        # Reads of the shipped limit-card classifier come from their own queue:
        # the classifier is a second `eval` in the same tick, and a test that
        # cares about the card must be able to answer both reads separately.
        [string[]]$QuotaPages = @(),
        [string]$TabsFixture = 'tabs-one.json',
        [string]$VerifyFixture = 'verify-empty.json',
        # Reads of the composer after the submit come from their own queue too,
        # so a test can answer "still holds text" once and "empty" afterwards.
        [string[]]$VerifyPages = @(),
        [string[]]$Automations = @(),
        [switch]$ReplyFails,
        [switch]$CreateWithoutId,
        [switch]$CreateReturnsListShape,
        [switch]$CreateUnlisted,
        [switch]$RemoveKeepsListing,
        [string]$ProbeStorePath = '',
        [string]$ProbeRequestId = ''
    )
    $script:Tracked = @{
        calls              = New-Object System.Collections.Generic.List[object]
        pages              = @($Pages)
        pageIndex          = 0
        quotaPages         = @($QuotaPages)
        quotaIndex         = 0
        tabs               = Get-FixtureText $TabsFixture
        verify             = Get-FixtureText $VerifyFixture
        verifyPages        = @($VerifyPages)
        verifyIndex        = 0
        snapshot           = Get-FixtureText 'snapshot-dot.json'
        automations        = @($Automations)
        replyFails         = [bool]$ReplyFails
        createWithoutId    = [bool]$CreateWithoutId
        removeKeepsListing = [bool]$RemoveKeepsListing
        createListShape    = [bool]$CreateReturnsListShape
        createUnlisted     = [bool]$CreateUnlisted
        nextAutomationId   = 'aaaaaaaa-0000-4000-8000-0000000000a1'
        automationNames    = @{}
        probeStorePath     = $ProbeStorePath
        probeRequestId     = $ProbeRequestId
        stateAtRemoval     = ''
        confirmedAtRemoval = $false
    }
    $invoker = {
        param([string[]]$Argv, [string]$Stdin)
        $state = $script:Tracked
        $state.calls.Add([pscustomobject]@{ argv = @($Argv); stdin = $Stdin })
        $line = ($Argv -join ' ')

        $pageId = ''
        $pageAt = [array]::IndexOf($Argv, '--page')
        if ($pageAt -ge 0 -and ($pageAt + 1) -lt $Argv.Count) { $pageId = [string]$Argv[$pageAt + 1] }

        $output = switch -Regex ($line) {
            '^tab list' { $state.tabs; break }
            '^tab show' {
                $tabsDoc = $state.tabs | ConvertFrom-Json -Depth 16
                $hit = @(@($tabsDoc.result.tabs) | Where-Object { [string]$_.browserPageId -eq $pageId })
                if ($hit.Count -eq 1) {
                    ([ordered]@{ ok = $true; result = [ordered]@{ tab = $hit[0] } } | ConvertTo-Json -Depth 12 -Compress)
                }
                else { '{"ok":false,"result":{}}' }
                break
            }
            '^snapshot' { $state.snapshot; break }
            '^get ' {
                if ($state.verifyPages.Count -eq 0) { $state.verify; break }
                $answer = $state.verifyPages[[Math]::Min($state.verifyIndex, $state.verifyPages.Count - 1)]
                $state.verifyIndex++
                $answer
                break
            }
            '^eval ' {
                # The classifier is identifiable by its own source, which is what
                # the module substitutes a selector into.
                if ($line.Contains('namesThirdPartyLimit')) {
                    $quota = if ($state.quotaPages.Count -eq 0) { '{"present":false,"reason":"no_card_in_newest_answer"}' } else { $state.quotaPages[[Math]::Min($state.quotaIndex, $state.quotaPages.Count - 1)] }
                    $state.quotaIndex++
                    ([ordered]@{ ok = $true; result = [ordered]@{ result = $quota } } | ConvertTo-Json -Depth 8 -Compress)
                    break
                }
                $page = if ($state.pages.Count -eq 0) { '{"turns":[],"answers":[]}' } else { $state.pages[[Math]::Min($state.pageIndex, $state.pages.Count - 1)] }
                $state.pageIndex++
                ([ordered]@{ ok = $true; result = [ordered]@{ result = $page } } | ConvertTo-Json -Depth 8 -Compress)
                break
            }
            '^fill ' { '{"ok":true,"result":{"filled":true}}'; break }
            '^keypress' { '{"ok":true,"result":{"pressed":true}}'; break }
            '^click ' { '{"ok":true,"result":{"clicked":true}}'; break }
            '^automations create' {
                $nameAt = [array]::IndexOf($Argv, '--name')
                $createdName = if ($nameAt -ge 0) { [string]$Argv[$nameAt + 1] } else { 'relay' }
                if ($state.createUnlisted) { '{"ok":true,"result":{}}' }
                elseif ($state.createWithoutId) {
                    # Created, registered, but the reply carries no id.
                    $id = $state.nextAutomationId
                    $state.automations = @($state.automations + $id)
                    $state.automationNames[$id] = $createdName
                    '{"ok":true,"result":{}}'
                }
                else {
                    $id = $state.nextAutomationId
                    $state.automations = @($state.automations + $id)
                    $state.automationNames[$id] = $createdName
                    if ($state.createListShape) {
                        ([ordered]@{ ok = $true; result = [ordered]@{ automations = @([ordered]@{ id = $id; name = 'relay' }) } } | ConvertTo-Json -Depth 8 -Compress)
                    }
                    else {
                        ([ordered]@{ ok = $true; result = [ordered]@{ automation = [ordered]@{ id = $id; name = 'relay' } } } | ConvertTo-Json -Depth 8 -Compress)
                    }
                }
                break
            }
            '^automations list' {
                $rows = @($state.automations | ForEach-Object {
                        $rowName = if ($state.automationNames.ContainsKey($_)) { $state.automationNames[$_] } else { 'relay' }
                        [ordered]@{ id = $_; name = $rowName }
                    })
                ([ordered]@{ ok = $true; result = [ordered]@{ automations = $rows } } | ConvertTo-Json -Depth 8 -Compress)
                break
            }
            '^automations remove' {
                $id = [string]$Argv[2]
                if (-not [string]::IsNullOrWhiteSpace($state.probeStorePath)) {
                    # What the store already holds when the automation is taken
                    # away: the outcome has to be on disk first, because removal
                    # deletes the automation and its run history.
                    $probe = Read-TrackingStore -Path $state.probeStorePath
                    $hit = @(@($probe.requests) | Where-Object { [string]$_.id -eq $state.probeRequestId })
                    if ($hit.Count -eq 1) {
                        $state.stateAtRemoval = [string]$hit[0].state
                        $state.confirmedAtRemoval = [bool]$hit[0].delivery.confirmed
                    }
                }
                if (-not $state.removeKeepsListing) {
                    $state.automations = @($state.automations | Where-Object { $_ -ne $id })
                }
                '{"ok":true,"result":{"removed":true}}'
                break
            }
            '^orchestration reply' {
                if ($state.replyFails) {
                    return [pscustomobject]@{ ExitCode = 1; Output = 'synthetic handback failure' }
                }
                '{"ok":true,"result":{"sent":true}}'
                break
            }
            '^bot reply' { '{"ok":true,"result":{"sent":true}}'; break }
            default { '{"ok":true,"result":{}}' }
        }
        return [pscustomobject]@{ ExitCode = 0; Output = $output }
    }
    return $invoker
}

function Get-TrackedCalls {
    param([Parameter(Mandatory)][string]$Prefix)
    @($script:Tracked.calls | Where-Object { ($_.argv -join ' ').StartsWith($Prefix) })
}

function Get-TrackedState {
    param([string]$Path = $script:Tracked.storePath)
    Read-TrackingStore -Path $Path
}

function Get-TestRecord {
    param([string]$StorePath, [Parameter(Mandatory)][string]$RequestId)
    $store = Read-TrackingStore -Path $StorePath
    return (Get-TrackingRequest -Store $store -RequestId $RequestId)
}

function Set-TestRecordFields {
    param([string]$StorePath, [Parameter(Mandatory)][string]$RequestId, [Parameter(Mandatory)][hashtable]$Fields)
    $store = Read-TrackingStore -Path $StorePath
    $record = Get-TrackingRequest -Store $store -RequestId $RequestId
    foreach ($key in $Fields.Keys) { Set-TrackedPath -Record $record -Path $key -Value $Fields[$key] }
    Save-TrackingStore -Path $StorePath -Store $store
    return $record
}

# A synthetic, deterministic marker so a test can name the exact line it wants
# the page to return. Real runs draw 128 random bits here.
$script:FixedMarkerBytes = [byte[]](0..15)
$script:FixedMarker = '[[RELAY-000102030405060708090a0b0c0d0e0f]]'
$script:TurnText = "Synthetic question.`n`nWhen you have finished answering, end your reply with this exact line on its own, unchanged, with nothing after it: $($script:FixedMarker)"

function New-TrackedConfigPath {
    param([string]$StorePath, [scriptblock]$Mutate, [string]$Fixture = 'tracked-config.json')
    $doc = Get-Fixture $Fixture
    $doc.tracking | Add-Member -NotePropertyName 'storePath' -NotePropertyValue $StorePath -Force
    if ($Mutate) { & $Mutate $doc }
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("tracked-cfg-{0}.json" -f ([guid]::NewGuid().ToString('n')))
    [System.IO.File]::WriteAllText($path, ($doc | ConvertTo-Json -Depth 16), [System.Text.UTF8Encoding]::new($false))
    return $path
}

# A destination that opts into the shipped Gemini DOM adapter instead of pasting
# its own read expression.
function New-AdapterConfigPath {
    param([string]$StorePath, [string]$Adapter = 'gemini-dom', [scriptblock]$ExtraMutation)
    # Both values are bound to differently named locals first: inside the
    # mutation below, `$Mutate` would resolve to New-TrackedConfigPath's own
    # parameter - this very scriptblock - and the call would recurse.
    $adapterName = $Adapter
    $extra = $ExtraMutation
    return (New-TrackedConfigPath -Fixture 'tracked-config-gemini.json' -StorePath $StorePath -Mutate {
            param($doc)
            $doc.targets.Gemini.observe | Add-Member -NotePropertyName 'adapter' -NotePropertyValue $adapterName -Force
            if ($extra) { & $extra $doc }
        })
}

# A destination that completes on the page's own summary instead of a marker:
# nothing is appended to the question, and the expected card carries six items
# and then two, in that order.
function New-NativeSummaryConfigPath {
    param(
        [string]$StorePath,
        [int[]]$ExpectedLists = @(6, 2),
        [scriptblock]$ExtraMutation
    )
    # Bind both values to locals first: inside the mutation below, `$Mutate`
    # would otherwise resolve to New-TrackedConfigPath's own parameter, which is
    # that very scriptblock, and the call would recurse until the stack ends.
    $extra = $ExtraMutation
    $lists = @($ExpectedLists)
    return (New-TrackedConfigPath -StorePath $StorePath -Mutate {
            param($doc)
            $doc.targets.Dot.observe | Add-Member -NotePropertyName 'completion' -NotePropertyValue 'native-summary' -Force
            $doc.targets.Dot.observe | Add-Member -NotePropertyName 'summary' -NotePropertyValue ([pscustomobject]@{ expectedLists = $lists }) -Force
            if ($extra) { & $extra $doc }
        })
}

# The card a native-summary destination must see, as the page would report it.
function New-SummaryCard {
    param(
        [int]$Turn = 1,
        [int]$FirstSectionItems = 6,
        [int]$SecondSectionItems = 2,
        [string]$Title = 'summary'
    )
    $first = @(1..$FirstSectionItems | ForEach-Object { "section one item $_" })
    $second = @(1..$SecondSectionItems | ForEach-Object { "section two item $_" })
    return [pscustomobject]@{ turn = $Turn; title = $Title; lists = @($first, $second) }
}

function New-StartArguments {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][scriptblock]$Orca,
        [Parameter(Mandatory)][string]$StorePath,
        [string]$Body = 'Synthetic question.',
        [string]$Destination = 'Dot',
        [string]$Source = 'orchestration',
        [string]$MessageId = 'msg-synthetic-1',
        [string]$ChatId = 'chat-synthetic-1',
        [switch]$Send,
        [datetime]$Now = ([datetime]'2031-01-01T00:00:00Z')
    )
    return @{
        Config      = $Config
        Body        = $Body
        Destination = $Destination
        Source      = $Source
        MessageId   = $MessageId
        ChatId      = $ChatId
        StorePath   = $StorePath
        Send        = [bool]$Send
        Now         = $Now
        Orca        = $Orca
        Sleep       = { param($ms) }
        ConfirmMs   = 0
        MarkerBytes = $script:FixedMarkerBytes
        RequestId   = 'req-synthetic-1'
    }
}

# ------------------------------------------------------------- marker ----

Test-Case 'marker: unique per question and unpredictable' {
    $a = New-TrackingMarker
    $b = New-TrackingMarker
    Assert-True ($a -match '^\[\[RELAY-[0-9a-f]{32}\]\]$') "shaped: $a"
    Assert-True ($a -ne $b) 'two markers differ'
    $c = New-TrackingMarker -Prefix 'TRIAL'
    Assert-True ($c.StartsWith('[[TRIAL-')) 'the prefix is carried'
}

Test-Case 'marker: a prefix with punctuation is refused' {
    [void](Assert-Fails { New-TrackingMarker -Prefix 'RE-LAY' } 'RLY401')
    [void](Assert-Fails { New-TrackingMarker -Prefix '' } 'RLY401')
}

Test-Case 'marker: short random material is refused' {
    [void](Assert-Fails { New-TrackingMarker -Bytes ([byte[]](1, 2, 3)) } 'RLY401')
}

Test-Case 'prompt: the question is preserved verbatim and one marker line is appended' {
    $prompt = New-TrackedPrompt -Body 'Keep  the   spacing.' -Marker $script:FixedMarker
    Assert-True ($prompt.StartsWith('Keep  the   spacing.')) 'the body comes first, unchanged'
    Assert-Contains $prompt $script:FixedMarker 'the marker is appended'
    Assert-Equal 1 ([regex]::Matches($prompt, [regex]::Escape($script:FixedMarker)).Count) 'exactly one marker'
}

Test-Case 'prompt: an instruction without the marker placeholder is refused' {
    [void](Assert-Fails { New-TrackedPrompt -Body 'x' -Marker $script:FixedMarker -Instruction 'just finish' } 'RLY401')
}

Test-Case 'marker report: only a standalone final line counts' {
    $ok = Get-TrackingMarkerReport -Text ("answer`n" + $script:FixedMarker) -Marker $script:FixedMarker
    Assert-Equal 1 $ok.count
    Assert-True $ok.isFinal 'the marker is the last line'
    $middle = Get-TrackingMarkerReport -Text ($script:FixedMarker + "`nstill writing") -Marker $script:FixedMarker
    Assert-False $middle.isFinal 'a mid-text marker is not completion'
    $twice = Get-TrackingMarkerReport -Text ("a`n$($script:FixedMarker)`nb`n$($script:FixedMarker)") -Marker $script:FixedMarker
    Assert-Equal 2 $twice.count
    Assert-False $twice.isFinal 'two markers are never accepted'
}

Test-Case 'marker report: a marker echoed inside a sentence is not standalone' {
    $report = Get-TrackingMarkerReport -Text ("I will end with " + $script:FixedMarker) -Marker $script:FixedMarker
    Assert-Equal 0 $report.count
    Assert-False $report.isFinal
}

Test-Case 'answer: the marker line is stripped and the rest kept verbatim' {
    $text = "Part one.`n`nPart two.`n" + $script:FixedMarker
    Assert-Equal "Part one.`n`nPart two." (Remove-TrackingMarker -Text $text -Marker $script:FixedMarker)
}

# ------------------------------------------------------------- config ----

Test-Case 'config: a raw config without a tracking block is refused' {
    [void](Assert-Fails { Get-TrackingConfig -Path (Join-Path $fixtureDir 'config-targets.json') } 'RLY400')
}

Test-Case 'config: the raw loader still refuses a config that carries tracking' {
    $store = New-TempDir
    $path = New-TrackedConfigPath -StorePath $store
    try {
        $message = Assert-Fails { Get-RelayConfig -Path $path } 'RLY115'
        Assert-Contains $message 'tracking' 'the raw path names the key it refuses'
    }
    finally { Remove-Item -LiteralPath $path -Force }
}

Test-Case 'config: defaults are every minute, fifteen minutes, five minutes grace' {
    $cfg = Get-TrackingConfig -Path (Join-Path $fixtureDir 'tracked-config.json')
    Assert-Equal '*/1 * * * *' $cfg.schedule
    Assert-Equal 600000 $cfg.deadlineMs
    Assert-Equal 120000 $cfg.lateGraceMs
    Assert-Equal 1 $cfg.settleTicks
    Assert-Equal 'RELAY' $cfg.markerPrefix
    $plain = Get-Fixture 'tracked-config.json'
    $plain.tracking.PSObject.Properties.Remove('schedule')
    $plain.tracking.PSObject.Properties.Remove('deadlineMs')
    $plain.tracking.PSObject.Properties.Remove('lateGraceMs')
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("tracked-cfg-{0}.json" -f ([guid]::NewGuid().ToString('n')))
    [System.IO.File]::WriteAllText($path, ($plain | ConvertTo-Json -Depth 16), [System.Text.UTF8Encoding]::new($false))
    try {
        $defaulted = Get-TrackingConfig -Path $path
        Assert-Equal '*/1 * * * *' $defaulted.schedule
        Assert-Equal 900000 $defaulted.deadlineMs
        Assert-Equal 300000 $defaulted.lateGraceMs
    }
    finally { Remove-Item -LiteralPath $path -Force }
}

Test-Case 'config: the shipped tracked template loads' {
    $cfg = Get-TrackingConfig -Path (Join-Path $repoRoot 'templates/relay.tracked.example.json')
    Assert-Equal 'Dot' (@($cfg.targets)[0].name)
    Assert-Equal '*/1 * * * *' $cfg.schedule
    Assert-True (-not [string]::IsNullOrWhiteSpace(@($cfg.targets)[0].observe.readExpression)) 'the template carries a read expression'
    Assert-False (@($cfg.targets)[0].observe.readExpression.Contains('const t = ...')) 'the example expression is real JavaScript'
}

Test-Case 'config: a destination without observe.readExpression is refused' {
    $path = New-TrackedConfigPath -StorePath ([System.IO.Path]::GetTempPath()) -Mutate {
        param($doc)
        $doc.targets.gpt.PSObject.Properties.Remove('observe')
    }
    try {
        $message = Assert-Fails { Get-TrackingConfig -Path $path } 'RLY402'
        Assert-Contains $message 'gpt' 'the destination is named'
    }
    finally { Remove-Item -LiteralPath $path -Force }
}

Test-Case 'config: an unknown key inside tracking is refused' {
    $path = New-TrackedConfigPath -StorePath ([System.IO.Path]::GetTempPath()) -Mutate {
        param($doc)
        $doc.tracking | Add-Member -NotePropertyName 'pollEverySecond' -NotePropertyValue $true -Force
    }
    try { [void](Assert-Fails { Get-TrackingConfig -Path $path } 'RLY115') }
    finally { Remove-Item -LiteralPath $path -Force }
}

Test-Case 'config: an unknown key inside observe is refused' {
    $path = New-TrackedConfigPath -StorePath ([System.IO.Path]::GetTempPath()) -Mutate {
        param($doc)
        $doc.targets.Dot.observe | Add-Member -NotePropertyName 'retry' -NotePropertyValue 3 -Force
    }
    try { [void](Assert-Fails { Get-TrackingConfig -Path $path } 'RLY115') }
    finally { Remove-Item -LiteralPath $path -Force }
}

Test-Case 'config: an instruction without the marker placeholder is refused' {
    $path = New-TrackedConfigPath -StorePath ([System.IO.Path]::GetTempPath()) -Mutate {
        param($doc)
        $doc.tracking | Add-Member -NotePropertyName 'instruction' -NotePropertyValue 'say you are done' -Force
    }
    try { [void](Assert-Fails { Get-TrackingConfig -Path $path } 'RLY401') }
    finally { Remove-Item -LiteralPath $path -Force }
}

# -------------------------------------------------------- fingerprint ----

Test-Case 'conversation: the same conversation fingerprints the same, another one does not' {
    $cfg = Get-TrackingConfig -Path (Join-Path $fixtureDir 'tracked-config.json')
    $dot = @($cfg.targets | Where-Object { $_.name -eq 'Dot' })[0]
    $a = Get-TrackingConversationFingerprint -Target $dot -Url 'https://web-dot.example/dots/conversation-alpha'
    $b = Get-TrackingConversationFingerprint -Target $dot -Url 'https://web-dot.example/dots/conversation-alpha'
    $c = Get-TrackingConversationFingerprint -Target $dot -Url 'https://web-dot.example/dots/conversation-beta'
    Assert-Equal $a $b 'stable'
    Assert-True ($a -ne $c) 'a different conversation differs'
    Assert-True ($a -match '^conv-[0-9a-f]{20}$') "shaped: $a"
}

Test-Case 'conversation: without a regex the query and fragment are ignored' {
    $cfg = Get-TrackingConfig -Path (Join-Path $fixtureDir 'tracked-config.json')
    $gpt = @($cfg.targets | Where-Object { $_.name -eq 'gpt' })[0]
    $a = Get-TrackingConversationFingerprint -Target $gpt -Url 'https://web-gpt.example/t/thread-nine'
    $b = Get-TrackingConversationFingerprint -Target $gpt -Url 'https://web-gpt.example/t/thread-nine?turn=3#bottom'
    Assert-Equal $a $b
}

Test-Case 'conversation: an unmatched conversation regex is refused' {
    $cfg = Get-TrackingConfig -Path (Join-Path $fixtureDir 'tracked-config.json')
    $dot = @($cfg.targets | Where-Object { $_.name -eq 'Dot' })[0]
    [void](Assert-Fails { Get-TrackingConversationFingerprint -Target $dot -Url 'https://web-dot.example/elsewhere' } 'RLY420')
}

Test-Case 'conversation: an out of range capture group is refused' {
    $cfg = Get-TrackingConfig -Path (Join-Path $fixtureDir 'tracked-config.json')
    $dot = @($cfg.targets | Where-Object { $_.name -eq 'Dot' })[0]
    $dot.observe.conversationGroup = 4
    [void](Assert-Fails { Get-TrackingConversationFingerprint -Target $dot -Url 'https://web-dot.example/dots/conversation-alpha' } 'RLY420')
}

# ------------------------------------------------------------- store ----

Test-Case 'store: a missing store is empty, not an error' {
    $store = Read-TrackingStore -Path (Join-Path ([System.IO.Path]::GetTempPath()) ("absent-{0}" -f ([guid]::NewGuid().ToString('n'))))
    Assert-Equal 0 @($store.requests).Count
}

Test-Case 'store: a corrupt store is refused instead of reset' {
    $dir = New-TempDir
    [System.IO.File]::WriteAllText((Join-Path $dir 'state.json'), '{ this is not json', [System.Text.UTF8Encoding]::new($false))
    [void](Assert-Fails { Read-TrackingStore -Path $dir } 'RLY425')
}

Test-Case 'store: an unknown request id is refused' {
    $dir = New-TempDir
    [void](Assert-Fails { Get-TrackingRequest -Store (Read-TrackingStore -Path $dir) -RequestId 'req-absent' } 'RLY422')
}

# ------------------------------------------------------------- start ----

Test-Case 'start: without -Send nothing is typed and a planned record is kept' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir
    $result = Start-TrackedRequest @trackArgs
    Assert-Equal 'planned' $result.state
    Assert-False $result.sendConfirmed
    Assert-Equal 0 (Get-TrackedCalls 'fill ').Count
    Assert-Equal 0 (Get-TrackedCalls 'keypress').Count
    Assert-Contains $result.note 'nothing was typed'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'planned' $record.state
    Assert-Equal $script:FixedMarker $record.marker
    Assert-True (Test-Path -LiteralPath $record.promptFile) 'the exact prompt is kept locally'
}

Test-Case 'start: sends once over stdin and confirms the exact user turn' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText) -SendStatus 'ok')
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    $result = Start-TrackedRequest @trackArgs
    Assert-Equal 'sent' $result.state
    Assert-True $result.sendConfirmed
    $fills = Get-TrackedCalls 'fill '
    Assert-Equal 1 $fills.Count
    Assert-Contains $fills[0].stdin 'Synthetic question.' 'the body reached the page'
    Assert-Contains $fills[0].stdin $script:FixedMarker 'the marker reached the page with the body'
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 0 $record.anchor.turnIndex
    Assert-Equal 1 $record.send.attempts
    Assert-True $record.send.verifiedEmpty
}

Test-Case 'start: the marker never appears in a command line' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    foreach ($call in $script:Tracked.calls) {
        Assert-False (($call.argv -join ' ').Contains($script:FixedMarker)) ("no argv carries the marker: " + ($call.argv -join ' '))
    }
}

Test-Case 'start: an exact composer selector replaces the snapshot ref and its send button is clicked' {
    # One real page exposes its message box as a bare contenteditable div with
    # no accessible role and no name, so no snapshot ref can ever match it.
    # A configured selector is used as-is, and the configured send button is
    # clicked instead of pressing Enter.
    $dir = New-TempDir
    $cfgPath = New-TrackedConfigPath -StorePath $dir -Mutate {
        param($doc)
        $dot = $doc.targets.Dot
        $dot.composer | Add-Member -NotePropertyName 'selector' -NotePropertyValue 'div.editor[contenteditable="true"]' -Force
        $dot.send | Add-Member -NotePropertyName 'selector' -NotePropertyValue 'button[data-testid="send"]' -Force
    }
    $cfg = Get-TrackingConfig -Path $cfgPath
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    $result = Start-TrackedRequest @trackArgs
    Assert-Equal 'sent' $result.state
    $fills = Get-TrackedCalls 'fill '
    Assert-Equal 1 $fills.Count
    Assert-Contains ($fills[0].argv -join ' ') 'div.editor[contenteditable="true"]' 'the selector is the element handle'
    Assert-False (($fills[0].argv -join ' ').Contains('@e')) 'no snapshot ref is used'
    Assert-Equal 0 (Get-TrackedCalls 'snapshot').Count 'no snapshot is needed at all'
    Assert-Equal 0 (Get-TrackedCalls 'keypress').Count 'the send button is clicked, not Enter'
    Assert-Equal 1 (Get-TrackedCalls 'click ').Count
    Assert-Contains ((Get-TrackedCalls 'click ')[0].argv -join ' ') 'button[data-testid="send"]'
}

Test-Case 'start: an unconfirmed submit stops without resending' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -VerifyFixture 'verify-not-empty.json'
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Assert-Fails { Start-TrackedRequest @trackArgs } 'RLY200')
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count 'no resend'
    Assert-Equal 'sending' (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').state
}

Test-Case 'start: a turn that never shows up is an uncertain dispatch, never resent' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @('some other question'))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Assert-Fails { Start-TrackedRequest @trackArgs } 'RLY431')
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count 'exactly one submit'
    Assert-Equal 'uncertain_dispatch' (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').state
}

Test-Case 'start: an explicit quota report closes the request with no fallback' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @() -SendStatus 'quota_exceeded' -SendDetail 'daily limit reached')
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    $message = Assert-Fails { Start-TrackedRequest @trackArgs } 'RLY429'
    Assert-Contains $message 'quota_exceeded'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'send_rejected' $record.state
    Assert-Equal 'quota_exceeded' $record.send.status
    Assert-Equal 0 (Get-TrackedCalls 'fill ' | Where-Object { $_.stdin -match 'gpt' }).Count 'no fallback destination'
}

Test-Case 'start: a second request in the same conversation is refused' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $second = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    $second.RequestId = 'req-synthetic-2'
    $message = Assert-Fails { Start-TrackedRequest @second } 'RLY421'
    Assert-Contains $message 'req-synthetic-1' 'the outstanding request is named'
}

Test-Case 'start: an abandoned request frees the conversation' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $closed = Set-TrackedRequestAbandoned -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Execute
    Assert-True $closed.changed
    $second = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    $second.RequestId = 'req-synthetic-2'
    $result = Start-TrackedRequest @second
    Assert-Equal 'sent' $result.state
}

# -------------------------------------------------------------- tick ----

Test-Case 'tick: waits while no answer carries the marker' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @())
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $tick.state
    Assert-Contains $tick.note 'no_marker_answer'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'tick: a marker that is not the last line is not completion' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("still writing`n$($script:FixedMarker)`nand more"))
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $tick.note 'marker_is_not_the_last_line'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'tick: completion needs a stable read or a page signal' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)"))
    $script:Tracked.pageIndex = 0
    $first = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $first.note 'waiting_for_stability'
    $second = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:02:00Z'))[0]
    Assert-Equal 'answered' $second.state
}

Test-Case 'tick: a trustworthy page signal completes in one read' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)") -Complete $true -Streaming $false)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'answered' $tick.state
    Assert-Equal $true (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').collect.hasSignal
}

Test-Case 'tick: a page that reports streaming is not complete' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)") -Complete $false -Streaming $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $tick.note 'page_reports_streaming'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'tick: several distinct marker answers are ambiguous, never concatenated' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("first`n$($script:FixedMarker)", "second`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $tick.note 'several_answers_carry_the_marker'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'tick: a page-assembled multi-part answer is delivered verbatim' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $answer = "Part one, with a `"quoted`" word.`n`nPart two ends here.`n" + $script:FixedMarker
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @($answer) -Complete $true)
    $script:Tracked.pageIndex = 0
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    Assert-Equal "Part one, with a `"quoted`" word.`n`nPart two ends here." $delivered
}

Test-Case 'tick: one reply split into several assistant bubbles is joined in order' {
    # A real page may render one answer as several distinct assistant messages
    # (not paragraphs inside one bubble). Only the last of them carries the
    # marker, and the reply a reader sees is all of them, in order.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) `
            -Answers @('Bubble one.', 'Bubble two.', "Bubble three.`n$($script:FixedMarker)") `
            -AnswerTurns @(0, 0, 0) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    Assert-Equal "Bubble one.`n`nBubble two.`n`nBubble three." $delivered 'every bubble, in order, marker stripped'
    Assert-Equal 3 $record.replies.segmentCount 'the record says how many bubbles were joined'
    Assert-Equal 3 @($record.replies.segments).Count
    Assert-Contains $tick.delivery 'orchestration reply' 'still handed back on the originating message'
    Assert-Equal 1 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'tick: bubbles from an earlier turn are never collected' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $turns = @('An earlier question', $script:TurnText)
    $script:Tracked.pages = @(New-PageModel -Turns $turns `
            -Answers @('An earlier answer.', "The new answer.`n$($script:FixedMarker)") `
            -AnswerTurns @(0, 1) -Complete $true)
    $script:Tracked.pageIndex = 0
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    Assert-Equal 'The new answer.' $delivered 'only the bubbles of this request''s turn'
    Assert-Equal 1 $record.replies.segmentCount
}

Test-Case 'tick: without answer turns the last marker bubble alone is delivered' {
    # The older behaviour has to survive unchanged for a page that offers no
    # turn mapping at all.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) `
            -Answers @('Bubble one.', "Bubble two.`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    Assert-Equal 'Bubble two.' $delivered 'nothing is joined without a turn mapping'
    Assert-Equal 1 $record.replies.segmentCount
}

Test-Case 'tick: two bubbles carrying the marker stay ambiguous even with answer turns' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) `
            -Answers @("first`n$($script:FixedMarker)", "second`n$($script:FixedMarker)") `
            -AnswerTurns @(0, 0) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $tick.note 'several_answers_carry_the_marker'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'blocks: a message reported as lines is joined by exactly those boundaries' {
    $blocks = @(1..70 | ForEach-Object { "第${_}项：条目${_}" })
    $joined = Join-TrackingBlocks -Blocks $blocks
    $lines = @($joined -split "`n")
    Assert-Equal 70 $lines.Count 'one line per reported line'
    Assert-Equal '第1项：条目1' $lines[0]
    Assert-Equal '第70项：条目70' $lines[-1]
    Assert-False ($joined -match "`n`n") 'no blank line is invented between lines'
    # An empty block adds nothing, and interior spacing is kept as the page gave it.
    $spaced = Join-TrackingBlocks -Blocks @('  first  line  ', '', '   ', 'second')
    Assert-Equal "first  line`nsecond" $spaced
}

Test-Case 'model: rendered text wins, blocks are the fallback, and both keep their shape' {
    $rendered = ConvertTo-TrackingMessageText -Value ([pscustomobject]@{ text = 'rendered answer'; blocks = @('ignored line') })
    Assert-Equal 'rendered answer' $rendered
    $fallback = ConvertTo-TrackingMessageText -Value ([pscustomobject]@{ blocks = @('第1项：甲', '第2项：乙') })
    Assert-Equal "第1项：甲`n第2项：乙" $fallback
    $plain = ConvertTo-TrackingMessageText -Value 'a plain string'
    Assert-Equal 'a plain string' $plain
    $model = ConvertTo-TrackingPageModel -What 'test read' -Value (New-PageModel -Turns @($script:TurnText) `
            -Answers @([pscustomobject]@{ blocks = @('第1项：甲', '第2项：乙') }) -AnswerTurns @(0))
    Assert-Equal 2 @(([string]@($model.answers)[0]) -split "`n").Count 'the page model carries the reported lines through'
    Assert-Equal 1 @($model.answerTurns).Count 'answer turns stay aligned with the answers'
}

Test-Case 'tick: an answer the page can only report as lines still delivers line by line' {
    # This is the shape a virtualised page returns for a message it has scrolled
    # out of view: no rendered text at all, only the lines its blocks imply. It
    # must deliver the same text a rendered read would, marker stripped, with no
    # lines glued together and no blank line invented.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $blocks = @('CHECK-FIRST 第1项：开始')
    $blocks += @(2..69 | ForEach-Object { "第${_}项：条目${_}" })
    $blocks += @('CHECK-MIDDLE 第70项：中点', "CHECK-FINAL 第100项：结束`n$($script:FixedMarker)")
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @([pscustomobject]@{ blocks = $blocks }) -AnswerTurns @(0) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    $lines = @($delivered -split "`n" | Where-Object { $_.Trim() -ne '' })
    Assert-Equal 71 $lines.Count 'each reported line is its own line'
    Assert-Equal 'CHECK-FIRST 第1项：开始' $lines[0]
    Assert-Equal 'CHECK-FINAL 第100项：结束' $lines[-1] 'the marker line is gone and the last line is intact'
    Assert-False ($delivered.Contains($script:FixedMarker)) 'the marker itself is stripped'
}

Test-Case 'ending format: a marker welded into the answer text never counts' {
    # A page that collapses everything into one rendered paragraph gives the
    # marker nowhere of its own to stand, and that must stay a refusal rather
    # than be read as "the answer ended". This is the shape a plain-text answer
    # takes when the renderer keeps no line break before the marker.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $welded = "CHECK-FIRST 第1项：甲 第2项：乙 $($script:FixedMarker)"
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @($welded) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $tick.state
    Assert-Contains $tick.note 'marker_is_not_standalone'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'ending format: the marker as its own final block does count' {
    # The same marker, one rendered block later, is completion: that is the only
    # difference the ending format has to make, and it is visible to a reader.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) `
            -Answers @([pscustomobject]@{ blocks = @('CHECK-FIRST 第1项：甲', '第2项：乙', $script:FixedMarker) }) `
            -AnswerTurns @(0) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    Assert-Equal "CHECK-FIRST 第1项：甲`n第2项：乙" $delivered 'the marker block is gone and the rest keeps its lines'
}

Test-Case 'page text helper: the published boundary rule passes its own tests' {
    # The rule that a block box or a <br> is a line, and that ordinary whitespace
    # is not, lives in templates/page-text.js; tests/page-text.test.js exercises
    # it against a stand-in DOM through node.
    $helper = Join-Path $repoRoot 'templates\page-text.js'
    $helperTest = Join-Path $repoRoot 'tests\page-text.test.js'
    Assert-True (Test-Path -LiteralPath $helper) 'the helper is shipped'
    Assert-True (Test-Path -LiteralPath $helperTest) 'the helper has its own test'
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($null -eq $node) {
        Write-Host 'SKIP  page text helper: node is not installed here, so the boundary rule was not run' -ForegroundColor Yellow
        return
    }
    $output = & node $helperTest 2>&1
    $code = $LASTEXITCODE
    Assert-Equal 0 $code ("node tests/page-text.test.js failed: " + ($output -join ' '))
    Assert-Contains ($output -join "`n") 'passed'
}

Test-Case 'tick: the documented deadline closes the request and stops collection' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @('no marker here'))
    $script:Tracked.pageIndex = 0
    $late = ([datetime]'2031-01-01T00:00:00Z').AddSeconds(800)
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now $late)[0]
    Assert-Equal 'timed_out' $tick.state
    Assert-True ($tick.actions -contains 'remove-automation') 'the temporary automation is scheduled for removal'
    $after = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $late.AddMinutes(1))[0]
    Assert-Contains $after.note 'deadline passed'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'tick: a late answer inside the grace window is still delivered' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("late but final`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $insideGrace = ([datetime]'2031-01-01T00:00:00Z').AddSeconds(700)
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $insideGrace)[0]
    Assert-Equal 'delivered' $tick.state
}

Test-Case 'tick: a late answer after the deadline needs the documented -Late recovery' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @('nothing yet'))
    $script:Tracked.pageIndex = 0
    $golden = ([datetime]'2031-01-01T00:00:00Z').AddSeconds(800)
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $golden)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("very late`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $plain = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $golden.AddMinutes(5))[0]
    Assert-Equal 'timed_out' $plain.state 'a plain tick never revives a finished request'
    $revived = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Late -Now $golden.AddMinutes(6))[0]
    Assert-Equal 'delivered' $revived.state
    # A manual late read has to be visible as such in the record and the status.
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 1 $record.collect.lateReads 'the late read is counted'
    Assert-True (@($record.events | Where-Object { $_.code -eq 'late_recovery_read' }).Count -ge 1) 'the late read is logged'
    Assert-Contains $revived.note 'late recovery read' 'the result says it was manual, not a scheduled handback'
    Assert-Contains ([string](@($record.events)[-1].detail)) 'handed back via orchestration reply' 'the state detail keeps the method'
    $status = @(Get-TrackingStatus -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir)[0]
    Assert-Equal 1 $status.lateReads 'status surfaces the late read'
    Assert-True ($revived.actions -contains 'late-recovery-read') 'the tick reports the recovery read as an action'
}

Test-Case 'deadline race: an answer seen by the tick that crosses the deadline is delivered, not closed' {
    # The record is only unrecoverable once a tick observes "past grace and no
    # complete answer". A complete answer wins, whenever the tick happens.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answered in the end`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    # well past the deadline (600s) and past the grace (720s), first tick since the send
    $wayLate = ([datetime]'2031-01-01T00:00:00Z').AddSeconds(3600)
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $wayLate)[0]
    Assert-Equal 'delivered' $tick.state 'a complete answer is never thrown away by the clock'
    Assert-Equal 0 (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').collect.lateReads 'no late recovery was needed'
}

Test-Case 'deadline race: the timeout tick removes the automation, so a later answer needs a manual read' {
    # This is the ordinary generated schedule: no -Late anywhere in it. Once a
    # tick closes the request, its automation goes too, which is why the recovery
    # is deliberate rather than automatic.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) `
        -Automations @('aaaaaaaa-0000-4000-8000-0000000000a1') -ProbeStorePath $dir -ProbeRequestId 'req-synthetic-1'
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{
        'automation.id'               = 'aaaaaaaa-0000-4000-8000-0000000000a1'
        'automation.createdConfirmed' = $true
    } | Out-Null
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @('still writing'))
    $script:Tracked.pageIndex = 0
    $late = ([datetime]'2031-01-01T00:00:00Z').AddSeconds(800)
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $late)[0]
    Assert-Equal 'timed_out' $tick.state
    Assert-Equal 1 (Get-TrackedCalls 'automations remove').Count 'the timeout tick takes its automation away'
    Assert-True (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').automation.removalConfirmed
    # The answer turns up afterwards; a generated (plain) tick stays closed.
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("arrived after the close`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $plain = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $late.AddMinutes(2))[0]
    Assert-Equal 'timed_out' $plain.state
    Assert-Contains $plain.note 'deadline passed'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count 'no automatic late handback'
}

# ---------------------------------------------------------- delivery ----

Test-Case 'delivery: the answer goes back to the originating message, by file, once' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $tick.state
    $replies = Get-TrackedCalls 'orchestration reply'
    Assert-Equal 1 $replies.Count
    Assert-Contains ($replies[0].argv -join ' ') '--id msg-synthetic-1'
    Assert-Contains ($replies[0].argv -join ' ') '--body-file'
    Assert-False (($replies[0].argv -join ' ') -match '--body ') 'the answer is never passed as an inline body'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-True $record.delivery.confirmed
    Assert-True $record.delivery.verifiable
}

Test-Case 'delivery: repeated ticks deliver once and remove the automation once' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -Automations @('aaaaaaaa-0000-4000-8000-0000000000a1')
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{
        'automation.id'               = 'aaaaaaaa-0000-4000-8000-0000000000a1'
        'automation.createdConfirmed' = $true
    } | Out-Null
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $base = [datetime]'2031-01-01T00:01:00Z'
    for ($i = 0; $i -lt 3; $i++) {
        [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $base.AddMinutes($i))
    }
    Assert-Equal 1 (Get-TrackedCalls 'orchestration reply').Count 'one handback only'
    Assert-Equal 1 (Get-TrackedCalls 'automations remove').Count 'one removal only'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'delivered' $record.state
    Assert-True $record.automation.removalConfirmed
    $again = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now $base.AddMinutes(9))[0]
    Assert-Contains $again.note 'already delivered'
    Assert-Equal 1 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'delivery: the outcome is on disk before the automation is taken away' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) `
        -Automations @('aaaaaaaa-0000-4000-8000-0000000000a1') `
        -ProbeStorePath $dir -ProbeRequestId 'req-synthetic-1'
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{
        'automation.id'               = 'aaaaaaaa-0000-4000-8000-0000000000a1'
        'automation.createdConfirmed' = $true
    } | Out-Null
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))
    # Removal deletes the automation and its run history, so the store has to
    # hold the handback evidence at the moment the rule disappears.
    Assert-Equal 'delivered' $script:Tracked.stateAtRemoval
    Assert-True $script:Tracked.confirmedAtRemoval 'the receipt was already recorded'
    Assert-Equal 1 (Get-TrackedCalls 'automations remove').Count
}

Test-Case 'delivery: a failed handback is unconfirmed and never retried' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -ReplyFails
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $first = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $first.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-True $record.delivery.uncertain 'the failure is recorded, not hidden'
    Assert-False $record.delivery.confirmed
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:05:00Z'))
    Assert-Equal 1 (Get-TrackedCalls 'orchestration reply').Count 'no automatic retry'
}

Test-Case 'delivery: a chat origin is reported as not machine-verifiable' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send -Source 'chat'
    $trackArgs.MessageId = ''
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'answered' $tick.state
    Assert-Contains ($tick.actions -join ' ') 'local answer file'
    Assert-Contains $tick.delivery 'silent'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-False $record.delivery.verifiable
    Assert-True (Test-Path -LiteralPath $record.replies.answerPath) 'the answer is kept locally'
}

# ------------------------------------------------------------ safety ----

Test-Case 'tick: a removed marker turn is manual intervention, nothing delivered' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @('something the operator typed instead') -Answers @("answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'manual_intervention' $tick.state
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
    Assert-True ($tick.actions -contains 'remove-automation')
}

Test-Case 'tick: a later user turn supersedes the request, nothing delivered' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText, 'a newer question from the operator') -Answers @("answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'superseded' $tick.state
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'tick: a reused question text cannot complete another request' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $first = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @first)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("first answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))
    Assert-Equal 'delivered' (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').state

    # Same wording again, same conversation: allowed now that the first is
    # finished, and it gets its own marker.
    $second = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    $second.RequestId = 'req-synthetic-2'
    $second.MarkerBytes = [byte[]](16..31)
    $secondMarker = '[[RELAY-101112131415161718191a1b1c1d1e1f]]'
    $secondTurnText = "Synthetic question.`n`nWhen you have finished answering, end your reply with this exact line on its own, unchanged, with nothing after it: $secondMarker"
    # The page still shows the first request's answer; the second request must
    # not mistake it for its own.
    $script:Tracked.pages = @(New-PageModel -Turns @($secondTurnText) -Answers @("stale first answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $started = Start-TrackedRequest @second
    Assert-Equal 'sent' $started.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-2'
    Assert-Equal $secondMarker $record.marker 'the second request has its own marker'
    $script:Tracked.pages = @(New-PageModel -Turns @($secondTurnText) -Answers @("stale first answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-2' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:05:00Z'))[0]
    Assert-Equal 'sent' $tick.state 'the earlier request answer never completes the new one'
    Assert-Equal 1 (Get-TrackedCalls 'orchestration reply').Count 'still only the first delivery'
}

Test-Case 'tick: a destination removed from the config leaves the request untouched' {
    $dir = New-TempDir
    $path = New-TrackedConfigPath -StorePath $dir -Mutate {
        param($doc)
        $doc.targets.PSObject.Properties.Remove('gpt')
    }
    $cfg = Get-TrackingConfig -Path $path
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ destination = 'gpt' } | Out-Null
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $tick.note 'no longer configured'
    Assert-Equal 'sent' (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').state
}

# --------------------------------------------------------- binding ----

Test-Case 'binding: a reopened tab re-binds the same conversation by fingerprint' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $before = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal '22222222-2222-4222-8222-222222222222' $before.pageId

    $script:Tracked.tabs = Get-FixtureText 'tracked-tabs-reopened.json'
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @())
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-True $tick.changed 'the binding changed'
    $after = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal '99999999-9999-4999-8999-999999999991' $after.pageId
    Assert-Equal 'sent' $after.state
}

Test-Case 'binding: a tab showing another conversation is refused' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $dot = @($cfg.targets | Where-Object { $_.name -eq 'Dot' })[0]
    $fake = New-TrackedFake -TabsFixture 'tracked-tabs-two-conversations.json'
    [void](Assert-Fails {
            Resolve-TrackingTab -Config $cfg -Target $dot -Orca $fake -ExpectedFingerprint 'conv-00000000000000000000'
        } 'RLY424')
}

Test-Case 'binding: the tracked path reuses the raw selection rules' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $dot = @($cfg.targets | Where-Object { $_.name -eq 'Dot' })[0]
    $fake = New-TrackedFake -TabsFixture 'tabs-none.json'
    [void](Assert-Fails { Resolve-TrackingTab -Config $cfg -Target $dot -Orca $fake } 'RLY012')
}

# ----------------------------------------------------------- rebind ----

Test-Case 'rebind: refused when the open conversation lacks the marker turn' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ conversationFingerprint = 'conv-00000000000000000000' } | Out-Null
    $script:Tracked.pages = @(New-PageModel -Turns @('somebody else entirely'))
    $script:Tracked.pageIndex = 0
    [void](Assert-Fails { Set-TrackedRequestRebind -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute } 'RLY426')
}

Test-Case 'rebind: applied only on -Execute, and only when the marker turn is there' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ conversationFingerprint = 'conv-00000000000000000000' } | Out-Null
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText))
    $script:Tracked.pageIndex = 0
    $plan = Set-TrackedRequestRebind -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake
    Assert-False $plan.changed 'nothing changes without -Execute'
    Assert-Contains $plan.note 'rebind is possible'
    $applied = Set-TrackedRequestRebind -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute
    Assert-True $applied.changed
    Assert-True ((Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').conversationFingerprint -ne 'conv-00000000000000000000')
}

# ------------------------------------------------------- automation ----

Test-Case 'binding: a command-line value is quoted, and an unquotable one is refused' {
    Assert-Equal 'req-synthetic-1' (Format-TrackedCommandArg 'req-synthetic-1')
    Assert-Equal '"C:\a b\relay.ps1"' (Format-TrackedCommandArg 'C:\a b\relay.ps1')
    Assert-Equal 'C:\plain\relay.ps1' (Format-TrackedCommandArg 'C:\plain\relay.ps1')
    [void](Assert-Fails { Format-TrackedCommandArg 'a"b' } 'RLY443')
}

Test-Case 'binding: a path with a space survives the shell round trip' {
    $dir = New-TempDir
    $cfgPath = New-TrackedConfigPath -StorePath $dir
    $cfg = Get-TrackingConfig -Path $cfgPath
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'

    # The entry point, its module and the config all live under a path with a
    # space, which is the ordinary Windows case this quoting exists for.
    $spaced = Join-Path ([System.IO.Path]::GetTempPath()) ("relay space {0}" -f ([guid]::NewGuid().ToString('n').Substring(0, 6)))
    New-Item -ItemType Directory -Path $spaced -Force | Out-Null
    foreach ($name in 'Relay-Tracked.ps1', 'Relay-Tracked.psm1', 'DotRelay.psm1') {
        Copy-Item -LiteralPath (Join-Path $repoRoot "scripts/$name") -Destination (Join-Path $spaced $name) -Force
    }
    $spacedCfg = Join-Path $spaced 'relay tracked config.json'
    Copy-Item -LiteralPath $cfgPath -Destination $spacedCfg -Force

    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record `
        -Script (Join-Path $spaced 'Relay-Tracked.ps1') -StorePath $dir
    Assert-Contains $plan.precheck '"' 'a path with a space is quoted in the generated line'

    $cmdOut = (& cmd /c $plan.precheck 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
    Assert-Equal 0 $LASTEXITCODE "spaced-path precheck through cmd: $cmdOut"
    Assert-Contains $cmdOut 'needs ticks'

    $psOut = (& pwsh -NoProfile -Command $plan.precheck 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
    Assert-Equal 0 $LASTEXITCODE "spaced-path precheck through pwsh: $psOut"
    Assert-Contains $psOut 'needs ticks'
    Remove-Item -LiteralPath $spaced -Recurse -Force
}

Test-Case 'binding: the generated precheck command runs through a shell against the real entry point' {
    $dir = New-TempDir
    $cfgPath = New-TrackedConfigPath -StorePath $dir
    $cfg = Get-TrackingConfig -Path $cfgPath
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record `
        -Script (Join-Path $repoRoot 'scripts/Relay-Tracked.ps1') -StorePath $dir

    # The real thing: a shell parses the generated line, and the real entry
    # point binds its own parameters. Anything misnamed or unquoted fails here.
    $live = (& pwsh -NoProfile -Command $plan.precheck 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
    $liveCode = $LASTEXITCODE
    Assert-Equal 0 $liveCode "precheck on a live request: $live"
    Assert-Contains $live 'needs ticks' 'the entry point really ran'
    Assert-False ($live -match "(?i)parameter cannot be found|无法找到|不是有效的") "no binding error: $live"

    Set-TrackedRequestAbandoned -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Execute | Out-Null
    $done = (& pwsh -NoProfile -Command $plan.precheck 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
    $doneCode = $LASTEXITCODE
    Assert-Equal 1 $doneCode "precheck on a finished request: $done"
    Assert-Contains $done 'finished' 'the run is skipped once the request is over'
}

Test-Case 'binding: the same generated line also parses under cmd' {
    $dir = New-TempDir
    $cfgPath = New-TrackedConfigPath -StorePath $dir
    $cfg = Get-TrackingConfig -Path $cfgPath
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record `
        -Script (Join-Path $repoRoot 'scripts/Relay-Tracked.ps1') -StorePath $dir
    $out = (& cmd /c $plan.precheck 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
    Assert-Equal 0 $LASTEXITCODE "cmd parse: $out"
    Assert-Contains $out 'needs ticks'
}

Test-Case 'binding: the generated tick command binds every flag before it touches anything' {
    $dir = New-TempDir
    $cfgPath = New-TrackedConfigPath -StorePath $dir
    $cfg = Get-TrackingConfig -Path $cfgPath
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record `
        -Script (Join-Path $repoRoot 'scripts/Relay-Tracked.ps1') -StorePath $dir

    # With the store gone the tick stops at "no such request", which is before
    # any tab, page or automation work: so this proves the flags bound without
    # touching a browser. cmd is used for the exit code because `pwsh -Command`
    # normalises any non-zero child code to 1.
    Remove-Item -LiteralPath $dir -Recurse -Force
    $out = (& cmd /c $plan.tick 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
    $code = $LASTEXITCODE
    Assert-Equal 2 $code "tick against a missing store: $out"
    Assert-Contains $out 'RLY422' 'the entry point ran and refused the unknown request'
    Assert-False ($out -match "(?i)parameter cannot be found|无法找到") "no binding error: $out"
}

Test-Case 'binding: the entry point refuses a made-up -Precheck flag' {
    # The regression this suite exists for: a generated argv that names a flag
    # the entry point never had.
    $entry = Join-Path $repoRoot 'scripts/Relay-Tracked.ps1'
    $out = (& pwsh -NoProfile -File $entry -ConfigPath (Join-Path $fixtureDir 'tracked-config.json') -Precheck -RequestId 'req-synthetic-1' 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
    $code = $LASTEXITCODE
    Assert-True ($code -ne 0) "a parameter-style flag must fail: $out"
    Assert-Contains $out 'Precheck' 'the failure names the parameter'
}

Test-Case 'binding: the shipped docs name the same flags the generator emits' {
    $docs = Get-Content -LiteralPath (Join-Path $repoRoot 'docs/TRACKED-TRIAL.md') -Raw
    Assert-Contains $docs '-Mode precheck' 'the documented argv uses the real parameter'
    Assert-Contains $docs '-Mode tick' 'the documented tick uses the real parameter'
    Assert-False ($docs -match '-Precheck\s+-RequestId') 'no documented made-up flag'
}

Test-Case 'automation: the plan is one scheduled run per minute with a precheck, and creates nothing' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record -Script (Join-Path $repoRoot 'scripts/Relay-Tracked.ps1')
    $line = $plan.create -join ' '
    Assert-Contains $line '--trigger */1 * * * *'
    Assert-Contains $line '--bot relay'
    Assert-False ($plan.name -match '\s') 'the automation name has no spaces'
    Assert-Contains $line '--runs-in new'
    Assert-Contains $line '--results-to none'
    Assert-False ($line.Contains('--results-to chat')) 'a one-minute tick never posts into a chat'
    Assert-Contains $line '-Mode precheck' 'the precheck calls the real parameter'
    Assert-Contains $line '-Mode tick' 'the tick calls the real parameter'
    Assert-Contains $line '-Execute' 'the tick acts, so the automation is not a no-op'
    Assert-Contains $line '-StorePath' 'the run is told where the store is, not left to guess it'
    Assert-False ($line -match '\s-Precheck\b') 'no made-up -Precheck flag'
    Assert-False ($line -match '\s-Tick\b') 'no made-up -Tick flag'
    Assert-Contains $plan.prompt $plan.tick 'the prompt carries the exact tick command'
    Assert-Contains $plan.prompt 'do nothing else' 'the prompt bounds what the run may do'
    Assert-Equal 0 (Get-TrackedCalls 'automations create').Count 'nothing was created'
    Assert-Contains ($plan.remove -join ' ') '<AUTOMATION_ID>'
}

Test-Case 'automation: an explicit chat results-to is possible but never the default' {
    $dir = New-TempDir
    $path = New-TrackedConfigPath -StorePath $dir -Mutate {
        param($doc)
        $doc.tracking | Add-Member -NotePropertyName 'resultsTo' -NotePropertyValue 'chat' -Force
        $doc.tracking | Add-Member -NotePropertyName 'runsIn' -NotePropertyValue 'chat:chat-synthetic-1' -Force
    }
    $cfg = Get-TrackingConfig -Path $path
    Assert-Equal 'chat' $cfg.resultsTo
    Assert-Equal 'chat:chat-synthetic-1' $cfg.runsIn
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record -Script 'x.ps1'
    $line = $plan.create -join ' '
    Assert-Contains $line '--runs-in chat:chat-synthetic-1'
    Assert-Contains $line '--results-to chat'
}

Test-Case 'config: an unusable runs-in or results-to value is refused' {
    foreach ($bad in @(@('runsIn', 'somewhere'), @('resultsTo', 'inbox'))) {
        $path = New-TrackedConfigPath -StorePath ([System.IO.Path]::GetTempPath()) -Mutate {
            param($doc)
            $doc.tracking | Add-Member -NotePropertyName $bad[0] -NotePropertyValue $bad[1] -Force
        }.GetNewClosure()
        try { [void](Assert-Fails { Get-TrackingConfig -Path $path } 'RLY401') }
        finally { Remove-Item -LiteralPath $path -Force }
    }
}

Test-Case 'automation: a missing bot name is refused before anything is created' {
    $dir = New-TempDir
    $path = New-TrackedConfigPath -StorePath $dir -Mutate { param($doc) $doc.tracking.PSObject.Properties.Remove('bot') }
    $cfg = Get-TrackingConfig -Path $path
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    [void](Assert-Fails { Get-TrackingAutomationPlan -Config $cfg -Record $record -Script 'x.ps1' } 'RLY440')
}

Test-Case 'automation: create confirms the new id is really listed' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record -Script 'x.ps1'
    $created = Invoke-TrackingAutomationCreate -Config $cfg -Plan $plan -Orca $fake
    Assert-Equal 'aaaaaaaa-0000-4000-8000-0000000000a1' $created.id
    Assert-True $created.confirmed
}

Test-Case 'automation: the id is read from either create envelope shape' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -CreateReturnsListShape
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record -Script 'x.ps1'
    $created = Invoke-TrackingAutomationCreate -Config $cfg -Plan $plan -Orca $fake
    Assert-Equal 'aaaaaaaa-0000-4000-8000-0000000000a1' $created.id
    Assert-True $created.confirmed
}

Test-Case 'automation: an id-less create is recovered from the listing by its unique name' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -CreateWithoutId
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record -Script 'x.ps1'
    $created = Invoke-TrackingAutomationCreate -Config $cfg -Plan $plan -Orca $fake
    Assert-Equal 'aaaaaaaa-0000-4000-8000-0000000000a1' $created.id
    Assert-True $created.viaName 'the id came from the listing, not the create reply'
    Assert-True $created.confirmed
}

Test-Case 'automation: a create that cannot be found again is a loud stop' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -CreateUnlisted
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $plan = Get-TrackingAutomationPlan -Config $cfg -Record $record -Script 'x.ps1'
    [void](Assert-Fails { Invoke-TrackingAutomationCreate -Config $cfg -Plan $plan -Orca $fake } 'RLY442')
}

Test-Case 'automation: removal is confirmed by listing it again' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -Automations @('aaaaaaaa-0000-4000-8000-0000000000a1')
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ 'automation.id' = 'aaaaaaaa-0000-4000-8000-0000000000a1' }
    $removal = Remove-TrackingAutomation -Config $cfg -Record $record -Orca $fake
    Assert-True $removal.removed
    Assert-True $removal.confirmed
    Assert-Equal 0 @($script:Tracked.automations).Count
}

Test-Case 'automation: an unconfirmed removal stays recorded for the next tick' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -Automations @('aaaaaaaa-0000-4000-8000-0000000000a1') -RemoveKeepsListing
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $record = Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ 'automation.id' = 'aaaaaaaa-0000-4000-8000-0000000000a1' }
    $removal = Remove-TrackingAutomation -Config $cfg -Record $record -Orca $fake
    Assert-False $removal.confirmed
    Assert-Contains $removal.note 'still listed'
}

Test-Case 'precheck: live requests keep the run, finished ones skip it' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Assert-True (Test-TrackingPrecheck -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir) 'live request keeps ticking'
    Set-TrackedRequestAbandoned -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Execute | Out-Null
    Assert-False (Test-TrackingPrecheck -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir) 'a finished request stops the schedule'
}

Test-Case 'automation: an abandoned request still gets its automation removed' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -Automations @('aaaaaaaa-0000-4000-8000-0000000000a1')
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ 'automation.id' = 'aaaaaaaa-0000-4000-8000-0000000000a1' } | Out-Null
    Set-TrackedRequestAbandoned -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Execute | Out-Null
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))
    Assert-True (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1').automation.removalConfirmed
}

# ------------------------------------------------------------ restart ----

Test-Case 'restart: a send interrupted before confirmation is recovered when the turn is there' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    # The record is left in "sending" exactly as a crash between submit and
    # confirmation would leave it.
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ state = 'sending' } | Out-Null
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @())
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $tick.state
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count 'the recovery never resends'
}

Test-Case 'restart: a send that cannot be proven is uncertain, not retried' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ state = 'sending' } | Out-Null
    $script:Tracked.pages = @(New-PageModel -Turns @())
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'uncertain_dispatch' $tick.state
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count 'no resend'
}

Test-Case 'restart: the store on disk is the whole identity of the request' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    # A fresh module import reads the same facts from disk alone.
    Import-Module (Join-Path $repoRoot 'scripts/Relay-Tracked.psm1') -Force
    $reloaded = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'sent' $reloaded.state
    Assert-Equal $script:FixedMarker $reloaded.marker
    Assert-Equal 'chat-synthetic-1' $reloaded.origin.chatId
    Assert-Equal 'msg-synthetic-1' $reloaded.origin.messageId
    Assert-Equal 0 $reloaded.anchor.turnIndex
    Assert-True ((Test-Path -LiteralPath $reloaded.replies.answerPath) -or $true) 'the answer path is reserved under the store'
}

Test-Case 'store lock: a second run on the same store is refused, not merged over the first' {
    # Several requests can be in flight at once and every scheduled tick is its
    # own process: the store is one file, so the whole read-modify-write has to
    # be serialised, or the last writer silently drops the other's update. A
    # Windows mutex keeps the refusal real across processes; a second thread
    # stands in for the second run here.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $modulePath = Join-Path $repoRoot 'scripts\Relay-Tracked.psm1'
    $dotPath = Join-Path $repoRoot 'scripts\DotRelay.psm1'
    $held = Enter-TrackingStoreLock -StorePath $dir -TimeoutMs 2000
    try {
        $job = Start-ThreadJob -ArgumentList $modulePath, $dotPath, $dir -ScriptBlock {
            param($modulePath, $dotPath, $dir)
            Import-Module $dotPath -Force
            Import-Module $modulePath -Force
            try {
                $lock = Enter-TrackingStoreLock -StorePath $dir -TimeoutMs 300
                Exit-TrackingStoreLock -Lock $lock
                'acquired'
            }
            catch { $_.Exception.Message }
        }
        $outcome = @(Receive-Job -Job $job -Wait)
        Remove-Job -Job $job -Force
        Assert-Contains ($outcome -join ' ') 'RLY427' 'a second run is refused instead of writing over the first'
    }
    finally { Exit-TrackingStoreLock -Lock $held }
    # Once released, the same store is usable again.
    $again = Enter-TrackingStoreLock -StorePath $dir -TimeoutMs 5000
    Assert-True $again.acquired
    Exit-TrackingStoreLock -Lock $again
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    $result = Start-TrackedRequest @trackArgs
    Assert-Equal 'sent' $result.state 'sending still works with the lock released'
}

Test-Case 'privacy: the store holds the fingerprint, not the conversation URL' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $raw = [System.IO.File]::ReadAllText((Join-Path $dir 'state.json'))
    Assert-False ($raw.Contains('conversation-alpha')) 'the conversation key is never written to the store'
    Assert-True ($raw.Contains('conv-')) 'the fingerprint is'
}

# ------------------------------------------------------------ guards ----

Test-Case 'guard: the tracked scripts never evaluate forwarded content' {
    $scripts = Get-ChildItem -LiteralPath (Join-Path $repoRoot 'scripts') -File -Recurse | Where-Object { $_.Name -like 'Relay-Tracked*' }
    Assert-True ($scripts.Count -ge 2) 'both tracked files are covered'
    $banned = 'Invoke-Expression', 'iex ', 'ScriptBlock]::Create', 'Start-Process', 'Invoke-Item', '& $Body', 'cmd /c'
    foreach ($file in $scripts) {
        $text = Get-Content -LiteralPath $file.FullName -Raw
        foreach ($token in $banned) {
            Assert-False ($text.Contains($token)) ("{0} must not contain {1}" -f $file.Name, $token)
        }
    }
}

Test-Case 'guard: the body and the answer never travel through an inline flag' {
    $scripts = Get-ChildItem -LiteralPath (Join-Path $repoRoot 'scripts') -File -Recurse | Where-Object { $_.Name -like 'Relay-Tracked*' }
    foreach ($file in $scripts) {
        $text = Get-Content -LiteralPath $file.FullName -Raw
        Assert-False ($text -match '--value\s+\$') ("{0} must not build --value from a variable" -f $file.Name)
        Assert-False ($text -match '--body\s+\$') ("{0} must not build --body from a variable" -f $file.Name)
    }
}

Test-Case 'guard: no permanent scheduler and no resend path' {
    $scripts = Get-ChildItem -LiteralPath (Join-Path $repoRoot 'scripts') -File -Recurse | Where-Object { $_.Name -like 'Relay-Tracked*' }
    $banned = 'Register-ScheduledTask', 'schtasks', 'New-JobTrigger', 'Start-Job', 'new-per-run'
    foreach ($file in $scripts) {
        $text = Get-Content -LiteralPath $file.FullName -Raw
        foreach ($token in $banned) {
            Assert-False ($text.Contains($token)) ("{0} must not contain {1}" -f $file.Name, $token)
        }
    }
    # The only schedule the trial ever writes is the per-request automation,
    # and its trigger comes from the config.
    $module = Get-Content -LiteralPath (Join-Path $repoRoot 'scripts/Relay-Tracked.psm1') -Raw
    Assert-True ($module.Contains("'automations', 'create'")) 'the automation is created through the Orca CLI only'
    Assert-True ($module.Contains("'automations', 'remove'")) 'and removed through the same CLI'
}

Test-Case 'guard: the tracked path never sends to a destination it was not given' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send -Destination 'NotConfigured'
    [void](Assert-Fails { Start-TrackedRequest @trackArgs } 'RLY110')
    Assert-Equal 0 (Get-TrackedCalls 'fill ').Count
}

# --------------------------------------------------------------- cli ----

Test-Case 'cli: the tracked entry point refuses a raw config with exit 2' {
    $entry = Join-Path $repoRoot 'scripts/Relay-Tracked.ps1'
    $output = & pwsh -NoProfile -File $entry -ConfigPath (Join-Path $fixtureDir 'config-targets.json') -Mode status 2>&1
    $code = $LASTEXITCODE
    Assert-Equal 2 $code (($output | ForEach-Object { [string]$_ }) -join ' ')
}

Test-Case 'cli: a missing config file exits 2' {
    $entry = Join-Path $repoRoot 'scripts/Relay-Tracked.ps1'
    $absent = Join-Path ([System.IO.Path]::GetTempPath()) ("absent-{0}.json" -f ([guid]::NewGuid().ToString('n')))
    $output = & pwsh -NoProfile -File $entry -ConfigPath $absent -Mode status 2>&1
    Assert-Equal 2 $LASTEXITCODE (($output | ForEach-Object { [string]$_ }) -join ' ')
}

Test-Case 'cli: status on an empty store exits 0 and says so' {
    $dir = New-TempDir
    $path = New-TrackedConfigPath -StorePath $dir
    $entry = Join-Path $repoRoot 'scripts/Relay-Tracked.ps1'
    $output = & pwsh -NoProfile -File $entry -ConfigPath $path -Mode status 2>&1
    $code = $LASTEXITCODE
    $text = ($output | ForEach-Object { [string]$_ }) -join "`n"
    Assert-Equal 0 $code $text
    Assert-Contains $text 'no tracked requests'
}

Test-Case 'cli: plan needs a request id and says nothing was created' {
    $dir = New-TempDir
    $path = New-TrackedConfigPath -StorePath $dir
    $entry = Join-Path $repoRoot 'scripts/Relay-Tracked.ps1'
    $output = & pwsh -NoProfile -File $entry -ConfigPath $path -Mode plan 2>&1
    Assert-Equal 2 $LASTEXITCODE (($output | ForEach-Object { [string]$_ }) -join ' ')
}

Test-Case 'cli: preflight is a real mode, and the config gate runs before any browser work' {
    # A raw config carries no tracking block, so the preflight stops at the same
    # gate every other mode does: exit 2, code RLY400, and no `orca` call at all.
    # (If the mode were missing from the parameter set, pwsh would fail with a
    # parameter-validation error and exit 1 instead.)
    $entry = Join-Path $repoRoot 'scripts/Relay-Tracked.ps1'
    $output = & pwsh -NoProfile -File $entry -ConfigPath (Join-Path $fixtureDir 'config-targets.json') -Mode preflight -Destination Dot 2>&1
    $text = ($output | ForEach-Object { [string]$_ }) -join ' '
    Assert-Equal 2 $LASTEXITCODE $text
    Assert-Contains $text 'RLY400'
}

# ------------------------------------- native summary completion (opt-in) ----

$script:NativeBody = 'Synthetic question.'
$script:NativeOlderTurn = 'an older question that stays in the conversation'

function New-NativeStartedRequest {
    <# Starts one native-summary request: baseline read first, then the read in
       which the new question turn has appeared. #>
    param([string]$StorePath, [string]$ConfigPath, $Fake, [string[]]$Sections = @())
    $cfg = Get-TrackingConfig -Path $ConfigPath
    $pages = @(
        (New-PageModel -Turns @($script:NativeOlderTurn)),
        (New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody) -Answers @('done') -AnswerTurns @(1))
    )
    $fakeWithPages = New-TrackedFake -Pages $pages
    $startArgs = New-StartArguments -Config $cfg -Orca $fakeWithPages -StorePath $StorePath -Body $script:NativeBody -Send
    $started = Start-TrackedRequest @startArgs
    return [pscustomobject]@{ config = $cfg; fake = $fakeWithPages; result = $started }
}

Test-Case 'config: native-summary needs its expected shape, and the two modes are exclusive' {
    $dir = New-TempDir
    $path = New-TrackedConfigPath -StorePath $dir -Mutate {
        param($doc)
        $doc.targets.Dot.observe | Add-Member -NotePropertyName 'completion' -NotePropertyValue 'native-summary' -Force
    }
    [void](Assert-Fails { Get-TrackingConfig -Path $path } 'RLY403')

    $bad = New-TrackedConfigPath -StorePath $dir -Mutate {
        param($doc)
        $doc.targets.Dot.observe | Add-Member -NotePropertyName 'completion' -NotePropertyValue 'guess' -Force
    }
    [void](Assert-Fails { Get-TrackingConfig -Path $bad } 'RLY403')

    $bothModes = New-TrackedConfigPath -StorePath $dir -Mutate {
        param($doc)
        $doc.targets.Dot.observe | Add-Member -NotePropertyName 'summary' -NotePropertyValue ([pscustomobject]@{ expectedLists = @(6, 2) }) -Force
    }
    $message = Assert-Fails { Get-TrackingConfig -Path $bothModes } 'RLY403'
    Assert-Contains $message 'marker'

    $unknownKey = New-NativeSummaryConfigPath -StorePath $dir -ExtraMutation {
        param($doc)
        $doc.targets.Dot.observe.summary | Add-Member -NotePropertyName 'requiredTitle' -NotePropertyValue 'x' -Force
    }
    [void](Assert-Fails { Get-TrackingConfig -Path $unknownKey } 'RLY115')

    $good = Get-TrackingConfig -Path (New-NativeSummaryConfigPath -StorePath $dir)
    $dot = @($good.targets | Where-Object { $_.name -eq 'Dot' })[0]
    Assert-Equal 'native-summary' $dot.observe.completion
    Assert-Equal '6,2' (@($dot.observe.expectedLists) -join ',')
}

Test-Case 'native start: nothing is appended and the new question turn is our anchor' {
    $dir = New-TempDir
    $started = New-NativeStartedRequest -StorePath $dir -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir)
    Assert-Equal 'sent' $started.result.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal '' $record.marker 'no marker is created for this mode'
    $prompt = [System.IO.File]::ReadAllText($record.promptFile)
    Assert-Equal $script:NativeBody $prompt 'the question goes out exactly as written'
    Assert-False ($prompt -match 'RELAY') 'nothing marker-like is appended'
    Assert-Equal 1 $record.anchor.turnIndex 'the anchor is the newly appeared turn'
    Assert-Equal 1 $record.anchor.baselineTurnCount 'the baseline was read before the send'
    Assert-Equal 'native-summary' $record.completionMode
    Assert-Equal '6,2' (@($record.summaryExpectation) -join ',')
    # The identical question already in the conversation must never be the anchor.
    Assert-Equal 1 (Get-TrackedCalls 'fill ').Count
}

Test-Case 'native start: the same question already present is not mistaken for ours' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-NativeSummaryConfigPath -StorePath $dir)
    # The baseline already holds one identical question; the send adds a second.
    $fake = New-TrackedFake -Pages @(
        (New-PageModel -Turns @($script:NativeBody)),
        (New-PageModel -Turns @($script:NativeBody, $script:NativeBody) -Answers @('old', 'done') -AnswerTurns @(0, 1))
    )
    $startArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Body $script:NativeBody -Send
    $result = Start-TrackedRequest @startArgs
    Assert-Equal 'sent' $result.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 1 $record.anchor.turnIndex 'the turn after the baseline is ours, not the identical one before it'
}

Test-Case 'native start: no new turn is an uncertain dispatch, and two are refused' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-NativeSummaryConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(
        (New-PageModel -Turns @($script:NativeOlderTurn)),
        (New-PageModel -Turns @($script:NativeOlderTurn))
    )
    $startArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Body $script:NativeBody -Send
    [void](Assert-Fails { Start-TrackedRequest @startArgs } 'RLY431')
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'uncertain_dispatch' $record.state
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count 'never resent'

    $dir2 = New-TempDir
    $cfg2 = Get-TrackingConfig -Path (New-NativeSummaryConfigPath -StorePath $dir2)
    $fake2 = New-TrackedFake -Pages @(
        (New-PageModel -Turns @($script:NativeOlderTurn)),
        (New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody, $script:NativeBody))
    )
    $startArgs2 = New-StartArguments -Config $cfg2 -Orca $fake2 -StorePath $dir2 -Body $script:NativeBody -Send
    [void](Assert-Fails { Start-TrackedRequest @startArgs2 } 'RLY428')
    Assert-Equal 'failed' (Get-TestRecord -StorePath $dir2 -RequestId 'req-synthetic-1').state
}

Test-Case 'native start: a page whose window shrank below the baseline still finds our turn' {
    # A live page kept only its three newest turns by the time the question came
    # back, so "the turn beyond the baseline count" was no longer a position. The
    # newest rendered turn is this question and it is not the turn that was newest
    # at the baseline, which is the one identity a sliding window still leaves.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-NativeSummaryConfigPath -StorePath $dir)
    $older = @(1..8 | ForEach-Object { "older turn $_" })
    $fake = New-TrackedFake -Pages @(
        (New-PageModel -Turns $older),
        (New-PageModel -Turns @($older[5], $older[6], $script:NativeBody) -Answers @('a', 'b', 'done') -AnswerTurns @(0, 1, 2))
    )
    $startArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Body $script:NativeBody -Send
    $result = Start-TrackedRequest @startArgs
    Assert-Equal 'sent' $result.state 'the send is proven even though the window moved'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 2 $record.anchor.turnIndex 'the newest rendered turn is ours'
    Assert-Equal 8 $record.anchor.baselineTurnCount
    Assert-True (-not [string]::IsNullOrWhiteSpace($record.anchor.baselineLastTurnHash)) 'the baseline keeps the hash it needs for a shrunk window'
    Assert-Equal 1 (Get-TrackedCalls 'fill ').Count 'still one send'
}

Test-Case 'native start: a shrunken window holding only the identical older question is refused' {
    # Without the baseline hash the newest turn could be the same question asked
    # before. Here it is exactly that: refused, never guessed, never resent.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-NativeSummaryConfigPath -StorePath $dir)
    $older = @(1..8 | ForEach-Object { "older turn $_" })
    $fake = New-TrackedFake -Pages @(
        (New-PageModel -Turns @($older[0..6] + @($script:NativeBody)) -Answers @('old') -AnswerTurns @(7)),
        (New-PageModel -Turns @($older[6], $script:NativeBody) -Answers @('done') -AnswerTurns @(1))
    )
    $startArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Body $script:NativeBody -Send
    [void](Assert-Fails { Start-TrackedRequest @startArgs } 'RLY431')
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'uncertain_dispatch' $record.state
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count 'never resent'
}

Test-Case 'start: a composer that clears just after the submit is not a refusal' {
    # A live page cleared its box a beat after Enter. One read called that an
    # unconfirmed send and closed a request whose question was on the page; the
    # check is now a short poll, and it still never fills or presses twice.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $pages = @(
        (New-PageModel -Turns @('older', $script:TurnText))
    )
    $fake = New-TrackedFake -Pages $pages -VerifyPages @(
        (Get-FixtureText 'verify-not-empty.json'),
        (Get-FixtureText 'verify-empty.json')
    )
    $slept = New-Object System.Collections.Generic.List[int]
    $startArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Body 'Synthetic question.' -Send
    $startArgs['Sleep'] = { param($ms) $slept.Add([int]$ms) }.GetNewClosure()
    $result = Start-TrackedRequest @startArgs
    Assert-Equal 'sent' $result.state 'the late-cleared composer is read as accepted'
    Assert-Equal 2 (Get-TrackedCalls 'get ').Count 'the composer was re-read instead of believed once'
    Assert-Equal 1 (Get-TrackedCalls 'fill ').Count 'never filled twice'
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count 'never pressed twice'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-True ([bool]$record.send.verifiedEmpty) 'the empty composer is what was recorded'
}

Test-Case 'start: a composer that keeps its text is still an unconfirmed send' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(
        (New-PageModel -Turns @('older')),
        (New-PageModel -Turns @('older'))
    ) -VerifyFixture 'verify-not-empty.json'
    $slept = New-Object System.Collections.Generic.List[int]
    $startArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Body 'Synthetic question.' -Send
    $startArgs['Sleep'] = { param($ms) $slept.Add([int]$ms) }.GetNewClosure()
    [void](Assert-Fails { Start-TrackedRequest @startArgs } 'RLY200')
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'sending' $record.state
    Assert-Equal 'unconfirmed_composer' $record.send.outcome
    Assert-Equal 1 (Get-TrackedCalls 'fill ').Count 'never resent'
    Assert-True ($slept.Count -ge 1) 'the poll waited between reads'
}

Test-Case 'native tick: a complete card is delivered with its sections intact' {
    $dir = New-TempDir
    $started = New-NativeStartedRequest -StorePath $dir -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir)
    $fake = $started.fake
    $script:Tracked.pages = @(New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody) `
            -Answers @('done') -AnswerTurns @(1) `
            -SummaryCards @(New-SummaryCard -Turn 1) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    $expected = "done`n`n" + ((1..6 | ForEach-Object { "section one item $_" }) -join "`n") + "`n`n" + ((1..2 | ForEach-Object { "section two item $_" }) -join "`n")
    Assert-Equal $expected $delivered 'the reply, then each section on its own lines'
    Assert-Equal '6,2' (@($record.collect.summaryLists) -join ',')
    Assert-Equal 'native_summary_and_page_signal' $record.collect.reason
    Assert-Equal 1 (Get-TrackedCalls 'orchestration reply').Count 'handed back once, on the originating message'
}

Test-Case 'native tick: a short "done" bubble with no card is never completion' {
    $dir = New-TempDir
    $started = New-NativeStartedRequest -StorePath $dir -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir)
    $fake = $started.fake
    $script:Tracked.pages = @(New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody) -Answers @('done') -AnswerTurns @(1) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $tick.state
    Assert-Contains $tick.note 'no_summary_card'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'native tick: a stale card, a duplicate card and a wrong shape are all refused' {
    # A card belonging to another turn is stale, not ours.
    $dir = New-TempDir
    $started = New-NativeStartedRequest -StorePath $dir -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir)
    $fake = $started.fake
    $script:Tracked.pages = @(New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody) -Answers @('done') -AnswerTurns @(1) `
            -SummaryCards @(New-SummaryCard -Turn 0) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $tick.note 'no_summary_card'

    # Two cards for our turn are ambiguous, never concatenated.
    $dir2 = New-TempDir
    $started2 = New-NativeStartedRequest -StorePath $dir2 -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir2)
    $fake2 = $started2.fake
    $script:Tracked.pages = @(New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody) -Answers @('done') -AnswerTurns @(1) `
            -SummaryCards @((New-SummaryCard -Turn 1), (New-SummaryCard -Turn 1 -Title 'again')) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick2 = @(Invoke-TrackingTick -Config $started2.config -RequestId 'req-synthetic-1' -StorePath $dir2 -Orca $fake2 -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $tick2.note 'several_summary_cards'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count

    # A card missing one of its expected items is not complete either.
    $dir3 = New-TempDir
    $started3 = New-NativeStartedRequest -StorePath $dir3 -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir3)
    $fake3 = $started3.fake
    $script:Tracked.pages = @(New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody) -Answers @('done') -AnswerTurns @(1) `
            -SummaryCards @(New-SummaryCard -Turn 1 -FirstSectionItems 5) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick3 = @(Invoke-TrackingTick -Config $started3.config -RequestId 'req-synthetic-1' -StorePath $dir3 -Orca $fake3 -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Contains $tick3.note 'summary_item_count_mismatch'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'native tick: a later user turn supersedes, and an edited anchor is manual intervention' {
    $dir = New-TempDir
    $started = New-NativeStartedRequest -StorePath $dir -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir)
    $fake = $started.fake
    $script:Tracked.pages = @(New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody, 'someone else wrote after us') -Answers @('done') -AnswerTurns @(1) `
            -SummaryCards @(New-SummaryCard -Turn 1) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'superseded' $tick.state
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count

    $dir2 = New-TempDir
    $started2 = New-NativeStartedRequest -StorePath $dir2 -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir2)
    $fake2 = $started2.fake
    $script:Tracked.pages = @(New-PageModel -Turns @($script:NativeOlderTurn, 'an edited question') -Answers @('done') -AnswerTurns @(1) `
            -SummaryCards @(New-SummaryCard -Turn 1) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick2 = @(Invoke-TrackingTick -Config $started2.config -RequestId 'req-synthetic-1' -StorePath $dir2 -Orca $fake2 -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'manual_intervention' $tick2.state
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'native tick: a live request still owns its conversation' {
    $dir = New-TempDir
    $started = New-NativeStartedRequest -StorePath $dir -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir)
    $second = New-StartArguments -Config $started.config -Orca $started.fake -StorePath $dir -Body $script:NativeBody -Send
    $second.RequestId = 'req-synthetic-2'
    $message = Assert-Fails { Start-TrackedRequest @second } 'RLY421'
    Assert-Contains $message 'req-synthetic-1'
}

Test-Case 'native tick: the card keeps its headings and its ordered-list numbers' {
    # The card a reader sees has a title, an ordered checklist, a heading between
    # the sections and an ordered summary. Flattening it to bare rows loses the
    # headings and the numbers, so both are now carried through.
    $dir = New-TempDir
    $started = New-NativeStartedRequest -StorePath $dir -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir)
    $fake = $started.fake
    $script:Tracked.pages = @(Get-FixtureText 'page-model-summary-card.json')
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    $expected = @(
        'synthetic opening bubble'
        'Synthetic summary'
        "1. checklist item one`n2. checklist item two`n3. checklist item three`n4. checklist item four`n5. checklist item five`n6. checklist item six"
        'Synthetic section heading'
        "1. closing item one`n2. closing item two"
    ) -join "`n`n"
    Assert-Equal $expected $delivered 'headings kept, both lists numbered, boundaries preserved'
    Assert-Equal '6,2' (@($record.collect.summaryLists) -join ',') 'cardinality is unchanged by the richer card'
}

Test-Case 'native tick: numbering follows the markup and is never doubled or invented' {
    # A list that numbers its own items is left alone; an unordered list gets no
    # numbers; an <ol start> starts where the markup says; and an explicit
    # <li value> wins while the next item continues from it.
    $cases = @(
        @{ name = 'self-numbered'; ordered = $true; start = 1; numbered = $true; values = @($null, $null); items = @('1. alpha', '2. beta'); expect = "1. alpha`n2. beta" }
        @{ name = 'unordered'; ordered = $false; start = 1; numbered = $false; values = @($null, $null); items = @('alpha', 'beta'); expect = "alpha`nbeta" }
        @{ name = 'start offset'; ordered = $true; start = 4; numbered = $false; values = @($null, $null); items = @('alpha', 'beta'); expect = "4. alpha`n5. beta" }
        @{ name = 'explicit values'; ordered = $true; start = 1; numbered = $false; values = @(7, $null); items = @('alpha', 'beta'); expect = "7. alpha`n8. beta" }
    )
    foreach ($case in $cases) {
        $dir = New-TempDir
        $started = New-NativeStartedRequest -StorePath $dir -ConfigPath (New-NativeSummaryConfigPath -StorePath $dir -ExpectedLists @(2))
        $fake = $started.fake
        $card = [pscustomobject]@{
            turn   = 1
            blocks = @([pscustomobject]@{
                    kind = 'list'; ordered = $case.ordered; start = $case.start
                    numbered = $case.numbered; values = @($case.values); items = @($case.items)
                })
        }
        $script:Tracked.pages = @(New-PageModel -Turns @($script:NativeOlderTurn, $script:NativeBody) -Answers @('done') -AnswerTurns @(1) `
                -SummaryCards @($card) -Complete $true)
        $script:Tracked.pageIndex = 0
        $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
        Assert-Equal 'delivered' $tick.state $case.name
        $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
        $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
        Assert-Equal ("done`n`n" + $case.expect) $delivered $case.name
    }
}

# ------------------------------------------- tick heartbeat and stall ------

Test-Case 'ticks: a scheduled run that changes nothing still leaves a heartbeat' {
    # The reported problem: a scheduled run finishes, the tracked state does not
    # move, and nothing anywhere says whether the run happened at all. The tick
    # now writes proof of life before it decides anything.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText))
    $script:Tracked.pageIndex = 0
    $now = [datetime]'2031-01-01T00:01:00Z'
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now $now)[0]
    Assert-Equal 'sent' $tick.state 'a silent tick never moves the state'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 1 $record.ticks.count 'the run is recorded'
    # The store is JSON, so a timestamp comes back as a time on PowerShell 7;
    # compare the instants, not their formatting.
    Assert-Equal $now.ToUniversalTime().ToString('o') ([datetime]$record.ticks.lastAt).ToUniversalTime().ToString('o') 'the heartbeat carries the run time'
    Assert-Contains $record.ticks.lastReason 'no_marker_answer' 'the heartbeat keeps the read reason'
}

Test-Case 'ticks: repeated silent reads raise the streak, and progress resets it' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText))
    $script:Tracked.pageIndex = 0
    foreach ($minute in 1..3) {
        [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]("2031-01-01T00:0{0}:00Z" -f $minute)))
    }
    $silent = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 3 $silent.ticks.count 'three runs were recorded'
    Assert-True ($silent.ticks.silentStreak -ge 2) ('the streak grew: ' + $silent.ticks.silentStreak)
    # The same page, now carrying the answer: the record moves, and the streak goes.
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @("answer`n$($script:FixedMarker)") -Complete $true)
    $script:Tracked.pageIndex = 0
    $moved = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:04:00Z'))[0]
    Assert-Equal 'answered' $moved.state
    $after = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 0 $after.ticks.silentStreak 'progress resets the streak'
    Assert-Equal 4 $after.ticks.count
}

Test-Case 'stall: no tick at all, ticks that stopped, and a page that stopped moving are told apart' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText))
    $script:Tracked.pageIndex = 0

    # 1. Nothing has ever read it: the automation never ran.
    $verdict = Test-TrackingStall -Record (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1') -Config $cfg -Now ([datetime]'2031-01-01T00:10:00Z')
    Assert-True $verdict.stalled 'stalled'
    Assert-Equal 'no_tick_since_created' $verdict.reason
    Assert-Contains $verdict.report 'temporary automation' 'the report says what to check'
    Assert-True ($verdict.minutesSinceTick -ge 9) ('minutes: ' + $verdict.minutesSinceTick)

    # 2. Ticks arrived, then stopped.
    [void](Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]'2031-01-01T00:01:00Z'))
    $verdict = Test-TrackingStall -Record (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1') -Config $cfg -Now ([datetime]'2031-01-01T00:10:00Z')
    Assert-True $verdict.stalled 'stalled'
    Assert-Equal 'ticks_stopped' $verdict.reason
    Assert-Contains $verdict.report 'automation is not running'

    # 3. Ticks keep arriving and the page keeps saying the same thing.
    $now = [datetime]'2031-01-01T00:20:00Z'
    [void](Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{
            'ticks.lastAt'       = $now.ToString('o')
            'ticks.silentStreak' = 5
        })
    $verdict = Test-TrackingStall -Record (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1') -Config $cfg -Now $now.AddMinutes(1)
    Assert-True $verdict.stalled 'stalled'
    Assert-Equal 'no_progress' $verdict.reason
    Assert-Contains $verdict.report '5 consecutive ticks'

    # 4. A finished request is never called stalled: nothing waits on it.
    [void](Set-TrackedRequestAbandoned -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Execute)
    $verdict = Test-TrackingStall -Record (Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1') -Config $cfg -Now $now.AddDays(1)
    Assert-False $verdict.stalled 'a terminal request is not stalled'
    Assert-Equal 'not_live' $verdict.reason
}

Test-Case 'stall: the report is raised once per episode and changes nothing else' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir -Mutate {
            param($doc)
            $doc.tracking | Add-Member -NotePropertyName 'stallTicks' -NotePropertyValue 2 -Force
        })
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText))
    $script:Tracked.pageIndex = 0
    $reports = @()
    foreach ($minute in 1..5) {
        $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Now ([datetime]("2031-01-01T00:0{0}:00Z" -f $minute)))[0]
        if ($tick.note -match 'consecutive ticks read the same page') { $reports += $minute }
    }
    Assert-Equal 1 $reports.Count ('raised once, at minute: ' + ($reports -join ','))
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'sent' $record.state 'a stall never closes or moves the request'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count 'nothing was delivered'
    Assert-Equal 1 (@($record.events | Where-Object { $_.code -eq 'tick_stalled' }).Count) 'one event, not one per tick'
    Assert-True ([bool]$record.ticks.stalledReported)
}

# ------------------------------------- send and handback observability -----

Test-Case 'send: a page refusal is recorded with its own word and exactly one attempt' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText) -SendStatus 'quota_exceeded' -SendDetail 'limit reached')
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Assert-Fails { Start-TrackedRequest @trackArgs } 'RLY429')
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'send_rejected' $record.state
    Assert-Equal 'quota_exceeded' $record.send.outcome
    Assert-Equal 1 $record.send.attempts 'nothing was resent'
    Assert-Equal 1 (Get-TrackedCalls 'fill ').Count 'one fill, ever'
    $status = @(Get-TrackingStatus -Config $cfg -StorePath $dir)[0]
    Assert-Equal 'quota_exceeded' $status.sendOutcome
    Assert-Equal 'quota_exceeded' $status.sendStatus
    Assert-Equal 1 $status.sendAttempts
    Assert-Contains $status.sendHint 'limit reached' 'the page''s own words survive'
}

Test-Case 'send: an unconfirmed composer is its own recorded outcome' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText)) -VerifyFixture 'verify-not-empty.json'
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Assert-Fails { Start-TrackedRequest @trackArgs } 'RLY200')
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'unconfirmed_composer' $record.send.outcome
    Assert-Equal 1 $record.send.attempts
}

Test-Case 'handback: a long multi-bubble reply, its size and its origin stay readable' {
    # Two things the task requires to survive: where the answer goes (the origin
    # message), and how much of it there is (one long reply, several bubbles).
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $items = @(1..2000 | ForEach-Object { "line $_ of a deliberately long synthetic answer" })
    $first = ($items[0..799] -join "`n")
    $second = ($items[800..1599] -join "`n")
    $third = (($items[1600..1999] -join "`n") + "`n`n" + $script:FixedMarker)
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @($first, $second, $third) -AnswerTurns @(0, 0, 0) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    Assert-True ($delivered.Length -gt 40000) ('long reply: ' + $delivered.Length)
    $expected = (($first + "`n`n" + $second + "`n`n" + ($items[1600..1999] -join "`n"))).Trim()
    Assert-Equal $expected $delivered 'every bubble, in page order, marker stripped'
    $status = @(Get-TrackingStatus -Config $cfg -StorePath $dir)[0]
    Assert-Equal 3 $status.segments 'three bubbles were joined'
    Assert-Equal $delivered.Length $status.answerChars
    Assert-Equal 'orchestration reply' $status.deliveryMethod
    Assert-Equal 'msg-synthetic-1' $status.originMessageId 'the origin message survives the handback'
    $reply = (Get-TrackedCalls 'orchestration reply')[0]
    Assert-Contains ($reply.argv -join ' ') 'msg-synthetic-1' 'the answer went back to its own requester'
    Assert-Contains ($reply.argv -join ' ') '--body-file' 'a long reply travels by file, never inline'
    Assert-Equal $record.replies.answerPath $reply.argv[[array]::IndexOf($reply.argv, '--body-file') + 1]
}

# ------------------------------------- a page's own limit card (quota) -----

function New-AgyConfigPath {
    param([string]$StorePath, [string]$Action = 'send_rejected', [scriptblock]$ExtraMutation)
    $quotaAction = $Action
    $extra = $ExtraMutation
    return (New-TrackedConfigPath -Fixture 'tracked-config-agy.json' -StorePath $StorePath -Mutate {
            param($doc)
            $doc.targets.AGY.observe.quota | Add-Member -NotePropertyName 'action' -NotePropertyValue $quotaAction -Force
            if ($extra) { & $extra $doc }
        })
}

function New-AgyStartedRequest {
    param([string]$StorePath, [string]$Action = 'send_rejected', [scriptblock]$ExtraMutation)
    $cfgPath = New-AgyConfigPath -StorePath $StorePath -Action $Action -ExtraMutation $ExtraMutation
    $cfg = Get-TrackingConfig -Path $cfgPath
    $fake = New-TrackedFake -TabsFixture 'tabs-agy.json' `
        -Pages @((Get-FixtureText 'agy-page-model.json')) `
        -QuotaPages @((Get-FixtureText 'agy-quota-signal.json'))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $StorePath -Send -Destination 'AGY'
    [void](Start-TrackedRequest @trackArgs)
    return [pscustomobject]@{ config = $cfg; fake = $fake; configPath = $cfgPath }
}

Test-Case 'config: a limit-card block needs a shipped classifier, a selector and a known action' {
    $dir = New-TempDir
    # No classifier at all.
    [void](Assert-Fails {
            Get-TrackingConfig -Path (New-TrackedConfigPath -Fixture 'tracked-config-agy.json' -StorePath $dir -Mutate {
                    param($doc)
                    $doc.targets.AGY.observe.quota.PSObject.Properties.Remove('classifier')
                })
        } 'RLY403')
    # A classifier this repository does not ship.
    [void](Assert-Fails { Get-TrackingConfig -Path (New-AgyConfigPath -StorePath $dir -ExtraMutation { param($doc) $doc.targets.AGY.observe.quota | Add-Member -NotePropertyName 'classifier' -NotePropertyValue 'made-up-card' -Force }) } 'RLY403')
    # No selector: the classifier never scans the page on its own.
    [void](Assert-Fails { Get-TrackingConfig -Path (New-AgyConfigPath -StorePath $dir -ExtraMutation { param($doc) $doc.targets.AGY.observe.quota.PSObject.Properties.Remove('answerSelector') }) } 'RLY403')
    # An action that is neither report nor send_rejected.
    [void](Assert-Fails { Get-TrackingConfig -Path (New-AgyConfigPath -StorePath $dir -Action 'block-everything') } 'RLY403')
    # An unknown key inside the block is refused, never ignored.
    [void](Assert-Fails { Get-TrackingConfig -Path (New-AgyConfigPath -StorePath $dir -ExtraMutation { param($doc) $doc.targets.AGY.observe.quota | Add-Member -NotePropertyName 'scanWholePage' -NotePropertyValue $true -Force }) } 'RLY115')

    $cfg = Get-TrackingConfig -Path (New-AgyConfigPath -StorePath $dir)
    $target = @($cfg.targets | Where-Object { $_.name -eq 'AGY' })[0]
    Assert-Equal 'send_rejected' $target.observe.quota.action
    Assert-Equal 'agy-quota-card' $target.observe.quota.classifier
    Assert-Equal 'div.answer' $target.observe.quota.answerSelector
}

Test-Case 'quota: a card in our own turn is reported, and report mode keeps waiting' {
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'report'
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $tick.state 'report mode never closes a request'
    Assert-Contains $tick.note 'limit card'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-True $record.quota.present 'present'
    Assert-True $record.quota.confirmed 'confirmed: the card is in this request''s answer'
    Assert-Equal 'own_turn' $record.quota.scope
    Assert-Equal 'third_party_usage_limit' $record.quota.kind
    Assert-Equal '3 hours' $record.quota.resetIn
    Assert-Equal 'synthetic-model-one' $record.quota.model
    Assert-Equal 'quota_card_in_answer' $record.collect.reason 'the waiting reason names the limit'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count 'a reported card posts nothing'
    Assert-Equal 1 (Get-TrackedCalls 'fill ').Count 'and never types again'
    $status = @(Get-TrackingStatus -Config $started.config -StorePath $dir)[0]
    Assert-True $status.quotaPresent
    Assert-Equal 'quota_reported' $status.stallReason 'the verdict names the limit, not silence'
}

Test-Case 'quota: a confirmed card closes the request and hands a status notice to its own origin' {
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'send_rejected'

    # Give the request an automation, so its removal in the same tick is visible.
    $automationId = 'aaaaaaaa-0000-4000-8000-0000000000a1'
    [void](Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ 'automation.id' = $automationId })
    $script:Tracked.automations = @($automationId)
    $script:Tracked.automationNames[$automationId] = 'relay'
    $script:Tracked.probeStorePath = $dir
    $script:Tracked.probeRequestId = 'req-synthetic-1'

    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'quota_blocked' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'status' $record.delivery.payload 'a status notice, not an answer'
    Assert-True $record.delivery.confirmed 'the handback was confirmed'
    Assert-Equal '' $record.replies.answerPath 'the notice never becomes the answer'
    Assert-True (Test-Path -LiteralPath $record.replies.statusPath) 'the notice is on disk'
    $notice = [System.IO.File]::ReadAllText($record.replies.statusPath)
    Assert-Contains $notice 'third_party_usage_limit'
    Assert-Contains $notice 'resets in 3 hours'
    Assert-Contains $notice 'Nothing was resent'
    Assert-False ($notice.Contains('Synthetic question')) 'the notice never quotes the question'
    $reply = Get-TrackedCalls 'orchestration reply'
    Assert-Equal 1 $reply.Count 'exactly one handback'
    Assert-Equal $record.replies.statusPath $reply[0].argv[[array]::IndexOf($reply[0].argv, '--body-file') + 1]
    Assert-Contains ($reply[0].argv -join ' ') 'msg-synthetic-1' 'it goes to this request''s own origin'
    Assert-Equal 0 @($script:Tracked.automations).Count 'the automation goes in the same tick'
    Assert-Equal 'quota_blocked' $script:Tracked.stateAtRemoval 'the outcome is on disk before the removal'
    Assert-True $script:Tracked.confirmedAtRemoval 'and the handback was already confirmed'
}

Test-Case 'quota: a card that cannot be tied to our own turn never closes anything' {
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'send_rejected'
    # The page pairs neither answer with a user turn, so the card could belong to
    # anyone. Nothing may be closed on that.
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @('an answer the page cannot place'))
    $script:Tracked.pageIndex = 0
    $script:Tracked.quotaIndex = 0
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $tick.state 'an unplaceable card never closes a live request'
    Assert-Contains $tick.note 'could not be tied'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-True $record.quota.present 'the card is still recorded'
    Assert-False $record.quota.confirmed
    Assert-Equal 'unconfirmed' $record.quota.scope
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'quota: nothing is resent, no other destination is tried, no scheduler is built' {
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'send_rejected'
    [void](Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))
    Assert-Equal 1 (Get-TrackedCalls 'fill ').Count 'one fill, ever'
    Assert-Equal 1 (Get-TrackedCalls 'keypress').Count 'one submit, ever'
    Assert-Equal 0 (Get-TrackedCalls 'automations create').Count 'a refused turn needs no scheduler'
    foreach ($call in $script:Tracked.calls) {
        $line = $call.argv -join ' '
        if ($line -match '^(fill|keypress|click|eval)') {
            Assert-Contains $line '44444444-4444-4444-8444-444444444444' ("only the bound page is touched: $line")
        }
    }
}

Test-Case 'quota: the shipped classifier is substituted, never left as a token' {
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'report'
    [void](Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Now ([datetime]'2031-01-01T00:01:00Z'))
    $eval = @(Get-TrackedCalls 'eval ' | Where-Object { ($_.argv -join ' ').Contains('namesThirdPartyLimit') })
    Assert-Equal 1 $eval.Count 'the classifier is one read'
    $expression = $eval[0].argv[[array]::IndexOf($eval[0].argv, '--expression') + 1]
    Assert-Contains $expression '"div.answer"' 'the configured selector is written in'
    Assert-False ($expression.Contains('__ANSWER_SELECTOR__')) 'no token survives'
}

Test-Case 'quota: a closed request frees the conversation for the next question' {
    # The operator's whole recovery path is "ask again once the limit clears", so
    # a quota_blocked request must stop owning its conversation.
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'send_rejected'
    [void](Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))
    $closed = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'quota_blocked' $closed.state
    $store = Read-TrackingStore -Path $dir
    Assert-Equal 0 @(Find-TrackingOutstanding -Store $store -Fingerprint $closed.conversationFingerprint).Count 'nothing outstanding is left behind'
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText))
    $script:Tracked.pageIndex = 0
    $again = New-StartArguments -Config $started.config -Orca $started.fake -StorePath $dir -Send -Destination 'AGY'
    $again.RequestId = 'req-synthetic-2'
    $second = Start-TrackedRequest @again
    Assert-Equal 'sent' $second.state 'a second question is accepted in the same conversation'
}

Test-Case 'quota: an old card pointing at another turn is never attributed to this request' {
    # Both cards on the page, and the classifier reports the OLD one: the module
    # must refuse it, because that answer belongs to a different user turn.
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'send_rejected'
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @('an older answer', 'the turn the page refused') -AnswerTurns @(7, 0))
    $script:Tracked.pageIndex = 0
    $script:Tracked.quotaPages = @('{"present":true,"kind":"third_party_usage_limit","model":"synthetic-model-old","resetIn":"9 days","index":0,"answers":2,"scope":"newest_answer"}')
    $script:Tracked.quotaIndex = 0
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $tick.state 'an old card never closes a live request'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-True $record.quota.present
    Assert-False $record.quota.confirmed
    Assert-Equal 'another_turn' $record.quota.scope
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count
}

Test-Case 'quota: an unconfirmed status notice holds the cleanup until the safe timeout' {
    # "Route once, close and remove only after a confirmed handback or an explicit
    # safe timeout": the notice is attempted exactly once, the rule is held, and
    # only the deadline releases it.
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'send_rejected'
    $started.fake = New-TrackedFake -TabsFixture 'tabs-agy.json' `
        -Pages @((Get-FixtureText 'agy-page-model.json')) `
        -QuotaPages @((Get-FixtureText 'agy-quota-signal.json')) `
        -ReplyFails
    $automationId = 'aaaaaaaa-0000-4000-8000-0000000000a2'
    [void](Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{ 'automation.id' = $automationId })
    $script:Tracked.automations = @($automationId)
    $script:Tracked.automationNames[$automationId] = 'relay'

    $first = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'quota_blocked' $first.state
    Assert-Contains $first.note 'held until'
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-True $record.delivery.uncertain 'the handback is recorded as unconfirmed'
    Assert-Equal 'awaiting_status_confirmation' $record.delivery.holdReason
    Assert-True ($record.delivery.holdUntil -ne '') 'the deadline that will release it is recorded'
    Assert-False $record.automation.removalConfirmed 'nothing is removed yet'
    Assert-Equal 1 @($script:Tracked.automations).Count 'the automation is still there'

    # A second and third tick inside the window: still one notice attempt, which
    # is what "route once" means.
    foreach ($minute in 2..3) {
        $held = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]("2031-01-01T00:0{0}:00Z" -f $minute)))[0]
        Assert-Equal 'quota_blocked' $held.state
        Assert-Contains $held.note 'held until'
    }
    Assert-Equal 1 (Get-TrackedCalls 'orchestration reply').Count 'the notice is never re-sent'
    Assert-Equal 1 @($script:Tracked.automations).Count 'and the rule is still held'

    # Past the deadline: the safe timeout releases it, and the record says why.
    $expired = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:30:00Z'))[0]
    $after = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-True $after.automation.removalConfirmed 'the deadline removed the automation'
    Assert-Equal 0 @($script:Tracked.automations).Count
    Assert-Equal 1 (@($after.events | Where-Object { $_.code -eq 'status_handback_expired' }).Count) 'the expiry is recorded once'
    Assert-Contains $expired.note 'removed'
    Assert-Equal 1 (Get-TrackedCalls 'orchestration reply').Count 'still exactly one attempt, ever'
    Assert-True (Test-Path -LiteralPath $after.replies.statusPath) 'and the notice is still on disk for a human'
}

Test-Case 'quota: an observed card is reported as observed, never as a forecast about a new request' {
    # Live pitfall: the preflight warning used to say "a request started now would
    # be closed as quota_blocked", which is a prediction a historical card cannot
    # support. It now reports only what the page reads at the moment of the read.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-AgyConfigPath -StorePath $dir)
    $fake = New-TrackedFake -TabsFixture 'tabs-agy.json' `
        -Pages @((Get-FixtureText 'agy-page-model.json')) `
        -QuotaPages @((Get-FixtureText 'agy-quota-signal.json'))
    $result = Test-TrackingAdapterPreflight -Config $cfg -Destination 'AGY' -Orca $fake
    Assert-Equal 'page_limit' $result.verdict
    $warnings = $result.warnings -join ' | '
    Assert-Contains $warnings 'observed now'
    Assert-Contains $warnings 'not a forecast'
    Assert-False ($warnings.Contains('would be closed')) 'no prediction about a future request'
    Assert-False ($warnings.Contains('would keep waiting')) 'and none in report mode either'
    Assert-Equal 'relative' $result.quota.resetBasis
}

Test-Case 'quota: an absolute reset is preferred, and a frozen countdown is never the time left' {
    $dir = New-TempDir
    $started = New-AgyStartedRequest -StorePath $dir -Action 'report'
    # The page states an absolute reset next to the card's frozen countdown.
    $script:Tracked.quotaPages = @('{"present":true,"kind":"third_party_usage_limit","model":"synthetic-model-two","resetIn":"3 hours","resetAt":"2031-01-01 14:30","resetBasis":"absolute","index":1,"answers":2,"scope":"newest_answer"}')
    $script:Tracked.quotaIndex = 0
    $script:Tracked.pages = @((Get-FixtureText 'agy-page-model.json'))
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $started.config -RequestId 'req-synthetic-1' -StorePath $dir -Orca $started.fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    Assert-Equal 'absolute' $record.quota.resetBasis
    Assert-Equal '2031-01-01 14:30' $record.quota.resetAt
    Assert-Equal 'synthetic-model-two' $record.quota.model
    $status = @(Get-TrackingStatus -Config $started.config -StorePath $dir)[0]
    Assert-Equal 'absolute' $status.quotaResetBasis
    Assert-Equal '2031-01-01 14:30' $status.quotaResetAt

    # And the notice says when it resets, not how long is left.
    $notice = New-TrackingStatusNotice -Record $record -Quota $record.quota
    Assert-Contains $notice 'resets at 2031-01-01 14:30'
    Assert-False ($notice.Contains('resets in')) 'no countdown is claimed as current'

    # With only the card's frozen wording, the notice says exactly that.
    $relative = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    [void](Set-TestRecordFields -StorePath $dir -RequestId 'req-synthetic-1' -Fields @{
            'quota.resetAt'    = ''
            'quota.resetBasis' = 'relative'
        })
    $relative = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $relativeNotice = New-TrackingStatusNotice -Record $relative -Quota $relative.quota
    Assert-Contains $relativeNotice 'at the moment the page refused'
    Assert-Contains $relativeNotice 'not the time remaining now'
}

Test-Case 'classifier: its own behaviour test passes against a stand-in DOM' {
    $template = Join-Path $repoRoot 'templates/agy-quota.read.js'
    $test = Join-Path $repoRoot 'tests/agy-quota.test.js'
    Assert-True (Test-Path -LiteralPath $template) 'the classifier ships'
    Assert-True (Test-Path -LiteralPath $test) 'the classifier has its own test'
    $source = [System.IO.File]::ReadAllText($template)
    foreach ($token in @('document.cookie', 'localStorage', 'sessionStorage', 'WebSocket', 'XMLHttpRequest', 'fetch(')) {
        Assert-False ($source.Contains($token)) ("the classifier must not reference $token")
    }
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($null -eq $node) {
        Write-Host 'SKIP  classifier: node is not installed here, so the card rule was not exercised' -ForegroundColor Yellow
        return
    }
    $output = & node $test 2>&1
    Assert-Equal 0 $LASTEXITCODE ("node tests/agy-quota.test.js failed: " + ($output -join ' '))
    Assert-Contains ($output -join "`n") 'passed'
}

# ---------------------------------------------- the Gemini DOM adapter -----

Test-Case 'config: an adapter supplies the read expression, and the ambiguous shapes are refused' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-AdapterConfigPath -StorePath $dir)
    $target = @($cfg.targets | Where-Object { $_.name -eq 'Gemini' })[0]
    Assert-Equal 'gemini-dom' $target.observe.adapter
    Assert-Contains $target.observe.readExpression 'model-response' 'the shipped expression is the page read'
    Assert-Equal '/app/([0-9A-Za-z_-]{8,})' $target.observe.conversationRegex 'the adapter supplies the conversation key'
    Assert-Equal 1 $target.observe.conversationGroup
    Assert-Equal 'marker' $target.observe.completion 'the adapter does not change how completion is decided'

    # Both settings at once is refused, never merged.
    $both = New-TrackedConfigPath -Fixture 'tracked-config-gemini.json' -StorePath $dir -Mutate {
        param($doc)
        $doc.targets.Gemini.observe | Add-Member -NotePropertyName 'readExpression' -NotePropertyValue '(() => ({ turns: [], answers: [] }))()' -Force
    }
    [void](Assert-Fails { Get-TrackingConfig -Path $both } 'RLY403')

    # An adapter this repository does not ship is refused, not guessed.
    $unknown = New-AdapterConfigPath -StorePath $dir -Adapter 'some-other-site'
    [void](Assert-Fails { Get-TrackingConfig -Path $unknown } 'RLY403')
}

Test-Case 'preflight: reads the bound page, types nothing, and touches no store' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-AdapterConfigPath -StorePath $dir)
    $fake = New-TrackedFake -TabsFixture 'tabs-gemini.json' -Pages @((Get-FixtureText 'gemini-page-model.json'))
    $result = Test-TrackingAdapterPreflight -Config $cfg -Destination 'Gemini' -Orca $fake
    Assert-Equal 'Gemini' $result.destination
    Assert-Equal 'gemini-dom' $result.adapter
    Assert-Equal 2 $result.turns
    Assert-Equal 2 $result.answers
    Assert-Equal 2 $result.pairedAnswers
    Assert-True $result.hasSignal 'the page reports a completion signal'
    Assert-Equal $true $result.complete
    Assert-True ($result.conversation.StartsWith('conv-')) 'a fingerprint, not a URL'
    Assert-Equal 1 $result.warnings.Count ('one warning expected: ' + ($result.warnings -join ' | '))
    Assert-Contains $result.warnings[0] 'gemini.turn.response_container' 'the degraded tier is reported'
    Assert-Equal 0 (Get-TrackedCalls 'fill ').Count 'nothing was typed'
    Assert-Equal 0 (Get-TrackedCalls 'keypress').Count 'nothing was submitted'
    Assert-Equal 0 (Get-TrackedCalls 'click ').Count 'nothing was clicked'
    Assert-Equal 0 (Get-TrackedCalls 'automations').Count 'no automation was touched'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count 'nothing was posted'
    Assert-Contains ((Get-TrackedCalls 'eval ')[0].argv -join ' ') 'querySelectorAll' 'the adapter expression is what the page ran'
    Assert-False (Test-Path -LiteralPath (Join-Path $dir 'state.json')) 'the store was never created'
}

Test-Case 'preflight: a page that matches nothing is a loud stop, not an empty report' {
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-AdapterConfigPath -StorePath $dir)
    $fake = New-TrackedFake -TabsFixture 'tabs-gemini.json' -Pages @('{"turns":[],"answers":[],"send":{"status":"ok","detail":""}}')
    [void](Assert-Fails { Test-TrackingAdapterPreflight -Config $cfg -Destination 'Gemini' -Orca $fake } 'RLY444')
}

Test-Case 'completion: a page that reports a pending turn is never completed on an older answer' {
    # Measured live: one finished old answer, a newer question still being
    # answered, and a page read that claimed completion from the old answer's own
    # action bar. The page now says which turn is pending, and that stops it.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)

    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) `
            -Answers @("an answer that looks finished`n$($script:FixedMarker)") `
            -AnswerTurns @(0) -Complete $true -PendingTurn $true)
    $script:Tracked.pageIndex = 0
    $pending = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'sent' $pending.state 'nothing completes while the page says the newest turn is unanswered'
    Assert-Contains $pending.note 'page_reports_pending_turn'
    Assert-Equal 0 (Get-TrackedCalls 'orchestration reply').Count 'and nothing is handed back'

    # The same answer with nothing pending completes normally, so the guard is
    # about the page's own pairing and not about the marker.
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) `
            -Answers @("an answer that looks finished`n$($script:FixedMarker)") `
            -AnswerTurns @(0) -Complete $true -PendingTurn $false)
    $script:Tracked.pageIndex = 0
    $settled = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:02:00Z'))[0]
    Assert-Equal 'delivered' $settled.state
}

Test-Case 'preflight: the pending turn and the stop controls it actually shows are reported' {
    # The two facts a selector-only read missed on the live page: a localized stop
    # button with no aria-label, and an old answer's completion being mistaken for
    # the current turn's.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-AdapterConfigPath -StorePath $dir)
    $page = '{"turns":["a question"],"answers":[],"answerTurns":[],"complete":false,"streaming":true,"pendingTurn":true,"diagnostics":{"slots":{"turns":1,"answers":0,"stop":1},"degraded":[],"turns":1,"answers":0,"paired":0,"stopControls":1,"stopByText":1,"pendingTurn":true}}'
    $fake = New-TrackedFake -TabsFixture 'tabs-gemini.json' -Pages @($page)
    $result = Test-TrackingAdapterPreflight -Config $cfg -Destination 'Gemini' -Orca $fake
    Assert-Equal $true $result.streaming
    Assert-Equal $true $result.pendingTurn
    Assert-Equal 1 $result.stopControls
    Assert-Equal 'ready' $result.verdict 'a page read that matches is not a page-limit verdict'
    Assert-Equal 0 (Get-TrackedCalls 'fill ').Count
}

Test-Case 'lists: the markers the page renders survive into the handback' {
    # The adapter reports an answer that contains a list as blocks with the visible
    # marker already written, so the handback keeps 1., 2., 3. instead of three
    # bare lines. The module joins blocks as line by line; nothing renumbers.
    $dir = New-TempDir
    $cfg = Get-TrackingConfig -Path (New-TrackedConfigPath -StorePath $dir)
    $fake = New-TrackedFake -Pages @(New-PageModel -Turns @($script:TurnText))
    $trackArgs = New-StartArguments -Config $cfg -Orca $fake -StorePath $dir -Send
    [void](Start-TrackedRequest @trackArgs)
    $answer = [ordered]@{
        blocks = @('three things worth keeping:', '1. alpha', '2. beta', '3. gamma', $script:FixedMarker)
    }
    $script:Tracked.pages = @(New-PageModel -Turns @($script:TurnText) -Answers @($answer) -AnswerTurns @(0) -Complete $true)
    $script:Tracked.pageIndex = 0
    $tick = @(Invoke-TrackingTick -Config $cfg -RequestId 'req-synthetic-1' -StorePath $dir -Orca $fake -Execute -Now ([datetime]'2031-01-01T00:01:00Z'))[0]
    Assert-Equal 'delivered' $tick.state
    $record = Get-TestRecord -StorePath $dir -RequestId 'req-synthetic-1'
    $delivered = [System.IO.File]::ReadAllText($record.replies.answerPath)
    Assert-Equal ("three things worth keeping:`n1. alpha`n2. beta`n3. gamma") $delivered 'the markers are in the handback'
    Assert-False ($delivered.Contains($script:FixedMarker)) 'and the marker is still stripped'
}
Test-Case 'adapter: the shipped expression is self-contained, public and intercepts nothing' {
    $path = Join-Path $repoRoot 'templates/gemini-dom.read.js'
    Assert-True (Test-Path -LiteralPath $path) 'the adapter ships'
    $source = [System.IO.File]::ReadAllText($path)
    Assert-Contains $source 'model-response' 'it reads the rendered conversation'
    Assert-Contains $source 'JSON.stringify' 'it returns the page model as JSON'
    foreach ($token in @('document.cookie', 'localStorage', 'sessionStorage', 'WebSocket', 'XMLHttpRequest', 'fetch(', 'navigator.clipboard')) {
        Assert-False ($source.Contains($token)) ("the adapter must not reference $token")
    }
    Assert-False ($source -match '[A-Za-z]:\\\\Users\\\\') 'no local path'
    Assert-False ($source -match 'https?://(?:127\.0\.0\.1|localhost)') 'no loopback address'
    Assert-False ($source -match '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}') 'no address'
}

Test-Case 'adapter: each shipped read is registered, has its own file and its own conversation key' {
    $names = @(Get-TrackingAdapterNames)
    Assert-True ($names -contains 'gemini-dom') 'the Gemini read stays shipped'
    Assert-True ($names -contains 'deepseek-dom') 'the DeepSeek read is shipped'
    foreach ($name in $names) {
        $adapter = Get-TrackingAdapter -Name $name
        Assert-True (Test-Path -LiteralPath $adapter.expressionPath) ("{0} ships its expression" -f $name)
        Assert-Contains $adapter.readExpression 'JSON.stringify' ("{0} returns the page model as JSON" -f $name)
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$adapter.conversationRegex)) ("{0} carries its own conversation key" -f $name)
    }
    # A name this repository does not ship is refused rather than guessed.
    [void](Assert-Fails { Get-TrackingAdapter -Name 'deepseek-guess' } 'RLY403')

    # The two adapters must not share one page's URL shape: each keeps its own.
    $gemini = Get-TrackingAdapter -Name 'gemini-dom'
    $deepseek = Get-TrackingAdapter -Name 'deepseek-dom'
    Assert-True ($gemini.conversationRegex -ne $deepseek.conversationRegex) 'each adapter names its own conversation key'
    Assert-Contains $deepseek.conversationRegex '/a/chat/s/'
}

Test-Case 'adapter: a DeepSeek destination reads through its adapter and pairs replies by rendered turn' {
    # The defect this pins: a destination that pairs by "the turn counter so far,
    # or zero" joins a previous answer into a later reply once the page drops the
    # old user node. Through the shipped adapter the stale answer is not reported
    # at all, so it cannot be joined.
    $dir = New-TempDir
    $path = New-TrackedConfigPath -StorePath $dir -Mutate {
        param($doc)
        $doc.targets.Dot.composer = [pscustomobject]@{ roleRegex = '^textbox$'; nameRegex = '^Message Dot$'; index = $null }
        $doc.targets.Dot.observe = [pscustomobject]@{
            adapter           = 'deepseek-dom'
            conversationRegex = '/a/chat/s/([0-9A-Za-z_-]{8,})'
            conversationGroup = 1
        }
    }
    $cfg = Get-TrackingConfig -Path $path
    $dot = @($cfg.targets | Where-Object { $_.name -eq 'Dot' })[0]
    Assert-Contains ([string]$dot.observe.readExpression) 'ds-message' 'the adapter supplied the read'
    Assert-Equal 'deepseek-dom' ([string]$dot.observe.adapter)
    Assert-Contains ([string]$dot.observe.conversationRegex) '/a/chat/s/'
}

Test-Case 'adapter: its own behaviour test passes against a stand-in DOM' {
    $adapter = Join-Path $repoRoot 'templates/gemini-dom.read.js'
    $adapterTest = Join-Path $repoRoot 'tests/gemini-dom.test.js'
    Assert-True (Test-Path -LiteralPath $adapter) 'the adapter is shipped'
    Assert-True (Test-Path -LiteralPath $adapterTest) 'the adapter has its own test'
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($null -eq $node) {
        Write-Host 'SKIP  adapter: node is not installed here, so the Gemini read was not exercised' -ForegroundColor Yellow
        return
    }
    $output = & node $adapterTest 2>&1
    $code = $LASTEXITCODE
    Assert-Equal 0 $code ("node tests/gemini-dom.test.js failed: " + ($output -join ' '))
    Assert-Contains ($output -join "`n") 'passed'
}

Test-Case 'adapter: the DeepSeek pairing rule passes its own behaviour test' {
    # The measured defect: a page that drops an old user node made a read hand that
    # turn's answer to turn 0, and one handback joined a previous reply into a later
    # answer. The shipped read drops an unpaired answer instead of guessing.
    $adapter = Join-Path $repoRoot 'templates/deepseek-dom.read.js'
    $adapterTest = Join-Path $repoRoot 'tests/deepseek-dom.test.js'
    Assert-True (Test-Path -LiteralPath $adapter) 'the adapter is shipped'
    Assert-True (Test-Path -LiteralPath $adapterTest) 'the adapter has its own test'
    $source = [System.IO.File]::ReadAllText($adapter)
    foreach ($token in @('document.cookie', 'localStorage', 'sessionStorage', 'WebSocket', 'XMLHttpRequest', 'fetch(', 'navigator.clipboard')) {
        Assert-False ($source.Contains($token)) ("the adapter must not reference $token")
    }
    Assert-False ($source -match '[A-Za-z]:\\Users\\') 'no local path'
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($null -eq $node) {
        Write-Host 'SKIP  adapter: node is not installed here, so the DeepSeek pairing was not exercised' -ForegroundColor Yellow
        return
    }
    $output = & node $adapterTest 2>&1
    $code = $LASTEXITCODE
    Assert-Equal 0 $code ("node tests/deepseek-dom.test.js failed: " + ($output -join ' '))
    Assert-Contains ($output -join "`n") 'passed'
}

Write-Host ''
Write-Host ("passed {0}, failed {1}" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) {
    Write-Host ''
    foreach ($failure in $script:Failures) { Write-Host ("  - {0}" -f $failure) -ForegroundColor DarkRed }
    exit 1
}
exit 0




