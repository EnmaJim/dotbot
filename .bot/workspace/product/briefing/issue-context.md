# Issue #672: tests: canonicalize verify-hook CWD comparisons on macOS

| Field | Value |
|---|---|
| Repository | andresharpe/dotbot |
| State | OPEN |
| Labels | bug, NOW, STABLIZE |
| Opened | 2026-08-02 |
| Comments | 0 |

## What Is Reported

`tests/Test-Hooks.ps1` asserts that the enter-done verify chain ran in an expected directory by
comparing the expected path string against paths recorded by child `pwsh` processes. Raw string
equality fails when the two spellings name the same physical directory — on macOS
`[System.IO.Path]::GetTempPath()` yields `/var/folders/...` while the child reports
`/private/var/folders/...` because `/var` is a symlink to `/private/var`. Windows carries the
equivalent risk via 8.3 short-name aliases (`C:\PROGRA~1` vs `C:\Program Files`). The issue asks for
filesystem-aware canonicalization at the *test comparison boundary only*, with production hook
behaviour left untouched.

## Reproduction Path

1. `pwsh tests/Test-Hooks.ps1` on macOS.
2. The `#628: verify chain cwd resolution` block (`tests/Test-Hooks.ps1:291-607`) builds a temp
   fixture under `[System.IO.Path]::GetTempPath()` (`New-Issue628FixtureDir`,
   `tests/Test-Hooks.ps1:324-328`) and stubs all five framework verify scripts so each one appends
   `(Get-Location).Path` to a marker file (`New-VerifyCwdStubBotRoot`,
   `tests/Test-Hooks.ps1:330-355`).
3. `Invoke-EnterDoneOutOfProcess` (`tests/Test-Hooks.ps1:377-444`) runs the real
   `src/runtime/Plugins/Hooks/Transitions/enter-done/script.ps1` in a fresh `pwsh` child.
4. That child's `Push-Location -LiteralPath $verifyCwd`
   (`src/runtime/Plugins/Hooks/Transitions/enter-done/script.ps1:139`) makes `(Get-Location).Path`
   report the symlink-resolved spelling `/private/var/folders/...`.
5. `Assert-VerifyCwdMarker` compared that against the parent's `/var/folders/...` expectation, so all
   five CWD scenario assertions failed even though every hook ran in the intended directory.

## Cause

The defect was in `Assert-VerifyCwdMarker`, which compared path *spellings*. The pre-fix body was:

```powershell
Assert-Equal -Name "$Name`: verify chain cwd" -Expected $ExpectedDir -Actual ($lines | Select-Object -First 1) `
    -Message "Expected every stub to run in '$ExpectedDir', got: $($lines -join ', ')"
Assert-True -Name "$Name`: cwd consistent across the whole chain" `
    -Condition (@($lines | Select-Object -Unique).Count -eq 1)
```

`$ExpectedDir` is derived from `GetTempPath()` in the parent process; `$lines` are
`(Get-Location).Path` values written by child processes after `Push-Location`. Nothing reconciled the
two spellings.

The current code canonicalizes both sides. `Resolve-Issue628CanonicalPath`
(`tests/Test-Hooks.ps1:446-499`) resolves via `Resolve-Path ... .ProviderPath`, then:

- Windows (`tests/Test-Hooks.ps1:453-483`): P/Invokes `kernel32!GetLongPathName` segment-by-segment
  from `[System.IO.Path]::GetPathRoot`, expanding 8.3 aliases and keeping each successful prefix.
- POSIX (`tests/Test-Hooks.ps1:484-496`): `Push-Location` then `& /bin/pwd -P`, which follows
  symlinked components and so maps `/var/folders/...` onto `/private/var/folders/...` without
  hard-coding a `/private` prefix, exactly as the issue required.
- Both: `[System.IO.Path]::TrimEndingDirectorySeparator` (`tests/Test-Hooks.ps1:498`).

`Assert-VerifyCwdMarker` (`tests/Test-Hooks.ps1:501-516`) now compares canonical values on both
sides:

```powershell
$canonicalExpected = Resolve-Issue628CanonicalPath -Path $ExpectedDir
$canonicalLines = @($lines | ForEach-Object { Resolve-Issue628CanonicalPath -Path ([string]$_).Trim() })
```

## Already Resolved

**The core defect is fixed.** Commit `3171560` — *"feat(cli): add dotbot logs to view activity and
the last crash (#657)"*, 2026-08-03 — added `Resolve-Issue628CanonicalPath` and rewired
`Assert-VerifyCwdMarker` (+60/-3 in `tests/Test-Hooks.ps1`). Its message says: *"Includes the
canonical path regression fix formerly proposed in #674."* The fix was tracked under #674, so #672
was never closed even though the same ground was covered. No commit in the repository references
#672.

Verified as satisfied against the current tree:

- Comparison is on canonical filesystem locations, not raw spellings
  (`tests/Test-Hooks.ps1:510-511`).
- macOS `/var` ↔ `/private/var` resolves through `/bin/pwd -P`, not a hard-coded string prefix
  (`tests/Test-Hooks.ps1:484-496`).
- Windows short/long alias expansion via `GetLongPathName` (`tests/Test-Hooks.ps1:453-483`).
- Production hook execution unchanged — `enter-done/script.ps1` was not touched by `3171560`;
  canonicalization lives only in the test file.
- The chain still records exactly five markers (`tests/Test-Hooks.ps1:509`).
- All five CWD scenarios remain: valid worktree (`:518`), PSCustomObject provenance (`:536`), stale
  worktree fallback (`:556`), standalone `working_directory` (`:577`), botRoot final fallback
  (`:595`).
- `pwsh tests/Test-Hooks.ps1` **passes on Windows** — verified this session: 71 passed, 0 failed,
  0 skipped, 24.1s, including all 12 CWD-scenario assertions.

## Still Outstanding

The behaviour is fixed; what remains is the issue's **"Required coverage"** section plus three
correctness gaps in the canonicalizer itself.

**1. No dedicated macOS alias test.** The issue requires *"a macOS test [that] exercises equivalent
`/var/folders/...` and `/private/var/folders/...` paths and passes only after physical-path
canonicalization."* `Resolve-Issue628CanonicalPath` is referenced only at
`tests/Test-Hooks.ps1:510` and `:511` — never directly asserted. Nothing in the repo verifies the
two spellings canonicalize equal, so the fix has no regression guard and would still pass if the
helper were gutted on a Windows-only run.

**2. No Windows short/long alias test.** The issue requires coverage exercising 8.3 aliases *"when
available, with a safe platform skip when they are not."* No test constructs a `PROGRA~1`-style
alias; nothing exercises the `GetLongPathName` branch deliberately.

**3. No negative test.** Acceptance criterion: *"A genuinely different directory must still fail the
assertion; canonicalization must not become substring, suffix, or existence-only matching."* No test
feeds `Assert-VerifyCwdMarker` a mismatched directory to prove it still fails.

**4. Unresolvable paths silently weaken the comparison** — violates *"Paths that cannot be resolved
must fail clearly rather than silently falling back to a weaker comparison."* Two silent fallbacks:

- POSIX (`tests/Test-Hooks.ps1:493-495`): if `/bin/pwd -P` exits non-zero, `$resolved` keeps its
  non-physical spelling and the function returns it as if canonical. On macOS that reinstates the
  exact `/var` vs `/private/var` mismatch with no signal.
- Windows (`tests/Test-Hooks.ps1:478-482`): if `GetLongPathName` fails for a segment,
  `$expanded = $candidate` retains the short spelling. The in-code comment claims this *"still gives
  both aliases the same canonical spelling"* — true only when the call succeeds; on failure a
  short-spelled path and a long-spelled path stay unequal.

Separately, `Resolve-Path -ErrorAction Stop` (`tests/Test-Hooks.ps1:451`) under the file's
`$ErrorActionPreference = "Stop"` (`tests/Test-Hooks.ps1:31`) throws a terminating error from inside
`Assert-VerifyCwdMarker`. The scenario blocks use `try/finally` with no `catch`, so it unwinds past
`Write-TestSummary` (`tests/Test-Hooks.ps1:739`) and aborts the remaining suite with a raw exception
instead of a recorded assertion failure.

**5. Inconsistent case semantics** — the issue requires *"Windows-appropriate case comparison."* The
two assertions in `Assert-VerifyCwdMarker` use opposite case rules (confirmed empirically on
PowerShell 7.6.5: `'/tmp/Foo' -eq '/tmp/foo'` → `True`, while
`@('/tmp/Foo','/tmp/foo') | Select-Object -Unique` → 2 items):

- `tests/Test-Hooks.ps1:512` → `Assert-Equal` → `-eq` (`tests/Test-Helpers.psm1:155`) is
  case-**insensitive**. Correct for Windows, but on Linux `/tmp/Foo` and `/tmp/foo` are distinct
  directories that would compare equal — a genuinely different directory passing the assertion,
  against criterion 4.
- `tests/Test-Hooks.ps1:515` → `Select-Object -Unique` is case-**sensitive**. Correct for Linux, but
  on Windows two markers differing only in drive-letter or segment casing would spuriously fail
  "cwd consistent across the whole chain". `GetLongPathName` returns on-disk casing for existing
  components, but `[System.IO.Path]::GetPathRoot` (`tests/Test-Hooks.ps1:473`) is not
  case-normalized, so `c:\` vs `C:\` survives.

**6. Diagnostics incomplete** — the issue asks to *"retain useful failure diagnostics showing the
original recorded paths **and** the canonical values used for comparison."* `tests/Test-Hooks.ps1:513`
reports `$ExpectedDir`, `$canonicalExpected` and the raw `$lines`, but never `$canonicalLines`; the
consistency assertion (`tests/Test-Hooks.ps1:514-515`) carries no `-Message` at all, so a failure
prints only pass/fail.

**Not yet verified this session** (Windows host only): `pwsh tests/Run-Tests.ps1` layers 1-3, and the
macOS / Ubuntu CI jobs the issue lists as merge gates. `Test-Hooks.ps1` runs as part of layer 1
(`tests/Run-Tests.ps1:144`).

## Affected Files

- `tests/Test-Hooks.ps1` — the only file needing change. `Resolve-Issue628CanonicalPath` (446-499)
  is the canonicalizer to harden; `Assert-VerifyCwdMarker` (501-516) is the comparison boundary; the
  five CWD scenarios (518-607) are the consumers; new alias and negative tests belong here.
- `tests/Test-Helpers.psm1` — `Assert-Equal` (146-161) supplies the case-insensitive `-eq` behind
  gap 5; any case-explicit comparison helper would land here.
- `src/runtime/Plugins/Hooks/Transitions/enter-done/script.ps1` — produces the recorded paths via
  `Push-Location -LiteralPath $verifyCwd` (139) after resolving worktree → `working_directory` →
  botRoot (93-129). Read-only context: the issue explicitly forbids changing production hook
  behaviour here.
- `tests/Run-Tests.ps1` — layer 1 runner that invokes `Test-Hooks.ps1` (144).
