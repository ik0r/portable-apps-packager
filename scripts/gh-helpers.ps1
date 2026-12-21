# Native CLI helpers with GitHub Actions-safe error handling.
# Requires PowerShell 5.1+
#
# Native commands (gh, git) write to stderr even for EXPECTED non-zero exits.
# Under $ErrorActionPreference='Stop' that stderr becomes a terminating
# ErrorRecord, and `2>$null` cannot suppress PowerShell's ErrorRecord. The
# GitHub Actions `shell: powershell` wrapper adds another trap: it appends
# `if (Test-Path variable:\LASTEXITCODE) { exit $LASTEXITCODE }`, so a handled
# non-zero native exit still fails the step unless the step ends with exit 0.
#
# Invoke-GhNative relaxes EAP around the call, routes stderr into the output
# stream (so it cannot become an ErrorRecord), and returns the real process
# exit code. Callers decide what each code means and end their step with an
# explicit exit code.

function Invoke-GhNative {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        # Echo gh's own output (progress/created URL) to the host; output never
        # flows into the return value, so the return value is always just the
        # exit code.
        [switch]$ShowOutput
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $failed = $false
    try {
        if ($ShowOutput) {
            & gh @Arguments 2>&1 | ForEach-Object { Write-Host $_ }
        } else {
            & gh @Arguments 2>&1 | Out-Null
        }
    } catch {
        # Defensive: a native stderr line can still surface as a terminating
        # error in some hosts. Do NOT fall through to $LASTEXITCODE here: a
        # previous native call may have left 0, which would make a failed
        # `gh` launch look like "release exists".
        $failed = $true
    }
    $code = if ($failed) { 1 } else { $LASTEXITCODE }
    $ErrorActionPreference = $prev
    return $code
}
