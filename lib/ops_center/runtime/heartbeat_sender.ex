defmodule OpsCenter.Runtime.HeartbeatSender do
  @moduledoc """
  Periodic in-VM heartbeat sender for projects hosted under the OpsCenter
  control plane.

  Posts a small JSON payload every `@interval_ms` to OpsCenter's internal
  heartbeat endpoint. Reports app-level signals only — `health` and
  `cluster_peers` (from `Node.list/0`) — because the bare-metal
  `Fusebox.HeartbeatPump` owns the canonical `observed_version` /
  `observed_config_hash` fields (manifest §3.3). Without this sender,
  `ReplicaState.cluster_peers` stays empty and `/drift` cannot answer
  "are the nodes seeing each other?".

  Started automatically by `OpsCenter.Runtime.Application`. Hosts get it for
  free by depending on `:ops_center_runtime` — no module copy, no supervision
  wiring needed.

  ## Configuration

  All values come from OS env. OpsCenter's `EnvBuilder` writes them into
  `/etc/firecracker/<slug>.env` at deploy time:

      HEARTBEAT_ENDPOINT       e.g. https://ops.example.internal/api/internal/heartbeat
      HEARTBEAT_TOKEN          the bearer; see "Credential" below
      HEARTBEAT_PROJECT_SLUG   project slug, e.g. "my_app"
      SERVER_NAME              hosting server name
      RELEASE_NODE             release@cluster_ip — used as vm_name fallback

  ### Credential

  For a project with capability grants enabled (B-1452), `HEARTBEAT_TOKEN`
  is a capability grant bound to one subject, the (project, server,
  placement) the VM runs as: OpsCenter takes the project from the grant,
  never from the payload, and the shared internal bearer is normally kept
  out of the VM. For a project without grants, `EnvBuilder` still writes
  the shared bearer here (the same value as `INTERNAL_API_TOKEN`). The
  sender treats the token as opaque either way.

  If `HEARTBEAT_ENDPOINT` or `HEARTBEAT_TOKEN` are blank (dev/test, or
  first-boot before env is written) the sender starts but its tick is a
  silent no-op. Hosts can override the cadence at runtime via:

      config :ops_center_runtime, OpsCenter.Runtime.HeartbeatSender, interval_ms: 5_000

  Default cadence is 10 s — the same as `Fusebox.HeartbeatPump` so the
  watchdog (30 s threshold) tolerates a few missed heartbeats.

  ## Contract

  POST body (`Content-Type: application/json`):

      {
        "project_slug":  "my_app",
        "server_name":   "host-a",
        "vm_name":       "my_app_a1b2c3@example.internal",
        "health":        "ok",
        "cluster_peers": ["my_app_d4e5f6@example.internal"],
        "disk_used_mb":      2048,
        "disk_total_mb":     8192,
        "mem_used_mb":       256,
        "mem_total_mb":      512,
        "mem_available_mb":  256,
        "draining":          false
      }

  Authorization: `Bearer <HEARTBEAT_TOKEN>`. OpsCenter's
  `HeartbeatController` treats requests without `observed_version` as
  in-VM heartbeats and updates only `health` + `cluster_peers`, never
  clobbering the Fusebox-supplied fields.

  ## Self-drain (B-386)

  The sender reads the heartbeat *response*: if OpsCenter reflects a
  `desired_version` (B-387) that differs from this VM's running hash, the node
  is the outgoing replica → it enters drain via `OpsCenter.Runtime.Drain` (the host
  app's `on_drain` callback pauses heavy work) and adds `"drain_safe": <idle?>`
  to subsequent heartbeats so the reconciler can hold reap until in-flight work
  finishes. No-op until both the OpsCenter side reflects `desired_version` and
  the host app configures `:drain` callbacks — safe to ship standalone.
  """

  use GenServer

  alias OpsCenter.Runtime.Drain

  require Logger

  @default_interval_ms 10_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    interval = configured_interval()

    if interval == :ignore do
      Logger.debug("[heartbeat] disabled — interval set to :ignore")
      :ignore
    else
      schedule_tick(interval)

      {:ok,
       %{
         interval: interval,
         sending: nil,
         # B-386 self-drain: are we the OUTGOING version (desired != our hash)?
         draining: false,
         own_hash: Drain.own_hash()
       }}
    end
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    # Reschedule FIRST so the heartbeat cadence is never blocked by a slow
    # send. `send_heartbeat/0` collects disk/mem metrics and counts pending
    # migrations (a DB query) before a 5s-timeboxed POST — any of those can
    # stall. When the synchronous tick blocked on them, heartbeats went stale
    # (>60s) and the reconciler swapped the *running* VM (the 2026-06-08
    # build_agent flap: a hung `df` / migration query → "heartbeat stale 78s"
    # → recreate-swap of the only builder). Now the send runs in a monitored,
    # single-in-flight task; the GenServer keeps ticking regardless.
    schedule_tick(interval)
    {:noreply, kick_send(state)}
  end

  # A previous send is still running: skip this tick unless it has been wedged
  # for more than 3 intervals (then let it leak and start fresh, so a single
  # permanently-stuck send can't silence heartbeats forever).
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{sending: {ref, _started}} = state) do
    {:noreply, %{state | sending: nil}}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  # B-386 self-drain: the send task casts back the `desired_version` OpsCenter
  # reflected in the heartbeat response (B-387). When it differs from our own
  # running hash we are the OUTGOING replica → enter drain (pause heavy work via
  # the host app's `on_drain` callback) and start reporting `drain_safe`. If
  # desired flips back to ours while draining (intent rolled back), resume.
  # B-639 host-vacate: OpsCenter also reflects a `drain` directive when this VM's
  # HOST is being vacated (`Server.status == :draining`) — the guest then drains
  # even though its version matches (a swap alone would never fire). Same drain
  # machinery, same `drain_safe` reporting; this just adds "host is draining" as a
  # second trigger. `host_drain` defaults false (backward-compatible with a control
  # plane that doesn't send the field).
  @impl true
  def handle_cast({:heartbeat_response, desired, host_drain}, %{own_hash: own, draining: draining} = state) do
    version_drain = Drain.should_drain?(desired, own)
    want_drain = version_drain or host_drain == true

    cond do
      want_drain and not draining ->
        reason = if version_drain, do: "outgoing version", else: "host vacate (B-639)"

        Logger.info(
          "[drain] #{reason} (desired=#{inspect(desired)} own=#{inspect(own)} host_drain=#{host_drain == true}) — draining"
        )

        Drain.on_drain()
        {:noreply, %{state | draining: true}}

      not want_drain and draining ->
        Logger.info("[drain] no longer outgoing/vacating — resuming")
        Drain.on_resume()
        {:noreply, %{state | draining: false}}

      true ->
        {:noreply, state}
    end
  end

  # Backward-compat: a pre-B-639 2-arg cast (never in prod for a fresh VM release,
  # but cheap + safe) means no host-drain directive.
  def handle_cast({:heartbeat_response, desired}, state), do: handle_cast({:heartbeat_response, desired, false}, state)

  defp kick_send(%{sending: {_ref, started}} = state) do
    if System.monotonic_time(:millisecond) - started > stuck_after_ms(state) do
      start_send(state)
    else
      state
    end
  end

  defp kick_send(state), do: start_send(state)

  defp start_send(state) do
    # Defensive default: a state without :draining (never in prod — init always
    # sets it) means "not draining", the safe direction (never spuriously drain).
    draining = Map.get(state, :draining, false)
    {:ok, pid} = Task.start(fn -> send_heartbeat(draining) end)
    ref = Process.monitor(pid)
    %{state | sending: {ref, System.monotonic_time(:millisecond)}}
  end

  defp stuck_after_ms(%{interval: ms}) when is_integer(ms), do: ms * 3
  defp stuck_after_ms(_), do: 30_000

  defp schedule_tick(ms), do: Process.send_after(self(), :tick, ms)

  defp configured_interval do
    cfg = Application.get_env(:ops_center_runtime, __MODULE__, [])
    Keyword.get(cfg, :interval_ms, @default_interval_ms)
  end

  defp send_heartbeat(draining) do
    endpoint = System.get_env("HEARTBEAT_ENDPOINT")
    token = System.get_env("HEARTBEAT_TOKEN")
    slug = System.get_env("HEARTBEAT_PROJECT_SLUG")

    cond do
      blank?(endpoint) ->
        Logger.debug("[heartbeat] endpoint not set, skipping")

      blank?(token) ->
        Logger.debug("[heartbeat] token not set, skipping")

      blank?(slug) ->
        Logger.debug("[heartbeat] project slug not set, skipping")

      true ->
        post(endpoint, token, slug, draining)
    end
  end

  defp post(endpoint, token, slug, draining) do
    body =
      %{
        project_slug: slug,
        server_name: System.get_env("SERVER_NAME") || node_to_server(),
        vm_name: System.get_env("VM_NAME") || to_string(Node.self()),
        # B-397 fold / B-492: the placement label so OpsCenter keys this app
        # heartbeat (app_last_heartbeat_at) on the SAME (project, server,
        # placement) ReplicaState row the fusebox pump writes. Without it, every
        # co-located non-default placement (ingest/build/parse under one composed
        # project) posts as "default" and self-sustains a phantom default replica
        # row. Absent env → "default": byte-identical for single-VM projects.
        placement_name: System.get_env("PLACEMENT_NAME") || "default",
        health: "ok",
        cluster_peers: Enum.map(Node.list(), &to_string/1)
      }
      # Append in-VM resource metrics from low-overhead /proc + cached df.
      |> Map.merge(OpsCenter.Runtime.SystemMetrics.collect())
      # B-103: pending-migration count — schema/code drift visibility.
      |> Map.merge(migration_metrics())
      # B-386: self-drain status. `drain_safe` (= app `idle?`) only when draining,
      # so the reconciler's :swap_wait_idle holds reap until in-flight work ends.
      |> Map.merge(drain_metrics(draining))
      # B-608: optional app-supplied liveness VERDICT (e.g. app_status +
      # progress/db-reachability detail). The host app configures a 0-arity
      # callback via `config :ops_center_runtime, liveness_callback: {Mod, :fun}` (or a
      # fun); it must return a map and be CHEAP. Fully optional + fail-soft: no
      # callback, a non-map return, or any raise/exit yields %{} so the heartbeat
      # is never blocked or broken by the assessment (the beat itself is
      # liveness-critical — B-201/B-284). OpsCenter ignores unknown keys, so this
      # is backward-compatible with an un-upgraded control plane.
      |> Map.merge(liveness_extra())
      |> Jason.encode!()

    headers = [{"authorization", "Bearer #{token}"}, {"content-type", "application/json"}]

    case OpsCenter.Runtime.HTTP.post(endpoint, headers, body, connect_timeout: 2_000, timeout: 5_000) do
      {:ok, status, response_body} when status in 200..299 ->
        handle_response(response_body)
        :ok

      {:ok, status, response_body} ->
        Logger.warning("[heartbeat] bad status=#{status} body=#{inspect(String.slice(response_body, 0, 300))}")

      {:error, {:insecure_url, _}} ->
        Logger.error(
          "[heartbeat] refusing to send the bearer over plain http to a non-private host; " <>
            "use https or list the host in config :ops_center_runtime, :plain_http_hosts"
        )

      {:error, reason} ->
        Logger.warning("[heartbeat] post failed reason=#{inspect(reason)}")
    end
  end

  # B-386: `drain_safe` is reported only while draining (else it's meaningless);
  # `draining` is always sent so OpsCenter can see the node acknowledge the swap.
  defp drain_metrics(true), do: %{draining: true, drain_safe: Drain.idle?()}
  defp drain_metrics(false), do: %{draining: false}

  # B-608: run the host app's liveness callback, if configured. Fail-soft in every
  # direction — the heartbeat must never be delayed-to-timeout or crashed by the
  # app's self-assessment. A non-map return is discarded.
  defp liveness_extra do
    case Application.get_env(:ops_center_runtime, :liveness_callback) do
      fun when is_function(fun, 0) -> normalize_liveness(fun.())
      {mod, fun} when is_atom(mod) and is_atom(fun) -> normalize_liveness(apply(mod, fun, []))
      _ -> %{}
    end
  rescue
    e ->
      Logger.debug("[heartbeat] liveness callback raised: #{inspect(e)}")
      %{}
  catch
    kind, reason ->
      Logger.debug("[heartbeat] liveness callback #{kind}: #{inspect(reason)}")
      %{}
  end

  defp normalize_liveness(map) when is_map(map), do: map
  defp normalize_liveness(_), do: %{}

  # B-386: read the `desired_version` OpsCenter reflects back (B-387) and feed it
  # to the GenServer to drive the drain transition. Tolerant: any decode/shape
  # failure (legacy endpoint that returns no body, non-JSON) is a silent no-op,
  # so this stays safe to ship before the OpsCenter side reflects anything.
  defp handle_response(response_body) do
    with bin when is_binary(bin) <- IO.iodata_to_binary(response_body),
         {:ok, %{"desired_version" => desired} = decoded} <- Jason.decode(bin) do
      # B-639: `drain` is the host-vacate directive; absent (older control plane) → false.
      GenServer.cast(__MODULE__, {:heartbeat_response, desired, decoded["drain"] == true})
    else
      _ -> :ok
    end
  catch
    _, _ -> :ok
  end

  # B-103: the app is the authority on its own pending migrations
  # (manifest §1.4 — self-reported observed state). For every **migratable**
  # Ecto repo, count the `:down` entries from `Ecto.Migrator.migrations/1`
  # — the compiled-in migration files vs the repo's `schema_migrations`
  # table. A replica serving with `migrations_pending > 0` is running
  # code ahead of its schema: a class of incidents where un-run migrations
  # 500 request paths while `/health` stays green
  # (correctly — playbook P6 forbids DB checks in /health; this is the
  # complementary signal).
  #
  # Contract mirrors `resource_metrics/0`: the key is ABSENT (not 0) on
  # any failure — no Ecto in the host app, repo not started, DB down,
  # missing migrations dir — so OpsCenter's `maybe_put_int` never
  # clobbers a previously-good value with noise. Read-only; one cheap
  # `schema_migrations` SELECT per repo per tick.
  # `:ecto`/`:ecto_sql` are NOT deps of this library — host apps bring
  # them (every fleet project does). All calls go through `apply/3` so
  # compilation stays clean without the dep and non-Ecto hosts no-op.
  defp migration_metrics do
    if Code.ensure_loaded?(Ecto.Migrator) and Code.ensure_loaded?(Ecto.Repo) and
         function_exported?(Ecto.Repo, :all_running, 0) do
      repos =
        Ecto.Repo
        |> apply(:all_running, [])
        |> Enum.filter(&is_atom/1)
        |> Enum.uniq()
        |> Enum.filter(&(&1 in migratable_repos()))

      # No migratable repo → we know nothing, so say nothing. Reporting 0 here
      # would assert "fully migrated" and silently mute `SchemaMigrationsLagging`
      # (B-103) for a host whose `:ecto_repos` we failed to read.
      case repos do
        [] -> %{}
        repos -> %{migrations_pending: repos |> Enum.map(&count_pending/1) |> Enum.sum()}
      end
    else
      %{}
    end
  catch
    _, _ -> %{}
  end

  # A *running* repo is not necessarily a *migratable* repo. An app's read
  # replica repo (e.g. `MyApp.Repo.ReadReplica`) is a second pool pointed at a
  # Postgres streaming replica; it is deliberately absent from `:ecto_repos` because it
  # shares the primary's schema and must never be migrated. Probing it made
  # `Ecto.Migrator` issue `CREATE TABLE IF NOT EXISTS schema_migrations` against
  # a read-only standby, which errors ("Could not create schema migrations
  # table") every tick — a 10 s error flood on every VM in the family that
  # buried real errors in VictoriaLogs. The exception was already swallowed
  # below, but the log line is emitted by Ecto before it raises.
  #
  # `:ecto_repos` (per app) is the fleet-wide declaration of "this repo owns a
  # schema_migrations table" — the same list `Release.migrate/0` iterates. Take
  # the union across loaded apps, so an umbrella/multi-app host still reports.
  # Any failure → `[]` → key absent, per the contract above.
  defp migratable_repos do
    Application.loaded_applications()
    |> Enum.flat_map(fn {app, _, _} -> Application.get_env(app, :ecto_repos) || [] end)
    |> Enum.uniq()
  catch
    _, _ -> []
  end

  defp count_pending(repo) do
    # `skip_table_creation` keeps this probe strictly read-only (no DDL), and
    # `migration_lock: false` keeps it out of `LOCK TABLE schema_migrations IN
    # SHARE UPDATE EXCLUSIVE MODE` — which `migrations/1` otherwise takes on
    # every repo on every tick, fleet-wide, contending with real deploy-time
    # migrations and tripping OpsCenter's `MigrationLockStuck` surface. Both
    # opts are ignored by older ecto_sql, which degrades to today's behaviour.
    Ecto.Migrator
    |> apply(:migrations, [
      repo,
      [apply(Ecto.Migrator, :migrations_path, [repo])],
      [skip_table_creation: true, migration_lock: false]
    ])
    |> Enum.count(fn
      {:down, _version, _name} -> true
      _ -> false
    end)
  catch
    # Repo without a migrations dir (e.g. a second pool module pointing
    # at the same DB), DB unreachable, dynamic-repo quirks — count as 0
    # rather than poisoning the sum; the primary repo still reports.
    _, _ -> 0
  end

  defp node_to_server do
    case Node.self() |> to_string() |> String.split("@") do
      [_, host] -> host
      _ -> "unknown"
    end
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
