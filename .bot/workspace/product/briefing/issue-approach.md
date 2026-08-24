# Approach Options: Issue #672

## What Needs Solving

The core defect from #672 is already fixed: commit `3171560` added `Resolve-Issue628CanonicalPath`
(`tests/Test-Hooks.ps1:446-499`) and rewired `Assert-VerifyCwdMarker` (`:501-516`) so the
verify-chain CWD assertions compare canonical filesystem locations instead of raw path spellings,
resolving macOS `/var` vs `/private/var` through `/bin/pwd -P` and Windows 8.3 aliases through
`kernel32!GetLongPathName`. What remains is the issue's **"Required coverage"** section plus
correctness gaps in the canonicalizer: there is no test that exercises the macOS alias pair, none
that exercises the Windows short/long alias branch (with a platform skip), and none that proves a
genuinely different directory still fails; both platform branches silently fall back to a
non-canonical spelling when resolution fails (POSIX `:493-495`, Windows `:478-482`) instead of
failing clearly; `Resolve-Path -ErrorAction Stop` (`:451`) throws a terminating error from inside the
assertion that unwinds past `Write-TestSummary` and aborts the suite; the two assertions use opposite
case rules (`Assert-Equal`'s `-eq` is case-insensitive, `Select-Object -Unique` is case-sensitive);
and the diagnostics never print `$canonicalLines`, with the consistency assertion carrying no
`-Message` at all.

## Option A - Harden in place

**Change:** `tests/Test-Hooks.ps1` only.
- `Resolve-Issue628CanonicalPath`: make both platform branches fail loudly instead of degrading —
  POSIX raises when `/bin/pwd -P` exits non-zero or returns empty; Windows raises when
  `GetLongPathName` fails for a segment that exists on disk (a genuinely missing tail component stays
  a legitimate, documented non-expansion). Normalise the drive root casing so
  `[System.IO.Path]::GetPathRoot` output (`c:\` vs `C:\`) cannot leak into the comparison.
- `Assert-VerifyCwdMarker`: catch resolution failure and record it through `Write-TestResult -Status
  Fail` so the suite reaches `Write-TestSummary`; replace both comparisons with one platform-aware
  path comparer defined locally in this file (case-insensitive on Windows and macOS,
  case-sensitive on Linux) used for the expected-vs-actual assertion *and* the
  all-five-consistent assertion, so they can no longer disagree; extend both `-Message` strings to
  print raw recorded paths and canonical values.
- New `#672: canonical path comparison` block asserting the helper directly: macOS `/var/folders/...`
  vs `/private/var/folders/...` canonicalise equal (skip off-macOS via `Write-TestResult -Status
  Skip`); a Windows 8.3 alias built from a `PROGRA~1`-style short name canonicalises equal to its
  long spelling (skip when 8.3 generation is disabled or off-Windows); a genuinely different sibling
  directory still fails `Assert-VerifyCwdMarker`; and an unresolvable path produces a recorded
  failure rather than a thrown exception.

**Cost:** Roughly +120/-25 in one file. No new exports, no module surface change. Verifiable in one
`pwsh tests/Test-Hooks.ps1` run on Windows; the macOS assertion runs as a skip locally and for real
only in the macOS CI job.

**Risk:** Contained to this suite. The main hazards are self-inflicted: making a previously silent
POSIX fallback loud could surface a failure on a CI runner where `/bin/pwd` behaves unexpectedly, and
the negative test must assert a *recorded* failure without polluting the pass/fail tally — it needs
its own result bookkeeping (save `Get-TestResults`, invoke, assert the counter moved, restore) rather
than calling the assertion and hoping.

**Leaves open:** Canonicalisation stays private to `Test-Hooks.ps1` under an issue-628 name. Every
other suite that compares paths (`Test-Worktree.ps1`, `Test-Executor.ps1`,
`Test-DependencyPathResolution.ps1`, …) keeps using `Assert-Equal` on raw spellings with
case-insensitive `-eq`, so the same class of macOS/Windows alias failure can reappear elsewhere, and
`Test-Helpers.psm1:146-161` still offers no case-explicit comparison.

## Option B - Extract a shared path-comparison boundary

**Change:** `tests/Test-Helpers.psm1` + `tests/Test-Hooks.ps1`.
- Add to `Test-Helpers.psm1` and export: `Resolve-CanonicalPath` (the hardened canonicaliser from
  Option A, renamed and de-issue-scoped), `Assert-PathEqual` and `Assert-PathNotEqual` (canonicalise
  both sides, platform-appropriate case comparison, unresolvable input recorded as a clear failure
  via `Write-TestResult` and never thrown, diagnostics printing raw and canonical values).
- Delete `Resolve-Issue628CanonicalPath` from `Test-Hooks.ps1`; `Assert-VerifyCwdMarker` becomes a
  thin caller of `Assert-PathEqual` plus a consistency check over canonical values.
- Cover the helpers where they now live: a new `tests/Test-Helpers-Paths.ps1` (registered in
  `tests/Run-Tests.ps1` layer 1 alongside `Test-Hooks.ps1`) carrying the macOS alias test, the
  Windows 8.3 alias test with platform skip, the negative-directory test and the unresolvable-path
  test — so the guard sits next to the code it guards instead of inside the hooks suite.

**Cost:** Roughly +200/-60 across three files plus one new test file and a `Run-Tests.ps1` layer-1
registration. Larger review surface, and it adds a module export and a new suite to the layer-1 exit
code chain.

**Risk:** `Test-Helpers.psm1` is imported by roughly forty suites, so a mistake in the new module
code — a parse error, a name collision, an `$IsWindows`-dependent `Add-Type` executed at import time
— fails every layer at once rather than one suite. Adding `Test-Helpers-Paths.ps1` to layer 1 means a
flaky 8.3-alias probe can gate merges. Only Windows is verifiable this session, so the blast radius
of the module change is exactly the part that cannot be checked locally.

**Leaves open:** The reuse it enables is not actually taken up — existing suites keep their
`Assert-Equal` path comparisons until someone migrates them, so the wider defect class stays live in
practice while the change already carries the wider risk. It also stretches the issue's stated scope
("the *test comparison boundary only*") into a test-infrastructure refactor.

## Recommendation

**Option A.** The issue names `tests/Test-Hooks.ps1` as the only file needing change and explicitly
scopes the work to the test comparison boundary; all six outstanding gaps are satisfiable there.
Option B's payoff is reuse nobody has asked for, and it buys that by editing the module forty suites
import while we can only verify Windows locally — worse risk for a benefit that stays theoretical
until the other suites are migrated. If shared path assertions are wanted later, Option A's local
comparer lifts into `Test-Helpers.psm1` cleanly as a follow-up with the regression tests already in
place.

## Decision

**Selected: Option A - Harden in place (`tests/Test-Hooks.ps1` only).**

Operator answer, verbatim:

> **Q:** Should the remaining #672 coverage and canonicalizer hardening stay contained in tests/Test-Hooks.ps1, or be extracted into shared path-comparison helpers in tests/Test-Helpers.psm1 with their own layer-1 suite?
> **A:** A: Harden in place (tests/Test-Hooks.ps1 only)

This matches the recommendation. `tests/Test-Helpers.psm1` is **not** to be touched, no new
test file is to be added, and `tests/Run-Tests.ps1` is **not** to be re-registered. The
implementation phase must confine every edit to `tests/Test-Hooks.ps1`.

### What the next phase must build

All work lands in `tests/Test-Hooks.ps1`.

1. **Harden `Resolve-Issue628CanonicalPath`** (currently `:446-499`)
   - POSIX branch (`:493-495`): raise instead of degrading when `/bin/pwd -P` exits non-zero or
     returns empty. No silent fallback to the raw spelling.
   - Windows branch (`:478-482`): raise when `kernel32!GetLongPathName` fails for a segment that
     exists on disk. A genuinely missing tail component remains a legitimate non-expansion and must
     be documented as such in the helper.
   - Normalise drive-root casing so `[System.IO.Path]::GetPathRoot` output (`c:\` vs `C:\`) cannot
     leak into a comparison.

2. **Rewire `Assert-VerifyCwdMarker`** (currently `:501-516`)
   - Catch resolution failure and report it via `Write-TestResult -Status Fail` so the suite still
     reaches `Write-TestSummary`; `Resolve-Path -ErrorAction Stop` (`:451`) must no longer unwind the
     run.
   - Replace both comparisons with a single platform-aware path comparer defined locally in this
     file (case-insensitive on Windows and macOS, case-sensitive on Linux), used for the
     expected-vs-actual assertion *and* the all-five-consistent assertion, so the current
     `Assert-Equal` (`-eq`, case-insensitive) vs `Select-Object -Unique` (case-sensitive)
     disagreement is eliminated.
   - Extend both `-Message` strings to print the raw recorded paths and the canonical values; the
     consistency assertion currently carries no `-Message` at all.

3. **Add a `#672: canonical path comparison` test block** covering the issue's "Required coverage":
   - macOS `/var/folders/...` vs `/private/var/folders/...` canonicalise equal — skipped off-macOS
     via `Write-TestResult -Status Skip`.
   - A Windows 8.3 alias (e.g. a `PROGRA~1`-style short name) canonicalises equal to its long
     spelling — skipped when 8.3 generation is disabled or off-Windows.
   - A genuinely different sibling directory still fails `Assert-VerifyCwdMarker`.
   - An unresolvable path produces a *recorded* failure rather than a thrown exception.

### Constraint carried forward from the risk analysis

The two negative tests must assert a recorded failure without polluting the suite's pass/fail tally:
save the counters from `Get-TestResults`, invoke the assertion, assert the failure counter moved,
then restore. Do not simply call the assertion and let the failure count against the run.

### Accepted residual risk

Canonicalisation stays private to `Test-Hooks.ps1`. Other suites (`Test-Worktree.ps1`,
`Test-Executor.ps1`, `Test-DependencyPathResolution.ps1`, …) continue comparing raw path spellings
with case-insensitive `Assert-Equal`, so the same alias-failure class can reappear elsewhere. Lifting
the local comparer into `Test-Helpers.psm1` is available as a follow-up once these regression tests
exist. Making the POSIX fallback loud may surface a real failure on a CI runner where `/bin/pwd`
behaves unexpectedly — that is the intended outcome, not a regression to suppress.

## Implementation

**Approach built:** A - Harden in place (`tests/Test-Hooks.ps1` only)

**Files changed:**
- `tests/Test-Hooks.ps1` (+188/-26) — `Resolve-Issue628CanonicalPath` now raises instead of degrading to the raw spelling when `/bin/pwd -P` fails (POSIX) or `GetLongPathName` fails for a segment that exists on disk (Windows), with the missing-tail non-expansion kept and documented; drive-root casing normalised so `GetPathRoot`'s `c:\` vs `C:\` cannot leak into a comparison. New `Add-Issue628NativePathType` extracts the P/Invoke type and adds `GetShortPathName` so the 8.3 test can build an alias. New `Test-Issue628PathEqual` is the single platform-aware comparer (case-insensitive on Windows/macOS, case-sensitive on Linux) used by both assertions in `Assert-VerifyCwdMarker`, replacing the `Assert-Equal` (`-eq`, case-insensitive) vs `Select-Object -Unique` (case-sensitive) disagreement. `Assert-VerifyCwdMarker` catches resolution failure and records it via `Write-TestResult -Status Fail` so the run still reaches `Write-TestSummary`, and both `-Message` strings now print raw recorded paths and canonical values. New `#672` block adds the four required coverage cases plus `Measure-Issue672RecordedFailure`, which rewinds the suite tally around the two deliberate-failure probes.

`tests/Test-Helpers.psm1`, `tests/Run-Tests.ps1` and the production hook were not touched, as the decision required. No new test file.

**Regression test:** `tests/Test-Hooks.ps1`, block `#672: canonical path comparison`. Runs with `pwsh tests/Test-Hooks.ps1` → 74 passed, 0 failed, 1 skipped (the macOS alias case skips off-macOS).

**Verified both ways:**
- With the resolution-failure guard removed from `Assert-VerifyCwdMarker` (direct `Resolve-Issue628CanonicalPath` calls, no `try/catch`): `✗ #672: an unresolvable path records a failure instead of throwing` — *"Expected a recorded failure and no exception for 'C:\Users\...\Temp\dotbot-628-5130d903\never-created', got 0 failure(s); exception: Cannot find path '...\never-created' because it does not exist."* Suite: 73 passed, 1 failed, exit 1.
- With the Windows expansion loop's result discarded (`$resolved = $expanded` removed): `✗ #672 Windows: an 8.3 short name canonicalizes to its long spelling` — *"'%TEMP%\DO9065~1' canonicalized to '%TEMP%\DO9065~1'; '%TEMP%\dotbot-628-493b4606' canonicalized to '%TEMP%\dotbot-628-493b4606'."* (temp root redacted) Suite: 73 passed, 1 failed, exit 1.
- Restored, both green: 74 passed, 0 failed, 1 skipped, exit 0.

The macOS alias assertion could only be observed as a skip from this Windows host; it runs for real in the macOS CI job.

**Out of scope, noticed anyway:**
- The macOS and POSIX branches remain unexercised from a Windows host. The macOS alias test and the new `/bin/pwd -P` raise are first verified by the macOS/Ubuntu CI jobs; if a runner's `/bin/pwd` misbehaves, the helper will now fail loudly rather than silently weaken the comparison. That is the intended behaviour, not a regression to suppress.
- `Test-Issue628PathEqual` is a clean lift into `tests/Test-Helpers.psm1` as `Assert-PathEqual`, which would let `Test-Worktree.ps1`, `Test-Executor.ps1` and `Test-DependencyPathResolution.ps1` stop comparing raw path spellings with case-insensitive `Assert-Equal`. Deliberately deferred — Option B was declined — but the regression tests that would make the migration safe now exist.
- `.claude/skills/design-system/SKILL.md` was already deleted in the worktree when this session started, unrelated to this task. It was restored from `HEAD` rather than committed, so it is not swept into this branch.
