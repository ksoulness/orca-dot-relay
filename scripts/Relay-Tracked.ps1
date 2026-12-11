#requires -Version 7.0
<#
Tracked relay entry point - the opt-in trial, separate from the raw one-shot.

The raw relay (`Relay-OneShot.ps1`) types once and waits in the same process.
This one adds a unique completion marker per question, a local request store
that survives a restart, and one temporary scheduled Orca automation per request
so the wait can outlive the process that sent it.

  # 1. Resolve only: names the tab, the conversation, the marker and the plan.
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode start -Destination Dot -BodyFile ./message.txt

  # 2. Send once, confirm the marker turn, and create the temporary automation.
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode start -Destination Dot -BodyFile ./message.txt `
      -Source orchestration -MessageId <id> -Execute -CreateAutomation

  # 3. What the automation runs, every minute by default.
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode tick -RequestId <id> -Execute -Json

  # 4. The automation's precheck: 0 while the request still needs ticks.
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode precheck -RequestId <id>

  # 5. Read the local store, print the automation plan, close or rebind a request.
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode status
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode plan -RequestId <id>
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode abandon -RequestId <id> -Execute
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode rebind -RequestId <id> -Execute

  # 6. Read-only preflight of one destination's page read: binds the tab, runs
  #    the read expression once, types nothing, sends nothing, touches no store.
  ./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.json -Mode preflight -Destination Dot

Nothing is typed, sent, created or removed without -Execute; -CreateAutomation
additionally needs -Execute. Exit codes: 0 ok, 2 config/selection/state problem,
3 unconfirmed send, 4 wait/relay problem, 1 unexpected. -Mode precheck exits 0
while the request still needs ticks and 1 once it is finished with its
housekeeping done.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigPath,
    [Parameter(Mandatory)][ValidateSet('start', 'tick', 'status', 'plan', 'precheck', 'preflight', 'abandon', 'rebind')][string]$Mode,
    [string]$BodyFile,
    [string]$Body,
    [string]$Destination,
    [string]$RequestId,
    [ValidateSet('orchestration', 'bot-thread', 'chat', 'stdout')][string]$Source = 'stdout',
    [string]$MessageId,
    [string]$From,
    [string]$ChatId,
    [string]$StorePath,
    [switch]$CreateAutomation,
    [switch]$Late,
    [switch]$Execute,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Relay-Tracked.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'DotRelay.psm1') -Force

$exitCode = 0
$result = $null
try {
    $config = Get-TrackingConfig -Path $ConfigPath
    $scriptPath = $MyInvocation.MyCommand.Path
    $orcaInvoker = (Get-Command -Name 'Invoke-OrcaCommand').ScriptBlock

    switch ($Mode) {
        'start' {
            $payload = if (-not [string]::IsNullOrWhiteSpace($BodyFile)) {
                if (-not (Test-Path -LiteralPath $BodyFile -PathType Leaf)) {
                    throw (New-RelayFailure 'RLY105' "body file not found: $BodyFile")
                }
                [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $BodyFile).ProviderPath)
            }
            else { $Body }

            $startArgs = @{
                Config      = $config
                Body        = $payload
                Destination = $Destination
                Source      = $Source
                MessageId   = $MessageId
                From        = $From
                ChatId      = $ChatId
                StorePath   = $StorePath
                Send        = [bool]$Execute
            }
            $result = Start-TrackedRequest @startArgs

            if (-not $Json) {
                Write-Output "status:        $($result.state)"
                Write-Output "request:       $($result.requestId)"
                Write-Output "destination:   $($result.destination)"
                Write-Output "tab:           $($result.pageId)  $($result.url)"
                Write-Output "conversation:  $($result.fingerprint)"
                Write-Output "marker:        $($result.marker)   (local only; it is what proves the answer is ours)"
                Write-Output "prompt file:   $($result.promptPath)"
                Write-Output "send:          $($result.sendStatus)"
            }

            if ($result.state -eq 'sent' -and $CreateAutomation) {
                $storePath = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $config } else { [System.IO.Path]::GetFullPath($StorePath) }
                $planStore = Read-TrackingStore -Path $storePath
                $planRecord = Get-TrackingRequest -Store $planStore -RequestId $result.requestId
                $plan = Get-TrackingAutomationPlan -Config $config -Record $planRecord -Script $scriptPath -StorePath $storePath
                if (-not $Json) {
                    Write-Output ''
                    Write-Output 'temporary automation (one per request, every minute by default):'
                    Write-Output ('  ' + ($plan.create -join ' '))
                }
                if ($Execute) {
                    $created = Invoke-TrackingAutomationCreate -Config $config -Plan $plan -Orca $orcaInvoker
                    $store = Read-TrackingStore -Path $storePath
                    $record = Get-TrackingRequest -Store $store -RequestId $result.requestId
                    Set-TrackedPath -Record $record -Path 'automation.id' -Value $created.id
                    Set-TrackedPath -Record $record -Path 'automation.name' -Value $plan.name
                    Set-TrackedPath -Record $record -Path 'automation.schedule' -Value $plan.schedule
                    Set-TrackedPath -Record $record -Path 'automation.createdConfirmed' -Value ([bool]$created.confirmed)
                    Save-TrackingStore -Path $storePath -Store $store
                    if (-not $Json) {
                        Write-Output ("automation id:  {0} (confirmed listed: {1})" -f $created.id, $created.confirmed)
                        Write-Output 'it is removed once the answer is handed back, or at the documented deadline'
                    }
                    $result | Add-Member -NotePropertyName 'automationId' -NotePropertyValue $created.id -Force
                }
                elseif (-not $Json) {
                    Write-Output 'nothing was created: add -Execute to create that one temporary automation'
                }
            }
            elseif (-not $Json) {
                Write-Output 'nothing was typed into the page and no automation exists for this request (add -Execute to send)'
            }
        }

        'tick' {
            if ([string]::IsNullOrWhiteSpace($RequestId)) {
                throw (New-RelayFailure 'RLY422' '-Mode tick needs -RequestId; the automation runs one tick for exactly one request')
            }
            $results = @(Invoke-TrackingTick -Config $config -RequestId $RequestId -StorePath $StorePath -Execute:$Execute -Late:$Late)
            $result = @($results)
            if ($Json) {
                $result | ConvertTo-Json -Depth 8
            }
            else {
                foreach ($item in $results) {
                    Write-Output ("request {0}: {1}" -f $item.requestId, $item.state)
                    if ($item.actions.Count -gt 0) { Write-Output ("  actions:  " + ($item.actions -join ', ')) }
                    if ($item.delivery) { Write-Output ("  delivery: " + $item.delivery) }
                    if ($item.note) { Write-Output ("  note:     " + $item.note) }
                    if ($item.answer) {
                        Write-Output '  --- answer begins ---'
                        Write-Output $item.answer
                        Write-Output '  --- answer ends ---'
                    }
                }
                if (-not $Execute) {
                    Write-Output 'nothing was delivered and no automation was removed (add -Execute to act)'
                }
            }
        }

        'status' {
            $result = @(Get-TrackingStatus -Config $config -RequestId $RequestId -StorePath $StorePath)
            if ($Json) {
                $result | ConvertTo-Json -Depth 8
            }
            else {
                if ($result.Count -eq 0) { Write-Output 'no tracked requests in the local store' }
                foreach ($item in $result) {
                    # A status notice is not an answer: the word says which one was
                    # handed back, so a refusal can never read as a delivery.
                    $handedBack = if ($item.payload -eq 'status') { 'notified' } else { 'delivered' }
                    Write-Output ("{0}  {1}  {2}  origin={3}  {4}={5}  automation={6}  reason={7}  lateReads={8}" -f `
                        $item.requestId, $item.state, $item.destination, $item.origin, $handedBack, $item.delivered,
                        $(if ($item.automation) { $item.automation } else { '-' }), $item.reason, $item.lateReads)
                    # What the scheduled runs did, what the one send attempt said,
                    # and what was handed back: three facts an operator otherwise
                    # has to open state.json to find.
                    $lastTick = if ([string]::IsNullOrWhiteSpace($item.lastTickAt)) { 'never' }
                    elseif ($item.minutesSinceTick -le 0) { 'just now' }
                    else { "$($item.minutesSinceTick)m ago" }
                    Write-Output ("    ticks={0} lastTick={1} silent={2} stalled={3}  send={4}/{5} attempts={6}" -f `
                        $item.tickCount, $lastTick, $item.silentTicks,
                        $(if ($item.stalled) { "yes($($item.stallReason))" } else { 'no' }),
                        $(if ($item.sendOutcome) { $item.sendOutcome } else { '-' }),
                        $(if ($item.sendStatus) { $item.sendStatus } else { '-' }),
                        $item.sendAttempts)
                    if ($item.answerChars -gt 0) {
                        Write-Output ("    answer={0} chars from {1} bubble(s) via {2}  (origin message: {3})" -f `
                            $item.answerChars, $item.segments, $item.deliveryMethod,
                            $(if ($item.originMessageId) { $item.originMessageId } else { '-' }))
                    }
                    if ($item.quotaPresent) {
                        $quotaFacts = New-Object System.Collections.Generic.List[string]
                        $quotaFacts.Add(("kind={0}" -f $(if ($item.quotaKind) { $item.quotaKind } else { 'unknown' })))
                        if ($item.quotaModel) { $quotaFacts.Add(("model={0}" -f $item.quotaModel)) }
                        if ($item.quotaResetAt) { $quotaFacts.Add(("resets at={0}" -f $item.quotaResetAt)) }
                        elseif ($item.quotaResetIn) {
                            # The card's countdown is frozen text from the error time,
                            # so it is printed as such, never as time left.
                            $quotaFacts.Add(("card said 'resets in {0}' at the error time (not time left now)" -f $item.quotaResetIn))
                        }
                        $quotaFacts.Add(("scope={0}" -f $(if ($item.quotaScope) { $item.quotaScope } else { 'unknown' })))
                        Write-Output ("    page limit: {0}" -f ($quotaFacts -join '  '))
                    }
                    if ($item.statusPath) {
                        Write-Output ("    status notice handed back ({0}): {1}" -f $item.payload, $item.statusPath)
                    }
                    if ($item.holdReason) {
                        Write-Output ("    cleanup held ({0}) until {1}: the notice is never re-sent, and the deadline is what releases it" -f $item.holdReason, $item.holdUntil)
                    }
                    if ($item.deliveryUncertain) {
                        Write-Output ("    handback unconfirmed; the answer file is kept at {0} and is never re-sent automatically" -f $item.answerPath)
                    }
                    if ($item.sendHint) { Write-Output ("    page said: {0}" -f $item.sendHint) }
                    if ($item.stalled) { Write-Output ("    stalled: {0}" -f $item.stallReport) }
                }
                if ($result.Count -gt 0) { Write-Output ("store: " + $result[0].storePath) }
            }
        }

        'preflight' {
            $result = Test-TrackingAdapterPreflight -Config $config -Destination $Destination -Orca $orcaInvoker
            if ($Json) {
                $result | ConvertTo-Json -Depth 8
            }
            else {
                Write-Output ("destination:   {0}  (adapter: {1})" -f $result.destination, $(if ($result.adapter) { $result.adapter } else { 'none, hand-written readExpression' }))
                Write-Output ("conversation:  {0}  (a hash; the URL itself is never printed or stored)" -f $result.conversation)
                Write-Output ("verdict:       {0}  (a transport failure is an error, not a verdict)" -f $result.verdict)
                Write-Output ("read:          turns={0} answers={1} pairedAnswers={2}  completion={3}  pageSignal={4}" -f `
                    $result.turns, $result.answers, $result.pairedAnswers, $result.completionMode, $result.hasSignal)
                Write-Output ("page now says: complete={0} streaming={1} pendingTurn={2} stopControls={3} send={4}" -f `
                    $(if ($null -eq $result.complete) { 'unknown' } else { $result.complete }),
                    $(if ($null -eq $result.streaming) { 'unknown' } else { $result.streaming }),
                    $(if ($null -eq $result.pendingTurn) { 'unknown' } else { $result.pendingTurn }),
                    $result.stopControls,
                    $result.sendStatus)
                if ($null -ne $result.quota) {
                    Write-Output ("limit card:    configured ({0}); present={1} kind={2} model={3} reset={4} (basis {5})" -f `
                        $result.quota.action, $result.quota.present,
                        $(if ($result.quota.kind) { $result.quota.kind } else { '-' }),
                        $(if ($result.quota.model) { $result.quota.model } else { '-' }),
                        $(if ($result.quota.resetAt) { $result.quota.resetAt } elseif ($result.quota.resetIn) { $result.quota.resetIn } else { '-' }),
                        $(if ($result.quota.resetBasis) { $result.quota.resetBasis } else { 'none' }))
                }
                if ($result.warnings.Count -gt 0) {
                    foreach ($warning in $result.warnings) { Write-Output ("warning:       " + $warning) }
                }
                else { Write-Output 'warning:       none: the read matches this page' }
                Write-Output 'nothing was typed, sent, created or removed, and the local store was not touched'
                Write-Output ("preflight cannot prove {0}" -f $result.cannotProve)
            }
        }

        'plan' {
            if ([string]::IsNullOrWhiteSpace($RequestId)) {
                throw (New-RelayFailure 'RLY422' '-Mode plan needs -RequestId')
            }
            $storePathResolved = if ([string]::IsNullOrWhiteSpace($StorePath)) { Get-TrackingStorePath -Config $config } else { [System.IO.Path]::GetFullPath($StorePath) }
            $store = Read-TrackingStore -Path $storePathResolved
            $record = Get-TrackingRequest -Store $store -RequestId $RequestId
            $plan = Get-TrackingAutomationPlan -Config $config -Record $record -Script $scriptPath -StorePath $storePathResolved
            $result = [pscustomobject]@{
                requestId = $RequestId
                name      = $plan.name
                schedule  = $plan.schedule
                runsIn    = $plan.runsIn
                resultsTo = $plan.resultsTo
                precheck  = $plan.precheck
                tick      = $plan.tick
                prompt    = $plan.prompt
                create    = $plan.create
                remove    = $plan.remove
            }
            if ($Json) {
                $result | ConvertTo-Json -Depth 8
            }
            else {
                Write-Output ("create:   orca " + ($plan.create -join ' '))
                Write-Output ("runs in:  {0}   results to: {1}   (a tick stays silent unless resultsTo says otherwise)" -f $plan.runsIn, $plan.resultsTo)
                Write-Output ("precheck: " + $plan.precheck)
                Write-Output ("tick:     " + $plan.tick)
                Write-Output ("prompt:   " + $plan.prompt)
                Write-Output ("remove:   orca " + (($plan.remove -join ' ').Replace('<AUTOMATION_ID>', '<the id create returned>')))
                Write-Output 'precheck, tick and prompt above are the exact values to use: for a new automation prefer -CreateAutomation, which passes them as single arguments, and to repair an existing one use them with orca automations edit --precheck / --prompt'
                Write-Output 'nothing was created'
            }
        }

        'precheck' {
            if ([string]::IsNullOrWhiteSpace($RequestId)) {
                throw (New-RelayFailure 'RLY422' '-Mode precheck needs -RequestId')
            }
            $live = Test-TrackingPrecheck -Config $config -RequestId $RequestId -StorePath $StorePath
            if ($Json) {
                [pscustomobject]@{ requestId = $RequestId; needsTicks = $live } | ConvertTo-Json -Depth 4
            }
            else {
                Write-Output $(if ($live) { 'needs ticks' } else { 'finished: skip' })
            }
            exit $(if ($live) { 0 } else { 1 })
        }

        'abandon' {
            if ([string]::IsNullOrWhiteSpace($RequestId)) {
                throw (New-RelayFailure 'RLY422' '-Mode abandon needs -RequestId')
            }
            $result = Set-TrackedRequestAbandoned -Config $config -RequestId $RequestId -StorePath $StorePath -Execute:$Execute
            if ($Json) { $result | ConvertTo-Json -Depth 6 } else { Write-Output $result.note }
        }

        'rebind' {
            if ([string]::IsNullOrWhiteSpace($RequestId)) {
                throw (New-RelayFailure 'RLY422' '-Mode rebind needs -RequestId')
            }
            $result = Set-TrackedRequestRebind -Config $config -RequestId $RequestId -StorePath $StorePath -Execute:$Execute
            if ($Json) { $result | ConvertTo-Json -Depth 6 } else { Write-Output $result.note }
        }
    }

    if ($Json -and $Mode -in @('start', 'abandon', 'rebind') -and $null -ne $result) {
        $result | ConvertTo-Json -Depth 8
    }
}
catch {
    $message = $_.Exception.Message
    $relayCode = Get-RelayErrorCode -Message $message
    switch -Regex ($message) {
        '^RLY2\d\d:' { $exitCode = 3 }
        '^RLY3\d\d:' { $exitCode = 4 }
        '^RLY[01]\d\d:' { $exitCode = 2 }
        '^RLY4\d\d:' { $exitCode = 2 }
        default { $exitCode = 1 }
    }
    if ($Json) {
        [pscustomobject]@{ status = 'error'; relayCode = $relayCode; message = $message } | ConvertTo-Json -Depth 4
    }
    else {
        Write-Error -Message $message -ErrorAction Continue
    }
}
exit $exitCode
