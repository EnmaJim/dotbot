# Approach Options: Issue #596

## What Needs Building

Cross-project visibility for decision records. Nothing on the sync path exists today: there is no Mothership-side decision store, no `POST /api/fleet/{instance_id}/decisions` ingest (and the CSRF gate at `server.ps1:808` actively blocks any fleet sub-path outside `/api/fleet/runtimes/*`), no aggregated `GET /api/fleet/decisions`, no `Sync-Decisions` on the outpost, no `dotbot decision` CLI arm at all, no `version` field or audit retention on the record, and no decision-shaped entry point into `DeliveryOrchestrator`. Two structural facts constrain everything: the record has **two independent writers** (`DecisionAPI.psm1:161` and `src/mcp/tools/decision-create/script.ps1:51`) that must stay in lockstep, and the issue's server-side plan targets a .NET `FleetController` over SQLite — an architecture the repo does not have. The fleet layer is PowerShell (`FleetAPI.psm1` + `server.ps1`) over atomic JSON-on-disk, and both options below stay there. Adopting SQLite would be a new dependency and a new persistence idiom, not a reuse, so neither option proposes it.

## Option A - Ride the heartbeat, mirror-only store

**Builds:**
- `src/ui/modules/DecisionAPI.psm1` — an `Add-DecisionSyncQueueEntry` helper and a call to it at the tail of `New-Decision` (L186) when `impact` is `high` or `stakeholders` is non-empty. Queue entries are one JSON file each under `.bot/.control/decision-sync/pending/`.
- `src/mcp/tools/decision-create/script.ps1` — the same tail call (L74), so the second writer enqueues too.
- `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` — the heartbeat loop (L188) drains up to N queue entries per beat and attaches them as a `decisions` array on the existing heartbeat body; on an ack in the response, deletes the queue file.
- `src/ui/modules/FleetAPI.psm1` — `Save-FleetDecision` writing to `.bot/.control/fleet/decisions/<instance_id>/<dec-id>.json` via the existing `Write-FleetJson` (L76); `Get-FleetDecisions` aggregating with `status` / `impact` / `instance_id` / `type` filters; `Update-FleetRuntimeHeartbeat` (L120) grows a `decisions` branch and returns `decision_acks` alongside `commands` (L140).
- `src/ui/server.ps1` — one new **GET** route `/api/fleet/decisions`. No POST, therefore **no change to the CSRF gate at L808**.
- `bin/dotbot.ps1` + `src/cli/decision-sync.ps1` — a `decision` arm dispatching `sync --id <id>`, which enqueues and reports queued.
- `src/ui/static/modules/decisions.js` + `index.html` — a Fleet/Project toggle on the existing Decisions tab, sourcing `/api/fleet/decisions` in fleet mode, with a project-name column.
- `content/settings/settings.default.json` — `control_plane.decision_sync: { enabled, impact_threshold, batch_size }`.
- `tests/Test-Runtime.ps1` — queue-drain and aggregate-filter tests following the fleet pattern at L524–551.

**Reuses:** the entire #544 transport (registration, heartbeat loop, `Invoke-ControlPlaneRequest`) unchanged in shape; `Write-FleetJson` for atomic storage; `Test-FleetControlPlaneAuth` implicitly, since the heartbeat route already enforces it; the `{instance_id}` = workspace GUID already sent as `runtime_id` (`ControlPlaneClient.psm1:70`); the existing Decisions tab as the surface. Notably `Update-FleetRuntimeHeartbeat` copies body fields from a fixed allowlist (L135), so an outpost sending `decisions` to an older Mothership is silently ignored rather than erroring — the change is backward-compatible in both directions.

**Cost:** small-to-moderate. No new HTTP POST route, no CSRF change, no record-shape change, no second writer to unify, no .NET work. Roughly one new function pair in `FleetAPI.psm1`, a queue module, a heartbeat branch, a CLI script, and a UI toggle.

**Risk:** the heartbeat is a 5-second hot path in a background runspace; attaching payloads grows it, and a bug there degrades registration itself — mitigated by a hard `batch_size` cap and a try/catch that drops the batch rather than the beat. Sync is asynchronous, so `dotbot decision sync --id` can only report *queued*, never *delivered*; an operator watching for confirmation gets it from the fleet list, not the command. Sync requires a live runtime — a decision created via MCP with no runtime up sits in the queue until one starts (durable, but invisible meanwhile). The Mothership copy is a read-only mirror, so a decision edited locally after sync is stale there until the next update re-enqueues it, which means `Update-Decision` (L191) and `Set-DecisionStatus` (L233) also need the enqueue tail — three call sites, not one.

**Leaves open:** the entire appended concurrency section — no `version` field, no `409 Conflict`, no `force: true`, no diff/resolution UI, no audit log retaining both versions. Last-write-wins by `synced_at`. Also leaves open stakeholder-to-channel routing through `DeliveryOrchestrator`; synced decisions become visible but do not notify anyone. The two decision writers stay duplicated.

## Option B - Versioned record behind a single writer, with a dedicated ingest endpoint

**Builds:**
- **New `src/ui/modules/DecisionStore.psm1`** — the seam. One canonical record builder and one mutation path, adding `version` (integer, starts at 1) and `synced_at` / `sync_state`. `DecisionAPI.psm1` (L111, L191, L233) and `src/mcp/tools/decision-create/script.ps1` (L51) both collapse onto it, ending the duplicate-writer problem. `Update-Decision` and `Set-DecisionStatus` increment `version` and write the prior record to `.bot/workspace/decisions/.history/<dec-id>/v<n>.json` instead of destroying it (today L288 deletes the source outright).
- `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` — `Sync-Decisions` / `Sync-Decision -Id -Force`, posting directly via `Invoke-ControlPlaneRequest` (L94) and interpreting `409`.
- `src/ui/modules/FleetAPI.psm1` — `Save-FleetDecision` with optimistic concurrency: reject with `409` and the Mothership's current record when the incoming `version` is not `stored.version + 1`; accept unconditionally on `force: true`, writing both sides into `.bot/.control/fleet/decisions/.conflicts/<instance_id>/<dec-id>-<utc>.json`. Plus `Get-FleetDecisions` with filtering.
- `src/ui/server.ps1` — new `POST /api/fleet/{instance_id}/decisions` and `GET /api/fleet/decisions`, **and a widened CSRF exemption at L808** so the new path is not rejected as `403 Missing CSRF header` (the `-like '/api/fleet/runtimes/*'` test must also admit `/api/fleet/*/decisions`).
- `src/ui/static/modules/decisions.js` — fleet list plus a conflict-diff modal (field-by-field local vs. Mothership) with Keep-Local (force re-sync) / Keep-Remote actions.
- A decision-to-delivery adapter in front of `DeliveryOrchestrator.DeliverToAllAsync` (`DeliveryOrchestrator.cs:48`), which today takes `QuestionInstance` + `QuestionTemplate` and resolves recipients through `UserResolverService` — either a synthetic question-shaped payload or a new generic entry point.
- `bin/dotbot.ps1` + `src/cli/decision-sync.ps1` with `--id` and `--force`; settings keys; a migration for existing records lacking `version` (treat absent as 0); tests for conflict, force, and history retention.

**Reuses:** `Invoke-ControlPlaneRequest`, `Test-FleetControlPlaneAuth`, `Write-FleetJson`, the `{instance_id}` GUID, the `impact` / `stakeholders` fields already on the record, and the Decisions tab as the host for the diff UI.

**Cost:** large. The `DecisionStore.psm1` refactor touches every decision mutation path across two processes and must not break the existing `/api/decisions` routes (`server.ps1:2695–2775`) or the MCP tool. The delivery adapter reaches into a .NET service in a different process and language from everything else here. Realistically this is several units of work, not one.

**Risk:** the writer unification is the sharp edge — `DecisionAPI.psm1` and the MCP script produce subtly different shapes today (`[ordered]` versus plain hashtable, different `alternatives_considered` normalisation), so collapsing them can change on-disk output for records nothing asked to change. Widening the CSRF exemption at L808 loosens a security control to admit a POST route; a loosely written pattern admits more than intended. The concurrency design is speculative: sync is outpost-to-Mothership only and the Mothership store is not editable by anything in this proposal, so there is no second writer for `version` to protect against — the 409/force/diff machinery may be built for a conflict that cannot yet occur. And #547 shipped only an 89-line runtime picker (`fleet.js`), not a fleet dashboard, so the diff UI has no established fleet surface to live in.

**Leaves open:** stakeholder resolution stays email-only (#98 is open and unbuilt; no people registry exists). Mothership-side decision editing — the thing that would make the conflict machinery load-bearing — is still not built. No cross-outpost decision read-back into the originating project.

## Recommendation

**Option A.** It delivers what the issue is actually titled — cross-project visibility — over transport that already works, and it does so without touching the record shape, the duplicate writers, or the CSRF gate, which are the three places a mistake here would be expensive. Option B's concurrency layer is the larger half of its cost and guards a conflict that cannot occur until the Mothership becomes a decision *writer*, which nothing in this issue proposes; building it now is speculative work against a hollow UI dependency (#547). If sign-off wants B's durability without its full cost, the `version` field and history retention can be lifted into A cheaply — it is the 409/force/diff/delivery stack that carries the weight.

## Decision

**Selected: Option A - Ride the heartbeat, mirror-only store.**

Operator's answer, verbatim:

> A: Ride the heartbeat, mirror-only store

### What The Proposal Must Therefore Cover

The proposal is scoped to Option A as written above, and must specify:

1. **Queue on the write path.** `Add-DecisionSyncQueueEntry` in `src/ui/modules/DecisionAPI.psm1`, writing one JSON file per entry under `.bot/.control/decision-sync/pending/`. Enqueue is gated on `impact` being `high` or `stakeholders` being non-empty.
2. **All enqueue call sites.** Not just creation. `New-Decision` (`DecisionAPI.psm1:186`), `Update-Decision` (L191) and `Set-DecisionStatus` (L233), plus the second writer at `src/mcp/tools/decision-create/script.ps1:74`. Option A's mirror goes stale unless updates re-enqueue, so all four are in scope. The two writers stay duplicated — unifying them was Option B and is explicitly out of scope.
3. **Heartbeat drain.** `src/runtime/Modules/Dotbot.Runtime/Private/ControlPlaneClient.psm1` (L188) drains at most `batch_size` entries per beat, attaches them as a `decisions` array on the existing heartbeat body, and deletes each queue file only on ack. A failure in the drain must drop the batch, never the beat — the proposal must state the try/catch boundary explicitly, because the heartbeat runs on a 5-second background runspace and registration depends on it.
4. **Mothership store and ack.** `Save-FleetDecision` / `Get-FleetDecisions` in `src/ui/modules/FleetAPI.psm1`, storing at `.bot/.control/fleet/decisions/<instance_id>/<dec-id>.json` through the existing `Write-FleetJson` (L76). `Update-FleetRuntimeHeartbeat` (L120) grows a `decisions` branch and returns `decision_acks` alongside `commands` (L140). The body-field allowlist at L135 is what makes an old Mothership ignore `decisions` silently — the proposal should name that as the backward-compatibility mechanism rather than adding a version negotiation.
5. **Read-only route.** One new `GET /api/fleet/decisions` in `src/ui/server.ps1` with `status` / `impact` / `instance_id` / `type` filters. **No POST route, and no change to the CSRF gate at `server.ps1:808`** — leaving that gate untouched is a defining property of the selected option, not an omission.
6. **CLI.** A `decision` arm in `bin/dotbot.ps1` dispatching to `src/cli/decision-sync.ps1` for `sync --id <id>`. It reports *queued*, not *delivered*; the proposal must not promise synchronous confirmation.
7. **UI.** A Fleet/Project toggle on the existing Decisions tab (`src/ui/static/modules/decisions.js`, `index.html`) with a project-name column in fleet mode. No conflict-diff modal.
8. **Settings and tests.** `control_plane.decision_sync: { enabled, impact_threshold, batch_size }` in `content/settings/settings.default.json`; queue-drain and aggregate-filter tests in `tests/Test-Runtime.ps1` following the fleet pattern at L524-551.

### Explicitly Out Of Scope

The proposal must state these as non-goals rather than silently omitting them: no `version` field, no `409 Conflict`, no `force: true`, no diff or resolution UI, no audit retention of superseded records — conflict resolution is last-write-wins by `synced_at`. No unification of the two decision writers. No `DeliveryOrchestrator` integration; synced decisions become visible in the fleet view but notify nobody. No SQLite and no .NET `FleetController` — the issue's server-side plan targets an architecture this repository does not have, and the fleet layer stays PowerShell over atomic JSON-on-disk.

### Known Gap To Acknowledge

Sync requires a live runtime. A decision created through the MCP tool with no runtime running sits in the queue durably but invisibly until one starts. This is accepted under Option A; the proposal should surface it as a documented limitation rather than design around it.
