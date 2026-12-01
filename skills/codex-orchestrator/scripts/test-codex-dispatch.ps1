Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'codex-dispatch.ps1'
. $scriptPath
$schemaPath = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../schemas/two-axis-review.schema.json')).ProviderPath

$script:Total = 0
$script:Passed = 0
$script:Failed = 0

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )
    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-Equal {
    param(
        $Actual,
        $Expected,
        [string]$Message
    )
    if ($Actual -ne $Expected) {
        throw "Assertion failed ($Message): expected '$Expected', got '$Actual'"
    }
}

function Assert-Contains {
    param(
        [object[]]$Collection,
        $Item,
        [string]$Message
    )
    if ($Collection -cnotcontains $Item) {
        throw "Assertion failed ($Message): collection [$($Collection -join ', ')] does not contain '$Item'"
    }
}

function Assert-NotContains {
    param(
        [object[]]$Collection,
        $Item,
        [string]$Message
    )
    if ($Collection -ccontains $Item) {
        throw "Assertion failed ($Message): collection unexpectedly contains '$Item'"
    }
}

function Invoke-Test {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
    $script:Total++
    try {
        & $Body
        $script:Passed++
        Write-Host "[PASS] $Name"
    } catch {
        $script:Failed++
        Write-Host "[FAIL] $Name -> $($_.Exception.Message)"
    }
}

function New-TestDirectory {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('codex-orch-test-' + [guid]::NewGuid().ToString('N'))
    return (New-Item -ItemType Directory -Path $path).FullName
}

function Remove-TestDirectory {
    param([string]$Path)

    $resolved = Get-Item -LiteralPath $Path
    $tempRoot = (Get-Item -LiteralPath ([System.IO.Path]::GetTempPath())).FullName.TrimEnd([char[]]@('\', '/'))
    if ($resolved.Parent.FullName -ne $tempRoot -or $resolved.Name -notmatch '^codex-orch-test-[a-f0-9]{32}$' -or
        ($resolved.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing to remove a path outside the test fixture: $Path"
    }
    Remove-Item -LiteralPath $resolved.FullName -Recurse -Force
}

Invoke-Test 'Build-CodexArguments fresh workspace-write (default --approve-for-me)' {
    $args = Build-CodexArguments -Mode 'workspace-write' -StrictSandbox $false -WorkDir 'C:\Repo' -LastMessagePath 'C:\Temp\last.md'
    Assert-Equal $args[0] 'exec' 'first arg should be exec'
    Assert-Contains $args '--approve-for-me' 'default workspace-write uses --approve-for-me'
    Assert-NotContains $args '-s' 'must not combine -s with --approve-for-me'
    Assert-Contains $args '-C' 'fresh exec includes -C'
    Assert-Contains $args 'C:\Repo' 'fresh exec includes workdir'
    Assert-Contains $args '--skip-git-repo-check' 'skip git repo check'
    Assert-Contains $args '--json' 'json output'
    Assert-Contains $args '-o' 'output last message flag'
    Assert-Contains $args 'C:\Temp\last.md' 'output last message path'
    Assert-Equal $args[-1] '-' 'reads prompt from stdin'
}

Invoke-Test 'Build-CodexArguments fresh workspace-write with StrictSandbox' {
    $args = Build-CodexArguments -Mode 'workspace-write' -StrictSandbox $true -WorkDir 'C:\Repo' -LastMessagePath 'C:\Temp\last.md'
    Assert-Contains $args '-s' 'strict sandbox passes -s'
    Assert-Contains $args 'workspace-write' 'strict sandbox passes workspace-write'
    Assert-NotContains $args '--approve-for-me' 'strict sandbox omits --approve-for-me'
}

Invoke-Test 'Build-CodexArguments fresh read-only' {
    $args = Build-CodexArguments -Mode 'read-only' -StrictSandbox $false -WorkDir 'C:\Repo' -LastMessagePath 'C:\Temp\last.md'
    Assert-Contains $args '-s' 'read-only passes -s'
    Assert-Contains $args 'read-only' 'read-only passes mode'
    Assert-NotContains $args '--approve-for-me' 'read-only omits --approve-for-me'
}

Invoke-Test 'Build-CodexArguments with Model and ReasoningEffort' {
    $args = Build-CodexArguments -Mode 'read-only' -StrictSandbox $false -WorkDir 'C:\Repo' -Model 'gpt-6.2-sol' -ReasoningEffort 'medium' -LastMessagePath 'C:\Temp\last.md'
    Assert-Contains $args '-m' 'model flag'
    Assert-Contains $args 'gpt-6.2-sol' 'model name'
    Assert-Contains $args '-c' 'config flag'
    Assert-Contains $args 'model_reasoning_effort="medium"' 'reasoning effort override'
}

Invoke-Test 'Build-CodexArguments resume SessionId' {
    $sid = '01a207c4-65a8-7ce3-95e6-34f925a57c43'
    $args = Build-CodexArguments -Mode 'workspace-write' -StrictSandbox $false -WorkDir 'C:\Repo' -SessionId $sid -LastMessagePath 'C:\Temp\last.md'
    Assert-Equal $args[0] 'exec' 'first arg is exec'
    Assert-Equal $args[1] 'resume' 'second arg is resume'
    Assert-Equal $args[2] $sid 'third arg is session id'
    Assert-NotContains $args '-s' 'resume omits -s'
    Assert-NotContains $args '--approve-for-me' 'resume omits --approve-for-me'
    Assert-NotContains $args '-C' 'resume omits -C'
    Assert-Contains $args '-c' 'resume sets sandbox_mode via -c'
    Assert-Contains $args 'sandbox_mode="workspace-write"' 'resume sandbox_mode config'
}

Invoke-Test 'Parse-CodexEvents extracts thread, messages, commands, files, usage, errors, ignoring non-JSON lines' {
    $lines = @(
        '2026-11-23T09:37:25Z ERROR rmcp::transport::worker: non-json noise',
        '{"type":"thread.started","thread_id":"abc-123"}',
        '{"type":"turn.started"}',
        '{"type":"item.completed","item":{"id":"i1","type":"command_execution","command":"pwsh test.ps1","exit_code":1,"status":"failed"}}',
        '{"type":"item.completed","item":{"id":"i2","type":"file_change","changes":[{"path":"Foo.cpp","kind":"update"}]}}',
        '{"type":"item.completed","item":{"id":"i3","type":"agent_message","text":"First note"}}',
        '{"type":"item.completed","item":{"id":"i4","type":"agent_message","text":"Final answer"}}',
        '{"type":"error","message":"Minor warning"}',
        '{"type":"turn.failed","error":{"message":"Turn exploded"}}',
        '{"type":"turn.completed","usage":{"input_tokens":100,"output_tokens":20}}'
    )
    $res = Parse-CodexEvents -Lines $lines -FallbackSessionId 'fallback'
    Assert-Equal $res.session_id 'abc-123' 'extracts thread_id'
    Assert-Equal $res.observed_session_id 'abc-123' 'records the ID observed in Codex events'
    Assert-Equal $res.last_agent_message 'Final answer' 'takes latest agent_message'
    Assert-Equal $res.commands.Count 1 'extracts 1 command'
    Assert-Equal $res.commands[0].exit_code 1 'extracts exit_code'
    Assert-Equal $res.file_changes.Count 1 'extracts 1 file change'
    Assert-Equal $res.file_changes[0].path 'Foo.cpp' 'extracts changed path'
    Assert-Equal $res.errors.Count 2 'collects error and turn.failed messages'
    Assert-True $res.turn_completed 'marks turn_completed'
    Assert-True $res.turn_failed 'marks turn_failed'
    Assert-Equal $res.usage.input_tokens 100 'extracts usage'

    $wrapped = Parse-CodexEvents -Lines @('[{"type":"thread.started","thread_id":"wrapped"}]') -FallbackSessionId 'fallback'
    Assert-Equal $wrapped.session_id 'fallback' 'preserves the requested ID for reporting'
    Assert-Equal $wrapped.observed_session_id '' 'an array is not a thread.started event'
}

Invoke-Test 'Parse-P4OpenedLines and Compare-VcsSnapshots isolate delta and default CL' {
    $beforeLines = @(
        '//Depot/main/Project/Notes/map.md#1 - add change 4795 (text)',
        '//Depot/main/Project/Source/Old.cpp#2 - edit change 4800 (text)'
    )
    $afterLines = @(
        '//Depot/main/Project/Notes/map.md#1 - add change 4795 (text)',
        '//Depot/main/Project/Source/Old.cpp#2 - edit change 4800 (text)',
        '//Depot/main/Project/Source/NewA.cpp#3 - edit change 4800 (text)',
        '//Depot/main/Project/Source/Stray.h#1 - add default change (text)'
    )
    $before = Parse-P4OpenedLines -Lines $beforeLines
    $after = Parse-P4OpenedLines -Lines $afterLines
    Assert-Equal $before.Count 2 'before parsed count'
    Assert-Equal $after.Count 4 'after parsed count'

    $delta = Compare-VcsSnapshots -VcsKind 'p4' -Before $before -After $after -Changelist '4800'
    Assert-Equal $delta.added_or_changed.Count 2 'detects 2 newly opened files'
    Assert-Equal $delta.removed.Count 0 'no removed files'
    Assert-Equal $delta.changelist_files.Count 2 'tracks both files in CL 4800'
    Assert-Equal $delta.default_cl_files.Count 1 'flags 1 stray file in default CL'
    Assert-Equal $delta.default_cl_files[0].depot_file '//Depot/main/Project/Source/Stray.h' 'identifies default CL depot path'
}

Invoke-Test 'CLI -DryRun returns exit code 0 and valid JSON' {
    $tempDir = New-TestDirectory
    try {
        $promptFile = Join-Path $tempDir 'brief.md'
        $outDir = Join-Path $tempDir 'out'
        Set-Content -LiteralPath $promptFile -Value 'Dry run prompt body' -Encoding utf8
        $rawOut = pwsh -NoProfile -File $scriptPath -WorkDir $tempDir -Mode 'workspace-write' -PromptFile $promptFile -OutDir $outDir -DryRun
        Assert-Equal $LASTEXITCODE 0 'dry-run exit code should be 0'
        $parsed = ($rawOut -join "`n") | ConvertFrom-Json -ErrorAction Stop
        Assert-True ([bool]$parsed.dry_run) 'dry_run should be true'
        Assert-Equal $parsed.command 'codex' 'command should be codex'
        Assert-Contains $parsed.args '--approve-for-me' 'dry-run args include --approve-for-me'
        Assert-True (Test-Path -LiteralPath (Join-Path $outDir 'prompt.md')) 'prompt.md written'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'Resolve-CodexModel passes through empty and literal model names' {
    Assert-Equal (Resolve-CodexModel -Model '') '' 'empty model stays empty'
    Assert-Equal (Resolve-CodexModel -Model '  gpt-6.2-sol  ') 'gpt-6.2-sol' 'literal model is trimmed and returned'
}

Invoke-Test 'Resolve-CodexModel picks highest-priority visible Astra model from cache' {
    $tempFile = Join-Path ([System.IO.Path]::GetTempPath()) ("codex-models-test-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
    try {
        $cacheObj = @{
            models = @(
                @{ slug = 'gpt-7-astra'; priority = 0; visibility = 'hide' },
                @{ slug = 'gpt-6.2-sol'; priority = 1; visibility = 'list' },
                @{ slug = 'gpt-6.3-astra'; priority = 2; visibility = 'list' },
                @{ slug = 'gpt-6-astra'; priority = 6; visibility = 'list' }
            )
        }
        $cacheObj | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $tempFile -Encoding utf8
        Assert-Equal (Resolve-CodexModel -Model 'latest-astra' -ModelsCachePath $tempFile) 'gpt-6.3-astra' 'picks lowest-priority visible astra model'
    } finally {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
    }
}

Invoke-Test 'Resolve-CodexModel falls back to gpt-6.2-astra on missing or malformed cache' {
    $missingPath = Join-Path ([System.IO.Path]::GetTempPath()) ("codex-models-missing-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
    Assert-Equal (Resolve-CodexModel -Model 'latest-astra' -ModelsCachePath $missingPath) 'gpt-6.2-astra' 'missing cache uses fallback'

    $badPath = Join-Path ([System.IO.Path]::GetTempPath()) ("codex-models-bad-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
    try {
        Set-Content -LiteralPath $badPath -Value '{ not valid json' -Encoding utf8
        Assert-Equal (Resolve-CodexModel -Model 'latest-astra' -ModelsCachePath $badPath) 'gpt-6.2-astra' 'malformed cache uses fallback'
    } finally {
        Remove-Item -LiteralPath $badPath -Force -ErrorAction SilentlyContinue
    }
}

Invoke-Test 'Build-CodexArguments supports ultra reasoning effort' {
    $args = Build-CodexArguments -Mode 'read-only' -StrictSandbox $false -WorkDir 'C:\Repo' -Model 'gpt-6.2-astra' -ReasoningEffort 'ultra' -LastMessagePath 'C:\Temp\last.md'
    Assert-Contains $args 'model_reasoning_effort="ultra"' 'supports ultra reasoning effort'
}

Invoke-Test 'CLI -DryRun resolves latest-astra with high effort in read-only mode' {
    $tempDir = New-TestDirectory
    try {
        $promptFile = Join-Path $tempDir 'brief.md'
        $outDir = Join-Path $tempDir 'out'
        Set-Content -LiteralPath $promptFile -Value 'Dry run planning prompt' -Encoding utf8
        $rawOut = pwsh -NoProfile -File $scriptPath -WorkDir $tempDir -Mode 'read-only' -Model 'latest-astra' -ReasoningEffort 'high' -PromptFile $promptFile -OutDir $outDir -DryRun
        Assert-Equal $LASTEXITCODE 0 'dry-run exit code should be 0'
        $parsed = ($rawOut -join "`n") | ConvertFrom-Json -ErrorAction Stop
        Assert-Equal $parsed.requested_model 'latest-astra' 'records requested_model'
        Assert-True ($parsed.resolved_model -match 'astra') 'resolves an astra model slug'
        Assert-Equal $parsed.reasoning_effort 'high' 'records reasoning_effort'
        Assert-Contains $parsed.args '-s' 'read-only args include -s'
        Assert-Contains $parsed.args 'read-only' 'read-only args include read-only'
        Assert-Contains $parsed.args '-m' 'args include -m'
        Assert-Contains $parsed.args $parsed.resolved_model 'args include resolved astra model'
        Assert-Contains $parsed.args 'model_reasoning_effort="high"' 'args include high reasoning effort'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'Build-CodexArguments appends the schema flag and trimmed path for fresh and resumed review' {
    $file = 'C:\Temp\review schema.json'
    foreach ($sessionId in @('', 'saved-review')) {
        $builtArgs = Build-CodexArguments -Mode read-only -WorkDir 'C:\Repo' -SessionId $sessionId `
            -LastMessagePath 'C:\Temp\last.md' -OutputSchema " $file "
        Assert-Equal $builtArgs[-3] '--output-schema' 'schema flag precedes the schema path'
        Assert-Equal $builtArgs[-2] $file 'schema path is trimmed and remains a single argument'
        Assert-Equal $builtArgs[-1] '-' 'prompt still comes from stdin'
        if ($sessionId) {
            Assert-Equal $builtArgs[1] 'resume' 'resumes an existing review'
            Assert-Equal $builtArgs[2] $sessionId 'uses the requested session'
        } else {
            Assert-Equal $builtArgs[1] '-s' 'starts a fresh review'
            Assert-Equal $builtArgs[2] 'read-only' 'fresh review stays read-only'
        }
    }
}

Invoke-Test 'Session helpers isolate workspace, changelist, and role and retain metadata' {
    $tempDir = New-TestDirectory
    try {
        $stateFile = Join-Path $tempDir 'state/state.json'
        $implement = Resolve-CodexRole -Mode workspace-write
        $review = Resolve-CodexRole -Mode read-only
        Assert-Equal $implement 'implement' 'workspace-write defaults to implement'
        Assert-Equal $review 'review' 'read-only defaults to review'
        Assert-Equal (Resolve-CodexRole -Role '  PLAN  ' -Mode read-only) 'plan' 'explicit role is normalized'

        $workDir = Join-Path $tempDir 'WorkspaceA'
        $otherDir = Join-Path $tempDir 'WorkspaceB'
        $cases = @(
            @{ WorkDir = $workDir; Role = $implement; Changelist = '4800'; SessionId = 'implement-a' }
            @{ WorkDir = $workDir; Role = $review; Changelist = '4800'; SessionId = 'review-a' }
            @{ WorkDir = $workDir; Role = $review; Changelist = '4801'; SessionId = 'other-cl' }
            @{ WorkDir = $otherDir; Role = $review; Changelist = '4800'; SessionId = 'other-workspace' }
        )
        foreach ($case in $cases) {
            $key = Get-CodexStateKey -WorkDir $case.WorkDir -Role $case.Role -Changelist $case.Changelist
            $mode = if ($case.Role -eq $implement) { 'workspace-write' } else { 'read-only' }
            Write-CodexLastSession -StateFile $stateFile -Key $key -SessionId $case.SessionId `
                -Mode $mode -WorkDir $case.WorkDir -Changelist $case.Changelist
        }
        foreach ($case in $cases) {
            $key = Get-CodexStateKey -WorkDir ($case.WorkDir.ToUpperInvariant() + '\') -Role $case.Role `
                -Changelist " $($case.Changelist) "
            Assert-Equal (Read-CodexLastSession -StateFile $stateFile -Key $key) $case.SessionId 'scope matches after normalization'
        }
        $missingKey = Get-CodexStateKey -WorkDir $workDir -Role $review
        Assert-Equal $missingKey "$($workDir.ToLowerInvariant())|-|review" 'empty changelist has a distinct key'
        Assert-Equal (Read-CodexLastSession -StateFile $stateFile -Key $missingKey) '' 'another changelist cannot satisfy resume'

        $state = Get-Content -Raw -LiteralPath $stateFile | ConvertFrom-Json
        $first = $state.PSObject.Properties["$($workDir.ToLowerInvariant())|4800|implement"].Value
        Assert-Equal $first.mode 'workspace-write' 'stores mode'
        Assert-Equal $first.work_dir $workDir 'stores original workspace path'
        Assert-Equal $first.changelist '4800' 'stores changelist'
        Assert-True ($null -ne $first.updated_at) 'stores update time'
        Assert-Equal ([System.IO.File]::ReadAllBytes($stateFile)[0]) 123 'state starts with the opening brace and no BOM'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'Session helpers recover from malformed state and preserve an existing update' {
    $tempDir = New-TestDirectory
    try {
        $stateFile = Join-Path $tempDir 'state.json'
        $key = Get-CodexStateKey -WorkDir $tempDir -Role review
        Assert-Equal (Read-CodexLastSession -StateFile $stateFile -Key $key) '' 'missing file has no session'
        Set-Content -LiteralPath $stateFile -Value '{broken'
        Assert-Equal (Read-CodexLastSession -StateFile $stateFile -Key $key) '' 'malformed file has no session'
        foreach ($sessionId in @('first-review', 'updated-review')) {
            Write-CodexLastSession -StateFile $stateFile -Key $key -SessionId $sessionId -Mode read-only -WorkDir $tempDir
            Assert-Equal (Read-CodexLastSession -StateFile $stateFile -Key $key) $sessionId 'reads the latest saved session'
        }
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'CLI -DryRun resolves the schema from the caller and includes it in args and JSON' {
    $tempDir = New-TestDirectory
    try {
        Push-Location -LiteralPath (Split-Path -Parent $schemaPath)
        try {
            $raw = pwsh -NoProfile -File $scriptPath -WorkDir $tempDir -Mode read-only -Prompt 'Review' `
                -OutDir (Join-Path $tempDir 'out') -OutputSchema './two-axis-review.schema.json' -DryRun
            Assert-Equal $LASTEXITCODE 0 'dry-run exit code'
        } finally {
            Pop-Location
        }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        Assert-Equal $parsed.output_schema $schemaPath 'records the absolute schema path'
        Assert-Equal $parsed.args[-3] '--output-schema' 'passes the schema flag'
        Assert-Equal $parsed.args[-2] $schemaPath 'passes the resolved path'
        Assert-Equal $parsed.role 'review' 'records default review role'
        Assert-Equal $parsed.resumed_from_last $false 'records fresh dispatch'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'CLI -DryRun rejects a missing schema and names the path' {
    # Windows PowerShell represents redirected native stderr as error records.
    $ErrorActionPreference = 'Continue'
    $tempDir = New-TestDirectory
    try {
        $missing = Join-Path $tempDir 'missing.json'
        $raw = pwsh -NoProfile -File $scriptPath -WorkDir $tempDir -Prompt 'Review' -OutputSchema $missing -DryRun 2>&1
        Assert-Equal $LASTEXITCODE 1 'missing schema exit code'
        Assert-True (($raw -join ' ').Contains($missing)) 'schema error names the missing file'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'CLI -DryRun resumes the scoped session and leaves the state file unchanged' {
    $tempDir = New-TestDirectory
    try {
        $stateFile = Join-Path $tempDir 'state.json'
        $key = Get-CodexStateKey -WorkDir $tempDir -Role plan -Changelist '4800'
        $canonicalId = '123e4567-e89b-12d3-a456-426614174000'
        Write-CodexLastSession -StateFile $stateFile -Key $key -SessionId ('{' + $canonicalId.ToUpperInvariant() + '}') `
            -Mode read-only -WorkDir $tempDir -Changelist '4800'
        $originalState = [System.IO.File]::ReadAllText($stateFile)
        $raw = pwsh -NoProfile -File $scriptPath -WorkDir $tempDir -Mode read-only -Role plan -Changelist '4800' `
            -Prompt 'Refine the plan' -OutDir (Join-Path $tempDir 'out') -StateFile $stateFile -ResumeLast -DryRun
        Assert-Equal $LASTEXITCODE 0 'resume dry-run exit code'
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        Assert-True (($parsed.args[0..2] -join ' ') -ceq "exec resume $canonicalId") 'normalizes the saved UUID before building arguments'
        Assert-True ($parsed.session_id -ceq $canonicalId) 'records the canonical UUID'
        Assert-Equal $parsed.resumed_from_last $true 'flags automatic resume'
        Assert-Equal $parsed.role 'plan' 'records the explicit role'
        Assert-Equal $parsed.state_key $key 'records the workspace, CL, and role'
        Assert-Equal ([System.IO.File]::ReadAllText($stateFile)) $originalState 'leaves state unchanged'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'CLI -DryRun rejects conflicting and missing resume choices without starting fresh' {
    $ErrorActionPreference = 'Continue'
    $tempDir = New-TestDirectory
    try {
        $stateFile = Join-Path $tempDir 'state.json'
        $key = Get-CodexStateKey -WorkDir $tempDir -Role review
        $outDir = Join-Path $tempDir 'out'
        $conflict = pwsh -NoProfile -File $scriptPath -WorkDir $tempDir -Prompt 'Review' -OutDir $outDir `
            -StateFile $stateFile -SessionId '123e4567-e89b-12d3-a456-426614174000' -ResumeLast -DryRun 2>&1
        Assert-Equal $LASTEXITCODE 1 'conflicting resume options exit code'
        Assert-True (($conflict -join ' ') -match '-SessionId.*-ResumeLast') 'conflict names both options'
        $missing = pwsh -NoProfile -File $scriptPath -WorkDir $tempDir -Mode read-only -Prompt 'Review' -OutDir $outDir `
            -StateFile $stateFile -ResumeLast -DryRun 2>&1
        Assert-Equal $LASTEXITCODE 1 'missing resume exit code'
        Assert-True (($missing -join ' ').Contains($key)) 'missing session error names the key'
        Assert-True (($missing -join ' ').Contains($stateFile)) 'missing session error names the state file'
        Assert-True (-not (Test-Path -LiteralPath $outDir)) 'neither error starts a dispatch'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'Two-Axis review schema is a strict Draft 2020-12 JSON object' {
    $schemaText = Get-Content -Raw -LiteralPath $schemaPath
    Assert-True ($schemaText -notmatch '"minLength"\s*:') 'omits model-dependent string length constraints'
    $schema = $schemaText | ConvertFrom-Json -ErrorAction Stop
    $expected = @('standards_verdict', 'spec_verdict', 'summary', 'findings', 'docs_alignment', 'next_steps')
    Assert-Equal $schema.'$schema' 'https://json-schema.org/draft/2020-12/schema' 'declares Draft 2020-12'
    Assert-Equal $schema.title 'Two-Axis Review' 'identifies the review text contract'
    Assert-Equal (($schema.required | Sort-Object) -join ',') (($expected | Sort-Object) -join ',') 'root required keys'
    $finding = $schema.properties.findings.items
    foreach ($object in @($schema, $finding, $finding.properties.evidence_chain, $schema.properties.docs_alignment)) {
        Assert-Equal $object.type 'object' 'object type'
        Assert-Equal $object.additionalProperties $false 'no extra properties'
        $propertyNames = $object.properties.PSObject.Properties.Name
        Assert-Equal (($object.required | Sort-Object) -join ',') (($propertyNames | Sort-Object) -join ',') 'all properties required'
    }
}

Invoke-Test 'Git detection and snapshots preserve status deltas' {
    function p4 { $global:LASTEXITCODE = 1 }
    function git {
        Assert-Equal $args[2] '--no-optional-locks' 'Git reads disable optional locks'
        $global:LASTEXITCODE = 0
        switch ($args[3]) {
            'rev-parse' { 'true' }
            'status' { $gitStatusLines }
            default { throw "Unexpected Git command: $args" }
        }
    }

    $kind = Detect-VcsKind -WorkDir $PSScriptRoot
    Assert-Equal $kind 'git' 'detects a Git working tree'
    $gitStatusLines = @(' M existing.txt', ' D restored.txt')
    $before = Get-VcsSnapshot -WorkDir $PSScriptRoot -VcsKind $kind
    $gitStatusLines = @(' M existing.txt', '?? new.txt')
    $after = Get-VcsSnapshot -WorkDir $PSScriptRoot -VcsKind $kind
    $delta = Compare-VcsSnapshots $kind $before.entries $after.entries -BeforeOk $before.snapshot_ok -AfterOk $after.snapshot_ok
    Assert-True $delta.snapshot_ok 'both snapshots succeeded'
    Assert-Equal ($delta.added_or_changed -join ',') '?? new.txt' 'reports the newly untracked file'
    Assert-Equal ($delta.removed -join ',') ' D restored.txt' 'reports the status entry that disappeared'
    Assert-Equal $delta.changelist_files.Count 0 'Git snapshots have no CL membership'
}

Invoke-Test 'Native probe stderr and nonzero exit fall back to none under Stop' {
    function p4 { & cmd.exe /d /c 'echo p4 fixture diagnostic 1>&2 & exit /b 7' }
    function git { & cmd.exe /d /c 'echo git fixture diagnostic 1>&2 & exit /b 9' }

    Assert-Equal (Detect-VcsKind -WorkDir $PSScriptRoot) 'none' 'failed probes do not abort detection'
    Assert-Equal $ErrorActionPreference 'Stop' 'caller preference survives detection'
}

Invoke-Test 'Failed VCS snapshots never produce additions or removals' {
    function p4 { & cmd.exe /d /c 'echo p4 snapshot diagnostic 1>&2 & exit /b 7' }
    function git {
        if ($snapshotFails) {
            & cmd.exe /d /c 'echo git snapshot diagnostic 1>&2 & exit /b 9'
        } else {
            $global:LASTEXITCODE = 0
            ' M existing.txt'
        }
    }

    $snapshotFails = $false
    $good = Get-VcsSnapshot -WorkDir $PSScriptRoot -VcsKind git
    $snapshotFails = $true
    $failedGit = Get-VcsSnapshot -WorkDir $PSScriptRoot -VcsKind git
    $failedP4 = Get-VcsSnapshot -WorkDir $PSScriptRoot -VcsKind p4
    Assert-True ($good.snapshot_ok -and (-not $failedGit.snapshot_ok) -and (-not $failedP4.snapshot_ok)) 'records probe success and failure'
    $failedBefore = Compare-VcsSnapshots git $failedGit.entries $good.entries -BeforeOk $false
    $failedAfter = Compare-VcsSnapshots git $good.entries $failedGit.entries -AfterOk $false
    Assert-True ((-not $failedBefore.before_ok) -and $failedBefore.after_ok) 'records before failure'
    Assert-True ($failedAfter.before_ok -and (-not $failedAfter.after_ok)) 'records after failure'
    foreach ($delta in @($failedBefore, $failedAfter)) {
        Assert-True (-not $delta.snapshot_ok) 'comparison is incomplete'
        Assert-Equal $delta.added_or_changed.Count 0 'failure cannot invent additions'
        Assert-Equal $delta.removed.Count 0 'failure cannot invent removals'
    }
}

Invoke-Test 'Detection prefers a nested Git root over the enclosing Perforce root' {
    $tempDir = New-TestDirectory
    try {
        function p4 {
            $global:LASTEXITCODE = 0
            "Client root: $tempDir"
        }
        function git {
            $global:LASTEXITCODE = 0
            'true'
        }
        $nested = (New-Item -ItemType Directory -Path (Join-Path $tempDir 'nested/source') -Force).FullName
        $gitMarker = Join-Path $tempDir 'nested/.git'
        $null = New-Item -ItemType Directory -Path $gitMarker
        Assert-Equal (Detect-VcsKind -WorkDir $nested) 'git' 'detects the Git marker in an ancestor'
        Assert-Equal (Detect-VcsKind -WorkDir $tempDir) 'p4' 'retains Perforce at the client root'
        Remove-Item -LiteralPath $gitMarker -Force
        Set-Content -LiteralPath $gitMarker -Value 'gitdir: ../example'
        Assert-Equal (Detect-VcsKind -WorkDir $nested) 'git' 'handles a Git worktree marker file'
        Remove-Item -LiteralPath $gitMarker -Force
        Set-Content -LiteralPath (Join-Path $tempDir '.git') -Value 'gitdir: ../example'
        Assert-Equal (Detect-VcsKind -WorkDir $nested) 'p4' 'marker at the client root does not shadow Perforce'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'Detection retains Perforce when a nested Git marker fails its worktree probe' {
    $tempDir = New-TestDirectory
    try {
        function p4 {
            $global:LASTEXITCODE = 0
            "Client root: $tempDir"
        }
        function git {
            $global:LASTEXITCODE = $gitExit
            $gitResult
        }
        $nested = (New-Item -ItemType Directory -Path (Join-Path $tempDir 'nested')).FullName
        Set-Content -LiteralPath (Join-Path $nested '.git') -Value 'gitdir: missing'
        $gitExit = 128
        $gitResult = 'true'
        Assert-Equal (Detect-VcsKind -WorkDir $nested) 'p4' 'Git stdout only counts if the probe succeeds'
        $gitExit = 0
        $gitResult = 'false'
        Assert-Equal (Detect-VcsKind -WorkDir $nested) 'p4' 'a successful probe must confirm a worktree'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'Trailing slash styles normalize in state keys and workspace bounds' {
    $workDir = [System.IO.Path]::GetTempPath().TrimEnd([char[]]@('\', '/'))
    $key = Get-CodexStateKey -WorkDir $workDir -Role review
    foreach ($separator in @('/', '\')) {
        Assert-Equal (Get-CodexStateKey -WorkDir ($workDir + $separator) -Role review) $key 'same state key'
        Assert-True (Test-PathIsWithinRoot -CandidatePath (Join-Path $workDir 'nested') -RootPath ($workDir + $separator)) 'path remains inside root'
        Assert-True (-not (Test-PathIsWithinRoot -CandidatePath ($workDir + '-sibling') -RootPath ($workDir + $separator))) 'sibling stays outside root'
    }
}

Invoke-Test 'Strict JSON preserves strings, case-sensitive keys, and collection shapes' {
    $schema = ConvertFrom-CodexJson -Text '{"type":"object"}'
    $value = ConvertFrom-CodexStructuredOutput -Schema $schema -Message '{"summary":"2026-11-25T10:00:00Z","Summary":"literal","list":[null,[],{},7],"empty":[],"notes":"line\n\u0061"}'
    Assert-True ($value['summary'] -is [string]) 'stores an ISO timestamp as a string before serialization'
    Assert-True ($value['summary'] -ceq '2026-11-25T10:00:00Z') 'preserves the timestamp text'
    Assert-True ($value['Summary'] -ceq 'literal') 'case-distinct keys remain separate'
    Assert-True ($value['empty'] -is [array] -and $value['empty'].Length -eq 0) 'keeps an empty array'
    Assert-True ($null -eq $value['list'][0]) 'keeps a null array element'
    Assert-True ($value['list'][1] -is [array]) 'keeps a nested array'
    Assert-True ($value['list'][2] -is [System.Collections.IDictionary]) 'keeps a nested object'
    Assert-Equal $value['list'][3] 7 'materializes numbers in free-form output'
    Assert-Equal $value['notes'] ("line" + [char]10 + "a") 'decodes JSON escapes'
}

$integerSchema = '{"type":"object","properties":{"count":{"type":"integer"}},"required":["count"],"additionalProperties":false}'
Invoke-Test 'Integer validation uses the exact JSON value before numeric rounding' {
    $schema = ConvertFrom-CodexJson -Text $integerSchema
    $integers = [ordered]@{ '1' = 1; '1.0' = 1; '1e0' = 1; '-2.0' = -2; '200e-2' = 2 }
    foreach ($token in $integers.Keys) {
        $value = ConvertFrom-CodexStructuredOutput -Schema $schema -Message ('{"count":' + $token + '}')
        Assert-Equal $value['count'] $integers[$token] "accepts integer $token"
    }
    foreach ($token in @('1.2', '1.000000000000000000000000000001', '201e-2', '1e999')) {
        $message = try {
            $null = ConvertFrom-CodexStructuredOutput -Schema $schema -Message ('{"count":' + $token + '}')
            ''
        } catch {
            $_.Exception.Message
        }
        $expected = if ($token -ceq '1e999') { 'finite' } else { 'integer' }
        Assert-True ($message.Contains($expected)) "rejects $token for $expected validation"
    }
}

Invoke-Test 'JSON bounds are exact and accepted numbers serialize without precision loss' {
    $schema = ConvertFrom-CodexJson -Text '{"type":"object","properties":{"confidence":{"type":"number","minimum":0,"maximum":1},"large":{"type":"integer"}}}' -IncludeNumberKind
    $cases = [ordered]@{
        '{"confidence":1.000000000000000000000000000001}' = 'schema maximum'
        '{"confidence":-0.000000000000000000000000000001}' = 'schema minimum'
        '{"confidence":0.100000000000000000000000000001}' = 'precision'
        '{"large":79228162514264337593543950336}' = 'precision'
    }
    foreach ($text in $cases.Keys) {
        $message = try {
            $null = ConvertFrom-CodexStructuredOutput -Message $text -Schema $schema
            ''
        } catch {
            $_.Exception.Message
        }
        Assert-True ($message.Contains($cases[$text])) "rejects $text with the specific bounds or precision error"
    }

    $value = ConvertFrom-CodexStructuredOutput -Message '{"confidence":1.2300e-26,"large":79228162514264337593543950335}' -Schema $schema
    $serialized = $value | ConvertTo-Json -Compress
    $roundTrip = ConvertFrom-CodexJson -Text $serialized
    $expected = [decimal]::Parse('123e-28', [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture)
    Assert-True ($roundTrip['confidence'] -eq $expected) 'exact fractional value survives serialization'
    Assert-True ($roundTrip['large'] -eq [decimal]::MaxValue) 'exact maximum decimal survives serialization'
}

Invoke-Test 'README and skill document unconditional session and turn evidence' {
    $docs = @(
        (Join-Path $PSScriptRoot '../../../README.md')
        (Join-Path $PSScriptRoot '../SKILL.md')
    )
    foreach ($path in $docs) {
        $body = Get-Content -Raw -LiteralPath $path
        Assert-True ($body.Contains('Every successful Codex run requires `turn.completed`.')) "$path requires turn completion"
        Assert-True ($body.Contains('Every resumed run requires a matching `observed_session_id` from `thread.started`.')) "$path requires an observed ID"
        Assert-True ($body.Contains('`-SessionId` and `-ResumeLast` require a verified session UUID.')) "$path requires UUIDs for both resume selectors"
        Assert-True ($body.Contains('a non-blank final message')) "$path requires non-blank output"
        Assert-True ($body -notmatch '(?i)resumed run (?:that emits|emits) events') "$path has no empty-stream exception"
    }
}

$dispatchFixtureScript = @'
param($Dispatch, $Schema, $Case, $SavedSessionId, $FreshSessionId)

$env:ANTIGRAVITY_CONVERSATION_ID = $null
$env:CODEX_ORCHESTRATOR_DATA_DIR = Join-Path $PSScriptRoot 'unused-data'
$env:CODEX_HOME = Join-Path $PSScriptRoot 'codex-home'
$fixtureUsageDir = Join-Path $PSScriptRoot 'usage'
$resumeUsage = $Case -eq 'resume-valid' -or $Case -like 'resume-usage-*'
$trackUsage = $resumeUsage -or $Case -in @('valid', 'malformed', 'native-failed', 'usage-blocked', 'usage-failed-turn',
    'usage-env', 'usage-relative', 'usage-throw')
$rollout = $null
if ($resumeUsage) {
    $sessionsDir = Join-Path $env:CODEX_HOME 'sessions'
    $null = [IO.Directory]::CreateDirectory($sessionsDir)
    $rollout = Join-Path $sessionsDir "rollout-$SavedSessionId.jsonl"
    $before = if ($Case -eq 'resume-valid') { 1576586 } else { 100 }
    [IO.File]::WriteAllLines($rollout, [string[]]@(
        '{"type":"turn_context","payload":{"turn_id":"prior","model":"gpt-6.2-sol"}}'
        ('{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":' + $before + '}}}}')
    ))
}

function p4 { $global:LASTEXITCODE = 1 }
function git { $global:LASTEXITCODE = 1 }
function codex {
    [System.IO.File]::AppendAllText((Join-Path $PSScriptRoot 'codex-invocations.log'), "called`n")
    if ($trackUsage -and $Case -ne 'usage-blocked') {
        $pendingDir = Join-Path $fixtureUsageDir 'usage-v1/fixture_1/receipts'
        if ([IO.Directory]::Exists($pendingDir)) {
            $pending = Get-ChildItem -LiteralPath $pendingDir -File | Get-Content -Raw
            [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'pre-launch-receipt.json'), $pending)
            [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'dispatcher-pid.txt'), [string]$PID)
        }
    }
    if ($Case -eq 'usage-throw') { throw 'fixture execution exception' }
    $lastMessage = $args[[Array]::IndexOf($args, '-o') + 1]
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'message.json')) {
        [System.IO.File]::Copy((Join-Path $PSScriptRoot 'message.json'), $lastMessage)
    }
    if ($Case -notin @('resume-missing', 'resume-empty')) {
        $thread = switch ($Case) {
            { $resumeUsage } { $args[2] }
            'resume-mismatch' { $FreshSessionId }
            'resume-uuid' {
                [System.IO.File]::WriteAllText((Join-Path $PSScriptRoot 'codex-selector.txt'), $args[2])
                $SavedSessionId
            }
            default { $FreshSessionId }
        }
        '{"type":"thread.started","thread_id":"' + $thread + '"}'
    }
    if ($resumeUsage) {
        $after = switch ($Case) {
            'resume-valid' { 2891970 }
            'resume-usage-late-prior' { 170 }
            'resume-usage-no-turn' { 120 }
            default { 500 }
        }
        if ($Case -eq 'resume-usage-late-prior') {
            [IO.File]::AppendAllText($rollout,
                '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":150}}}}' + "`n")
        }
        if ($Case -ne 'resume-usage-no-turn') {
            [IO.File]::AppendAllLines($rollout, [string[]]@(
                '{"type":"turn_context","payload":{"turn_id":"turn-2","model":"gpt-6.2-astra"}}'
                ('{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":' + $after + '}}}}')
            ))
        }
        '{"type":"turn.started"}'
        if ($Case -eq 'resume-usage-failed') {
            '{"type":"turn.failed","error":{"message":"resumed fixture failed"}}'
        } else {
            $stdoutTokens = if ($Case -eq 'resume-usage-mismatch') { 120 } else { $after }
            '{"type":"turn.completed","usage":{"input_tokens":' + $stdoutTokens + ',"cached_input_tokens":0,"output_tokens":0}}'
        }
    } elseif ($Case -eq 'usage-failed-turn') {
        '{"type":"turn.failed","turn_id":"turn-1","usage":{"input_tokens":1000,"output_tokens":200},"message":"failed fixture turn"}'
    } elseif ($trackUsage) {
        '{"type":"turn.completed","turn_id":"turn-1","usage":{"input_tokens":1000,"output_tokens":200}}'
    } elseif ($Case -notin @('resume-empty', 'incomplete-turn', 'quota-exhausted')) {
        '{"type":"turn.completed"}'
    }
    if ($Case -eq 'native-failed') {
        & cmd.exe /d /c 'echo codex fixture diagnostic 1>&2 & exit /b 7'
    } elseif ($Case -eq 'quota-exhausted') {
        '{"type":"turn.failed","error":{"type":"usage_limit_reached","message":"You\u2019ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Nov 27th, 2026 5:05 AM."}}'
        & cmd.exe /d /c 'echo You have hit your usage limit 1>&2 & exit /b 1'
    } elseif ($Case -eq 'resume-usage-failed') {
        $global:LASTEXITCODE = 1
    } else {
        $global:LASTEXITCODE = 0
    }
}

$options = @{
    WorkDir = $PSScriptRoot
    Mode = 'read-only'
    Role = 'review'
    Prompt = 'Review the fixture'
    OutDir = Join-Path $PSScriptRoot 'out'
    StateFile = Join-Path $PSScriptRoot 'state.json'
}
if ($Schema) { $options.OutputSchema = $Schema }
if ($trackUsage -or $Case -eq 'usage-dry') {
    $options.UsageDataDir = $fixtureUsageDir
    if ($Case -eq 'usage-env') {
        $env:ANTIGRAVITY_CONVERSATION_ID = 'fixture:1'
    } else {
        $options.ConversationId = 'fixture:1'
    }
    if ($Case -eq 'usage-blocked') {
        [IO.File]::WriteAllText($fixtureUsageDir, 'file where a directory would be needed')
    }
    if ($Case -eq 'usage-dry') { $options.DryRun = $true }
    if ($Case -eq 'usage-relative') {
        $options.Remove('UsageDataDir')
        $env:CODEX_ORCHESTRATOR_DATA_DIR = 'relative-usage'
        Set-Location -LiteralPath $PSScriptRoot
    }
}
if ($resumeUsage -or $Case -in @('resume-missing', 'resume-empty') -or $Case -like 'invalid-saved-*') {
    $options.ResumeLast = $true
} elseif ($Case -eq 'resume-mismatch') {
    $options.SessionId = $SavedSessionId
} elseif ($Case -eq 'resume-uuid') {
    $options.SessionId = '{' + $SavedSessionId.ToUpperInvariant() + '}'
} elseif ($Case -like 'invalid-explicit-*') {
    $options.SessionId = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'selector.txt'))
}
try {
    & $Dispatch @options
    exit $LASTEXITCODE
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    [Console]::Error.WriteLine($_.ScriptStackTrace)
    exit 1
}
'@

$validReview = '{"standards_verdict":"GREEN","spec_verdict":"GREEN","summary":"Observed check passed","findings":[{"axis":"Standards","severity":"INFO","title":"Finding","anchor":"file: symbol","evidence_chain":{"artifact_revision":"rev","trigger_or_contract":"","failure_path":"","consequence":""},"confidence":0.5,"recommendation":"Retest"}],"docs_alignment":{"status":"not-applicable","notes":""},"next_steps":["Verify"]}'
$timestamp = '2026-11-25T10:00:00Z'
$savedSessionId = '123e4567-e89b-12d3-a456-426614174000'
$freshSessionId = 'f7af1a21-c237-429a-a6bb-de9319575501'
$dispatchCases = @(
    @{ Name = 'valid'; Message = $validReview; Exit = 0; Session = $freshSessionId }
    @{ Name = 'native-failed'; Message = $validReview; Exit = 7; Session = '' }
    @{ Name = 'stale-artifacts'; Exit = 1; Error = 'final message is empty'; Session = '' }
    @{ Name = 'array-root'; Message = "[$validReview]"; Exit = 1; Error = 'JSON object'; Session = '' }
    @{ Name = 'malformed'; Message = 'definitely not JSON'; Exit = 1; Error = 'JSON'; Session = '' }
    @{ Name = 'trailing-comma'; Message = $validReview.Insert($validReview.Length - 1, ','); Exit = 1; Error = 'invalid JSON syntax'; Session = '' }
    @{ Name = 'duplicate-root-key'; Message = $validReview.Replace('"standards_verdict":"GREEN"', '"standards_verdict":"BLOCKING","standards_verdict":"GREEN"'); Exit = 1; Error = 'duplicate'; Session = '' }
    @{ Name = 'duplicate-nested-key'; Message = $validReview.Replace('"notes":""', '"notes":"earlier","\u006eotes":""'); Exit = 1; Error = 'duplicate'; Session = '' }
    @{ Name = 'timestamp-string'; Message = $validReview.Replace('Observed check passed', $timestamp); ExpectedSummary = $timestamp; Exit = 0; Session = $freshSessionId }
    @{ Name = 'missing-required'; Message = $validReview.Replace('"summary":"Observed check passed",', ''); Exit = 1; Error = 'summary'; Session = '' }
    @{ Name = 'blank-summary'; Message = $validReview.Replace('"Observed check passed"', '"   "'); Exit = 1; Error = 'summary'; Session = '' }
    @{ Name = 'empty-title'; Message = $validReview.Replace('"Finding"', '""'); Exit = 1; Error = 'title'; Session = '' }
    @{ Name = 'empty-anchor'; Message = $validReview.Replace('"file: symbol"', '""'); Exit = 1; Error = 'anchor'; Session = '' }
    @{ Name = 'empty-recommendation'; Message = $validReview.Replace('"Retest"', '""'); Exit = 1; Error = 'recommendation'; Session = '' }
    @{ Name = 'empty-next-step'; Message = $validReview.Replace('"Verify"', '""'); Exit = 1; Error = 'next_steps[0]'; Session = '' }
    @{ Name = 'resume-valid'; Message = $validReview; Exit = 0; Session = $savedSessionId }
    @{ Name = 'resume-usage-match'; Message = $validReview; Exit = 0; Session = $savedSessionId; Coverage = 'complete'; Delta = 400 }
    @{ Name = 'resume-usage-mismatch'; Message = $validReview; Exit = 0; Session = $savedSessionId; Coverage = 'partial'; Delta = 0 }
    @{ Name = 'resume-usage-failed'; Message = $validReview; Exit = 1; Session = $savedSessionId; Coverage = 'partial'; Delta = 0; Error = 'resumed fixture failed' }
    @{ Name = 'resume-usage-late-prior'; Message = $validReview; Exit = 0; Session = $savedSessionId; Coverage = 'partial'; Delta = 0 }
    @{ Name = 'resume-usage-no-turn'; Message = $validReview; Exit = 0; Session = $savedSessionId; Coverage = 'partial'; Delta = 0 }
    @{ Name = 'resume-mismatch'; Message = $validReview; Exit = 1; Error = $freshSessionId; Session = $savedSessionId }
    @{ Name = 'resume-missing'; Message = $validReview; Exit = 1; Error = 'thread.started'; Session = $savedSessionId }
    @{ Name = 'resume-empty'; Message = $validReview; Exit = 1; Error = 'thread.started'; Session = $savedSessionId }
    @{ Name = 'incomplete-turn'; Message = $validReview; Exit = 1; Error = 'turn.completed'; Session = $savedSessionId }
    @{ Name = 'resume-uuid'; Message = $validReview; Exit = 0; Session = $savedSessionId }
    @{ Name = 'invalid-explicit-flag'; Selector = '--last'; Exit = 1 }
    @{ Name = 'invalid-explicit-name'; Selector = 'Review A'; Exit = 1 }
    @{ Name = 'invalid-saved-flag'; Selector = '--last'; Exit = 1 }
    @{ Name = 'invalid-saved-name'; Selector = 'Review A'; Exit = 1 }
    @{ Name = 'markdown-missing'; Markdown = $true; Seed = $savedSessionId; Exit = 1; Error = 'final message is empty'; Session = $savedSessionId }
    @{ Name = 'markdown-empty'; Markdown = $true; Seed = $savedSessionId; Message = ''; Exit = 1; Error = 'final message is empty'; Session = $savedSessionId }
    @{ Name = 'markdown-blank'; Markdown = $true; Seed = $savedSessionId; Message = " `t`n"; Exit = 1; Error = 'final message is empty'; Session = $savedSessionId }
    @{ Name = 'integer-decimal'; Schema = $integerSchema; Message = '{"count":1.0}'; ExpectedCount = 1; Exit = 0; Session = $freshSessionId }
    @{ Name = 'integer-fraction'; Schema = $integerSchema; Message = '{"count":1.2}'; Exit = 1; Error = 'integer'; Session = '' }
    @{ Name = 'confidence-over-maximum'; Message = $validReview.Replace('0.5', '1.000000000000000000000000000001'); Exit = 1; Error = 'schema maximum'; Session = '' }
    @{ Name = 'confidence-under-minimum'; Message = $validReview.Replace('0.5', '-0.000000000000000000000000000001'); Exit = 1; Error = 'schema minimum'; Session = '' }
    @{ Name = 'integer-precision-loss'; Schema = $integerSchema; Message = '{"count":79228162514264337593543950336}'; Exit = 1; Error = 'precision'; Session = '' }
    @{ Name = 'quota-exhausted'; Exit = 1; Error = 'usage limit'; Session = '' }
    @{ Name = 'usage-blocked'; Message = $validReview; Exit = 0; Session = $freshSessionId }
    @{ Name = 'usage-env'; Message = $validReview; Exit = 0; Session = $freshSessionId }
    @{ Name = 'usage-dry'; Exit = 0 }
    @{ Name = 'usage-failed-turn'; Message = $validReview; Exit = 1; Error = 'failed fixture turn'; Session = '' }
    @{ Name = 'usage-relative'; Message = $validReview; Exit = 0; Session = $freshSessionId }
    @{ Name = 'usage-throw'; Exit = 1 }
)

foreach ($case in $dispatchCases) {
    Invoke-Test "Dispatch fixture: $($case.Name)" {
        $tempDir = New-TestDirectory
        try {
            $runner = Join-Path $tempDir 'run-fixture.ps1'
            Set-Content -Encoding utf8 -LiteralPath $runner -Value $dispatchFixtureScript
            $fixtureSchemaPath = $schemaPath
            if ($case['Markdown']) {
                $fixtureSchemaPath = ''
            } elseif ($case['Schema']) {
                $fixtureSchemaPath = Join-Path $tempDir 'custom.schema.json'
                [System.IO.File]::WriteAllText($fixtureSchemaPath, $case['Schema'])
            }
            if ($case.ContainsKey('Message')) {
                [System.IO.File]::WriteAllText((Join-Path $tempDir 'message.json'), $case.Message)
            }
            $outDir = Join-Path $tempDir 'out'
            if ($case.Name -eq 'stale-artifacts') {
                $null = New-Item -ItemType Directory -Path $outDir
                [System.IO.File]::WriteAllText((Join-Path $outDir 'last-message.md'), $validReview)
            }
            $stateFile = Join-Path $tempDir 'state.json'
            $key = Get-CodexStateKey -WorkDir $tempDir -Role review
            $originalState = ''
            $seed = $case['Seed']
            if ($case.Name -like 'invalid-saved-*') {
                $seed = $case.Selector
            } elseif ($case.Name -like 'invalid-explicit-*') {
                [System.IO.File]::WriteAllText((Join-Path $tempDir 'selector.txt'), $case.Selector)
            } elseif ($case.Name -like 'resume-*' -or $case.Name -eq 'incomplete-turn') {
                $seed = $case.Session
            }
            if ($seed) {
                Write-CodexLastSession -StateFile $stateFile -Key $key -SessionId $seed -Mode read-only -WorkDir $tempDir
                $originalState = [System.IO.File]::ReadAllText($stateFile)
            }
            $testShell = (Get-Process -Id $PID).Path
            $shellOptions = @('-NoProfile')
            if ($PSVersionTable.PSEdition -eq 'Desktop') { $shellOptions += @('-ExecutionPolicy', 'Bypass') }
            $runnerArgs = @('-File', $runner, '-Dispatch', $scriptPath, '-Case', $case.Name, '-SavedSessionId', $savedSessionId, '-FreshSessionId', $freshSessionId)
            if ($fixtureSchemaPath) { $runnerArgs += @('-Schema', $fixtureSchemaPath) }
            if ($case.Name -like 'invalid-*') {
                # Capture native stderr without making it a terminating error on 5.1.
                $ErrorActionPreference = 'Continue'
                $stderr = Join-Path $tempDir 'preflight.stderr'
                $raw = & $testShell @shellOptions @runnerArgs 2> $stderr
                Assert-Equal $LASTEXITCODE 1 'rejects the invalid selector during preflight'
                $diagnostic = Get-Content -Raw -LiteralPath $stderr
                $source = if ($case.Name -like 'invalid-saved-*') { '-ResumeLast' } else { '-SessionId' }
                Assert-True ($diagnostic -match 'UUID' -and $diagnostic.Contains($source)) 'stderr identifies the selector and UUID requirement'
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $tempDir 'codex-invocations.log'))) 'the Codex stub recorded zero invocations'
                Assert-True (-not (Test-Path -LiteralPath $outDir)) 'preflight exits before creating dispatch artifacts'
                if ($originalState) {
                    Assert-Equal ([System.IO.File]::ReadAllText($stateFile)) $originalState 'invalid saved selector remains untouched'
                }
                return
            }

            $diagnosticsPath = Join-Path $tempDir 'dispatcher.stderr'
            $previousEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $raw = & $testShell @shellOptions @runnerArgs 2> $diagnosticsPath
                $dispatchExit = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $previousEap
            }
            if ($dispatchExit -ne $case.Exit) {
                $diagnostics = Get-Content -Raw -LiteralPath $diagnosticsPath
                throw "Expected dispatch exit $($case.Exit), got $dispatchExit. Stderr: $diagnostics Stdout: $($raw -join ' ')"
            }
            $usageDir = Join-Path $tempDir 'usage'
            if ($case.Name -eq 'usage-throw') {
                $diagnostics = Get-Content -Raw -LiteralPath $diagnosticsPath
                Assert-True ($diagnostics -match 'fixture execution exception') 'preserves execution error'
                Assert-True (-not ($raw -join ' ')) 'unexpected exception still emits no dispatch summary'
                $receiptPath = Get-ChildItem -File -LiteralPath (Join-Path $usageDir 'usage-v1/fixture_1/receipts')
                $receipt = Get-Content -Raw -LiteralPath $receiptPath.FullName | ConvertFrom-Json
                Assert-Equal $receipt.status 'failed' 'execution exception finalizes the pending receipt'
                Assert-Equal $receipt.coverage 'partial' 'execution exception records partial coverage'
                Assert-Equal $receipt.delta.input_tokens 0 'execution exception carries no tokens'
                return
            }
            $summary = ConvertFrom-CodexJson -Text ($raw -join "`n")
            if ($case.Name -eq 'usage-dry') {
                Assert-True $summary.dry_run 'dry run summary'
                Assert-True (-not (Test-Path -LiteralPath $usageDir)) 'dry run writes no usage'
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $tempDir 'codex-invocations.log'))) 'does not invoke Codex'
                return
            }
            Assert-Equal $summary.ok ($case.Exit -eq 0) 'records dispatch status'
            Assert-Equal $summary.resumed_from_last ($case.Name -in @('resume-valid', 'resume-missing', 'resume-empty') -or
                $case.Name -like 'resume-usage-*') 'records automatic resume'
            Assert-Equal $summary.output_schema $fixtureSchemaPath 'records the schema used'
            Assert-Equal $summary.role 'review' 'records the review role'
            Assert-Equal $summary.state_key $key 'records the session key'
            Assert-Equal $summary.vcs_kind 'none' 'supports dispatch without a VCS'
            Assert-True (Test-Path -LiteralPath $summary.artifacts.summary -PathType Leaf) 'writes summary.json'
            if ($case.Exit -eq 0) {
                if ($case.ContainsKey('ExpectedCount')) {
                    Assert-Equal $summary.structured_output['count'] $case.ExpectedCount 'parses the integer value'
                } else {
                    $expected = if ($case['ExpectedSummary']) { $case.ExpectedSummary } else { 'Observed check passed' }
                    Assert-True ($summary.structured_output.summary -is [string]) 'keeps the summary as a string'
                    Assert-Equal $summary.structured_output.summary $expected 'parses the final message'
                }
                Assert-Equal $summary.observed_session_id $case.Session 'reports the verified session ID'
            } else {
                Assert-True ($null -eq $summary.structured_output) 'failed results carry no parsed verdict'
                if ($case['Error']) {
                    Assert-True (($summary.errors -join ' ').Contains($case['Error'])) 'reports the cause in errors'
                }
                if ($originalState) {
                    Assert-Equal ([System.IO.File]::ReadAllText($stateFile)) $originalState 'failed resume leaves the state file unchanged'
                }
            }
            if ($case.ContainsKey('Coverage') -or
                $case.Name -in @('valid', 'malformed', 'native-failed', 'resume-valid', 'usage-env', 'usage-failed-turn')) {
                $pending = Get-Content -Raw -LiteralPath (Join-Path $tempDir 'pre-launch-receipt.json') | ConvertFrom-Json
                Assert-Equal $pending.status 'pending' 'receipt exists before Codex starts'
                $receipts = @(Get-ChildItem -File -LiteralPath (Join-Path $usageDir 'usage-v1/fixture_1/receipts'))
                Assert-Equal $receipts.Count 1 'one finalized receipt'
                $receipt = Get-Content -Raw -LiteralPath $receipts[0].FullName | ConvertFrom-Json
                $status = if ($case.Exit -eq 0) { 'completed' } else { 'failed' }
                Assert-Equal $receipt.status $status 'usage receipt follows dispatch result'
                $coverage = if ($case.ContainsKey('Coverage')) { $case.Coverage } else { 'complete' }
                Assert-Equal $receipt.coverage $coverage 'usage requires verified evidence even when dispatch succeeds'
                if ($case.Name -eq 'valid') {
                    Assert-True ($null -ne $pending.PSObject.Properties['pid']) 'pending receipt has the dispatcher PID'
                    Assert-Equal $pending.pid ([int](Get-Content -Raw -LiteralPath (Join-Path $tempDir 'dispatcher-pid.txt'))) 'pending receipt identifies its owning process'
                    Assert-Equal $pending.out_dir $summary.out_dir 'pending receipt identifies its output directory'
                }
                Assert-Equal $receipt.conversation_id 'fixture:1' 'original conversation ID'
                if ($case.ContainsKey('Delta')) {
                    Assert-Equal $receipt.delta.input_tokens $case.Delta 'resume credits only the verified delta'
                    Assert-Equal $receipt.delta.output_tokens 0 'resume carries no unobserved output tokens'
                    if ($receipt.coverage -eq 'complete') {
                        Assert-Equal $receipt.turn_id 'turn-2' 'complete resume has a verified turn ID'
                    }
                } elseif ($case.Name -eq 'resume-valid') {
                    Assert-Equal $receipt.delta.input_tokens 1315384 'subtracts pre-launch baseline'
                    Assert-Equal $receipt.model 'gpt-6.2-astra' 'post-launch rollout model'
                    Assert-Equal $receipt.turn_id 'turn-2' 'observed resumed turn'
                } else {
                    Assert-Equal $receipt.delta.input_tokens 1000 'measured input'
                    Assert-Equal $receipt.delta.output_tokens 200 'measured output'
                    Assert-Equal $receipt.turn_id 'turn-1' 'observed event turn'
                }
            } elseif ($case.Name -eq 'usage-blocked') {
                $diagnostics = Get-Content -Raw -LiteralPath $diagnosticsPath
                Assert-True ($diagnostics -match 'Warning: Could not .*usage') 'usage write failure goes to stderr'
            } elseif ($case.Name -eq 'usage-relative') {
                $diagnostics = Get-Content -Raw -LiteralPath $diagnosticsPath
                Assert-True (($diagnostics -replace '\s+', ' ') -match "Warning: .*must be absolute paths: 'relative-usage'") `
                    "relative path warning, stderr was: $diagnostics"
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $tempDir 'relative-usage'))) 'relative override creates no data'
            } else {
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $tempDir 'unused-data'))) 'no conversation ID skips receipt tracking'
            }
            switch ($case.Name) {
                'resume-uuid' {
                    Assert-True ([System.IO.File]::ReadAllText((Join-Path $tempDir 'codex-selector.txt')) -ceq $savedSessionId) 'passes canonical lowercase D format to Codex'
                }
                'resume-empty' {
                    Assert-True (($summary.errors -join ' ').Contains('turn.completed')) 'empty stream also lacks turn completion'
                }
                'stale-artifacts' {
                    Assert-Equal $summary.last_message_preview '' 'does not return the old GREEN verdict'
                    Assert-True (-not (Test-Path -LiteralPath $summary.artifacts.last_message)) 'the stub left no message for this run'
                    Assert-Equal (Get-Content -Raw -LiteralPath (Join-Path $outDir 'last-message.md')) $validReview 'preserves the earlier run'
                }
                'malformed' {
                    Assert-Equal (Get-Content -Raw -LiteralPath $summary.artifacts.last_message) $case.Message 'retains raw output'
                    Assert-True (-not (Test-Path -LiteralPath $stateFile)) 'does not create state'
                }
                'native-failed' {
                    Assert-Equal $summary.exit_code 7 'records native exit code'
                    Assert-Equal $summary.failure_kind 'dispatch_failed' 'classifies generic native failure'
                    Assert-True (-not $summary.quota_exhausted) 'generic failure is not quota_exhausted'
                    Assert-Equal $summary.quota_resets_at '' 'generic failure has empty quota_resets_at'
                    Assert-True ($summary.completed_at -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$') 'records ISO-8601 completed_at'
                    Assert-True ((Get-Content -Raw -LiteralPath $summary.artifacts.stderr).Contains('codex fixture diagnostic')) 'captures native stderr'
                }
                'quota-exhausted' {
                    Assert-Equal $summary.exit_code 1 'records quota exit code'
                    Assert-Equal $summary.failure_kind 'quota_exhausted' 'classifies quota_exhausted'
                    Assert-True $summary.quota_exhausted 'sets quota_exhausted true'
                    Assert-True ($summary.quota_detail.Contains('usage limit')) 'captures quota_detail'
                    Assert-True ($summary.quota_resets_at -match '^2026-11-27T05:05:00[+-]\d{2}:\d{2}$') 'parses quota_resets_at into ISO-8601 timestamp'
                    Assert-True ($summary.completed_at -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$') 'records ISO-8601 completed_at on quota failure'
                    Assert-True (-not (Test-Path -LiteralPath $stateFile)) 'does not save state on quota failure'
                }
            }
            Assert-True ((Read-CodexLastSession -StateFile $stateFile -Key $key) -ceq $case.Session) 'only verified sessions update state with the observed ID'
        } finally {
            Remove-TestDirectory -Path $tempDir
        }
    }
}

Invoke-Test 'CLI rejects explicitly empty -SessionId alone and with -ResumeLast during preflight' {
    $tempDir = New-TestDirectory
    try {
        $outDir = Join-Path $tempDir 'out'
        $stateFile = Join-Path $tempDir 'state.json'
        $workDir = Join-Path $tempDir 'work'
        New-Item -ItemType Directory -Path $workDir | Out-Null
        Write-CodexLastSession -StateFile $stateFile -Key (Get-CodexStateKey -WorkDir $workDir -Role 'review' -Changelist '') `
            -SessionId '123e4567-e89b-12d3-a456-426614174000' -Mode 'read-only' -WorkDir $workDir -Changelist ''

        $testShell = (Get-Process -Id $PID).Path
        $shellOptions = @('-NoProfile')
        if ($PSVersionTable.PSEdition -eq 'Desktop') { $shellOptions += @('-ExecutionPolicy', 'Bypass') }

        $stderrAlone = Join-Path $tempDir 'alone.stderr'
        $stderrConflict = Join-Path $tempDir 'conflict.stderr'
        $runnerCmd1 = "& '$($scriptPath.Replace('''', ''''''))' -WorkDir '$($workDir.Replace('''', ''''''))' -Mode 'read-only' -Prompt 'probe' -OutDir '$($outDir.Replace('''', ''''''))' -DryRun -SessionId ''"
        $runnerCmd2 = "& '$($scriptPath.Replace('''', ''''''))' -WorkDir '$($workDir.Replace('''', ''''''))' -Mode 'read-only' -Prompt 'probe' -OutDir '$($outDir.Replace('''', ''''''))' -StateFile '$($stateFile.Replace('''', ''''''))' -DryRun -SessionId `$null -ResumeLast"
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $null = & $testShell @shellOptions -Command $runnerCmd1 2> $stderrAlone
            $aloneExit = $LASTEXITCODE
            $null = & $testShell @shellOptions -Command $runnerCmd2 2> $stderrConflict
            $conflictExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap
        }

        Assert-Equal $aloneExit 1 'explicit empty -SessionId exits with code 1'
        $aloneText = Get-Content -Raw -LiteralPath $stderrAlone
        Assert-True ($aloneText -match '-SessionId' -and $aloneText -match 'UUID') 'explicit empty -SessionId reports UUID requirement'
        Assert-Equal $conflictExit 1 'explicit empty -SessionId with -ResumeLast exits with code 1'
        $conflictText = Get-Content -Raw -LiteralPath $stderrConflict
        Assert-True ($conflictText -match 'either -SessionId or -ResumeLast') 'explicit empty -SessionId with -ResumeLast reports conflict'
        Assert-True (-not (Test-Path -LiteralPath $outDir)) 'preflight exits before creating artifact directory'
    } finally {
        Remove-TestDirectory -Path $tempDir
    }
}

Invoke-Test 'Enum validation requires matching JSON types (rejects string "False" against boolean false)' {
    $enumSchema = ConvertFrom-CodexJson -IncludeNumberKind -Text '{"type":"object","additionalProperties":false,"required":["flag"],"properties":{"flag":{"enum":[false]}}}'
    $parsedBool = ConvertFrom-CodexStructuredOutput -Message '{"flag":false}' -Schema $enumSchema
    Assert-True ($parsedBool['flag'] -is [bool] -and $parsedBool['flag'] -eq $false) 'accepts matching boolean enum value'

    $threw = $false
    try {
        $null = ConvertFrom-CodexStructuredOutput -Message '{"flag":"False"}' -Schema $enumSchema
    } catch {
        $threw = $_.Exception.Message -match 'allowed values'
    }
    Assert-True $threw 'rejects string "False" against boolean false enum'
}

Invoke-Test 'Get-CodexFailureClassification distinguishes quota exhaustion from other failures and ignores successful runs' {
    $fixedRef = [DateTimeOffset]::Parse('2026-11-26T18:05:28+08:00', [System.Globalization.CultureInfo]::InvariantCulture)

    $okWithNoise = Get-CodexFailureClassification -Ok $true -ExitCode 0 -TurnFailed $false -StderrText "You've hit your usage limit. Try again in 3 hours." -ReferenceTime $fixedRef
    Assert-Equal $okWithNoise.failure_kind '' 'successful run has empty failure_kind'
    Assert-True (-not $okWithNoise.quota_exhausted) 'successful run ignores stderr noise'
    Assert-Equal $okWithNoise.quota_resets_at '' 'successful run leaves quota_resets_at empty'

    $byCode = Get-CodexFailureClassification -Ok $false -ExitCode 1 -TurnFailed $true -ErrorCodes @('usage_limit_reached') -ReferenceTime $fixedRef
    Assert-Equal $byCode.failure_kind 'quota_exhausted' 'detects usage_limit_reached code'
    Assert-True $byCode.quota_exhausted 'sets quota_exhausted from code'
    Assert-Equal $byCode.quota_detail 'usage_limit_reached' 'falls back to code when no text message'
    Assert-Equal $byCode.quota_resets_at '' 'bare error code leaves quota_resets_at empty'

    $byErrorMsg = Get-CodexFailureClassification -Ok $false -ExitCode 1 -TurnFailed $true -Errors @("You've hit your usage limit. Try again in 3 hours.") -ReferenceTime $fixedRef
    Assert-Equal $byErrorMsg.failure_kind 'quota_exhausted' 'detects usage limit error text'
    Assert-True $byErrorMsg.quota_detail.Contains('Try again in 3 hours') 'preserves quota detail message'
    Assert-Equal $byErrorMsg.quota_resets_at '2026-11-26T21:05:28+08:00' 'computes quota_resets_at from relative duration'

    $byStderr = Get-CodexFailureClassification -Ok $false -ExitCode 1 -TurnFailed $false -StderrText "Error: insufficient_quota - exceeded your current quota" -ReferenceTime $fixedRef
    Assert-Equal $byStderr.failure_kind 'quota_exhausted' 'detects insufficient_quota in stderr'

    $authFail = Get-CodexFailureClassification -Ok $false -ExitCode 1 -TurnFailed $true -Errors @('Authentication failed (401)') -ReferenceTime $fixedRef
    Assert-Equal $authFail.failure_kind 'dispatch_failed' 'non-quota error stays dispatch_failed'
    Assert-True (-not $authFail.quota_exhausted) 'non-quota error does not set quota_exhausted'
    Assert-Equal $authFail.quota_resets_at '' 'non-quota failure leaves quota_resets_at empty'

    $valFail = Get-CodexFailureClassification -Ok $false -ExitCode 0 -TurnFailed $false -Errors @('Output schema validation failed.') -ReferenceTime $fixedRef
    Assert-Equal $valFail.failure_kind 'validation_failed' 'exit 0 validation error is validation_failed'
    Assert-True (-not $valFail.quota_exhausted) 'validation error does not set quota_exhausted'
}

Invoke-Test 'Resolve-CodexQuotaResetAt parses observed Codex formats, rollovers, and rejects invalid inputs' {
    $refNov = [DateTimeOffset]::Parse('2026-11-26T18:05:28+08:00', [System.Globalization.CultureInfo]::InvariantCulture)
    $realCodexMsg = "You" + [char]0x2019 + "ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Nov 27th, 2026 5:05 AM."
    Assert-Equal (Resolve-CodexQuotaResetAt -Detail $realCodexMsg -ReferenceTime $refNov) '2026-11-27T05:05:00+08:00' 'parses live Codex ordinal date with curly apostrophe'

    $refDec = [DateTimeOffset]::Parse('2026-12-31T22:00:00+08:00', [System.Globalization.CultureInfo]::InvariantCulture)
    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Try again at Jan 1st, 5:05 AM.' -ReferenceTime $refDec) '2027-01-01T05:05:00+08:00' 'rolls year-less month+day across Dec 31 to Jan 1'

    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Try again at 11:30 PM.' -ReferenceTime $refNov) '2026-11-26T23:30:00+08:00' 'keeps future time-only reset on same day'
    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Try again at 5:05 AM.' -ReferenceTime $refNov) '2026-11-27T05:05:00+08:00' 'rolls past time-only reset to next day'

    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Try again in 3 hours.' -ReferenceTime $refNov) '2026-11-26T21:05:28+08:00' 'parses hours duration'
    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Try again in 2h 15m.' -ReferenceTime $refNov) '2026-11-26T20:20:28+08:00' 'parses compact 2h 15m duration'
    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Resets in 1 day 2 hours 30 minutes.' -ReferenceTime $refNov) '2026-11-27T20:35:28+08:00' 'parses multi-unit day+hour+minute duration'

    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Resets at 2026-11-27T00:00:00Z' -ReferenceTime $refNov) '2026-11-27T08:00:00+08:00' 'converts explicit UTC ISO-8601 reset to reference offset'

    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'usage_limit_reached' -ReferenceTime $refNov) '' 'returns empty string for bare error code'
    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Try again at Feb 30th, 2026 5:05 AM.' -ReferenceTime $refNov) '' 'rejects invalid calendar date cleanly'
    Assert-Equal (Resolve-CodexQuotaResetAt -Detail 'Try again at 13:00 PM.' -ReferenceTime $refNov) '' 'rejects invalid 12-hour AM/PM time cleanly'
    Assert-Equal (Resolve-CodexQuotaResetAt -Detail '' -ReferenceTime $refNov) '' 'returns empty string for empty detail'
}

Write-Host ""
Write-Host "Summary: $script:Passed / $script:Total passed, $script:Failed failed."
if ($script:Failed -gt 0) {
    exit 1
}
exit 0
