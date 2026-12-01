[CmdletBinding()]
param(
    [string]$ConversationId = '',
    [string]$TranscriptPath = '',
    [string]$DataDir = '',
    [ValidateSet('markdown', 'json')]
    [string]$Format = 'markdown'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-UsageField {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return ,$Object[$Name] }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return ,$property.Value }
    return $null
}

function Get-CodexOrchestratorDataRoot {
    param([string]$DataDir = '')
    if ([string]::IsNullOrEmpty($DataDir)) { $DataDir = $env:CODEX_ORCHESTRATOR_DATA_DIR }
    if ([string]::IsNullOrEmpty($DataDir)) {
        $userHome = if ($HOME) { $HOME } else { $env:USERPROFILE }
        $DataDir = Join-Path $userHome '.gemini\codex-orchestrator'
    } elseif (-not [IO.Path]::IsPathRooted($DataDir) -or
        ([IO.Path]::DirectorySeparatorChar -eq '\' -and $DataDir -notmatch '^(?:[A-Za-z]:[/\\]|[/\\]{2})')) {
        throw "DataDir and CODEX_ORCHESTRATOR_DATA_DIR must be absolute paths: '$DataDir'."
    }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DataDir)
}

function ConvertTo-UsagePathSegment {
    param([string]$Id)
    $segment = $Id -creplace '[^a-zA-Z0-9._-]', '_'
    if ([string]::IsNullOrWhiteSpace($Id) -or $segment -match '^\.+$') {
        throw 'A non-empty usage ID is required.'
    }
    return $segment
}

function Get-UsageConversationDirectory {
    param([string]$ConversationId, [string]$DataDir)
    $root = Get-CodexOrchestratorDataRoot -DataDir $DataDir
    $segment = ConvertTo-UsagePathSegment $ConversationId
    return Join-Path (Join-Path $root 'usage-v1') $segment
}

function Read-UsageJson {
    param([string]$Path)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false, $true))
        try {
            $json = $reader.ReadToEnd()
            if ($json -notmatch '^\s*\{') { throw 'Expected a usage JSON object.' }
            return ConvertFrom-Json -InputObject $json
        } finally {
            $reader.Dispose()
        }
    } finally {
        $stream.Dispose()
    }
}

function Write-UsageJson {
    param([string]$Path, $Value)
    $dir = [IO.Path]::GetDirectoryName($Path)
    $null = [IO.Directory]::CreateDirectory($dir)
    $temporary = Join-Path $dir ([guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $json = ConvertTo-Json -InputObject $Value -Depth 12 -Compress
        [IO.File]::WriteAllText($temporary, $json, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporary, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } finally {
        [IO.File]::Delete($temporary)
    }
}

function ConvertTo-CodexUsageCounters {
    param($Usage, [switch]$RequireAnyField)
    if ($null -ne $Usage -and $Usage -isnot [pscustomobject] -and $Usage -isnot [System.Collections.IDictionary]) {
        throw 'Codex usage counters must be an object.'
    }
    $counters = [ordered]@{}
    $foundPrimaryCounter = $false
    foreach ($name in @('input_tokens', 'cached_input_tokens', 'cache_write_input_tokens', 'output_tokens', 'reasoning_output_tokens')) {
        $value = Get-UsageField $Usage $name
        if ($null -ne $value -and (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 0)) {
            throw "Invalid Codex usage counter: $name."
        }
        if ($null -ne $value -and ($name -ceq 'input_tokens' -or $name -ceq 'output_tokens')) {
            $foundPrimaryCounter = $true
        }
        $counters[$name] = [long]$value
    }
    if ($RequireAnyField) {
        if (-not $foundPrimaryCounter) { throw 'Missing Codex usage counters.' }
        if (([decimal]$counters.cached_input_tokens + [decimal]$counters.cache_write_input_tokens) -gt [decimal]$counters.input_tokens) {
            throw 'Codex cache counters exceed input_tokens.'
        }
    }
    return $counters
}

function Test-CodexUsageCountersMatch {
    param([System.Collections.IDictionary]$Left, [System.Collections.IDictionary]$Right)
    foreach ($name in $Left.Keys) {
        if ($Left[$name] -ne $Right[$name]) { return $false }
    }
    return $true
}

function Get-UsageCodexHome {
    param([string]$CodexHome)
    if (-not $CodexHome) { $CodexHome = $env:CODEX_HOME }
    if (-not $CodexHome) {
        $userHome = if ($HOME) { $HOME } else { $env:USERPROFILE }
        $CodexHome = Join-Path $userHome '.codex'
    }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CodexHome)
}

function Get-CodexDefaultModel {
    param([string]$CodexHome = '')
    try {
        $path = Join-Path (Get-UsageCodexHome $CodexHome) 'config.toml'
        if ([IO.File]::Exists($path)) {
            foreach ($line in [IO.File]::ReadAllLines($path)) {
                if ($line -match '^\s*\[') { break }
                if ($line -match '^\s*model\s*=\s*"([^"]+)"\s*(?:#.*)?$') { return $Matches[1] }
            }
        }
    } catch {
        # Model config is optional.
    }
    return ''
}

function Get-CodexRolloutBaseline {
    param([string]$SessionId, [string]$CodexHome = '', $Previous)
    $result = [pscustomobject]@{
        found = $false; verified = $false; path = ''; line_count = 0L; session_id = ''
        last_turn_id = ''; last_model = ''; total_token_usage = $null; token_line = 0L
        prefix_matches = $false; new_turn_count = 0; matches_session = $true
        intervening_token_before_new_turn = $false
    }
    $session = [guid]::Empty
    if (-not [guid]::TryParse($SessionId, [ref]$session) -or $session -eq [guid]::Empty) { return $result }
    $result.session_id = $session.ToString('D')
    $newTurns = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $previousLine = if ($null -ne $Previous) { $Previous.line_count } else { 0L }
    $previousTurn = if ($null -ne $Previous) { $Previous.last_turn_id } else { '' }
    $gapOpen = $false
    $lastValidUsage = $null
    $rolloutStream = $null
    $reader = $null
    try {
        $dir = Join-Path (Get-UsageCodexHome $CodexHome) 'sessions'
        if (-not [IO.Directory]::Exists($dir)) { return $result }
        $files = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter "*$($result.session_id).jsonl" |
            Select-Object -First 2)
        if ($files.Count -ne 1) { return $result }
        $result.found = $true
        $result.path = $files[0].FullName
        $rolloutStream = [IO.File]::Open($result.path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
            ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        $reader = [IO.StreamReader]::new($rolloutStream)
        while ($null -ne ($line = $reader.ReadLine())) {
            $result.line_count++
            $recordType = $null
            $payload = $null
            $payloadType = $null
            if (-not [string]::IsNullOrWhiteSpace($line)) {
                try { $event = ConvertFrom-Json -InputObject $line } catch { $event = $null }
                # Check the root token because ConvertFrom-Json can unwrap a singleton array.
                $validRecord = $line -match '^\s*\{' -and
                    ($event -is [pscustomobject] -or $event -is [System.Collections.IDictionary])
                if ($validRecord) {
                    $recordType = Get-UsageField $event 'type'
                    $payload = Get-UsageField $event 'payload'
                    $validRecord = $recordType -is [string] -and -not [string]::IsNullOrWhiteSpace($recordType)
                    if ($validRecord -and $recordType -cin @('session_meta', 'turn_context', 'event_msg')) {
                        $validRecord = $payload -is [pscustomobject] -or $payload -is [System.Collections.IDictionary]
                        if ($validRecord -and $recordType -ceq 'event_msg') {
                            $payloadType = Get-UsageField $payload 'type'
                            $validRecord = $payloadType -is [string] -and -not [string]::IsNullOrWhiteSpace($payloadType)
                        }
                    }
                }
                if (-not $validRecord) {
                    if ($null -ne $Previous -and $result.line_count -gt $previousLine) {
                        throw 'Malformed rollout record after resume baseline.'
                    }
                    $gapOpen = $true
                    $result.total_token_usage = $null
                    $result.token_line = 0L
                    $recordType = $null
                }
            }
            switch -CaseSensitive ($recordType) {
                'session_meta' {
                    $metaId = [guid]::Empty
                    if (-not [guid]::TryParse((Get-UsageField $payload 'id'), [ref]$metaId) -or $metaId -ne $session) {
                        $result.matches_session = $false
                        return $result
                    }
                }
                'turn_context' {
                    $result.last_turn_id = [string](Get-UsageField $payload 'turn_id')
                    $result.last_model = [string](Get-UsageField $payload 'model')
                    if ($result.line_count -gt $previousLine -and -not [string]::IsNullOrWhiteSpace($result.last_turn_id) -and
                        $result.last_turn_id -cne $previousTurn) {
                        $null = $newTurns.Add($result.last_turn_id)
                    }
                }
                'event_msg' {
                    if ($payloadType -cne 'token_count') { break }
                    $info = Get-UsageField $payload 'info'
                    if ($null -eq $info) { break }
                    if ($null -ne $Previous -and $result.line_count -gt $previousLine -and $newTurns.Count -eq 0) {
                        $result.intervening_token_before_new_turn = $true
                    }
                    $usage = Get-UsageField $info 'total_token_usage'
                    if ($null -eq $usage) { throw 'Malformed token_count info missing total_token_usage.' }
                    $nextUsage = ConvertTo-CodexUsageCounters $usage -RequireAnyField
                    if ($null -ne $lastValidUsage) {
                        foreach ($counter in $nextUsage.Keys) {
                            if ($nextUsage[$counter] -lt $lastValidUsage[$counter]) {
                                throw "Rollout cumulative counter decreased: $counter."
                            }
                        }
                    }
                    $lastValidUsage = $nextUsage
                    $result.total_token_usage = $nextUsage
                    $result.token_line = $result.line_count
                    $gapOpen = $false
                }
            }
            if ($null -ne $Previous -and $result.line_count -eq $previousLine -and $result.path -ceq $Previous.path -and
                $result.last_turn_id -ceq $Previous.last_turn_id -and $result.token_line -eq $Previous.token_line) {
                $result.prefix_matches = $true
                foreach ($name in $Previous.total_token_usage.Keys) {
                    if ($null -eq $result.total_token_usage -or $result.total_token_usage[$name] -ne $Previous.total_token_usage[$name]) {
                        $result.prefix_matches = $false
                        break
                    }
                }
            }
        }
        $result.new_turn_count = $newTurns.Count
        $result.verified = ($null -ne $result.total_token_usage) -and (-not $gapOpen)
    } catch {
        $result.total_token_usage = $null
        $result.verified = $false
        $result.matches_session = $false
        $result.prefix_matches = $false
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $rolloutStream) { $rolloutStream.Dispose() }
    }
    return $result
}

function Write-CodexPendingUsageReceipt {
    param([string]$ConversationId, [string]$RunId, [string]$DataDir,
        [DateTimeOffset]$StartedAt = [DateTimeOffset]::UtcNow, [bool]$IsResume,
        [string]$RequestedSessionId, [string]$Role, [string]$OutDir)
    $dir = Join-Path (Get-UsageConversationDirectory $ConversationId $DataDir) 'receipts'
    $name = (ConvertTo-UsagePathSegment $RunId) + '.json'
    Write-UsageJson (Join-Path $dir $name) @{
        run_id = $RunId
        conversation_id = $ConversationId
        started_at = $StartedAt.ToString('o')
        is_resume = $IsResume
        requested_session_id = $RequestedSessionId
        role = $Role
        pid = $PID
        out_dir = $OutDir
        status = 'pending'
    }
}

function Write-CodexDispatchUsage {
    param([string]$ConversationId, [string]$RunId, [string]$DataDir,
        [DateTimeOffset]$StartedAt = [DateTimeOffset]::UtcNow, [bool]$IsResume,
        [string]$RequestedSessionId, [string]$Role, [string]$ObservedSessionId,
        [bool]$ConflictingSessionIds, [string]$TurnId, $Usage, [string]$ResolvedModel,
        [bool]$Succeeded = $true, $Baseline, [string]$CodexHome = '')
    $dir = Join-Path (Get-UsageConversationDirectory $ConversationId $DataDir) 'receipts'
    $name = (ConvertTo-UsagePathSegment $RunId) + '.json'
    $coverage = 'partial'
    $delta = ConvertTo-CodexUsageCounters $null
    if ([string]::IsNullOrWhiteSpace($TurnId)) { $TurnId = '' }
    $observed = [guid]::Empty
    $verified = -not $ConflictingSessionIds -and
        [guid]::TryParse($ObservedSessionId, [ref]$observed) -and $observed -ne [guid]::Empty
    $model = ''
    $modelSource = 'unknown'
    $verifiedBaseline = $false
    if ($verified -and $IsResume) {
        $requested = [guid]::Empty
        $verified = [guid]::TryParse($RequestedSessionId, [ref]$requested) -and $observed -eq $requested
        $verifiedBaseline = $verified -and $null -ne $Baseline -and $Baseline.verified -and
            $Baseline.session_id -ceq $observed.ToString('D')
    }
    if ($verified -and (-not $IsResume -or $verifiedBaseline)) {
        $after = Get-CodexRolloutBaseline -SessionId $ObservedSessionId -CodexHome $CodexHome -Previous $Baseline
        $eventTurnId = $TurnId
        $newTurn = $after.matches_session -and $after.new_turn_count -eq 1 -and
            -not [string]::IsNullOrWhiteSpace($after.last_turn_id) -and
            (-not $TurnId -or $TurnId -ceq $after.last_turn_id) -and
            (-not $IsResume -or ($after.prefix_matches -and $after.last_turn_id -cne $Baseline.last_turn_id))
        try {
            if (-not $IsResume -and $null -ne $Usage) {
                $delta = ConvertTo-CodexUsageCounters $Usage -RequireAnyField
                $coverage = 'complete'
            } elseif ($verifiedBaseline -and $after.verified -and $after.prefix_matches -and
                -not $after.intervening_token_before_new_turn -and
                (-not $eventTurnId -or $eventTurnId -cne $Baseline.last_turn_id)) {
                $cumulative = $null
                $eventCounters = if ($null -ne $Usage) { ConvertTo-CodexUsageCounters $Usage -RequireAnyField } else { $null }
                if ($newTurn -and $after.token_line -gt $Baseline.line_count) {
                    # Stdout counters must agree if present. With no counters, only a matching turn ID proves ownership.
                    if ($null -ne $eventCounters) {
                        if (Test-CodexUsageCountersMatch $eventCounters $after.total_token_usage) {
                            $cumulative = $after.total_token_usage
                        }
                    } elseif ($eventTurnId) {
                        $cumulative = $after.total_token_usage
                    }
                } elseif ($after.token_line -le $Baseline.line_count -and
                    ($newTurn -or ($after.new_turn_count -eq 0 -and $eventTurnId))) {
                    $cumulative = $eventCounters
                }
                if ($null -ne $cumulative) {
                    $difference = ConvertTo-CodexUsageCounters $null
                    foreach ($counter in @($difference.Keys)) {
                        if ($cumulative[$counter] -lt $Baseline.total_token_usage[$counter]) {
                            throw "Resumed Codex usage counter decreased: $counter."
                        }
                        $difference[$counter] = $cumulative[$counter] - $Baseline.total_token_usage[$counter]
                    }
                    $delta = ConvertTo-CodexUsageCounters $difference -RequireAnyField
                    $coverage = 'complete'
                }
            }
        } catch {
            # Keep zeroed counters for invalid measurements.
        }
        if ($newTurn -and (-not $IsResume -or $coverage -ceq 'complete' -or $eventTurnId)) {
            $TurnId = $after.last_turn_id
            if ($after.last_model) {
                $model = $after.last_model
                $modelSource = 'rollout'
            }
        }
    }
    if (-not $model -and $ResolvedModel) {
        $model = $ResolvedModel
        $modelSource = 'explicit'
    }
    if (-not $model) {
        $model = Get-CodexDefaultModel -CodexHome $CodexHome
        if ($model) { $modelSource = 'config' }
    }
    Write-UsageJson (Join-Path $dir $name) @{
        run_id = $RunId
        conversation_id = $ConversationId
        started_at = $StartedAt.ToString('o')
        is_resume = $IsResume
        requested_session_id = $RequestedSessionId
        role = $Role
        status = if ($Succeeded) { 'completed' } else { 'failed' }
        coverage = $coverage
        thread_id = if ($observed -ne [guid]::Empty) { $observed.ToString('D') } else { $ObservedSessionId }
        turn_id = $TurnId
        model = $model
        model_source = $modelSource
        delta = $delta
    }
}

function Test-CodexPendingUsageActive {
    param($Receipt, [DateTimeOffset]$Expiry)
    try {
        $outDir = Get-UsageField $Receipt 'out_dir'
        if ($outDir -is [string]) {
            if ($outDir.IndexOfAny([IO.Path]::GetInvalidPathChars()) -ge 0) { return $false }
            if ([IO.Path]::IsPathRooted($outDir) -and
                [IO.File]::Exists([IO.Path]::Combine($outDir, 'summary.json'))) { return $false }
        }

        $owner = Get-UsageField $Receipt 'pid'
        if (($owner -is [int] -or $owner -is [long]) -and $owner -gt 0 -and $owner -le [int]::MaxValue -and
            $null -eq (Get-Process -Id $owner -ErrorAction SilentlyContinue)) { return $false }

        $timestamp = Get-UsageField $Receipt 'started_at'
        if ($timestamp -is [DateTime]) { return [DateTimeOffset]::new($timestamp) -ge $Expiry }
        if ($timestamp -is [DateTimeOffset]) { return $timestamp -ge $Expiry }
        $startedAt = [DateTimeOffset]::MinValue
        return $timestamp -is [string] -and [DateTimeOffset]::TryParse($timestamp,
            [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal,
            [ref]$startedAt) -and $startedAt -ge $Expiry
    } catch {
        return $false
    }
}

function Read-CodexConversationUsage {
    param([string]$ConversationId, [string]$DataDir)
    $result = [pscustomobject]@{
        run_count = 0; pending_count = 0; partial_count = 0; total_tokens = 0L
        reasoning_output_tokens = 0L
        per_model = @{}
    }
    if (-not $ConversationId) { return $result }
    $dir = Join-Path (Get-UsageConversationDirectory $ConversationId $DataDir) 'receipts'
    if (-not [IO.Directory]::Exists($dir)) { return $result }

    $runs = @{}
    $modelRanks = @{ rollout = 3; explicit = 2; config = 1 }
    $expiry = [DateTimeOffset]::UtcNow.AddHours(-1)
    foreach ($path in [IO.Directory]::EnumerateFiles($dir, '*.json') | Sort-Object) {
        try { $receipt = Read-UsageJson $path } catch {
            $result.partial_count++
            continue
        }
        $receiptConversation = Get-UsageField $receipt 'conversation_id'
        if (-not $receiptConversation) { $result.partial_count++; continue }
        if ($receiptConversation -cne $ConversationId) { continue }
        $run = [string](Get-UsageField $receipt 'run_id')
        if (-not $run) { $result.partial_count++; continue }
        $status = Get-UsageField $receipt 'status'
        if ($status -is [string] -and $status -ceq 'pending') {
            if (Test-CodexPendingUsageActive $receipt $expiry) { $result.pending_count++ } else { $result.partial_count++ }
            continue
        }
        $turn = [string](Get-UsageField $receipt 'turn_id')
        $thread = [string](Get-UsageField $receipt 'thread_id')
        $key = if ($turn) { "turn:${thread}:$turn" } else { "run:$run" }
        $coverage = Get-UsageField $receipt 'coverage'
        $source = [string](Get-UsageField $receipt 'model_source')
        $model = [string](Get-UsageField $receipt 'model')
        if ([string]::IsNullOrWhiteSpace($model)) { $model = '' }
        $entry = @{
            coverage = 'partial'; conflict = $false; delta = $null
            model = $model; model_source = $source
            model_rank = [int]$modelRanks[$source]; model_conflict = $false
        }
        try {
            if ($status -isnot [string] -or $status -cnotin @('completed', 'failed') -or
                $coverage -isnot [string] -or $coverage -cnotin @('complete', 'partial')) {
                throw 'Invalid receipt status or coverage.'
            }
            $delta = Get-UsageField $receipt 'delta'
            $entry.delta = ConvertTo-CodexUsageCounters $delta -RequireAnyField
            $entry.coverage = $coverage
        } catch {
            # An invalid receipt can still identify a turn. A valid duplicate takes its place.
        }
        $prior = $runs[$key]
        if ($null -eq $prior) {
            $runs[$key] = $entry
        } elseif (-not $prior.conflict -and $entry.coverage -ceq 'complete') {
            if ($prior.coverage -ceq 'partial') {
                $runs[$key] = $entry
            } elseif (-not (Test-CodexUsageCountersMatch $prior.delta $entry.delta)) {
                $prior.coverage = 'partial'
                $prior.conflict = $true
                $prior.delta = ConvertTo-CodexUsageCounters $null
            } elseif ($entry.model_rank -gt $prior.model_rank) {
                $runs[$key] = $entry
            } elseif ($entry.model_rank -eq $prior.model_rank -and -not $prior.model_conflict -and $entry.model) {
                if ($prior.model -and $prior.model -cne $entry.model) {
                    $prior.model_conflict = $true
                    $prior.model = ''
                } elseif (-not $prior.model) {
                    $prior.model = $entry.model
                    $prior.model_source = $entry.model_source
                }
            }
        }
    }
    $result.run_count = $runs.Count
    foreach ($entry in $runs.Values) {
        if ($entry.coverage -cne 'complete') { $result.partial_count++; continue }
        $usage = $entry.delta
        $result.total_tokens += $usage.input_tokens + $usage.output_tokens
        $result.reasoning_output_tokens += $usage.reasoning_output_tokens
        $model = $entry.model
        if ($entry.model_conflict) {
            $model = '(conflict)'
            if (-not $result.per_model.ContainsKey($model)) { $result.per_model[$model] = New-UsageBuckets }
        }
        $ordinary = [Math]::Max([decimal]0, ([decimal]$usage.input_tokens - $usage.cached_input_tokens - $usage.cache_write_input_tokens))
        Add-UsageBuckets $result.per_model $model $ordinary `
            $usage.cached_input_tokens $usage.cache_write_input_tokens $usage.output_tokens
    }
    return $result
}

function Get-SessionUsageSettings {
    param([string]$DataDir = '')
    $bundled = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot '../session-prices.json') |
        ConvertFrom-Json
    $prices = @{}
    $aliases = @{}
    foreach ($property in $bundled.models.PSObject.Properties) {
        $prices[$property.Name] = $property.Value
    }
    foreach ($property in $bundled.aliases.PSObject.Properties) {
        $aliases[$property.Name] = [string]$property.Value
    }
    $cadence = 5
    $settingsPath = Join-Path (Get-CodexOrchestratorDataRoot -DataDir $DataDir) 'settings.json'
    $overrides = $null
    if ([IO.File]::Exists($settingsPath)) {
        try { $overrides = Read-UsageJson $settingsPath } catch { $overrides = $null }
    }
    $fileCadence = Get-UsageField $overrides 'everyTurns'
    if (($fileCadence -is [int] -or $fileCadence -is [long]) -and $fileCadence -ge 0 -and $fileCadence -le [int]::MaxValue) {
        $cadence = [int]$fileCadence
    }
    $priceOverrides = Get-UsageField $overrides 'prices'
    if ($priceOverrides -is [pscustomobject]) {
        foreach ($property in $priceOverrides.PSObject.Properties) {
            $existing = $prices[$property.Name]
            $rates = @{}
            foreach ($bucket in @('input', 'cache_read', 'cache_write', 'output')) {
                $rate = Get-UsageField $property.Value $bucket
                if ($rate -is [ValueType] -and $rate -isnot [bool]) {
                    try {
                        $amount = [decimal]$rate
                        if ($amount -ge 0) { $rates[$bucket] = $amount }
                    } catch {
                        # Keep the bundled rate when an override is out of range.
                    }
                }
                if (-not $rates.ContainsKey($bucket) -and $null -ne $existing) {
                    $rates[$bucket] = Get-UsageField $existing $bucket
                }
            }
            if ($rates.Count -eq 4) { $prices[$property.Name] = $rates }
        }
    }
    $aliasOverrides = Get-UsageField $overrides 'aliases'
    if ($aliasOverrides -is [pscustomobject]) {
        foreach ($property in $aliasOverrides.PSObject.Properties) {
            if ($property.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($property.Value)) {
                $aliases[$property.Name] = $property.Value
            }
        }
    }

    $cadenceOverride = 0
    if ([int]::TryParse($env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS, [ref]$cadenceOverride) -and $cadenceOverride -ge 0) {
        $cadence = $cadenceOverride
    }
    return [pscustomobject]@{ everyTurns = $cadence; prices = $prices; aliases = $aliases }
}

function New-UsageBuckets {
    return @{ ordinary_input = [long]0; cache_read = [long]0; cache_write = [long]0; output = [long]0 }
}

function Add-UsageBuckets {
    param([hashtable]$Models, [string]$Model, [long]$OrdinaryInput, [long]$CacheRead,
        [long]$CacheWrite, [long]$Output)
    if (-not ($OrdinaryInput -or $CacheRead -or $CacheWrite -or $Output)) { return }
    if ([string]::IsNullOrWhiteSpace($Model)) { $Model = '(unknown)' }
    if (-not $Models.ContainsKey($Model)) { $Models[$Model] = New-UsageBuckets }
    $Models[$Model].ordinary_input += $OrdinaryInput
    $Models[$Model].cache_read += $CacheRead
    $Models[$Model].cache_write += $CacheWrite
    $Models[$Model].output += $Output
}

function Read-AntigravityTranscriptUsage {
    param([string]$TranscriptPath, $Checkpoint)
    $transcript = [pscustomobject]@{
        user_turns = 0L
        total_tokens = 0L
        per_model = @{}
        last_step_type = ''
        last_step_has_tool_calls = $false
        last_user_step_index = -1L
        last_planner_step_index = -1L
        has_subagent_calls = $false
        resumed_checkpoint = $false
        preserve_reported_turn = $false
        checkpoint = $null
    }
    if (-not $TranscriptPath) { return $transcript }
    if ([IO.Path]::GetFileName($TranscriptPath) -ieq 'transcript_full.jsonl') {
        throw 'Supply the direct conversation transcript.'
    }
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($TranscriptPath)
    $encoding = [Text.UTF8Encoding]::new($false, $true)
    $serializer = $null
    $isDesktop = $PSVersionTable.PSEdition -eq 'Desktop'
    if ($isDesktop) {
        try {
            Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
            $serializer = [System.Web.Script.Serialization.JavaScriptSerializer]::new()
            $serializer.MaxJsonLength = [int]::MaxValue
            $serializer.RecursionLimit = 1024
        } catch {
            $serializer = $null
        }
    }
    $steps = @{}
    $offset = 0L
    $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $line = [IO.MemoryStream]::new()
    $sha = $null
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        $buffer = [byte[]]::new(64KB)
        $empty = [byte[]]::new(0)
        $bom = [char[]]@([char]0xFEFF)
        $length = $stream.Length
        $savedVersion = Get-UsageField $Checkpoint 'checkpoint_version'
        $savedRows = Get-UsageField $Checkpoint 'steps'
        $savedOffset = Get-UsageField $Checkpoint 'byte_offset'
        $savedLength = Get-UsageField $Checkpoint 'file_length'
        $savedHash = Get-UsageField $Checkpoint 'prefix_hash'
        if ((Get-UsageField $Checkpoint 'transcript_path') -ceq $path -and
            ($savedOffset -is [int] -or $savedOffset -is [long]) -and
            ($savedLength -is [int] -or $savedLength -is [long]) -and
            $savedOffset -ge 0 -and $savedLength -ge $savedOffset -and $length -ge $savedLength -and
            $savedHash -is [string]) {
            try {
                # Both hashes consume the same prefix bytes. Only the checkpoint verifier is finalized here.
                $verifySha = [Security.Cryptography.SHA256]::Create()
                try {
                    $remaining = [long]$savedOffset
                    while ($remaining -gt 0) {
                        $read = $stream.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $remaining))
                        if ($read -eq 0) { break }
                        $null = $verifySha.TransformBlock($buffer, 0, $read, $null, 0)
                        $null = $sha.TransformBlock($buffer, 0, $read, $null, 0)
                        $remaining -= $read
                    }
                    if ($remaining -eq 0) {
                        $null = $verifySha.TransformFinalBlock($empty, 0, 0)
                        $transcript.preserve_reported_turn = [Convert]::ToBase64String($verifySha.Hash) -ceq $savedHash
                    }
                } finally {
                    $verifySha.Dispose()
                }
                # The prefix proves the report cadence. Reusing parsed rows also requires the current parser version.
                if ($transcript.preserve_reported_turn -and
                    ($savedVersion -is [int] -or $savedVersion -is [long]) -and $savedVersion -eq 2 -and $savedRows -is [array]) {
                    foreach ($row in $savedRows) {
                        if ($null -eq $row -or $row.step_index -lt 0 -or $row.type -isnot [string] -or
                            $row.explicit_user -isnot [bool] -or $row.has_tool_calls -isnot [bool] -or
                            $row.has_subagent_calls -isnot [bool] -or $row.model -isnot [string]) {
                            throw 'Invalid transcript checkpoint row.'
                        }
                        foreach ($count in @($row.step_index, $row.input, $row.cache_read, $row.output)) {
                            if (($count -isnot [int] -and $count -isnot [long]) -or $count -lt 0) {
                                throw 'Invalid transcript checkpoint counter.'
                            }
                        }
                        $steps[[long]$row.step_index] = $row
                    }
                    $offset = $savedOffset
                    $transcript.resumed_checkpoint = $true
                }
            } catch {
                # Rebuild when saved rows cannot be restored.
            }
            if (-not $transcript.resumed_checkpoint) {
                $steps.Clear()
                $stream.Position = 0
                $length = $stream.Length
                $sha.Dispose()
                $sha = [Security.Cryptography.SHA256]::Create()
            }
        }
        while ($stream.Position -lt $length) {
            $start = $stream.Position
            $read = $stream.Read($buffer, 0, [int][Math]::Min($buffer.Length, $length - $start))
            if ($read -eq 0) { break }
            $completeLength = [Array]::LastIndexOf($buffer, [byte]10, ($read - 1), $read) + 1
            if ($completeLength -eq 0) {
                $line.Write($buffer, 0, $read)
                continue
            }
            if ($line.Length -gt 0) {
                $null = $sha.TransformBlock($line.GetBuffer(), 0, [int]$line.Length, $null, 0)
            }
            $null = $sha.TransformBlock($buffer, 0, $completeLength, $null, 0)
            $offset = $start + $completeLength
            $index = 0
            while ($index -lt $completeLength) {
                $newline = [Array]::IndexOf($buffer, [byte]10, $index, ($completeLength - $index))
                $textBuffer = $buffer
                $textOffset = $index
                $textLength = $newline - $index
                if ($line.Length -gt 0) {
                    $line.Write($buffer, $index, $textLength)
                    $textBuffer = $line.GetBuffer()
                    $textOffset = 0
                    $textLength = [int]$line.Length
                }
                $index = $newline + 1
                try {
                    $text = $encoding.GetString($textBuffer, $textOffset, $textLength).TrimStart($bom)
                    if ($null -ne $serializer) {
                        try { $row = $serializer.DeserializeObject($text) }
                        catch { $row = ConvertFrom-Json -InputObject $text }
                    } elseif ($isDesktop) {
                        $row = ConvertFrom-Json -InputObject $text
                    } else {
                        $row = ConvertFrom-Json -InputObject $text -AsHashtable -NoEnumerate
                    }
                } catch {
                    continue
                } finally {
                    if ($line.Length -gt 0) { $line.SetLength(0) }
                }
                if ($row -isnot [System.Collections.IDictionary]) {
                    if ($row -isnot [pscustomobject]) { continue }
                    $fields = @{}
                    foreach ($field in $row.PSObject.Properties) { $fields[$field.Name] = $field.Value }
                    $row = $fields
                }
                $step = $row['step_index']
                if (($step -isnot [int] -and $step -isnot [long]) -or $step -lt 0) { continue }
                $type = [string]$row['type']
                $model = ''
                $inputTokens = $cacheReadTokens = $outputTokens = 0L
                if ($type -ceq 'PLANNER_RESPONSE') {
                    $model = [string]$row['model']
                    $inputTokens = $row['input_tokens']
                    $cacheReadTokens = $row['cache_read_tokens']
                    $outputTokens = $row['output_tokens']
                    if (($inputTokens -isnot [int] -and $inputTokens -isnot [long]) -or $inputTokens -lt 0) { $inputTokens = 0L }
                    if (($cacheReadTokens -isnot [int] -and $cacheReadTokens -isnot [long]) -or $cacheReadTokens -lt 0) { $cacheReadTokens = 0L }
                    if (($outputTokens -isnot [int] -and $outputTokens -isnot [long]) -or $outputTokens -lt 0) { $outputTokens = 0L }
                }
                $calls = $row['tool_calls']
                $hasToolCalls = $null -ne $calls -and ($calls -isnot [System.Collections.IList] -or $calls.Count -gt 0)
                $callsSubagent = $row['tool_name'] -ceq 'invoke_subagent'
                if ($hasToolCalls) {
                    foreach ($call in $calls) {
                        if ((Get-UsageField $call 'name') -ceq 'invoke_subagent' -or
                            (Get-UsageField (Get-UsageField $call 'function') 'name') -ceq 'invoke_subagent' -or
                            (Get-UsageField $call 'tool_name') -ceq 'invoke_subagent' -or $call -ceq 'invoke_subagent') {
                            $callsSubagent = $true
                        }
                    }
                }
                $steps[[long]$step] = [pscustomobject]@{
                    step_index = [long]$step
                    type = $type
                    explicit_user = $type -ceq 'USER_INPUT' -and $row['source'] -ceq 'USER_EXPLICIT'
                    has_tool_calls = $hasToolCalls
                    has_subagent_calls = $callsSubagent
                    model = $model
                    input = [long]$inputTokens
                    cache_read = [long]$cacheReadTokens
                    output = [long]$outputTokens
                }
            }
            if ($read -gt $completeLength) { $line.Write($buffer, $completeLength, $read - $completeLength) }
        }
        $null = $sha.TransformFinalBlock($empty, 0, 0)
        $prefixHash = [Convert]::ToBase64String($sha.Hash)
    } finally {
        if ($null -ne $sha) { $sha.Dispose() }
        $line.Dispose()
        $stream.Dispose()
    }

    $lastStep = -1L
    foreach ($row in $steps.Values) {
        if ($row.step_index -gt $lastStep) {
            $lastStep = $row.step_index
            $transcript.last_step_type = $row.type
            $transcript.last_step_has_tool_calls = $row.has_tool_calls
        }
        if ($row.explicit_user) {
            $transcript.user_turns++
            $transcript.last_user_step_index = [Math]::Max($transcript.last_user_step_index, [long]$row.step_index)
        }
        if ($row.type -ceq 'PLANNER_RESPONSE') {
            $transcript.last_planner_step_index = [Math]::Max($transcript.last_planner_step_index, [long]$row.step_index)
            $transcript.total_tokens += [long]$row.input + [long]$row.cache_read + [long]$row.output
            Add-UsageBuckets $transcript.per_model $row.model $row.input $row.cache_read 0 $row.output
        }
        if ($row.has_subagent_calls) { $transcript.has_subagent_calls = $true }
    }
    $transcript.checkpoint = @{
        checkpoint_version = 2
        transcript_path = $path; byte_offset = $offset; file_length = $length
        prefix_hash = $prefixHash; steps = @($steps.Values)
    }
    return $transcript
}

function Get-UsagePrice {
    param([hashtable]$Models, $Settings)
    $cost = [decimal]0
    $hasPriced = $false
    $hasUnpriced = $false
    foreach ($model in $Models.Keys) {
        if ($model -in @('(conflict)', '(unknown)')) {
            $hasUnpriced = $true
            continue
        }
        $name = $model
        if ($Settings.aliases.ContainsKey($name)) {
            $name = $Settings.aliases[$name]
        } elseif (-not $Settings.prices.ContainsKey($name)) {
            $name = $name -replace '-(low|medium|high|xhigh|max|ultra)$', ''
            if ($Settings.aliases.ContainsKey($name)) { $name = $Settings.aliases[$name] }
        }
        if ($name -in @('(conflict)', '(unknown)') -or -not $Settings.prices.ContainsKey($name)) {
            $hasUnpriced = $true
            continue
        }
        $rates = $Settings.prices[$name]
        $tokens = $Models[$model]
        $cost += ([decimal]$rates.input * $tokens.ordinary_input + [decimal]$rates.cache_read * $tokens.cache_read +
            [decimal]$rates.cache_write * $tokens.cache_write + [decimal]$rates.output * $tokens.output) / [decimal]1000000
        $hasPriced = $true
    }
    return [pscustomobject]@{ priced_usd = $cost; has_priced_models = $hasPriced; has_unpriced_models = $hasUnpriced }
}

function Get-SessionUsageReport {
    param([string]$ConversationId, [string]$TranscriptPath, [string]$DataDir, $Transcript, $Settings)
    if ($null -eq $Settings) { $Settings = Get-SessionUsageSettings -DataDir $DataDir }
    if ($null -eq $Transcript) { $Transcript = Read-AntigravityTranscriptUsage -TranscriptPath $TranscriptPath }
    $codex = Read-CodexConversationUsage $ConversationId $DataDir
    $agyPrice = Get-UsagePrice $Transcript.per_model $Settings
    $codexPrice = Get-UsagePrice $codex.per_model $Settings
    $total = $Transcript.total_tokens + $codex.total_tokens
    $partial = $codex.partial_count -gt 0 -or $codex.pending_count -gt 0
    $agyPercent = $codexPercent = $null
    if ($total -gt 0 -and -not $partial) {
        $agyPercent = [decimal]$Transcript.total_tokens * 100 / $total
        $codexPercent = [decimal]$codex.total_tokens * 100 / $total
    }
    return [pscustomobject]@{
        user_turns = $Transcript.user_turns
        turn = $Transcript.user_turns
        total_tokens = $total
        priced_usd = $agyPrice.priced_usd + $codexPrice.priced_usd
        has_priced_models = $agyPrice.has_priced_models -or $codexPrice.has_priced_models
        has_unpriced_models = $agyPrice.has_unpriced_models -or $codexPrice.has_unpriced_models
        has_partial_coverage = $partial
        has_subagent_calls = $Transcript.has_subagent_calls
        antigravity = [pscustomobject]@{
            total_tokens = $Transcript.total_tokens; per_model = $Transcript.per_model; percent = $agyPercent
            priced_usd = $agyPrice.priced_usd; has_priced_models = $agyPrice.has_priced_models
            has_unpriced_models = $agyPrice.has_unpriced_models
        }
        codex = [pscustomobject]@{
            total_tokens = $codex.total_tokens; per_model = $codex.per_model; percent = $codexPercent
            run_count = $codex.run_count; pending_count = $codex.pending_count; partial_count = $codex.partial_count
            reasoning_output_tokens = $codex.reasoning_output_tokens
            priced_usd = $codexPrice.priced_usd; has_priced_models = $codexPrice.has_priced_models
            has_unpriced_models = $codexPrice.has_unpriced_models
        }
    }
}

function Format-UsageTokens {
    param([long]$Tokens)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    if ($Tokens -ge 1000000000) { return ([decimal]($Tokens) / 1000000000).ToString('0.00', $culture) + 'B' }
    if ($Tokens -ge 1000000) { return ([decimal]($Tokens) / 1000000).ToString('0.00', $culture) + 'M' }
    if ($Tokens -ge 1000) { return ([decimal]($Tokens) / 1000).ToString('0.#', $culture) + 'k' }
    return $Tokens.ToString($culture)
}

function Format-UsageUsd {
    param($Usage)
    $usd = $Usage.priced_usd
    $dot = [char]0x00B7
    if ($Usage.has_unpriced_models -and -not $Usage.has_priced_models) { return 'USD unavailable' }
    $amount = if ($usd -eq 0) {
        '$0.00'
    } elseif ($usd -lt [decimal]0.005) {
        '<$0.01'
    } else {
        '~$' + [Math]::Round([decimal]$usd, 2, [MidpointRounding]::AwayFromZero).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Usage.has_unpriced_models) { $amount += " priced $dot partial" }
    return $amount
}

function Format-SessionUsageMarkdown {
    param($Report)
    $dot = [char]0x00B7
    $total = Format-UsageTokens $Report.total_tokens
    $agyTokens = Format-UsageTokens $Report.antigravity.total_tokens
    $codexTokens = Format-UsageTokens $Report.codex.total_tokens
    $agy = Format-UsageUsd $Report.antigravity
    $codex = Format-UsageUsd $Report.codex
    if ($null -ne $Report.antigravity.percent) {
        $agy = "$([Math]::Round($Report.antigravity.percent))%, $agy"
        $codex = "$([Math]::Round($Report.codex.percent))%, $codex"
    }
    $count = $Report.codex.run_count
    $runLabel = if ($count -eq 1) { 'run' } else { 'runs' }
    $line1 = "> **Session Usage (Turn $($Report.turn))** $dot Total **$total tok** $dot Est. **$(Format-UsageUsd $Report)** *(short-ctx API)*"
    $line2 = "> Antigravity **$agyTokens** ($agy) $dot Codex **$codexTokens** ($codex $dot $count $runLabel)"
    if ($Report.has_subagent_calls) { $line2 += " $dot this conv only" }
    if ($Report.has_partial_coverage -or $Report.has_unpriced_models) { $line2 += " $dot partial" }
    return "$line1  `n$line2"
}

function Invoke-SessionUsageHook {
    param($Payload, [string]$DataDir = '', [scriptblock]$EmitCallback)
    $settings = Get-SessionUsageSettings -DataDir $DataDir
    if ($settings.everyTurns -le 0) { return @{} }
    $id = [string](Get-UsageField $Payload 'conversationId')
    $path = [string](Get-UsageField $Payload 'transcriptPath')
    $eventName = Get-UsageField $Payload 'hookEventName'
    if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($path) -or
        $eventName -cnotin @('PreInvocation', 'PostInvocation')) { return @{} }
    if ((Get-UsageField $Payload 'isSubagent') -eq $true -or (Get-UsageField $Payload 'parentConversationId')) { return @{} }
    try {
        $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
        if (-not [IO.File]::Exists($path) -or [IO.Path]::GetFileName($path) -ieq 'transcript_full.jsonl') { return @{} }
        $statePath = Join-Path (Get-UsageConversationDirectory $id $DataDir) 'hook-state.json'
        $segment = ConvertTo-UsagePathSegment $id
    } catch {
        return @{}
    }
    $mutex = [Threading.Mutex]::new($false, "codex-orchestrator-usage-$segment")
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(1500) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { return @{} }
        $state = $null
        if ([IO.File]::Exists($statePath)) {
            try { $state = Read-UsageJson $statePath } catch { $state = $null }
        }
        $checkpoint = Get-UsageField $state 'checkpoint'
        $lastReported = Get-UsageField $state 'last_reported_turn'
        if ((Get-UsageField $state 'conversation_id') -cne $id -or
            ($lastReported -isnot [int] -and $lastReported -isnot [long]) -or $lastReported -lt 0) {
            $checkpoint = $null
            $lastReported = 0L
        }
        try { $transcript = Read-AntigravityTranscriptUsage $path $checkpoint } catch { return @{} }
        if ($transcript.user_turns -eq 0) { return @{} }
        if (-not $transcript.preserve_reported_turn) { $lastReported = 0L }

        $turn = $transcript.user_turns
        if ($eventName -ceq 'PreInvocation') { $turn-- }
        $due = $turn - $lastReported -ge $settings.everyTurns
        $emit = $due -and ($eventName -ceq 'PreInvocation' -or
            ($transcript.last_step_type -ceq 'PLANNER_RESPONSE' -and
                $transcript.last_planner_step_index -gt $transcript.last_user_step_index -and -not $transcript.last_step_has_tool_calls))
        $response = @{}
        if ($emit) {
            $report = Get-SessionUsageReport -ConversationId $id -DataDir $DataDir -Transcript $transcript -Settings $settings
            $report.turn = $turn
            $banner = Format-SessionUsageMarkdown $report
            $response = @{ injectSteps = @(@{ systemMessage = @{ systemMessage = ''; metadata = @{ user_markdown = $banner } } }) }
            if ($null -ne $EmitCallback) { $null = & $EmitCallback $response }
            $lastReported = $turn
        }
        if ($emit -or -not $transcript.resumed_checkpoint -or $checkpoint.byte_offset -ne $transcript.checkpoint.byte_offset -or
            $checkpoint.file_length -ne $transcript.checkpoint.file_length) {
            Write-UsageJson $statePath @{
                conversation_id = $id; last_reported_turn = $lastReported; checkpoint = $transcript.checkpoint
            }
        }
        return $response
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $report = Get-SessionUsageReport -ConversationId $ConversationId -TranscriptPath $TranscriptPath -DataDir $DataDir
    if ($Format -eq 'json') {
        ConvertTo-Json -InputObject $report -Depth 10
    } else {
        Format-SessionUsageMarkdown $report
    }
}
