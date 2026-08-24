# Approach Options: Issue #672

## What Needs Solving

The verify-hook CWD comparison mechanism #672 asked for is already in the tree:
`Resolve-Issue628CanonicalPath` (`tests/Test-Hooks.ps1:446-499`) canonicalizes both
sides of the assertion in `Assert-VerifyCwdMarker` (`tests/Test-Hooks.ps1:501-516`),
landed incidentally on commit `3171560` while both linked PRs (#673, #674) were
closed unmerged — which is why the issue is still OPEN. What remains is the issue's
**Required coverage** section plus one unaddressed comparison rule: the canonicalizer
is exercised only on paths that already agree (all three references to it sit inside
`Assert-VerifyCwdMarker`), so there is no macOS `/var` vs `/private/var` regression
test, no Windows 8.3 alias test with a safe non-elevated platform skip, and no
negative test proving two genuinely different directories still fail. Separately,
`Assert-Equal` at line 512 compares case-insensitively (`-eq`) while the consistency
check at line 515 compares case-sensitively (`Select-Object -Unique`), and the
POSIX branch silently falls back to the unresolved path when `/bin/pwd -P` fails
(lines 494-496) instead of failing clearly.

## Option A - Contain it in Test-Hooks.ps1

**Change:** All edits inside `tests/Test-Hooks.ps1`, in the `#628` block.
- Add an alias-divergence regression test: build a second spelling of one fixture
  directory per platform — a symlinked parent on macOS/Linux (or `/var` vs
  `/private/var` when `$IsMacOS` and temp resolves under `/var/`), the 8.3 alias via
  a `GetShortPathName` P/Invoke on Windows — then assert the two raw spellings are
  *different strings* and that `Resolve-Issue628CanonicalPath` maps both to the same
  value. Asserting the raw difference first is what makes the test fail if the
  canonicalizer is removed.
- Add the platform skip as a non-elevated capability probe: create a long-named
  fixture, call `GetShortPathName`; if it returns the input unchanged, record
  `Write-TestResult -Status Skip` (already supported, `tests/Test-Helpers.psm1:87-88`).
  No `fsutil`, which needs elevation on this machine.
- Add negative tests: two sibling directories canonicalize to distinct values, and a
  parent/child plus `foo`/`foobar` pair, proving the comparison is neither
  substring, suffix, nor existence-only.
- Replace the split comparison in `Assert-VerifyCwdMarker` with one helper used by
  both assertions — `OrdinalIgnoreCase` on Windows, `Ordinal` on macOS/Linux — so
  the two checks agree on what "same directory" means, and cover it with a
  case-variant test per platform.
- Make the POSIX branch throw with a clear message when `/bin/pwd -P` fails, and
  wrap the canonicalization calls in `Assert-VerifyCwdMarker` in try/catch so a
  resolution failure records one clean `Fail` instead of aborting the rest of the
  file (`$ErrorActionPreference = "Stop"` at line 31, no top-level catch).

**Cost:** One file, roughly 120-180 added lines, no signature changes visible outside
`tests/Test-Hooks.ps1`. Verification is `pwsh tests/Test-Hooks.ps1` plus
`tests/Run-Tests.ps1` layers 1-3.

**Risk:** The new alias tests are the only platform-divergent code and can only be
run on Windows here, so the macOS symlink and `pwd -P` paths are first exercised in
CI. A too-eager skip probe would silently hide the Windows gap it is meant to cover
— mitigated by asserting raw-spelling divergence before skipping. Swapping
`Assert-Equal` for a custom comparison in that one assertion loses its standard
failure formatting, so the message must be written to carry raw and canonical values.

**Leaves open:** The three weaker duplicates stay: `Get-CanonicalCwd` in
`tests/Test-MockHarnessProviders.ps1:89-101` and `tests/Test-MockClaude.ps1:297-307`
(`.Path` not `.ProviderPath`, no Windows branch, path interpolated into a
`/bin/sh -c` string), and `New-TestProject`'s hard-coded `/private` prefix at
`tests/Test-Helpers.psm1:341-343` — exactly what the issue forbids, but outside the
boundary #672 scopes. The same defect class can reappear in layers 2-3.

## Option B - Extract one shared canonicalizer

**Change:** Remove the cause of the duplication.
- Add exported `Resolve-CanonicalPath` and a `Test-SamePath` comparison helper to
  `tests/Test-Helpers.psm1`, carrying the hardened logic: `.ProviderPath`, Windows
  `GetLongPathName` segment expansion, POSIX `pwd -P` with loud failure,
  `TrimEndingDirectorySeparator`, and the platform-correct case rule.
- `tests/Test-Hooks.ps1`: delete `Resolve-Issue628CanonicalPath`, repoint
  `Assert-VerifyCwdMarker` at the shared helper.
- Delete both `Get-CanonicalCwd` copies and repoint their callers.
- Replace `New-TestProject`'s `/private` prefix with the shared helper.
- Add the same coverage as Option A, written against the shared helper, so layers
  2-3 inherit a tested implementation instead of an untested copy.

**Cost:** Five files. The extraction is mechanical, but the call sites of
`New-TestProject` and `Get-CanonicalCwd` span layers 1-3, so the real cost is
auditing every consumer and re-running the full suite on all three platforms.

**Risk:** The largest one is `New-TestProject` — it backs a large share of the suite,
so changing the path string it returns changes every expectation that compares
against it, and the macOS-only `/private` behavior it replaces cannot be verified on
this Windows machine; a regression there surfaces first in CI, across layers this
issue never touched. `Test-Helpers.psm1` is imported by every test file, so moving
the `Add-Type` into it widens module-load cost and failure surface for all layers.

**Leaves open:** Nothing outstanding on #672 itself, but it exceeds the scope the
issue states ("keep canonicalization at the test comparison boundary"), so review may
require splitting the dedup back out into its own change — landing the same work
twice.

## Recommendation

Option A. Every requirement #672 actually states is satisfiable inside
`tests/Test-Hooks.ps1`, and the issue explicitly bounds itself to the test comparison
boundary — the briefing itself flags the duplicates as not required here. Option B's
extra value is real but its blast radius lands almost entirely in
`New-TestProject`'s macOS path, which we cannot verify locally and which no part of
this issue covers. Take A now and file the extraction as its own task, where a broken
layer-2 expectation is diagnosable in isolation instead of confounded with the
coverage this issue is about.

## Decision

**Selected: Option A - Contain it in Test-Hooks.ps1.**

Operator's answer, verbatim: "A: Contain it in Test-Hooks.ps1"

The next phase must therefore build, entirely inside `tests/Test-Hooks.ps1` (the
`#628` block) with no changes to `tests/Test-Helpers.psm1`,
`tests/Test-MockHarnessProviders.ps1`, or `tests/Test-MockClaude.ps1`:

1. An alias-divergence regression test that asserts the two raw spellings of one
   fixture directory differ as strings, then that `Resolve-Issue628CanonicalPath`
   maps both to the same value — symlinked parent (or `/var` vs `/private/var` when
   `$IsMacOS` and temp resolves under `/var/`) on POSIX, the 8.3 alias via a
   `GetShortPathName` P/Invoke on Windows.
2. A non-elevated capability probe for the Windows 8.3 path: create a long-named
   fixture, call `GetShortPathName`, and record `Write-TestResult -Status Skip` when
   it returns the input unchanged. No `fsutil` (requires elevation). The raw-spelling
   divergence assertion comes before the skip so the probe cannot silently hide the
   gap it covers.
3. Negative tests proving the comparison is neither substring, suffix, nor
   existence-only: two sibling directories, a parent/child pair, and a `foo` /
   `foobar` pair must all canonicalize to distinct values.
4. A single comparison helper used by both assertions in `Assert-VerifyCwdMarker`
   (currently `Assert-Equal`'s case-insensitive `-eq` at line 512 vs the
   case-sensitive `Select-Object -Unique` at line 515) — `OrdinalIgnoreCase` on
   Windows, `Ordinal` on macOS/Linux — with a case-variant test per platform. Its
   failure message must carry both the raw and the canonical values, since swapping
   out `Assert-Equal` loses the standard formatting.
5. A loud failure in the POSIX branch when `/bin/pwd -P` fails (replacing the silent
   fallback at lines 494-496), and try/catch around the canonicalization calls in
   `Assert-VerifyCwdMarker` so a resolution failure records one clean `Fail` rather
   than aborting the file under `$ErrorActionPreference = "Stop"`.

Verification: `pwsh tests/Test-Hooks.ps1` plus `tests/Run-Tests.ps1` layers 1-3.

Explicitly out of scope by this decision: extracting a shared canonicalizer and
retiring the three weaker duplicates (`Get-CanonicalCwd` in
`tests/Test-MockHarnessProviders.ps1:89-101` and `tests/Test-MockClaude.ps1:297-307`,
and `New-TestProject`'s hard-coded `/private` prefix at
`tests/Test-Helpers.psm1:341-343`). That work should be filed as its own task.

## Implementation

**Approach built:** A - Contain it in `tests/Test-Hooks.ps1`

**Files changed:**
- `tests/Test-Hooks.ps1` - extracted `Initialize-Issue628NativePath` (now also declares `GetShortPathName`) out of `Resolve-Issue628CanonicalPath`; added `Get-Issue628ShortPathAlias`, `Test-Issue628SamePath` (OrdinalIgnoreCase on Windows, Ordinal on macOS/Linux) and `Resolve-Issue628MarkerComparison`; made the POSIX branch throw when `/bin/pwd -P` fails instead of silently keeping the unresolved path; rewrote `Assert-VerifyCwdMarker` so both assertions use the one comparison rule and a resolution failure records two clean `Fail` results rather than aborting the file; added a `#672` coverage block ahead of the five scenarios.

**Regression test:** `tests/Test-Hooks.ps1`, block `#672: canonical path comparison at the marker assertion boundary`. Run with `pwsh tests/Test-Hooks.ps1` (80 passed, 0 failed, 0 skipped / 80 total, 20.8s on Windows 11; was 71 total before).

**Verified both ways:** three separate reversions were run against scratch copies of the file:
1. Deleting the `GetLongPathName` segment-expansion loop from the Windows branch - `✗ #672 (Windows): 8.3 alias canonicalizes to the long spelling: Expected 'C:\Users\...\Temp\DO1F1C~1\ISSUE6~1' to canonicalize to 'C:\Users\...\Temp\dotbot-628-157c463e\issue672-long-directory-name-for-alias', got 'C:\Users\...\Temp\DO1F1C~1\ISSUE6~1, ...'` (79 passed, 1 failed).
2. Forcing `Test-Issue628SamePath` to `Ordinal` on Windows (the old case-sensitive `Select-Object -Unique` rule) - `✗ #672 (Windows): case-variant spellings are the same directory in both assertions: Expected '...\CaseVariantFixture' and '...\casevariantfixture' to compare equal in both assertions, got MatchesExpected=False Consistent=True` (79 passed, 1 failed).
3. Removing the try/catch from `Resolve-Issue628MarkerComparison` - the run aborts partway through the block at `493 | … resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Provid …` and never reaches the remaining tests, which is exactly the abort the catch is there to prevent.

The macOS symlink, macOS `/var` vs `/private/var` and POSIX case-sensitivity paths could not be executed on this Windows machine; they are first exercised by the Ubuntu and macOS CI jobs. `pwsh tests/Run-Tests.ps1` layers 1-3 was deliberately not run in this session (only the touched test file is run here).

**Out of scope, noticed anyway:** the three weaker duplicate canonicalizers the decision parked - `Get-CanonicalCwd` in `tests/Test-MockHarnessProviders.ps1:89-101` and `tests/Test-MockClaude.ps1:297-307` (`.Path` rather than `.ProviderPath`, no Windows branch, path interpolated into a `/bin/sh -c` string), and `New-TestProject`'s hard-coded `/private` prefix at `tests/Test-Helpers.psm1:341-343`. Worth its own task, as the decision states.
