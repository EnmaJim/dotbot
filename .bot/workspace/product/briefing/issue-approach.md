# Approach Options: Issue #672

## What Needs Solving

The canonicalization the issue asked for already landed in `tests/Test-Hooks.ps1` (commit `3171560`)
— `Resolve-Issue628CanonicalPath` (`:446-499`) compares physical filesystem locations instead of raw
path spellings, and `Assert-VerifyCwdMarker` (`:501-516`) applies it to both sides of all five CWD
scenario assertions. What remains outstanding is the *evidence and rigour* around that helper: the two
"Required coverage" tests named in the issue do not exist (nothing exercises the canonicalizer
directly, so the macOS `/var` → `/private/var` case and the Windows 8.3 alias case are only tested
incidentally, and only on whichever platform CI happens to run); the comparison is case-insensitive on
every platform because `Assert-Equal` (`tests/Test-Helpers.psm1:146-161`) uses `-eq` and `:514` uses
`Select-Object -Unique`, which is wrong on Linux where `/tmp/Foo` and `/tmp/foo` are different
directories; and both platform branches of the canonicalizer fall back silently to a less-canonical
spelling instead of failing clearly. Separately, three near-duplicate canonicalizers now exist in the
test tree (`Resolve-Issue628CanonicalPath`, `Get-CanonicalCwd` in `tests/Test-MockHarnessProviders.ps1:89-98`,
and a verbatim inline copy in `tests/Test-MockClaude.ps1:297-307`), which the issue does not require
fixing but which the briefing flags as a consolidation candidate.

## Option A - Harden in place, inside `Test-Hooks.ps1`

**Change:** Confined to `tests/Test-Hooks.ps1`.
- Add a dedicated canonicalizer test block (before the five CWD scenarios) that exercises
  `Resolve-Issue628CanonicalPath` directly: (a) a macOS case that builds a fixture under
  `[System.IO.Path]::GetTempPath()`, derives the equivalent `/private/...` spelling from the same
  physical directory, and asserts both canonicalize to one value — skipping via
  `Write-TestResult -Status Skip` off macOS; (b) a Windows case that creates a long-named fixture
  directory, obtains its 8.3 alias through a `GetShortPathName` P/Invoke added to the existing
  `DotbotTestNativePath` shim, and asserts short and long canonicalize equal — skipping when the
  returned short name equals the long name (8.3 creation disabled on that volume); (c) a negative
  case asserting two genuinely different directories still canonicalize differently.
- Add a local `Assert-CanonicalPathEqual` helper in the same file that compares with
  `[StringComparer]::OrdinalIgnoreCase` on Windows and `[StringComparer]::Ordinal` elsewhere, and
  replace the `Select-Object -Unique` chain-consistency check at `:514` with the same platform-aware
  comparer. `tests/Test-Helpers.psm1` is left untouched.
- Replace the bare `Resolve-Path -ErrorAction Stop` at `:453` with a guarded form so an unresolvable
  path becomes one named failed assertion rather than a script-level abort before `Write-TestSummary`,
  and surface the two soft fallbacks (`:479-483`, `:493-495`) in the failure diagnostics.

**Cost:** Small — roughly 80-120 added lines in one file, no shared-module or cross-suite churn.
Fully verifiable on Windows for the Windows leg; the macOS leg is code-reviewed plus CI-verified.

**Risk:** Low blast radius. The realistic risks are the new tests themselves: the Windows 8.3 test can
be flaky or vacuous depending on volume configuration (mitigated by the skip guard), and switching to
ordinal comparison off Windows could expose a pre-existing case discrepancy in the marker paths that
currently passes silently on Linux CI — a true finding, but it would surface as a new red build.

**Leaves open:** The three duplicate canonicalizers stay duplicated, and the two `Get-CanonicalCwd`
copies keep their known weaknesses (`.Path` instead of `.ProviderPath`, no Windows long-path
expansion, path interpolated into `/bin/sh -c` instead of `Push-Location`). `Assert-Equal` remains
case-insensitive for every other caller in the suite, so the same latent weakness persists elsewhere.

## Option B - Extract one shared canonical-path helper for the whole test tree

**Change:** Removes the underlying cause — the absence of a single canonicalization primitive.
- Add `Resolve-CanonicalPath` (the hardened `Resolve-Issue628CanonicalPath` logic, including
  `GetShortPathName` support and platform-aware failure behaviour) and `Assert-PathEqual`
  (platform-aware ordinal comparison) to `tests/Test-Helpers.psm1`, and register both in the
  `Export-ModuleMember` list at `:900-926`.
- Delete `Resolve-Issue628CanonicalPath` from `tests/Test-Hooks.ps1` and repoint
  `Assert-VerifyCwdMarker` at the shared helper; delete `Get-CanonicalCwd` from
  `tests/Test-MockHarnessProviders.ps1:89-98` and the inline copy in `tests/Test-MockClaude.ps1:297-307`
  (both files already `Import-Module Test-Helpers.psm1` at `:15`, so the call sites resolve).
- Add `tests/Test-CanonicalPath.ps1` holding the required macOS, Windows-8.3, negative and
  chain-consistency coverage, and register it in Layer 1 of `tests/Run-Tests.ps1` alongside the other
  Layer 1 entries (`:136-154`).

**Cost:** Medium — four existing test files plus one new file plus the Layer 1 driver. Also drags in
`Test-Compilation.ps1`'s export checks and a re-run of `Test-MockClaude.ps1` and
`Test-MockHarnessProviders.ps1`, neither of which the briefing has exercised in this worktree.

**Risk:** Highest-consequence risk is that the two mock-provider suites currently rely on the *weaker*
semantics of their `Get-CanonicalCwd` — `.Path` rather than `.ProviderPath`, and no Windows long-path
expansion. `Test-MockHarnessProviders.ps1` in particular matches captured harness args against both
the raw and canonical spellings (`$argsCwdPatterns`, `:111-124`); tightening what "canonical" means
there can break assertions that pass today, and those breaks would most likely appear on macOS/Linux
CI rather than in this Windows worktree. Adding a Layer 1 test file also lengthens the default
`Run-Tests.ps1` path for every contributor.

**Leaves open:** `Assert-Equal` itself stays case-insensitive (callers must opt into `Assert-PathEqual`),
so the shared-helper weakness is bypassed rather than removed. Item 4 — actual macOS/Ubuntu/Windows CI
confirmation — is unresolved by either option locally and still requires a real CI run.

## Recommendation

**Option A.** The issue scopes itself explicitly to the test comparison boundary in
`tests/Test-Hooks.ps1`, and outstanding items 1-3 all live in that file — Option A closes every
required item with a change that can be reviewed and largely verified here. Option B's consolidation
(item 5) is something the briefing invites the next phase to *consider*, not a stated requirement, and
it buys that tidiness by touching two mock-harness suites whose assertions depend on the weaker
canonicalizer and whose failures would land on platforms this worktree cannot run. Take A now; if
consolidation is wanted, it is a clean follow-up on top of an already-hardened helper.

## Decision

**Selected: Option A - Harden in place, inside `tests/Test-Hooks.ps1`.**

Operator's answer, verbatim:

> A: Harden in place inside tests/Test-Hooks.ps1

This is authoritative. Option B (extracting a shared `Resolve-CanonicalPath` into
`tests/Test-Helpers.psm1` and retiring the two duplicate `Get-CanonicalCwd` copies) is **not** to be
implemented in this issue, and must not be reopened by the next phase.

### What the next phase must build

All changes are confined to `tests/Test-Hooks.ps1`. `tests/Test-Helpers.psm1`,
`tests/Test-MockHarnessProviders.ps1`, `tests/Test-MockClaude.ps1` and `tests/Run-Tests.ps1` are
**out of scope** and must not be modified.

1. **Direct canonicalizer coverage** - a dedicated test block placed before the five CWD scenarios
   that exercises `Resolve-Issue628CanonicalPath` (`:446-499`) directly:
   - *macOS `/var` -> `/private/var`*: build a fixture under `[System.IO.Path]::GetTempPath()`, derive
     the equivalent `/private/...` spelling from the same physical directory, and assert both inputs
     canonicalize to one value. Off macOS, report `Write-TestResult -Status Skip` rather than passing
     vacuously.
   - *Windows 8.3 alias*: create a long-named fixture directory, obtain its short alias via a
     `GetShortPathName` P/Invoke added to the existing `DotbotTestNativePath` shim, and assert the
     short and long spellings canonicalize equal. Skip when the returned short name equals the long
     name (8.3 creation disabled on the volume).
   - *Negative case*: two genuinely different directories must still canonicalize differently, so the
     helper cannot pass by collapsing everything.
2. **Platform-aware comparison** - add a local `Assert-CanonicalPathEqual` in the same file using
   `[StringComparer]::OrdinalIgnoreCase` on Windows and `[StringComparer]::Ordinal` elsewhere, and
   replace the `Select-Object -Unique` chain-consistency check at `:514` with that same comparer, so
   `/tmp/Foo` and `/tmp/foo` are correctly treated as distinct on Linux.
3. **No silent failure** - replace the bare `Resolve-Path -ErrorAction Stop` at `:453` with a guarded
   form so an unresolvable path becomes one named failed assertion instead of aborting the script
   before `Write-TestSummary`, and surface the two soft fallbacks (`:479-483`, `:493-495`) in the
   failure diagnostics.

### Accepted consequences

- The three near-duplicate canonicalizers remain duplicated; the two `Get-CanonicalCwd` copies keep
  their known weaknesses (`.Path` rather than `.ProviderPath`, no Windows long-path expansion, path
  interpolated into `/bin/sh -c`). Consolidation is a clean follow-up on top of the hardened helper,
  not part of this issue.
- `Assert-Equal` (`tests/Test-Helpers.psm1:146-161`) stays case-insensitive for all other callers.
- Switching to ordinal comparison off Windows may surface a pre-existing case discrepancy as a new red
  build. That is a true finding, not a regression to be papered over.
- Item 4 - real macOS/Ubuntu/Windows CI confirmation - cannot be closed in this worktree and still
  requires an actual CI run.

## Implementation

**Approach built:** A - Harden in place, inside `tests/Test-Hooks.ps1`.

**Files changed:**
- `tests/Test-Hooks.ps1` - added `Assert-CanonicalPathEqual`, `Get-Issue628PathComparer`,
  `Get-Issue628DistinctPathCount`, `Initialize-Issue628NativePathShim`, `Get-Issue628ShortPathName`
  and a `Clear-`/`Get-Issue628CanonicalDiagnostics` pair; guarded the `Resolve-Path` in
  `Resolve-Issue628CanonicalPath` so an unresolvable path returns `$null` with a recorded reason
  instead of aborting the script, and made both soft fallbacks record their reason; repointed
  `Assert-VerifyCwdMarker` at the platform-aware comparer (replacing `Assert-Equal` and
  `Select-Object -Unique`) and made an uncanonicalizable marker line a named failed assertion; added
  a direct-coverage block before the five CWD scenarios (macOS `/var` -> `/private/var`, Windows 8.3
  alias, negative case, platform case rules, unresolvable-path reporting).

No other file was modified. `tests/Test-Helpers.psm1`, `tests/Test-MockHarnessProviders.ps1`,
`tests/Test-MockClaude.ps1` and `tests/Run-Tests.ps1` are untouched, as the decision required.

**Regression test:** `tests/Test-Hooks.ps1`, run with `pwsh tests/Test-Hooks.ps1`.
Result on Windows 11: **76 passed, 0 failed, 1 skipped / 77 total (23.6s), exit 0** — up from
71 passed. The one skip is the macOS leg (`macOS-only: /var -> /private/var symlink alias`); the
Windows 8.3 leg ran for real on this volume rather than skipping.

**Verified both ways** (each revert applied to `tests/Test-Hooks.ps1`, suite re-run, then restored):

1. Restored the bare `$resolved = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath`
   -> 2 failures:
   - `canonicalizer: unresolvable path reports instead of aborting the suite: Expected a null result
     with a recorded diagnostic; threw=True value='unset'`
   - `canonicalizer: unresolvable path is surfaced in the diagnostics: Diagnostics did not mention
     'C:\Users\...\Temp\dotbot-628-d39719a2\missing-2cc6b7b8':`
2. Disabled the Windows `GetLongPathName` expansion branch -> 1 failure:
   - `canonicalizer: Windows 8.3 short and long spellings collapse to one path:
     'C:\Users\...\Temp\DO9E90~1\DOTBOT~1' is the 8.3 alias of
     'C:\Users\...\Temp\dotbot-628-08cf69e6\dotbot-issue672-long-directory-name-for-alias-coverage'
     but canonicalized differently`
3. Forced `Get-Issue628PathComparer` to `Ordinal` on every platform -> 1 failure:
   - `canonicalizer: path comparison follows the platform's case rules: Path comparison must ignore
     case on Windows and honour it everywhere else`

The macOS leg could not be observed failing here — it skips off macOS by design. Its assertion is
constructed so it cannot pass vacuously: it only runs once a probe file written through the
`/var` spelling is readable through the `/private` spelling, proving both name one physical
directory, and it compares the two canonicalized results with the ordinal comparer.

**Out of scope, noticed anyway:**
- The three near-duplicate canonicalizers remain: `Resolve-Issue628CanonicalPath`
  (`tests/Test-Hooks.ps1`), `Get-CanonicalCwd` (`tests/Test-MockHarnessProviders.ps1:89-98`) and its
  inline copy (`tests/Test-MockClaude.ps1:297-307`). Option B is now a clean follow-up on top of a
  hardened helper, as the decision anticipated.
- Switching to ordinal comparison off Windows may surface a pre-existing case discrepancy in the
  marker paths as a new red build on Linux CI. Accepted by the decision as a true finding.
- Item 4 of the briefing — real macOS / Ubuntu / Windows CI confirmation, and
  `pwsh tests/Run-Tests.ps1` layers 1-3 — is still open. Per this task's rules the full suite was not
  run here; only `tests/Test-Hooks.ps1`.
- The worktree arrived with an unrelated pending deletion of `.claude/skills/design-system/SKILL.md`.
  It is not part of this issue, so it was restored with `git restore` rather than committed, leaving
  the tree clean.
