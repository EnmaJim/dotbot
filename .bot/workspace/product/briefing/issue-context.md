# Issue #672: tests: canonicalize verify-hook CWD comparisons on macOS

| Field | Value |
|---|---|
| Repository | andresharpe/dotbot |
| State | OPEN |
| Labels | bug, NOW, STABLIZE |
| Opened | 2026-08-02 |
| Comments | 0 |

## What Is Reported

`tests/Test-Hooks.ps1` asserts that the `enter-done` verify chain ran in an expected directory by string-comparing an expected path against the working directories recorded by child `pwsh` processes. Those two strings can spell the same physical directory differently across a process boundary — most notably on macOS, where `[System.IO.Path]::GetTempPath()` yields `/var/folders/...` but a child process reports `/private/var/folders/...` because `/var` is a symlink to `/private/var`. Raw equality therefore fails the five CWD scenario assertions even though every hook ran in the intended directory. Windows carries the equivalent risk via 8.3 short-name aliases (`C:\PROGRA~1` vs `C:\Program Files`).

## Reproduction Path

1. Run `pwsh tests/Test-Hooks.ps1` on macOS.
2. The `#628` block (`tests/Test-Hooks.ps1:291-616`) creates fixture directories under `[System.IO.Path]::GetTempPath()` — `New-Issue628FixtureDir`, `tests/Test-Hooks.ps1:324-328`.
3. Each of the five verify stubs appends `(Get-Location).Path` to a marker file from inside a freshly spawned `pwsh` child (stub body at `tests/Test-Hooks.ps1:347`).
4. The OS resolves symlinks for a process's current directory, so the child records `/private/var/folders/...` while the test's expected value is still the unresolved `/var/folders/...`.
5. `Assert-VerifyCwdMarker` compares the two. Under raw string equality the scenario assertions fail on macOS while passing on Linux and Windows.

## Cause

The comparison boundary is `Assert-VerifyCwdMarker` at `tests/Test-Hooks.ps1:501-517`. It reads the marker lines, then compares them to the expected directory (lines 510-515):

```powershell
$canonicalExpected = Resolve-Issue628CanonicalPath -Path $ExpectedDir
$canonicalLines = @($lines | ForEach-Object { Resolve-Issue628CanonicalPath -Path ([string]$_).Trim() })
Assert-Equal -Name "$Name`: verify chain cwd" -Expected $canonicalExpected -Actual ($canonicalLines | Select-Object -First 1) `
    -Message "Expected every stub to run in '$ExpectedDir' ('$canonicalExpected' canonical), got: $($lines -join ', ')"
```

The mechanism the issue describes — raw string equality at this boundary — **is no longer present in the code**. Both sides are now passed through `Resolve-Issue628CanonicalPath` (`tests/Test-Hooks.ps1:446-499`), which:

- resolves through the provider first, failing hard on an unresolvable path — `$resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath` (`tests/Test-Hooks.ps1:453`);
- on Windows, P/Invokes `GetLongPathName` segment-by-segment to expand 8.3 aliases, keeping each successful prefix expansion so an access-denied result on a deep child does not discard an already-expanded parent (`tests/Test-Hooks.ps1:454-484`);
- on macOS/Linux, `Push-Location`s into the directory and shells out to `/bin/pwd -P`, which follows symlinked components and so collapses `/var` to `/private/var` without hard-coding the `/private` prefix (`tests/Test-Hooks.ps1:485-496`);
- normalizes the trailing separator via `[System.IO.Path]::TrimEndingDirectorySeparator($resolved)` (`tests/Test-Hooks.ps1:498`).

Comparison remains exact equality on canonical values, so a genuinely different directory still fails — it never degrades to substring, suffix, or existence matching.

## Already Resolved

The core defect is fixed on `main`. `Resolve-Issue628CanonicalPath` — including the `GetLongPathName` P/Invoke and the `/bin/pwd -P` POSIX branch — was introduced by commit `3171560` (`feat(cli): add dotbot logs to view activity and the last crash (#657)`, 2026-08-03 01:24 +0200), which landed roughly four hours *after* issue #672 was filed (2026-08-02 21:29Z). Verified with `git log -S'Resolve-Issue628CanonicalPath'` and `git log -S'GetLongPathName'`, both of which return only that commit.

Note on provenance: the two PRs opened directly against this issue — **#673** (`test(hooks): canonicalize CWD paths across platforms`) and **#674** (`fix(tests): canonicalize hook CWD paths`), both stating "Closes #672" — were **closed without merging** (`mergedAt: null`). The fix reached `main` by way of the unrelated #657 branch instead, which is why the issue is still open: nothing ever auto-closed it.

Against the issue's stated requirements, these are satisfied by current code:

- Compare canonical filesystem locations, not raw spellings — satisfied (`tests/Test-Hooks.ps1:510-511`).
- macOS `/var` equivalent to `/private/var` via filesystem-aware canonicalization, no hard-coded `/private` prefix — satisfied (`tests/Test-Hooks.ps1:485-496`).
- Windows short/long alias expansion — satisfied (`tests/Test-Hooks.ps1:454-484`).
- Canonicalization confined to the test comparison boundary; no production hook behavior changed — satisfied (the function lives in the test file only; `src/runtime/Plugins/Hooks/Transitions/enter-done/script.ps1` is untouched by it).
- Failure diagnostics retain the original recorded paths alongside the canonical value — satisfied (the `-Message` at `tests/Test-Hooks.ps1:513` prints both `$ExpectedDir` and `$canonicalExpected` plus the raw `$lines`).
- Five marker entries asserted — satisfied (`tests/Test-Hooks.ps1:509`).
- All five markers canonicalize to one consistent directory — satisfied (`tests/Test-Hooks.ps1:514-515`).
- A different directory still fails; no weakened matching — satisfied (exact `Assert-Equal` on canonical values).
- Existing CWD scenarios still cover valid worktree, alternate provenance shape, stale-worktree fallback, standalone working-directory, and final fallback — satisfied (Scenarios 1, 1b, 2, 3, 4 at `tests/Test-Hooks.ps1:518`, `536`, `556`, `577`, `595`).
- `pwsh tests/Test-Hooks.ps1` passes — **verified by running it on this branch: 71 passed, 0 failed, 0 skipped (19.7s)**.

## Still Outstanding

The behavior is fixed; what remains is the issue's explicit **Required coverage** list. These are gaps confirmed by grep, not speculation:

1. **No dedicated macOS alias test.** The issue requires "a macOS test [that] exercises equivalent `/var/folders/...` and `/private/var/folders/...` paths and passes only after physical-path canonicalization." No such test exists — `grep -n "private/var" tests/Test-Hooks.ps1` matches only the explanatory comment at line 450. The current scenarios exercise canonicalization only incidentally, and only when the host happens to be macOS; on Linux and Windows the `/var` case is never exercised at all, so a regression in the POSIX branch would go unnoticed on the other two CI legs.
2. **No dedicated Windows 8.3 alias test.** The issue requires coverage that "exercises short/long aliases when 8.3 aliases are available, with a safe platform skip when they are not." No such test and no skip path exists — `Test-Hooks.ps1` currently reports `0 skipped`, and the only `skip` matches in the file refer to the unrelated `enter-skipped` transition hook.
3. **No negative test.** The criterion "a genuinely different directory must still fail the assertion; canonicalization must not become substring, suffix, or existence-only matching" holds by construction today, but nothing pins it. A future loosening of the comparison would not be caught.
4. **Worth deciding, not clearly in scope:** the POSIX branch silently keeps the un-canonicalized `$resolved` when `/bin/pwd -P` fails (`tests/Test-Hooks.ps1:493-495` guards on `$physicalExit -eq 0 -and $physical`). That is a quiet fall-back to a weaker comparison, which sits in tension with the criterion "paths that cannot be resolved must fail clearly rather than silently falling back." The `Resolve-Path -ErrorAction Stop` at line 453 does fail loudly, so the only exposure is a `pwd -P` failure on an otherwise-resolvable directory — rare, but currently silent.
5. **Duplicated canonicalization logic.** `Get-CanonicalCwd` solves the same problem independently in `tests/Test-MockHarnessProviders.ps1:89` and again as a nested copy in `tests/Test-MockClaude.ps1:297`, while `tests/Test-Helpers.psm1:336` carries yet another comment about canonicalizing the macOS temp path. `Test-Helpers.psm1` exports no canonicalization helper (see its `Export-ModuleMember` list at line 900). Promoting one shared, exported helper is the natural home for the new coverage — a judgment call for the next phase, since the issue does not ask for it.

The remaining CI acceptance criteria (`pwsh tests/Run-Tests.ps1` layers 1-3; macOS, Ubuntu and Windows jobs green) can only be confirmed once the coverage above is added; locally only `Test-Hooks.ps1` was verified, on Windows.

## Affected Files

- `tests/Test-Hooks.ps1` — the only file the issue concerns. Holds `Resolve-Issue628CanonicalPath` (446-499), the `Assert-VerifyCwdMarker` comparison boundary (501-517), and the five CWD scenarios (518-616). New macOS/Windows alias coverage belongs here.
- `tests/Test-Helpers.psm1` — shared assertion/fixture module (`Assert-Equal`, `Assert-True`, `New-TestProject`); the natural home for a shared canonicalization helper and for any platform-skip assertion primitive.
- `tests/Test-MockHarnessProviders.ps1` — independent `Get-CanonicalCwd` at line 89; a de-duplication target.
- `tests/Test-MockClaude.ps1` — nested duplicate of `Get-CanonicalCwd` at line 297; same.
- `tests/Run-Tests.ps1` — layer runner referenced by the acceptance criteria; invokes `Test-Hooks.ps1`.
- `src/runtime/Plugins/Hooks/Transitions/enter-done/script.ps1` — the production hook under test. Read for context only; the issue explicitly forbids changing production behavior here.
