Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = $utf8
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8
$deliveryStarted = $false
try {
    $rawInput = [Console]::In.ReadToEnd().TrimStart([char[]]@([char]0xFEFF))
    if ($rawInput -notmatch '^\s*\{') { throw 'Expected a hook context object.' }
    $payload = ConvertFrom-Json -InputObject $rawInput
    . (Join-Path $PSScriptRoot 'session-usage.ps1')
    $null = Invoke-SessionUsageHook -Payload $payload -EmitCallback {
        param($response)
        $json = ConvertTo-Json -InputObject $response -Depth 8 -Compress
        $script:deliveryStarted = $true
        [Console]::Out.WriteLine($json)
        [Console]::Out.Flush()
    }
} catch {
    # Keep the hook silent on errors. If delivery already started, avoid writing a second object.
}
if (-not $deliveryStarted) {
    try {
        [Console]::Out.WriteLine('{}')
        [Console]::Out.Flush()
    } catch {
        # A closed stdout stream cannot receive a fallback object.
    }
}
exit 0
