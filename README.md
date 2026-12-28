# CortexEx

Runtime intelligence for [Cortex](https://github.com/jsvitolo/cortex) -- Elixir MCP tools for code analysis, debugging, and observability.

See the [diagnostics roadmap in Portuguese](docs/roadmap.html) for proposed features, priorities and acceptance criteria.

## Installation

Add `cortex_ex` to your `mix.exs`:

```elixir
def deps do
  [{:cortex_ex, "~> 0.1", only: :dev}]
end
```

Then in your `lib/my_app_web/endpoint.ex`, add before the `if code_reloading?` block:

```elixir
if Mix.env() == :dev do
  plug CortexEx
end
```

## Available Tools

### v0.1 -- Code Intelligence

| Tool | Description |
|------|-------------|
| `xref_graph` | Cross-reference dependency graph from the Elixir compiler (100% accurate) |
| `xref_callers` | Find all callers of a module |
| `ecto_schemas` | List all Ecto schemas with fields, types, and associations |
| `routes` | List Phoenix routes with methods, paths, controllers, pipelines |
| `contexts` | List Phoenix contexts with public functions |
| `project_eval` | Evaluate Elixir code in the project runtime |
| `get_docs` | Get documentation for modules and functions |

### v0.2 -- Runtime Diagnostics

| Tool | Description |
|------|-------------|
| `supervisor_restarts` | Compare live restart budgets with recent OTP child failures |
| `recent_errors` | Inspect failure types, stack frames and nearby log groups |
| `get_errors` | Recent captured exceptions with stacktraces |
| `get_error_detail` | Full detail of a specific error by ID |
| `get_error_frequency` | Error frequency grouped by type + module + function |
| `clear_errors` | Clear captured errors and supervisor reports |
| `get_logs` | Recent log entries with level/metadata filtering |
| `clear_logs` | Clear log buffer |
| `recent_requests` | Recent HTTP request/response pairs |
| `request_detail` | Full detail of a specific request |

### v0.3 -- Process Introspection

| Tool | Description |
|------|-------------|
| `supervision_tree` | Supervision tree of the running application |
| `process_info` | Detailed info about a specific process |
| `oban_queues` | Oban queues with concurrency limits |
| `oban_diagnose` | Local producer status, worker timings, progress and optional database backlog |
| `oban_workers` | Oban worker modules |
| `failed_jobs` | Recently failed Oban jobs |
| `retry_job` | Retry a failed Oban job |
| `app_config` | Application configuration |

### v0.4 -- Observability

| Tool | Description |
|------|-------------|
| `telemetry_metrics` | Recent events or latency percentiles, volume and errors by operation |
| `slow_queries` | Ecto queries exceeding duration threshold |
| `ecto_diagnose` | Repeated query fingerprints, potential N+1 reads and pool wait per request |
| `slow_requests` | HTTP requests exceeding duration threshold |
| `live_views` | Active Phoenix LiveView processes |
| `liveview_diagnose` | Memory by view, callback latency and optional assign size comparisons |
| `live_view_assigns` | Assigns for a specific LiveView |
| `emqx` | Aggregate MQTT queue drops, session takeovers and overload protection signals |
| `mnesia` | Lock waits and blocker PIDs, transaction counters, replica and node availability |
| `cowboy`, `ranch` | Local listener capacity, acceptors and optional HTTP stream counts |
| `benchmark` | Compare approved functions under Mix in the test environment |
| `module_code` | Locate compiled Elixir functions and inspect macro expansion metadata |
| `stale_code` | Compare loaded BEAM code with disk and locate old stack references |
| `native_code` | List loaded modules with native functions (NIFs) |
| `pubsub_diagnose` | Anonymized local topics, mailbox growth and optional broadcast observations |
| `pubsub_topology` | Raw PubSub topics and subscriber PIDs (requires data access) |

### v0.5 -- Cortex Integration

| Tool | Description |
|------|-------------|
| `run_impacted_tests` | Run tests matching changed source files |
| `run_stale_tests` | Run `mix test --stale` using the compiler's stale detection |
| `save_to_cortex_memory` | Format a memory payload for Cortex MCP `memory(action="save")` |
| `sync_errors_to_memory` | Collect frequent errors as anti_pattern memories |
| `plan_migration` | Suggest an Ecto migration template from a schema module |
| `search_hex_docs` | Search HexDocs (https://search.hexdocs.pm) filtered by project deps |

### v0.6 -- Auth & Access Control

Everything needed to run cortex_ex in **production**: OAuth 2.1 resource-server
auth (MCP spec 2025-06-18 / RFC 9728), a per-email allowlist with read/write
permissions stored in the host app's database, an admin LiveView, and audit
logging.

With no config, cortex_ex behaves exactly as before (open, dev-only) and logs
a warning at boot.

#### 1. Authentication (OAuth 2.1 resource server)

cortex_ex validates RS256 JWTs issued by an external authorization server
(WorkOS AuthKit, Auth0, or any OIDC-compliant AS) that brokers Google login:

```elixir
# config/runtime.exs
config :cortex_ex, CortexEx.Auth,
  issuer: "https://your-tenant.authkit.app",
  audience: "https://app.empresa.com/cortex_ex/mcp",
  allowed_domain: "empresa.com"
  # optional: jwks_uri, email_claim, resource, jwks_ttl_seconds
```

Claude discovers the auth flow automatically: a 401 with `WWW-Authenticate`
points at `/.well-known/oauth-protected-resource/cortex_ex/mcp`, and the OAuth
flow (dynamic client registration + browser login) runs from there. The
`.mcp.json` needs only the URL.

**Required AS-side configuration** (the library's email-domain check is defense
in depth, not a substitute):

- Allow **only** the Google connection, restricted to your Workspace domain
  (WorkOS: SSO connection scoped to the org; Auth0: single Google connection +
  an Action checking the `hd` claim).
- Put the user's `email` into the **access token** (WorkOS JWT template /
  Auth0 post-login Action). If it lands under a namespaced claim, set
  `email_claim`.

#### 2. Allowlist & permissions

Domain restriction alone is coarse — each email must also be allowlisted, with
a permission level. The five access levels are listed below.

| Level | Tools | Who |
|---|---|---|
| `:read` | Metadata and introspection: `socket_tuning`, `port_info`, `cluster`, `bandit`, `cowboy`, `ranch`, `mnesia`, `emqx`, `telemetry_handlers`, `vm_config`, `binary_leak`, `memory_breakdown`, `heap_growth`, `gc_pressure`, `native_memory`, `broadway`, `broadway_metrics`, `broadway_diagnose`, `rabbitmq_queues`, `rabbitmq_diagnose`, `postgrex` (local), `oban_diagnose` (local), `incident_history`, `history`, `snapshot`, `wait_for_problem`, `run_check` (passive checks), `diagnose` (including `deep: true`), `profile`, `hot_spots`, `stale_code`, `native_code`, `pubsub_diagnose`, `live_views`, `liveview_diagnose` (passive), `process_info`, `supervision_tree`, `supervisor_restarts`, `ets_tables`, `ets_table`, `routes`, `xref_*`, `get_error_frequency`, `get_recent_requests`, `slow_requests`, … | every member |
| `:read_data` | Tools that return application data, which may include customer data or secrets: `postgrex` (server=true), `oban_diagnose` (server=true), `pubsub_topology`, `module_code`, `crash_dump`, `incident_snapshot`, `genserver_state`, `ets_lookup`, `ets_analysis`, `liveview_diagnose` (assign_sizes=true), `live_view_assigns`, `get_config`, `app_config`, `get_request_detail`, `replay_request`, `ecto_diagnose`, `slow_queries`, `telemetry_metrics`, `failed_jobs`, `get_logs`, `get_errors`, `recent_errors`, `get_error_detail`, `sync_errors_to_memory` | members with `can_read_data`, `can_write` or an active data grant |
| `:write` | `record`, `project_eval`, `run_impacted_tests`, `run_stale_tests`, `retry_job`, `clear_errors`, `clear_logs` | members with `can_write` |
| `:intrusive` | `profile_functions`, `trace_calls`, `message_queues`, `trace_port`, `scheduler_time`, `long_schedules`, `call_latency`, `bandit_watch`, `telemetry_handlers_watch`, `force_gc` | members with `can_intrusive` or an active intrusive grant |
| `:write` + `:intrusive` | `benchmark` | members with `can_write` and either `can_intrusive` or an active intrusive grant |
| `:admin` | `break_glass` | identified admins only |

Members start with all three flags off. Admins have every permission. `can_write` includes data access, because
`project_eval` can read anything. `tools/list` only shows what the caller may
use. `tools/call` checks access again. Permanent membership changes invalidate
the local cache. Other nodes can retain permanent flags until their cache TTL
elapses. Temporary grants bypass that cache.

Before returning a term, `genserver_state`, `ets_lookup`, `live_view_assigns`,
`get_config` and `app_config` replace values stored under credential-looking
keys (`password`, `secret`, `token`, `api_key`, `private_key`, `access_key`,
`credential`, `authorization`, `cookie`, matched as substrings) with
`"[FILTERED]"`. Add your own patterns with
`config :cortex_ex, redact_keys: ["ssn", "cpf"]`. This catches credentials
under obvious names, not personal data in free text: that is what
`can_read_data` is for.

```elixir
config :cortex_ex,
  repo: MyApp.Repo,
  admins: ["voce@empresa.com"]   # bootstrap admins from config — lockout-proof
```

**Upgrading from v4** — To enable the optional PostgreSQL incident archive,
add a new host migration. V5 creates `cortex_ex_incidents`. Rolling it back
removes the archive and leaves v4 permissions, temporary grants and audit
history intact.

```elixir
defmodule MyApp.Repo.Migrations.UpgradeCortexExV5 do
  use Ecto.Migration

  def up, do: CortexEx.Migration.up(version: 5)
  def down, do: CortexEx.Migration.down(version: 5)
end
```

New installs:

```elixir
defmodule MyApp.Repo.Migrations.AddCortexEx do
  use Ecto.Migration

  def up, do: CortexEx.Migration.up()
  def down, do: CortexEx.Migration.down()
end
```

#### Migration versions

Generate a migration in the host project with `mix ecto.gen.migration add_cortex_ex`,
use the callbacks above and run `mix ecto.migrate`. For upgrades, generate a
new host migration instead of editing an applied file. Use Ecto's normal
migration lock and DDL transaction. CortexEx runs no migrations at boot.

```elixir
CortexEx.Migration.current_version()                         # library version, currently 5
CortexEx.Migration.migrated_version(repo: MyApp.Repo)         # installed PostgreSQL version
CortexEx.Migration.migrated_version(repo: MyApp.Repo, prefix: "tenant_a")
```

**API change:** `migrated_version/0` now reads the database. Use
`current_version/0` for the old database-independent result. Inside a host
migration the active Ecto repo and prefix are used. Elsewhere pass a running
repo or configure `:cortex_ex, :repo`. The prefix defaults to the repo's
`:migration_default_prefix` or PostgreSQL's current schema. Create the schema
first and use the same prefix for both callbacks. An empty schema returns 0.

| Installed | Call | Result |
|---|---|---|
| 2 | `up(version: 4)` | Apply v3 and v4 |
| 4 | `up(version: 5)` | Add the incident archive |
| 5 | `up(version: 5)` | No change |
| 5 | `down(version: 5)` | Remove only the incident archive |
| 4 | `down(version: 4)` | Drop grants and leave v3 |
| 3 | `down(version: 4)` | No change |
| 3 | `down(version: 2)` | Remove both permission columns and leave v1 |

**Both bounds are inclusive.** To undo a multi-version upgrade, pass the
first version applied. Calling `down()` drops all CortexEx tables and data.

On PostgreSQL, the engine checks the expected tables and columns and stores
`cortex_ex:version=N` on the first line of the `cortex_ex_users` table comment.
Existing comment text is retained below it. The migration role must be able
to alter and comment on the table. Legacy v1–v4 schemas are detected without
writes. The next actual schema change records the marker. An existing v4
installation can stay on v4 while the archive is disabled. Inconsistent markers,
missing required columns and unsupported versions stop migration. This check
does not validate every index, constraint or column type. Other Ecto adapters
keep their previous migration behavior without installed-version detection.

#### 3. Admin UI

```elixir
# router.ex — mount inside YOUR OWN authenticated admin pipeline;
# the admin page does no browser auth by itself.
import CortexEx.Router

scope "/" do
  pipe_through [:browser, :require_admin_user]
  cortex_ex_admin "/cortex_ex/admin"
end

# config — how to resolve the acting admin's email from the conn
config :cortex_ex, admin_email_source: {MyApp.Accounts, :current_email, []}
```

The resolved email must itself be a cortex_ex `admin` (config or DB) — others
see access denied.

#### 4. Emergency access

Use **Emergency access** in the admin panel or the `break_glass` MCP tool.
An identified admin can grant one existing member either `read_data` or
`intrusive` for 1–60 whole minutes. The panel defaults to 15 minutes.
Approval uses the authenticated actor. Anonymous MCP requests, self-approval,
temporary write access and promotion to admin are excluded. Revoke a
duplicate grant before issuing another for the same permission.

```json
{"name":"break_glass","arguments":{"action":"grant","email":"oncall@example.org","permission":"intrusive","ttl_minutes":15,"incident":"INC-42","reason":"Measure checkout latency"}}
```

Record an incident (1–64 characters) and a reason (1–256 characters).
Both appear in audit history. Omit secrets. Intrusive operations still
require their own reason. Use the returned `id` as `grant_id` for revocation.

```json
{"name":"break_glass","arguments":{"action":"timeline"}}
```

```json
{"name":"break_glass","arguments":{"action":"revoke","grant_id":42}}
```

The timeline shows active grants and the latest 50 grant, use and revocation
events. Expiration is calculated from `expires_at` on access. Refresh the
panel to update its snapshot. Revocation and expiry block subsequent uses
of the grant. Already running operations and permanent access are unaffected.

Use a shared PostgreSQL database for multiple nodes. Each node checks the
store directly, using the database clock. Grant creation and revocation
commit with their audit entries. Temporary authorization requires a successful
synchronous usage record before dispatch. The usual tool audit records the
outcome separately. Storage failures deny temporary access. The in-memory
store is local and loses grants on restart. Custom stores without the
optional `break_glass/1` callback provide permanent permissions only.

#### 5. Audit log

Every `tools/call` (actor, tool, truncated args, ok/error/denied) and every
user-management change is recorded in `cortex_ex_audit_log`. Tool calls are
batch-flushed asynchronously; management changes are written synchronously.

```elixir
config :cortex_ex, audit: [flush_interval: 2_000, max_buffer: 50, args_limit: 2_000]
```

#### Degradation matrix

| Auth config | Repo config | Result |
|---|---|---|
| none | — | Open (dev mode), warning at boot |
| set | set | Full enforcement: JWT + domain + allowlist |
| set | none | Only config `admins:` have access; everyone else denied |
| partial | — | Raises at boot |

### Run one diagnostic check

Use `run_check` to repeat one check without running the other collectors or
reading or replacing the full `diagnose` cache. Use `tools/list` to see the
names available to your account. Passive checks share the per-node diagnosis
lock, finding thresholds and ranking. Set `limit` to 1–50 (default 10).
The response includes `check`, `mode`, `details`, `status`, `finding_count`
before limiting and ranked `findings`.

```jsonl
{"name":"run_check","arguments":{"check":"memory"}}
{"name":"run_check","arguments":{"check":"queues","quick":true,"limit":5}}
{"name":"run_check","arguments":{"check":"rabbitmq"}}
{"name":"run_check","arguments":{"check":"scheduler_time","duration_ms":500,"reason":"INC-54"}}
```

| Passive checks | Scope |
|---|---|
| `queues`, `calls`, `processes` | Local mailboxes, blocked calls and cycles, or process limits, large processes and reductions. Up to 10,000 processes. |
| `memory`, `ets`, `vm_config` | VM memory and GC pressure, ETS metadata or VM and container limits. |
| `atoms`, `ports`, `schedulers`, `supervisors` | Resource limits, normal run queue or supervisor restarts. |
| `logs`, `distribution` | Counts by level for retained warnings and errors over 60 seconds or local link state for up to eight configured peers. These checks return observations without log text or remote requests. |
| `postgrex`, `rabbitmq`, `broadway`, `bandit`, `cowboy`, `ranch`, `mnesia`, `emqx`, `telemetry_handlers` | One integration using its existing coverage and limits. RabbitMQ uses the latest background reading. |

The first two rows use two samples 250 ms apart unless `quick: true`.
The other passive checks take one reading. For cross-source correlations,
use `diagnose`.

With intrusive access, `scheduler_time` and `long_schedules` also appear.
They use the original inspection lock, permissions, audit reason and window
limits. Pass `reason` and optionally `duration_ms` (50–3000). Only
`long_schedules` accepts `threshold_ms`. The response wraps the original
result in `details` with `mode: "intrusive"`. Passive options are rejected.

### BEAM diagnostics

Call `diagnose` with read access to inspect the local node. For example, this
MCP request returns up to five findings, critical ones first.

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "tools/call",
  "params": {"name": "diagnose", "arguments": {"limit": 5}}
}
```

By default the tool waits 250 ms between process samples. For flagged
processes it reports the observed interval, mailbox growth per second and
change in reductions. Set `quick` to `true` for a single sample without
deltas. Neither mode reads message or ETS contents, enables tracing or forces
garbage collection. Supervisors are the only processes the tool calls: it reads
their restart history and child counts, and returns nothing else from their
state. A child declared as `:supervisor` that was not started by `:supervisor`
gets no calls.

| Signal | Warning | Critical |
|---|---:|---:|
| Atoms, processes or ports as a share of their VM limit | 80% | 95% |
| Run queue per online scheduler (normal schedulers only) | 2 | 8 |
| Messages queued per process | 100 | 1,000 |
| Memory per process | 100 MiB | 500 MiB |
| Supervisor restarts within its period, against its intensity | half | all |
| Memory per ETS table | 100 MiB | 500 MiB |
| Callers waiting to check out a PostgreSQL connection per pool | 1 | 10 |
| Callers blocked in a call to one process | 10 | 100 |
| Processes calling each other in a cycle | — | any |
| Allocator memory reserved but unused (and under 50% used) | 256 MiB | — |
| One process doing more than half of the sampled work | 50M reductions/s | — |

A mailbox is reported as growing only when its queue grows by at least 10
messages between samples.

Beyond mailboxes, memory and resource limits, the tool checks:

- `supervisor_restarts`: walks the supervision trees of the running
  applications (up to 1,000 supervisors in 300 ms, skipping any with more than
  10,000 children) and compares the restarts within each supervisor's period
  with its intensity. At intensity, one more restart makes it give up.
- `large_ets_table`: table name, owner, size and memory, with `size_delta`
  between samples. Never the contents.
- `waited_on` and `call_deadlock`: processes blocked in a GenServer call are
  matched to the process they call through the monitor the call sets up.
  Callers that monitor more than one process are skipped. In the default
  mode a cycle must be present in both samples.
- `allocator_fragmentation`: memory the allocators reserved from the OS against
  what is in use (`vm.allocators`).
- `busy_process` (default mode only): reductions between samples. Reductions
  count work, not CPU time, so this is a heuristic. `cpu.top_processes` lists
  the five busiest processes either way.

`coverage.supervisors` reports how many supervisors were checked, skipped
(time, size or call failure) or unsupported (such as `supervisor_bridge`), and
whether the walk was complete. `coverage.ets_tables` counts the tables read.

The report includes VM memory by category, resource usage, and findings
with evidence and a suggested next step. Critical findings come first.
Within each severity, findings about the whole node or a subsystem (resource
limits, run queue, allocator fragmentation, supervisor restarts) precede
findings about one process or table.
Each group is sorted by how far the signal exceeds its warning threshold
as a proportion of that threshold. `limit` accepts 1–50 and
defaults to 10. `finding_count` and `status` reflect all findings before
limiting output. Only one `diagnose` call runs per node at a time; a
concurrent call returns an error instead of waiting.

Each node caches one BEAM report per mode (`quick` and `sampled`) for three
seconds. Changing `limit` reuses the same sample. Check `cache.hit` and
`cache.age_ms` before comparing measurements. Cache hits do not extend the
expiry. Application signals and conclusions are recomputed for the returned
findings on every call.

The tool lists local PIDs once and inspects all of them, excluding the caller,
or a random sample of 10,000 when there are more. Check `coverage.truncated`
and `coverage.sampled` for partial coverage.
Processes that exit before inspection are skipped. An `ok` status means no
threshold was reached in the sample. Repeat measurements to distinguish
short bursts from sustained pressure.

When findings are present, `conclusions` correlates the returned BEAM findings
with the last 60 seconds of retained application events, comparing HTTP p95 and
exception counts against the preceding minute. It includes slow Ecto/Phoenix
telemetry, warning or higher logs for matching PIDs, and a snapshot of paused
or fully occupied local queues on supported Oban instances. The
correlation is temporal. It does not establish causation. Check
`unavailable_sources` for failed or timed-out collectors. Empty `conclusions`
means no overlap was reported. See [the Portuguese guide](docs/diagnose.html).

### Comparing functions in tests

The `benchmark` tool requires a running Mix process with `Mix.env() == :test`.
It is disabled by default. Register trusted, deterministic, zero-argument
functions in the host application’s `config/test.exs`. Both wrappers should
use the same fixed inputs.

```elixir
config :cortex_ex, benchmark: %{
  "calculate_v1" => {MyApp.Benchmarks, :calculate_v1},
  "calculate_v2" => {MyApp.Benchmarks, :calculate_v2}
}
```

```json
{"name":"benchmark","arguments":{"baseline":"calculate_v1","candidate":"calculate_v2","iterations":100,"warmup":10,"timeout_ms":1000}}
```

The example uses the defaults. Each function receives 0–100 warmup calls
followed by 1–1,000 measured calls. The overall 1–5,000 ms budget includes
warmup. One comparison runs per node. Each side gets a dedicated linked
process and calls run sequentially, alternating which side goes first.
Process isolation does not undo database writes, messages, I/O or other
external effects. Register only pure functions with small results. Avoid
blocking native calls and functions that spawn processes or trap exits.

Check `equivalent` and `mismatches` before comparing `mean_us`, `p95_us`,
`mean_reductions` and `ops_per_second`. Equality uses `===` for each measured
pair. Throughput is estimated from timed calls alone and is null when total
elapsed time is zero. Measurement overhead can dominate very short calls.
The MCP audit records actor and status without arguments or return values.
Members need both write and intrusive access. The usual admin permissions
apply, including full access in unauthenticated mode. Keep test endpoints private.

### Compiled definition locations

Use `module_code` with `read_data` to investigate a stack frame. Specify one
loaded module. Omit `arity` to see all overloads or omit both selectors to
list definitions. The limit defaults to 20 and accepts 1–100.

```json
{"name":"module_code","arguments":{"module":"MyApp.Worker","function":"perform","arity":1}}
```

With `debug_info: "available"`, inspect `file` and `line` for the definition,
including private functions. For quoted definitions, `context` can identify
the generating module and `location` can preserve the original file and line.
The `generated` flag reflects compiler metadata. Its absence or a false value
cannot rule out macro expansion. The exact macro name may be unavailable.

The tool compares BEAM code checksums before reading metadata. It skips
BEAMs and declared expanded debug chunks over 8 MiB. Safe decoding may
reject names unknown to the VM. In that case `docs_only` reports public
source annotations when available. Other fallback states, including
`missing`, `code_mismatch` and `beam_unavailable`, return matching live
exports only. Results omit directory paths, bodies and literal values.

### Runtime code diagnostics

Both tools require `read`. Omit `module` for a node-wide scan. Use an exact
loaded module name to narrow the search. The default row limit is 20 (1–100).

```json
{"name":"stale_code","arguments":{"module":"MyApp.Worker","pid":"<0.123.0>"}}
{"name":"native_code","arguments":{"module":"crypto"}}
```

`stale_code` lists old versions first, then modified and missing BEAMs.
An explicit module query also returns a healthy match. Check `beam_counts`
for coverage. `missing` means no file on the active code path. Preloaded,
generated and cover-compiled modules are counted separately. Unreadable
files and disk checks exceeding the 1.5 s budget can yield `unavailable`.

`old_code` is independent of the disk comparison. The optional live local
`pid` narrows only the stack check. A reference can be a return address.
For up to eight returned old modules, the tool checks up to 1,000 processes
each (150 ms per module), without forcing GC, reloading or purging.
Compare `references.checked` with `eligible` before interpreting zero hits.
`count` includes all observed hits, while `pids` respects the row limit.
A skipped check returns `not_checked` and a failed or timed-out check returns
`unavailable`. Code and processes can change during a scan.

`native_code` reports the NIF count and up to 20 function names and arities
per module from live VM metadata. It does not resolve shared library paths.

### Phoenix PubSub diagnostics

Use `pubsub_diagnose` with `read` access. Omit `pubsub` to discover local
Phoenix PubSub registries, including servers whose names omit PubSub.

```json
{"name":"pubsub_diagnose","arguments":{"pubsub":"MyApp.Bus","sample_ms":250,"window_seconds":60,"limit":20}}
```

The tool compares mailbox lengths for subscribers present in both samples.
It flags a PID if its queue has at least 100 messages in both samples or
grows by at least 10. A large subscriber count alone does not trigger a
warning. Each topic lists up to five suspect PIDs. A shared mailbox can
receive traffic from several topics and unrelated processes. The tool never
reads messages or subscription metadata. Topic IDs are scoped to the server
and rotate when the telemetry tracker restarts. The existing
`pubsub_topology` tool exposes raw topic names and now requires `read_data`.

Phoenix PubSub does not report broadcast counts automatically. To measure
volume, call the optional helper once after each successful broadcast in
the host application. Pass only the server and topic.

```elixir
with :ok <- Phoenix.PubSub.broadcast(MyApp.Bus, topic, message) do
  CortexEx.PubSub.note_broadcast(MyApp.Bus, topic)
end
```

`observed_broadcasts` counts instrumented calls on this node, or null if none
were observed. `estimated_local_recipients` multiplies that count by the current
number of unique local subscribers. It estimates potential deliveries across
broadcasts. Subscriber churn, sender exclusion and remote nodes can change
actual delivery. No estimate is provided when no subscribers remain.

The shared ring holds 2,048 anonymous observations. The time window accepts
1–3,600 seconds. Sampling intervals accept 50–1,000 ms and the topic limit
accepts 1–50. Check `coverage` for skipped registries, omitted topics and
buffer saturation. A scan covers up to 16 servers and 10,000 subscriptions,
skipping registries that exceed the remaining budget. Topics longer than
1,024 bytes are excluded.

### Ecto query diagnostics

With `read_data`, use `ecto_diagnose` to compare repeated queries within
one completed HTTP request. The tool reads local telemetry and runs no SQL.
Place the request tracker before the router in your endpoint and subscribe to
the actual telemetry prefix of each repo at startup.

```elixir
# endpoint.ex
plug CortexEx.RequestTracker.Plug

# config.exs
config :cortex_ex, :ecto_telemetry_prefixes, [[:my_app, :repo]]
```

```json
{"name":"ecto_diagnose","arguments":{"window_seconds":60,"min_repetitions":3}}
{"name":"ecto_diagnose","arguments":{"request_id":"req-1704067200000-1234"}}
```

Copy the internal `id` from `get_recent_requests` into `request_id`.
The HTTP header can repeat across requests. Each group uses the internal
ID, repo, event prefix and normalized SQL fingerprint. Three successful
SELECTs in one group flag a possible N+1 by default. Repeated reads may be
intentional. Compare the same request with and without a batched preload.

- `query_ms` and `queue_ms` sum execution time and checkout wait separately.
  The sample counts indicate coverage. Missing measurements yield null.
- `unlinked_in_window` counts queries outside confirmed requests, including
  separate task processes, incomplete requests and evicted request records.
  `unlinked_groups` shows those fingerprints separately when no ID is selected.
  These groups never trigger N+1. Missing or oversized SQL (over 8 KiB)
  and events without usable timing are excluded from matching.
- The shared telemetry buffer and request history each retain up to 2,000
  entries by default. Check `buffer_capped` and `telemetry_attached`.
  The window accepts 1–3600 seconds, the repetition threshold 2–100 and
  the limit 1–100 per list (default 20).

The report omits SQL, bound parameters and result rows. Ecto telemetry no
longer retains bound parameters, so the legacy `slow_queries.params` field
is empty. The default Ecto prefix still retains SQL text for `slow_queries`.
Use parameterized queries to keep sensitive literals out of that text.

### Oban queue diagnostics

Call `oban_diagnose` with `{}` to list local producers. Copy the exact
`instance` and `queue` from a row to narrow the inspection.

```json
{"name":"oban_diagnose","arguments":{"instance":"Oban","queue":"orders","window_seconds":60}}
{"name":"oban_diagnose","arguments":{"instance":"Oban","queue":"orders","server":true}}
```

The local mode requires `read` and runs no SQL. It checks up to 32 producers
concurrently with a 100 ms timeout per producer. It supports atom and string
instance names. Check `omitted` for additional matches. A configured queue
without a local producer does not appear. Compare the startup setting
`configured_limit` with the current `limit` and `running` count. A paused
producer may still have running jobs. Saturation means all slots are occupied
and can occur without a backlog.

`workers` ranks timed attempts by p95 duration for each instance and queue.
`retry_attempts` counts finished attempts numbered above one, including
successful retries. The default window is 60 seconds (1–3600), with 10 workers
per queue (1–50). Check `buffer_capped` and `telemetry_attached` before
interpreting missing events. The shared tracker omits job arguments, results
and exception details for these events.

Flight Recorder stores local queue summaries in `sample.oban.queues`.
`progress.no_progress_observed` indicates four consecutive samples with
the same nonempty set of running job IDs on one unpaused producer. Check
`observed_ms` against normal worker duration. Long jobs can be healthy.
A pause, missing sample, producer restart or change of jobs breaks the
sequence. Progress tracking supports up to 1,000 running jobs per producer.
The recorder keeps IDs only for comparison in memory and omits them from
history and tool output.

With `read_data`, set `server: true` and specify both filters to run two
read-only queries on the selected instance's repository and prefix. Each
uses a 500 ms timeout and disables checkout queueing. Counts for available
and retryable jobs are capped at 100 with separate truncation flags.
`oldest_available_ms` measures elapsed time since the earliest scheduled
timestamp among available jobs. The database sample covers every node or
instance sharing that repository, prefix and queue. If the queries fail,
local evidence remains available and `server.status` is `unavailable`.

### LiveView diagnostics

With Phoenix LiveView loaded, start with a passive report. Use a local PID
from `processes` for a closer look at one channel.

```json
{"name":"liveview_diagnose","arguments":{"window_seconds":60,"limit":10}}
{"name":"liveview_diagnose","arguments":{"pid":"#PID<0.121.0>","assign_sizes":true,"compare_ms":500}}
```

- `views` ranks modules by total process memory. `processes` ranks channels
  by the change between their oldest and newest retained callback samples.
  Fewer than two samples yield a null delta. Current process memory includes
  heap space and messages. A positive delta alone does not establish a leak.
- `callbacks` ranks completed mount, handle_params, handle_event and render
  spans by p95 in milliseconds, including recently closed views. Check
  `small_sample` before interpreting percentiles. The tracker retains the
  view module, emitting PID, process memory, timing and callback type.
  It discards sockets, event names, topics, parameters and assign values.
- `window_seconds` accepts 1–3600 (default 60). `limit` applies to each list
  separately (1–50, default 10). Check `coverage` for process sampling
  (up to 10,000 processes), telemetry availability and shared buffer capacity
  (2,000 events by default).

Only `assign_sizes: true` reads channel state in this diagnostic. It requires
`read_data` and a single LiveView PID. It estimates external term sizes,
which can differ from retained heap bytes. The optional `compare_ms` (50–1000)
takes a second snapshot and reports changes in bytes. The largest entries
show atom keys only. Other keys contribute to the total, and `__changed__`
is excluded. Each snapshot uses a heap-limited worker, a 300 ms deadline and
a limit of 500 assigns. Values never appear in this report.

The passive `live_views` listing now returns PID, module and transport PID.
It no longer reads every socket for `assigns_keys` or reports the scan time
as `connected_at`. Use `live_view_assigns` with data access when you need
the actual redacted values for one channel.

### Investigating supervisor restarts

Start with the supervisor PID from `diagnose`. Use the child PID from the
first report to narrow the second query.

```json
{"name":"supervisor_restarts","arguments":{"supervisor_pid":"#PID<0.120.0>"}}
{"name":"recent_errors","arguments":{"supervisor_pid":"#PID<0.120.0>","child_pid":"#PID<0.121.0>"}}
```

Both filters are optional and match exact local PIDs, including dead processes.
Reports are newest first. Set `window_seconds` (1–3600, default 300) and
`limit` (1–50, default 20). The live budget uses the supervisor's own period.
A termination report alone cannot establish that a replacement started.
Check `coverage` for skipped supervisors and `live` for a current reading.

A primary Logger filter observes structured OTP supervisor reports without
changing their delivery. The node holds up to 500 reports for one hour.
`buffer_full` indicates possible eviction and `dropped` counts reports
discarded under load since tracker startup. Logger configuration can limit
coverage. Clearing errors or restarting the tracker removes this history.

With `read_data`, `recent_errors` shows the reported reason type and up to
12 stack frames, omitting messages, arguments and state. Groups of warnings
and errors from the same child in the preceding two seconds provide context
only. Without a supervisor filter, recent log groups also appear separately.
`log_files` lists up to 20 configured Logger standard handler paths without
reading files.

Flight Recorder samples count permanent and transient child terminations over
60 seconds. Two for one supervisor or an intensity shutdown activate
`cortex_ex_diagnostic_active{type="supervisor_restarts"}`. This signal uses
one fixed series. The optional incident archive stores only aggregate restart
counts, without PIDs, stacks or log paths.

### Inspecting ETS tables

Start with `ets_tables`. Pass a registered name or the returned `id` (required
for unnamed tables) on the same node.

```json
{"name":"ets_table","arguments":{"table":"session_cache"}}
```

`ets_table` requires `:read` and reports owner, heir, protection, key position,
compression, object count and allocated bytes including table overhead.
Private tables support metadata only.

```json
{"name":"ets_analysis","arguments":{"table":"session_cache","limit":100}}
```

`ets_analysis` requires `:read_data`. It samples in traversal order, so a
partial sample may be biased. Check `coverage.stop`, `sampled`, `initial_size`
and `final_size` before interpreting the results. Concurrent writes can affect
even a complete scan. The default is 200 objects (1–1,000), with a 250 ms
scan budget and 1 MiB of estimated external sizes. A single object must be
read before its size is known. A worker heap guard and a 350 ms timeout
can abort the analysis. Only one scan runs per node at a time.

The report gives mean, max, p50 and p95 for external term size estimates
(`external_bytes`) and unshared heap footprints (`flat_heap_bytes`). Use
`table.memory_bytes` for ETS allocation. `largest` ranks up to ten sampled
objects by external size. Bags also report distinct keys and the ten highest
sample frequencies. Row values are never returned. Set `include_keys: true`
only when short scalar keys are safe to disclose.

### Scheduler time and long executions

Run these node-wide inspections one at a time with intrusive access and an
audit reason. Both accept 50–3000 ms and default to 500 ms.

```jsonl
{"name":"scheduler_time","arguments":{"duration_ms":1000,"reason":"INC-51"}}
{"name":"long_schedules","arguments":{"duration_ms":1000,"threshold_ms":10,"reason":"INC-51"}}
```

`scheduler_time` reports microseconds and percentages for each pool of normal,
dirty CPU, dirty I/O and poll threads. Each denominator includes sleep across
all threads in that pool. Compare `emulator`, `gc`, `port` and `check_io`.
Check `unavailable` for optional `busy_wait` and `nif` counters. The tool
temporarily enables VM-wide microstate accounting, takes deltas without
resetting counters and leaves existing accounting enabled. Avoid concurrent
external changes to this global flag or resets during sampling.

`long_schedules` requires OTP 28+ for isolated system monitoring. It returns
the first 100 events at most, longest first. The threshold is 1–1000 ms
(default 10). Look for repeated process entry/exit functions or port
operations. Wall time includes OS preemption, so a long event alone cannot
confirm a blocking NIF.

### Socket and port diagnostics

Start with either read-only tool. Neither changes socket settings. Addresses,
command lines and payloads are excluded from reports.

```json
{"name":"socket_tuning","arguments":{"window_ms":1000}}
```

`socket_tuning` takes two samples 50–3,000 ms apart (default 250 ms).
`port_info` takes one snapshot and also includes BEAM drivers and external
program ports. Pass `{}` to list up to 32 entries or select an exact
`port` ID from the inventory. Both accept local `#Port<...>` and
`#Socket<...>` IDs. Check `coverage` for omissions and failed reads.
A socket that disappears can retain its first sample with
`closed_or_unavailable`. Owner counts refer to the returned entries.

```json
{"name":"port_info","arguments":{"port":"#Port<0.42>"}}
```

- The inet backend reports pending send bytes. For the socket backend
  and native sockets, check `writers` and the change in `write_waits`.
  A null queue means the counter is unavailable. Compare sustained queues
  with `sndbuf` and the rate at which the peer reads.
- `small_writes_with_nagle` requires TCP_NODELAY off, at least ten sends
  and a mean of at most 256 bytes per send. Measure request latency before
  deciding whether to change anything.
- `active_owner_backlog` requires active delivery, incoming bytes and
  a growing owner mailbox with at least 100 messages. Other senders
  can contribute to that mailbox.

For an audited lifecycle trace use `trace_port` with `can_intrusive` and
a reason. Select one BEAM port or omit `port` to include existing and new
ports on a node with up to 256 ports. Native socket references cannot be
traced as BEAM ports.

```json
{"name":"trace_port","arguments":{"duration_ms":1000,"reason":"INC-49"}}
```

The isolated OTP 27+ session stops after 200 lifecycle events (including
link events) or 50–3,000 ms (default 500 ms). It samples byte counters
every 25 ms without tracing sends or receives. Byte totals are lower
bounds because short-lived ports and final writes may escape sampling.
These tools share the per-node runtime inspection lock.

### Offline crash dump diagnostics

Run `crash_dump` on a healthy CortexEx instance with access to a saved
`erl_crash.dump`. The original BEAM can remain offline. Configure an ID for
each file in the analyzing instance, for example in `runtime.exs`.

```elixir
config :cortex_ex, crash_dumps: %{"incident-42" => "/srv/incidents/42/erl_crash.dump"}
```

Use absolute paths to regular files in an operator-controlled, read-only
directory. Symlinks are rejected. Protect the original dump as sensitive data.
The MCP tool accepts only a configured ID (1–64 ASCII letters, digits,
underscores or hyphens). It requires `:read_data`. Audit entries omit all
arguments, including the ID, even when the call fails.

```json
{"name":"crash_dump","arguments":{"dump_id":"incident-42"}}
```

- Check `coverage` first. `complete` means the reader reached `=end`.
  A missing marker, an abort or a scan limit can leave only partial evidence.
  Missing sections can also mean no resources of that type were present.
- `evidence.declared_cause` classifies the slogan without returning its
  text. An allocation failure alone cannot identify a leak. Review
  `memory_bytes` and the five highest entries in each ranking. ETS sizes
  and process stack plus heap sizes are in words. Mailbox lengths count
  messages. Stack summaries classify up to eight recognized return frames.
- `hypotheses` suggests follow-up checks. The reader omits message contents,
  heap terms, environment variables, table names and raw stack text.

A monitored worker reads 16 KiB chunks with a 64 MiB cap and a two-second
scan budget. It skips lines over 1,024 bytes. A hard timeout after 2.5 seconds
or a worker heap limit can prevent any report. Large dumps often place
stacks beyond the scanned prefix.

### Cluster diagnostics

Call `cluster` with read access to compare up to eight nodes. The default
configuration reads the local node only. To include peers, configure the
same list of exact node names on each participating node, for example in
`runtime.exs`.

```elixir
config :cortex_ex, cluster_nodes: ["app@host1", "app@host2", "app@host3"]
```

Use this within a trusted BEAM cluster. The caller needs a verified MCP
identity for remote reads. The destination trusts the configured source
node to supply the verified email and checks its own user permissions.
No JWT or other claims are forwarded. Both nodes must allow each other.
Only visible, already connected peers are queried. The tool never initiates
a connection. Anonymous calls can only collect local samples.

```json
{"name":"cluster","arguments":{"action":"compare","timeout_ms":1500}}
```

| Action | Result |
|---|---|
| `snapshot` | Current VM metrics, versions, distribution links and up to four retained Flight Recorder summaries with deltas |
| `compare` (default) | Also reports ranges and nodes with the highest values when at least two samples succeed |
| `diagnose` | Also runs the local quick diagnostic on each target and returns severity, types, finding count and cache age |

Pass `nodes` to select 1–8 distinct names. Otherwise the local node and
first seven configured peers are selected. Check `omitted_nodes` and
`partial`. Four requests run concurrently with a per-node timeout of
100–3,000 ms (default 1,500). Eight targets can take two batches.
The tool does not start recording. Compare timestamps before interpreting
history deltas. Quick diagnostic results can be cached for three seconds.

`max_mailbox` samples up to 10,000 processes. `queue_per_scheduler` divides
run queue length by online schedulers. Link counters are cumulative transport
counts and may reset on reconnection. `sample_spread_ms` includes clock skew.
`version_differences` reports runtime differences separately from incompatible
protocol replies. A missing receiver can time out. Only opposing observations
from two responding nodes appear in `asymmetric_links`. Recheck before
inferring a partition.

Run the three-node loopback test with
`CORTEX_TEST_CLUSTER=1 mix test test/cluster_integration_test.exs`.

### Mnesia diagnostics

Use `mnesia` with `read` access on a node already running Mnesia. The tool
never starts the database. It also runs through `run_check` and contributes
a snapshot and findings to `diagnose`.

```json
{"name":"mnesia","arguments":{}}
{"name":"run_check","arguments":{"check":"mnesia"}}
```

- `locks.queued` counts waits at the local lock manager. Each blocker
  is the transaction owner Mnesia reports as the dependency. It may
  itself be waiting. The report shows up to 10 blockers by wait count
  and five waiter PIDs per blocker. It omits table names, keys and values.
- `transactions.commits`, `failures` and `restarts` are cumulative counters.
  Compare successive samples within the same Mnesia run. A restart alone
  does not establish lock contention.
- `nodes.unavailable` counts configured database nodes outside the local
  running set. The collector compares configured RAM, disk and disk-only
  copies with active replicas on up to 256 tables, excluding the schema.
  For local-content tables, only the local copy is expected to be active.
- A queued wait raises `mnesia_lock_wait`. Missing nodes or copies raise
  `mnesia_availability`, which becomes critical for unreadable tables.

The collector has a 250 ms budget. The OTP queue API returns all waits,
so the collector skips blocker lookup if the queue exceeds 1,000 entries
or 100,000 ETS words at the initial check. Check `locks.complete` and
`tables.checked` before interpreting a partial result. Counts and queue
details are sampled separately and can change during the scan.

### Cowboy and Ranch diagnostics

Use `ranch` for all local Ranch 2.x listeners or `cowboy` for Cowboy 2.x
cleartext and TLS listeners. Both tools require `read` and work through
`run_check`. The full `diagnose` report includes one combined `ranch` snapshot.

```json
{"name":"ranch","arguments":{}}
{"name":"cowboy","arguments":{}}
{"name":"run_check","arguments":{"check":"cowboy"}}
```

Compare `peak_supervisor_connections` with `max_connections_per_supervisor`.
Ranch applies a soft limit per connection supervisor. `active_connections`
counts connections subject to that limit. `all_connections` also includes
connections removed from the limit. A running listener with one or more
full supervisors triggers an `http_capacity` warning, critical when all
are full. A suspended listener has no accepting processes.

For optional in-flight counts, prepend `CortexEx.CowboyStream` to the
listener’s existing Cowboy protocol stream handlers before starting it.
For Cowboy’s default handler chain, the protocol option is

```elixir
%{stream_handlers: [CortexEx.CowboyStream, :cowboy_stream_h]}
```

Keep existing middleware and handlers in order. The handler registers only
the listener reference, connection process and stream ID for each live
request. The response contains aggregate counts only. Multiple HTTP/2 streams
on one connection count once toward `busy_connections`. The estimate
`estimated_idle_connections` counts connections without observed streams.
It can include upgrades, handshakes or connections established before
instrumentation. Without the handler or above 20,000 registered streams
node-wide, stream metrics are unavailable.

Discovery covers up to 16 Ranch listeners before filtering and 256
connection supervisors per listener, with a 250 ms collection budget.
Inspect `status` and `versions` for coverage. Missing adapters report
`unavailable`. Neither library is required in the host application.

### Bandit and Phoenix diagnostics

Use `bandit` with read access. The listener snapshot is current.
`window_ms` looks back over completed requests retained by RequestTracker
(default 60,000 ms, range 1–300,000). A missing p95 means no tracked
requests in that window. Slow groups start at 500 ms. Groups use the HTTP
method and controller action when available. Raw request paths are excluded.

```json
{"name":"bandit","arguments":{"window_ms":30000}}
```

Check `server.listeners[].full_partitions` first. Each Thousand Island
acceptor has its own connection limit. A single full partition can delay
clients at 50% overall utilization. `diagnose` flags `http_capacity` as a
warning when any partition fills and critical when the whole listener fills.
`capacity_wait` indicates a retry for a slot. An acceptor waiting for a
client is normal. Idle and busy counts are process-state estimates. A
waiting WebSocket or HTTP/2 connection can carry ongoing application work.

Listener discovery targets OTP 26+ and Thousand Island 1.x. The Bandit
label depends on process labels. Check versions and status for partial
coverage. The scan considers 20,000 processes, 8 listeners, 256 partitions
per listener and samples up to 256 connection processes per listener.
Partitions above 1,000 connections are skipped for socket sampling.
Capacity can be unknown if all partitions exceed that bound. Loaded Phoenix
endpoints and routers remain available without Bandit. Review
`phoenix.routers[].possible_shadows` for earlier parameters and globs
matching later routes. Check host constraints manually. The scan covers
up to 10 routers, 500 routes each and 20 examples per router.

During traffic, use `bandit_watch` with intrusive access and an audit reason.
It attaches temporary Telemetry handlers for 50–3,000 ms (default 500)
and compares listener snapshots before and after the window.

```json
{"name":"bandit_watch","arguments":{"duration_ms":1000,"reason":"INC-46"}}
```

Compare `events.possible_refusals` (spawn failures without a specific error)
with `fd_exhaustion`, `spawn_errors`, `slow_channel_events` and tracked
request p95. The counters cover the entire node, including other Thousand
Island servers. Event availability varies by version. A zero count alone
cannot rule out failures. The observer retains counters only.

### Telemetry handlers

Start with `telemetry_handlers` (read access). Pass `{}` for all events or
filter by an exact event. The inventory groups registrations by event,
function and capture type. It returns 30 groups by default (limit 1–100)
and skips inventories above 2,000 registrations. Repeated registrations
may use different configurations. Only loaded modules can be flagged for
missing exports. Both findings appear in `diagnose`.

```json
{"name":"telemetry_handlers","arguments":{"event":["phoenix","endpoint","stop"]}}
```

To investigate during traffic, use `telemetry_handlers_watch` with Telemetry
1.1+, intrusive access and an audit reason. The window defaults to 500 ms
(range 50–3,000 ms). Attaching and detaching the temporary failure observer
can be expensive when Telemetry uses persistent terms.

```json
{"name":"telemetry_handlers_watch","arguments":{"event":["phoenix","endpoint","stop"],"duration_ms":1000,"reason":"INC-42"}}
```

The watch samples up to 256 processes per round and 50 callback groups on
nodes with at most 50,000 processes. Check `coverage` and `shared_across_events`.
A long `longest_streak_ms` can include waiting or successive calls. Short
calls may escape sampling. Failure counts are specific to the event.
`removed` shows net decreases, which can include manual detachments.

Flight Recorder tracks inventory counts passively. Only explicit watches
contribute `handler_watch` counts to the next sample and can trigger
`telemetry_handler_failure`. Responses omit IDs, configs, payloads and
exception details.

### Container and VM diagnostics

Use `vm_config` with read access to compare BEAM schedulers and VM limits
with visible Linux cgroup constraints. The tool takes no arguments.

```json
{"name":"vm_config","arguments":{}}
```

On Linux it resolves v1 and v2 controllers using the process membership
and mount table. The collector reads up to 256 KiB of mount information,
8 KiB per other file and 12 ancestor levels. For each controller, the
smallest visible finite quota or limit determines the source of the
counters. A positive `ancestor_levels` means sibling workloads can
contribute. Limits outside the visible namespace may still apply.
`limit` distinguishes limited, unlimited and unknown. Unavailable values
are null. Other operating systems retain the VM information with
`status: "unsupported"` for cgroups.

- `cpu_capacity` uses the smaller known value of CPU quota in cores and
  available logical processors. `excess_schedulers` compares online normal
  schedulers with the rounded-up capacity. This alone triggers no alert.
- `busy_wait` reports explicit normal, dirty CPU and dirty I/O emulator flags.
  A missing override is labeled `default`. It never enables microstate
  accounting or measures time spent spinning.
- `cpu.window.throttled_periods_pct` reports the percentage of observed
  quota periods with throttling. It cannot measure the percentage of CPU
  lost. Cumulative throttled time can exceed wall time across CPU queues.
- Memory usage includes cgroup charges such as cache. A high reading signals
  pressure. Check the history and OS events before attributing it to a process.

| Finding | Warning | Critical |
|---|---|---|
| `cpu_throttling` | At least 20% throttled over two or more periods | At least 50% over two or more periods |
| `container_memory_pressure` | At least 85% of the memory limit | At least 95% |
| `cgroup_oom_kill` | — | One or more new OOM kills in the observed group |

The standalone tool samples about 250 ms apart when controllers are present.
`diagnose.vm_config` reuses the normal diagnosis window. Quick mode omits
deltas. Flight Recorder samples include `vm_config` and use consecutive
captures for deltas. Missing baselines, changed scopes and counter resets
suppress the affected deltas. Use `history`, `snapshot` or `wait_for_problem`
to investigate recurring pressure.

See the [Linux v2 controller reference](https://docs.kernel.org/admin-guide/cgroup-v2.html),
[v1 CPU bandwidth counters](https://docs.kernel.org/scheduler/sched-bwc.html),
[v1 memory controller](https://docs.kernel.org/admin-guide/cgroup-v1/memory.html)
and [Erlang scheduler flags](https://www.erlang.org/doc/apps/erts/erl_cmd.html).

### Investigating memory growth

All five memory tools use read access. They never request garbage collection,
start the Flight Recorder or expose binary contents. See the
[Portuguese investigation guide](docs/diagnose.html#memoria).

| Tool | Arguments | Evidence |
|---|---|---|
| `memory_breakdown` | `{}` | BEAM allocation categories in bytes and allocator carriers. Used process and atom bytes are subsets of their categories. |
| `heap_growth` | `{}` | Largest total heaps and trends in the latest retained sample. Check `running`, `at` and `consecutive_samples` before interpreting the results. |
| `gc_pressure` | `{}` | Node-wide collections and reclaimed bytes over about 250 ms, including rates based on elapsed time. Activity includes the observer and does not measure pauses. |
| `native_memory` | `{}` | OS RSS, BEAM total and their signed difference. Uses Linux VmRSS or macOS `/bin/ps` with a 100 ms timeout. Missing RSS and differences are null. |
| `binary_leak` | `{}` or `{"pid":"#PID<0.123.0>"}` | Largest referenced off-heap binaries by process. Follow up with an explicit PID under similar load. |

`diagnose.memory` includes the breakdown, RSS comparison, GC activity
(null in quick mode) and suggested next steps from the latest recorder
trends. Signals refresh independently of the cached BEAM sample. An RSS
gap can reflect allocator reservations, shared mappings or measurement
timing. A growing heap can reflect ordinary activity before a collection.

Binary inspection is on demand and shares the runtime inspection lock.
Without a PID it randomly selects up to 500 processes. Above 50,000
processes, specify one local PID. The worker checks a 500 ms budget
between PIDs and processes up to 1,024 references per PID and 6,000 total.
OTP returns a PID’s metadata in one call before these limits are applied.
An oversized response can interrupt the isolated worker.

Check `coverage.partial` and `coverage.omitted_rows`. Up to ten rows are
shown. `unique_bytes` counts each observed backing allocation once across
the scan. Per-process totals can overlap. Sharing is estimated from reference
counts and exclusivity is unknown for truncated rows. References may await
normal GC. A small retained slice can pin a large allocation. Evaluate
`:binary.copy/1` at the retention site only after checking the code and
measuring the trade-off. The tool cannot infer slice length or prove a leak.

### Finding hot functions

Members can use `hot_spots` to discover busy processes without a PID. Example MCP
`tools/call` parameters follow.

```json
{"name":"hot_spots","arguments":{"duration_ms":1500,"limit":10}}
```

Discovery compares reductions twice within the requested window. It samples
up to 1,500 candidates and follows up to `limit` processes with positive
deltas (1–10, default 5). On large nodes with a process iterator, candidates
come from the first 10,000 entries. Without iterator support, nodes over
50,000 processes are refused. Short bursts and processes outside the
sample can be missed. Check `coverage` before interpreting an empty ranking.

- `top_own` ranks the innermost function. `top_inclusive` counts each function
  once per stack even during recursion. Estimated milliseconds multiply
  active observations by 10 ms across the selected processes. Runnable
  processes count as active, so these estimates can exceed elapsed time
  and cannot measure CPU utilization.
- `top_stacks` shows up to eight frames without arguments. The first
  application frame skips common runtime modules but can include libraries.
  Set `config :cortex_ex, hot_spot_apps: [:my_app, :my_app_web]` to restrict
  that label to modules belonging to those OTP applications.
- `statuses` separates active, waiting, observed GC, exited and other slots.
  Brief GC pauses may escape sampling. `coverage.missed_slots` counts
  missed sampling opportunities. `dropped_stacks` counts active samples
  without usable frames or beyond the 256 distinct stack budget.

When the Flight Recorder is running, the next sample aggregates status
counts and the number of completed inspections under `hot_spots`. It never
starts inspections or saves their stacks, functions or target PIDs. Stopping
discards pending counts. `hot_spots_delta` compares raw counts only when
both endpoints have measurements. Compare similar windows and limits.

### Runtime tracing and profiling

For PID-based tools, replace the example PID with a live local PID from a finding.
These examples show the `params` object for MCP `tools/call`.

```json
{"name":"profile","arguments":{"pid":"#PID<0.123.0>","duration_ms":500}}
```

`profile` samples the current function, status and reductions about every
10 ms. The top ten functions include time spent waiting. Use the status
counts to interpret the samples. They do not measure CPU utilization.

```json
{"name":"diagnose","arguments":{"deep":true,"pid":"#PID<0.123.0>"}}
```

Deep diagnosis runs the usual checks first, then adds a fresh `profile` to
the response. The profile stays out of the shared diagnosis cache.

```json
{"name":"trace_calls","arguments":{"pid":"#PID<0.123.0>","module":"MyApp.Worker","function":"handle_call","arity":3,"duration_ms":500,"limit":20,"reason":"INC-42"}}
```

`trace_calls` uses an isolated OTP 27+ trace session for one exact function
in a loaded module. It reports caller and time offset in microseconds,
without arguments or return values. It stops at the event limit (1–100,
default 20), on target exit or at the deadline. Choose low-volume functions.
A busy function can generate events faster than the tracer can consume them.

For a call tree, use `profile_functions` with intrusive access on OTP 27+.
Select one local PID and one loaded module. Add both `function` and `arity`
to restrict tracing to an exact function. Start with low-volume targets.

```jsonl
{"name":"profile_functions","arguments":{"pid":"#PID<0.123.0>","module":"MyApp.Worker","duration_ms":500,"reason":"INC-52"}}
{"name":"profile_functions","arguments":{"pid":"#PID<0.123.0>","module":"MyApp.Worker","function":"handle_call","arity":3,"limit":50,"reason":"INC-52"}}
```

The isolated session records up to 20 calls by default (1–100), without
arguments or return values. In `call_tree`, each `parent_id` points to the
enclosing traced call. A null parent marks a root. OTP can collapse tail
calls and exception returns, so the tree is a reconstruction of observed
events. Use the module scope to see calls between its functions.

Each entry in `functions` groups calls by module, function and arity.
OTP measures `own_time_us` and `allocated_words` separately for nested
traced functions. Work outside the selected scope counts towards the
enclosing traced function. Check `capabilities` for VM support. Metrics are
null when unavailable, when a call is still open (`complete: false`), or
when the VM counted more calls than the collector observed. If the capture
hits its limit, narrow the scope or increase the limit.

To investigate mailbox growth or exceptions, run these intrusive inspections
separately on OTP 27+.

```jsonl
{"name":"message_queues","arguments":{"pid":"#PID<0.123.0>","duration_ms":1000,"limit":500,"reason":"INC-53"}}
{"name":"trace_calls","arguments":{"pid":"#PID<0.123.0>","module":"MyApp.Worker","function":"handle_call","arity":3,"exceptions_only":true,"reason":"INC-53"}}
```

`message_queues` traces arrivals at one local PID. It ranks up to ten senders
by message count (default capture limit 500, range 1–1000). OTP may report
an unknown sender, especially across nodes. Compare `messages_per_second`
with `queue_delta`, the change in queue length between two snapshots.
A consumer can keep up with a high arrival rate. If it exits before the
last snapshot the delta is null.

With `exceptions_only: true`, `trace_calls` reports offsets and the classes
`error`, `exit` or `throw` escaping the selected function. The result limit
counts exceptions. OTP exception tracing adds stack overhead and can prevent
tail-call optimization. Avoid hot recursive functions.

Both tools stop at 50 raw trace events within 10 ms (`rate_limit`) or
1,000 raw events (`event_limit`) in addition to the requested limits.
Exception tracing counts entries and normal returns toward these safeguards.
The isolated worker can transiently receive message contents, return values
and exception reasons from OTP. It discards them without including them in
results or audit records. Large or rapid events can still exhaust the worker
before it processes the stop condition.

One inspection runs per node. Overlapping requests fail immediately.
Sampling and tracing accept `duration_ms` from 50 to 3000 and default to
500. Passive profiling, hot spots and deep diagnosis are available to all
members. These operations read process metadata without enabling tracing
or requesting a collection. A reason is optional for passive sampling.

### Intrusive operations

Grant `can_intrusive` in the admin UI to allow `profile_functions`, `trace_calls`, `message_queues`, `trace_port`, `scheduler_time`, `long_schedules`, `call_latency`,
`bandit_watch`, `telemetry_handlers_watch` and `force_gc`. Each requires a reason of 1–256 characters. Use an incident
ID and omit secrets. MCP inspection audits record the actor, operation,
access level, reason when supplied, and outcome, including denials.
Write access alone does not authorize these tools, though `project_eval`
already allows arbitrary code execution. With authentication disabled,
requests retain admin access and audits use the actor `unauthenticated`.

To explicitly request a major garbage collection on one live local PID,
use a separate MCP call. This can pause the target.

```json
{"name":"force_gc","arguments":{"pid":"#PID<0.123.0>","reason":"INC-42"}}
```

The tool waits up to one second for confirmation. A timeout leaves completion
unknown and the VM can still run the request. Avoid automatic retries.
No passive tool schedules GC, even for admins.

### GenServer call latency

Use `call_latency` on a live local GenServer identified by `diagnose`.
It shares the inspection lock, duration limits, audit reason and
`can_intrusive` permission above. Example MCP `tools/call` parameters follow.

```json
{"name":"call_latency","arguments":{"pid":"#PID<0.123.0>","duration_ms":1000,"reason":"INC-42"}}
```

On supported OTP 27+ runtimes, the tool correlates standard GenServer calls
by caller and reference in an isolated trace session. Each operation reports
a count and nearest-rank p50, p95 and maximum in microseconds.

- `queue_us` measures the time from the server receive trace event to callback
  dispatch. A high value suggests work was waiting behind another message.
- `handling_us` measures dispatch to the server's direct reply, including
  time blocked on I/O. A caller may already have timed out by then.
- `peak_in_flight` counts the peak number of observed calls queued or in
  progress. `completed_busy_pct` is the share of the window spent handling
  fully observed direct replies. It excludes other work and cannot measure CPU.
- `without_direct_reply` covers callbacks taking the non-direct reply path,
  including manual and deferred replies. `incomplete` counts outstanding
  requests at cutoff. `unmatched_starts` counts dispatches with no matching
  observed arrival. All three are excluded from percentiles.

Operation labels come from atom requests or the first atom of a tagged
tuple. Other requests share `<other>`. Request terms pass through the
temporary worker. Only labels and aggregate metrics leave it. Avoid tracing
large or high-volume messages. Collection ends after 300 trace events, on
target exit or at the deadline. Empty results can mean no matching calls.
The tool depends on private OTP dispatch functions and refuses collection
if required probes are missing.

### Broadway consumer diagnostics

CortexEx detects local [Broadway pipelines and Telemetry events](https://hexdocs.pm/broadway/Broadway.html)
when the host application has Broadway and Telemetry available at startup.
The integration is read-only and works independently of RabbitMQ. It keeps
aggregate counts and duration samples without saving payloads, exceptions,
producer options or context. Tested with Broadway 1.3.1.

For optional broker correlation, configure RabbitMQ as below and map the
registered pipeline name to an exact queue in that vhost in `runtime.exs`.

```elixir
config :cortex_ex, :broadway_queues, %{MyApp.OrdersPipeline => "orders"}
```

```jsonl
{"name":"broadway","arguments":{}}
{"name":"broadway_metrics","arguments":{"pipeline":"MyApp.OrdersPipeline"}}
{"name":"broadway_diagnose","arguments":{"pipeline":"MyApp.OrdersPipeline"}}
{"name":"history","arguments":{"pipeline":"MyApp.OrdersPipeline","limit":20}}
```

- `broadway` shows configured concurrency, observed process count, summed
  memory in bytes and largest mailbox per stage. Standard atom names are
  supported. Discovery tracks up to 20 pipelines, inspecting eight groups
  per stage type and 32 workers per group. Check `partial` for incomplete
  coverage, including custom process names. Use names exactly as returned.
- `broadway_metrics` counts outcomes over the current second and previous
  59 seconds, or since tracking began. Forwarded messages count as processor
  work and enter pipeline throughput only at their final outcome. These are
  application outcomes, not confirmation of broker delivery. Percentiles
  use the latest 128 observations per stage key inside that window. Processor
  times are per message and batch processor times cover a whole batch.
- `broadway_diagnose` and `diagnose` flag failures, mailbox lengths of 100
  or more, and p95 of at least 500 ms with five or more samples. After ten
  seconds, a mapped queue with ready messages and a publish rate above the
  local completion rate prompts investigation. Check other consumers and
  nodes before attributing backlog to one pipeline.
- The flight recorder includes pipeline summaries and new alert types.
  Filter `history` by `pipeline` or `rabbitmq_queue` to see the matching
  queue, pipeline metrics and HTTP p95. Adjacent windows may overlap.
  A missing observation appears as null. Restarting a pipeline resets its
  counters.

### EMQX diagnostics

Point the optional collector at a single EMQX management endpoint in
`runtime.exs`. Omit the configuration to disable polling. Use HTTPS outside
loopback. Set both credentials when [Prometheus access](https://docs.emqx.com/en/emqx/latest/guides/observability/prometheus.html)
requires authentication, or omit both for an isolated unauthenticated broker.

```elixir
config :cortex_ex, :emqx,
  url: System.fetch_env!("EMQX_MANAGEMENT_URL"),
  api_key: System.fetch_env!("EMQX_API_KEY"),
  api_secret: System.fetch_env!("EMQX_API_SECRET")
```

Every 10 seconds the collector checks `/status?format=json` and reads
`/api/v5/prometheus/stats` as JSON. Only the metrics request carries credentials.
The collector accepts EMQX 5.x and 6.x status responses with this schema.
Integration tests use 5.8.8. Pin requests to one node to keep counters comparable.
Only selected aggregate numbers and the release version are exposed. Client IDs,
topics, message payloads and node names are omitted.

```json
{"name":"emqx","arguments":{}}
{"name":"run_check","arguments":{"check":"emqx"}}
```

Both calls and `diagnose` read the cache with `read` access. Samples expire
after 20 seconds. The first successful sample establishes a baseline. A
broker change, failed poll or counter decrease invalidates the comparison.
Check `changes` and `window_ms` for recent increases.

- `queue_full` counts delivery drops from full session queues. The VM run
  queue and process mailbox totals describe the broker VM. They cannot
  tell you the depth of a particular MQTT session queue.
- `session_takeovers` can reflect normal reconnection or competing clients.
  Investigate unexpected increases alongside reconnect activity.
- Overload findings use protection timeouts and new connection events when
  exposed. Check `overload_available` before inferring the absence of overload.
  No per-client data or alarm descriptions are requested.
- `partial` indicates missing core metrics. An unreachable broker or rejected
  credentials yield `unavailable`.

To run the optional MQTT tests, set `EMQX_TEST_URL` and `EMQX_TEST_PORT`
for an isolated local EMQX 5.8.8 with anonymous MQTT access. Set
`EMQX_TEST_SMALL_QUEUE=1` only when the broker uses
`EMQX_MQTT__MAX_MQUEUE_LEN=2`. Run `mix test test/emqx_test.exs`.

### RabbitMQ queue diagnostics

Optional, read-only integration with the [RabbitMQ management HTTP API](https://www.rabbitmq.com/docs/http-api-reference).
Enable the management plugin and use a dedicated monitoring account with
visibility into the configured virtual host and node alarms. Every CortexEx
member can see sampled queue names and aggregate metrics. Omit this configuration
to disable polling. Add to the host application's `runtime.exs` before startup.

```elixir
config :cortex_ex, :rabbitmq,
  url: System.fetch_env!("RABBITMQ_MANAGEMENT_URL"),
  username: System.fetch_env!("RABBITMQ_MONITOR_USER"),
  password: System.fetch_env!("RABBITMQ_MONITOR_PASSWORD"),
  vhost: "/",
  dead_letter_queues: ["orders.failed"]
```

Use an HTTPS origin with a trusted certificate, without credentials or a path.
Plain HTTP is accepted only for loopback, e.g. `http://127.0.0.1:15672`.
The collector issues GET requests only and refuses redirects. It never reads
message payloads, acknowledges deliveries or modifies queues.

```jsonl
{"name":"rabbitmq_queues","arguments":{}}
{"name":"rabbitmq_diagnose","arguments":{"queue":"orders"}}
{"name":"history","arguments":{"rabbitmq_queue":"orders","limit":30}}
```

Both RabbitMQ tools accept an optional exact `queue` filter on the cached
sample. One background collector per configured BEAM node polls the first
100 queues by name in one vhost and node alarms, then waits 10 seconds.
The vhost names `.`, `..` and `detailed` are reserved by the integration.
Check `total`, `truncated`, `sampled_at` and `status`. Missing measurements are
null. Partial coverage can mean missing counters, inaccessible alarms or a
truncated page. An empty match only means the queue was absent from the
sample. Samples older than 20 seconds are unavailable.

`diagnose` includes the broker summary and ranked findings. Check ready
messages with no consumers, disk or memory alarms, 100+ unacknowledged
messages, publish rate above delivery with a backlog, redeliveries at 20%
or more of deliveries, or zero acknowledgement rate with work pending
and consumers present. These are investigation signals. Use exact
`dead_letter_queues` names to flag queued dead letters separately from
missing consumers. `deliver_rate` includes basic.get. Rates are per second
and memory is in bytes.

Start the flight recorder to retain data. `snapshot` includes queue metrics,
`history` includes changes for matching queues across the window, and
`history.rabbitmq_queue` retains gaps and HTTP p95 alongside queue samples.
Repeated `sampled_at` values mean snapshots reused the same broker reading.
`wait_for_problem` includes new RabbitMQ alert types.

### PostgreSQL diagnostics

The `postgrex` tool discovers Ecto Postgres repos and standalone Postgrex
connections using the default DBConnection pool on the local node. A single
connection appears as a pool of size one. Call it with `{}` to list names and
partitions. Each row includes the pool PID, configured size, ready connections
and waiting checkouts. `diagnose` includes these local metrics under `postgrex`
and ranks `pool_queue` findings. Neither operation queries the database by default.

- `no_ready_connections` alone cannot distinguish checked-out connections from
  reconnecting ones. Only waiting callers trigger a queue finding.
- A metrics call that exceeds 150 ms or lacks DBConnection pool support
  returns `unavailable`. Each scan checks up to 32 pools concurrently and
  reports the number omitted. Use `repo` to narrow the scan.
- `source` is `ecto` or `standalone`. Use the exact `name` as the `repo` filter.
  Standalone names include the pool PID and change when the pool restarts.
  Discovery inspects up to 128 DBConnection supervisors. Check
  `discovery_partial` for timeouts or a truncated scan. Custom pools and
  unsupported supervision layouts can be absent.

```json
{"name": "postgrex", "arguments": {"repo": "postgrex:#PID<0.201.0>"}}
{"name": "history", "arguments": {"repo": "postgrex:#PID<0.201.0>", "limit": 30}}
```

The direct `postgrex` call also lists up to 100 connections per pool, with
checked-out connections first. `mapped` counts recognized holders before
truncation. Compare it with the configured pool size to assess coverage.
The cached `diagnose` report keeps only aggregate pool metrics.

| Connection field | Meaning |
|---|---|
| `backend_pid` | PostgreSQL backend ID reported by the driver |
| `connection_pid` | BEAM process managing the connection |
| `owner_pid` | BEAM process holding the checkout, or null for idle or changed connections |
| `owner_location` | Sampled stack frame with module, function, arity, file basename and line, when available |

Each pool also includes `waiters`, up to 50 pending checkouts in queue order.
Each entry has a BEAM `pid`, elapsed `waiting_ms` and optional `location`.
The recorder and cached diagnosis do not collect these stacks. Live lookups
prefer a frame outside the runtime and database libraries, falling back to
another frame with source information. The location shows where the process
was sampled and may differ from where it originally acquired a connection.
No function arguments or full paths are returned.

Check `waiters_complete` before interpreting the list. A changing queue,
the display limit or an unsupported DBConnection queue layout can leave
fewer entries than the aggregate `waiting` count. A missing queue returns
null for the list if the pool reported waiting callers. A connection marked
`changed` lost its original checkout during inspection.

Pass a non-null `owner_pid` to `process_info` to investigate the caller.
Local ownership is available even when the pool has no free connections.
To investigate a queue, use the exact name returned by the tool.

```json
{"name": "postgrex", "arguments": {"repo": "MyApp.Repo", "server": true}}
```

The `server: true` option requires `read_data` and one matching repo or
standalone pool. Local inspection requires only `read`. The server query
runs a fixed SELECT against
`pg_stat_activity` for the current database and role, excluding the diagnostic
connection. Results can include other services using the same database role.
It reports up to 50 sessions with open transactions or lock waits, prioritizing
locks. Flags identify idle transactions, transactions at least 30 seconds old,
and lock waits with blocking PostgreSQL backend PIDs. These IDs are distinct
from BEAM process IDs. Each transaction includes `owner_pid` and a list of
`blocking_owners` for matched local blockers. The tool checks that the same
checkout was held across the query. Unmatched or ambiguous sessions have a
null owner. No query text, arguments or credentials are returned.

Ownership uses the internal DBConnection holder layout and Postgrex backend
ID. It works best with direct PostgreSQL connections. A proxy that multiplexes
sessions can supply different backend IDs. Unsupported layouts, ownership
proxies, reconnects and concurrent checkins can leave gaps in the mapping.
An empty connection list alone does not mean the pool is idle.

The query uses a one-second timeout and does not queue for a connection.
If the pool is exhausted or the query fails, `server.status` is `unavailable`
and local metrics remain available. CortexEx uses the host application's
driver. For integration tests only, set `CORTEX_TEST_POSTGRES_URL` to a
disposable PostgreSQL database and run `mix test test/postgrex_integration_test.exs`.

### Telemetry percentiles by operation

`telemetry_metrics` still returns recent events by default. With `:read_data`,
request a compact report ranked by descending p95:

```json
{"name":"telemetry_metrics","arguments":{"mode":"operations","window_seconds":60,"limit":20}}
```

The optional dotted `event` prefix filters before grouping. The window accepts
1–3,600 seconds and the result limit accepts 1–100 groups. The local tracker
shares its latest 2,000 events across sources. `buffer_capped` warns that the
window may be incomplete. `retained_samples` counts matching timed events
before ranking and `omitted_operations` counts groups beyond the result limit.
An empty window returns `empty: true` and an empty list.

Each operation reports count, errors, maximum and nearest-rank p50, p95 and
p99 in milliseconds. Durations must be nonnegative integers in native time
units. Fewer than 100 measurements sets `small_sample`. The p99 can then
equal the maximum. No raw requests, SQL, parameters or job args are included
in this mode. Treat operation names as application data.

| Kind | Operation key and error semantics |
|---|---|
| `route` | Phoenix router dispatch method and route template, e.g. `GET /users/:id`. Exceptions and 5xx count as errors. Endpoint and controller events are excluded to avoid counting a request twice. |
| `query` | Short fingerprint after heuristic normalization of SQL literals, positional parameters, whitespace and case. Missing SQL or SQL over 8 KiB groups as `unknown`. Error results count as failures. Uses total time, duration or queue + query + decode time, excluding idle time. |
| `job` | Oban worker name. Exceptions, failed, exhausted and discarded jobs count as errors. |
| `http` | Finch method and static operation, e.g. `GET catalog`. Use `Finch.Request.put_private(request, :cortex_operation, "catalog")` to distinguish calls. Defaults to the method plus `request`. Errors include exceptions, transport failures and observed 4xx/5xx responses. |

The default Ecto event is `[:ecto, :repo, :query]`. Add application-specific
prefixes at startup, omitting the final `:query`. These extra subscriptions
retain compact query summaries. See [Finch request metadata](https://hexdocs.pm/finch/Finch.Request.html#put_private/3)
and [Finch request events](https://hexdocs.pm/finch/Finch.Telemetry.html#request-stop).

```elixir
config :cortex_ex, :ecto_telemetry_prefixes, [[:my_app, :repo]]
```

#### Optional operation series

Use the exact `kind` and `operation` returned by the report to configure up
to eight static aliases in the existing exporter configuration. Choose stable,
non-sensitive aliases matching `[a-z][a-z0-9_]{0,31}`. Changing an alias
creates new time series. Avoid identifiers, user input and tenant names.

```elixir
config :cortex_ex, :prometheus,
  enabled: true,
  token: System.fetch_env!("CORTEX_PROMETHEUS_TOKEN"),
  operations: %{
    "user_lookup" => {:route, "GET /users/:id"},
    "catalog" => {:http, "GET catalog"}
  }
```

Each alias with samples adds five rolling gauges from the last 60 seconds
of retained events. The three duration percentiles use seconds. Observations
and errors are window counts. Missing or unavailable samples produce no
operation series. Scrapes still read the recorder cache. Example query
excluding small samples:

```promql
cortex_ex_operation_duration_p99_seconds{operation="catalog"}
and (cortex_ex_operation_observations{operation="catalog"} >= 100)
```

### Prometheus exporter

With `plug CortexEx` mounted, enable both options in the host application's
`config/runtime.exs` and restart the application. Keep the endpoint private
and use TLS. Configure MCP authentication separately before deploying the
plug outside development. The scrape token only authorizes the metrics route.

```elixir
config :cortex_ex, :flight_recorder, enabled: true, interval_ms: 10_000
config :cortex_ex, :prometheus,
  enabled: true,
  token: System.fetch_env!("CORTEX_PROMETHEUS_TOKEN")
```

Use a dedicated random bearer token of at least 32 bytes. When enabled, a
missing or short token yields 404. Missing or invalid credentials yield 401.
Mount the same secret as a file on the Prometheus server. Scrape each node
directly so `instance` identifies a single VM across scrapes.

```yaml
scrape_configs:
  - job_name: cortex_ex
    scheme: https
    metrics_path: /cortex_ex/metrics
    scrape_interval: 10s
    authorization:
      type: Bearer
      credentials_file: /etc/prometheus/secrets/cortex_ex
    static_configs:
      - targets: ["app-1.internal:443", "app-2.internal:443"]
```

`GET /cortex_ex/metrics` reads one cached response in Prometheus text format.
Scrapes perform no scans, SQL, broker requests or intrusive operations.
Until periodic recording starts, after it stops, or after three effective
collection intervals (capped at 180 seconds), the only sample returned is
`cortex_ex_recorder_sample_fresh 0`. Monitor this gauge alongside Prometheus
`up`. A manual capture alone does not enable exporting.

The default budget is 62 series per target, including 34 fixed
`type` values for `cortex_ex_diagnostic_active`. Optional static `operation`
aliases add at most 40 series for a total of 102 per target.
PIDs, queues, tables, routes, pipelines, pool names and error text never
become labels. Prometheus adds its own target labels. Changing those labels
creates new series. A value of 1 means the recorder reported the condition
in its latest sample. Zero means no report, including during trend warm-up
or when an integration is disabled. Check source coverage before alerting.

| Metric examples (omit the `cortex_ex_` prefix here) | Interpretation |
|---|---|
| `memory_bytes`, `ets_bytes`, `binary_bytes`, `rss_bytes` | BEAM total, ETS, binaries and resident memory. These overlap. |
| `gc_collections_total`, `gc_reclaimed_bytes_total` | VM counters. Use `rate()` for changes per second. |
| `run_queue`, `max_mailbox`, `sampled_processes` | Scheduler pressure and coverage of sampled mailboxes. |
| `http_duration_p95_seconds` | Node-local p95 of retained requests in the last minute. |
| `pool_queue_length`, `pool_ready_connections` | Sums across pool partitions. Check `postgres_pools_unavailable`. |
| `rabbitmq_messages_ready`, `rabbitmq_consumers` | Sums across observed queues. Check `rabbitmq_complete`. Avoid summing duplicate observations of a shared broker across nodes. |
| `broadway_failed_messages`, `broadway_successful_messages` | Rolling window gauges across local pipelines. Check `broadway_complete`. |

Missing numeric observations are omitted. To detect a queue with pending
work and no consumers, use the recorder's per-queue check aggregated to
a single flag. A global consumer count can hide one stalled queue.

```promql
cortex_ex_diagnostic_active{type="rabbitmq_no_consumers"} == 1
```

Use MCP to identify affected entities. Prometheus retains sampled aggregates
according to its own retention policy. It cannot reconstruct a snapshot,
stack trace, error payload, individual request or an event between scrapes.

### Prometheus alerts and Grafana dashboard

The package ships [21 alert rules](priv/prometheus/alerts.yml), their
[promtool tests](priv/prometheus/alerts_test.yml) and an
[importable dashboard](priv/grafana/cortex_ex.json). To locate the assets in
an installed application, run `Application.app_dir(:cortex_ex, "priv")`.
Copy the files to your monitoring environment. Installing CortexEx does not
modify Prometheus, Grafana or Alertmanager.

#### Enable alerts

1. Use the dedicated `cortex_ex` scrape job above. If you rename it, change
   every `job="cortex_ex"` matcher in the rules and select that job in Grafana.
   Reserve `type` for the exporter's diagnostic label.
2. Copy **only** `alerts.yml` into the Prometheus rules directory. Add the
   following entry to the top-level `rule_files` list in `prometheus.yml`.

```yaml
rule_files:
  - /etc/prometheus/cortex_ex/alerts.yml
```

3. Check the configuration with `promtool check config /etc/prometheus/prometheus.yml`,
   reload Prometheus and check the CortexEx group under Alerts. For notifications,
   configure your own Alertmanager receivers and routes. The annotations
   `summary` and `mcp_tools` provide context and suggested investigation tools.
   An alert never invokes MCP automatically.

The group evaluates every 30 seconds. The 18 diagnostic rules require both
a successful scrape and a fresh sample on the same target. They cover memory,
VM limits, queues, ETS, PostgreSQL, RabbitMQ, Broadway and HTTP. A separate
set of three rules distinguishes these failures:

| Alert | Condition | Hold |
|---|---|---|
| `CortexExJobMissing` | No target in the job has an `up` series | 3 min |
| `CortexExTargetDown` | A target fails to scrape | 2 min |
| `CortexExRecorderUnavailable` | Scrapes succeed but the freshness gauge is missing or zero | 2 min |

The job-level rule cannot identify one vanished discovery target while other
nodes remain. Optional integration coverage alone never pages. An absent
diagnostic may mean the integration is disabled. A flag can also refer to
different entities in consecutive samples. Use MCP to identify the affected
queues or processes. For a shared broker, group notifications by broker
and alert name using your deployment's stable target labels.

Edit a local copy to adjust `for` and `severity` for your workload. A flag
must remain active throughout the hold. For example, a brief mailbox spike
does not fire `CortexExLongMailbox`. Numeric detection thresholds belong to
the recorder. Test the bundled defaults from the repository root:

```sh
cd priv/prometheus
promtool check rules alerts.yml
promtool test rules alerts_test.yml
```

#### Import the dashboard

In Grafana, use **Dashboards → New → Import**, upload `priv/grafana/cortex_ex.json`
and map **Prometheus** to the data source scraping CortexEx. Select the scrape
job and one instance. The dashboard requires the exporter only. Its 28 panels
include freshness, the diagnostic timeline, VM and GC pressure, HTTP latency,
pools, messaging and five optional operation panels. Empty panels may indicate unavailable observations.
The timeline displays only conditions seen during the selected time range,
including signals that cleared before an alert fired. It uses the original
exporter metrics, so no additional recording rules are required.

### Flight recorder

Recording is off by default. To start on application boot, use
`config :cortex_ex, recorder: true` or set the following options.

```elixir
config :cortex_ex, :flight_recorder,
  enabled: true,
  interval_ms: 10_000,
  retention_minutes: 60,
  top_processes: 20,
  top_tables: 10
```

The detailed `enabled` setting takes precedence. The interval accepts 1–60
seconds in milliseconds, retention accepts 1–1,440 minutes, and each ranking
accepts 1–50 entries. Each node keeps at most 3,600 samples in
private ETS. Expired samples are discarded on reads and collection. Restarting
the recorder loses its history and restores the configured startup behavior.

| Tool | Example arguments | Behavior |
|---|---|---|
| `record` (write) | `{"action":"start"}` | Start periodic recording. Other actions are `status` (default), `stop` and `capture`. Stop keeps existing samples. Capture returns a snapshot without starting a timer and reuses a recent sample within the interval. |
| `history` (read) | `{"limit":30}` | Return the most recent 1–60 samples (default 10), oldest first, with deltas from first to last. |
| `snapshot` (read) | `{"from_id":42}` | Read the latest sample or specify `id`. Optionally compare with a retained `from_id` from history. Includes the largest sampled mailboxes. |
| `wait_for_problem` (read) | `{"timeout_ms":15000}` | Wait for a new alert type since this call began. Requires active recording. Returns `problem`, `stopped` or `timeout` after at most 30 seconds of requested wait time. |

Samples contain memory by category, process, port and atom counts, normal run
queue length, mailbox sizes and HTTP p95 from retained requests in the last
minute (null if unavailable). The recorder stores aggregate request metrics and
process and table metadata. Alerts cover VM limits, scheduler pressure, a
sampled mailbox of at least 100 messages and sustained growth. A second instance of an existing
alert type does not wake a waiter. Up to 100 calls may wait per node.

Each scan inspects a maximum of 10,000 processes, randomly sampled on larger
nodes. To target less than 1% of one scheduler, the periodic delay is at
least 100 times the last collection duration. This is a heuristic. Check
`last_collection_ms` and `next_interval_ms` via `record` before choosing a
timeout. With two or more retained samples, `diagnose.history` compares the
oldest and latest recorded samples, including their timestamps. This window
can predate the current diagnosis if recording has stopped.

#### PostgreSQL incident archive

The archive is off by default. To retain incident evidence across restarts,
apply [migration v5](#migration-versions) first, then configure the host app
and restart it. The archive uses the supplied running PostgreSQL Ecto repo,
falling back to `:cortex_ex, :repo`. Set `prefix` to the migration schema if
it is outside the repo's normal search path.

```elixir
config :cortex_ex, :flight_recorder, enabled: true, interval_ms: 10_000
config :cortex_ex, :persistence,
  enabled: true,
  repo: MyApp.Repo,
  node: System.fetch_env!("INSTANCE_ID"),
  version: System.fetch_env!("RELEASE_VSN"),
  snapshots: false,
  incident_days: 30,
  snapshot_days: 1,
  capacity: 100,
  batch_size: 10,
  flush_interval_ms: 5_000
```

Choose a stable, non-sensitive node name unique within the shared schema.
The defaults are the BEAM node name and `RELEASE_VSN` (or `unknown`).
Use explicit names for non-distributed VMs that share `nonode@nohost`.
Nodes in a shared schema can read one another's archives. Use separate
schemas or databases for distinct trust boundaries.

Each new recorder sample with at least one newly active alert type produces
one incident, including alerts present on the first sample. Consecutive
observations of the same alert do not create more incidents until it clears
and returns. Stopping the recorder resets the baseline. The trigger is local
and independent of Prometheus alert hold times. Set `snapshots: true` to
archive remaining samples as routine snapshots. Reusing a cached capture
does not add a row. `history` and `snapshot` still query local ETS only.

```json
{"name":"record","arguments":{"action":"status"}}
{"name":"incident_history","arguments":{"node":"api-a","kind":"all","limit":10}}
{"name":"incident_snapshot","arguments":{"node":"api-a","id":"13588228-13cc-40e2-a311-4ac13ec6bf1a"}}
```

- `incident_history` requires `:read`. It returns aggregate summaries for the
  local node, newest first. Use an exact `node`, optional release `version`,
  `kind` (`incident` by default, `snapshot` or `all`), ISO 8601 `since`
  (inclusive) and `before` (exclusive), and a limit of 1–60 (default 10).
- `incident_snapshot` requires `:read_data`. Use the UUID and node from the
  summary. Evidence includes the preceding sample's aggregate metrics when
  available, up to ten numeric entries per ranking and up to twenty trends.
  The archive omits entity names, PIDs, SQL, payloads, logs and stack traces.
- `record` with `action: "status"` requires `:write`. Inspect `persistence`
  for queued, saved and dropped rows, failures and the last batch error.
  These counters reset when the writer starts.

One background task writes up to 100 rows per batch. The default is ten
rows every five seconds (interval range 100–60,000 ms). Failed batches
remain queued with stable UUIDs for retry. The queue includes in-flight
rows and drops new arrivals at capacity (1–1,000). A normal shutdown attempts
to drain queued rows if the repo is available. A crash or prolonged outage
can lose uncommitted rows. Database calls use a one-second timeout.

Retention is set at capture time (1–365 days per category). Expired rows
are excluded from reads immediately. While enabled, each writer periodically
deletes up to 500 expired rows across the schema, approximately once per minute.
Disable all writers before rolling back v5. Rollback deletes the archive.

#### PostgreSQL pool history

`history` and `snapshot` include local pool counts in `sample.postgrex.pools`
alongside HTTP p95. Each row identifies the repo or standalone pool, partition and pool PID.
`trend.pool_deltas` compares ready connections and waiting callers for pools
present at both endpoints. Recording runs no SQL and stores no checkout
owner or waiter details in the pool history.

`compared_connections` counts workers with a recognized backend in both
consecutive samples, up to 100 per pool. `observed_reconnects` counts changes
in backend PID for the same worker and pool. The filtered `pool_summary`
sums these observations. Missing samples and worker restarts break continuity.
Several reconnects between samples may appear as one. Use direct PostgreSQL
connections for this comparison, since proxies can remap backend IDs.

| Alert | Condition |
|---|---|
| `pool_queue` | At least one checkout waiting in the current sample |
| `pool_saturation` | Waiting callers and zero ready connections in all four consecutive samples |
| `pool_queue_growth` | More callers waiting at each of four consecutive samples |

A pool restart or missing metrics breaks the four-sample sequence. The two
trends include queue counts and `observed_ms`, the time between the first
and last measurements. Conditions between measurements are unknown.
Use `wait_for_problem` for new alert types and `postgrex` for live callers.

To inspect a specific pool, pass its exact name and optionally a
zero-based partition. Omit `partition` to see all partitions of that repo.

```json
{"name": "history", "arguments": {"repo": "MyApp.Repo", "partition": 0, "limit": 30}}
```

The filter applies to the latest `limit` recorded samples, even after recording
stops. Each entry in `pool_summary` covers one pool PID so a restart starts a
separate series. Check `measured_samples` and `saturated_samples` for coverage
and pressure. `peak_waiting`, `peak_at` and `http_p95_ms_at_peak` describe the
first sample with the highest queue count. HTTP p95 covers the entire node.
Unavailable or absent measurements stay visible as gaps and do not count as
zero. An empty summary means the window contains no matching measurements.
Omitting both filters preserves the full history response.

#### Reading a recorded incident

- `ets_tables` lists the largest tables by memory, excluding the recorder’s own
  buffer. Each entry contains the table ID, name, owner PID, row count and
  bytes. The recorder never reads rows. `trend.ets_deltas` compares the same
  table IDs in both snapshots. A recreated table with the same name starts
  a separate history.
- `top_heaps` ranks total heap bytes independently of mailbox length, using
  the configured process ranking size. `gc_pressure` compares successive
  samples and resets across stops. RSS and cumulative GC counters appear
  under `metrics`. Binary reference scans are never scheduled.
- `top_reductions` ranks processes by work since the previous sample. It reports
  the delta, reductions per second and share of positive deltas across matched
  PIDs. Reductions approximate BEAM work and cannot measure CPU time directly.
  The first sample has no ranking. A PID must appear in both samples.
- `trends` records the four observed values and sample IDs when a metric rises
  at every step and meets the minimum total change below. The most recent
  sample’s trends also appear in `diagnose.history.trends`. Each trend has its
  own window independent of the two endpoints selected for a snapshot diff.

| Alert | Minimum increase over four samples |
|---|---|
| `memory_growth` | 10 MiB and 10% of initial BEAM memory |
| `heap_growth` | 1 MiB and 10% for the same PID in all four heap rankings |
| `binary_growth` | 10 MiB and 10% of initial BEAM binary memory |
| `rss_gap_growth` | 32 MiB and 10% of the initial nonnegative RSS minus BEAM gap |
| `telemetry_handler_growth` | 3 additional Telemetry registrations |
| `ets_growth` | 1 MiB and 10% for the same table |
| `mailbox_growth` | 100 messages for the same PID |
| `http_latency_growth` | 50 ms and 25% in HTTP p95 |

Missing measurements, leaving the relevant ranking, or stopping recording
break the sequence. An absent entry can reflect sampling or the ranking
limit. Growth alone does not establish a leak or its cause.

## MCP Configuration

Add to your `.mcp.json`:

```json
{
  "mcpServers": {
    "cortex_ex": {
      "url": "http://localhost:4000/cortex_ex/mcp"
    }
  }
}
```

In production use the public HTTPS URL; Claude handles the OAuth login flow
automatically when auth is enabled.

## License

MIT
