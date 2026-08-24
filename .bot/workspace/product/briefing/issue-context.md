# Issue #672: tests: canonicalize verify-hook CWD comparisons on macOS

| Field | Value |
|---|---|
| Repository | andresharpe/dotbot |
| State | OPEN |
| Labels | bug, NOW, STABLIZE |
| Opened | 2026-08-02 |
| Comments | 0 |

## What Is Reported

`tests/Test-Hooks.ps1` asserted the verify-hook working directory by comparing raw path
strings: the expected directory computed in the parent process against the
`(Get-Location).Path` values recorded by child `pwsh` processes. Those two spellings can
name the same physical directory differently — on macOS `[System.IO.Path]::GetTempPath()`
returns `/var/folders/...` while the child's `getcwd()` reports `/private/var/folders/...`,
because `/var` is a symlink to `/private/var`. Raw string equality therefore failed the
five CWD scenario assertions even though every hook ran in the intended directory. Windows
carries the equivalent risk through 8.3 short-name aliases (`C:\PROGRA~1` vs
`C:\Program Files`).

The issue asks for canonicalization at the *test comparison boundary* only, plus dedicated
coverage proving the macOS and Windows alias cases, and explicitly forbids changing
production hook execution behaviour.

## Reproduction Path

1. `New-Issue628FixtureDir` (`tests/Test-Hooks.ps1:325`) builds the fixture under
   `[System.IO.Path]::GetTempPath()` — on macOS that is `/var/folders/...`.
2. `New-VerifyCwdStubBotRoot` (`tests/Test-Hooks.ps1:330-349`) writes five stub verify
   hooks that each append `(Get-Location).Path` to a marker file.
3. `Invoke-EnterDoneOutOfProcess` (`tests/Test-Hooks.ps1:398-444`) spawns
   `pwsh -NoProfile -File $RunnerPath`, which runs `Invoke-Hook` for the
   `in-progress -> done` transition, so the five stubs execute in a child process.
4. `Assert-VerifyCwdMarker` (`tests/Test-Hooks.ps1:501-516`) reads the marker file and
   compares each recorded line against the expected directory.
5. Pre-fix, step 4 compared `/var/folders/...` (parent's spelling) with
   `/private/var/folders/...` (kernel's spelling in the child) and reported a mismatch for
   all five scenarios.

## Cause

The defect was in the comparison at step 4, not in hook dispatch. The current code has
already replaced the raw comparison with a filesystem-aware canonicalizer.

`tests/Test-Hooks.ps1:446-499` — `Resolve-Issue628CanonicalPath`:

```powershell
function Resolve-Issue628CanonicalPath {
    # Compare filesystem locations rather than their textual aliases.
    # GetLongPathName expands Windows short-name segments. On POSIX, pwd -P
    # follows symlinked path components (notably macOS
    # /var -> /private/var) to match the cwd reported by child pwsh.
    param([Parameter(Mandatory)] [string]$Path)

    $resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
```

- Windows branch (`:454-484`): P/Invokes `kernel32!GetLongPathName` via an inline
  `Add-Type` shim and expands **one existing component at a time** from
  `[System.IO.Path]::GetPathRoot($resolved)` outwards, keeping each successful prefix
  expansion. The per-segment loop exists because `GetLongPathName` can return access-denied
  for a deep child even when an earlier 8.3 segment (e.g. the user profile) is resolvable.
- POSIX branch (`:485-495`): `Push-Location` into the resolved path and shell out to
  `/bin/pwd -P`, which follows symlinked components — this is what collapses
  `/var/folders/...` onto `/private/var/folders/...` without hard-coding a `/private`
  prefix, as the issue required.
- Line `:498` normalizes the trailing separator via
  `[System.IO.Path]::TrimEndingDirectorySeparator`.

`tests/Test-Hooks.ps1:501-516` — `Assert-VerifyCwdMarker` applies it on both sides and
keeps the diagnostics the issue asked for:

```powershell
    Assert-Equal -Name "$Name`: verify chain ran (5 stub hooks recorded cwd)" -Expected 5 -Actual $lines.Count
    $canonicalExpected = Resolve-Issue628CanonicalPath -Path $ExpectedDir
    $canonicalLines = @($lines | ForEach-Object { Resolve-Issue628CanonicalPath -Path ([string]$_).Trim() })
    Assert-Equal -Name "$Name`: verify chain cwd" -Expected $canonicalExpected -Actual ($canonicalLines | Select-Object -First 1) `
        -Message "Expected every stub to run in '$ExpectedDir' ('$canonicalExpected' canonical), got: $($lines -join ', ')"
    Assert-True -Name "$Name`: cwd consistent across the whole chain" `
        -Condition (@($canonicalLines | Select-Object -Unique).Count -eq 1)
```

Production hook dispatch was not touched — the change is confined to the test file.

## Already Resolved

**Most of the required behaviour is already in `main`.** The canonicalization landed in
commit `3171560` ("feat(cli): add `dotbot logs` to view activity and the last crash
(#657)", 2026-08-03, PR #663), whose commit body states: *"Includes the canonical path
regression fix formerly proposed in #674."* Verified with
`git log -S'Resolve-Issue628CanonicalPath' --oneline -- tests/Test-Hooks.ps1` and
`git log -S'GetLongPathName' --oneline`, both of which return only `3171560`.
`git merge-base --is-ancestor 3171560 HEAD` confirms it is in the current branch.

The two dedicated PRs for this issue were both **closed without merging** — PR #673
("test(hooks): canonicalize CWD paths across platforms", closed 2026-08-02T22:16Z) and
PR #674 ("fix(tests): canonicalize hook CWD paths", closed 2026-08-02T23:08Z) — each
touching only `tests/Test-Hooks.ps1`. The work was folded into #663 instead, which is why
#672 is still open despite the code being in place.

Satisfied by current code:

- Canonical filesystem comparison instead of raw spellings — `:446-499`, `:510-515`.
- macOS `/var` <-> `/private/var` resolved via filesystem-aware `/bin/pwd -P`, with no
  hard-coded `/private` prefix — `:485-495`.
- Windows short/long alias expansion via `GetLongPathName` — `:454-484`.
- Separator / trailing-separator normalization — `:498`.
- Canonicalization confined to the test comparison boundary; no production hook change.
- Failure diagnostics retain both the original recorded paths and the canonical value —
  the `-Message` on `:513`.
- Exactly five marker entries still asserted — `:509`.
- All five markers must canonicalize to one directory — `:514-515`.
- Comparison is still full-path equality, not substring/suffix/existence matching — `:512`.
- All five CWD scenarios remain in place: Scenario 1 valid worktree (`:531`), Scenario 1b
  alternate `PSCustomObject` provenance shape (`:551`), Scenario 2 stale worktree fallback
  (`:572`), Scenario 3 standalone `working_directory` (`:590`), Scenario 4 final `botRoot`
  fallback (`:606`).
- `pwsh tests/Test-Hooks.ps1` passes — executed in this worktree:
  **71 passed, 0 failed, 0 skipped / 71 total (20.7s), exit 0** (Windows 11).

## Still Outstanding

1. **The two "Required coverage" tests do not exist.** `Resolve-Issue628CanonicalPath` is
   referenced only at `tests/Test-Hooks.ps1:510` and `:511` — there is no test that
   exercises the canonicalizer directly. Specifically missing:
   - a macOS test feeding equivalent `/var/folders/...` and `/private/var/folders/...`
     paths and asserting they canonicalize to the same value (i.e. a test that would fail
     without physical-path canonicalization);
   - Windows coverage of short/long 8.3 aliases when available, with a safe platform skip
     when 8.3 name creation is disabled. A repo-wide grep for `PROGRA~`, `GetShortPathName`
     and `8.3` finds only the explanatory comments at `:448` and `:469`, no assertions.

   Today the alias handling is only exercised incidentally, and only on whichever platform
   CI happens to run — on Windows CI runners the temp path may not contain an 8.3 segment
   at all, so the `GetLongPathName` loop can go entirely untested.

2. **Case comparison is not platform-aware.** `Assert-Equal`
   (`tests/Test-Helpers.psm1:146-161`) compares with PowerShell `-eq`, and `:514` uses
   `Select-Object -Unique`; both are **case-insensitive on every platform**. That is
   Windows-appropriate but wrong on Linux, where `/tmp/Foo` and `/tmp/foo` are genuinely
   different directories yet would compare equal — weakening the "a genuinely different
   directory must still fail" criterion. The issue asks for "Windows-appropriate case
   comparison", implying the ordinal/case-sensitive form off Windows.

3. **Residual soft fallbacks inside the canonicalizer.** Both platform branches fall back
   to a less-canonical spelling rather than failing: `:479-483` keeps `$candidate` when
   `GetLongPathName` returns 0 or overflows, and `:493-495` keeps the `Resolve-Path` result
   when `/bin/pwd -P` exits non-zero. Neither can turn a mismatch into a false pass (both
   sides get the same treatment, so aliases would still differ and fail loudly), but they
   do not "fail clearly" either. The only hard failure path is
   `Resolve-Path -ErrorAction Stop` at `:453`, which — under the file's top-level
   `$ErrorActionPreference = "Stop"` (`:31`) — aborts the whole script before
   `Write-TestSummary`, rather than reporting a single named failed assertion. Worth
   deciding whether that is the intended "fail clearly" shape.

4. **Cross-platform CI confirmation.** The required macOS / Ubuntu / Windows CI jobs, plus
   `pwsh tests/Run-Tests.ps1` layers 1-3 and the parser/structure and process-dispatch
   suites, have not been run here — only `tests/Test-Hooks.ps1` on Windows. The macOS leg
   is the one the issue is actually about and remains unverified in this worktree.

5. **Three near-duplicate canonicalizers now exist in the test tree**, which the next phase
   should consider consolidating: `Resolve-Issue628CanonicalPath`
   (`tests/Test-Hooks.ps1:446`), `Get-CanonicalCwd`
   (`tests/Test-MockHarnessProviders.ps1:89-98`), and a verbatim inline copy of the latter
   (`tests/Test-MockClaude.ps1:297-307`). The two `Get-CanonicalCwd` copies are weaker —
   they use `.Path` rather than `.ProviderPath`, have no Windows long-path expansion, and
   interpolate the path into `/bin/sh -c "cd ... && pwd -P"` instead of using
   `Push-Location`.

## Affected Files

- `tests/Test-Hooks.ps1` — the file the issue is about; holds the canonicalizer
  (`:446-499`), the assertion helper (`:501-516`), the fixture/stub builders (`:325-349`),
  the out-of-process runner (`:398-444`) and the five CWD scenarios (`:518-609`). This is
  where the missing macOS/Windows alias coverage belongs.
- `tests/Test-Helpers.psm1` — `Assert-Equal` (`:146-161`) and `Assert-True`; the
  case-insensitive `-eq` comparison lives here, so any platform-aware case handling either
  changes this shared helper or is done at the call site in `Test-Hooks.ps1`.
- `tests/Test-MockHarnessProviders.ps1` — independent `Get-CanonicalCwd` (`:89-98`) plus
  the explanatory comments at `:111-123`; consolidation candidate.
- `tests/Test-MockClaude.ps1` — inline duplicate of `Get-CanonicalCwd` (`:297-307`);
  consolidation candidate.
- `tests/Run-Tests.ps1` — layer 1-3 driver named in the acceptance criteria; the entry
  point for the required verification run.
