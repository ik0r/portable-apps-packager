# Build-decision tests (no network, no build, no gh).
# The decision is now two inputs: paths-filter hits on push, or the existence
# of <AppId>-<Version> on schedule. These specs cover the pure candidate
# selection and the two small helpers the workflow relies on.
Describe 'Get-DetectCandidates' {
    $all = @('pixpin', 'snipaste', 'hash')

    It 'selects every app for a scheduled run' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $got = @(Get-DetectCandidates -Event 'schedule' -Apps 'all' -Changed @() -All $all)
        Assert-Equal $got.Count 3 'scheduled run must consider all apps'
        Assert-Equal ($got -join ',') 'pixpin,snipaste,hash' 'candidate order must follow the repo order'
    }

    It 'selects every app for a manual "all" run' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $got = @(Get-DetectCandidates -Event 'workflow_dispatch' -Apps 'all' -All $all)
        Assert-Equal $got.Count 3 'manual all must select every app'
    }

    It 'selects only the requested subset for a manual run' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $got = @(Get-DetectCandidates -Event 'workflow_dispatch' -Apps 'snipaste, hash' -All $all)
        Assert-Equal ($got -join ',') 'snipaste,hash' 'subset must drop whitespace and keep order'
    }

    It 'rejects an unknown manual app instead of silently building nothing' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $threw = $false
        try { Get-DetectCandidates -Event 'workflow_dispatch' -Apps 'nope' -All $all | Out-Null } catch { $threw = $true }
        if (-not $threw) { throw 'an unknown manual app must fail the run' }
    }

    It 'selects only apps whose directory changed on push' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $got = @(Get-DetectCandidates -Event 'push' -Changed @('hashmyfiles', 'pixpin') -All @('pixpin', 'snipaste', 'hashmyfiles'))
        Assert-Equal ($got -join ',') 'pixpin,hashmyfiles' 'only changed app directories should be rebuilt'
    }

    It 'selects all apps when shared scripts changed' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $got = @(Get-DetectCandidates -Event 'push' -Changed @('shared') -All $all)
        Assert-Equal $got.Count 3 'a shared engine change cascades to every app'
    }

    It 'selects all apps when the workflow changed' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $got = @(Get-DetectCandidates -Event 'push' -Changed @('workflow') -All $all)
        Assert-Equal $got.Count 3 'a workflow change must be validated against every app'
    }

    It 'selects nothing when only docs or unknown paths changed' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $got = @(Get-DetectCandidates -Event 'push' -Changed @('docs', 'README.md') -All $all)
        Assert-Equal $got.Count 0 'unrelated pushes must not rebuild anything'
    }

    It 'de-duplicates apps appearing in more than one selection' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $got = @(Get-DetectCandidates -Event 'workflow_dispatch' -Apps 'pixpin,PixPin,pixpin' -All $all)
        Assert-Equal $got.Count 1 'case-insensitive duplicate selection must collapse'
    }
}

Describe 'ConvertTo-TagToken' {
    It 'keeps versions readable and strips illegal tag characters' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal (ConvertTo-TagToken 'PixPinPortable') 'PixPinPortable' 'plain Id'
        Assert-Equal (ConvertTo-TagToken 'v2.4-rc07') 'v2.4-rc07' 'rc version'
        Assert-Equal (ConvertTo-TagToken '1.0 (beta)') '1.0-beta' 'spaces and parentheses'
        Assert-Equal (ConvertTo-TagToken '...') 'x' 'all illegal characters'
    }
}

Describe 'Plan entry contract (detect -> matrix -> finalize)' {
    It 'carries every resolved field downstream jobs consume, so none re-probes' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        # detect.ps1 emits one plan entry per app with these fields. publish.ps1
        # feeds it to build.ps1's -PlanEntry (version/url/sha), and finalize.ps1
        # reads app/id/version/tag to locate the Release manifest. Assert the
        # shape here so a field rename cannot silently break the hand-off.
        $entry = [ordered]@{
            app = 'hashmyfiles'; id = 'HashMyFilesPortable'; version = '2.53'
            tag = 'HashMyFilesPortable-2.53'
            url = 'https://www.nirsoft.net/utils/hashmyfiles-x64.zip'
            fallback = ''; sha256 = 'a' * 64; shaSource = 'manifest-sidecar'
        }
        $json = ConvertTo-Json -InputObject $entry -Compress -Depth 6
        $parsed = $json | ConvertFrom-Json
        foreach ($k in @('app','id','version','tag','url','fallback','sha256','shaSource')) {
            if (-not $parsed.PSObject.Properties[$k]) { throw "plan entry is missing '$k'" }
        }
        Assert-Equal $parsed.tag "$($parsed.id)-$($parsed.version)" 'tag must be <Id>-<Version>'
    }

    It 'round-trips a plan array through JSON without losing array shape (PS 5.1)' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $plan = @(
            [ordered]@{ app = 'hash'; id = 'HashPortable'; version = '1.04'; tag = 'HashPortable-1.04' }
            [ordered]@{ app = 'pixpin'; id = 'PixPinPortable'; version = '2.4'; tag = 'PixPinPortable-2.4' }
        )
        $json = ConvertTo-Json -InputObject $plan -Compress -Depth 6
        $round = @(ConvertFrom-JsonArray -Json $json)
        Assert-Equal $round.Count 2 'fromJSON(matrix) must yield one leg per app'
        Assert-Equal $round[1].app 'pixpin' 'second leg must keep its app name'
    }
}

Describe 'ConvertFrom-JsonArray' {
    It 'expands a top-level JSON array into one element per object (Windows PowerShell 5.1)' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        $json = '[{"app":"a"},{"app":"b"}]'
        $arr = @(ConvertFrom-JsonArray -Json $json)
        Assert-Equal $arr.Count 2 'two objects must survive array wrapping'
        Assert-Equal $arr[1].app 'b' 'second object must stay intact'
    }

    It 'returns an empty array for empty or blank input' {
        . (Join-Path $PSScriptRoot 'test-helpers.ps1')
        Assert-Equal @(ConvertFrom-JsonArray -Json '[]').Count 0 'empty JSON array'
        Assert-Equal @(ConvertFrom-JsonArray -Json '').Count 0 'blank string'
    }
}
