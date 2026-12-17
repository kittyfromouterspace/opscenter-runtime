defmodule OpsCenter.Runtime.Secrets do
  @moduledoc """
  Boot-time secret bundle bootstrap.

  Replaces the legacy `/etc/app.env` host-disk env file with a bundle
  fetched from OpsCenter at VM boot. The live path keeps secrets in
  memory; note the exceptions below (the offline-boot fallback file is
  plaintext on the guest rootfs, mode 0600, and every key is also put
  into the OS environment, so child processes inherit it).

  ## How it activates

  The boot token is the switch (not the URL):

    * no readable, non-empty `/run/ops/boot-token` → silent no-op (`:noop`);
    * token present but no endpoint discovered → no-op;
    * token and endpoint present → bootstrap MUST succeed: retry, then the
      offline fallback, then raise (the VM must not start without secrets).

  The endpoint is discovered from, in order:

    1. `OPS_CENTER_URL` environment variable
    2. `/run/ops/endpoint` file (written by Fusebox at VM start)

  The request goes through `OpsCenter.Runtime.HTTP`: https verifies the
  server certificate; plain http is refused except to loopback /
  private-range addresses or hosts listed in `:plain_http_hosts`.

  Bootstrap only runs in a release or Mix `:prod` (never in `mix test`).

  ## Fetch flow

  1. Read `/run/ops/boot-token` (mode 0600).
  2. POST `<url>/api/internal/secrets/bundle` with `Authorization:
     Bearer <token>`.
  3. Decode JSON `%{"bundle" => %{"KEY" => "VALUE", ...}}`.
  4. Store in `:persistent_term` (key: `__MODULE__`).
  5. Apply each entry via `System.put_env/2` so existing
     `runtime.exs` paths continue to work unchanged.

  ## Offline-boot fallback (B-2849)

  Fusebox writes the RESOLVED bundle at clone time into the VM's own
  rootfs as `/var/lib/ops/bundle-fallback` (0600, JSON
  `%{"bundle" => map}`). When the live fetch fails across the whole
  retry ladder (1 s, 3 s, 8 s, 20 s, 50 s, 120 s ≈ 3.5 min) — ops_center
  down at this VM's boot — bootstrap applies the fallback file instead
  of raising. The file is deleted only after a successful apply
  (one-shot); a malformed file is left in place for the next boot and
  for inspection. Whenever a live fetch succeeds it deletes the stale
  fallback unread.

  The PHP (`ops-center/runtime`) and Python (`opscenter-runtime`)
  packages implement the same activation, retry and fallback rules.

  ## Re-reads

  The token file is **not** deleted after a successful bootstrap.
  `refresh!/0` re-fetches with the same token — useful in hot-deploy
  flows that need to pick up rotated secrets without a VM restart.
  Whether the re-read succeeds depends on the token's status on the
  OpsCenter side (driven by heartbeat-based auto-disable; see
  `OpsCenter.ControlPlane.TokenLifecycle`).
  """

  require Logger

  @default_endpoint_path "/run/ops/endpoint"
  @default_token_path "/run/ops/boot-token"
  # B-2849: the one-shot offline-boot fallback fusebox bakes into the
  # VM's own rootfs at clone time. Consumed only when ops_center is
  # unreachable across the whole retry ladder; deleted after apply.
  @default_fallback_path "/var/lib/ops/bundle-fallback"
  @bundle_route "/api/internal/secrets/bundle"
  @persistent_key __MODULE__

  @doc """
  Boot-time entry point. Idempotent — call once from `runtime.exs`
  (so `System.get_env(...)` reads in the rest of `runtime.exs` see
  the loaded values) and again from your `Application.start/2` if
  you also want the persistent_term cache populated. The second call
  is a no-op because the bundle is already cached.

  Returns `:noop` when no OpsCenter URL is discovered (legacy mode).
  Returns `:ok` when the bundle was loaded. Raises on hard failure
  when bootstrap was activated but could not complete.
  """
  # B-026: retry budget for bootstrap! — covers transient network hiccups
  # (OpsCenter not yet accepting connections at VM boot, Patroni failing
  # over, HAProxy mid-reload). Exponential back-off from 1s to 120s gives
  # ~3.5 minutes of recovery window — enough to survive an ops_center
  # phased swap (2-5 min). 2026-06-02: the original [1s, 3s, 8s] (12s
  # total) was too short for at least one app during an ops_center swap.
  # B-065 extended health checks to 30s, but the swap still needs
  # drain+start_new+health_check+haproxy+swapover+stop_old (~2-3 min),
  # so the bootstrap retry must cover the full swap window.
  @bootstrap_retry_delays [1_000, 3_000, 8_000, 20_000, 50_000, 120_000]

  @spec bootstrap!() :: :ok | :noop
  def bootstrap! do
    cond do
      bundle() != nil ->
        :ok

      # A `mix test` (or `mix run` in dev) on a fleet VM must never fetch that
      # VM's production bundle. The boot token is a file every process on the
      # VM can read, so a test suite (arbitrary code) run on that VM would
      # load the VM's production secrets into its env. A release has no Mix:
      # unchanged.
      not bootstrap_allowed?() ->
        Logger.debug("[runtime:secrets] Mix env #{inspect(mix_env())}, not a release: skipping bootstrap")
        :noop

      # The boot token — not the URL — is the bootstrap trigger. Fusebox writes
      # it into a reconciler-managed VM before starting the app; a VM that gets
      # its secrets another way (e.g. the static build VM with an Ansible-rendered
      # env file) never has one. OPS_CENTER_URL is set fleet-wide for callbacks,
      # so gating on the URL made every token-less VM try (and crash-loop) to
      # fetch a bundle it was never issued. Gate on the token instead: absent →
      # nothing to bootstrap (no-op); present → it MUST succeed (retry then raise).
      not token_present?() ->
        Logger.debug("[runtime:secrets] no boot token at #{token_path()}, skipping bootstrap")
        :noop

      true ->
        case discover_endpoint() do
          nil ->
            Logger.debug("[runtime:secrets] boot token present but no OpsCenter URL discovered, skipping bootstrap")
            :noop

          url ->
            Logger.info("[runtime:secrets] bootstrapping from #{url}")
            bootstrap_with_retry!(url, @bootstrap_retry_delays, 1)
            Logger.info("[runtime:secrets] bootstrap ok")
            :ok
        end
    end
  end

  @doc false
  # Bootstrap only where production secrets belong: a release (no Mix loaded)
  # or an explicit Mix :prod. `config :ops_center_runtime, OpsCenter.Runtime.Secrets,
  # bootstrap: true | false` overrides either way.
  @spec bootstrap_allowed?(atom() | nil) :: boolean()
  def bootstrap_allowed?(mix_env \\ mix_env()) do
    case Keyword.fetch(Application.get_env(:ops_center_runtime, __MODULE__, []), :bootstrap) do
      {:ok, override} when is_boolean(override) -> override
      _ -> mix_env in [nil, :prod]
    end
  end

  @doc false
  # nil in a release. A release can still SHIP the Mix modules (a dependency
  # that lists :mix pulls it in), so "Mix is loadable" is not "Mix is
  # running": Mix.env/0 then reads Mix.State's ETS table, which only exists
  # under a live Mix, and raises badarg — crashing the app's boot from
  # runtime.exs. Ask whether the table exists instead.
  @spec mix_env(boolean()) :: atom() | nil
  def mix_env(mix_running? \\ mix_running?()) do
    if mix_running?, do: Mix.env()
  end

  defp mix_running? do
    Code.ensure_loaded?(Mix.State) and :ets.whereis(Mix.State) != :undefined
  end

  defp token_present? do
    case File.read(token_path()) do
      {:ok, content} -> String.trim(content) != ""
      {:error, _} -> false
    end
  end

  # Attempt bootstrap. On failure, emit telemetry and either retry after
  # the next delay or raise when no more attempts remain.
  defp bootstrap_with_retry!(url, delays, attempt) do
    :telemetry.execute(
      [:ops_center_runtime, :secrets, :bootstrap_attempt],
      %{attempt: attempt},
      %{url: url}
    )

    try do
      do_fetch_and_apply!(url)
    rescue
      e ->
        case delays do
          [] ->
            # B-2849: the live fetch failed across the whole retry ladder —
            # ops_center is unreachable at this VM's boot. Apply the one-shot
            # fallback bundle fusebox wrote into the rootfs instead of
            # raising (which crash-looped the app with no secrets).
            case bootstrap_from_fallback!() do
              :ok ->
                Logger.warning(
                  "[runtime:secrets] ops_center unreachable after #{attempt} attempt(s) — booted from the one-shot fallback bundle"
                )

              :error ->
                Logger.error("[runtime:secrets] bootstrap failed after #{attempt} attempt(s): #{Exception.message(e)}")

                reraise e, __STACKTRACE__
            end

          [delay | rest] ->
            Logger.warning(
              "[runtime:secrets] bootstrap attempt #{attempt} failed (#{Exception.message(e)}), retrying in #{delay}ms"
            )

            Process.sleep(delay)
            bootstrap_with_retry!(url, rest, attempt + 1)
        end
    end
  end

  @doc """
  Re-fetch the bundle using the same token, replacing the cached
  bundle and `System.put_env` entries. Used by hot-deploy flows
  that need to pick up rotated secrets without a VM restart.

  Returns `{:ok, map}` with the new bundle on success.
  Returns `{:error, reason}` on failure (caller decides what to
  do — typically retry on a later schedule).
  """
  @spec refresh!() :: {:ok, map()} | {:error, term()}
  def refresh! do
    case discover_endpoint() do
      nil ->
        {:error, :no_endpoint}

      url ->
        try do
          bundle = do_fetch!(url)
          apply_bundle!(bundle)

          # B-2849: live fetch won — the stale one-shot fallback is deleted
          # unread (same rule as the bootstrap path).
          File.rm(fallback_path())

          {:ok, bundle}
        rescue
          e -> {:error, Exception.message(e)}
        end
    end
  end

  @doc """
  Returns the cached bundle map (`%{"KEY" => "VALUE"}`) or `nil` if
  bootstrap has not run.
  """
  @spec bundle() :: map() | nil
  def bundle do
    :persistent_term.get(@persistent_key, nil)
  end

  @doc """
  Lookup a single key from the cached bundle. Raises if the key is
  not present. Equivalent to `System.fetch_env!/1` but bypasses the
  OS env surface.
  """
  @spec fetch!(String.t()) :: String.t()
  def fetch!(key) when is_binary(key) do
    case bundle() do
      nil ->
        raise "OpsCenter.Runtime.Secrets bundle not loaded; call bootstrap!/0 first"

      m ->
        case Map.fetch(m, key) do
          {:ok, v} -> v
          :error -> raise "OpsCenter.Runtime.Secrets missing key: #{key}"
        end
    end
  end

  @doc """
  Lookup a single key. Returns `{:ok, value}` or `:error`.
  """
  @spec fetch(String.t()) :: {:ok, String.t()} | :error
  def fetch(key) when is_binary(key) do
    case bundle() do
      nil -> :error
      m -> Map.fetch(m, key)
    end
  end

  @doc false
  # B-2849: apply the one-shot offline-boot fallback bundle, then delete
  # the file. The delete happens ONLY after a successful apply — a bad
  # bundle leaves the file in place so the next boot can try again (and
  # so the bytes are inspectable for postmortems).
  #
  # Called from the bootstrap retry ladder's last attempt (ops_center
  # unreachable) and as a @doc false hook for tests.
  @spec bootstrap_from_fallback!() :: :ok | :error
  def bootstrap_from_fallback! do
    case fallback_bundle() do
      {:ok, bundle} ->
        apply_bundle!(bundle)
        File.rm(fallback_path())

        :telemetry.execute(
          [:ops_center_runtime, :secrets, :fallback_applied],
          %{keys: map_size(bundle)},
          %{path: fallback_path()}
        )

        :ok

      :error ->
        :error
    end
  end

  @doc false
  # B-2849 test hook: read + validate the one-shot fallback file.
  # No state changes — apply + delete live in bootstrap_from_fallback!/0.
  # `{:ok, bundle}` on a well-formed file, `:error` on missing/malformed.
  @spec fallback_bundle() :: {:ok, map()} | :error
  def fallback_bundle do
    path = fallback_path()

    case File.read(path) do
      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, %{"bundle" => bundle}} when is_map(bundle) and map_size(bundle) > 0 ->
            {:ok, bundle}

          {:ok, other} ->
            Logger.warning(
              "[runtime:secrets] fallback bundle at #{path} has an unexpected shape: #{inspect(other, limit: 2)}"
            )

            :error

          {:error, reason} ->
            Logger.warning("[runtime:secrets] fallback bundle at #{path} is not valid JSON: #{inspect(reason)}")
            :error
        end

      {:error, reason} ->
        Logger.debug("[runtime:secrets] no fallback bundle at #{path}: #{inspect(reason)}")
        :error
    end
  end

  ## Internals

  defp do_fetch_and_apply!(url) do
    bundle = do_fetch!(url)
    apply_bundle!(bundle)

    # B-2849: the live fetch won — the one-shot fallback file is stale now.
    # Delete it unread (it is refreshed into the next fresh clone anyway).
    File.rm(fallback_path())
  end

  defp do_fetch!(url) do
    token = read_token!()
    request_url = url |> String.trim_trailing("/") |> Kernel.<>(@bundle_route)

    case http_post(request_url, token) do
      {:ok, %{status: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"bundle" => bundle}} when is_map(bundle) ->
            bundle

          {:ok, other} ->
            raise "[runtime:secrets] unexpected response shape: #{inspect(other)}"

          {:error, reason} ->
            raise "[runtime:secrets] body decode failed: #{inspect(reason)}"
        end

      {:ok, %{status: status, body: body}} ->
        raise "[runtime:secrets] bundle fetch failed status=#{status} body=#{body}"

      {:error, reason} ->
        raise "[runtime:secrets] transport failure: #{inspect(reason)}"
    end
  end

  defp apply_bundle!(bundle) when is_map(bundle) do
    :persistent_term.put(@persistent_key, bundle)

    Enum.each(bundle, fn
      {k, v} when is_binary(k) and is_binary(v) ->
        System.put_env(k, v)

      _ ->
        :ok
    end)

    maybe_set_distribution_cookie(bundle)

    :ok
  end

  # Apply the Erlang distribution cookie from the sealed bundle so it never
  # has to live in the on-disk env file.
  #
  # The cookie is the one secret the BEAM needs *before* it clusters, which
  # is why it historically had to be in `RELEASE_COOKIE` on disk (read at
  # VM start). But `System.put_env("RELEASE_COOKIE", ...)` here is too late —
  # the runtime already consumed it. So we set the live node cookie directly
  # via `:erlang.set_cookie/1`.
  #
  # Ordering makes this safe: `bootstrap!/0` runs from the host app's
  # `runtime.exs` and again from `OpsCenter.Runtime.Application.start/2`, both
  # BEFORE `OpsCenter.Runtime.Cluster.Connector` opens any connection. Setting the
  # cookie here lands it pre-cluster; the first outbound `Node.connect/1`
  # already uses it. A peer that races us during the boot window simply
  # retries (libcluster/Connector reconnect), so a transient cookie mismatch
  # self-heals.
  defp maybe_set_distribution_cookie(bundle) do
    case Map.get(bundle, "RELEASE_COOKIE") do
      cookie when is_binary(cookie) and cookie != "" ->
        :erlang.set_cookie(String.to_atom(cookie))
        Logger.info("[runtime:secrets] distribution cookie applied from bundle (off-disk)")

      _ ->
        :ok
    end
  end

  defp read_token! do
    path = token_path()

    case File.read(path) do
      {:ok, content} ->
        case String.trim(content) do
          "" -> raise "[runtime:secrets] #{path} is empty"
          token -> token
        end

      {:error, reason} ->
        raise "[runtime:secrets] cannot read #{path}: #{inspect(reason)}"
    end
  end

  defp discover_endpoint do
    if env = System.get_env("OPS_CENTER_URL") do
      if env == "", do: read_endpoint_file(), else: env
    else
      read_endpoint_file()
    end
  end

  defp read_endpoint_file do
    case File.read(endpoint_path()) do
      {:ok, content} ->
        case String.trim(content) do
          "" -> nil
          url -> url
        end

      {:error, _} ->
        nil
    end
  end

  # Paths overridable via app config. The defaults match what Fusebox
  # writes into the VM rootfs at start time. Tests / dev workflows can
  # repoint via:
  #
  #   config :ops_center_runtime, OpsCenter.Runtime.Secrets,
  #     token_path: "/tmp/boot-token",
  #     endpoint_path: "/tmp/endpoint"
  defp token_path do
    :ops_center_runtime
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:token_path, @default_token_path)
  end

  defp endpoint_path do
    :ops_center_runtime
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:endpoint_path, @default_endpoint_path)
  end

  defp fallback_path do
    :ops_center_runtime
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:fallback_path, @default_fallback_path)
  end

  # Lightweight HTTP client: `:httpc` (stdlib) via OpsCenter.Runtime.HTTP,
  # which verifies TLS peers for https and refuses plain http except to
  # loopback / private-range bridge addresses (the bundle carries every secret).
  defp http_post(url, token) do
    headers = [{"authorization", "Bearer " <> token}, {"accept", "application/json"}]

    case OpsCenter.Runtime.HTTP.post(url, headers, "{}", timeout: 15_000, connect_timeout: 10_000) do
      {:ok, status, body} -> {:ok, %{status: status, body: body}}
      {:error, reason} -> {:error, reason}
    end
  end
end
