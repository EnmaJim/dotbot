#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Layer 1: transition hooks tests.
.DESCRIPTION
    Covers the public surface of Dotbot.Hook:

      - Discovery: fixture directory with three valid hooks + one malformed →
        three registered, malformed produces a startup error.
      - Dispatch: -ToStatus done invokes done-targeted hooks; -ToStatus
        skipped invokes none if no hook targets it.
      - Timeout: fixture hook with max_duration: 1 that sleeps 5 → dispatcher
        kills it within bounded time; failure is reported.
      - Abort behaviour: abort_on_failure: true hook returns failure → caller
        is told to revert; abort_on_failure: false hook returns failure →
        caller is told to proceed.
      - Shipped hooks: round-trip — the framework's enter-in-progress /
        enter-done / enter-failed / enter-skipped / enter-cancelled are
        discoverable and complete their contract when invoked.
      - End-to-end: POST /tasks/<id>/status with an aborting hook → 422
        hook_aborted; task is reverted on disk; activity.jsonl carries the
        hook_failed event.

    Test fixtures are tmp directories with throwaway script.ps1 files that
    encode their behaviour declaratively (return success/fail, sleep N).
#>

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

Import-Module "$PSScriptRoot\Test-Helpers.psm1" -Force

$repoRoot = Get-RepoRoot

Write-Host ""
Write-Host "═══════════════════════════════════════════════════════════" -ForegroundColor Blue
Write-Host "  Plugin transition hooks" -ForegroundColor Blue
Write-Host "═══════════════════════════════════════════════════════════" -ForegroundColor Blue
Write-Host ""

Reset-TestResults

Import-Module (Join-Path $repoRoot "src/runtime/Modules/Dotbot.Task/Dotbot.Task.psd1") -Force -DisableNameChecking -Global
Import-Module (Join-Path $repoRoot "src/runtime/Modules/Dotbot.Workflow/Dotbot.Workflow.psd1") -Force -DisableNameChecking -Global
Import-Module (Join-Path $repoRoot "src/runtime/Modules/Dotbot.Hook/Dotbot.Hook.psd1") -Force -DisableNameChecking -Global
Import-Module (Join-Path $repoRoot "src/runtime/Modules/Dotbot.Runtime/Dotbot.Runtime.psd1") -Force -DisableNameChecking -Global

function Assert-Throws {
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [scriptblock]$Action,
        [string]$Pattern
    )
    $threw = $false
    $msg = ''
    try { & $Action } catch { $threw = $true; $msg = $_.Exception.Message }
    if (-not $threw) {
        Write-TestResult -Name $Name -Status Fail -Message "Expected an exception, got none."
        return
    }
    if ($Pattern -and ($msg -notmatch $Pattern)) {
        Write-TestResult -Name $Name -Status Fail -Message "Exception '$msg' did not match pattern '$Pattern'."
        return
    }
    Write-TestResult -Name $Name -Status Pass
}

# ─── Fixture builder ────────────────────────────────────────────────────────

function New-HookFixtureDir {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("dotbot-prd06-" + [guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

function New-HookFixture {
    param(
        [Parameter(Mandatory)] [string]$Root,
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [string[]]$Targets,
        [int]$MaxDuration = 5,
        [bool]$AbortOnFailure = $false,
        [string]$ScriptBody = '@{ Success = $true; Message = "ok"; Duration = [TimeSpan]::Zero }'
    )

    $hookDir = Join-Path $Root $Name
    New-Item -ItemType Directory -Path $hookDir -Force | Out-Null

    $targetsJson = "[" + (($Targets | ForEach-Object { '"' + $_ + '"' }) -join ', ') + "]"
    $abortStr = if ($AbortOnFailure) { 'true' } else { 'false' }
    $meta = @"
{
  "name": "$Name",
  "description": "test fixture",
  "target_statuses": $targetsJson,
  "max_duration": $MaxDuration,
  "abort_on_failure": $abortStr
}
"@
    Set-Content -Path (Join-Path $hookDir 'metadata.json') -Value $meta -Encoding utf8NoBOM

    $script = @"
function Invoke-Hook {
    param(
        [Parameter(Mandatory)][hashtable]`$Task,
        [Parameter(Mandatory)][hashtable]`$RunContext,
        [Parameter(Mandatory)][string]`$FromStatus,
        [Parameter(Mandatory)][string]`$ToStatus
    )
    $ScriptBody
}
Export-ModuleMember -Function Invoke-Hook
"@
    Set-Content -Path (Join-Path $hookDir 'script.ps1') -Value $script -Encoding utf8NoBOM
}

# ═══════════════════════════════════════════════════════════════════════════
# Discovery
# ═══════════════════════════════════════════════════════════════════════════

Write-Host "  Discovery: scan + parse + index by target status" -ForegroundColor Cyan
Write-Host "  ──────────────────────────────────────────────────" -ForegroundColor DarkGray

$fixtureRoot = New-HookFixtureDir
try {
    New-HookFixture -Root $fixtureRoot -Name 'a-enter-done'     -Targets 'done'
    New-HookFixture -Root $fixtureRoot -Name 'b-enter-failed'   -Targets 'failed'
    New-HookFixture -Root $fixtureRoot -Name 'c-enter-multi'    -Targets 'done','failed','skipped'

    $reg = Get-HookRegistry -HooksDir $fixtureRoot
    Assert-Equal -Name "Registry returns 3 valid hooks" -Expected 3 -Actual $reg.Count

    # Alphabetical / declaration order (Get-ChildItem -Directory + Sort-Object Name).
    Assert-Equal -Name "Hook order: first is a-enter-done"     -Expected 'a-enter-done'   -Actual $reg[0].name
    Assert-Equal -Name "Hook order: last is c-enter-multi"     -Expected 'c-enter-multi'  -Actual $reg[2].name

    $doneHooks = Get-HooksForStatus -Registry $reg -ToStatus 'done'
    Assert-Equal -Name "Get-HooksForStatus(done) returns 2 hooks" -Expected 2 -Actual $doneHooks.Count

    $skippedHooks = Get-HooksForStatus -Registry $reg -ToStatus 'skipped'
    Assert-Equal -Name "Get-HooksForStatus(skipped) returns 1 hook" -Expected 1 -Actual $skippedHooks.Count

    $todoHooks = Get-HooksForStatus -Registry $reg -ToStatus 'todo'
    Assert-Equal -Name "Get-HooksForStatus(todo) returns 0 hooks" -Expected 0 -Actual $todoHooks.Count

    # Malformed: a hook directory missing script.ps1 → throws.
    $bad = Join-Path $fixtureRoot 'd-malformed'
    New-Item -ItemType Directory -Path $bad -Force | Out-Null
    Set-Content -Path (Join-Path $bad 'metadata.json') -Value '{"name":"d-malformed","target_statuses":["done"],"max_duration":5,"abort_on_failure":false}' -Encoding utf8NoBOM
    Assert-Throws -Name "Malformed hook (missing script.ps1) throws at discovery" `
        -Action { Get-HookRegistry -HooksDir $fixtureRoot } `
        -Pattern 'script.ps1'

    # Empty dir → empty registry, not an error.
    Remove-Item -LiteralPath $bad -Recurse -Force
    $empty = New-HookFixtureDir
    try {
        $emptyReg = Get-HookRegistry -HooksDir $empty
        Assert-Equal -Name "Empty hooks dir returns empty registry" -Expected 0 -Actual $emptyReg.Count
    } finally { Remove-Item -LiteralPath $empty -Recurse -Force }

    # Missing dir → empty registry too (callers can ship without a hooks dir).
    $missing = Join-Path $fixtureRoot 'does-not-exist'
    $missingReg = Get-HookRegistry -HooksDir $missing
    Assert-Equal -Name "Missing hooks dir returns empty registry" -Expected 0 -Actual $missingReg.Count

} finally {
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# ═══════════════════════════════════════════════════════════════════════════
# Dispatch
# ═══════════════════════════════════════════════════════════════════════════

Write-Host ""
Write-Host "  Dispatch: invoke matching hooks; route by ToStatus" -ForegroundColor Cyan
Write-Host "  ──────────────────────────────────────────────────" -ForegroundColor DarkGray

$fx = New-HookFixtureDir
try {
    New-HookFixture -Root $fx -Name 'on-done'  -Targets 'done'   -ScriptBody '@{ Success = $true; Message = "fired on done"; Duration = [TimeSpan]::Zero }'
    New-HookFixture -Root $fx -Name 'on-failed' -Targets 'failed' -ScriptBody '@{ Success = $true; Message = "fired on failed"; Duration = [TimeSpan]::Zero }'

    $fakeTask = @{ id = 't_aaaaaaaa'; status = 'done'; provenance = @{ run_id = $null } }

    $r = Invoke-TransitionHooks -HooksDir $fx -ToStatus 'done' -FromStatus 'in-progress' -Task $fakeTask
    Assert-Equal -Name "Dispatch to 'done' fires exactly one hook" -Expected 1 -Actual $r.hook_results.Count
    Assert-Equal -Name "Dispatch to 'done' fires the right hook"   -Expected 'on-done' -Actual $r.hook_results[0].name
    Assert-True  -Name "Dispatch to 'done' reports success"        -Condition ([bool]$r.hook_results[0].success)
    Assert-True  -Name "Dispatch to 'done' is not aborted"         -Condition (-not $r.aborted)

    $r = Invoke-TransitionHooks -HooksDir $fx -ToStatus 'skipped' -FromStatus 'todo' -Task $fakeTask
    Assert-Equal -Name "Dispatch to 'skipped' fires no hooks (none target it)" -Expected 0 -Actual $r.hook_results.Count

} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# ═══════════════════════════════════════════════════════════════════════════
# Timeout
# ═══════════════════════════════════════════════════════════════════════════

Write-Host ""
Write-Host "  Timeout: max_duration enforced via runspace stop" -ForegroundColor Cyan
Write-Host "  ──────────────────────────────────────────────────" -ForegroundColor DarkGray

$fx = New-HookFixtureDir
try {
    New-HookFixture -Root $fx -Name 'sleeper' -Targets 'done' -MaxDuration 1 -AbortOnFailure $true `
        -ScriptBody 'Start-Sleep -Seconds 5; @{ Success = $true; Message = "should never reach"; Duration = [TimeSpan]::Zero }'

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-TransitionHooks -HooksDir $fx -ToStatus 'done' -FromStatus 'in-progress' -Task @{ id = 't_aaaaaaaa' }
    $sw.Stop()

    Assert-True -Name "Timeout completes within 3s (well under the script's 5s)" `
        -Condition ($sw.Elapsed.TotalSeconds -lt 3.5)
    Assert-Equal -Name "Timeout produces exactly 1 hook result" -Expected 1 -Actual $r.hook_results.Count
    Assert-True  -Name "Timed-out hook is marked failed"        -Condition (-not $r.hook_results[0].success)
    Assert-True  -Name "Timed-out hook reports timed_out=true"  -Condition ([bool]$r.hook_results[0].timed_out)
    Assert-True  -Name "Timeout aborts when abort_on_failure: true" -Condition $r.aborted
    Assert-Equal -Name "Timeout names the failing hook"          -Expected 'sleeper' -Actual $r.failing_hook
} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# ═══════════════════════════════════════════════════════════════════════════
# Abort behaviour
# ═══════════════════════════════════════════════════════════════════════════

Write-Host ""
Write-Host "  Abort behaviour: true → revert; false → proceed" -ForegroundColor Cyan
Write-Host "  ──────────────────────────────────────────────────" -ForegroundColor DarkGray

$fx = New-HookFixtureDir
try {
    # abort_on_failure: true + hook returns failure → caller told to revert
    New-HookFixture -Root $fx -Name 'failer-abort' -Targets 'done' -AbortOnFailure $true `
        -ScriptBody '@{ Success = $false; Message = "intentional failure"; Duration = [TimeSpan]::Zero }'
    $r = Invoke-TransitionHooks -HooksDir $fx -ToStatus 'done' -FromStatus 'in-progress' -Task @{ id = 't_aaaaaaaa' }
    Assert-True  -Name "Aborting hook causes aborted=true"      -Condition $r.aborted
    Assert-Equal -Name "Aborting hook is named"                  -Expected 'failer-abort' -Actual $r.failing_hook
    Assert-True  -Name "Aborting hook message is propagated"    -Condition ($r.failing_message -match 'intentional failure')

    # Remove the aborter; replace with advisory failure
    Remove-Item -LiteralPath (Join-Path $fx 'failer-abort') -Recurse -Force
    New-HookFixture -Root $fx -Name 'failer-advisory' -Targets 'done' -AbortOnFailure $false `
        -ScriptBody '@{ Success = $false; Message = "advisory failure"; Duration = [TimeSpan]::Zero }'
    $r = Invoke-TransitionHooks -HooksDir $fx -ToStatus 'done' -FromStatus 'in-progress' -Task @{ id = 't_aaaaaaaa' }
    Assert-True  -Name "Advisory failure does NOT abort"        -Condition (-not $r.aborted)
    Assert-True  -Name "Advisory failure still produces a result with success=false" `
        -Condition ((-not $r.hook_results[0].success) -and ($r.hook_results[0].name -eq 'failer-advisory'))

    # Throwing hook with abort_on_failure: true → still aborts
    Remove-Item -LiteralPath (Join-Path $fx 'failer-advisory') -Recurse -Force
    New-HookFixture -Root $fx -Name 'thrower' -Targets 'done' -AbortOnFailure $true `
        -ScriptBody 'throw "boom"'
    $r = Invoke-TransitionHooks -HooksDir $fx -ToStatus 'done' -FromStatus 'in-progress' -Task @{ id = 't_aaaaaaaa' }
    Assert-True  -Name "Thrown exception aborts when abort_on_failure: true" -Condition $r.aborted
    Assert-True  -Name "Thrown exception message reaches failing_message"   -Condition ($r.failing_message -match 'boom')
} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# ═══════════════════════════════════════════════════════════════════════════
# Shipped hooks (smoke)
# ═══════════════════════════════════════════════════════════════════════════

Write-Host ""
Write-Host "  Shipped hooks: discovery + smoke invoke" -ForegroundColor Cyan
Write-Host "  ──────────────────────────────────────────────────" -ForegroundColor DarkGray

$shippedDir = Join-Path $repoRoot 'src/runtime/Plugins/Hooks/Transitions'
$reg = Get-HookRegistry -HooksDir $shippedDir
$shippedNames = @($reg | ForEach-Object { $_.name })
foreach ($expected in @('enter-in-progress','enter-done','enter-failed','enter-skipped','enter-cancelled')) {
    Assert-True -Name "Shipped registry contains '$expected'" -Condition ($shippedNames -contains $expected)
}

# Smoke-run enter-skipped — it's the simplest (no side effects, no BotRoot needed).
$dummy = @{ id = 't_aaaaaaaa'; status = 'skipped'; provenance = @{ run_id = $null } }
$r = Invoke-TransitionHooks -HooksDir $shippedDir -ToStatus 'skipped' -FromStatus 'todo' -Task $dummy
Assert-True -Name "enter-skipped smoke: aborted=false"          -Condition (-not $r.aborted)
Assert-True -Name "enter-skipped smoke: at least one result"    -Condition ($r.hook_results.Count -ge 1)
$skipResult = $r.hook_results | Where-Object { $_.name -eq 'enter-skipped' } | Select-Object -First 1
Assert-True -Name "enter-skipped smoke: hook reports success"   -Condition ([bool]$skipResult.success)

# ═══════════════════════════════════════════════════════════════════════════
# #628: enter-done resolves the verify chain's cwd, not the launch cwd
# ═══════════════════════════════════════════════════════════════════════════
#
# 01-git-clean.ps1 (and the rest of the verify chain) run `git status`
# relative to the process's current directory. Before the #628 fix,
# `pwsh -File` inherited whatever directory the runtime happened to be
# launched from — wrong whenever that isn't the task's project. These
# tests drive enter-done's actual script.ps1 (not a fixture stand-in) as a
# fresh, unimported pwsh child process — same isolation the real dispatcher
# runspace has (Dispatch.psm1 creates one PowerShell instance per hook with
# no shared module state) — so the lazy Import-Module branches for
# Dotbot.Content / Dotbot.Worktree are genuinely exercised, not bypassed by
# modules this test file already imported above.

Write-Host ""
Write-Host "  #628: verify chain cwd resolution (worktree / working_directory / botRoot)" -ForegroundColor Cyan
Write-Host "  ──────────────────────────────────────────────────" -ForegroundColor DarkGray

$enterDoneScript = Join-Path $repoRoot "src/runtime/Plugins/Hooks/Transitions/enter-done/script.ps1"

function ConvertTo-PSSingleQuoteLiteral {
    # Escapes a value for safe embedding inside a single-quoted PowerShell
    # string literal in generated source (the stub bodies and out-of-process
    # runner scripts below build .ps1 source as text). PowerShell's escape
    # for a literal ' inside '...' is '' — without this, any temp/worktree
    # path containing an apostrophe (rare but valid on Windows/macOS/Linux,
    # e.g. a user profile folder) would terminate the string early and make
    # the generated script syntactically invalid, failing the test for
    # reasons unrelated to cwd resolution.
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Value)
    return $Value.Replace("'", "''")
}

function New-Issue628FixtureDir {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("dotbot-628-" + [guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

function New-VerifyCwdStubBotRoot {
    # Overrides every real framework verify script name with a stub that just
    # records (Get-Location).Path to $MarkerFile and reports success. Project
    # hooks win over framework ones for the same filename (Get-DotbotHookChain),
    # so this fully isolates the test from real verify logic (gitleaks, git
    # state, md refs, ...) and gives an unambiguous signal of which directory
    # Push-Location actually targeted.
    param(
        [Parameter(Mandatory)] [string]$FixtureRoot,
        [Parameter(Mandatory)] [string]$MarkerFile
    )
    $botRootDir     = Join-Path $FixtureRoot 'botroot'
    $hooksVerifyDir = Join-Path $botRootDir 'hooks/verify'
    New-Item -ItemType Directory -Force -Path $hooksVerifyDir, (Join-Path $botRootDir '.control') | Out-Null

    $stubBody = @'
param([string]$TaskId, [string]$Category)
Add-Content -LiteralPath '__MARKER__' -Value (Get-Location).Path
@{ success = $true; script = 'stub'; message = 'stub ok' } | ConvertTo-Json
'@.Replace('__MARKER__', (ConvertTo-PSSingleQuoteLiteral $MarkerFile))

    foreach ($name in @('00-privacy-scan.ps1','01-git-clean.ps1','02-git-pushed.ps1','03-check-md-refs.ps1','04-framework-integrity.ps1')) {
        Set-Content -LiteralPath (Join-Path $hooksVerifyDir $name) -Value $stubBody -Encoding utf8NoBOM
    }
    return $botRootDir
}

function Set-Issue628WorktreeMapEntry {
    # Hand-writes <BotRoot>/.control/worktree-map.json — the format
    # Read-WorktreeMap expects (a JSON object keyed by TaskId) — without
    # needing Dotbot.Worktree imported in this test process.
    param(
        [Parameter(Mandatory)] [string]$BotRootDir,
        [Parameter(Mandatory)] [string]$TaskId,
        [Parameter(Mandatory)] [string]$WorktreePath
    )
    $map = @{
        $TaskId = @{
            worktree_path = $WorktreePath
            branch_name   = "task/$TaskId"
            task_name     = "fixture task"
            created_at    = "2026-07-13T00:00:00Z"
        }
    }
    $map | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $BotRootDir '.control/worktree-map.json') -Encoding utf8NoBOM
}

function Invoke-EnterDoneOutOfProcess {
    # Runs enter-done's real Invoke-Hook in a brand-new pwsh process (no
    # preloaded modules), launched from an arbitrary directory — reproducing
    # both halves of the #628 bug scenario (wrong launch cwd; fresh runspace
    # module state) in one call.
    #
    # -ProvenanceAsPSObject builds $Task.provenance as [pscustomobject] instead
    # of [hashtable] to exercise the `$prov.PSObject.Properties['run_id']`
    # fallback branch. Today's only production caller (HttpServer.psm1's
    # Invoke-TaskStatusHandler) reads tasks via ConvertFrom-Json -AsHashtable,
    # so provenance always arrives as a nested hashtable in practice — this
    # covers the defensive branch in case another caller ever constructs
    # $Task differently (it mirrors the same dual-branch check already shipped
    # in enter-in-progress/script.ps1).
    param(
        [Parameter(Mandatory)] [string]$RunnerPath,
        [Parameter(Mandatory)] [string]$TaskId,
        [string]$RunId,
        [string]$WorkingDirectory,
        [Parameter(Mandatory)] [string]$BotRootDir,
        [switch]$ProvenanceAsPSObject,
        [string]$LaunchCwd = ([System.IO.Path]::GetTempPath())
    )

    $runIdLiteral   = if ($RunId)            { "'$(ConvertTo-PSSingleQuoteLiteral $RunId)'" }            else { '$null' }
    $workDirLiteral = if ($WorkingDirectory) { "'$(ConvertTo-PSSingleQuoteLiteral $WorkingDirectory)'" } else { '$null' }
    $provenanceLiteral = if ($ProvenanceAsPSObject) {
        "[pscustomobject]@{ run_id = $runIdLiteral }"
    } else {
        "@{ run_id = $runIdLiteral }"
    }

    $repoRootLiteral       = ConvertTo-PSSingleQuoteLiteral $repoRoot
    $enterDoneScriptLiteral = ConvertTo-PSSingleQuoteLiteral $enterDoneScript
    $taskIdLiteral         = ConvertTo-PSSingleQuoteLiteral $TaskId
    $botRootDirLiteral     = ConvertTo-PSSingleQuoteLiteral $BotRootDir

    # Load script.ps1 the same way Dispatch.psm1's Invoke-SingleTransitionHook
    # actually does in production — build a dynamic module from a scriptblock
    # of the file's content — rather than dot-sourcing or Import-Module on a
    # bare .ps1 (neither gives Export-ModuleMember a real module scope, so
    # both throw "can only be called from inside a module" as a non-terminating
    # error that would otherwise need to be swallowed with 2>$null).
    $runner = @"
`$env:DOTBOT_HOME = '$repoRootLiteral'
`$content = Get-Content -LiteralPath '$enterDoneScriptLiteral' -Raw
`$sb = [ScriptBlock]::Create(`$content)
`$mod = New-Module -Name 'EnterDoneUnderTest' -ScriptBlock `$sb
`$task = @{
    id                = '$taskIdLiteral'
    category          = 'test'
    provenance        = $provenanceLiteral
    working_directory = $workDirLiteral
}
`$runContext = @{ BotRoot = '$botRootDirLiteral' }
`$result = & `$mod Invoke-Hook -Task `$task -RunContext `$runContext -FromStatus 'in-progress' -ToStatus 'done'
`$result | ConvertTo-Json -Depth 5 -Compress
"@
    Set-Content -LiteralPath $RunnerPath -Value $runner -Encoding utf8NoBOM

    Push-Location -LiteralPath $LaunchCwd
    try {
        $out = & pwsh -NoProfile -File $RunnerPath
    } finally {
        Pop-Location
    }
    try { return ($out -join "`n") | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
}

$script:Issue628CanonicalDiagnostics = [System.Collections.Generic.List[string]]::new()

function Clear-Issue628CanonicalDiagnostics {
    $script:Issue628CanonicalDiagnostics.Clear()
}

function Get-Issue628CanonicalDiagnostics {
    return ($script:Issue628CanonicalDiagnostics -join '; ')
}

function Get-Issue628PathComparer {
    # Windows aliases differ only in spelling, never in case; every other
    # platform can hold /tmp/Foo and /tmp/foo as two distinct directories.
    if ($IsWindows) { return [System.StringComparer]::OrdinalIgnoreCase }
    return [System.StringComparer]::Ordinal
}

function Get-Issue628DistinctPathCount {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Paths)
    $distinct = [System.Collections.Generic.HashSet[string]]::new((Get-Issue628PathComparer))
    foreach ($path in $Paths) {
        if ($null -ne $path) { [void]$distinct.Add($path) }
    }
    return $distinct.Count
}

function Assert-CanonicalPathEqual {
    # Assert-Equal compares with -eq, which is case-insensitive on every
    # platform; canonical paths need the platform's own case rules instead.
    param(
        [Parameter(Mandatory)] [string]$Name,
        $Expected,
        $Actual,
        [string]$Message = ''
    )
    $equal = if ($null -eq $Expected -or $null -eq $Actual) {
        $false
    } else {
        (Get-Issue628PathComparer).Equals([string]$Expected, [string]$Actual)
    }
    if ($equal) {
        Write-TestResult -Name $Name -Status Pass
    } else {
        $msg = if ($Message) { $Message } else { "Expected canonical path '$Expected' but got '$Actual'" }
        Write-TestResult -Name $Name -Status Fail -Message $msg
    }
}

function Initialize-Issue628NativePathShim {
    if ('DotbotTestNativePath' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class DotbotTestNativePath
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint GetLongPathName(string shortPath, StringBuilder longPath, uint bufferLength);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint GetShortPathName(string longPath, StringBuilder shortPath, uint bufferLength);
}
'@
}

function Get-Issue628ShortPathName {
    # Returns $Path unchanged when the volume has 8.3 name creation disabled.
    param([Parameter(Mandatory)] [string]$Path)
    Initialize-Issue628NativePathShim
    $buffer = [System.Text.StringBuilder]::new(32768)
    $length = [DotbotTestNativePath]::GetShortPathName($Path, $buffer, [uint32]$buffer.Capacity)
    if ($length -gt 0 -and $length -lt $buffer.Capacity) { return $buffer.ToString() }
    return $Path
}

function Resolve-Issue628CanonicalPath {
    # Compare filesystem locations rather than their textual aliases.
    # GetLongPathName expands Windows short-name segments. On POSIX, pwd -P
    # follows symlinked path components (notably macOS
    # /var -> /private/var) to match the cwd reported by child pwsh.
    #
    # Returns $null for an unresolvable path and records why, so the caller
    # reports one named failed assertion instead of letting the file's
    # $ErrorActionPreference = "Stop" abort the run before Write-TestSummary.
    # Both soft fallbacks below record their reason in the same diagnostics.
    param([Parameter(Mandatory)] [string]$Path)

    try {
        $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    } catch {
        $script:Issue628CanonicalDiagnostics.Add("could not resolve '$Path': $($_.Exception.Message)")
        return $null
    }

    if ($IsWindows) {
        Initialize-Issue628NativePathShim
        # Expand one existing component at a time. GetLongPathName can return
        # access denied for a deeper child even though an earlier 8.3 segment
        # (for example the user profile) is resolvable. Keeping each successful
        # prefix expansion still gives both aliases the same canonical spelling.
        $root = [System.IO.Path]::GetPathRoot($resolved)
        $expanded = $root
        foreach ($segment in @($resolved.Substring($root.Length) -split '[\\/]' | Where-Object { $_ })) {
            $candidate = Join-Path $expanded $segment
            $buffer = [System.Text.StringBuilder]::new(32768)
            $length = [DotbotTestNativePath]::GetLongPathName($candidate, $buffer, [uint32]$buffer.Capacity)
            if ($length -gt 0 -and $length -lt $buffer.Capacity) {
                $expanded = $buffer.ToString()
            } else {
                $win32Error = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                $script:Issue628CanonicalDiagnostics.Add("GetLongPathName left '$candidate' unexpanded (returned $length, win32 error $win32Error)")
                $expanded = $candidate
            }
        }
        $resolved = $expanded
    } elseif ($IsMacOS -or $IsLinux) {
        Push-Location -LiteralPath $resolved
        try {
            $physical = & /bin/pwd -P 2>$null
            $physicalExit = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        if ($physicalExit -eq 0 -and $physical) {
            $resolved = ([string]$physical).Trim()
        } else {
            $script:Issue628CanonicalDiagnostics.Add("/bin/pwd -P left '$resolved' unresolved (exit $physicalExit)")
        }
    }

    return [System.IO.Path]::TrimEndingDirectorySeparator($resolved)
}

function Assert-VerifyCwdMarker {
    # Asserts the whole verify chain (all 5 stubs) ran in exactly $ExpectedDir.
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [string]$MarkerFile,
        [Parameter(Mandatory)] [string]$ExpectedDir
    )
    $lines = if (Test-Path -LiteralPath $MarkerFile) { @(Get-Content -LiteralPath $MarkerFile) } else { @() }
    Assert-Equal -Name "$Name`: verify chain ran (5 stub hooks recorded cwd)" -Expected 5 -Actual $lines.Count

    Clear-Issue628CanonicalDiagnostics
    $canonicalExpected = Resolve-Issue628CanonicalPath -Path $ExpectedDir
    $canonicalLines = @($lines | ForEach-Object { Resolve-Issue628CanonicalPath -Path ([string]$_).Trim() })
    $diagnostics = Get-Issue628CanonicalDiagnostics
    $diagnosticTail = if ($diagnostics) { " Canonicalization diagnostics: $diagnostics" } else { '' }

    Assert-CanonicalPathEqual -Name "$Name`: verify chain cwd" -Expected $canonicalExpected -Actual ($canonicalLines | Select-Object -First 1) `
        -Message "Expected every stub to run in '$ExpectedDir' ('$canonicalExpected' canonical), got: $($lines -join ', ').$diagnosticTail"

    $consistencyName = "$Name`: cwd consistent across the whole chain"
    $unresolvable = @($canonicalLines | Where-Object { $null -eq $_ }).Count
    if ($unresolvable -gt 0) {
        Write-TestResult -Name $consistencyName -Status Fail `
            -Message "$unresolvable of $($canonicalLines.Count) recorded cwds could not be canonicalized.$diagnosticTail"
    } else {
        Assert-True -Name $consistencyName `
            -Condition ((Get-Issue628DistinctPathCount -Paths $canonicalLines) -eq 1) `
            -Message "Recorded cwds disagree: $($lines -join ', ').$diagnosticTail"
    }
}

# --- Canonicalizer: direct coverage of the aliases the CWD scenarios depend on
$fx = New-Issue628FixtureDir
try {
    Clear-Issue628CanonicalDiagnostics

    $alphaDir = Join-Path $fx 'alpha'
    $betaDir  = Join-Path $fx 'beta'
    New-Item -ItemType Directory -Force -Path $alphaDir, $betaDir | Out-Null
    $canonicalAlpha = Resolve-Issue628CanonicalPath -Path $alphaDir
    $canonicalBeta  = Resolve-Issue628CanonicalPath -Path $betaDir
    $alphaEqualsBeta = (Get-Issue628PathComparer).Equals($canonicalAlpha, $canonicalBeta)
    Assert-True -Name "canonicalizer: genuinely different directories stay different" `
        -Condition (-not $alphaEqualsBeta) `
        -Message "Canonicalization collapsed '$alphaDir' and '$betaDir' onto '$canonicalAlpha'"

    Assert-Equal -Name "canonicalizer: path comparison follows the platform's case rules" `
        -Expected ([bool]$IsWindows) `
        -Actual ((Get-Issue628PathComparer).Equals('/tmp/Foo', '/tmp/foo')) `
        -Message "Path comparison must ignore case on Windows and honour it everywhere else"

    $missingDir = Join-Path $fx ('missing-' + [guid]::NewGuid().ToString('N').Substring(0,8))
    Clear-Issue628CanonicalDiagnostics
    $canonicalMissing = 'unset'
    $canonicalMissingThrew = $false
    try { $canonicalMissing = Resolve-Issue628CanonicalPath -Path $missingDir } catch { $canonicalMissingThrew = $true }
    Assert-True -Name "canonicalizer: unresolvable path reports instead of aborting the suite" `
        -Condition ((-not $canonicalMissingThrew) -and ($null -eq $canonicalMissing)) `
        -Message "Expected a null result with a recorded diagnostic; threw=$canonicalMissingThrew value='$canonicalMissing'"
    Assert-True -Name "canonicalizer: unresolvable path is surfaced in the diagnostics" `
        -Condition ((Get-Issue628CanonicalDiagnostics) -like "*$missingDir*") `
        -Message "Diagnostics did not mention '$missingDir': $(Get-Issue628CanonicalDiagnostics)"
    Clear-Issue628CanonicalDiagnostics

    $macAliasTest = "canonicalizer: macOS /var and /private/var spellings collapse to one path"
    if (-not $IsMacOS) {
        Write-TestResult -Name $macAliasTest -Status Skip -Message "macOS-only: /var -> /private/var symlink alias"
    } else {
        $aliasDir = New-Issue628FixtureDir
        try {
            $probeName = 'probe.txt'
            Set-Content -LiteralPath (Join-Path $aliasDir $probeName) -Value 'probe' -Encoding utf8NoBOM
            $privateDir = '/private' + $aliasDir
            $sameDirectory = ($aliasDir -cne $privateDir) -and (Test-Path -LiteralPath (Join-Path $privateDir $probeName))
            if (-not $sameDirectory) {
                Write-TestResult -Name $macAliasTest -Status Skip `
                    -Message "Temp path '$aliasDir' is not reachable through a /private alias on this host"
            } else {
                Assert-CanonicalPathEqual -Name $macAliasTest `
                    -Expected (Resolve-Issue628CanonicalPath -Path $aliasDir) `
                    -Actual (Resolve-Issue628CanonicalPath -Path $privateDir) `
                    -Message "'$aliasDir' and '$privateDir' are the same directory but canonicalized differently"
            }
        } finally {
            Remove-Item -LiteralPath $aliasDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $shortNameTest = "canonicalizer: Windows 8.3 short and long spellings collapse to one path"
    if (-not $IsWindows) {
        Write-TestResult -Name $shortNameTest -Status Skip -Message "Windows-only: 8.3 short-name alias"
    } else {
        $longLeaf = 'dotbot-issue672-long-directory-name-for-alias-coverage'
        $longDir  = Join-Path $fx $longLeaf
        New-Item -ItemType Directory -Force -Path $longDir | Out-Null
        $shortDir = Get-Issue628ShortPathName -Path $longDir
        if ([System.IO.Path]::GetFileName($shortDir) -eq $longLeaf) {
            Write-TestResult -Name $shortNameTest -Status Skip `
                -Message "8.3 name creation is disabled on this volume ('$shortDir')"
        } else {
            Assert-CanonicalPathEqual -Name $shortNameTest `
                -Expected (Resolve-Issue628CanonicalPath -Path $longDir) `
                -Actual (Resolve-Issue628CanonicalPath -Path $shortDir) `
                -Message "'$shortDir' is the 8.3 alias of '$longDir' but canonicalized differently"
        }
    }
} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Scenario 1: worktree registry entry exists and is valid → worktree_path wins
$fx = New-Issue628FixtureDir
try {
    $marker      = Join-Path $fx 'marker.txt'
    $worktreeDir = Join-Path $fx 'worktree'
    $workingDir  = Join-Path $fx 'workingdir'
    New-Item -ItemType Directory -Force -Path $worktreeDir, $workingDir | Out-Null
    $botRootDir = New-VerifyCwdStubBotRoot -FixtureRoot $fx -MarkerFile $marker
    Set-Issue628WorktreeMapEntry -BotRootDir $botRootDir -TaskId 't_628scn1' -WorktreePath $worktreeDir

    $r = Invoke-EnterDoneOutOfProcess -RunnerPath (Join-Path $fx 'runner.ps1') `
        -TaskId 't_628scn1' -RunId 'wr_628scn1' -WorkingDirectory $workingDir -BotRootDir $botRootDir
    Assert-True -Name "Scenario 1 (valid worktree): Invoke-Hook succeeds" -Condition ([bool]$r.Success)
    Assert-VerifyCwdMarker -Name "Scenario 1 (valid worktree)" -MarkerFile $marker -ExpectedDir $worktreeDir
} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Scenario 1b: same as Scenario 1, but provenance arrives as a PSCustomObject
#     (e.g. plain ConvertFrom-Json without -AsHashtable) instead of a hashtable
$fx = New-Issue628FixtureDir
try {
    $marker      = Join-Path $fx 'marker.txt'
    $worktreeDir = Join-Path $fx 'worktree'
    $workingDir  = Join-Path $fx 'workingdir'
    New-Item -ItemType Directory -Force -Path $worktreeDir, $workingDir | Out-Null
    $botRootDir = New-VerifyCwdStubBotRoot -FixtureRoot $fx -MarkerFile $marker
    Set-Issue628WorktreeMapEntry -BotRootDir $botRootDir -TaskId 't_628scn1b' -WorktreePath $worktreeDir

    $r = Invoke-EnterDoneOutOfProcess -RunnerPath (Join-Path $fx 'runner.ps1') `
        -TaskId 't_628scn1b' -RunId 'wr_628scn1b' -WorkingDirectory $workingDir -BotRootDir $botRootDir `
        -ProvenanceAsPSObject
    Assert-True -Name "Scenario 1b (PSCustomObject provenance): Invoke-Hook succeeds" -Condition ([bool]$r.Success)
    Assert-VerifyCwdMarker -Name "Scenario 1b (PSCustomObject provenance, valid worktree)" -MarkerFile $marker -ExpectedDir $worktreeDir
} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Scenario 2: worktree registry entry exists but worktree_path is gone from
#     disk (Test-Path guard) → falls back to working_directory
$fx = New-Issue628FixtureDir
try {
    $marker      = Join-Path $fx 'marker.txt'
    $missingWorktreeDir = Join-Path $fx 'worktree-deleted'
    $workingDir  = Join-Path $fx 'workingdir'
    New-Item -ItemType Directory -Force -Path $workingDir | Out-Null
    # Deliberately never create $missingWorktreeDir — registry points at a
    # worktree that's already been discarded (e.g. Reset-TaskWorktree ran).
    $botRootDir = New-VerifyCwdStubBotRoot -FixtureRoot $fx -MarkerFile $marker
    Set-Issue628WorktreeMapEntry -BotRootDir $botRootDir -TaskId 't_628scn2' -WorktreePath $missingWorktreeDir

    $r = Invoke-EnterDoneOutOfProcess -RunnerPath (Join-Path $fx 'runner.ps1') `
        -TaskId 't_628scn2' -RunId 'wr_628scn2' -WorkingDirectory $workingDir -BotRootDir $botRootDir
    Assert-True -Name "Scenario 2 (stale worktree entry): Invoke-Hook succeeds" -Condition ([bool]$r.Success)
    Assert-VerifyCwdMarker -Name "Scenario 2 (stale worktree entry falls back)" -MarkerFile $marker -ExpectedDir $workingDir
} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Scenario 3: no provenance/run_id (standalone task) → working_directory,
#     worktree registry never consulted
$fx = New-Issue628FixtureDir
try {
    $marker     = Join-Path $fx 'marker.txt'
    $workingDir = Join-Path $fx 'workingdir'
    New-Item -ItemType Directory -Force -Path $workingDir | Out-Null
    $botRootDir = New-VerifyCwdStubBotRoot -FixtureRoot $fx -MarkerFile $marker
    # No worktree-map.json entry at all — a standalone task has nothing to look up.

    $r = Invoke-EnterDoneOutOfProcess -RunnerPath (Join-Path $fx 'runner.ps1') `
        -TaskId 't_628scn3' -RunId $null -WorkingDirectory $workingDir -BotRootDir $botRootDir
    Assert-True -Name "Scenario 3 (no run_id): Invoke-Hook succeeds" -Condition ([bool]$r.Success)
    Assert-VerifyCwdMarker -Name "Scenario 3 (no run_id uses working_directory)" -MarkerFile $marker -ExpectedDir $workingDir
} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Scenario 4: no run_id AND working_directory doesn't exist on disk → botRoot
$fx = New-Issue628FixtureDir
try {
    $marker           = Join-Path $fx 'marker.txt'
    $missingWorkingDir = Join-Path $fx 'workingdir-does-not-exist'
    $botRootDir = New-VerifyCwdStubBotRoot -FixtureRoot $fx -MarkerFile $marker
    # Deliberately never create $missingWorkingDir.

    $r = Invoke-EnterDoneOutOfProcess -RunnerPath (Join-Path $fx 'runner.ps1') `
        -TaskId 't_628scn4' -RunId $null -WorkingDirectory $missingWorkingDir -BotRootDir $botRootDir
    Assert-True -Name "Scenario 4 (nothing valid): Invoke-Hook succeeds" -Condition ([bool]$r.Success)
    Assert-VerifyCwdMarker -Name "Scenario 4 (falls all the way back to botRoot)" -MarkerFile $marker -ExpectedDir $botRootDir
} finally {
    Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}

# ═══════════════════════════════════════════════════════════════════════════
# End-to-end: HTTP /tasks/<id>/status with aborting hook reverts on disk
# ═══════════════════════════════════════════════════════════════════════════

Write-Host ""
Write-Host "  End-to-end: aborting hook reverts the transition" -ForegroundColor Cyan
Write-Host "  ──────────────────────────────────────────────────" -ForegroundColor DarkGray

function New-RuntimeTestBot {
    $base = Join-Path ([System.IO.Path]::GetTempPath()) ("dotbot-prd06rt-" + [guid]::NewGuid().ToString('N').Substring(0,8))
    $bot  = Join-Path $base '.bot'
    New-Item -ItemType Directory -Path $bot | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $bot '.control') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $bot 'workspace/tasks') -Force | Out-Null
    Push-Location -LiteralPath $base
    try {
        & git init -q | Out-Null
        & git config user.email "t@example.com" | Out-Null
        & git config user.name  "t" | Out-Null
        New-Item -Path (Join-Path $base 'README.md') -ItemType File -Value 'x' -Force | Out-Null
        & git add . | Out-Null
        & git -c commit.gpgsign=false commit -q -m "init" | Out-Null
    } finally { Pop-Location }
    return $bot
}

function Invoke-Raw {
    param([string]$Url, [string]$Method, [string]$Path, [string]$Token, $Body)
    $h = @{ Authorization = "Bearer $Token" }
    $p = @{
        Uri = ($Url.TrimEnd('/') + $Path)
        Method = $Method
        Headers = $h
        SkipHttpErrorCheck = $true
        TimeoutSec = 15
    }
    if ($Body -and $Method -ne 'GET') {
        $p['Body'] = ($Body | ConvertTo-Json -Depth 20)
        $p['ContentType'] = 'application/json; charset=utf-8'
    }
    $resp = Invoke-WebRequest @p
    $parsed = $null
    try { $parsed = $resp.Content | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
    return @{ status_code = [int]$resp.StatusCode; body = $parsed }
}

$bot = New-RuntimeTestBot
$start = $null
try {
    # Seed an "aborter on done" hook fixture into the project's own hooks dir
    # so the runtime's default discovery path picks it up (no env override
    # plumbing needed for the runtime).
    $projectHookDir = Join-Path $bot (Join-Path 'src' (Join-Path 'runtime' (Join-Path 'Plugins' (Join-Path 'Hooks' 'Transitions'))))
    New-Item -ItemType Directory -Path $projectHookDir -Force | Out-Null
    New-HookFixture -Root $projectHookDir -Name 'enter-done' -Targets 'done' -AbortOnFailure $true `
        -ScriptBody '@{ Success = $false; Message = "verify says no"; Duration = [TimeSpan]::Zero }'

    $start = Start-DotbotRuntime -BotRoot $bot
    # Wait for ready
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ([DateTime]::UtcNow -lt $deadline) {
        try { (Invoke-Raw -Url $start.url -Method GET -Path '/health' -Token $start.token) | Out-Null; break }
        catch { Start-Sleep -Milliseconds 100 }
    }

    # Create + walk a task to in-progress.
    $r = Invoke-Raw -Url $start.url -Method POST -Path '/tasks' -Token $start.token -Body @{ name = 'hooktest'; actor = 'test:ci' }
    $tid = $r.body.task.id

    $r = Invoke-Raw -Url $start.url -Method POST -Path "/tasks/$tid/status" -Token $start.token -Body @{ to = 'in-progress'; actor = 'test:ci' }
    Assert-Equal -Name "todo → in-progress → 200" -Expected 200 -Actual $r.status_code

    # Now attempt in-progress → done; the aborting hook should reject it.
    $r = Invoke-Raw -Url $start.url -Method POST -Path "/tasks/$tid/status" -Token $start.token -Body @{ to = 'done'; actor = 'test:ci' }
    Assert-Equal -Name "Aborting hook → 422 hook_aborted"           -Expected 422 -Actual $r.status_code
    Assert-Equal -Name "Response error code is hook_aborted"        -Expected 'hook_aborted' -Actual $r.body.error
    Assert-Equal -Name "Response names the failing hook"            -Expected 'enter-done' -Actual $r.body.failing_hook
    Assert-True  -Name "Response carries failing_message"           -Condition ($r.body.failing_message -match 'verify says no')
    Assert-Equal -Name "Response reverted_to = in-progress"         -Expected 'in-progress' -Actual $r.body.reverted_to

    # Disk state: task is back to in-progress.
    $r = Invoke-Raw -Url $start.url -Method GET -Path "/tasks/$tid" -Token $start.token
    Assert-Equal -Name "After abort: GET returns 200"               -Expected 200 -Actual $r.status_code
    Assert-Equal -Name "After abort: status reverted to in-progress" -Expected 'in-progress' -Actual $r.body.task.status

    # #571: a done-transition abort leaves a breadcrumb under extensions.runner so
    # the task-runner can escalate to needs-input instead of burning retries.
    $blockAfterAbort = $null
    try { $blockAfterAbort = $r.body.task.extensions.runner.done_transition_block } catch { $blockAfterAbort = $null }
    Assert-True  -Name "#571 After abort: done_transition_block marker present" `
        -Condition ($null -ne $blockAfterAbort) `
        -Message "Expected extensions.runner.done_transition_block, got task: $($r.body.task | ConvertTo-Json -Depth 8 -Compress)"
    Assert-Equal -Name "#571 After abort: marker names the failing hook" -Expected 'enter-done' -Actual "$($blockAfterAbort.hook)"
    Assert-True  -Name "#571 After abort: marker carries the failing message" `
        -Condition ("$($blockAfterAbort.message)" -match 'verify says no')

    # Activity log carries hook_failed.
    $logPath = Get-ActivityLogPath -BotRoot $bot
    $hookFailedLines = 0
    Get-Content -LiteralPath $logPath | ForEach-Object {
        try {
            $obj = $_ | ConvertFrom-Json -ErrorAction Stop
            if ($obj.type -eq 'hook_failed' -and $obj.task_id -eq $tid) { $hookFailedLines++ }
        } catch { }
    }
    Assert-True -Name "activity.jsonl contains hook_failed for the task" -Condition ($hookFailedLines -ge 1)

    # Replace the aborter with an advisory hook; transition should now succeed.
    Remove-Item -LiteralPath (Join-Path $projectHookDir 'enter-done') -Recurse -Force
    New-HookFixture -Root $projectHookDir -Name 'enter-done' -Targets 'done' -AbortOnFailure $false `
        -ScriptBody '@{ Success = $true; Message = "advisory ok"; Duration = [TimeSpan]::Zero }'

    $r = Invoke-Raw -Url $start.url -Method POST -Path "/tasks/$tid/status" -Token $start.token -Body @{ to = 'done'; actor = 'test:ci' }
    Assert-Equal -Name "With non-aborting hook: in-progress → done → 200" -Expected 200 -Actual $r.status_code
    Assert-Equal -Name "Task status now done"                              -Expected 'done' -Actual $r.body.task.status
    Assert-True  -Name "Response includes hook_results"                    -Condition ($r.body.hook_results.Count -ge 1)

    # #571: a successful transition clears the stale hook-block breadcrumb.
    $blockAfterDone = $null
    try { $blockAfterDone = $r.body.task.extensions.runner.done_transition_block } catch { $blockAfterDone = $null }
    Assert-True -Name "#571 After successful done: done_transition_block marker cleared" `
        -Condition ($null -eq $blockAfterDone) `
        -Message "Expected marker cleared, got: $($blockAfterDone | ConvertTo-Json -Compress)"
} finally {
    if ($start) { Stop-DotbotRuntime -BotRoot $bot -Listener $start.listener -ErrorAction SilentlyContinue }
    try { Remove-Item -Recurse -Force (Split-Path -Parent $bot) } catch { }
}

Write-TestSummary -LayerName "Hooks"

if ((Get-TestResults).Failed -gt 0) { exit 1 } else { exit 0 }
