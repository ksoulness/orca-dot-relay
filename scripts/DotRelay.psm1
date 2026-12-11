#requires -Version 7.0
<#
DotRelay - one-shot message forwarding to one explicitly selected, already
logged-in web chat tab inside Orca's embedded browser.

Design rules enforced here (see docs/SAFETY.md):
  * The forwarded body is DATA. This module never evaluates, parses as a
    command, or acts on it. It is only ever handed to the browser composer
    through stdin (fill --value-stdin) and to the reply call through a file
    (--body-file / --text-file). The forwarded text is never run as code and
    is never interpolated into a shell command line.
  * Destinations are configuration, not code. Adding, changing or removing a
    web target is a config edit; a run names exactly one configured
    destination and an unknown, removed or ambiguous name stops the run.
  * Exactly one tab may match. Zero or several matches is a hard stop; the
    module never guesses between candidates.
  * A reply is only sent after a NEW answer appeared and stopped changing.
    Partial or unconfirmed answers are reported as transport status instead.
#>
Set-StrictMode -Version 3.0

function Get-RelayField {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-RelayKeyNames {
    param($Object)
    if ($null -eq $Object) { return @() }
    return @($Object.PSObject.Properties | ForEach-Object { $_.Name })
}

function New-RelayFailure {
    param([Parameter(Mandatory)][string]$Code, [Parameter(Mandatory)][string]$Message)
    $exception = [System.InvalidOperationException]::new("${Code}: $Message")
    $exception.Data['RelayCode'] = $Code
    return $exception
}

function Get-RelayErrorCode {
    param([Parameter(Mandatory)][string]$Message)
    $match = [regex]::Match($Message, '^RLY(\d{3}):')
    if ($match.Success) { return [int]$match.Groups[1].Value }
    return -1
}

function Assert-RelayAllowedKeys {
    <#
      Fail closed on unknown keys. A key that was removed, renamed or
      misspelled must stop the run instead of being ignored: an ignored key is
      a setting the operator believes is in force but is not.
    #>
    param($Object, [string[]]$Allowed, [Parameter(Mandatory)][string]$Where)
    if ($null -eq $Object) { return }
    if ($Object -isnot [System.Management.Automation.PSCustomObject]) {
        throw (New-RelayFailure 'RLY115' "$Where must be a JSON object of settings")
    }
    $sorted = (($Allowed | Sort-Object) -join ', ')
    foreach ($name in (Get-RelayKeyNames $Object)) {
        if ($Allowed -notcontains $name) {
            throw (New-RelayFailure 'RLY115' "$Where has an unsupported key '$name' (allowed: $sorted); an unknown or removed key is refused, never ignored")
        }
    }
}

function Invoke-OrcaCommand {
    # Default invoker: the installed Orca CLI, reached over its normal channel.
    param([Parameter(Mandatory)][string[]]$Argv, [string]$Stdin)
    if ($PSBoundParameters.ContainsKey('Stdin') -and -not [string]::IsNullOrEmpty($Stdin)) {
        $output = $Stdin | & orca @Argv 2>&1
    }
    else {
        $output = & orca @Argv 2>&1
    }
    $code = $LASTEXITCODE
    $text = ($output | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{ ExitCode = $code; Output = $text }
}

function Invoke-RelayOrca {
    param([Parameter(Mandatory)][scriptblock]$Orca, [Parameter(Mandatory)][string[]]$Argv, [string]$Stdin)
    if ($PSBoundParameters.ContainsKey('Stdin')) {
        $result = & $Orca $Argv $Stdin
    }
    else {
        $result = & $Orca $Argv
    }
    $exit = [int](Get-RelayField $result 'ExitCode')
    $output = [string](Get-RelayField $result 'Output')
    if ($exit -ne 0) {
        $snippet = $output
        if ($snippet.Length -gt 400) { $snippet = $snippet.Substring(0, 400) }
        throw (New-RelayFailure 'RLY050' ("orca {0} exited {1}: {2}" -f ($Argv -join ' '), $exit, $snippet))
    }
    return $output
}

function ConvertFrom-RelayEnvelope {
    param([Parameter(Mandatory)][string]$Json, [Parameter(Mandatory)][string]$What)
    if ([string]::IsNullOrWhiteSpace($Json)) {
        throw (New-RelayFailure 'RLY051' "$What returned no output")
    }
    $envelope = $null
    try { $envelope = $Json | ConvertFrom-Json -Depth 64 }
    catch {
        $snippet = $Json
        if ($snippet.Length -gt 400) { $snippet = $snippet.Substring(0, 400) }
        throw (New-RelayFailure 'RLY052' "$What did not return JSON: $snippet")
    }
    if ((Get-RelayField $envelope 'ok') -ne $true) {
        $snippet = $Json
        if ($snippet.Length -gt 400) { $snippet = $snippet.Substring(0, 400) }
        throw (New-RelayFailure 'RLY053' "$What reported a failure: $snippet")
    }
    return (Get-RelayField $envelope 'result')
}

function New-RelayTargetDefinition {
    <#
      Normalises one destination. Every site-specific value has to be supplied
      by the operator; nothing site-specific is baked into this repo. A
      destination is self-contained on purpose: it carries its own URL prefix,
      pane pin, composer and answer expression, so two destinations on the same
      machine never share a guess.
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        $Node,
        [Parameter(Mandatory)][string]$Where,
        # Extra keys accepted only by a caller that knows what they mean. The
        # opt-in tracked trial passes its `observe` block this way, so the raw
        # one-shot keeps refusing every key it does not read.
        [string[]]$ExtraKeys = @()
    )

    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -cne $Name.Trim() -or $Name -match '[\x00-\x1f]') {
        throw (New-RelayFailure 'RLY117' "destination name '$Name' is not usable: it must be non-empty, without surrounding whitespace or control characters")
    }

    $allowedKeys = @('urlPrefix', 'label', 'pageId', 'worktreeId', 'composer', 'send', 'reply') + @($ExtraKeys)
    Assert-RelayAllowedKeys -Object $Node -Allowed $allowedKeys -Where $Where

    $urlPrefix = [string](Get-RelayField $Node 'urlPrefix')
    if ([string]::IsNullOrWhiteSpace($urlPrefix)) {
        throw (New-RelayFailure 'RLY103' "$Where.urlPrefix is required: the exact URL prefix of that signed-in web chat")
    }

    $reply = Get-RelayField $Node 'reply'
    Assert-RelayAllowedKeys -Object $reply -Allowed @('expression', 'settleMs', 'pollMs', 'timeoutMs') -Where "$Where.reply"
    $expression = [string](Get-RelayField $reply 'expression')
    if ([string]::IsNullOrWhiteSpace($expression)) {
        throw (New-RelayFailure 'RLY104' "$Where.reply.expression is required: a page-context expression that returns that chat's last answer as text")
    }

    $composer = Get-RelayField $Node 'composer'
    Assert-RelayAllowedKeys -Object $composer -Allowed @('roleRegex', 'nameRegex', 'index', 'selector') -Where "$Where.composer"
    $roleRegex = [string](Get-RelayField $composer 'roleRegex')
    if ([string]::IsNullOrWhiteSpace($roleRegex)) { $roleRegex = '^textbox$' }
    $nameRegex = [string](Get-RelayField $composer 'nameRegex')
    # Some signed-in pages expose their message box as a bare contenteditable
    # div with no accessible role and no name at all, so no snapshot ref can
    # ever match it. `composer.selector` is the explicit, config-driven answer:
    # it wins over role/name and is passed to the browser as a whole selector.
    $composerSelector = [string](Get-RelayField $composer 'selector')
    $indexRaw = Get-RelayField $composer 'index'
    $index = $null
    if ($null -ne $indexRaw) { $index = [int]$indexRaw }

    $send = Get-RelayField $Node 'send'
    Assert-RelayAllowedKeys -Object $send -Allowed @('key', 'ref', 'selector') -Where "$Where.send"
    $sendKey = [string](Get-RelayField $send 'key')
    if ([string]::IsNullOrWhiteSpace($sendKey)) { $sendKey = 'Enter' }
    $sendRef = [string](Get-RelayField $send 'ref')
    $sendSelector = [string](Get-RelayField $send 'selector')

    $settleMs = [int](Get-RelayField $reply 'settleMs'); if ($settleMs -le 0) { $settleMs = 3000 }
    $pollMs = [int](Get-RelayField $reply 'pollMs'); if ($pollMs -le 0) { $pollMs = 2000 }
    $timeoutMs = [int](Get-RelayField $reply 'timeoutMs'); if ($timeoutMs -le 0) { $timeoutMs = 240000 }

    return [pscustomobject]@{
        name            = $Name
        label           = [string](Get-RelayField $Node 'label')
        urlPrefix       = $urlPrefix
        pageId          = [string](Get-RelayField $Node 'pageId')
        worktreeId      = [string](Get-RelayField $Node 'worktreeId')
        composerRole    = $roleRegex
        composerName    = $nameRegex
        composerSelector = $composerSelector
        composerIndex   = $index
        sendKey         = $sendKey
        sendRef         = $sendRef
        sendSelector    = $sendSelector
        replyExpression = $expression
        settleMs        = $settleMs
        pollMs          = $pollMs
        timeoutMs       = $timeoutMs
    }
}

function Get-RelayConfig {
    <#
      Loads and normalises the relay config. Two shapes are accepted:

        targets   a map of destination name to settings; any number of
                  destinations, added and removed by editing this map alone
        dot       the original single-destination shape, with the shared
                  composer/send/reply blocks beside it

      The two shapes never coexist: a config that carries both is ambiguous and
      is refused, so a stale `dot` block can never silently steer a run that
      meant to name an explicit destination.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        # Additive escape hatch for the opt-in tracked trial. Defaults are empty,
        # so the raw one-shot still refuses any key it does not read.
        [string[]]$ExtraTopLevelKeys = @(),
        [string[]]$ExtraTargetKeys = @()
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw (New-RelayFailure 'RLY101' "config file not found: $Path")
    }
    $raw = Get-Content -LiteralPath $Path -Raw
    $doc = $null
    try { $doc = $raw | ConvertFrom-Json -Depth 32 }
    catch { throw (New-RelayFailure 'RLY102' "config file is not valid JSON: $Path") }

    $targetsNode = Get-RelayField $doc 'targets'
    $dotNode = Get-RelayField $doc 'dot'
    if ($null -ne $targetsNode -and $null -ne $dotNode) {
        throw (New-RelayFailure 'RLY113' 'the config has both a targets map and a dot block; keep exactly one shape, moving the dot block to targets.dot if you meant a destination named dot')
    }

    if ($null -ne $targetsNode) {
        Assert-RelayAllowedKeys -Object $doc -Allowed (@('worktree', 'targets') + @($ExtraTopLevelKeys)) -Where 'config'
        if ($targetsNode -isnot [System.Management.Automation.PSCustomObject]) {
            throw (New-RelayFailure 'RLY114' 'targets must be a JSON object that maps each destination name to its own settings')
        }
        $names = @(Get-RelayKeyNames $targetsNode)
        if ($names.Count -eq 0) {
            throw (New-RelayFailure 'RLY116' 'targets is empty: configure at least one destination, or the relay has nowhere to carry a message')
        }
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($name in $names) {
            $list.Add((New-RelayTargetDefinition -Name $name -Node (Get-RelayField $targetsNode $name) -Where "targets.$name" -ExtraKeys $ExtraTargetKeys))
        }
        $targets = $list.ToArray()
    }
    else {
        Assert-RelayAllowedKeys -Object $doc -Allowed (@('worktree', 'dot', 'composer', 'send', 'reply') + @($ExtraTopLevelKeys)) -Where 'config'
        if ($null -eq $dotNode) {
            throw (New-RelayFailure 'RLY103' 'the config has no destinations: add a targets map, or the single dot block with dot.urlPrefix')
        }
        Assert-RelayAllowedKeys -Object $dotNode -Allowed (@('urlPrefix', 'pageId', 'worktreeId') + @($ExtraTargetKeys)) -Where 'dot'
        $legacy = [ordered]@{
            urlPrefix  = Get-RelayField $dotNode 'urlPrefix'
            pageId     = Get-RelayField $dotNode 'pageId'
            worktreeId = Get-RelayField $dotNode 'worktreeId'
            composer   = Get-RelayField $doc 'composer'
            send       = Get-RelayField $doc 'send'
            reply      = Get-RelayField $doc 'reply'
        }
        $targets = @(New-RelayTargetDefinition -Name 'dot' -Node ([pscustomobject]$legacy) -Where 'dot' -ExtraKeys $ExtraTargetKeys)
    }

    $worktree = [string](Get-RelayField $doc 'worktree')
    if ([string]::IsNullOrWhiteSpace($worktree)) { $worktree = 'all' }

    $config = [pscustomobject]@{
        worktree    = $worktree
        targets     = @($targets)
        targetNames = @($targets | ForEach-Object { $_.name })
    }

    # Single-destination aliases, so a legacy config keeps the flat shape that
    # older callers and docs use. They stay empty when several destinations
    # exist, because then no single value would be true.
    $only = $null
    if (@($targets).Count -eq 1) { $only = @($targets)[0] }
    foreach ($field in @('urlPrefix', 'pageId', 'worktreeId', 'composerRole', 'composerName', 'composerSelector', 'composerIndex',
            'sendKey', 'sendRef', 'sendSelector', 'replyExpression', 'settleMs', 'pollMs', 'timeoutMs')) {
        $value = if ($null -ne $only) { Get-RelayField $only $field } else { if ($field -in @('settleMs', 'pollMs', 'timeoutMs', 'composerIndex')) { $null } else { '' } }
        $config | Add-Member -NotePropertyName $field -NotePropertyValue $value
    }
    return $config
}

function Resolve-RelayTarget {
    <#
      The only place a destination is chosen. The name must match one
      configured destination exactly, whole and complete: no prefix, no
      substring, no wildcard, no fallback to whichever destination is
      configured or open. A single-destination config may omit the name, which
      is what keeps the original one-dot setup working unchanged.
    #>
    param([Parameter(Mandatory)]$Config, [string]$Destination)
    $targets = @(Get-RelayField $Config 'targets')
    if ($targets.Count -eq 0) {
        throw (New-RelayFailure 'RLY116' 'no destinations are configured; there is nowhere to carry this message')
    }
    if ([string]::IsNullOrWhiteSpace($Destination)) {
        if ($targets.Count -eq 1) { return $targets[0] }
        $names = ($targets | ForEach-Object { "  - {0}" -f $_.name }) -join "`n"
        throw (New-RelayFailure 'RLY112' ("{0} destinations are configured, so name exactly one with -Destination:$`n{1}" -f $targets.Count, $names))
    }
    $hits = @($targets | Where-Object { $_.name -eq $Destination })
    if ($hits.Count -eq 0) {
        $names = ($targets | ForEach-Object { "  - {0}" -f $_.name }) -join "`n"
        throw (New-RelayFailure 'RLY110' ("destination '$Destination' is not configured; refusing to fall back to another destination. Configured destinations:`n{0}" -f $names))
    }
    if ($hits.Count -gt 1) {
        $names = ($hits | ForEach-Object { $_.name }) -join "', '"
        throw (New-RelayFailure 'RLY111' "destination '$Destination' matches several configured names ('$names'); destination names must be distinguishable without relying on letter case")
    }
    return $hits[0]
}

function Select-DotTab {
    <#
      Picks exactly one tab. Selection order: URL prefix filter, optional
      worktree id filter, optional pinned page id. Anything other than exactly
      one survivor is a hard stop so the relay can never type into the wrong
      conversation.
    #>
    param(
        [AllowEmptyCollection()][object[]]$Tabs,
        [Parameter(Mandatory)][string]$UrlPrefix,
        [string]$PageId,
        [string]$WorktreeId
    )
    $candidates = @()
    if ($null -ne $Tabs) {
        $candidates = @($Tabs | Where-Object {
                $_ -and ([string](Get-RelayField $_ 'url')).StartsWith($UrlPrefix, [System.StringComparison]::OrdinalIgnoreCase)
            })
    }
    if (-not [string]::IsNullOrWhiteSpace($WorktreeId)) {
        $candidates = @($candidates | Where-Object { [string](Get-RelayField $_ 'worktreeId') -eq $WorktreeId })
    }

    if (-not [string]::IsNullOrWhiteSpace($PageId)) {
        $pinned = @($candidates | Where-Object { [string](Get-RelayField $_ 'browserPageId') -eq $PageId })
        if ($pinned.Count -eq 1) { return $pinned[0] }
        throw (New-RelayFailure 'RLY010' "this destination's pinned pageId is not open at $UrlPrefix in the configured worktree; refusing to guess")
    }

    if ($candidates.Count -eq 1) { return $candidates[0] }
    if ($candidates.Count -eq 0) {
        throw (New-RelayFailure 'RLY012' "no browser tab matches $UrlPrefix in the configured worktree")
    }
    $described = ($candidates | ForEach-Object { "  - page {0} ({1})" -f (Get-RelayField $_ 'browserPageId'), [string](Get-RelayField $_ 'url') }) -join "`n"
    throw (New-RelayFailure 'RLY013' ("{0} tabs match {1}; pin this destination's pageId (or its worktreeId) so exactly one is selected:`n{2}" -f $candidates.Count, $UrlPrefix, $described))
}

function Select-ComposerRef {
    <#
      Resolves the message input from an accessibility snapshot's ref map.
      With several matches the caller must state composer.index explicitly.
    #>
    param(
        [Parameter(Mandatory)]$Refs,
        [string]$RoleRegex = '^textbox$',
        [string]$NameRegex = '',
        [Nullable[int]]$Index = $null
    )
    $hits = New-Object System.Collections.Generic.List[object]
    foreach ($prop in $Refs.PSObject.Properties) {
        $role = [string](Get-RelayField $prop.Value 'role')
        $name = [string](Get-RelayField $prop.Value 'name')
        if (-not [string]::IsNullOrWhiteSpace($RoleRegex) -and -not ($role -match $RoleRegex)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($NameRegex) -and -not ($name -match $NameRegex)) { continue }
        $hits.Add([pscustomobject]@{ ref = $prop.Name; role = $role; name = $name })
    }
    if ($hits.Count -eq 0) {
        throw (New-RelayFailure 'RLY020' "no element matches composer role '$RoleRegex' and name '$NameRegex' in this snapshot")
    }
    if ($null -eq $Index) {
        if ($hits.Count -gt 1) {
            $described = ($hits | ForEach-Object { "  - {0} ({1}) {2}" -f $_.ref, $_.role, $_.name }) -join "`n"
            throw (New-RelayFailure 'RLY022' ("{0} elements look like the composer; set composer.index to pick one:`n{1}" -f $hits.Count, $described))
        }
        return $hits[0]
    }
    if ($Index -lt 0 -or $Index -ge $hits.Count) {
        throw (New-RelayFailure 'RLY021' "composer.index $Index is out of range for $($hits.Count) matching element(s)")
    }
    return $hits[[int]$Index]
}

function Get-SettledReply {
    <#
      Polls a text provider until the answer differs from the pre-send baseline
      and stops changing for settleMs. Never returns a partial answer as final.
    #>
    param(
        [Parameter(Mandatory)][scriptblock]$Poll,
        [string]$Baseline = '',
        [int]$TimeoutMs = 240000,
        [int]$PollMs = 2000,
        [int]$SettleMs = 3000,
        [scriptblock]$Sleep = { param($ms) Start-Sleep -Milliseconds $ms },
        [scriptblock]$Clock = { Get-Date }
    )
    $started = & $Clock
    $last = $null
    $lastChange = $null
    while ($true) {
        $now = & $Clock
        if (($now - $started).TotalMilliseconds -gt $TimeoutMs) { break }
        $text = & $Poll
        if ($null -ne $text) { $text = [string]$text } else { $text = '' }
        if ([string]::IsNullOrWhiteSpace($text) -or $text -eq $Baseline) { $text = $null }
        if ($null -ne $text) {
            if ($null -eq $last -or $text -ne $last) {
                $last = $text
                $lastChange = $now
            }
            elseif ((($now - $lastChange).TotalMilliseconds) -ge $SettleMs) {
                return $last
            }
        }
        & $Sleep $PollMs
    }
    if ($null -ne $last) {
        throw (New-RelayFailure 'RLY301' 'the dot answer was still changing when the wait timed out; nothing was relayed')
    }
    throw (New-RelayFailure 'RLY300' 'no new dot answer appeared before the wait timed out; nothing was relayed')
}

function New-ReplyTarget {
    <#
      Decides where the answer goes back to. This is the ONLY place a reply
      destination is chosen, and it is chosen from the original request:
        orchestration -> orca orchestration reply --id <original message>
        bot-thread    -> orca bot reply (the thread/issue that woke this run)
        stdout        -> the caller's own chat turn
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('stdout', 'orchestration', 'bot-thread')][string]$Source,
        [string]$MessageId,
        [string]$From
    )
    switch ($Source) {
        'orchestration' {
            if ([string]::IsNullOrWhiteSpace($MessageId)) {
                throw (New-RelayFailure 'RLY030' 'source orchestration needs the original message id (--message-id) so the answer returns to its requester')
            }
            $argv = @('orchestration', 'reply', '--id', $MessageId, '--body-file', '<BODY_FILE>')
            if (-not [string]::IsNullOrWhiteSpace($From)) { $argv += @('--from', $From) }
            return [pscustomobject]@{ kind = 'orchestration'; messageId = $MessageId; argvTemplate = $argv }
        }
        'bot-thread' {
            return [pscustomobject]@{ kind = 'bot-thread'; messageId = ''; argvTemplate = @('bot', 'reply', '--text-file', '<BODY_FILE>') }
        }
        default {
            return [pscustomobject]@{ kind = 'stdout'; messageId = ''; argvTemplate = @() }
        }
    }
}

function Get-RelayReplyText {
    param([Parameter(Mandatory)][scriptblock]$Orca, [Parameter(Mandatory)][string]$PageId, [Parameter(Mandatory)][string]$Expression)
    $raw = Invoke-RelayOrca -Orca $Orca -Argv @('eval', '--page', $PageId, '--expression', $Expression, '--json')
    $result = ConvertFrom-RelayEnvelope -Json $raw -What 'orca eval'
    $value = Get-RelayField $result 'result'
    if ($null -eq $value) { return '' }
    return ([string]$value)
}

function Invoke-DotRelay {
    <#
      One-shot relay to one named destination. With -NoSend nothing is typed
      and no reply is sent: it resolves the destination, the tab, the composer
      and the reply target, then returns the exact command sequence it would
      run.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Body,
        [string]$Destination,
        [ValidateSet('stdout', 'orchestration', 'bot-thread')][string]$Source = 'stdout',
        [string]$MessageId,
        [string]$From,
        [string]$ReplyPath,
        [switch]$NoSend,
        [scriptblock]$Orca
    )
    if ([string]::IsNullOrWhiteSpace($Body)) {
        throw (New-RelayFailure 'RLY100' 'the message body is empty; nothing to forward')
    }
    if ($null -eq $Orca) { $Orca = ${function:Invoke-OrcaCommand} }

    # Fail on an unknown destination and on a bad reply destination before
    # anything reaches the page: neither may be discovered half way through.
    $dest = Resolve-RelayTarget -Config $Config -Destination $Destination
    $target = New-ReplyTarget -Source $Source -MessageId $MessageId -From $From

    $worktree = [string](Get-RelayField $Config 'worktree')
    $urlPrefix = [string](Get-RelayField $dest 'urlPrefix')
    $pageIdPin = [string](Get-RelayField $dest 'pageId')
    $worktreeIdPin = [string](Get-RelayField $dest 'worktreeId')
    $expression = [string](Get-RelayField $dest 'replyExpression')

    # 1. Locate this destination's tab inside the configured scope only.
    $tabsRaw = Invoke-RelayOrca -Orca $Orca -Argv @('tab', 'list', '--worktree', $worktree, '--json')
    $tabsResult = ConvertFrom-RelayEnvelope -Json $tabsRaw -What 'orca tab list'
    $tabs = @(Get-RelayField $tabsResult 'tabs')
    $tab = Select-DotTab -Tabs $tabs -UrlPrefix $urlPrefix -PageId $pageIdPin -WorktreeId $worktreeIdPin
    $pageId = [string](Get-RelayField $tab 'browserPageId')
    if ([string]::IsNullOrWhiteSpace($pageId)) {
        throw (New-RelayFailure 'RLY011' 'the selected tab has no browser page id')
    }

    # 2. Re-read that exact tab and re-assert the URL prefix.
    $showRaw = Invoke-RelayOrca -Orca $Orca -Argv @('tab', 'show', '--page', $pageId, '--json')
    $shown = Get-RelayField (ConvertFrom-RelayEnvelope -Json $showRaw -What 'orca tab show') 'tab'
    $shownUrl = [string](Get-RelayField $shown 'url')
    if (-not $shownUrl.StartsWith($urlPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (New-RelayFailure 'RLY014' "tab $pageId moved to a URL outside $urlPrefix; refusing to type into it")
    }

    # 3. Resolve the composer: an explicit selector when the page exposes no
    #    accessible name for its message box, otherwise a fresh snapshot plus
    #    the configured role and name.
    $composerSelector = [string](Get-RelayField $dest 'composerSelector')
    if (-not [string]::IsNullOrWhiteSpace($composerSelector)) {
        $composerRef = $composerSelector
        $composerName = $composerSelector
    }
    else {
        $snapRaw = Invoke-RelayOrca -Orca $Orca -Argv @('snapshot', '--page', $pageId, '--interactive', '--compact', '--json')
        $snapshot = ConvertFrom-RelayEnvelope -Json $snapRaw -What 'orca snapshot'
        $refs = Get-RelayField $snapshot 'refs'
        if ($null -eq $refs) { throw (New-RelayFailure 'RLY023' 'the snapshot contained no element refs') }
        $composer = Select-ComposerRef -Refs $refs `
            -RoleRegex ([string](Get-RelayField $dest 'composerRole')) `
            -NameRegex ([string](Get-RelayField $dest 'composerName')) `
            -Index (Get-RelayField $dest 'composerIndex')
        $composerRef = "@$($composer.ref)"
        $composerName = $composer.name
    }

    # 4. Baseline: the last answer that already exists, so only a NEW one counts.
    $baseline = Get-RelayReplyText -Orca $Orca -PageId $pageId -Expression $expression

    $sendKey = [string](Get-RelayField $dest 'sendKey')
    $sendRef = [string](Get-RelayField $dest 'sendRef')
    $sendSelector = [string](Get-RelayField $dest 'sendSelector')
    $submitArgv = if (-not [string]::IsNullOrWhiteSpace($sendSelector)) {
        @('click', '--page', $pageId, '--element', $sendSelector)
    }
    elseif ([string]::IsNullOrWhiteSpace($sendRef)) {
        @('keypress', '--page', $pageId, '--key', $sendKey)
    }
    else {
        @('click', '--page', $pageId, '--element', $sendRef)
    }
    $verifyArgv = @('get', '--what', 'value', '--page', $pageId, '--element', $composerRef, '--json')
    $fillArgv = @('fill', '--page', $pageId, '--element', $composerRef, '--value-stdin')
    $pollArgv = @('eval', '--page', $pageId, '--expression', $expression, '--json')

    $resolution = [pscustomobject]@{
        destination  = [string](Get-RelayField $dest 'name')
        label        = [string](Get-RelayField $dest 'label')
        pageId       = $pageId
        url          = $shownUrl
        worktreeId   = [string](Get-RelayField $shown 'worktreeId')
        composerRef  = $composerRef
        composerName = $composerName
        baseline     = $baseline
        replyTarget  = $target.kind
    }

    $planned = [pscustomobject]@{
        fill   = $fillArgv
        submit = $submitArgv
        verify = $verifyArgv
        poll   = $pollArgv
        reply  = $target.argvTemplate
    }

    if ($NoSend) {
        return [pscustomobject]@{
            status     = 'planned'
            resolution = $resolution
            planned    = $planned
            replyText  = ''
            replyPath  = ''
        }
    }

    # 5. Send exactly once: body goes over stdin, never through argv.
    [void](Invoke-RelayOrca -Orca $Orca -Argv $fillArgv -Stdin $Body)
    [void](Invoke-RelayOrca -Orca $Orca -Argv $submitArgv)

    # 6. Confirm the composer is empty. If it is not, the send is unconfirmed:
    #    stop without resending, exactly as the transport-status rule requires.
    $verifyRaw = Invoke-RelayOrca -Orca $Orca -Argv $verifyArgv
    $verifyResult = ConvertFrom-RelayEnvelope -Json $verifyRaw -What 'orca get value'
    $remaining = [string](Get-RelayField $verifyResult 'value')
    if (-not [string]::IsNullOrWhiteSpace($remaining)) {
        throw (New-RelayFailure 'RLY200' 'the composer still holds text after submit, so the send is unconfirmed; nothing was resent and nothing was relayed')
    }

    # 7. Wait for a new, settled answer.
    $replyText = Get-SettledReply -Poll {
        Get-RelayReplyText -Orca $Orca -PageId $pageId -Expression $expression
    } -Baseline $baseline `
        -TimeoutMs ([int](Get-RelayField $dest 'timeoutMs')) `
        -PollMs ([int](Get-RelayField $dest 'pollMs')) `
        -SettleMs ([int](Get-RelayField $dest 'settleMs'))

    if ([string]::IsNullOrWhiteSpace($replyText)) {
        throw (New-RelayFailure 'RLY302' 'the dot answer was empty; nothing was relayed')
    }

    # 8. Hand the answer back, verbatim, to the original requester.
    $outPath = $ReplyPath
    if ([string]::IsNullOrWhiteSpace($outPath)) {
        $outPath = Join-Path ([System.IO.Path]::GetTempPath()) ("relay-reply-{0}.txt" -f ([guid]::NewGuid().ToString('n')))
    }
    $outDir = Split-Path -Parent $outPath
    if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
    [System.IO.File]::WriteAllText($outPath, $replyText, [System.Text.UTF8Encoding]::new($false))

    if ($target.kind -ne 'stdout') {
        $replyArgv = @($target.argvTemplate | ForEach-Object {
                if ($_ -eq '<BODY_FILE>') { $outPath } else { $_ }
            })
        [void](Invoke-RelayOrca -Orca $Orca -Argv $replyArgv)
    }

    return [pscustomobject]@{
        status     = 'replied'
        resolution = $resolution
        planned    = $planned
        replyText  = $replyText
        replyPath  = $outPath
    }
}

Export-ModuleMember -Function Get-RelayField, New-RelayFailure, Get-RelayErrorCode,
Get-RelayKeyNames, Assert-RelayAllowedKeys, Invoke-OrcaCommand, Invoke-RelayOrca,
ConvertFrom-RelayEnvelope, New-RelayTargetDefinition, Get-RelayConfig, Resolve-RelayTarget,
Select-DotTab, Select-ComposerRef, Get-SettledReply, New-ReplyTarget,
Get-RelayReplyText, Invoke-DotRelay
