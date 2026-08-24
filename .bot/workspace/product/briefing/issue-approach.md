# Approach Options: Issue #672

## What Needs Solving

The behavioural defect issue #672 reports — raw string comparison of hook CWD paths across a process
boundary, which fails on macOS because `[IO.Path]::GetTempPath()` returns `/var/folders/...` while a
child process reports `/private/var/folders/...` — is already fixed on `main`. `Resolve-Issue628CanonicalPath`
(`tests/Test-Hooks.ps1:446-499`) canonicalizes both sides of the comparison in `Assert-VerifyCwdMarker`
(`tests/Test-Hooks.ps1:501-517`), via `GetLongPathName` on Windows and `/bin/pwd -P` on POSIX; the fix
arrived through commit `3171560` rather than either of the two PRs opened against the issue, both of
which were closed unmerged — which is why #672 is still open. What genuinely remains is the issue's
**Required coverage** list: there is no dedicated macOS `/var` vs `/private/var` alias test, no Windows
8.3 short-name alias test with a platform skip, and no negative test pinning that canonicalization has
not degraded into substring, suffix, or existence-only matching. Secondary, and not asked for by the
issue: the POSIX branch silently keeps the un-canonicalized path when `pwd -P` fails
(`tests/Test-Hooks.ps1:493-495`), and three near-identical canonicalization helpers have accumulated
across the test suite (`tests/Test-Hooks.ps1:446`, `tests/Test-MockHarnessProviders.ps1:89`,
`tests/Test-MockClaude.ps1:297`).

## Option A - Targeted coverage at the existing boundary

**Change:** `tests/Test-Hooks.ps1` only. Add a coverage block next to the existing `#628` scenarios that
tests `Resolve-Issue628CanonicalPath` directly:

- *macOS alias test* — gated on `$IsMacOS`. Create a fixture under `[IO.Path]::GetTempPath()`, derive its
  `/private`-prefixed twin, assert both spellings canonicalize to one identical value and that the raw
  strings differ (so the test would fail without canonicalization, not pass vacuously). `Write-TestResult
  -Status Skip` on Linux/Windows.
- *Windows 8.3 alias test* — gated on `$IsWindows`. Create a directory whose name forces an 8.3 alias,
  probe for the alias via `Get-Item ... .Name` / `dir /x`-equivalent, assert short and long spellings
  canonicalize identically. `-Status Skip` when 8.3 generation is disabled on the volume (the common
  case on modern Windows CI) or when not on Windows.
- *Negative test* — cross-platform, no skip. Two sibling fixture dirs must not compare equal, and a
  prefix pair (`.../fixture` vs `.../fixture-extra`) must not compare equal either, pinning against
  suffix/substring loosening. A non-existent path must still throw from `Resolve-Path -ErrorAction Stop`.

`Write-TestResult -Status Skip` is already exported by `Test-Helpers.psm1` and used elsewhere, so no new
assertion primitive is needed.

**Cost:** Small. One file, roughly 100-130 lines including comments, no changes outside the `#628` block.
No production file touched.

**Risk:** Low. The new tests are additive and self-contained; they cannot destabilise the five existing
scenarios. The main risk is the Windows test's 8.3 probe misreporting availability and either skipping on
a volume where it should run (silent under-coverage, visible as a `skipped` count) or attempting a
comparison that cannot work. The macOS test also has to construct the `/private` twin as a string, which
is precisely the hard-coded prefix the issue asks the *implementation* to avoid — acceptable in a test
whose whole point is to assert that spelling, but it must be commented as such.

**Leaves open:** The macOS test skips on Linux and Windows, so two of three CI legs still exercise no new
canonicalization logic — a regression in the POSIX branch would only surface on the macOS leg. The three
duplicated `Get-CanonicalCwd` copies keep drifting independently. The silent `pwd -P` fallback stays.

## Option B - Shared helper, deduplicated, with a synthetic symlink fixture

**Change:** Remove the underlying cause — four independent canonicalization implementations, only one of
which is testable — and make the logic exercisable on every platform.

- `tests/Test-Helpers.psm1`: add and export one `Get-CanonicalPath` (the `Test-Hooks.ps1` implementation,
  which is the strongest of the four — segment-wise `GetLongPathName`, `pwd -P`, trailing-separator
  normalisation) plus `Test-ShortNameAliasSupport` for the Windows skip decision. Make the `pwd -P`
  failure path loud rather than silently returning the weaker value, closing outstanding item 4.
- `tests/Test-Hooks.ps1`: `Resolve-Issue628CanonicalPath` becomes a thin delegate (or is deleted, with
  call sites moved to the shared helper).
- `tests/Test-MockHarnessProviders.ps1:89` and `tests/Test-MockClaude.ps1:297`: delete both `Get-CanonicalCwd`
  copies in favour of the shared helper. Both are in-process, so a module import suffices — neither is
  embedded in a generated child-process script body. Optionally retire the hard-coded `/private` prefix in
  `New-TestProject` (`tests/Test-Helpers.psm1:336`) at the same time.
- Coverage: the three tests from Option A, written against the shared helper, **plus** a symlink fixture —
  create a real symlink to a fixture directory with `New-Item -ItemType SymbolicLink` and assert the link
  path and its target canonicalize identically. That exercises the POSIX symlink branch on Linux and macOS
  rather than only where `/var` happens to be a symlink, so all three CI legs verify something.

**Cost:** Medium. Four to five test files, roughly 250-300 lines net, plus a re-run of every suite that
imports `Test-Helpers.psm1` to confirm no import-order or naming collision.

**Risk:** Moderate, and concentrated in blast radius rather than in any single change. Touching
`Test-Helpers.psm1` puts every layer-1 through layer-3 suite in the regression surface for what the issue
scopes as a coverage task. Making `pwd -P` failure fatal converts a rare silent degradation into a hard CI
failure — correct in principle, but it is a behaviour change nobody asked for and it can only be validated
on the POSIX legs. Windows symlink creation needs Developer Mode or elevation, so the symlink test needs a
third skip path. `Test-MockClaude.ps1` and `Test-MockHarnessProviders.ps1` currently canonicalize with
`(Resolve-Path).Path` where the shared helper uses `.ProviderPath`; the swap is almost certainly an
improvement but it changes what those suites compare.

**Leaves open:** Little from the issue's list. It does not close the provenance problem that keeps #672
open — the issue still needs closing by hand once CI is green on all three legs.

## Recommendation

**Option A.** The issue asks for coverage of a fix that already landed, and it carries the `STABLIZE`
label; Option A delivers exactly the three required tests in one file with no risk to anything else, while
Option B puts the entire test suite's shared module into the blast radius of a coverage task and bundles in
a behaviour change (fatal `pwd -P`) that the issue does not request. The real merit in Option B is the
symlink fixture, which is what would give the Linux and Windows legs something to verify — that is worth
raising as a follow-up issue alongside the `Get-CanonicalCwd` de-duplication, not worth taking on now.

## Decision

**Selected: Option A - Targeted coverage at the existing boundary.**

The operator's answer, verbatim:

> A: Targeted coverage at the existing boundary

This is the recommended option and it is now binding. Option B — the shared
`Get-CanonicalPath` helper in `tests/Test-Helpers.psm1`, the de-duplication of the three
`Get-CanonicalCwd` copies, the fatal `pwd -P` failure path, and the symlink fixture — is **out of
scope** and must not be attempted as part of this work.

### What the next phase must build

All changes confined to `tests/Test-Hooks.ps1`, in a coverage block adjacent to the existing `#628`
scenarios, testing `Resolve-Issue628CanonicalPath` (`tests/Test-Hooks.ps1:446-499`) directly:

1. **macOS `/var` vs `/private/var` alias test** — gated on `$IsMacOS`. Create a fixture under
   `[IO.Path]::GetTempPath()`, derive its `/private`-prefixed twin, assert both spellings canonicalize
   to one identical value **and** that the raw strings differ, so the test cannot pass vacuously.
   `Write-TestResult -Status Skip` on Linux and Windows. The hard-coded `/private` prefix is
   deliberate here and must carry a comment saying so — it is the spelling under test, not a
   shortcut the implementation may copy.
2. **Windows 8.3 short-name alias test** — gated on `$IsWindows`. Create a directory whose name forces
   an 8.3 alias, probe for the alias, assert the short and long spellings canonicalize identically.
   `-Status Skip` when 8.3 generation is disabled on the volume (the common case on modern Windows CI)
   or when not on Windows.
3. **Negative test** — cross-platform, no skip path. Two sibling fixture directories must not compare
   equal; a prefix pair (`.../fixture` vs `.../fixture-extra`) must not compare equal either, pinning
   against substring/suffix loosening; a non-existent path must still throw from
   `Resolve-Path -ErrorAction Stop`.

Constraints carried forward:

- No production file is touched. No file outside `tests/Test-Hooks.ps1` is touched.
- Reuse `Write-TestResult -Status Skip`, already exported by `Test-Helpers.psm1`. Do not add a new
  assertion primitive.
- Expected size: roughly 100-130 lines including comments.

### Deferred to follow-up, not to be bundled in

- A symlink fixture (`New-Item -ItemType SymbolicLink`) so the Linux and Windows CI legs exercise the
  canonicalization branches rather than skipping.
- De-duplicating `Resolve-Issue628CanonicalPath` (`tests/Test-Hooks.ps1:446`),
  `Get-CanonicalCwd` (`tests/Test-MockHarnessProviders.ps1:89`) and
  `Get-CanonicalCwd` (`tests/Test-MockClaude.ps1:297`) onto one shared helper.
- The silent `pwd -P` fallback at `tests/Test-Hooks.ps1:493-495`.
- The hard-coded `/private` prefix in `New-TestProject` (`tests/Test-Helpers.psm1:336`).

### Known residual risk accepted with this choice

The macOS test skips on Linux and Windows, so two of three CI legs gain no new coverage of the
canonicalization logic; a regression in the POSIX branch surfaces only on the macOS leg. The Windows
8.3 probe may skip on volumes where it could have run, showing up as an increased `skipped` count
rather than a failure.

### Issue closure

Issue #672 stays open until CI is green on all three legs; the behavioural fix landed via commit
`3171560` rather than either of the two PRs opened against the issue, so the issue must be closed by
hand once this coverage merges.

## Implementation

**Approach built:** A - Targeted coverage at the existing boundary.

**Files changed:**
- `tests/Test-Hooks.ps1` — added a `#672` coverage block (108 lines) immediately after Scenario 4 of the `#628` block, testing `Resolve-Issue628CanonicalPath` directly: a macOS `/var` vs `/private/var` alias test gated on `$IsMacOS`, a Windows 8.3 short-name alias test gated on `$IsWindows` with a `Write-TestResult -Status Skip` when 8.3 generation is unavailable on the volume, and a cross-platform negative test. No other file touched; no production file touched.

**Regression test:** `tests/Test-Hooks.ps1`, run with `pwsh tests/Test-Hooks.ps1`. Result on this Windows host: **77 passed, 0 failed, 1 skipped** (the skip is the macOS-only alias test). The Windows 8.3 test did run — 8.3 aliases are available on this volume.

**Verified both ways:** `Resolve-Issue628CanonicalPath` was temporarily stubbed to `return $Path` (its pre-fix raw-string behaviour). Two of the new tests failed:

```
✗ #672 Windows alias: 8.3 short name canonicalizes to the long name
    'C:\Users\...\Temp\DO64AE~1\ISSUE6~1' is the 8.3 alias of
    'C:\Users\...\Temp\dotbot-628-7adb06ef\issue672-short-name-alias-fixture';
    canonical values must match
✗ #672 negative: an unresolvable path fails loudly, never matches
    Expected Resolve-Path -ErrorAction Stop to throw for
    'C:\Users\...\Temp\dotbot-628-a90e86bd\never-created'

Hooks Summary: 75 passed, 2 failed, 1 skipped / 78 total
```

Restoring the function returned the suite to 77 passed, 0 failed, 1 skipped. Note that the five pre-existing `#628` scenarios pass either way on this host, which is exactly the incidental-coverage gap the issue reports — the new tests are what pin the behaviour.

**Out of scope, noticed anyway:**
- The deferred items from the Decision section stand: a symlink fixture so the Linux and Windows legs exercise the POSIX/Windows branches rather than skipping, de-duplicating the three `Get-CanonicalCwd`/`Resolve-Issue628CanonicalPath` copies onto one shared helper, the silent `pwd -P` fallback at `tests/Test-Hooks.ps1:493-495`, and the hard-coded `/private` prefix in `New-TestProject` (`tests/Test-Helpers.psm1:336`).
- `.claude/skills/design-system/SKILL.md` was deleted in the working tree at session start, unrelated to this task and never committed by any prior phase. Restored with `git checkout --` rather than committing the deletion, so the tree is clean without an out-of-scope change. If that deletion was intentional it needs to be redone deliberately.
- Issue #672 still needs closing by hand once CI is green on all three legs — the behavioural fix landed via commit `3171560`, not via either PR opened against the issue.
