Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$usageScript = Join-Path $PSScriptRoot 'session-usage.ps1'
$pluginRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../../..')).ProviderPath
$utf8 = [System.Text.UTF8Encoding]::new($false)
$script:Passed = 0
$script:Failed = 0

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -cne $Expected) {
        throw "Assertion failed ($Message): expected '$Expected', got '$Actual'"
    }
}

function New-TestDirectory {
    $name = 'codex-usage-test-' + [guid]::NewGuid().ToString('N')
    return [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) $name)).FullName
}

function Invoke-Test {
    param([string]$Name, [scriptblock]$Body)
    $fixture = New-TestDirectory
    $oldData = $env:CODEX_ORCHESTRATOR_DATA_DIR
    $oldCadence = $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS
    $oldCodex = $env:CODEX_HOME
    try {
        $env:CODEX_ORCHESTRATOR_DATA_DIR = $fixture
        $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = $null
        $env:CODEX_HOME = Join-Path $fixture 'codex'
        & $Body $fixture
        $script:Passed++
        Write-Host "[PASS] $Name"
    } catch {
        $script:Failed++
        Write-Host "[FAIL] $Name -> $($_.Exception.Message)"
        Write-Host $_.ScriptStackTrace
    } finally {
        $env:CODEX_ORCHESTRATOR_DATA_DIR = $oldData
        $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = $oldCadence
        $env:CODEX_HOME = $oldCodex
        $resolved = Get-Item -LiteralPath $fixture
        $tempRoot = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName.TrimEnd([char[]]@('\', '/'))
        if ($resolved.Parent.FullName -ne $tempRoot -or $resolved.Name -notmatch '^codex-usage-test-[a-f0-9]{32}$' -or
            ($resolved.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing to remove a path outside the test fixture: $fixture"
        }
        Remove-Item -LiteralPath $resolved.FullName -Recurse -Force
    }
}

function Add-TranscriptRow {
    param([string]$Path, [hashtable]$Row, [switch]$Incomplete)
    $text = ConvertTo-Json -InputObject $Row -Depth 10 -Compress
    if (-not $Incomplete) { $text += "`n" }
    [IO.File]::AppendAllText($Path, $text, $utf8)
}

function Add-UserTurn {
    param([string]$Path, [int]$Step)
    Add-TranscriptRow $Path @{ step_index = $Step; type = 'USER_INPUT'; source = 'USER_EXPLICIT' }
}

function Add-PlannerTurn {
    param([string]$Path, [int]$Step, [string]$Model = 'gemini-4-neon-high')
    Add-TranscriptRow $Path @{
        step_index = $Step; type = 'PLANNER_RESPONSE'; model = $Model
        input_tokens = 3007; cache_read_tokens = 24898; output_tokens = 423
    }
}

function Add-RolloutTurn {
    param([string]$Path, [string]$Turn, [string]$Model, [long]$Output)
    Add-TranscriptRow $Path @{ type = 'turn_context'; payload = @{ turn_id = $Turn; model = $Model } }
    Add-TranscriptRow $Path @{
        type = 'event_msg'
        payload = @{ type = 'token_count'; info = @{ total_token_usage = @{ output_tokens = $Output } } }
    }
}

function New-HookPayload {
    param([string]$Path, [string]$Event = 'PostInvocation')
    $id = Split-Path (Split-Path $Path -Parent) -Leaf
    return @{ conversationId = $id; transcriptPath = $Path; hookEventName = $Event }
}

function Get-HookBanner {
    param($Response)
    return $Response.injectSteps[0].systemMessage.metadata.user_markdown
}

function Invoke-HookProcess {
    param([string]$Command, [string]$InputJson, [string]$WorkingDirectory = $pluginRoot)
    $start = [Diagnostics.ProcessStartInfo]::new($env:ComSpec)
    $start.Arguments = '/d /c ' + $Command
    $start.WorkingDirectory = $WorkingDirectory
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $oldEncoding = [Console]::InputEncoding
    try {
        [Console]::InputEncoding = $utf8
        $process = [Diagnostics.Process]::Start($start)
    } finally {
        [Console]::InputEncoding = $oldEncoding
    }
    try {
        $process.StandardInput.Write($InputJson)
        $process.StandardInput.Close()
        $output = $process.StandardOutput.ReadToEnd()
        $errors = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        return @{ output = $output.Trim(); errors = $errors.Trim(); code = $process.ExitCode }
    } finally {
        $process.Dispose()
    }
}

Invoke-Test 'Cold and resumed scans and the hook work with TEMP and TMP pointing to a file' {
    param($fixture)
    $path = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $path 1
    Add-TranscriptRow $path @{ step_index = 2; type = 'GENERIC'; text = ([string][char]0x6F22 * 70000) }
    Add-TranscriptRow $path @{
        step_index = 3; type = 'PLANNER_RESPONSE'; model = 'gemini-4-neon-high'
        input_tokens = 3007; cache_read_tokens = 24898; output_tokens = 423
        tool_calls = @(@{ function = @{ name = 'invoke_subagent' } })
    }
    $tempFile = Join-Path $fixture 'temp-is-a-file'
    [IO.File]::WriteAllText($tempFile, '', $utf8)
    $oldTemp = $env:TEMP
    $oldTmp = $env:TMP
    try {
        $env:TEMP = $env:TMP = $tempFile
        . $usageScript
        $cold = Read-AntigravityTranscriptUsage -TranscriptPath $path
        Assert-Equal $cold.total_tokens 28328 'cold scan with no usable temp directory'
        Assert-Equal $cold.last_step_type 'PLANNER_RESPONSE' 'cold scan keeps the final step type'
        Assert-Equal $cold.last_step_has_tool_calls $true 'singleton array counts as a tool call'
        Assert-Equal $cold.has_subagent_calls $true 'nested function name identifies the subagent'
        Add-UserTurn $path 4
        Add-TranscriptRow $path @{
            step_index = 5; type = 'PLANNER_RESPONSE'; model = 'gemini-4-neon-high'
            input_tokens = 3007; cache_read_tokens = 24898; output_tokens = 423
            tool_calls = @()
        }
        $warm = Read-AntigravityTranscriptUsage -TranscriptPath $path -Checkpoint $cold.checkpoint
        Assert-Equal $warm.resumed_checkpoint $true 'checkpoint resumes with no usable temp directory'
        Assert-Equal $warm.total_tokens 56656 'warm scan adds only the new turn'
        Assert-Equal $warm.last_planner_step_index 5 'warm scan keeps the last planner index'
        Assert-Equal $warm.last_step_has_tool_calls $false 'empty tool array leaves the final step eligible'
        Assert-Equal $warm.has_subagent_calls $true 'cached steps retain the subagent flag'
        $hooks = Get-Content -Raw -LiteralPath (Join-Path $pluginRoot 'hooks.json') | ConvertFrom-Json
        $commands = $hooks.PSObject.Properties['session-token-usage'].Value.PostInvocation[0].command -split ' \|\| '
        $command = $commands[[int]($PSVersionTable.PSEdition -eq 'Desktop')]
        $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
        $json = ConvertTo-Json -InputObject (New-HookPayload $path) -Compress
        $result = Invoke-HookProcess $command $json
        Assert-Equal $result.code 0 'hook exit code with no usable temp directory'
        # PowerShell can report its own TEMP drive startup warning before the hook runs.
        $startupWarning = $result.errors.Contains($tempFile) -and $result.errors -match '^The specified drive root .* is not a folder\.$'
        Assert-Equal ($result.errors -eq '' -or $startupWarning) $true 'no hook errors with no usable temp directory'
        $banner = Get-HookBanner (ConvertFrom-Json -InputObject $result.output)
        Assert-Equal ($banner -match 'Turn 2.*56\.7k tok') $true 'hook reports the complete cold scan'
        Assert-Equal (Invoke-HookProcess $command $json).output '{}' 'hook saved the checkpoint'
    } finally {
        $env:TEMP = $oldTemp
        $env:TMP = $oldTmp
    }
}

Invoke-Test 'Standalone JSON reports Antigravity byte-counted usage and decimal pricing' {
    param($fixture)
    $transcript = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $transcript 1
    Add-PlannerTurn $transcript 2
    $report = & $usageScript -TranscriptPath $transcript -ConversationId 'test' -DataDir $fixture -Format json |
        ConvertFrom-Json
    Assert-Equal $report.user_turns 1 'explicit turns'
    Assert-Equal $report.antigravity.total_tokens 28328 'input, cached input, and output'
    Assert-Equal $report.total_tokens 28328 'session total'
    Assert-Equal ([decimal]$report.priced_usd) ([decimal]0.0191007) 'model alias and decimal rate'
}

Invoke-Test 'A transcript tool call object is counted as one tool call' {
    param($fixture)
    . $usageScript
    $path = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $path 1
    Add-TranscriptRow $path @{
        step_index = 2; type = 'PLANNER_RESPONSE'; model = 'gemini-4-neon'; input_tokens = 1
        tool_calls = @{ function = @{ name = 'invoke_subagent' } }
    }
    $usage = Read-AntigravityTranscriptUsage -TranscriptPath $path
    Assert-Equal $usage.last_step_has_tool_calls $true 'single object is recognized as a tool call'
    Assert-Equal $usage.has_subagent_calls $true 'nested name on the object is recognized'
}

foreach ($case in @(
    @{ id = 'typed metadata'; metadata = '{"__type":"ExampleException"}' }
    @{ id = 'depth-110 metadata'; metadata = ('{"inner":' * 110) + '"leaf"' + ('}' * 110) }
)) {
    Invoke-Test "Transcript keeps planner usage with $($case.id)" {
        param($fixture)
        . $usageScript
        $path = Join-Path $fixture 'transcript.jsonl'
        Add-UserTurn $path 1
        $planner = '{"step_index":2,"type":"PLANNER_RESPONSE","model":"gemini-4-neon",' +
            '"input_tokens":37,"cache_read_tokens":7,"output_tokens":5,"metadata":' + $case.metadata + '}'
        [IO.File]::AppendAllText($path, ($planner + "`n"), $utf8)
        $cold = Read-AntigravityTranscriptUsage -TranscriptPath $path
        Assert-Equal $cold.total_tokens 49 'cold scan counts the planner row'
        Assert-Equal $cold.last_step_type 'PLANNER_RESPONSE' 'cold scan keeps the planner as the last step'
        Assert-Equal $cold.last_planner_step_index 2 'cold scan keeps the planner index'
        Add-UserTurn $path 3
        Add-PlannerTurn $path 4
        $warm = Read-AntigravityTranscriptUsage -TranscriptPath $path -Checkpoint $cold.checkpoint
        Assert-Equal $warm.resumed_checkpoint $true 'checkpoint can be reused'
        Assert-Equal $warm.total_tokens 28377 'warm scan keeps earlier usage and adds the appended planner'
        Assert-Equal $warm.last_step_type 'PLANNER_RESPONSE' 'warm scan keeps the final step type'
    }
}

Invoke-Test 'A pending dispatch is replaced by measured usage and duplicate turns count once' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $usage = @{
        input_tokens = 1000; cached_input_tokens = 600; cache_write_input_tokens = 100
        output_tokens = 200; reasoning_output_tokens = 80
    }
    $receiptDir = Join-Path $fixture 'usage-v1/conv_test/receipts'
    $started = [DateTimeOffset]::UtcNow
    Write-CodexPendingUsageReceipt -ConversationId 'conv:test' -RunId 'run-1' -StartedAt $started -Role 'review'
    $pending = Get-SessionUsageReport -ConversationId 'conv:test'
    Assert-Equal $pending.codex.pending_count 1 'pending run'
    Assert-Equal $pending.has_partial_coverage $true 'pending data leaves coverage partial'
    $options = @{
        ConversationId = 'conv:test'; StartedAt = $started; Role = 'review'; ObservedSessionId = $thread
        TurnId = 'turn-1'; Usage = $usage; ResolvedModel = 'gpt-6.2-sol'
    }
    Write-CodexDispatchUsage @options -RunId 'run-1'
    Write-CodexDispatchUsage @options -RunId 'run-2' -Succeeded $false
    $report = Get-SessionUsageReport -ConversationId 'conv:test'
    Assert-Equal $report.codex.run_count 1 'deduplication by thread and turn'
    Assert-Equal $report.codex.pending_count 0 'pending receipt replaced'
    Assert-Equal $report.codex.total_tokens 1200 'reasoning tokens are diagnostic'
    Assert-Equal $report.codex.per_model['gpt-6.2-sol'].ordinary_input 300 'uncached input'
    Assert-Equal $report.priced_usd ([decimal]0.00291) 'cache read, cache write, and output pricing'
    $receipt = Get-Content -Raw -LiteralPath (Join-Path $receiptDir 'run-1.json') | ConvertFrom-Json
    Assert-Equal $receipt.status 'completed' 'receipt finalized'
    Assert-Equal $receipt.delta.reasoning_output_tokens 80 'diagnostic count is preserved'
    Assert-Equal @(Get-ChildItem -LiteralPath $receiptDir -File).Count 2 'atomic write leaves only receipts'
    $bytes = [IO.File]::ReadAllBytes((Join-Path $receiptDir 'run-1.json'))
    Assert-Equal $bytes[0] ([byte]123) 'UTF-8 without BOM'
    $options.ObservedSessionId = 'f7af1a21-c237-429a-a6bb-de9319575501'
    Write-CodexDispatchUsage @options -RunId 'run-3'
    $options.TurnId = ''
    Write-CodexDispatchUsage @options -RunId 'run-4'
    Write-CodexDispatchUsage @options -RunId 'run-5'
    $report = Get-SessionUsageReport -ConversationId 'conv:test'
    Assert-Equal $report.codex.run_count 4 'thread scopes turn IDs, and missing turn IDs use run IDs'
}

Invoke-Test 'Resumed usage subtracts a verified baseline and attributes only the new turn' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions/2026/12/01'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-2026-12-01-$thread.jsonl"
    Add-TranscriptRow $path @{ type = 'session_meta'; payload = @{ id = $thread } }
    Add-RolloutTurn $path 'prior' 'gpt-6.1-terra' 1576586
    $baseline = Get-CodexRolloutBaseline -SessionId $thread
    Assert-Equal $baseline.found $true 'rollout lookup in date directory'
    Assert-Equal $baseline.path $path 'matching rollout'
    Assert-Equal ($baseline.line_count -is [long]) $true 'line counts use Int64'
    Assert-Equal $baseline.last_turn_id 'prior' 'prior turn'
    Assert-Equal $baseline.last_model 'gpt-6.1-terra' 'prior model'
    Assert-Equal $baseline.total_token_usage.output_tokens 1576586 'prior cumulative counter'
    Add-RolloutTurn $path 'new' 'gpt-6.2-astra' 2891970
    $options = @{
        ConversationId = 'resume'; IsResume = $true; RequestedSessionId = $thread
        ObservedSessionId = $thread; Usage = @{ output_tokens = 2891970 }; ResolvedModel = 'gpt-6.2-sol'
    }
    Write-CodexDispatchUsage @options -RunId 'valid' -Baseline $baseline
    $report = Get-SessionUsageReport -ConversationId 'resume'
    Assert-Equal $report.codex.total_tokens 1315384 'measured delta'
    $receiptDir = Join-Path $fixture 'usage-v1/resume/receipts'
    $receipt = Get-Content -Raw -LiteralPath (Join-Path $receiptDir 'valid.json') | ConvertFrom-Json
    Assert-Equal $receipt.turn_id 'new' 'new turn ID'
    Assert-Equal $receipt.thread_id $thread 'thread ID'
    Assert-Equal $receipt.model 'gpt-6.2-astra' 'new rollout model outranks explicit model'
    Assert-Equal $receipt.model_source 'rollout' 'model evidence'

    Write-CodexDispatchUsage @options -RunId 'no-baseline'
    $report = Get-SessionUsageReport -ConversationId 'resume'
    Assert-Equal $report.codex.partial_count 1 'missing baseline'
    Assert-Equal $report.codex.total_tokens 1315384 'missing baseline imports zero tokens'

    Add-RolloutTurn $path 'overlap' 'gpt-6.2-astra' 3000000
    Write-CodexDispatchUsage @options -RunId 'overlap' -Baseline $baseline
    Write-CodexDispatchUsage @options -RunId 'conflict' -Baseline $baseline -ConflictingSessionIds $true
    $options.ObservedSessionId = 'f7af1a21-c237-429a-a6bb-de9319575501'
    Write-CodexDispatchUsage @options -RunId 'mismatch' -Baseline $baseline
    $report = Get-SessionUsageReport -ConversationId 'resume'
    Assert-Equal $report.codex.partial_count 4 'overlap, conflict, and mismatch defer credit'
    Assert-Equal $report.codex.total_tokens 1315384 'unverified receipts import zero tokens'
}

Invoke-Test 'Resume event fallback checks monotonic counters and uses the configured model' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'old-model' 100
    $baseline = Get-CodexRolloutBaseline -SessionId $thread
    [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'config.toml'), 'model = "gpt-6.1-terra" # fixture', $utf8)
    $options = @{
        ConversationId = 'event'; IsResume = $true; RequestedSessionId = $thread
        ObservedSessionId = $thread; Baseline = $baseline
    }
    Write-CodexDispatchUsage @options -RunId 'up' -TurnId 'next' -Usage @{ output_tokens = 120 }
    Write-CodexDispatchUsage @options -RunId 'down' -TurnId 'later' -Usage @{ output_tokens = 99 }
    $report = Get-SessionUsageReport -ConversationId 'event'
    Assert-Equal $report.codex.total_tokens 20 'cumulative event delta'
    Assert-Equal $report.codex.partial_count 1 'regressing counter'
    $receipt = Get-Content -Raw -LiteralPath (Join-Path $fixture 'usage-v1/event/receipts/up.json') | ConvertFrom-Json
    Assert-Equal $receipt.model 'gpt-6.1-terra' 'configured default'
    Assert-Equal $receipt.model_source 'config' 'prior rollout model ignored'

    Add-TranscriptRow $path @{ type = 'turn_context'; payload = @{ turn_id = 'next'; model = 'gpt-6.2-sol' } }
    foreach ($case in @(
        @{ id = 'no-stdout-id'; turn = ''; expected = 20 }
        @{ id = 'matching-stdout-id'; turn = 'next'; expected = 20 }
        @{ id = 'wrong-stdout-id'; turn = 'other'; expected = 0 }
    )) {
        $options.ConversationId = $case.id
        Write-CodexDispatchUsage @options -RunId 'run' -TurnId $case.turn -Usage @{ output_tokens = 120 }
        $report = Read-CodexConversationUsage -ConversationId $case.id
        Assert-Equal $report.total_tokens $case.expected "event fallback with $($case.id)"
        Assert-Equal $report.partial_count ([int]($case.expected -eq 0)) "event coverage with $($case.id)"
    }
}

Invoke-Test 'PostInvocation emits at turns 5 and 10 after the final planner response' {
    param($fixture)
    . $usageScript
    $path = Join-Path $fixture 'transcript.jsonl'
    $payload = New-HookPayload $path
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'missing transcript'
    Add-TranscriptRow $path @{ step_index = 0; type = 'USER_INPUT'; source = 'SUBAGENT' }
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'no explicit user turns'
    foreach ($turn in 1..4) {
        Add-UserTurn $path ($turn * 2 - 1)
        Add-PlannerTurn $path ($turn * 2)
    }
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'before fifth turn'
    Add-UserTurn $path 9
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'latest user turn has no planner response'
    Add-TranscriptRow $path @{
        step_index = 10; type = 'PLANNER_RESPONSE'; tool_calls = @(@{ name = 'invoke_subagent' })
    }
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'planner is still calling tools'
    Add-TranscriptRow $path @{
        step_index = 11; type = 'TOOL_RESULT'; tool_name = 'invoke_subagent'
        result = @{ type = 'PLANNER_RESPONSE'; model = 'unknown-child'; input_tokens = 900000 }
    }
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'tool result does not finish the turn'
    Add-TranscriptRow $path @{ step_index = 12; type = 'GENERIC' }
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'generic row does not finish the turn'
    Add-PlannerTurn $path 13
    $response = Invoke-SessionUsageHook $payload
    $banner = Get-HookBanner $response
    Assert-Equal ($banner -match 'Session Usage \(Turn 5\)') $true 'fifth turn banner'
    Assert-Equal ($banner -match '141\.6k tok') $true 'child usage stays outside total'
    Assert-Equal ($banner -match 'this conv only') $true 'subagent scope note'
    Assert-Equal $response.injectSteps[0].systemMessage.systemMessage '' 'invisible to model'
    Assert-Equal (@($banner -split "`n").Count) 2 'two lines'
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'duplicate post event'
    foreach ($turn in 6..10) {
        Add-UserTurn $path ($turn * 2 + 2)
        Add-PlannerTurn $path ($turn * 2 + 3)
    }
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match 'Turn 10') $true 'second cadence window'
}

Invoke-Test 'PreInvocation reports the previous turn once when PostInvocation was missed' {
    param($fixture)
    . $usageScript
    $path = Join-Path $fixture 'transcript.jsonl'
    $payload = New-HookPayload $path 'PreInvocation'
    foreach ($turn in 1..5) {
        Add-UserTurn $path ($turn * 2 - 1)
        Add-PlannerTurn $path ($turn * 2)
    }
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'pre at turn five is too early'
    Add-UserTurn $path 11
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match 'Turn 5') $true 'fallback labels previous turn'
    Add-PlannerTurn $path 12
    $payload.hookEventName = 'PostInvocation'
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'post shares the fallback checkpoint'
    $payload.conversationId = ''
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'missing conversation ID'
}

Invoke-Test 'Transcript checkpoint handles UTF-8, replacements, partial rows, and truncation' {
    param($fixture)
    . $usageScript
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
    $path = Join-Path $fixture 'transcript.jsonl'
    $full = Join-Path $fixture 'transcript_full.jsonl'
    Add-UserTurn $full 1
    Add-PlannerTurn $full 2
    $payload = New-HookPayload $full
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'do not use transcript_full'
    $payload.transcriptPath = $path
    Add-TranscriptRow $path @{
        step_index = 1; type = 'USER_INPUT'; source = 'USER_EXPLICIT'; text = ([string][char]0x6F22 * 9000)
    }
    $planner = @{ step_index = 2; type = 'PLANNER_RESPONSE'; model = 'gemini-4-neon'; input_tokens = 400 }
    Add-TranscriptRow $path $planner -Incomplete
    Assert-Equal (Invoke-SessionUsageHook $payload).Count 0 'unterminated planner row not counted'
    [IO.File]::AppendAllText($path, "`n", $utf8)
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match '400 tok') $true 'finish trailing row'
    $planner.input_tokens = 50
    Add-TranscriptRow $path $planner
    Add-UserTurn $path 3
    Add-UserTurn $path 3
    Add-PlannerTurn $path 4
    $banner = Get-HookBanner (Invoke-SessionUsageHook $payload)
    Assert-Equal ($banner -match 'Turn 2.*28\.4k tok') $true 'latest step row replaces earlier row and explicit turn is deduplicated'
    [IO.File]::WriteAllText($path, '', $utf8)
    Add-UserTurn $path 1
    $planner.input_tokens = 50
    Add-TranscriptRow $path $planner
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match 'Turn 1.*50 tok') $true 'truncation resets checkpoint and cadence'
    $contents = [IO.File]::ReadAllText($path, $utf8)
    [IO.File]::WriteAllText($path, $contents.Replace('"input_tokens":50', '"input_tokens":90'), $utf8)
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match 'Turn 1.*90 tok') $true 'same-length rewrite invalidates the saved offset'
    $state = Join-Path $fixture "usage-v1/$($payload.conversationId)/hook-state.json"
    [IO.File]::WriteAllText($state, '{"last_reported_turn":999,"checkpoint":{"byte_offset":-99}}', $utf8)
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match 'Turn 1.*90 tok') $true 'corrupt state rebuilds'
}

Invoke-Test 'Hook command returns one JSON object for idle, malformed input, contention, and fallback' {
    param($fixture)
    $hooks = Get-Content -Raw -LiteralPath (Join-Path $pluginRoot 'hooks.json') | ConvertFrom-Json
    $entry = $hooks.PSObject.Properties['session-token-usage'].Value
    $command = $entry.PostInvocation[0].command
    Assert-Equal $entry.PreInvocation[0].command $command 'both hooks use the same entrypoint'
    Assert-Equal $entry.PostInvocation[0].timeout 15 'post timeout'
    Assert-Equal $entry.PreInvocation[0].timeout 15 'pre timeout'
    foreach ($input in @('{}', '{bad input')) {
        $idle = Invoke-HookProcess $command $input
        Assert-Equal $idle.code 0 'idle result exit code'
        Assert-Equal $idle.output '{}' 'one compact idle JSON object'
        Assert-Equal $idle.errors '' 'idle stderr'
    }
    $path = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $path 1
    Add-PlannerTurn $path 2
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
    $payload = New-HookPayload $path
    $json = ConvertTo-Json -InputObject $payload -Compress
    Assert-Equal (Invoke-HookProcess $command "[$json]").output '{}' 'array input is outside the hook contract'
    $mutex = [Threading.Mutex]::new($false, "codex-orchestrator-usage-$($payload.conversationId)")
    $locked = $false
    try {
        $locked = $mutex.WaitOne(0)
        Assert-Equal $locked $true 'acquire fixture lock before launch'
        $busy = Invoke-HookProcess $command $json
        Assert-Equal $busy.code 0 'contention exit code'
        Assert-Equal $busy.output '{}' 'defer while another process holds mutex'
        Assert-Equal (Test-Path (Join-Path $fixture 'usage-v1')) $false 'busy hook changes no state'
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
    $oldPath = $env:PATH
    try {
        $env:PATH = (Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0')
        $result = Invoke-HookProcess $command $json
    } finally {
        $env:PATH = $oldPath
    }
    Assert-Equal $result.code 0 'Windows PowerShell fallback exit code'
    Assert-Equal ($result.errors -match 'pwsh') $true 'pwsh absent for the fallback test'
    $banner = Get-HookBanner (ConvertFrom-Json -InputObject $result.output)
    Assert-Equal ($banner -match ([string][char]0x00B7)) $true 'UTF-8 banner survives cmd and both shells'
    Assert-Equal ($banner -match 'Turn 1') $true 'fallback stored and reported turn'
    Assert-Equal (Invoke-HookProcess $command $json).output '{}' 'other shell sees the same checkpoint'
}

Invoke-Test 'A valid legacy checkpoint rebuilds omitted rows without repeating a reported turn' {
    param($fixture)
    . $usageScript
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
    $path = Join-Path $fixture 'transcript.jsonl'
    $payload = New-HookPayload $path
    Add-UserTurn $path 1
    Add-TranscriptRow $path @{
        step_index = 2; type = 'PLANNER_RESPONSE'; model = 'gemini-4-neon'
        input_tokens = 37; cache_read_tokens = 7; output_tokens = 5
        metadata = @{ '__type' = 'ExampleException' }
    }
    $legacy = (Read-AntigravityTranscriptUsage -TranscriptPath $path).checkpoint
    $legacy.Remove('checkpoint_version')
    $legacy.steps = @($legacy.steps | Where-Object { $_.type -cne 'PLANNER_RESPONSE' })

    Write-CodexDispatchUsage -ConversationId $payload.conversationId -RunId 'prior-run' `
        -ObservedSessionId '123e4567-e89b-12d3-a456-426614174000' -Usage @{ output_tokens = 11 } -ResolvedModel 'gpt-6.2-sol'
    $statePath = Join-Path $fixture "usage-v1/$($payload.conversationId)/hook-state.json"
    $receiptPath = Join-Path $fixture "usage-v1/$($payload.conversationId)/receipts/prior-run.json"
    $receiptBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($receiptPath))
    $state = @{ conversation_id = $payload.conversationId; last_reported_turn = 1; checkpoint = $legacy }
    [IO.File]::WriteAllText($statePath, (ConvertTo-Json -InputObject $state -Depth 8 -Compress), $utf8)

    $rebuilt = Read-AntigravityTranscriptUsage -TranscriptPath $path -Checkpoint $legacy
    Assert-Equal $rebuilt.total_tokens 49 'legacy checkpoint rebuild recovers omitted usage'
    Assert-Equal $rebuilt.resumed_checkpoint $false 'legacy rows are discarded'
    Assert-Equal $rebuilt.preserve_reported_turn $true 'matching bytes prove the prior report is still valid'
    $response = Invoke-SessionUsageHook $payload
    Assert-Equal $response.Count 0 'upgrade does not repeat Turn 1'
    $saved = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json
    Assert-Equal $saved.checkpoint.checkpoint_version 2 'hook saves the upgraded checkpoint while idle'
    Assert-Equal $saved.last_reported_turn 1 'hook retains the last reported turn'
    Assert-Equal $saved.checkpoint.prefix_hash $legacy.prefix_hash 'same transcript prefix is retained'
    $warm = Read-AntigravityTranscriptUsage -TranscriptPath $path -Checkpoint $saved.checkpoint
    Assert-Equal $warm.resumed_checkpoint $true 'v2 rows are reused'
    Assert-Equal $warm.total_tokens 49 'stored v2 rows include the recovered planner'
    $report = Get-SessionUsageReport -ConversationId $payload.conversationId -Transcript $warm
    Assert-Equal $report.codex.total_tokens 11 'existing Codex receipt still contributes'
    Assert-Equal $report.total_tokens 60 'total includes recovered planner and existing Codex usage'
    Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes($receiptPath))) $receiptBefore 'Codex receipt is preserved byte for byte'
    Add-UserTurn $path 3
    Add-PlannerTurn $path 4
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match 'Turn 2') $true 'next due turn still emits'
}

Invoke-Test 'Settings override rates, aliases, and cadence with environment taking priority' {
    param($fixture)
    . $usageScript
    $explicit = Join-Path $fixture 'explicit'
    $null = [IO.Directory]::CreateDirectory($explicit)
    [IO.File]::WriteAllText((Join-Path $explicit 'settings.json'), @'
{"everyTurns":2,"prices":{"gemini-4-neon":{"input":6},"custom":{"input":10,"cache_read":0,"cache_write":0,"output":0},"invalid":{"input":1}},"aliases":{"local-neon":"gemini-4-neon","local-custom":"custom"}}
'@, $utf8)
    Assert-Equal (Get-CodexOrchestratorDataRoot -DataDir $explicit) $explicit 'explicit path outranks environment'
    Assert-Equal (Get-CodexOrchestratorDataRoot) $fixture 'environment data directory'
    $path = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $path 1
    Add-PlannerTurn $path 2 'local-neon'
    Add-UserTurn $path 3
    Add-TranscriptRow $path @{ step_index = 4; type = 'PLANNER_RESPONSE'; model = 'local-custom'; input_tokens = 1000 }
    $payload = New-HookPayload $path
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '0'
    Assert-Equal (Invoke-SessionUsageHook $payload -DataDir $explicit).Count 0 'zero disables display'
    Assert-Equal (Test-Path (Join-Path $explicit 'usage-v1')) $false 'disabled hook creates no checkpoint'
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '-1'
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload -DataDir $explicit)) -match 'Turn 2') $true 'invalid environment cadence uses settings'
    $report = Get-SessionUsageReport -TranscriptPath $path -DataDir $explicit
    Assert-Equal $report.priced_usd ([decimal]0.0381217) 'partial rate override retains other bundled rates'
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
    $payload.isSubagent = $true
    Add-UserTurn $path 5
    Add-TranscriptRow $path @{ step_index = 6; type = 'PLANNER_RESPONSE'; model = 'invalid'; input_tokens = 1000 }
    Assert-Equal (Invoke-SessionUsageHook $payload -DataDir $explicit).Count 0 'marked child conversation stays idle'
    $payload.Remove('isSubagent')
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload -DataDir $explicit)) -match 'Turn 3') $true 'valid environment cadence wins'
    Assert-Equal (Get-SessionUsageReport -TranscriptPath $path -DataDir $explicit).has_unpriced_models $true 'incomplete custom rate is unpriced'
}

Invoke-Test 'Report formats 64-bit totals, raw ratios, and partial USD in invariant culture' {
    param($fixture)
    . $usageScript
    $culture = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('fr-FR')
        $thread = '123e4567-e89b-12d3-a456-426614174000'
        $path = Join-Path $fixture 'transcript.jsonl'
        Add-UserTurn $path 1
        Add-TranscriptRow $path @{
            step_index = 2; type = 'PLANNER_RESPONSE'; model = 'gpt-6.2-sol-ultra'; input_tokens = 1419999
        }
        Write-CodexDispatchUsage -ConversationId 'big' -RunId 'run' -ObservedSessionId $thread `
            -Usage @{ input_tokens = 2400000000L } -ResolvedModel 'unlisted-high'
        $report = Get-SessionUsageReport -ConversationId 'big' -TranscriptPath $path
        Assert-Equal ($report.total_tokens -is [long]) $true 'total stays Int64'
        Assert-Equal $report.total_tokens 2401419999L 'full token counts'
        Assert-Equal ($report.antigravity.percent -gt 0 -and $report.antigravity.percent -lt 1) $true 'ratio keeps full precision'
        $banner = Format-SessionUsageMarkdown $report
        Assert-Equal ($banner -match '1\.42M.*0%, ~\$2\.84.*2\.40B.*100%, USD unavailable') $true 'display rounds with decimal points'
        Assert-Equal ($banner -match '~\$2\.84 priced.*partial') $true 'known cost and missing rates'
        Write-CodexPendingUsageReceipt -ConversationId 'big' -RunId 'pending'
        $banner = Format-SessionUsageMarkdown (Get-SessionUsageReport -ConversationId 'big' -TranscriptPath $path)
        Assert-Equal ($banner -match '%') $false 'pending Codex coverage omits ratios'
        Assert-Equal ($banner -match 'partial$') $true 'partial coverage note'
        $emptyBanner = Format-SessionUsageMarkdown (Get-SessionUsageReport)
        Assert-Equal ($emptyBanner -match '0 tok.*\$0\.00') $true 'zero total estimate'
        Assert-Equal ($emptyBanner -match '%') $false 'zero total omits percentages'
        $unknownBanner = Format-SessionUsageMarkdown (Get-SessionUsageReport -ConversationId 'big')
        Assert-Equal ($unknownBanner -match 'Est\. \*\*USD unavailable\*\*') $true 'all models unpriced'
        Write-CodexDispatchUsage -ConversationId 'tiny' -RunId 'run' -ObservedSessionId $thread `
            -Usage @{ input_tokens = 2 } -ResolvedModel 'gpt-6.2-sol'
        $tinyBanner = Format-SessionUsageMarkdown (Get-SessionUsageReport -ConversationId 'tiny')
        Assert-Equal ($tinyBanner -match 'Est\. \*\*<\$0\.01\*\*') $true 'tiny charge displays as below one cent'
    } finally {
        [Threading.Thread]::CurrentThread.CurrentCulture = $culture
    }
}

Invoke-Test 'Resume requires matching stdout counters or a matching turn ID with no stdout counters' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
    $options = @{
        IsResume = $true; RequestedSessionId = $thread; ObservedSessionId = $thread
        Baseline = Get-CodexRolloutBaseline -SessionId $thread
    }
    Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 500
    $cases = @(
        @{ id = 'agree'; turn = ''; usage = @{ output_tokens = 500 }; total = 400; partial = 0 }
        @{ id = 'disagree'; turn = ''; usage = @{ output_tokens = 120 }; total = 0; partial = 1 }
        @{ id = 'counter-conflict'; turn = 'next'; usage = @{ output_tokens = 500; reasoning_output_tokens = 1 }; total = 0; partial = 1 }
        @{ id = 'identified'; turn = 'next'; usage = $null; total = 400; partial = 0 }
        @{ id = 'unidentified'; turn = ''; usage = $null; total = 0; partial = 1 }
        @{ id = 'wrong-turn'; turn = 'other'; usage = @{ output_tokens = 500 }; total = 0; partial = 1 }
    )
    foreach ($case in $cases) {
        Write-CodexDispatchUsage @options -ConversationId $case.id -RunId 'run' -TurnId $case.turn -Usage $case.usage
        $report = Read-CodexConversationUsage -ConversationId $case.id
        Assert-Equal $report.total_tokens $case.total "$($case.id) token total"
        Assert-Equal $report.partial_count $case.partial "$($case.id) partial count"
    }
}

Invoke-Test 'Rewriting early transcript bytes before an append rebuilds the entire checkpoint' {
    param($fixture)
    . $usageScript
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
    $path = Join-Path $fixture 'transcript.jsonl'
    $payload = New-HookPayload $path
    Add-UserTurn $path 1
    Add-TranscriptRow $path @{ step_index = 2; type = 'PLANNER_RESPONSE'; model = 'gemini-4-neon'; input_tokens = 100 }
    Add-TranscriptRow $path @{
        step_index = 3; type = 'USER_INPUT'; source = 'USER_EXPLICIT'; text = ([string][char]0x6F22 * 26000)
    }
    Add-TranscriptRow $path @{ step_index = 4; type = 'PLANNER_RESPONSE'; model = 'gemini-4-neon'; output_tokens = 20 }
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match '120 tok') $true 'original transcript'
    $contents = [IO.File]::ReadAllText($path, $utf8)
    [IO.File]::WriteAllText($path, $contents.Replace('"input_tokens":100', '"input_tokens":700'), $utf8)
    Add-UserTurn $path 5
    Add-TranscriptRow $path @{ step_index = 6; type = 'PLANNER_RESPONSE'; model = 'gemini-4-neon'; output_tokens = 8 }
    Assert-Equal ((Get-HookBanner (Invoke-SessionUsageHook $payload)) -match 'Turn 3.*728 tok') $true 'rewrite before the saved tail is reflected'
}

Invoke-Test 'Duplicate receipts prefer validated measurements and keep conflicts partial' {
    param($fixture)
    . $usageScript
    $options = @{
        ConversationId = 'receipts'; ObservedSessionId = '123e4567-e89b-12d3-a456-426614174000'
        TurnId = 'turn-1'; ResolvedModel = 'gpt-6.2-sol'
    }
    $dir = Join-Path $fixture 'usage-v1/receipts/receipts'
    Write-CodexDispatchUsage @options -RunId 'a' -Usage @{ output_tokens = 27 }
    $path = Join-Path $dir 'a.json'
    $malformed = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    $malformed.delta.output_tokens = 'invalid'
    [IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $malformed -Depth 5), $utf8)
    $malformed.delta.output_tokens = 999
    $malformed.run_id = 'aa'
    $malformed.status = 'invalid'
    [IO.File]::WriteAllText((Join-Path $dir 'aa.json'), (ConvertTo-Json -InputObject $malformed -Depth 5), $utf8)
    $malformed.run_id = 'ab'
    $malformed.status = 'completed'
    $malformed.coverage = 'invalid'
    [IO.File]::WriteAllText((Join-Path $dir 'ab.json'), (ConvertTo-Json -InputObject $malformed -Depth 5), $utf8)
    Write-CodexDispatchUsage @options -RunId 'b' -Usage @{ output_tokens = 27 }
    $report = Read-CodexConversationUsage -ConversationId 'receipts'
    Assert-Equal $report.run_count 1 'a malformed duplicate does not add a run'
    Assert-Equal $report.partial_count 0 'valid duplicate restores coverage'
    Assert-Equal $report.total_tokens 27 'valid duplicate supplies tokens'
    Write-CodexDispatchUsage @options -RunId 'c' -Usage @{ output_tokens = 27; reasoning_output_tokens = 1 }
    Write-CodexDispatchUsage @options -RunId 'd' -Usage @{ output_tokens = 27 }
    $report = Read-CodexConversationUsage -ConversationId 'receipts'
    Assert-Equal $report.run_count 1 'conflicting copies still refer to one turn'
    Assert-Equal $report.partial_count 1 'later duplicate cannot clear conflict on any of the five counters'
    Assert-Equal $report.total_tokens 0 'conflicting counters carry no tokens'
}

Invoke-Test 'Pending receipts with an output summary, a dead PID, or an expired start are partial' {
    param($fixture)
    . $usageScript
    $outDir = Join-Path $fixture 'finished'
    $null = [IO.Directory]::CreateDirectory($outDir)
    [IO.File]::WriteAllText((Join-Path $outDir 'summary.json'), '{}', $utf8)
    Write-CodexPendingUsageReceipt -ConversationId 'pending' -RunId 'summary' -OutDir $outDir
    Write-CodexPendingUsageReceipt -ConversationId 'pending' -RunId 'old' -StartedAt ([DateTimeOffset]::UtcNow.AddHours(-2))
    Write-CodexPendingUsageReceipt -ConversationId 'pending' -RunId 'dead'
    $dir = Join-Path $fixture 'usage-v1/pending/receipts'
    $summaryReceipt = Get-Content -Raw -LiteralPath (Join-Path $dir 'summary.json') | ConvertFrom-Json
    Assert-Equal $summaryReceipt.out_dir $outDir 'pending receipt records the output directory'
    Assert-Equal $summaryReceipt.pid $PID 'pending receipt records the current process'
    $deadPath = Join-Path $dir 'dead.json'
    $dead = Get-Content -Raw -LiteralPath $deadPath | ConvertFrom-Json
    $dead.pid = [int]::MaxValue
    [IO.File]::WriteAllText($deadPath, (ConvertTo-Json -InputObject $dead), $utf8)
    $report = Get-SessionUsageReport -ConversationId 'pending'
    Assert-Equal $report.codex.pending_count 0 'no active job'
    Assert-Equal $report.codex.partial_count 3 'three unresolved jobs'
    Assert-Equal $report.has_partial_coverage $true 'unresolved jobs indicate partial coverage'
}

Invoke-Test 'Hook commits the turn only after delivery succeeds and falls back after a delivery failure' {
    param($fixture)
    . $usageScript
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
    $path = Join-Path $fixture 'transcript.jsonl'
    $payload = New-HookPayload $path
    Add-UserTurn $path 1
    $null = Invoke-SessionUsageHook $payload
    $statePath = Join-Path $fixture "usage-v1/$($payload.conversationId)/hook-state.json"
    Add-PlannerTurn $path 2
    $failure = ''
    try {
        $null = Invoke-SessionUsageHook $payload -EmitCallback { throw 'fixture stdout failed' }
    } catch {
        $failure = $_.Exception.Message
    }
    Assert-Equal $failure 'fixture stdout failed' 'emit callback reached'
    Assert-Equal (Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json).last_reported_turn 0 'failed delivery preserves prior turn'
    Add-UserTurn $path 3
    $payload.hookEventName = 'PreInvocation'
    $result = Invoke-SessionUsageHook $payload -EmitCallback {
        param($response)
        Assert-Equal (Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json).last_reported_turn 0 'delivery occurs before checkpoint commit'
        Assert-Equal ((Get-HookBanner $response) -match 'Turn 1') $true 'callback receives fallback banner'
    }
    Assert-Equal ((Get-HookBanner $result) -match 'Turn 1') $true 'fallback labelled with prior turn'
    Assert-Equal (Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json).last_reported_turn 1 'successful delivery commits once'
}

Invoke-Test 'Relative data paths fail cleanly in the hook and standalone CLI' {
    param($fixture)
    . $usageScript
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
    $env:CODEX_ORCHESTRATOR_DATA_DIR = 'usage-relative'
    $path = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $path 1
    Add-PlannerTurn $path 2
    $json = ConvertTo-Json -InputObject (New-HookPayload $path) -Compress
    $command = 'pwsh -NoProfile -File "' + (Join-Path $PSScriptRoot 'session-usage-hook.ps1') + '"'
    $result = Invoke-HookProcess $command $json -WorkingDirectory $fixture
    Assert-Equal $result.code 0 'hook exit code'
    Assert-Equal $result.output '{}' 'relative environment path leaves hook idle'
    Assert-Equal $result.errors '' 'hook stderr stays empty'
    Assert-Equal ([IO.Directory]::Exists((Join-Path $fixture 'usage-relative'))) $false 'hook creates no relative directory'
    $failure = ''
    try { $null = & $usageScript -DataDir './relative-explicit' } catch { $failure = $_.Exception.Message }
    Assert-Equal $failure "DataDir and CODEX_ORCHESTRATOR_DATA_DIR must be absolute paths: './relative-explicit'." 'relative explicit path diagnostic'
    $failure = ''
    try { $null = Get-CodexOrchestratorDataRoot -DataDir ' ' } catch { $failure = $_.Exception.Message }
    Assert-Equal $failure "DataDir and CODEX_ORCHESTRATOR_DATA_DIR must be absolute paths: ' '." 'non-empty whitespace override is invalid'
}

Invoke-Test 'Markdown and bundled price metadata identify the short-context API tier' {
    . $usageScript
    $banner = Format-SessionUsageMarkdown (Get-SessionUsageReport)
    Assert-Equal ($banner -match '\*\(short-ctx API\)\*') $true 'short-context banner label'
    $pricePath = Join-Path $PSScriptRoot '../session-prices.json'
    Assert-Equal (Get-Content -Raw -LiteralPath $pricePath | ConvertFrom-Json).pricing_tier 'standard_short_context' 'bundled tier ID'
}

Invoke-Test 'Resume excludes usage added under the prior turn after baseline capture' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
    $options = @{
        ConversationId = 'boundary'; IsResume = $true; RequestedSessionId = $thread; ObservedSessionId = $thread
        Baseline = Get-CodexRolloutBaseline -SessionId $thread
    }
    Write-CodexDispatchUsage @options -RunId 'no-context' -Usage @{ output_tokens = 120 }
    Write-CodexDispatchUsage @options -RunId 'blank-context' -TurnId ' ' -Usage @{ output_tokens = 120 }
    $report = Read-CodexConversationUsage -ConversationId 'boundary'
    Assert-Equal $report.partial_count 2 'a blank event ID cannot stand in for a new context'
    Assert-Equal $report.total_tokens 0 'no verified turn adds no usage'

    Add-TranscriptRow $path @{
        type = 'event_msg'
        payload = @{ type = 'token_count'; info = @{ total_token_usage = @{ output_tokens = 150 } } }
    }
    Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 170
    Write-CodexDispatchUsage @options -RunId 'late-prior' -TurnId 'next' -Usage @{ output_tokens = 170 }
    $report = Read-CodexConversationUsage -ConversationId 'boundary'
    Assert-Equal $report.partial_count 3 'late prior-turn counter invalidates the baseline'
    Assert-Equal $report.total_tokens 0 'prior turn usage is excluded'
    $after = Get-CodexRolloutBaseline -SessionId $thread -Previous $options.Baseline
    Assert-Equal $after.intervening_token_before_new_turn $true 'rollout identifies the intervening token event'
}

Invoke-Test 'Checkpoint hashes the bytes parsed before a concurrent rewrite' {
    param($fixture)
    . $usageScript
    $path = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $path 1
    Add-TranscriptRow $path @{ step_index = 2; type = 'PLANNER_RESPONSE'; model = 'gpt-6.2-sol'; input_tokens = 100 }
    Add-TranscriptRow $path @{ step_index = 3; type = 'GENERIC'; text = ([string][char]0x6F22 * 26000) }
    $before = Read-AntigravityTranscriptUsage -TranscriptPath $path
    Add-UserTurn $path 4
    Add-TranscriptRow $path @{
        step_index = 5; type = 'PLANNER_RESPONSE'; model = 'gpt-6.2-sol'; input_tokens = 20
        tool_calls = @(@{ name = 'rewrite-fixture' })
    }
    $complete = [IO.File]::ReadAllBytes($path)
    Add-TranscriptRow $path @{ step_index = 6; type = 'GENERIC'; text = 'incomplete line' } -Incomplete
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $expected = [Convert]::ToBase64String($hash.ComputeHash($complete)) } finally { $hash.Dispose() }

    $rewrite = $utf8.GetString($complete).Replace('"input_tokens":100', '"input_tokens":900')
    $rewrite = $rewrite.Replace('"input_tokens":20', '"input_tokens":30')
    $originalFieldReader = ${function:Get-UsageField}
    function Get-UsageField {
        param($Object, [string]$Name)
        $value = & $originalFieldReader $Object $Name
        if ($Name -eq 'name' -and $value -ceq 'rewrite-fixture') {
            # Rewrite both the verified prefix and the appended row after they reach the reader.
            $writer = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Write,
                ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {
                $changed = $utf8.GetBytes($rewrite)
                $writer.Write($changed, 0, $changed.Length)
            } finally {
                $writer.Dispose()
            }
        }
        if ($null -ne $value) { return ,$value }
    }
    $raced = Read-AntigravityTranscriptUsage -TranscriptPath $path -Checkpoint $before.checkpoint
    Assert-Equal $raced.resumed_checkpoint $true 'checkpoint was valid before concurrent edit'
    Assert-Equal $raced.total_tokens 120 'consumed rows reflect the bytes already read'
    Assert-Equal $raced.checkpoint.byte_offset $complete.Length 'unterminated row excluded'
    Assert-Equal $raced.checkpoint.prefix_hash $expected 'digest represents those same complete lines'
    $rebuilt = Read-AntigravityTranscriptUsage -TranscriptPath $path -Checkpoint $raced.checkpoint
    Assert-Equal $rebuilt.resumed_checkpoint $false 'the next read rejects the rewritten prefix'
    Assert-Equal $rebuilt.total_tokens 930 'rebuild reflects the new file contents'
}

Invoke-Test 'Checkpoint digest matches SHA-256 at block and padding boundaries' {
    param($fixture)
    . $usageScript
    $path = Join-Path $fixture 'transcript.jsonl'
    $reference = [Security.Cryptography.SHA256]::Create()
    try {
        foreach ($size in @(0, 55, 56, 63, 64, 65, 65536, 65537)) {
            $first = if ($size -eq 0) { '' } else { ('x' * ($size - 1)) + "`n" }
            [IO.File]::WriteAllText($path, $first, $utf8)
            $before = Read-AntigravityTranscriptUsage -TranscriptPath $path
            Assert-Equal $before.checkpoint.prefix_hash ([Convert]::ToBase64String($reference.ComputeHash($utf8.GetBytes($first)))) "prefix hash at $size bytes"
            $suffix = "more bytes`r`n"
            [IO.File]::AppendAllText($path, $suffix, $utf8)
            $after = Read-AntigravityTranscriptUsage -TranscriptPath $path -Checkpoint $before.checkpoint
            Assert-Equal $after.resumed_checkpoint $true "valid checkpoint at $size bytes"
            Assert-Equal $after.checkpoint.prefix_hash ([Convert]::ToBase64String($reference.ComputeHash($utf8.GetBytes($first + $suffix)))) "continued hash at $size bytes"
        }
    } finally {
        $reference.Dispose()
    }
}

Invoke-Test 'Illegal pending output paths leave other receipts readable' {
    param($fixture)
    . $usageScript
    Write-CodexPendingUsageReceipt -ConversationId 'illegal' -RunId 'pending' -OutDir ($fixture + [char]0 + 'bad')
    Write-CodexDispatchUsage -ConversationId 'illegal' -RunId 'valid' -ObservedSessionId '123e4567-e89b-12d3-a456-426614174000' `
        -Usage @{ input_tokens = 42 } -ResolvedModel 'gpt-6.2-sol'
    $report = Read-CodexConversationUsage -ConversationId 'illegal'
    Assert-Equal $report.total_tokens 42 'valid receipt remains counted'
    Assert-Equal $report.pending_count 0 'illegal path is unresolved'
    Assert-Equal $report.partial_count 1 'invalid receipt is isolated'
}

Invoke-Test 'An empty delta is incomplete and an explicit zero is a measurement' {
    param($fixture)
    . $usageScript
    $options = @{
        ConversationId = 'empty-delta'; ObservedSessionId = '123e4567-e89b-12d3-a456-426614174000'
        TurnId = 'turn-1'; ResolvedModel = 'gpt-6.2-sol'
    }
    Write-CodexDispatchUsage @options -RunId 'a' -Usage @{ input_tokens = 0 }
    $file = Join-Path $fixture 'usage-v1/empty-delta/receipts/a.json'
    $receipt = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json
    $receipt.delta = @{}
    [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $receipt -Depth 5), $utf8)
    Assert-Equal (Read-CodexConversationUsage -ConversationId $options.ConversationId).partial_count 1 'empty stored delta is partial'
    Write-CodexDispatchUsage @options -RunId 'b' -Usage @{ input_tokens = 42 }
    $report = Read-CodexConversationUsage -ConversationId $options.ConversationId
    Assert-Equal $report.total_tokens 42 'measured duplicate takes precedence'
    Assert-Equal $report.partial_count 0 'invalid duplicate cannot conflict with measured usage'
    $options.TurnId = 'turn-2'
    Write-CodexDispatchUsage @options -RunId 'zero' -Usage @{ input_tokens = 0 }
    $file = Join-Path $fixture 'usage-v1/empty-delta/receipts/zero.json'
    $receipt = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json
    $receipt.delta = @{ input_tokens = 0 }
    [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $receipt -Depth 5), $utf8)
    $report = Read-CodexConversationUsage -ConversationId $options.ConversationId
    Assert-Equal $report.run_count 2 'explicit zero is a second measurement'
    Assert-Equal $report.partial_count 0 'explicit zero stays complete'
}

Invoke-Test 'Duplicate counters retain tokens and reconcile model provenance independent of order' {
    param($fixture)
    . $usageScript
    $options = @{
        ObservedSessionId = '123e4567-e89b-12d3-a456-426614174000'; TurnId = 'turn-1'
        Usage = @{ input_tokens = 1000000 }
    }
    foreach ($reverse in @($false, $true)) {
        foreach ($conflict in @($false, $true)) {
            $id = "models-$reverse-$conflict"
            $dir = Join-Path $fixture "usage-v1/$id/receipts"
            $astraRun = if ($reverse) { 'a' } else { 'b' }
            $solRun = if ($reverse) { 'b' } else { 'a' }
            Write-CodexDispatchUsage @options -ConversationId $id -RunId $solRun -ResolvedModel 'gpt-6.2-sol'
            Write-CodexDispatchUsage @options -ConversationId $id -RunId $astraRun -ResolvedModel 'gpt-6.2-astra'
            Write-CodexDispatchUsage @options -ConversationId $id -RunId 'c' -ResolvedModel 'gpt-6.2-sol'
            if (-not $conflict) {
                $file = Join-Path $dir "$astraRun.json"
                $receipt = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json
                $receipt.model_source = 'rollout'
                [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $receipt -Depth 5), $utf8)
            }
            $report = Get-SessionUsageReport -ConversationId $id
            Assert-Equal $report.codex.run_count 1 'dedup keeps one turn'
            Assert-Equal $report.codex.total_tokens 1000000 'verified tokens survive model disagreement'
            Assert-Equal $report.codex.partial_count 0 'token coverage stays complete'
            Assert-Equal $report.has_unpriced_models $conflict 'only equal-rank disagreement leaves the model unpriced'
            if ($conflict) {
                Assert-Equal ((Format-SessionUsageMarkdown $report) -match 'USD unavailable.*?\n.*partial$') $true 'banner discloses unavailable USD'
            } else {
                Assert-Equal $report.priced_usd ([decimal]8) 'rollout model wins in either filename order'
            }
        }
    }
}

Invoke-Test 'A state write failure after stdout leaves one banner and allows a retry' {
    param($fixture)
    $hooks = Get-Content -Raw -LiteralPath (Join-Path $pluginRoot 'hooks.json') | ConvertFrom-Json
    $command = $hooks.PSObject.Properties['session-token-usage'].Value.PostInvocation[0].command
    $env:CODEX_ORCHESTRATOR_USAGE_EVERY_N_TURNS = '1'
    $path = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $path 1
    Add-PlannerTurn $path 2
    $payload = New-HookPayload $path
    $json = ConvertTo-Json -InputObject $payload -Compress
    $blockedStatePath = Join-Path $fixture "usage-v1/$($payload.conversationId)/hook-state.json"
    $null = [IO.Directory]::CreateDirectory($blockedStatePath)
    $expected = $null
    foreach ($attempt in 1..3) {
        if ($attempt -eq 3) { [IO.Directory]::Delete($blockedStatePath) }
        $result = Invoke-HookProcess $command $json
        Assert-Equal $result.code 0 'hook exits cleanly'
        Assert-Equal $result.errors '' 'hook is silent on stderr'
        $banner = Get-HookBanner (ConvertFrom-Json -InputObject $result.output)
        Assert-Equal ($banner -match 'Turn 1') $true 'exactly one banner reaches stdout'
        if ($attempt -eq 1) { $expected = $banner }
        Assert-Equal $banner $expected 'banner repeats until state can be saved'
    }
    Assert-Equal (Invoke-HookProcess $command $json).output '{}' 'saved state prevents another repeat'
    $readme = Get-Content -Raw -LiteralPath (Join-Path $pluginRoot 'README.md')
    Assert-Equal ($readme -match 'stdout delivery succeeds.*hook-state\.json.*banner may repeat') $true 'README describes the retry behavior'
}

Invoke-Test 'Malformed cumulative samples invalidate an earlier baseline and prohibit resume credit' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    foreach ($case in @(
        @{ id = 'empty'; sample = @{} }
        @{ id = 'unknown-fields'; sample = @{ other_tokens = 99 } }
        @{ id = 'bad-counter'; sample = @{ input_tokens = 'invalid' } }
        @{ id = 'null-sample'; sample = $null }
        @{ id = 'missing-total'; info = @{ last_token_usage = @{ input_tokens = 50 } } }
        @{ id = 'diagnostic-only'; sample = @{ reasoning_output_tokens = 0 } }
        @{ id = 'decreasing'; sample = @{ output_tokens = 0 } }
    )) {
        [IO.File]::WriteAllText($path, '', $utf8)
        Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
        $info = if ($case.ContainsKey('info')) { $case.info } else { @{ total_token_usage = $case.sample } }
        Add-TranscriptRow $path @{
            type = 'event_msg'
            payload = @{ type = 'token_count'; info = $info }
        }
        $baseline = Get-CodexRolloutBaseline -SessionId $thread
        Assert-Equal $baseline.verified $false "$($case.id) invalidates baseline"
        Assert-Equal $baseline.matches_session $false "$($case.id) fails verification"
        Assert-Equal $baseline.total_token_usage $null "$($case.id) clears previous counters"
        Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 120
        Assert-Equal (Get-CodexRolloutBaseline -SessionId $thread).verified $false 'a later sample cannot hide a malformed sample'
        Write-CodexDispatchUsage -ConversationId $case.id -RunId 'resume' -IsResume $true -RequestedSessionId $thread `
            -ObservedSessionId $thread -TurnId 'next' -Usage @{ output_tokens = 120 } -Baseline $baseline
        $report = Read-CodexConversationUsage -ConversationId $case.id
        Assert-Equal $report.partial_count 1 'unverified baseline is partial'
        Assert-Equal $report.total_tokens 0 'later cumulative counters add no tokens'
    }
}

Invoke-Test 'A token_count placeholder with null info leaves the resume boundary intact' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
    $baseline = Get-CodexRolloutBaseline -SessionId $thread
    Add-TranscriptRow $path @{ type = 'future_record'; payload = 42 }
    Add-TranscriptRow $path @{ type = 'event_msg'; payload = @{ type = 'token_count'; info = $null } }
    $placeholder = Get-CodexRolloutBaseline -SessionId $thread -Previous $baseline
    Assert-Equal $placeholder.verified $true 'null info leaves the baseline valid'
    Assert-Equal $placeholder.total_token_usage.output_tokens 100 'null info preserves measured counters'
    Assert-Equal $placeholder.intervening_token_before_new_turn $false 'placeholder is not an intervening sample'
    Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 120
    Write-CodexDispatchUsage -ConversationId 'placeholder' -RunId 'resume' -IsResume $true -RequestedSessionId $thread `
        -ObservedSessionId $thread -TurnId 'next' -Usage @{ output_tokens = 120 } -Baseline $baseline
    $report = Read-CodexConversationUsage -ConversationId 'placeholder'
    Assert-Equal $report.partial_count 0 'verified resume after a placeholder is complete'
    Assert-Equal $report.total_tokens 20 'resume credits only the new usage'
}

Invoke-Test 'A truncated final rollout record makes the pre-launch baseline unusable' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
    $truncated = '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"output_tokens":110'
    [IO.File]::AppendAllText($path, $truncated, $utf8)
    $baseline = Get-CodexRolloutBaseline -SessionId $thread
    Assert-Equal $baseline.verified $false 'an open gap invalidates the earlier sample'
    Assert-Equal $baseline.total_token_usage $null 'open gap clears the earlier totals'
    Assert-Equal $baseline.token_line 0 'open gap clears the sample location'
    [IO.File]::AppendAllText($path, "`n", $utf8)
    Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 120
    Write-CodexDispatchUsage -ConversationId 'truncated' -RunId 'resume' -IsResume $true -RequestedSessionId $thread `
        -ObservedSessionId $thread -TurnId 'next' -Usage @{ output_tokens = 120 } -Baseline $baseline
    $report = Read-CodexConversationUsage -ConversationId 'truncated'
    Assert-Equal $report.partial_count 1 'resume without a verified baseline is partial'
    Assert-Equal $report.total_tokens 0 'a stale pre-launch sample earns no credit'
}

Invoke-Test 'A newer pre-launch sample closes a historical gap and blank lines preserve the boundary' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
    [IO.File]::AppendAllText($path, "{broken`n", $utf8)
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 110
    [IO.File]::AppendAllText($path, " `t`n", $utf8)
    $baseline = Get-CodexRolloutBaseline -SessionId $thread
    Assert-Equal $baseline.verified $true 'a newer cumulative sample closes the gap'
    Assert-Equal $baseline.total_token_usage.output_tokens 110 'the newer measurement is the baseline'
    Assert-Equal $baseline.line_count 6 'blank line is included in the baseline cursor'
    [IO.File]::AppendAllText($path, "`n", $utf8)
    Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 120
    $after = Get-CodexRolloutBaseline -SessionId $thread -Previous $baseline
    Assert-Equal $after.prefix_matches $true 'prefix is verified at the blank boundary line'
    Write-CodexDispatchUsage -ConversationId 'recovered' -RunId 'resume' -IsResume $true -RequestedSessionId $thread `
        -ObservedSessionId $thread -TurnId 'next' -Usage @{ output_tokens = 120 } -Baseline $baseline
    $report = Read-CodexConversationUsage -ConversationId 'recovered'
    Assert-Equal $report.partial_count 0 'closed historical gap leaves the resume complete'
    Assert-Equal $report.total_tokens 10 'only new usage is credited'
}

Invoke-Test 'Malformed or non-object records in the post-launch suffix fail closed' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    foreach ($case in @(
        @{ id = 'malformed'; line = '{broken' }
        @{ id = 'scalar'; line = '42' }
        @{ id = 'null'; line = 'null' }
        @{ id = 'array'; line = '[{"type":"event_msg"}]' }
    )) {
        [IO.File]::WriteAllText($path, '', $utf8)
        Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
        $baseline = Get-CodexRolloutBaseline -SessionId $thread
        [IO.File]::AppendAllText($path, ($case.line + "`n"), $utf8)
        Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 120
        $after = Get-CodexRolloutBaseline -SessionId $thread -Previous $baseline
        Assert-Equal $after.verified $false "$($case.id) fails verification despite the later measurement"
        Assert-Equal $after.prefix_matches $false "$($case.id) clears the resume proof"
        Write-CodexDispatchUsage -ConversationId $case.id -RunId 'resume' -IsResume $true -RequestedSessionId $thread `
            -ObservedSessionId $thread -TurnId 'next' -Usage @{ output_tokens = 120 } -Baseline $baseline
        $report = Read-CodexConversationUsage -ConversationId $case.id
        Assert-Equal $report.partial_count 1 "$($case.id) leaves the receipt partial"
        Assert-Equal $report.total_tokens 0 "$($case.id) earns no credit"
    }
}

Invoke-Test 'A historical gap cannot hide a decrease in cumulative counters' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
    [IO.File]::AppendAllText($path, "{broken`n", $utf8)
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 50
    $baseline = Get-CodexRolloutBaseline -SessionId $thread
    Assert-Equal $baseline.verified $false '50 cannot replace the earlier 100 even across a gap'
    Assert-Equal $baseline.matches_session $false 'decreasing counter fails closed'
    Assert-Equal $baseline.total_token_usage $null 'failed verification exposes no cumulative totals'
    Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 120
    Write-CodexDispatchUsage -ConversationId 'reset' -RunId 'resume' -IsResume $true -RequestedSessionId $thread `
        -ObservedSessionId $thread -TurnId 'next' -Usage @{ output_tokens = 120 } -Baseline $baseline
    $report = Read-CodexConversationUsage -ConversationId 'reset'
    Assert-Equal $report.partial_count 1 'later sample cannot restore a reset baseline'
    Assert-Equal $report.total_tokens 0 'reset earns no credit'
}

Invoke-Test 'Structurally invalid rollout records invalidate evidence before and after launch' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    foreach ($case in @(
        @{ id = 'missing-record-type'; line = '{"payload":{"type":"token_count","info":null}}' }
        @{ id = 'missing-event-type'; line = '{"type":"event_msg","payload":{"info":null}}' }
        @{ id = 'blank-record-type'; line = '{"type":" ","payload":{}}' }
        @{ id = 'non-string-record-type'; line = '{"type":42,"payload":{}}' }
        @{ id = 'missing-session-payload'; line = '{"type":"session_meta"}' }
        @{ id = 'array-turn-payload'; line = '{"type":"turn_context","payload":[]}' }
        @{ id = 'scalar-event-payload'; line = '{"type":"event_msg","payload":0}' }
        @{ id = 'blank-event-type'; line = '{"type":"event_msg","payload":{"type":" "}}' }
        @{ id = 'non-string-event-type'; line = '{"type":"event_msg","payload":{"type":42}}' }
    )) {
        foreach ($preLaunch in @($true, $false)) {
            [IO.File]::WriteAllText($path, '', $utf8)
            Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
            if ($preLaunch) { [IO.File]::AppendAllText($path, ($case.line + "`n"), $utf8) }
            $baseline = Get-CodexRolloutBaseline -SessionId $thread
            $id = "$($case.id)-prelaunch-$preLaunch"
            if ($preLaunch) {
                Assert-Equal $baseline.verified $false "$id opens a historical gap"
                Assert-Equal $baseline.total_token_usage $null "$id clears previous cumulative evidence"
                Assert-Equal $baseline.token_line 0 "$id clears the last sample line"
            } else {
                Assert-Equal $baseline.verified $true "$id starts from a valid pre-launch baseline"
                [IO.File]::AppendAllText($path, ($case.line + "`n"), $utf8)
            }
            Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 120
            if (-not $preLaunch) {
                $after = Get-CodexRolloutBaseline -SessionId $thread -Previous $baseline
                Assert-Equal $after.verified $false "$id clears suffix verification"
                Assert-Equal $after.prefix_matches $false "$id clears proof of the resume boundary"
            }
            Write-CodexDispatchUsage -ConversationId $id -RunId 'resume' -IsResume $true -RequestedSessionId $thread `
                -ObservedSessionId $thread -TurnId 'next' -Usage @{ output_tokens = 120 } -Baseline $baseline
            $report = Read-CodexConversationUsage -ConversationId $id
            Assert-Equal $report.partial_count 1 "$id stays partial"
            Assert-Equal $report.total_tokens 0 "$id earns no credit"
        }
    }
}

Invoke-Test 'Rollout evidence can be read while the writer has it open' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 100
    $writer = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $baseline = Get-CodexRolloutBaseline -SessionId $thread
        Assert-Equal $baseline.verified $true 'shared-open reader can verify the baseline'
        Assert-Equal $baseline.total_token_usage.output_tokens 100 'shared-open reader keeps measured usage'
    } finally {
        $writer.Dispose()
    }
}

Invoke-Test 'Fresh and resumed receipts distinguish empty stdout usage from measured zeros' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-RolloutTurn $path 'prior' 'gpt-6.2-sol' 0
    $baseline = Get-CodexRolloutBaseline -SessionId $thread
    Assert-Equal $baseline.verified $true 'explicit rollout zero verifies'
    Add-RolloutTurn $path 'next' 'gpt-6.2-sol' 0
    foreach ($resume in @($false, $true)) {
        foreach ($case in @(
            @{ id = 'empty'; usage = @{}; coverage = 'partial' }
            @{ id = 'zero-input'; usage = @{ input_tokens = 0 }; coverage = 'complete' }
            @{ id = 'zero-output'; usage = @{ output_tokens = 0 }; coverage = 'complete' }
        )) {
            $id = "$resume-$($case.id)"
            Write-CodexDispatchUsage -ConversationId $id -RunId 'run' -IsResume $resume -RequestedSessionId $thread `
                -ObservedSessionId $thread -TurnId 'next' -Usage $case.usage -Baseline $baseline
            $receipt = Get-Content -Raw -LiteralPath (Join-Path $fixture "usage-v1/$id/receipts/run.json") | ConvertFrom-Json
            Assert-Equal $receipt.coverage $case.coverage "$id receipt coverage"
            Assert-Equal $receipt.delta.input_tokens 0 "$id zero input delta"
            Assert-Equal $receipt.delta.output_tokens 0 "$id zero output delta"
        }
    }
}

Invoke-Test 'Invalid primary and cache counters earn no tokens or USD from stdout or stored receipts' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $options = @{ RunId = 'run'; ObservedSessionId = $thread; ResolvedModel = 'gpt-6.2-sol' }
    foreach ($case in @(
        @{ id = 'diagnostic-only'; usage = @{ reasoning_output_tokens = 0 } }
        @{ id = 'cache-only'; usage = @{ cached_input_tokens = 1000000 } }
        @{ id = 'cache-exceeds-input'; usage = @{ input_tokens = 100; cached_input_tokens = 200 } }
        @{ id = 'combined-cache-exceeds-input'; usage = @{ input_tokens = 100; cached_input_tokens = 60; cache_write_input_tokens = 60 } }
        @{ id = 'large-cache-sum'; usage = @{
            input_tokens = [long]::MaxValue; cached_input_tokens = [long]::MaxValue; cache_write_input_tokens = 1
        } }
    )) {
        $stdoutId = "stdout-$($case.id)"
        Write-CodexDispatchUsage @options -ConversationId $stdoutId -Usage $case.usage
        $storedId = "stored-$($case.id)"
        Write-CodexDispatchUsage @options -ConversationId $storedId -Usage @{ input_tokens = 0 }
        $file = Join-Path $fixture "usage-v1/$storedId/receipts/run.json"
        $receipt = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json
        $receipt.delta = $case.usage
        [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $receipt -Depth 5), $utf8)
        foreach ($id in @($stdoutId, $storedId)) {
            $report = Get-SessionUsageReport -ConversationId $id
            Assert-Equal $report.codex.partial_count 1 "$id leaves coverage partial"
            Assert-Equal $report.codex.total_tokens 0 "$id earns no token credit"
            Assert-Equal $report.priced_usd ([decimal]0) "$id earns no USD credit"
            Assert-Equal ((Format-SessionUsageMarkdown $report) -match '\$0\.00') $true "$id displays zero USD"
        }
    }
}

Invoke-Test 'A resume delta with more cached input than total input stays partial' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $sessions = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessions)
    $path = Join-Path $sessions "rollout-$thread.jsonl"
    Add-TranscriptRow $path @{ type = 'turn_context'; payload = @{ turn_id = 'prior'; model = 'gpt-6.2-sol' } }
    Add-TranscriptRow $path @{
        type = 'event_msg'
        payload = @{ type = 'token_count'; info = @{ total_token_usage = @{ input_tokens = 1000; cached_input_tokens = 100 } } }
    }
    $baseline = Get-CodexRolloutBaseline -SessionId $thread
    Assert-Equal $baseline.verified $true 'starting cumulative sample is valid'
    $cumulative = @{ input_tokens = 1100; cached_input_tokens = 300 }
    Add-TranscriptRow $path @{ type = 'turn_context'; payload = @{ turn_id = 'next'; model = 'gpt-6.2-sol' } }
    Add-TranscriptRow $path @{
        type = 'event_msg'
        payload = @{ type = 'token_count'; info = @{ total_token_usage = $cumulative } }
    }
    Write-CodexDispatchUsage -ConversationId 'cache-delta' -RunId 'run' -IsResume $true -RequestedSessionId $thread `
        -ObservedSessionId $thread -TurnId 'next' -Usage $cumulative -Baseline $baseline
    $file = Join-Path $fixture 'usage-v1/cache-delta/receipts/run.json'
    $receipt = Get-Content -Raw -LiteralPath $file | ConvertFrom-Json
    Assert-Equal $receipt.coverage 'partial' 'computed delta must also pass cache validation'
    Assert-Equal $receipt.delta.input_tokens 0 'impossible cache delta adds no tokens'
    Assert-Equal $receipt.delta.cached_input_tokens 0 'impossible cache delta earns no charge'
}

Invoke-Test 'Standalone JSON round-trips unpriced conflict and unknown model buckets' {
    param($fixture)
    . $usageScript
    $thread = '123e4567-e89b-12d3-a456-426614174000'
    $options = @{ ConversationId = 'models'; ObservedSessionId = $thread; Usage = @{ input_tokens = 1000000 } }
    Write-CodexDispatchUsage @options -RunId 'a' -TurnId 'turn-1' -ResolvedModel 'gpt-6.2-sol'
    Write-CodexDispatchUsage @options -RunId 'b' -TurnId 'turn-1' -ResolvedModel 'gpt-6.2-astra'
    Write-CodexDispatchUsage @options -RunId 'c' -TurnId 'turn-2' -ResolvedModel ' '
    $path = Join-Path $fixture 'transcript.jsonl'
    Add-UserTurn $path 1
    Add-PlannerTurn $path 2 ''
    Add-PlannerTurn $path 3 ' '
    $settings = '{"aliases":{"(unknown)":"gpt-6.2-sol"},"prices":{"(conflict)":{"input":1,"cache_read":0,"cache_write":0,"output":0}}}'
    [IO.File]::WriteAllText((Join-Path $fixture 'settings.json'), $settings, $utf8)
    $report = & $usageScript -ConversationId 'models' -TranscriptPath $path -Format json | ConvertFrom-Json
    Assert-Equal $report.has_unpriced_models $true 'sentinels stay unpriced'
    Assert-Equal $report.has_priced_models $false 'settings cannot price a sentinel'
    Assert-Equal $report.priced_usd 0 'no charges for unresolved models'
    Assert-Equal $report.codex.total_tokens 2000000 'models do not change verified totals'
    Assert-Equal $report.codex.per_model.'(conflict)'.ordinary_input 1000000 'conflict survives plain JSON parsing'
    Assert-Equal $report.codex.per_model.'(unknown)'.ordinary_input 1000000 'unknown Codex model survives plain JSON parsing'
    Assert-Equal $report.antigravity.per_model.'(unknown)'.ordinary_input 6014 'blank Antigravity models share a non-empty key'
}

Write-Host "$script:Passed passed, $script:Failed failed, $($script:Passed + $script:Failed) total"
if ($script:Failed) { exit 1 }
