# Proposal: Issue #596 - Decision sync — push outpost decisions to Mothership for cross-project visibility

## Summary

Decision records never leave the outpost that made them. This proposal adds a push path built on
channels that already run in production: every decision writer stamps a monotonic `version` and, when
the decision is high-impact or has stakeholders, drops a file into a local outbox; the existing
control-plane heartbeat loop drains that outbox to the Mothership on its next tick. The Mothership
stores one JSON file per record under its fleet control directory, serves a filtered aggregate read
across all outposts, and rejects a stale `version` with `409 Conflict` carrying the server record so
the dashboard can offer keep-local / keep-server. Stakeholders are notified through the existing
question-card delivery chain, with no change to `src/server-dotnet`.

## Problem

Nothing about pushing a decision out of an outpost exists today.

`src/ui/modules/DecisionAPI.psm1:161-179` mints the canonical record. It carries `impact`
(validated at `:128`) and `stakeholders` (`:145`, persisted at `:172`) — the two fields an auto-sync
trigger would key off — but no `version` and no `updated_at`. `date` is simply overwritten with
today's date on every edit (`:198`, `:267`), so two divergent copies of a record are
indistinguishable. There is no post-write hook of any kind: `New-Decision` writes the file at `:184`
and returns.

Decisions have two independent writer families, and neither calls the other. The HTTP surface routes
`New-Decision` / `Update-Decision` / `Set-DecisionStatus` at `src/ui/server.ps1:2695-2775`. The MCP
tools re-implement the same logic and write the file themselves —
`src/mcp/tools/decision-create/script.ps1:41-73` builds an equivalent hashtable from scratch. Any
version stamp has to reach both families or the field is unreliable, which is exactly where
409 handling goes wrong.

On the Mothership side, `src/ui/modules/FleetAPI.psm1` is the whole fleet layer: a file-backed runtime
registry (`:88-118`), a shared-secret guard (`Test-FleetControlPlaneAuth`, `:44-56`), an atomic JSON
writer (`Write-FleetJson`, `:76-86`) and a proxy whitelist (`Convert-FleetApiPathToRuntimePath`,
`:195-213`) that does not include `/api/decisions` — so the Mothership cannot even read a remote
outpost's decisions today. The five fleet routes at `src/ui/server.ps1:851-959` are all
`runtimes`-scoped. There is no `dotbot decision` verb in the dispatch table at `bin/dotbot.ps1:764-855`,
and `src/cli/` has no `decision.ps1`.

Three things the issue asserts about this codebase are wrong, and the proposal deliberately does not
build them. There is no `MothershipClient.psm1` — the outpost client is
`src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1`; that filename is inherited from
an unfulfilled rename in the closed #544, not from the tree. There is no `FleetController` or
`DecisionRoutingController.cs`: `src/server-dotnet` has no MVC controllers at all and no fleet layer —
the fleet layer is PowerShell. And there is no SQLite anywhere in dotbot's own code; the fleet
registry is JSON-file-per-record.

## Approach

**Option A — outbox on the heartbeat.** The mechanism is a durable local queue drained by a loop that
already runs, and a Mothership store that reuses the fleet layer's existing primitives.

**Version stamping.** A new module `src/runtime/Modules/Dotbot.Decisions/` (new) exposes two functions:
`Set-DecisionVersionStamp`, which sets `version` to 1 on a record that lacks it and otherwise
increments, and sets `updated_at` to a UTC round-trip timestamp; and `Add-DecisionSyncOutboxEntry`,
which decides whether the record qualifies for sync and enqueues it. Both writer families can already
load runtime modules by relative path — `src/mcp/dotbot-mcp.ps1:78-85` imports three of them,
`src/ui/server.ps1:33-34` and `:185-187` import by the same convention — so each write site gains one
call before its existing `Set-Content`, not a rewrite.

**The outbox.** `Add-DecisionSyncOutboxEntry` writes the full record to
`<BotRoot>/.control/fleet/decision-outbox/<dec-id>.json` when `impact -eq 'high'`, when
`stakeholders` is non-empty, or when the caller passes an explicit force flag (the manual CLI path).
Enqueue is last-write-wins on the decision ID: a record edited twice before the next tick syncs once,
at its latest version. A `force` marker and a stashed `server_record` from a prior 409 live on the
same envelope, not in a second file.

**The drain.** `Start-ControlPlaneRegistration` (`ControlPlaneClient.psm1:161-230`) already runs a
background runspace that POSTs a heartbeat every `heartbeat_seconds` and executes any commands the
response carried (`:190-195`). The drain is one more step in that tick body: enumerate the outbox,
POST each envelope through `Invoke-ControlPlaneRequest` (`:94-120`, already stamping
`X-Dotbot-Mothership-Key` from `control_plane.api_key`), delete the entry on 2xx, and on 409 keep the
entry while writing the returned `server_record` onto it. Retry costs nothing — the next tick picks
it up. The runspace imports `Dotbot.Runtime.psd1` and nothing else (`:185`), so the drain function
must be reachable from that manifest; it lives in a new nested module registered alongside the seven
already listed at `src/runtime/Modules/Dotbot.Runtime/Dotbot.Runtime.psd1:14-21`, and that module
imports `Dotbot.Decisions` by relative path the way `FleetAPI.psm1:18-20` imports `Dotbot.Settings`.

**The Mothership store.** `Add-FleetDecision` and `Get-FleetDecisions` join `FleetAPI.psm1`, storing
one record per file at `<ControlDir>/fleet/decisions/<instance_id>/<dec-id>.json` through the existing
atomic `Write-FleetJson` (`:76-86`) and reading through `Read-FleetJson` (`:70-74`).
`Get-FleetDecisions` scans those directories and filters on impact, status, outpost and stakeholder.
Directory naming reuses the same identifier-sanitising pattern as `Get-FleetRuntimePath` (`:58-62`).

**Optimistic concurrency.** The compare lives inside `Add-FleetDecision`. Incoming version greater
than or equal to stored wins and overwrites. Incoming version lower than stored returns
`_statusCode = 409` with the stored record on the `server_record` key. `force: true` on the envelope
overwrites regardless, and in both the conflict and the forced-overwrite case a line carrying both
sides is appended to `<ControlDir>/fleet/decisions/_audit/<dec-id>.jsonl`. A record arriving with no
`version` at all is treated as version 0 and rejected with a distinct error rather than silently
stored — that is the assertion that catches a missed stamp at a writer.

**The routes.** `POST /api/fleet/{instance_id}/decisions` and `GET /api/fleet/decisions` are inserted
into the fleet block at `src/ui/server.ps1:851-959`, each guarded by `Test-FleetControlPlaneAuth`
exactly as its five neighbours are. One gotcha the briefing did not surface: the CSRF exemption at
`src/ui/server.ps1:806-813` matches `'/api/fleet/runtimes/*'` specifically, so a POST to
`/api/fleet/{instance_id}/decisions` would be rejected with 403 before reaching any handler. The
predicate has to widen to cover the whole authenticated fleet namespace.

**Delivery.** `Send-DecisionNotification` joins
`src/runtime/Modules/Dotbot.Notification/Dotbot.Notification.psm1`, building a card body and calling
the existing private `Send-ServerNotification` (`:105-178`) with a composite key derived from
`<instance_id>-<dec-id>-<version>` so a re-delivered version is idempotent. `Send-ServerNotification`
requires a non-empty `recipients` on its settings object (`:159-162`), so the caller passes a cloned
notification-settings object with `recipients` replaced by the decision's `stakeholders`. The new
function must be added to the export list at `:1121-1137`; `Send-ServerNotification` itself stays
private. Nothing in `src/server-dotnet` changes — the card reaches `DeliveryOrchestrator` and the
Teams/Email/Jira/Slack providers unmodified.

**The setting.** `sync_decisions` (default `true`) is declared on the `control_plane` block at
`content/settings/settings.default.json:96-101` — that block, not `mothership`, because the fleet
registry and the control-plane key are what this feature uses. It is read in
`Get-ControlPlaneSettings` (`ControlPlaneClient.psm1:12-52`), which projects a four-field object at
both of its return sites (`:18-23` for the `DOTBOT_MOTHERSHIP_URL` env override and `:45-50` for the
merged-settings path); both projections gain the field. The drain skips its step when it is false.

**The CLI and the UI.** `dotbot decision sync --id <id> [--force]` dispatches from
`bin/dotbot.ps1:764-855` to `src/cli/decision.ps1` (new), which enqueues the named record with the
force flag set and reports where it landed. The Decisions tab gains an "All outposts" scope that
switches `_loadDecisions` (`src/ui/static/modules/decisions.js:52-64`) from `/api/decisions` to
`GET /api/fleet/decisions`, with a conflict badge in `_renderList` (`:66`) and a keep-local /
keep-server diff on an expanded conflicted row.

## Changes By File

| File | Change |
|---|---|
| `src/runtime/Modules/Dotbot.Decisions/Dotbot.Decisions.psd1` (new) | Module manifest, following `src/runtime/Modules/Dotbot.Settings/Dotbot.Settings.psd1`. Exports `Set-DecisionVersionStamp` and `Add-DecisionSyncOutboxEntry`. |
| `src/runtime/Modules/Dotbot.Decisions/Dotbot.Decisions.psm1` (new) | The two functions. `Set-DecisionVersionStamp` sets `version` to 1 when absent, otherwise increments, and sets `updated_at`; it must accept both the `[ordered]` hashtable `New-Decision` builds and the `PSCustomObject` the update paths get from `ConvertFrom-Json`. `Add-DecisionSyncOutboxEntry` applies the qualify rule and writes the envelope temp-then-rename. |
| `src/runtime/Modules/Dotbot.Runtime/Private/DecisionSync.psm1` (new) | `Invoke-DecisionOutboxDrain -Settings -BotRoot`: enumerate, POST, delete on 2xx, retain-plus-stash on 409, leave in place on transport error. Imports `Dotbot.Decisions` by relative path. |
| `src/runtime/Modules/Dotbot.Runtime/Dotbot.Runtime.psd1` | Register `src/runtime/Modules/Dotbot.Runtime/Private/DecisionSync.psm1` (new) in `NestedModules` (`:14-21`) and export `Invoke-DecisionOutboxDrain` so the heartbeat runspace can reach it. |
| `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` | Add `sync_decisions` to both settings projections (`:18-23`, `:45-50`); call `Invoke-DecisionOutboxDrain` inside the heartbeat tick body (`:186-200`), inside the existing `try` so a drain failure cannot kill the loop. |
| `src/ui/modules/DecisionAPI.psm1` | Import `Dotbot.Decisions`; stamp and enqueue at the three primary write sites — `:184` (`New-Decision`), `:226` (`Update-Decision`), `:288` (`Set-DecisionStatus`) — and stamp the sibling `supersedes` write at `:276`. Add `version` and `updated_at` to the record shape at `:161-179`. |
| `src/mcp/tools/decision-create/script.ps1` | Add `version` and `updated_at` to the hashtable at `:53-71`; stamp and enqueue before the write at `:73`. |
| `src/mcp/tools/decision-update/script.ps1` | Stamp and enqueue before the write at `:59`. Records loaded from disk may predate the field, so the stamp must add it rather than assume it. |
| `src/mcp/tools/decision-mark-accepted/script.ps1` | Stamp and enqueue before the write at `:36`. |
| `src/mcp/tools/decision-mark-deprecated/script.ps1` | Stamp and enqueue before the write at `:32`. |
| `src/mcp/tools/decision-mark-superseded/script.ps1` | Stamp and enqueue before the write at `:51`; stamp the sibling `supersedes` write at `:41`. |
| `src/mcp/dotbot-mcp.ps1` | Import `Dotbot.Decisions` alongside the three modules already imported at `:78-85`, so all five tool scripts see the functions. |
| `src/ui/modules/FleetAPI.psm1` | Add `Get-FleetDecisionDir` / `Get-FleetDecisionPath` beside `Get-FleetRuntimeDir` (`:36-42`) and `Get-FleetRuntimePath` (`:58-62`), reusing the identifier-sanitising pattern; add `Add-FleetDecision` (version compare, 409 with `server_record`, `force` overwrite, audit append) and `Get-FleetDecisions` (scan plus impact/status/outpost/stakeholder filters); create the decisions dir in `Initialize-FleetAPI` (`:21-34`); export both. |
| `src/ui/server.ps1` | Widen the CSRF exemption predicate at `:806-813` from `/api/fleet/runtimes/*` to the authenticated fleet namespace; add `POST /api/fleet/{instance_id}/decisions` and `GET /api/fleet/decisions` to the fleet block (`:851-959`) with the same `Test-FleetControlPlaneAuth` guard and `_statusCode` unwrapping the neighbours use. |
| `src/runtime/Modules/Dotbot.Notification/Dotbot.Notification.psm1` | Add `Send-DecisionNotification` calling the private `Send-ServerNotification` (`:105-178`) with stakeholders substituted for `recipients` and a deterministic composite key; add it to the export list at `:1121-1137`. |
| `content/settings/settings.default.json` | Add `"sync_decisions": true` to the `control_plane` block (`:96-101`). |
| `bin/dotbot.ps1` | Add a `"decision"` case to the dispatch switch (`:764-855`) following the `status` / `doctor` pattern, and add the verb to the help text that `tests/Test-CliDispatch.ps1` pins. |
| `src/cli/decision.ps1` (new) | `sync --id <dec-id> [--force]`: locate the record across the four status directories, stamp if needed, enqueue with force, and report the outbox path and current version. Advanced-function parameter binding, matching `src/cli/status.ps1`. |
| `src/ui/static/modules/decisions.js` | Scope state (this outpost / all outposts) switching the fetch in `_loadDecisions` (`:52-64`); render outpost and version columns and a conflict badge in `_renderList` (`:66`); keep-local / keep-server diff on an expanded conflicted row, keep-local re-POSTing with `force: true`. |
| `src/ui/static/index.html` | Scope toggle markup above `#decision-list` in the Decisions pane (`:602-606`). |
| `tests/Test-Runtime.ps1` | Extend the fleet block (`:524-555`) with `Add-FleetDecision` / `Get-FleetDecisions` cases, and the control-plane block (`:161`) with `sync_decisions` and outbox/drain cases. |
| `tests/Test-DecisionSync.ps1` (new) | The writer-coverage walk and the version/outbox unit cases described below. |
| `tests/Run-Tests.ps1` | Register `tests/Test-DecisionSync.ps1` (new) among the Layer 1 entries (`:136-154`) and fold its exit code into that layer's aggregation. |
| `tests/Test-CliDispatch.ps1` | Extend the help-text/verb-list pin to include `decision`, and add an unknown-subcommand exit-code case. |

## Sequencing

1. **Record shape and stamping module.** Create `src/runtime/Modules/Dotbot.Decisions/` (new), add `version`
   and `updated_at` to the record built at `src/ui/modules/DecisionAPI.psm1:161-179` and
   `src/mcp/tools/decision-create/script.ps1:53-71`, and wire `Set-DecisionVersionStamp` into all ten
   write sites. Reviewable alone: existing records gain a field, nothing syncs yet.
2. **Writer-coverage test.** Add `tests/Test-DecisionSync.ps1` (new) with the walk that fails if any
   decision write site lacks a stamp call, and register it in `tests/Run-Tests.ps1`. Landing this
   immediately after step 1 is what keeps the eighth writer from being forgotten later.
3. **Mothership store and routes.** `Add-FleetDecision` / `Get-FleetDecisions` in `FleetAPI.psm1`,
   the two routes in `src/ui/server.ps1`, and the CSRF-exemption widening. Exercisable end to end
   with `curl` against a running dashboard before any outpost pushes.
4. **Outbox and drain.** `Add-DecisionSyncOutboxEntry`, `src/runtime/Modules/Dotbot.Runtime/Private/DecisionSync.psm1` (new), the manifest
   registration, the heartbeat tick call, and the `sync_decisions` setting. This is the step that
   makes an automatic sync happen.
5. **Delivery.** `Send-DecisionNotification` and its export. Independently testable against the mock
   notification server the existing QA suites use.
6. **CLI.** `bin/dotbot.ps1` dispatch, `src/cli/decision.ps1` (new), help text and its test pin.
7. **UI.** Scope toggle, outpost/version columns, conflict badge, keep-local / keep-server diff.
   Last because everything it displays already exists and is verifiable without it.

## Testing Strategy

**Writer coverage — the one test this proposal exists to justify.** In
`tests/Test-DecisionSync.ps1` (new), enumerate the decision write sites by source scan: every
`Set-Content` in `src/ui/modules/DecisionAPI.psm1` and in each
`src/mcp/tools/decision-*/script.ps1`, and assert that each is preceded within its enclosing function
by a `Set-DecisionVersionStamp` call. The assertion is on the count and location of matches, so a new
writer added later fails the test until it is stamped. Pair it with a behavioural case: create a
record through `New-Decision`, mark it accepted through the MCP `decision-mark-accepted` path, update
it through `Update-Decision`, and assert `version` reads 1, 2, 3 with a strictly increasing
`updated_at`. This is the identified silent-failure risk and it should not rest on review.

**Version and outbox unit cases**, same file: a record with no `version` gets 1, not 2; a
`medium`-impact record with no stakeholders does not enqueue; the same record with one stakeholder
does; a `high`-impact record with no stakeholders does; two enqueues of the same decision ID leave one
file at the later version; the manual force path enqueues a record that does not otherwise qualify.

**Mothership store**, extending the fleet block in `tests/Test-Runtime.ps1:524-555`, which already
calls `Initialize-FleetAPI` against a temp `.control` and asserts on `Test-FleetControlPlaneAuth` and
`Register-FleetRuntime`. Add: `Add-FleetDecision` stores and `Get-FleetDecisions` returns it; a second
push at a higher version overwrites; a push at a lower version returns `_statusCode` 409 with a
`server_record` whose `version` matches what is stored; the same push with `force` overwrites and
leaves exactly one appended line in `fleet/decisions/_audit/<dec-id>.jsonl` carrying both sides; a
push with no `version` is rejected; each of the four filters narrows a fixture set of records spread
across two `instance_id` directories, and combined filters intersect.

**Control-plane settings and drain**, extending `tests/Test-Runtime.ps1:161`: `sync_decisions`
defaults to true and survives both projections in `Get-ControlPlaneSettings`, including the
`DOTBOT_MOTHERSHIP_URL` env-override path; `Invoke-DecisionOutboxDrain` against a stub that returns
2xx deletes the entry, against one that returns 409 retains it with `server_record` written onto the
envelope, and against one that throws leaves it untouched for the next tick.

**Route wiring**, in `tests/Test-ServerStartup.ps1` where the dashboard is already started against a
temp project: `POST /api/fleet/<id>/decisions` without the mothership key returns 401 and not 403 —
that distinction is the regression guard for the CSRF-exemption widening — and with the key returns
success; `GET /api/fleet/decisions?impact=high` returns only the high-impact fixture.

**CLI**, in `tests/Test-CliDispatch.ps1`, which already pins the dispatcher's verb list against the
help text: extend that pin to include `decision`, assert `dotbot decision` with no subcommand and
`dotbot decision sync` with no `--id` both exit non-zero, and assert `dotbot decision sync --id`
against a real fixture record writes an outbox entry.

Delivery is covered by the existing mock-server QA suites rather than a new one:
`Send-DecisionNotification` is a thin caller over `Send-ServerNotification`, and asserting that it
produces a card whose recipients are the decision's stakeholders is enough.

## Risks And Trade-offs

**The version stamp is duplicated across ten call sites and fails silently.** Miss one — the sibling
`supersedes` write at `src/ui/modules/DecisionAPI.psm1:276` and its twin at
`src/mcp/tools/decision-mark-superseded/script.ps1:41` are the easy ones to overlook — and that path
writes a record whose `version` is stale relative to its content. The next sync from a correct writer
then wins a comparison it should have lost, and a real edit is silently overwritten. Two defences:
`Add-FleetDecision` rejects a record with no `version` outright rather than defaulting it, and the
writer-coverage walk in step 2 fails the build if a write site is unstamped. Neither catches a stamp
that runs against the wrong object, which is why the behavioural 1/2/3 sequence is in the same test.

**A decision made with no runtime up syncs late, not never.** The drain runs only inside the
heartbeat runspace, which exists only while a runtime with `control_plane.enabled` is running. An MCP
session or a dashboard edit against a stopped runtime enqueues correctly and the entry sits until the
next runtime start. This is an accepted consequence of putting the drain on the channel that already
exists. It is visible — the outbox directory is inspectable and `dotbot decision sync` reports the
pending entry — but it is not an alert.

**Stakeholders receive a question-shaped card.** `Send-ServerNotification` is the question-delivery
two-step (`POST /api/templates` then `POST /api/instances`), so an informational decision arrives
looking like something awaiting an answer. This is the price of not touching
`DeliveryOrchestrator.cs`, and it will read oddly to a first-time recipient. A non-question delivery
seam is the obvious follow-up and this does not block it.

**The aggregate read is a directory scan.** `Get-FleetDecisions` enumerates and parses every stored
record on each call. At a fleet of tens of outposts with tens to hundreds of decisions each this is
fine; at thousands it is not, and the dashboard polls. No index is maintained, so the fix when it is
needed is a real change rather than a tuning knob.

**Version is per-record and monotonic per-writer, not a vector clock.** Two outposts cannot both hold
the same decision ID today — IDs are minted locally with a random suffix — so this is safe now. If
decisions are ever pulled down and re-edited elsewhere, equal versions with different content become
representable and the last writer wins with no conflict raised. The audit log records what happened;
it does not prevent it.

**Widening the CSRF exemption widens an attack surface.** The exemption at
`src/ui/server.ps1:806-813` currently covers `/api/fleet/runtimes/*` and must grow to cover the new
route. The predicate already conjoins `Test-FleetControlPlaneAuth`, so an unauthenticated
cross-origin POST is still rejected — but only if `control_plane.api_key` is set. When it is empty,
`Test-FleetControlPlaneAuth` returns true unconditionally (`FleetAPI.psm1:52`), and the widened
exemption then admits any cross-origin POST to the fleet namespace. That is pre-existing behaviour
for the runtimes routes; this change extends its blast radius, and the exemption should be widened by
explicit path list rather than by a `/api/fleet/*` prefix glob.

**No migration for existing records.** Decisions already on disk have no `version`. They acquire one
on their next edit; until then they cannot sync, and a manual `dotbot decision sync --id` on an
unedited record must stamp it first — which the CLI does, and which means the first sync of a legacy
record is also its first edit.

## Out Of Scope

- **Extracting the writers into one owning module.** Option B's refactor of
  `src/ui/modules/DecisionAPI.psm1` and the seven `src/mcp/tools/decision-*/script.ps1` into a single
  owner is not attempted. It remains available as a follow-up, and this proposal does not foreclose
  it: the stamp already lives in a shared module, so the extraction would delete call sites rather
  than rework them.
- **Any change to `src/server-dotnet`.** `src/server-dotnet/src/Dotbot.Server/Services/Delivery/DeliveryOrchestrator.cs`
  and `src/server-dotnet/src/Dotbot.Server/Program.cs` are untouched. No `DeliverDecisionAsync`, no
  `POST /api/decisions/deliver`. The card-shape compromise above is the direct cost.
- **SQLite or any query engine.** The Mothership store stays JSON-file-per-record, consistent with
  the existing fleet registry. The issue's SQLite framing is not adopted.
- **A dedicated Fleet - Decisions dashboard pane.** The cross-outpost view is a scope toggle on the
  existing Decisions tab, because #547's fleet dashboard does not exist in the tree —
  `src/ui/static/modules/fleet.js` is a runtime picker, not a page.
- **Per-stakeholder channel routing.** Every stakeholder is delivered on the single configured
  channel. Resolving a stakeholder to a person and a preferred channel is blocked on the people
  registry in #98, which is open and unbuilt.
- **Adding `/api/decisions` to the proxy whitelist.** `Convert-FleetApiPathToRuntimePath`
  (`src/ui/modules/FleetAPI.psm1:195-213`) is left alone; read-through to a live outpost's local
  decisions stays unavailable. The pushed copy is what the Mothership serves.
- **The `MothershipClient.psm1` rename.** The outstanding rename from #544 is not performed here.
  Doing it inside this change would put a file move in the same diff as new behaviour on the file
  being moved.
- **Deleting or unsyncing a decision.** There is no delete path in the local API today and none is
  added; a record removed from an outpost persists in the Mothership store.
