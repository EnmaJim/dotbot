# Issue #672: tests: canonicalize verify-hook CWD comparisons on macOS

| Field | Value |
|---|---|
| Repository | andresharpe/dotbot |
| State | OPEN |
| Labels | bug, NOW, STABLIZE |
| Opened | 2026-08-02 |
| Comments | 0 |

## What Is Reported

`tests/Test-Hooks.ps1` asserted the verify-hook working directory by comparing raw
path strings: the expected directory as spelled by `[System.IO.Path]::GetTempPath()`
in the parent process, against `(Get-Location).Path` as recorded by child `pwsh`
processes. Those two spellings can name the same physical directory differently
across a process boundary — on macOS the parent sees `/var/folders/...` while the
child reports `/private/var/folders/...`, because the kernel resolves the
`/var` → `/private/var` symlink for a process cwd. Raw string equality therefore
failed all five CWD scenario assertions even though every verify hook had run in
the intended directory. Windows has the equivalent hazard with 8.3 short-name
aliases (`C:\PROGRA~1` vs `C:\Program Files`).

The issue asks for canonicalization at the *test comparison boundary* only, plus
platform-specific regression coverage; production hook execution is explicitly
out of scope.

## Reproduction Path

1. The `#628` block in `tests/Test-Hooks.ps1` (starting at line 291) drives
   `src/runtime/Plugins/Hooks/Transitions/enter-done/script.ps1` five times, once
   per cwd-resolution scenario.
2. Each run goes through `Invoke-EnterDoneOutOfProcess`
   (`tests/Test-Hooks.ps1:376-444`), which writes a generated runner script and
   launches it as a fresh `pwsh -NoProfile -File` child from an arbitrary
   `$LaunchCwd` that defaults to `[System.IO.Path]::GetTempPath()`
   (`tests/Test-Hooks.ps1:398`).
3. The stub verify chain installed by `New-VerifyCwdStubBotRoot`
   (`tests/Test-Hooks.ps1:330-360`) appends `(Get-Location).Path` to a marker file
   once per hook — five lines total (`tests/Test-Hooks.ps1:347`).
4. `Assert-VerifyCwdMarker` (`tests/Test-Hooks.ps1:501-516`) compares those five
   recorded lines against the fixture directory path held by the parent process.
5. On macOS the parent's fixture path is `/var/folders/...` (from
   `New-Issue628FixtureDir`, `tests/Test-Hooks.ps1:324-328`) but the child records
   `/private/var/folders/...`. Pre-fix, step 4 was a raw `-eq` against
   `$ExpectedDir`, so both the "verify chain cwd" and the "cwd consistent" checks
   failed for all five scenarios.

## Cause

The original comparison in `Assert-VerifyCwdMarker` was raw string equality against
the unresolved expected path. Per `git show 3171560 -- tests/Test-Hooks.ps1`, the
pre-fix body was:

```powershell
Assert-Equal -Name "$Name`: verify chain cwd" -Expected $ExpectedDir -Actual ($lines | Select-Object -First 1) `
    -Message "Expected every stub to run in '$ExpectedDir', got: $($lines -join ', ')"
Assert-True -Name "$Name`: cwd consistent across the whole chain" `
    -Condition (@($lines | Select-Object -Unique).Count -eq 1)
```

Neither side was canonicalized, so any alias divergence introduced by crossing the
process boundary (macOS symlinked `/var`, Windows 8.3 short names, trailing
separators) produced a false failure.

That mechanism has since been replaced. `Resolve-Issue628CanonicalPath`
(`tests/Test-Hooks.ps1:446-499`) now canonicalizes both sides:

```powershell
$resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
```

- Windows (`tests/Test-Hooks.ps1:455-484`): `Add-Type` declares a P/Invoke to
  `kernel32!GetLongPathName`, then expands the path one existing component at a
  time from `[System.IO.Path]::GetPathRoot($resolved)`, so an 8.3 segment resolves
  even when a deeper child returns access-denied.
- macOS/Linux (`tests/Test-Hooks.ps1:485-497`): `Push-Location` into the resolved
  path and shell out to `/bin/pwd -P`, which follows symlinked path components —
  the filesystem-aware resolution the issue asked for, with no hard-coded
  `/private` prefix.
- Both branches finish with
  `[System.IO.Path]::TrimEndingDirectorySeparator($resolved)`
  (`tests/Test-Hooks.ps1:498`) to normalize trailing separators.

`Assert-VerifyCwdMarker` (`tests/Test-Hooks.ps1:509-515`) applies it to both sides
and keeps the raw recorded values in the failure message:

```powershell
$canonicalExpected = Resolve-Issue628CanonicalPath -Path $ExpectedDir
$canonicalLines = @($lines | ForEach-Object { Resolve-Issue628CanonicalPath -Path ([string]$_).Trim() })
Assert-Equal -Name "$Name`: verify chain cwd" -Expected $canonicalExpected -Actual ($canonicalLines | Select-Object -First 1) `
    -Message "Expected every stub to run in '$ExpectedDir' ('$canonicalExpected' canonical), got: $($lines -join ', ')"
Assert-True -Name "$Name`: cwd consistent across the whole chain" `
    -Condition (@($canonicalLines | Select-Object -Unique).Count -eq 1)
```

## Already Resolved

**The core comparison mechanism is already fixed** by commit
`3171560e99e9187583e333c88d3c8de0da17b7cd` ("feat(cli): add dotbot logs to view
activity and the last crash (#657)", 2026-08-03), one day after this issue was
opened. That commit's message states: *"Includes the canonical path regression fix
formerly proposed in #674."* It added `Resolve-Issue628CanonicalPath` (+55 lines)
and rewired `Assert-VerifyCwdMarker` to use it.

Two dedicated PRs both declare `Closes #672` and were **closed without merging**:

- PR #673 `test(hooks): canonicalize CWD paths across platforms` — CLOSED, `mergedAt: null`
- PR #674 `fix(tests): canonicalize hook CWD paths` — CLOSED, `mergedAt: null`

Because the fix rode in on #657 rather than on either linked PR, issue #672 was
never auto-closed. That is why it is still OPEN.

Requirements from the issue that current code satisfies:

- *Compare canonical filesystem locations, not raw path spellings* — done
  (`tests/Test-Hooks.ps1:509-515`).
- *Resolve `/var` and `/private/var` through filesystem-aware canonicalization; do
  not hard-code a `/private` prefix* — done via `/bin/pwd -P`
  (`tests/Test-Hooks.ps1:485-497`).
- *Expand Windows short/long aliases* — done via `GetLongPathName`
  (`tests/Test-Hooks.ps1:455-484`).
- *Keep canonicalization at the test comparison boundary; do not change production
  hook behavior* — satisfied; commit 3171560 touched no file under
  `src/runtime/Plugins/Hooks/`.
- *Retain useful failure diagnostics showing original and canonical values* — done
  (`tests/Test-Hooks.ps1:513`).
- *Verify chain records exactly five marker entries* — asserted at
  `tests/Test-Hooks.ps1:509`.
- *Existing CWD scenarios continue to cover all five cases* — present as Scenario 1
  (line 518, valid worktree), Scenario 1b (line 536, PSCustomObject provenance),
  Scenario 2 (line 556, stale worktree fallback), Scenario 3 (line 577,
  standalone `working_directory`), Scenario 4 (line 595, botRoot final fallback).
- *`pwsh tests/Test-Hooks.ps1` passes* — verified on Windows 11 in this worktree:
  **71 passed, 0 failed, 0 skipped / 71 total (19.7s)**.

## Still Outstanding

What remains is the issue's **"Required coverage"** section. The canonicalizer works
but is untested in its own right — `Resolve-Issue628CanonicalPath` appears exactly
3 times in the file, all three inside `Assert-VerifyCwdMarker`
(lines 510, 511, and its own definition at 446). It is only ever exercised
incidentally, on already-agreeing paths.

1. **No macOS `/var` vs `/private/var` regression test.** The issue requires a test
   that "exercises equivalent `/var/folders/...` and `/private/var/folders/...`
   paths and passes only after physical-path canonicalization." No such test
   exists. Today's five scenarios pass on Linux and Windows even with the
   canonicalizer removed, so nothing guards against the fix regressing.

2. **No Windows short/long alias coverage and no platform skip.** The issue
   requires 8.3 alias coverage "with a safe platform skip when they are not
   [available]." The test run reported `0 skipped`, and there is no skip logic
   anywhere in the `#628` block — confirming no such test exists. Note that
   `fsutil 8dot3name query C:` fails with `Error 5: Access is denied` without
   elevation on this machine, so the skip path is not merely theoretical and needs
   a non-elevated capability probe (e.g. attempt `GetShortPathName` on a created
   fixture and skip if it returns the long path unchanged).

3. **No negative test.** The issue requires that "a genuinely different directory
   must still fail the assertion; canonicalization must not become substring,
   suffix, or existence-only matching." Nothing currently asserts that
   `Resolve-Issue628CanonicalPath` maps two distinct directories to distinct
   values.

4. **Case-comparison inconsistency between the two assertions.** Verified on this
   machine under `pwsh`: `'C:\Temp\Foo' -eq 'C:\Temp\FOO'` is `True`
   (case-insensitive), but `@('C:\Temp\Foo','C:\Temp\FOO') | Select-Object -Unique`
   yields **2** items (case-sensitive). So `Assert-Equal` at
   `tests/Test-Hooks.ps1:512` is case-insensitive while the consistency check at
   `tests/Test-Hooks.ps1:515` is case-sensitive. The two disagree on what "same
   directory" means. It does not fire today because all five stubs record the same
   `(Get-Location).Path` from a single `Push-Location`, so casing is always
   identical — but the issue explicitly asks to "use Windows-appropriate case
   comparison," and this is the one comparison rule still unaddressed. The
   case-insensitive `-eq` is also laxer than Linux's case-sensitive filesystem,
   which cuts against requirement 3 above.

5. **POSIX branch silently falls back.** `tests/Test-Hooks.ps1:494-496` guards on
   `if ($physicalExit -eq 0 -and $physical)`; when `/bin/pwd -P` fails, `$resolved`
   is used unchanged with no diagnostic. The issue states "paths that cannot be
   resolved must fail clearly rather than silently falling back to a weaker
   comparison." The `Resolve-Path -ErrorAction Stop` at line 454 does fail loudly
   (and `$ErrorActionPreference = "Stop"` at `tests/Test-Hooks.ps1:31` with no
   top-level catch means such a throw aborts the remainder of the file rather than
   recording a single clean failure) — but the `pwd -P` failure path does not.

6. **Duplicated, weaker canonicalizers elsewhere in the test suite.** Not required
   by this issue, but relevant if the next phase considers extracting a shared
   helper into `tests/Test-Helpers.psm1`:
   - `tests/Test-MockHarnessProviders.ps1:89-101` — `Get-CanonicalCwd`; uses
     `.Path` instead of `.ProviderPath`, has no Windows 8.3 branch, and
     interpolates `$resolved` into a `/bin/sh -c` string.
   - `tests/Test-MockClaude.ps1:297-307` — a verbatim copy of the same function.
   - `tests/Test-Helpers.psm1:341-343` — `New-TestProject` still does exactly what
     the issue forbids:
     `if ($IsMacOS -and $tempDir.StartsWith('/var/')) { $tempDir = '/private' + $tempDir }`.
     This is outside the verify-hook comparison boundary #672 scopes, so it is not
     in scope as written, but it is the same defect class.

Remaining verification gates named by the issue and not yet run in this phase:
PowerShell parser/structure and process-dispatch tests, `pwsh tests/Run-Tests.ps1`
layers 1-3, and the macOS/Ubuntu/Windows CI jobs. Only `tests/Test-Hooks.ps1` was
executed here (passing), and this is a locate-only phase.

## Affected Files

- `tests/Test-Hooks.ps1` — Layer 1 hooks test file; holds the `#628` verify-chain
  cwd block (lines 291-609), `Resolve-Issue628CanonicalPath` (446-499),
  `Assert-VerifyCwdMarker` (501-516) and the five CWD scenarios. This is where the
  missing macOS/Windows/negative coverage belongs.
- `tests/Test-Helpers.psm1` — shared test module; `Assert-Equal` (146-161) supplies
  the case-insensitive `-eq` used by the cwd assertion, and `New-TestProject`
  (341-343) contains the hard-coded `/private` prefix.
- `tests/Test-MockHarnessProviders.ps1` — duplicate `Get-CanonicalCwd` (89-101), a
  candidate consumer if a shared helper is extracted.
- `tests/Test-MockClaude.ps1` — second verbatim copy of `Get-CanonicalCwd`
  (297-307).
- `tests/Run-Tests.ps1` — layer orchestrator; runs `Test-Hooks.ps1` in layer 1 and
  defines the layers 1-3 gate the issue requires.
- `src/runtime/Plugins/Hooks/Transitions/enter-done/script.ps1` — the production
  hook under test. Read-only for this issue: canonicalization must stay in the
  test layer.
