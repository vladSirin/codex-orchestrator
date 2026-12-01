[CmdletBinding()]
param(
    [string]$WorkDir = (Get-Location).Path,
    [ValidateSet('workspace-write', 'read-only')]
    [string]$Mode = 'workspace-write',
    [switch]$StrictSandbox,
    [string]$Prompt = '',
    [string]$PromptFile = '',
    [string]$SessionId = '',
    [string]$Model = '',
    [ValidateSet('', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra')]
    [string]$ReasoningEffort = '',
    [string]$Changelist = '',
    [string]$OutDir = '',
    [switch]$DryRun,
    [string]$OutputSchema = '',
    [switch]$ResumeLast,
    [ValidateSet('', 'implement', 'review', 'plan', 'research')]
    [string]$Role = '',
    [string]$StateFile = '',
    [string]$ConversationId = '',
    [string]$UsageDataDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Resolve-CodexModel {
    <#
    .SYNOPSIS
        Resolve dynamic model aliases (such as `latest-astra`) against Codex's models cache.
    #>
    [CmdletBinding()]
    param(
        [string]$Model = '',
        [string]$ModelsCachePath = (Join-Path $env:USERPROFILE '.codex\models_cache.json')
    )

    if ([string]::IsNullOrWhiteSpace($Model)) {
        return ''
    }

    $trimmed = $Model.Trim()
    if (-not $trimmed.Equals('latest-astra', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $trimmed
    }

    $fallback = 'gpt-6.2-astra'
    if (-not [string]::IsNullOrWhiteSpace($ModelsCachePath) -and (Test-Path -LiteralPath $ModelsCachePath)) {
        try {
            $raw = [System.IO.File]::ReadAllText($ModelsCachePath, [System.Text.UTF8Encoding]::new($false))
            $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $parsed -and $parsed.PSObject.Properties['models'] -and $null -ne $parsed.models) {
                $candidates = @($parsed.models | Where-Object {
                    $null -ne $_ -and
                    $_.PSObject.Properties['slug'] -and
                    ([string]$_.slug -match 'astra') -and
                    ((-not $_.PSObject.Properties['visibility']) -or ([string]$_.visibility -eq 'list'))
                })
                if ($candidates.Count -gt 0) {
                    $best = $candidates | Sort-Object `
                        @{ Expression = { if ($_.PSObject.Properties['priority'] -and $null -ne $_.priority) { [int]$_.priority } else { [int]::MaxValue } } }, `
                        @{ Expression = { [string]$_.slug } } | Select-Object -First 1
                    if ($null -ne $best -and -not [string]::IsNullOrWhiteSpace([string]$best.slug)) {
                        return ([string]$best.slug).Trim()
                    }
                }
            }
        } catch {
            # Fall back cleanly when cache is missing or malformed.
        }
    }

    return $fallback
}

function Build-CodexArguments {
    <#
    .SYNOPSIS
        Build CLI argument list for fresh `codex exec` or resumed `codex exec resume`.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('workspace-write', 'read-only')]
        [string]$Mode = 'workspace-write',
        [bool]$StrictSandbox = $false,
        [Parameter(Mandatory)]
        [string]$WorkDir,
        [string]$SessionId = '',
        [string]$Model = '',
        [string]$ReasoningEffort = '',
        [Parameter(Mandatory)]
        [string]$LastMessagePath,
        [string]$OutputSchema = ''
    )

    $argList = [System.Collections.Generic.List[string]]::new()

    if ([string]::IsNullOrWhiteSpace($SessionId)) {
        $argList.Add('exec')
        # codex exec rejects combining -s with --approve-for-me (exit code 2).
        if ($Mode -eq 'read-only') {
            $argList.Add('-s')
            $argList.Add('read-only')
        } elseif ($StrictSandbox) {
            $argList.Add('-s')
            $argList.Add('workspace-write')
        } else {
            $argList.Add('--approve-for-me')
        }
        $argList.Add('-C')
        $argList.Add($WorkDir)
    } else {
        $argList.Add('exec')
        $argList.Add('resume')
        $argList.Add($SessionId.Trim())
        # codex exec resume does not support -s, --approve-for-me, or -C.
        $argList.Add('-c')
        $argList.Add("sandbox_mode=`"$Mode`"")
    }

    if (-not [string]::IsNullOrWhiteSpace($Model)) {
        $argList.Add('-m')
        $argList.Add($Model.Trim())
    }

    if (-not [string]::IsNullOrWhiteSpace($ReasoningEffort)) {
        $argList.Add('-c')
        $argList.Add("model_reasoning_effort=`"$($ReasoningEffort.Trim())`"")
    }

    $argList.Add('--skip-git-repo-check')
    $argList.Add('--json')
    $argList.Add('-o')
    $argList.Add($LastMessagePath)
    if (-not [string]::IsNullOrWhiteSpace($OutputSchema)) {
        $argList.Add('--output-schema')
        $argList.Add($OutputSchema.Trim())
    }
    $argList.Add('-')

    return ,($argList.ToArray())
}

function Resolve-CodexRole {
    param(
        [string]$Role,
        [string]$Mode
    )

    if (-not [string]::IsNullOrWhiteSpace($Role)) {
        return $Role.Trim().ToLowerInvariant()
    }
    if ($Mode -eq 'workspace-write') {
        return 'implement'
    }
    return 'review'
}

function Get-CodexStateKey {
    param(
        [string]$WorkDir,
        [string]$Role,
        [string]$Changelist
    )

    $normDir = [System.IO.Path]::GetFullPath($WorkDir).TrimEnd([char[]]@('\', '/')).ToLowerInvariant()
    $clKey = if ([string]::IsNullOrWhiteSpace($Changelist)) { '-' } else { $Changelist.Trim() }
    return "$normDir|$clKey|$Role"
}

function Read-CodexSessionMap {
    param([string]$StateFile)

    $map = [ordered]@{}
    try {
        $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StateFile)
        # Allow a writer to replace the file while this reader holds the old version open.
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        try {
            $reader = [System.IO.StreamReader]::new($stream)
            try {
                $raw = $reader.ReadToEnd()
            } finally {
                $reader.Dispose()
            }
        } finally {
            $stream.Dispose()
        }
        if ($raw.TrimStart().StartsWith('{')) {
            $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
            foreach ($property in $parsed.PSObject.Properties) {
                $map[$property.Name] = $property.Value
            }
        }
    } catch {
        # Missing, unreadable, and malformed state all behave as an empty map.
        return [ordered]@{}
    }
    return $map
}

function Read-CodexLastSession {
    param(
        [string]$StateFile,
        [string]$Key
    )

    $map = Read-CodexSessionMap -StateFile $StateFile
    $entry = $map[$Key]
    if ($null -ne $entry -and $entry.PSObject.Properties['session_id']) {
        $savedId = $entry.session_id
        if ($savedId -is [string] -and -not [string]::IsNullOrWhiteSpace($savedId)) {
            return $savedId
        }
    }
    return ''
}

function Write-CodexLastSession {
    param(
        [string]$StateFile,
        [string]$Key,
        [string]$SessionId,
        [string]$Mode,
        [string]$WorkDir,
        [string]$Changelist
    )

    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StateFile)
    $parent = [System.IO.Path]::GetDirectoryName($path)
    [void][System.IO.Directory]::CreateDirectory($parent)
    $tempPath = Join-Path $parent ('.codex-state-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $mutex = [System.Threading.Mutex]::new($false, 'codex-orchestrator-session-state')
    try {
        try {
            $locked = $mutex.WaitOne([TimeSpan]::FromSeconds(5))
        } catch [System.Threading.AbandonedMutexException] {
            $locked = $true
        }
        if (-not $locked) {
            throw 'Timed out waiting to update Codex session state.'
        }
        try {
            $map = Read-CodexSessionMap -StateFile $path
            $map[$Key] = [ordered]@{
                session_id = $SessionId
                updated_at = (Get-Date).ToString('o')
                mode       = $Mode
                work_dir   = $WorkDir
                changelist = $Changelist
            }
            $json = $map | ConvertTo-Json -Depth 10
            [System.IO.File]::WriteAllText($tempPath, $json, [System.Text.UTF8Encoding]::new($false))
            # Replace the map only after the complete JSON has been written.
            if ([System.IO.File]::Exists($path)) {
                [System.IO.File]::Replace($tempPath, $path, [NullString]::Value)
            } else {
                [System.IO.File]::Move($tempPath, $path)
            }
        } finally {
            $mutex.ReleaseMutex()
        }
    } finally {
        $mutex.Dispose()
        [System.IO.File]::Delete($tempPath)
    }
}

function Test-CodexSessionIdMatch {
    param([string]$Requested, [string]$Observed)

    $requestedGuid = [guid]::Empty
    if ([guid]::TryParse($Requested, [ref]$requestedGuid)) {
        $observedGuid = [guid]::Empty
        return ([guid]::TryParse($Observed, [ref]$observedGuid) -and $requestedGuid -eq $observedGuid)
    }
    return [string]::Equals($Requested, $Observed, [System.StringComparison]::Ordinal)
}

function Parse-CodexEvents {
    <#
    .SYNOPSIS
        Parse Codex JSONL event stream into structured session, command, file, and error summaries.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$Lines = @(),
        [string]$FallbackSessionId = ''
    )

    $sessionId = $FallbackSessionId
    $observedSessionId = ''
    $conflictingSessionIds = $false
    $lastAgentMessage = ''
    $commands = [System.Collections.Generic.List[object]]::new()
    $fileChanges = [System.Collections.Generic.List[object]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()
    $errorCodes = [System.Collections.Generic.List[string]]::new()
    $usage = $null
    $measuredUsage = $null
    $turnId = ''
    $turnCompleted = $false
    $turnFailed = $false

    if ($null -eq $Lines) {
        $Lines = @()
    }

    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        if (-not $line.TrimStart().StartsWith('{')) {
            continue
        }

        $ev = $null
        try {
            $ev = $line | ConvertFrom-Json -ErrorAction Stop
        } catch {
            # Ignore non-JSON stderr/log lines if any interleaved.
            continue
        }

        if ($null -eq $ev -or -not $ev.PSObject.Properties['type']) {
            continue
        }

        if ($ev.type -in @('turn.started', 'turn.completed', 'turn.failed') -and
            $ev.PSObject.Properties['turn_id'] -and $ev.turn_id -is [string]) {
            $turnId = $ev.turn_id
        }
        if ($ev.type -in @('turn.completed', 'turn.failed') -and $ev.PSObject.Properties['usage'] -and
            $null -ne $ev.usage) {
            $measuredUsage = $ev.usage
        }
        switch ([string]$ev.type) {
            'thread.started' {
                if ($ev.PSObject.Properties['thread_id'] -and $ev.thread_id -is [string] -and
                    -not [string]::IsNullOrWhiteSpace($ev.thread_id)) {
                    if ($observedSessionId -and -not (Test-CodexSessionIdMatch $observedSessionId $ev.thread_id)) {
                        $conflictingSessionIds = $true
                    }
                    $observedSessionId = $ev.thread_id
                    $sessionId = $observedSessionId
                }
            }
            'item.completed' {
                if (-not $ev.PSObject.Properties['item'] -or $null -eq $ev.item) {
                    continue
                }
                $item = $ev.item
                $itemType = if ($item.PSObject.Properties['type']) { [string]$item.type } else { '' }
                switch ($itemType) {
                    'agent_message' {
                        if ($item.PSObject.Properties['text']) {
                            $lastAgentMessage = [string]$item.text
                        }
                    }
                    'command_execution' {
                        $commands.Add([pscustomobject]@{
                            command   = if ($item.PSObject.Properties['command']) { [string]$item.command } else { '' }
                            exit_code = if ($item.PSObject.Properties['exit_code']) { $item.exit_code } else { $null }
                            status    = if ($item.PSObject.Properties['status']) { [string]$item.status } else { '' }
                        })
                    }
                    'file_change' {
                        if ($item.PSObject.Properties['changes'] -and $null -ne $item.changes) {
                            foreach ($chg in @($item.changes)) {
                                $fileChanges.Add($chg)
                            }
                        } else {
                            $fileChanges.Add($item)
                        }
                    }
                }
            }
            'turn.completed' {
                $turnCompleted = $true
                if ($ev.PSObject.Properties['usage']) {
                    $usage = $ev.usage
                }
            }
            'turn.failed' {
                $turnFailed = $true
                $msg = ''
                if ($ev.PSObject.Properties['error'] -and $null -ne $ev.error) {
                    if ($ev.error.PSObject.Properties['type'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.error.type)) {
                        $errorCodes.Add([string]$ev.error.type)
                    }
                    if ($ev.error.PSObject.Properties['code'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.error.code)) {
                        $errorCodes.Add([string]$ev.error.code)
                    }
                    if ($ev.error.PSObject.Properties['message']) {
                        $msg = [string]$ev.error.message
                    }
                }
                if ([string]::IsNullOrWhiteSpace($msg)) {
                    if ($ev.PSObject.Properties['message']) {
                        $msg = [string]$ev.message
                    } else {
                        $msg = ($ev | ConvertTo-Json -Compress)
                    }
                }
                if ($ev.PSObject.Properties['code'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.code)) {
                    $errorCodes.Add([string]$ev.code)
                }
                if (-not [string]::IsNullOrWhiteSpace($msg)) {
                    $errors.Add($msg)
                }
            }
            'error' {
                $msg = ''
                if ($ev.PSObject.Properties['error'] -and $null -ne $ev.error) {
                    if ($ev.error.PSObject.Properties['type'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.error.type)) {
                        $errorCodes.Add([string]$ev.error.type)
                    }
                    if ($ev.error.PSObject.Properties['code'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.error.code)) {
                        $errorCodes.Add([string]$ev.error.code)
                    }
                }
                if ($ev.PSObject.Properties['code'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.code)) {
                    $errorCodes.Add([string]$ev.code)
                }
                if ($ev.PSObject.Properties['message']) {
                    $msg = [string]$ev.message
                } elseif ($ev.PSObject.Properties['error'] -and $null -ne $ev.error -and $ev.error.PSObject.Properties['message']) {
                    $msg = [string]$ev.error.message
                } else {
                    $msg = ($ev | ConvertTo-Json -Compress)
                }
                if (-not [string]::IsNullOrWhiteSpace($msg)) {
                    $errors.Add($msg)
                }
            }
        }
    }

    return [pscustomobject]@{
        session_id              = $sessionId
        observed_session_id     = $observedSessionId
        conflicting_session_ids = $conflictingSessionIds
        last_agent_message      = $lastAgentMessage
        commands                = @($commands.ToArray())
        file_changes            = @($fileChanges.ToArray())
        errors                  = @($errors.ToArray())
        error_codes             = @($errorCodes.ToArray())
        usage                   = $usage
        measured_usage          = $measuredUsage
        turn_id                 = $turnId
        turn_completed          = $turnCompleted
        turn_failed             = $turnFailed
    }
}

function Resolve-CodexQuotaResetAt {
    <#
    .SYNOPSIS
        Parse a Codex quota reset time or duration into an ISO-8601 timestamp string.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()][string]$Detail = '',
        [Nullable[DateTimeOffset]]$ReferenceTime = $null
    )

    if ([string]::IsNullOrWhiteSpace($Detail)) {
        return ''
    }

    $hasExplicitRef = ($null -ne $ReferenceTime)
    $now = if ($hasExplicitRef) { [DateTimeOffset]$ReferenceTime } else { [DateTimeOffset]::Now }
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture

    $convertTo24Hour = {
        param([int]$Hour, [int]$Minute, [int]$Second, [string]$AmPm)
        if ($Minute -lt 0 -or $Minute -gt 59 -or $Second -lt 0 -or $Second -gt 59) {
            return $null
        }
        if (-not [string]::IsNullOrWhiteSpace($AmPm)) {
            if ($Hour -lt 1 -or $Hour -gt 12) {
                return $null
            }
            $upper = $AmPm.ToUpperInvariant()
            if ($upper -eq 'AM') {
                $h = if ($Hour -eq 12) { 0 } else { $Hour }
                return [pscustomobject]@{ hour = $h; minute = $Minute; second = $Second }
            }
            if ($upper -eq 'PM') {
                $h = if ($Hour -eq 12) { 12 } else { $Hour + 12 }
                return [pscustomobject]@{ hour = $h; minute = $Minute; second = $Second }
            }
            return $null
        }
        if ($Hour -lt 0 -or $Hour -gt 23) {
            return $null
        }
        return [pscustomobject]@{ hour = $Hour; minute = $Minute; second = $Second }
    }

    $buildTimestamp = {
        param([int]$Year, [int]$Month, [int]$Day, [int]$Hour, [int]$Minute, [int]$Second, [bool]$IsUtc)
        $dt = [DateTime]::new($Year, $Month, $Day, $Hour, $Minute, $Second, [System.DateTimeKind]::Unspecified)
        if ($IsUtc) {
            return ([DateTimeOffset]::new($dt, [TimeSpan]::Zero)).ToOffset($now.Offset)
        }
        $offset = if ($hasExplicitRef) { $now.Offset } else { [System.TimeZoneInfo]::Local.GetUtcOffset($dt) }
        return [DateTimeOffset]::new($dt, $offset)
    }

    # 1. Explicit ISO-8601 timestamp after reset phrasing.
    $isoPattern = '(?i)\b(?:try\s+again|resets?|available\s+again|retry)\s+(?:at|after|on)\s+(?<iso>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2})?(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2}))'
    if ($Detail -match $isoPattern) {
        $parsedIso = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($Matches['iso'], $invariant, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedIso)) {
            return $parsedIso.ToOffset($now.Offset).ToString('yyyy-MM-ddTHH:mm:sszzz', $invariant)
        }
        return ''
    }

    # 2. Month + day (+ optional ordinal/year) + time (+ optional UTC/GMT).
    $monthDatePattern = '(?i)\b(?:try\s+again|resets?|available\s+again|retry)(?:\s+(?:at|on|after))?\s+(?<month>Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\s+(?<day>\d{1,2})(?:st|nd|rd|th)?(?:,?\s+(?<year>\d{4}))?(?:,?\s+(?:at\s+)?|\s+at\s+)(?<hour>\d{1,2}):(?<minute>\d{2})(?::(?<second>\d{2}))?\s*(?<ampm>AM|PM)?\b(?:\s*(?<tz>UTC|GMT)\b)?'
    if ($Detail -match $monthDatePattern) {
        $monthMap = @{
            jan = 1; january = 1; feb = 2; february = 2; mar = 3; march = 3
            apr = 4; april = 4; may = 5; jun = 6; june = 6; jul = 7; july = 7
            aug = 8; august = 8; sep = 9; sept = 9; september = 9
            oct = 10; october = 10; nov = 11; november = 11; dec = 12; december = 12
        }
        $monthNum = $monthMap[$Matches['month'].ToLowerInvariant()]
        $dayNum = [int]$Matches['day']
        $secNum = if ($Matches['second']) { [int]$Matches['second'] } else { 0 }
        $ampm = if ($Matches['ampm']) { [string]$Matches['ampm'] } else { '' }
        $hms = & $convertTo24Hour ([int]$Matches['hour']) ([int]$Matches['minute']) $secNum $ampm
        if ($null -eq $hms -or $null -eq $monthNum) {
            return ''
        }
        $isUtc = -not [string]::IsNullOrWhiteSpace($Matches['tz'])
        $hasYear = -not [string]::IsNullOrWhiteSpace($Matches['year'])
        $yearNum = if ($hasYear) { [int]$Matches['year'] } else { if ($isUtc) { $now.UtcDateTime.Year } else { $now.Year } }
        try {
            $dto = & $buildTimestamp $yearNum $monthNum $dayNum $hms.hour $hms.minute $hms.second $isUtc
            if (-not $hasYear -and $dto -lt $now.AddHours(-12)) {
                $dto = & $buildTimestamp ($yearNum + 1) $monthNum $dayNum $hms.hour $hms.minute $hms.second $isUtc
            }
            return $dto.ToString('yyyy-MM-ddTHH:mm:sszzz', $invariant)
        } catch {
            return ''
        }
    }

    # 3. Time-only on the same or next day.
    $timeOnlyPattern = '(?i)\b(?:try\s+again|resets?|available\s+again|retry)\s+(?:at|after)\s+(?<hour>\d{1,2}):(?<minute>\d{2})(?::(?<second>\d{2}))?\s*(?<ampm>AM|PM)?\b(?:\s*(?<tz>UTC|GMT)\b)?'
    if ($Detail -match $timeOnlyPattern) {
        $secNum = if ($Matches['second']) { [int]$Matches['second'] } else { 0 }
        $ampm = if ($Matches['ampm']) { [string]$Matches['ampm'] } else { '' }
        $hms = & $convertTo24Hour ([int]$Matches['hour']) ([int]$Matches['minute']) $secNum $ampm
        if ($null -eq $hms) {
            return ''
        }
        $isUtc = -not [string]::IsNullOrWhiteSpace($Matches['tz'])
        $baseDate = if ($isUtc) { $now.UtcDateTime.Date } else { $now.Date }
        try {
            $dto = & $buildTimestamp $baseDate.Year $baseDate.Month $baseDate.Day $hms.hour $hms.minute $hms.second $isUtc
            if ($dto -le $now) {
                $nextDate = $baseDate.AddDays(1)
                $dto = & $buildTimestamp $nextDate.Year $nextDate.Month $nextDate.Day $hms.hour $hms.minute $hms.second $isUtc
            }
            return $dto.ToString('yyyy-MM-ddTHH:mm:sszzz', $invariant)
        } catch {
            return ''
        }
    }

    # 4. Relative duration (e.g. "in 3 hours", "in 2h 15m", "in 1 day 2 hours 30 minutes").
    $durationPattern = '(?i)\b(?:try\s+again|resets?|available\s+again|retry)\s+in\s+(?<dur>(?:\d+\s*(?:days?|d|hours?|hrs?|hr|h|minutes?|mins?|min|m|seconds?|secs?|sec|s)(?:\s*(?:,|and)?\s*)?)+)'
    if ($Detail -match $durationPattern) {
        $unitMatches = [regex]::Matches($Matches['dur'], '(?i)(?<val>\d+)\s*(?<unit>days?|d|hours?|hrs?|hr|h|minutes?|mins?|min|m|seconds?|secs?|sec|s)\b')
        if ($unitMatches.Count -gt 0) {
            try {
                $span = [TimeSpan]::Zero
                foreach ($m in $unitMatches) {
                    $val = [int]$m.Groups['val'].Value
                    $unit = $m.Groups['unit'].Value.ToLowerInvariant()
                    if ($unit -match '^d') {
                        $span = $span.Add([TimeSpan]::FromDays($val))
                    } elseif ($unit -match '^h') {
                        $span = $span.Add([TimeSpan]::FromHours($val))
                    } elseif ($unit -match '^m') {
                        $span = $span.Add([TimeSpan]::FromMinutes($val))
                    } elseif ($unit -match '^s') {
                        $span = $span.Add([TimeSpan]::FromSeconds($val))
                    }
                }
                if ($span -gt [TimeSpan]::Zero) {
                    return $now.Add($span).ToString('yyyy-MM-ddTHH:mm:sszzz', $invariant)
                }
            } catch {
                return ''
            }
        }
    }

    return ''
}

function Get-CodexFailureClassification {
    <#
    .SYNOPSIS
        Classify failed Codex runs into quota_exhausted, validation_failed, or dispatch_failed.
    #>
    [CmdletBinding()]
    param(
        [bool]$Ok = $false,
        [int]$ExitCode = 0,
        [bool]$TurnFailed = $false,
        [AllowNull()][string[]]$Errors = @(),
        [AllowNull()][string[]]$ErrorCodes = @(),
        [AllowEmptyString()][string]$StderrText = '',
        [Nullable[DateTimeOffset]]$ReferenceTime = $null
    )

    if ($Ok) {
        return [pscustomobject]@{
            failure_kind    = ''
            quota_exhausted = $false
            quota_detail    = ''
            quota_resets_at = ''
        }
    }

    $terminalCodes = @('usage_limit_reached', 'usage_limit_exceeded', 'insufficient_quota', 'billing_hard_limit_reached')
    $quotaPattern = '(?i)\b(usage_limit_reached|usage_limit_exceeded|insufficient_quota|billing_hard_limit_reached)\b|you(?:''|\u2019)?ve\s+hit\s+your\s+usage\s+limit|you\s+have\s+(?:hit|reached)\s+your\s+usage\s+limit|usage\s+limit\s+(?:has\s+been\s+)?reached|(?:weekly|five[- ]hour|5[- ]hour)\s+limit\s+(?:has\s+been\s+)?reached|exceeded\s+your\s+current\s+quota|quota\s+exceeded|credit\s+balance\s+is\s+too\s+low|out\s+of\s+(?:usage|credits|quota)'

    $matchedCode = ''
    foreach ($code in @($ErrorCodes)) {
        if (-not [string]::IsNullOrWhiteSpace($code)) {
            $trimmedCode = $code.Trim().ToLowerInvariant()
            if ($terminalCodes -contains $trimmedCode) {
                $matchedCode = $trimmedCode
                break
            }
        }
    }

    $matchedDetail = ''
    foreach ($err in @($Errors)) {
        if (-not [string]::IsNullOrWhiteSpace($err) -and ($err -match $quotaPattern)) {
            $matchedDetail = $err.Trim()
            break
        }
    }

    if (-not $matchedDetail -and -not [string]::IsNullOrWhiteSpace($StderrText)) {
        foreach ($line in ($StderrText -split "\r?\n")) {
            if (-not [string]::IsNullOrWhiteSpace($line) -and ($line -match $quotaPattern)) {
                $matchedDetail = $line.Trim()
                break
            }
        }
    }

    if ($matchedCode -or $matchedDetail) {
        if (-not $matchedDetail) {
            $matchedDetail = $matchedCode
        }
        $resetsAt = Resolve-CodexQuotaResetAt -Detail $matchedDetail -ReferenceTime $ReferenceTime
        if ($matchedDetail.Length -gt 300) {
            $matchedDetail = $matchedDetail.Substring(0, 297) + '...'
        }
        return [pscustomobject]@{
            failure_kind    = 'quota_exhausted'
            quota_exhausted = $true
            quota_detail    = $matchedDetail
            quota_resets_at = $resetsAt
        }
    }

    $kind = if ($ExitCode -eq 0 -and -not $TurnFailed) { 'validation_failed' } else { 'dispatch_failed' }
    return [pscustomobject]@{
        failure_kind    = $kind
        quota_exhausted = $false
        quota_detail    = ''
        quota_resets_at = ''
    }
}

function Parse-P4OpenedLines {
    <#
    .SYNOPSIS
        Parse `p4 opened` output lines into structured depot file, action, and changelist entries.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$Lines = @()
    )

    $results = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $Lines) {
        return ,@()
    }

    $pattern = '^(?<depot>//.+?)#\d+\s+-\s+(?<action>\S+)\s+(?:(?<is_default>default)\s+change|change\s+(?<cl_num>\d+))\b'
    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        $trimmed = $line.Trim()
        if ($trimmed -match $pattern) {
            $cl = if ($Matches['is_default']) { 'default' } else { $Matches['cl_num'] }
            $results.Add([pscustomobject]@{
                depot_file = $Matches['depot']
                action     = $Matches['action']
                changelist = $cl
                raw        = $trimmed
            })
        }
    }

    return ,($results.ToArray())
}

function Test-PathIsWithinRoot {
    param(
        [Parameter(Mandatory)][string]$CandidatePath,
        [Parameter(Mandatory)][string]$RootPath
    )

    $normCandidate = [System.IO.Path]::GetFullPath($CandidatePath).TrimEnd([char[]]@('\', '/'))
    $normRoot = [System.IO.Path]::GetFullPath($RootPath).TrimEnd([char[]]@('\', '/'))

    if ([string]::Equals($normCandidate, $normRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    $prefix = $normRoot + [System.IO.Path]::DirectorySeparatorChar
    return $normCandidate.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Invoke-VcsRead {
    param(
        [string]$Command,
        [string]$WorkDir,
        [string[]]$Arguments
    )

    if (-not (Get-Command $Command -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ ok = $false; lines = @() }
    }

    if ($WorkDir) {
        Push-Location -LiteralPath $WorkDir
    }
    try {
        # Keep native stderr non-terminating in Windows PowerShell 5.1.
        $ErrorActionPreference = 'Continue'
        $PSNativeCommandUseErrorActionPreference = $false
        $lines = @(& $Command @Arguments 2>$null)
        return [pscustomobject]@{ ok = ($LASTEXITCODE -eq 0); lines = $lines }
    } finally {
        if ($WorkDir) {
            Pop-Location
        }
    }
}

function Test-NestedGitRoot {
    param([string]$WorkDir, [string]$ClientRoot)

    $client = [System.IO.DirectoryInfo]::new($ClientRoot).FullName.TrimEnd([char[]]@('\', '/'))
    $directory = [System.IO.DirectoryInfo]::new($WorkDir)
    while ($null -ne $directory -and $directory.FullName.TrimEnd([char[]]@('\', '/')) -ne $client) {
        # A linked worktree uses a .git file in place of a directory.
        if (Test-Path -LiteralPath (Join-Path $directory.FullName '.git')) {
            return $true
        }
        $directory = $directory.Parent
    }
    return $false
}

function Detect-VcsKind {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WorkDir)

    $inPerforceRoot = $false
    $info = Invoke-VcsRead -Command p4 -WorkDir $WorkDir -Arguments @('info')
    if ($info.ok) {
        foreach ($line in $info.lines) {
            if ($line -match '^Client root:\s*(.+)$') {
                $clientRoot = $Matches[1].Trim()
                $inPerforceRoot = $clientRoot -and $clientRoot -ne 'null' -and
                    (Test-PathIsWithinRoot -CandidatePath $WorkDir -RootPath $clientRoot)
                if ($inPerforceRoot -and -not (Test-NestedGitRoot -WorkDir $WorkDir -ClientRoot $clientRoot)) {
                    return 'p4'
                }
                break
            }
        }
    }

    $probe = Invoke-VcsRead -Command git -Arguments @('-C', $WorkDir, '--no-optional-locks', 'rev-parse', '--is-inside-work-tree')
    if ($probe.ok -and ($probe.lines -join '').Trim() -eq 'true') {
        return 'git'
    }
    if ($inPerforceRoot) {
        return 'p4'
    }
    return 'none'
}

function Get-VcsSnapshot {
    <#
    .SYNOPSIS
        Capture lightweight opened-file / working-tree metadata snapshot without repo-wide scans.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkDir,
        [ValidateSet('p4', 'git', 'none')]
        [string]$VcsKind = 'none'
    )

    $entries = @()
    $ok = $true
    switch ($VcsKind) {
        'p4' {
            $result = Invoke-VcsRead -Command p4 -WorkDir $WorkDir -Arguments @('opened')
            $ok = $result.ok
            if ($ok) {
                $entries = Parse-P4OpenedLines -Lines $result.lines
            }
        }
        'git' {
            $result = Invoke-VcsRead -Command git -Arguments @('-C', $WorkDir, '--no-optional-locks', 'status', '--porcelain=v1')
            $ok = $result.ok
            if ($ok) {
                $entries = @($result.lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            }
        }
    }
    return [pscustomobject]@{ snapshot_ok = $ok; entries = $entries }
}

function Compare-VcsSnapshots {
    <#
    .SYNOPSIS
        Compare pre- and post-dispatch VCS snapshots to isolate files touched during this run.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('p4', 'git', 'none')]
        [string]$VcsKind = 'none',
        [AllowNull()]
        [object[]]$Before = @(),
        [AllowNull()]
        [object[]]$After = @(),
        [string]$Changelist = '',
        [bool]$BeforeOk = $true,
        [bool]$AfterOk = $true
    )

    if ($null -eq $Before) { $Before = @() }
    if ($null -eq $After) { $After = @() }

    $addedOrChanged = @()
    $removed = @()
    $changelistFiles = @()
    $defaultClFiles = @()

    $snapshotOk = $BeforeOk -and $AfterOk
    if ($snapshotOk -and $VcsKind -eq 'p4') {
        $beforeSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in $Before) {
            if ($null -ne $entry -and $entry.PSObject.Properties['raw']) {
                [void]$beforeSet.Add([string]$entry.raw)
            }
        }
        $afterSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in $After) {
            if ($null -ne $entry -and $entry.PSObject.Properties['raw']) {
                [void]$afterSet.Add([string]$entry.raw)
            }
        }

        $addedOrChanged = @($After | Where-Object { -not $beforeSet.Contains([string]$_.raw) })
        $removed = @($Before | Where-Object { -not $afterSet.Contains([string]$_.raw) })
        if (-not [string]::IsNullOrWhiteSpace($Changelist)) {
            $changelistFiles = @($After | Where-Object { $_.changelist -eq $Changelist })
        }
        $defaultClFiles = @($addedOrChanged | Where-Object { $_.changelist -eq 'default' })
    } elseif ($snapshotOk -and $VcsKind -eq 'git') {
        $beforeSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($line in $Before) {
            [void]$beforeSet.Add([string]$line)
        }
        $afterSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($line in $After) {
            [void]$afterSet.Add([string]$line)
        }

        $addedOrChanged = @($After | Where-Object { -not $beforeSet.Contains([string]$_) })
        $removed = @($Before | Where-Object { -not $afterSet.Contains([string]$_) })
    }

    return [pscustomobject]@{
        snapshot_ok      = $snapshotOk
        before_ok        = $BeforeOk
        after_ok         = $AfterOk
        added_or_changed = @($addedOrChanged)
        removed          = @($removed)
        changelist_files = @($changelistFiles)
        default_cl_files = @($defaultClFiles)
    }
}

function New-CodexArtifactDirectory {
    param([string]$OutDir)

    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
    $root = [System.IO.Directory]::CreateDirectory($path).FullName
    $candidate = $root
    $priorArtifacts = @('events.jsonl', 'stderr.log', 'last-message.md', 'summary.json')
    while ($true) {
        $promptPath = Join-Path $candidate 'prompt.md'
        $occupied = $priorArtifacts | Where-Object { Test-Path -LiteralPath (Join-Path $candidate $_) } | Select-Object -First 1
        if (-not $occupied -and -not (Test-Path -LiteralPath $promptPath)) {
            try {
                # Claim the directory even when two callers select it at the same time.
                $claim = [System.IO.File]::Open($promptPath, [System.IO.FileMode]::CreateNew)
                $claim.Dispose()
                return $candidate
            } catch [System.IO.IOException] {
                if (-not (Test-Path -LiteralPath $promptPath)) { throw }
            }
        }
        $candidate = [System.IO.Directory]::CreateDirectory((Join-Path $root ('run-' + [guid]::NewGuid().ToString('N')))).FullName
    }
}

function Expand-CodexJsonString {
    param([string]$Token)

    $content = $Token.Substring(1, $Token.Length - 2)
    return [regex]::Replace($content, '\\(?:u([0-9a-fA-F]{4})|(["\\/bfnrt]))', {
        param($escape)
        if ($escape.Groups[1].Success) {
            return [string][char][Convert]::ToInt32($escape.Groups[1].Value, 16)
        }
        switch -CaseSensitive ($escape.Groups[2].Value) {
            'b' { return [string][char]8 }
            'f' { return [string][char]12 }
            'n' { return [string][char]10 }
            'r' { return [string][char]13 }
            't' { return [string][char]9 }
            default { return $escape.Groups[2].Value }
        }
    })
}

function Read-CodexJsonNumber {
    param([System.Text.RegularExpressions.Match]$Token, [bool]$IncludeNumberKind)

    $text = $Token.Groups['number'].Value
    $fraction = $Token.Groups['fraction'].Value
    $digits = ($Token.Groups['whole'].Value + $fraction).TrimStart([char]'0')
    $significant = $digits.TrimEnd([char]'0')
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $scale = [System.Numerics.BigInteger]::Zero
    if (-not $significant) {
        $sign = 0
        $significant = '0'
    } else {
        $sign = if ($text.StartsWith('-')) { -1 } else { 1 }
        $exponentText = $Token.Groups['exponent'].Value
        if ($exponentText) {
            $scale = [System.Numerics.BigInteger]::Parse($exponentText, $culture)
        }
        # The value is sign * digits * 10^scale. Strip zeros so equivalent tokens compare equally.
        $scale = $scale + ($digits.Length - $significant.Length) - $fraction.Length
    }
    $number = [pscustomobject]@{ sign = $sign; digits = $significant; scale = $scale; is_integer = ($scale -ge 0) }
    if ($IncludeNumberKind) {
        return $number
    }
    return ConvertTo-CodexJsonNumber $number
}

function Compare-CodexJsonNumber {
    param([pscustomobject]$Left, [pscustomobject]$Right)

    if ($Left.sign -ne $Right.sign) {
        return $Left.sign.CompareTo($Right.sign)
    }
    if ($Left.sign -eq 0) { return 0 }

    $leftOrder = $Left.scale + $Left.digits.Length
    $rightOrder = $Right.scale + $Right.digits.Length
    $comparison = [System.Numerics.BigInteger]::Compare($leftOrder, $rightOrder)
    if ($comparison -eq 0) {
        # At equal magnitude order, omitted right-hand zeros do not change ordinal ordering.
        $comparison = [string]::CompareOrdinal($Left.digits, $Right.digits)
    }
    return $Left.sign * $comparison
}

function ConvertTo-CodexJsonNumber {
    param([pscustomobject]$Number, [string]$Path = '$')

    # Keep integers and decimals only when their exact value can be written to summary JSON.
    $precisionError = "$Path cannot be represented as a finite JSON number without precision loss."
    if ($Number.scale -lt -28 -or $Number.digits.Length -gt 29 -or ($Number.scale + $Number.digits.Length) -gt 29) {
        throw $precisionError
    }
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $coefficient = $Number.digits
    if ($Number.scale -gt 0) {
        $coefficient += '0' * [int]$Number.scale
    }
    $maxCoefficient = [decimal]::MaxValue.ToString($culture)
    if ($coefficient.Length -eq $maxCoefficient.Length -and [string]::CompareOrdinal($coefficient, $maxCoefficient) -gt 0) {
        throw $precisionError
    }

    $text = if ($Number.sign -lt 0) { "-$coefficient" } else { $coefficient }
    if ($Number.scale -lt 0) {
        $text += 'e' + $Number.scale.ToString($culture)
    } else {
        $integer = 0L
        if ([long]::TryParse($text, [System.Globalization.NumberStyles]::Integer, $culture, [ref]$integer)) {
            return $integer
        }
    }
    return [decimal]::Parse($text, [System.Globalization.NumberStyles]::Float, $culture)
}

function Read-CodexJsonValue {
    param($Reader, [int]$Depth)

    if ($Depth -ge 100) { throw 'The JSON document exceeds the supported nesting depth.' }

    $token = $Reader.Token
    $Reader.Token = $token.NextMatch()
    if ($token.Groups['string'].Success) {
        return Expand-CodexJsonString $token.Groups['string'].Value
    }
    if ($token.Groups['number'].Success) {
        return Read-CodexJsonNumber $token $Reader.IncludeNumberKind
    }

    switch -CaseSensitive ($token.Groups['symbol'].Value) {
        '{' {
            $object = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
            if ($Reader.Token.Groups['symbol'].Value -cne '}') {
                while ($true) {
                    $keyToken = $Reader.Token
                    $colon = $keyToken.NextMatch()
                    if (-not $keyToken.Groups['string'].Success -or $colon.Groups['symbol'].Value -cne ':') {
                        throw 'The JSON object contains invalid JSON syntax. Expected a quoted key and colon.'
                    }
                    $key = Expand-CodexJsonString $keyToken.Groups['string'].Value
                    if ($object.Contains($key)) {
                        throw "The JSON object contains a duplicate key '$key'."
                    }
                    $Reader.Token = $colon.NextMatch()
                    $object.Add($key, (Read-CodexJsonValue $Reader ($Depth + 1)))
                    if ($Reader.Token.Groups['symbol'].Value -cne ',') { break }
                    $Reader.Token = $Reader.Token.NextMatch()
                }
            }
            if ($Reader.Token.Groups['symbol'].Value -cne '}') {
                throw 'The JSON object contains invalid JSON syntax. Expected a comma or closing brace.'
            }
            $Reader.Token = $Reader.Token.NextMatch()
            return ,$object
        }
        '[' {
            $items = [System.Collections.Generic.List[object]]::new()
            if ($Reader.Token.Groups['symbol'].Value -cne ']') {
                while ($true) {
                    $items.Add((Read-CodexJsonValue $Reader ($Depth + 1)))
                    if ($Reader.Token.Groups['symbol'].Value -cne ',') { break }
                    $Reader.Token = $Reader.Token.NextMatch()
                }
            }
            if ($Reader.Token.Groups['symbol'].Value -cne ']') {
                throw 'The JSON array contains invalid JSON syntax. Expected a comma or closing bracket.'
            }
            $Reader.Token = $Reader.Token.NextMatch()
            return ,($items.ToArray())
        }
        'true' { return $true }
        'false' { return $false }
        'null' { return $null }
        default { throw 'The document contains invalid JSON syntax. Expected a JSON value.' }
    }
}

function ConvertFrom-CodexJson {
    param([string]$Text, [switch]$IncludeNumberKind)

    # Match only at the current offset and consume only whitespace allowed by JSON.
    $pattern = @'
(?x)\G[\x20\t\r\n]*(?:
    (?<string>"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*")
  | (?<number>-?(?<whole>0|[1-9][0-9]*)(?:\.(?<fraction>[0-9]+))?(?:[eE](?<exponent>[+-]?[0-9]+))?)
  | (?<symbol>true|false|null|[{}\[\]:,])
  | (?<end>\z)
)
'@
    $reader = @{ Token = [regex]::Match($Text, $pattern); IncludeNumberKind = [bool]$IncludeNumberKind }
    $value = Read-CodexJsonValue $reader 0
    if (-not $reader.Token.Groups['end'].Success) {
        throw 'The document contains invalid JSON syntax after the root value.'
    }
    return ,$value
}

function Convert-CodexOutputValue {
    param($Value, $Schema, [string]$Path, [bool]$TwoAxis)

    if ($Schema -isnot [System.Collections.IDictionary]) {
        $Schema = @{}
    }
    $kind = if ($null -eq $Value) { 'null' }
    elseif ($Value -is [System.Collections.IDictionary]) { 'object' }
    elseif ($Value -is [array]) { 'array' }
    elseif ($Value -is [string]) { 'string' }
    elseif ($Value -is [bool]) { 'boolean' }
    elseif ($Value.is_integer) { 'integer' }
    else { 'number' }
    $isNumber = $kind -in @('integer', 'number')

    if ($Schema.Contains('type')) {
        $types = @($Schema['type'])
        if ($kind -cnotin $types -and -not ($kind -eq 'integer' -and 'number' -cin $types)) {
            throw "$Path must have JSON type $($types -join ' or ')."
        }
    }
    if ($Schema.Contains('enum')) {
        $allowed = $false
        foreach ($candidate in $Schema['enum']) {
            if ($null -eq $candidate) {
                $allowed = ($kind -eq 'null')
            } elseif ($candidate -is [pscustomobject]) {
                $allowed = $isNumber -and (Compare-CodexJsonNumber $Value $candidate) -eq 0
            } elseif ($candidate -is [string]) {
                $allowed = ($kind -eq 'string') -and ($Value -ceq $candidate)
            } elseif ($candidate -is [bool]) {
                $allowed = ($kind -eq 'boolean') -and ($Value -eq $candidate)
            } elseif ($candidate -is [System.Collections.IDictionary]) {
                $allowed = ($kind -eq 'object') -and (($Value | ConvertTo-Json -Depth 100 -Compress) -ceq ($candidate | ConvertTo-Json -Depth 100 -Compress))
            } elseif ($candidate -is [array]) {
                $allowed = ($kind -eq 'array') -and (($Value | ConvertTo-Json -Depth 100 -Compress) -ceq ($candidate | ConvertTo-Json -Depth 100 -Compress))
            }
            if ($allowed) { break }
        }
        if (-not $allowed) { throw "$Path must be one of the schema's allowed values." }
    }
    if ($TwoAxis -and $Path -cmatch '^\$\.(summary|findings\[\d+\]\.(title|anchor|recommendation)|next_steps\[\d+\])$' -and
        ($kind -ne 'string' -or [string]::IsNullOrWhiteSpace($Value))) {
        throw "$Path must be a non-empty string."
    }

    switch ($kind) {
        'object' {
            foreach ($name in $Schema['required']) {
                if (-not $Value.Contains($name)) { throw "$Path.$name is required." }
            }
            $properties = $Schema['properties']
            foreach ($name in @($Value.psbase.Keys)) {
                $childSchema = $null
                if ($properties -is [System.Collections.IDictionary] -and $properties.Contains($name)) {
                    $childSchema = $properties[$name]
                } elseif ($Schema['additionalProperties'] -is [bool] -and -not $Schema['additionalProperties']) {
                    throw "$Path.$name is not in the schema."
                }
                $Value[$name] = Convert-CodexOutputValue $Value[$name] $childSchema "$Path.$name" $TwoAxis
            }
        }
        'array' {
            for ($i = 0; $i -lt $Value.Length; $i++) {
                $Value[$i] = Convert-CodexOutputValue $Value[$i] $Schema['items'] "$Path[$i]" $TwoAxis
            }
        }
        { $_ -in @('integer', 'number') } {
            if ($Schema.Contains('minimum') -and (Compare-CodexJsonNumber $Value $Schema['minimum']) -lt 0) {
                throw "$Path is below the schema minimum."
            }
            if ($Schema.Contains('maximum') -and (Compare-CodexJsonNumber $Value $Schema['maximum']) -gt 0) {
                throw "$Path exceeds the schema maximum."
            }
            $Value = ConvertTo-CodexJsonNumber $Value $Path
        }
        'string' {
            if ($Schema.Contains('minLength') -and $Value.Length -lt (ConvertTo-CodexJsonNumber $Schema['minLength'] $Path)) {
                throw "$Path is shorter than the schema minimum length."
            }
        }
    }
    return ,$Value
}

function ConvertFrom-CodexStructuredOutput {
    param([string]$Message, $Schema)

    if ([string]::IsNullOrWhiteSpace($Message)) {
        throw 'The final message is empty.'
    }
    $value = ConvertFrom-CodexJson -Text $Message -IncludeNumberKind
    if ($value -isnot [System.Collections.IDictionary]) {
        throw 'The final message must be a JSON object.'
    }
    $twoAxis = $Schema['title'] -ceq 'Two-Axis Review'
    return Convert-CodexOutputValue $value $Schema '$' $twoAxis
}

function Invoke-CodexDispatch {
    [CmdletBinding()]
    param(
        [string]$WorkDir,
        [string]$Mode,
        [bool]$StrictSandbox,
        [string]$Prompt,
        [string]$PromptFile,
        [string]$SessionId,
        [string]$Model,
        [string]$ReasoningEffort,
        [string]$Changelist,
        [string]$OutDir,
        [bool]$DryRun,
        [string]$OutputSchema = '',
        [bool]$ResumeLast = $false,
        [string]$Role = '',
        [string]$StateFile = '',
        [bool]$SessionIdSpecified = $false,
        [string]$ConversationId = '',
        [string]$UsageDataDir = ''
    )

    $hasPrompt = -not [string]::IsNullOrWhiteSpace($Prompt)
    $hasPromptFile = -not [string]::IsNullOrWhiteSpace($PromptFile)
    if ($hasPrompt -and $hasPromptFile) {
        [Console]::Error.WriteLine('Error: Specify either -Prompt or -PromptFile, not both.')
        exit 1
    }
    if (-not $hasPrompt -and -not $hasPromptFile) {
        [Console]::Error.WriteLine('Error: One of -Prompt or -PromptFile is required.')
        exit 1
    }
    $hasSessionId = $SessionIdSpecified -or (-not [string]::IsNullOrEmpty($SessionId))
    if ($ResumeLast -and $hasSessionId) {
        [Console]::Error.WriteLine('Error: Specify either -SessionId or -ResumeLast, not both.')
        exit 1
    }

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [Console]::InputEncoding = $utf8NoBom
    [Console]::OutputEncoding = $utf8NoBom
    $OutputEncoding = $utf8NoBom

    $resolvedWorkDir = (Resolve-Path -LiteralPath $WorkDir -ErrorAction Stop).ProviderPath
    $resolvedRole = Resolve-CodexRole -Role $Role -Mode $Mode
    $stateKey = Get-CodexStateKey -WorkDir $resolvedWorkDir -Role $resolvedRole -Changelist $Changelist
    if ([string]::IsNullOrWhiteSpace($StateFile)) {
        $StateFile = Join-Path ([System.IO.Path]::GetTempPath()) 'codex-orchestrator\state.json'
    }
    $resolvedStateFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($StateFile)
    if ($ResumeLast) {
        $SessionId = Read-CodexLastSession -StateFile $resolvedStateFile -Key $stateKey
        if ([string]::IsNullOrWhiteSpace($SessionId)) {
            [Console]::Error.WriteLine("Error: No saved Codex session for '$stateKey' in '$resolvedStateFile'.")
            exit 1
        }
    }
    if ($hasSessionId -or $ResumeLast) {
        $parsedGuid = [guid]::Empty
        if ([string]::IsNullOrWhiteSpace($SessionId) -or -not [guid]::TryParse($SessionId, [ref]$parsedGuid)) {
            if ($ResumeLast) {
                [Console]::Error.WriteLine("Error: -ResumeLast requires a verified session UUID for '$stateKey' in '$resolvedStateFile'.")
            } else {
                [Console]::Error.WriteLine('Error: -SessionId requires a verified session UUID.')
            }
            exit 1
        }
        $SessionId = $parsedGuid.ToString('D')
    }

    $resolvedOutputSchema = ''
    $schema = $null
    if (-not [string]::IsNullOrWhiteSpace($OutputSchema)) {
        try {
            $resolvedOutputSchema = (Resolve-Path -LiteralPath $OutputSchema.Trim() -ErrorAction Stop).ProviderPath
            if (-not [System.IO.File]::Exists($resolvedOutputSchema)) {
                throw 'The schema path must refer to a file.'
            }
            $schemaText = [System.IO.File]::ReadAllText($resolvedOutputSchema, $utf8NoBom)
            $schema = ConvertFrom-CodexJson -Text $schemaText -IncludeNumberKind
            if ($schema -isnot [System.Collections.IDictionary] -or $schema['type'] -cne 'object') {
                throw 'Codex requires an object-root output schema.'
            }
        } catch {
            [Console]::Error.WriteLine("Error: Cannot use -OutputSchema '$OutputSchema'. $($_.Exception.Message)")
            exit 1
        }
    }

    $promptText = ''
    if ($hasPromptFile) {
        $resolvedPromptFile = (Resolve-Path -LiteralPath $PromptFile -ErrorAction Stop).ProviderPath
        $promptText = [System.IO.File]::ReadAllText($resolvedPromptFile, $utf8NoBom)
    } else {
        $promptText = $Prompt
    }

    if ([string]::IsNullOrWhiteSpace($promptText)) {
        [Console]::Error.WriteLine('Error: Resolved prompt text is empty.')
        exit 1
    }

    if ([string]::IsNullOrWhiteSpace($OutDir)) {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $suffix = [guid]::NewGuid().ToString('N').Substring(0, 6)
        $OutDir = Join-Path ([System.IO.Path]::GetTempPath()) "codex-orchestrator\$stamp-$suffix"
    }
    $resolvedOutDir = New-CodexArtifactDirectory -OutDir $OutDir

    $promptOutPath = Join-Path $resolvedOutDir 'prompt.md'
    $eventsPath = Join-Path $resolvedOutDir 'events.jsonl'
    $stderrPath = Join-Path $resolvedOutDir 'stderr.log'
    $lastMessagePath = Join-Path $resolvedOutDir 'last-message.md'
    $summaryPath = Join-Path $resolvedOutDir 'summary.json'

    [System.IO.File]::WriteAllText($promptOutPath, $promptText, $utf8NoBom)

    $resolvedModel = Resolve-CodexModel -Model $Model

    $codexArgs = Build-CodexArguments `
        -Mode $Mode `
        -StrictSandbox $StrictSandbox `
        -WorkDir $resolvedWorkDir `
        -SessionId $SessionId `
        -Model $resolvedModel `
        -ReasoningEffort $ReasoningEffort `
        -LastMessagePath $lastMessagePath `
        -OutputSchema $resolvedOutputSchema

    if ($DryRun) {
        $drySummary = [ordered]@{
            dry_run           = $true
            command           = 'codex'
            args              = @($codexArgs)
            work_dir          = $resolvedWorkDir
            out_dir           = $resolvedOutDir
            mode              = $Mode
            session_id        = $SessionId
            resumed_from_last = [bool]$ResumeLast
            role              = $resolvedRole
            state_key         = $stateKey
            output_schema     = $resolvedOutputSchema
            requested_model   = $Model
            resolved_model    = $resolvedModel
            reasoning_effort  = $ReasoningEffort
        }
        $dryJson = $drySummary | ConvertTo-Json -Depth 6
        [Console]::Out.WriteLine($dryJson)
        exit 0
    }

    if (-not (Get-Command codex -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('Error: `codex` executable not found on PATH.')
        exit 1
    }

    $vcsKind = Detect-VcsKind -WorkDir $resolvedWorkDir
    $beforeSnap = Get-VcsSnapshot -WorkDir $resolvedWorkDir -VcsKind $vcsKind

    if ([string]::IsNullOrWhiteSpace($ConversationId)) { $ConversationId = $env:ANTIGRAVITY_CONVERSATION_ID }
    $usageReceipt = $null
    $usageBaseline = $null
    if (-not [string]::IsNullOrWhiteSpace($ConversationId)) {
        try {
            . (Join-Path $PSScriptRoot 'session-usage.ps1') -ConversationId $ConversationId
            $resolvedUsageDataDir = Get-CodexOrchestratorDataRoot -DataDir $UsageDataDir
            $dispatchRunId = [guid]::NewGuid().ToString('N')
            $usageReceipt = @{
                ConversationId = $ConversationId; DataDir = $resolvedUsageDataDir; RunId = $dispatchRunId
                StartedAt = [DateTimeOffset]::UtcNow; IsResume = [bool]$SessionId
                RequestedSessionId = $SessionId; Role = $resolvedRole
            }
            if ($SessionId) { $usageBaseline = Get-CodexRolloutBaseline -SessionId $SessionId }
            Write-CodexPendingUsageReceipt @usageReceipt -OutDir $resolvedOutDir
        } catch {
            [Console]::Error.WriteLine("Warning: Could not write pending Codex usage. $($_.Exception.Message)")
        }
    }

    $parsed = $null
    $ok = $false
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $exitCode = 1
        $prevEap = $ErrorActionPreference
        $prevNativeEap = Get-Variable PSNativeCommandUseErrorActionPreference -ValueOnly -ErrorAction SilentlyContinue
        Push-Location -LiteralPath $resolvedWorkDir
        try {
            $ErrorActionPreference = 'Continue'
            $PSNativeCommandUseErrorActionPreference = $false
            $promptText | & codex @codexArgs 1> $eventsPath 2> $stderrPath
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap
            $PSNativeCommandUseErrorActionPreference = $prevNativeEap
            $sw.Stop()
            Pop-Location
        }

        $afterSnap = Get-VcsSnapshot -WorkDir $resolvedWorkDir -VcsKind $vcsKind
        $vcsDelta = Compare-VcsSnapshots -VcsKind $vcsKind -Before $beforeSnap.entries -After $afterSnap.entries `
            -Changelist $Changelist -BeforeOk $beforeSnap.snapshot_ok -AfterOk $afterSnap.snapshot_ok

        $eventLines = if (Test-Path -LiteralPath $eventsPath) {
            [System.IO.File]::ReadAllLines($eventsPath, $utf8NoBom)
        } else {
            @()
        }
        $parsed = Parse-CodexEvents -Lines $eventLines -FallbackSessionId $SessionId

        $finalMessage = ''
        if (Test-Path -LiteralPath $lastMessagePath) {
            $finalMessage = [System.IO.File]::ReadAllText($lastMessagePath, $utf8NoBom)
        }
        if ([string]::IsNullOrWhiteSpace($finalMessage)) {
            $finalMessage = $parsed.last_agent_message
        }

        $maxPreviewChars = 1500
        $preview = if ($finalMessage.Length -gt $maxPreviewChars) {
            $finalMessage.Substring(0, $maxPreviewChars) + "`n... [truncated; full message in $lastMessagePath]"
        } else {
            $finalMessage
        }

        $failedCommands = @($parsed.commands | Where-Object { $null -ne $_.exit_code -and [int]$_.exit_code -ne 0 })
        $errors = @($parsed.errors)
        $ok = ($exitCode -eq 0) -and $parsed.turn_completed -and (-not $parsed.turn_failed)
        if (-not $parsed.turn_completed) {
            $errors += 'Codex did not report turn.completed.'
        }
        if ($parsed.conflicting_session_ids) {
            $errors += 'Codex emitted conflicting thread.started session IDs.'
            $ok = $false
        } elseif (-not [string]::IsNullOrWhiteSpace($SessionId)) {
            $requestedSessionId = $SessionId.Trim()
            if (-not $parsed.observed_session_id) {
                $errors += "Codex did not report a thread.started session ID for resume '$requestedSessionId'."
                $ok = $false
            } elseif (-not (Test-CodexSessionIdMatch $requestedSessionId $parsed.observed_session_id)) {
                $errors += "Codex resumed session '$($parsed.observed_session_id)' instead of requested session '$requestedSessionId'."
                $ok = $false
            }
        }
        $structuredOutput = $null
        if ([string]::IsNullOrWhiteSpace($finalMessage)) {
            $errors += 'The final message is empty or contains only whitespace.'
            $ok = $false
        } elseif ($resolvedOutputSchema) {
            try {
                $value = ConvertFrom-CodexStructuredOutput -Message $finalMessage -Schema $schema
                if ($ok) { $structuredOutput = $value }
            } catch {
                $errors += "Output schema validation failed. $($_.Exception.Message)"
                $ok = $false
            }
        }
    } catch {
        $ok = $false
        throw
    } finally {
        if ($null -ne $usageReceipt) {
            try {
                $usageEvidence = @{}
                if ($null -ne $parsed) {
                    $usageEvidence = @{
                        Usage = $parsed.measured_usage
                        ObservedSessionId = $parsed.observed_session_id
                        ConflictingSessionIds = $parsed.conflicting_session_ids
                        TurnId = $parsed.turn_id
                    }
                }
                Write-CodexDispatchUsage @usageReceipt @usageEvidence -Baseline $usageBaseline -ResolvedModel $resolvedModel -Succeeded $ok
            } catch {
                [Console]::Error.WriteLine("Warning: Could not finalize Codex usage. $($_.Exception.Message)")
            }
        }
    }
    $observedGuid = [guid]::Empty
    if ($ok -and [guid]::TryParse($parsed.observed_session_id, [ref]$observedGuid)) {
        try {
            Write-CodexLastSession -StateFile $resolvedStateFile -Key $stateKey -SessionId $observedGuid.ToString('D') `
                -Mode $Mode -WorkDir $resolvedWorkDir -Changelist $Changelist
        } catch {
            [Console]::Error.WriteLine("Warning: Could not save Codex session state to '$resolvedStateFile'. $($_.Exception.Message)")
        }
    }

    $stderrText = ''
    if (-not $ok -and (Test-Path -LiteralPath $stderrPath)) {
        $stderrText = [System.IO.File]::ReadAllText($stderrPath, $utf8NoBom)
    }
    $completedAt = [DateTimeOffset]::Now
    $failureInfo = Get-CodexFailureClassification -Ok $ok -ExitCode $exitCode -TurnFailed $parsed.turn_failed `
        -Errors $errors -ErrorCodes $parsed.error_codes -StderrText $stderrText -ReferenceTime $completedAt

    $summary = [ordered]@{
        ok                   = [bool]$ok
        exit_code            = [int]$exitCode
        failure_kind         = $failureInfo.failure_kind
        quota_exhausted      = [bool]$failureInfo.quota_exhausted
        quota_detail         = $failureInfo.quota_detail
        quota_resets_at      = $failureInfo.quota_resets_at
        duration_sec         = [Math]::Round($sw.Elapsed.TotalSeconds, 2)
        completed_at         = $completedAt.ToString('yyyy-MM-ddTHH:mm:sszzz', [System.Globalization.CultureInfo]::InvariantCulture)
        work_dir             = $resolvedWorkDir
        mode                 = $Mode
        session_id           = $parsed.session_id
        observed_session_id  = $parsed.observed_session_id
        resumed_from_last    = [bool]$ResumeLast
        role                 = $resolvedRole
        state_key            = $stateKey
        output_schema        = $resolvedOutputSchema
        structured_output    = $structuredOutput
        requested_model      = $Model
        resolved_model       = $resolvedModel
        reasoning_effort     = $ReasoningEffort
        changelist           = $Changelist
        vcs_kind             = $vcsKind
        out_dir              = $resolvedOutDir
        artifacts            = [ordered]@{
            prompt       = $promptOutPath
            events       = $eventsPath
            stderr       = $stderrPath
            last_message = $lastMessagePath
            summary      = $summaryPath
        }
        last_message_preview = $preview
        commands             = @($parsed.commands)
        failed_commands      = @($failedCommands)
        file_changes         = @($parsed.file_changes)
        errors               = $errors
        usage                = $parsed.usage
        vcs_delta            = $vcsDelta
    }

    $summaryDepth = if ($null -ne $structuredOutput) { 100 } else { 10 }
    $summaryJson = $summary | ConvertTo-Json -Depth $summaryDepth
    [System.IO.File]::WriteAllText($summaryPath, $summaryJson, $utf8NoBom)
    [Console]::Out.WriteLine($summaryJson)

    if ($ok) {
        exit 0
    } elseif ($exitCode -ne 0) {
        exit $exitCode
    } else {
        exit 1
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-CodexDispatch `
        -WorkDir $WorkDir `
        -Mode $Mode `
        -StrictSandbox ([bool]$StrictSandbox) `
        -Prompt $Prompt `
        -PromptFile $PromptFile `
        -SessionId $SessionId `
        -Model $Model `
        -ReasoningEffort $ReasoningEffort `
        -Changelist $Changelist `
        -OutDir $OutDir `
        -DryRun ([bool]$DryRun) `
        -OutputSchema $OutputSchema `
        -ResumeLast ([bool]$ResumeLast) `
        -Role $Role `
        -StateFile $StateFile `
        -SessionIdSpecified ($PSBoundParameters.ContainsKey('SessionId')) `
        -ConversationId $ConversationId `
        -UsageDataDir $UsageDataDir
}
