defmodule OpsCenter.Runtime.Upgrader do
  @moduledoc """
  Core hot code upgrade logic for BEAM applications.

  Performs in-place code upgrades by:
  1. Extracting a beam tarball into a staging directory
  2. Comparing MD5 checksums to identify changed .beam files
  3. Copying changed beams over the running release's lib/ directory
  4. Detecting modified modules via `:code.modified_modules/0`
  5. Suspending all proc_lib processes using changed modules
  6. Purging old code and loading new code via `:code.load_binary/3`
  7. Calling `:sys.change_code/4` on suspended processes
  8. Resuming all suspended processes
  9. Broadcasting a LiveView reload event

  Total suspension time is typically <1 second.

  Inspired by chrismccord/fly_deploy, adapted for self-hosted Firecracker VMs.
  """

  require Logger

  @staging_dir "/tmp/opscenter_runtime_staging"
  @marker_dir "/var/lib/ops_center_runtime"
  @marker_file "pending_beams.tar.gz"
  @default_suspend_timeout 10_000
  @default_concurrency 100

  @type upgrade_result :: %{
          changed_modules: [module()],
          modules_reloaded: non_neg_integer(),
          processes_suspended: non_neg_integer(),
          processes_upgraded: non_neg_integer(),
          processes_failed: non_neg_integer(),
          duration_ms: non_neg_integer(),
          static_assets_copied: non_neg_integer()
        }

  @doc """
  Performs a hot code upgrade from a beam tarball.

  The tarball should contain paths like:
    lib/<app>-<vsn>/ebin/Elixir.SomeModule.beam
    lib/<app>-<vsn>/priv/static/assets/app-HASH.js

  Options:
    - `:release_lib` - Path to the release lib/ directory (default: "/opt/app/lib")
    - `:staging_dir` - Temporary extraction directory (default: "/tmp/opscenter_runtime_staging")
    - `:marker_dir` - Directory for the pending-upgrade marker (default: "/var/lib/ops_center_runtime")
    - `:marker_file` - Marker file name (default: "pending_beams.tar.gz")
    - `:suspend_timeout` - Timeout for suspending each process in ms (default: 10_000)
    - `:concurrency` - Max concurrent suspend/resume operations (default: 100)
    - `:pubsub` - Phoenix.PubSub module for LiveView reload broadcast (optional)
    - `:otp_app` - OTP application name for scoping (optional)
  """
  @spec hot_upgrade(String.t(), keyword()) :: {:ok, upgrade_result()} | {:error, term()}
  def hot_upgrade(tarball_path, opts \\ []) do
    start_time = System.monotonic_time()
    start_time_ms = System.monotonic_time(:millisecond)
    release_lib = release_lib(opts)
    staging_dir = staging_dir(opts)
    marker_path = marker_path(opts)
    suspend_timeout = Keyword.get(opts, :suspend_timeout, @default_suspend_timeout)
    concurrency = Keyword.get(opts, :concurrency, @default_concurrency)
    telemetry_meta = %{tarball_path: tarball_path}

    :telemetry.execute(
      [:ops_center_runtime, :upgrade, :start],
      %{system_time: System.system_time()},
      telemetry_meta
    )

    Logger.info("[OpsCenter.Runtime] Starting hot upgrade from #{tarball_path}")

    with {:ok, staging_dir} <- extract_tarball(tarball_path, staging_dir),
         {:ok, _changed_beams, static_count} <- diff_and_copy(staging_dir, release_lib),
         changed_modules = detect_changed_modules(),
         _ = log_changes(changed_modules),
         {:ok, result} <- upgrade_processes(changed_modules, suspend_timeout, concurrency) do
      # Save marker for startup reapply
      save_marker(tarball_path, marker_path)

      # Clean up staging
      File.rm_rf(staging_dir)

      # Broadcast LiveView reload
      broadcast_reload(opts)

      duration = System.monotonic_time(:millisecond) - start_time_ms

      final_result = %{
        changed_modules: changed_modules,
        modules_reloaded: length(changed_modules),
        processes_suspended: result.suspended,
        processes_upgraded: result.upgraded,
        processes_failed: result.failed,
        static_assets_copied: static_count,
        duration_ms: duration
      }

      :telemetry.execute(
        [:ops_center_runtime, :upgrade, :stop],
        %{
          duration: System.monotonic_time() - start_time,
          modules_reloaded: final_result.modules_reloaded,
          processes_suspended: final_result.processes_suspended,
          processes_upgraded: final_result.processes_upgraded,
          processes_failed: final_result.processes_failed,
          static_assets_copied: final_result.static_assets_copied
        },
        telemetry_meta
      )

      Logger.info(
        "[OpsCenter.Runtime] Hot upgrade complete in #{duration}ms: " <>
          "#{length(changed_modules)} modules reloaded, " <>
          "#{result.suspended} processes suspended, " <>
          "#{result.upgraded} upgraded, #{result.failed} failed"
      )

      {:ok, final_result}
    else
      {:error, reason} = error ->
        :telemetry.execute(
          [:ops_center_runtime, :upgrade, :exception],
          %{duration: System.monotonic_time() - start_time},
          Map.merge(telemetry_meta, %{kind: :error, reason: reason})
        )

        Logger.error("[OpsCenter.Runtime] Hot upgrade failed: #{inspect(reason)}")
        File.rm_rf(staging_dir)
        error
    end
  end

  @doc """
  Replays a hot upgrade during application startup.

  Unlike `hot_upgrade/2`, this does NOT suspend/resume processes (they don't
  exist yet at startup). Instead it copies beam files and uses `:code.load_binary/3`
  to preload the upgraded modules before the supervision tree starts.

  This is typically called from a shell script in the init process, but can
  also be called from Application.start/2 as a fallback.
  """
  @spec replay_upgrade_startup(keyword()) :: :ok | {:error, term()}
  def replay_upgrade_startup(opts \\ []) do
    release_lib = release_lib(opts)
    marker_path = marker_path(opts)
    staging_dir = staging_dir(opts)

    if File.exists?(marker_path) do
      Logger.info("[OpsCenter.Runtime] Replaying hot upgrade from marker at startup")

      with {:ok, staging_dir} <- extract_tarball(marker_path, staging_dir),
           {:ok, _changed, _static} <- diff_and_copy(staging_dir, release_lib) do
        # Load all modified modules into the VM
        changed = :code.modified_modules()

        Enum.each(changed, fn mod ->
          case :code.get_object_code(mod) do
            {^mod, binary, filename} ->
              :code.purge(mod)
              :code.load_binary(mod, filename, binary)

            :error ->
              Logger.warning("[OpsCenter.Runtime] Could not get object code for #{inspect(mod)}")
          end
        end)

        File.rm_rf(staging_dir)
        Logger.info("[OpsCenter.Runtime] Startup reapply complete: #{length(changed)} modules loaded")
        :ok
      else
        {:error, reason} ->
          Logger.error("[OpsCenter.Runtime] Startup reapply failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      :ok
    end
  end

  @doc """
  Returns the current upgrade status.
  """
  def status(opts \\ []) do
    marker_path = marker_path(opts)

    %{
      has_pending_upgrade: File.exists?(marker_path),
      marker_path: marker_path
    }
  end

  # --- Tarball Extraction ---

  defp extract_tarball(tarball_path, staging_dir) do
    File.rm_rf(staging_dir)

    case File.mkdir_p(staging_dir) do
      :ok ->
        case System.cmd("tar", ["-xzf", tarball_path, "-C", staging_dir], stderr_to_stdout: true) do
          {_, 0} -> {:ok, staging_dir}
          {output, exit_code} -> {:error, "tar extraction failed (exit #{exit_code}): #{output}"}
        end

      {:error, reason} ->
        {:error, "failed to create staging dir: #{inspect(reason)}"}
    end
  end

  # --- Beam Diffing & Copying ---

  # Compare beams in staging vs release, copy changed ones, return counts
  defp diff_and_copy(staging_dir, release_lib) do
    staging_lib = Path.join(staging_dir, "lib")

    if File.dir?(staging_lib) do
      {changed_beams, static_count} = walk_and_copy(staging_lib, release_lib)

      Logger.info("[OpsCenter.Runtime] #{length(changed_beams)} beam files changed, #{static_count} static assets copied")

      {:ok, changed_beams, static_count}
    else
      {:error, "no lib/ directory found in tarball"}
    end
  end

  defp walk_and_copy(staging_lib, release_lib) do
    beam_files =
      Path.wildcard(Path.join(staging_lib, "*/ebin/*.beam"))

    static_files =
      staging_lib
      |> Path.join("*/priv/static/**/*")
      |> Path.wildcard()
      |> Enum.reject(&File.dir?/1)

    # Build a map of existing beam locations in the release lib.
    # The version in the dir name may differ between staging (new build) and
    # release (currently loaded), so we match by app name prefix + beam filename.
    # E.g., staging: lib/my_app-1.2.0/ebin/Health.beam → release: lib/my_app-1.1.0/ebin/Health.beam
    existing_beams = build_beam_index(release_lib)

    # Copy changed beams to the CURRENTLY LOADED version's directory
    changed_beams =
      Enum.filter(beam_files, fn staging_path ->
        beam_name = Path.basename(staging_path)
        # Extract app name (without version): "my_app-1.2.3" → "my_app"
        staging_app_dir = staging_path |> Path.dirname() |> Path.dirname() |> Path.basename()
        app_name = app_name_from_dir(staging_app_dir)

        target_path = Map.get(existing_beams, {app_name, beam_name})

        cond do
          target_path && md5(staging_path) != md5(target_path) -> true
          # New module
          is_nil(target_path) -> true
          # Unchanged
          true -> false
        end
      end)

    Enum.each(changed_beams, fn staging_path ->
      beam_name = Path.basename(staging_path)
      staging_app_dir = staging_path |> Path.dirname() |> Path.dirname() |> Path.basename()
      app_name = app_name_from_dir(staging_app_dir)

      target_path = Map.get(existing_beams, {app_name, beam_name})

      if target_path do
        # Overwrite the existing beam in the currently-loaded version dir
        File.cp!(staging_path, target_path)
      else
        # New module — copy into the existing app's ebin dir (find any matching app dir)
        target_dir = find_app_ebin_dir(release_lib, app_name)

        if target_dir do
          File.cp!(staging_path, Path.join(target_dir, beam_name))
        end
      end
    end)

    # Copy static assets into existing version dirs (same mapping logic)
    _static_count =
      Enum.count(static_files, fn staging_path ->
        rel_path = Path.relative_to(staging_path, staging_lib)
        staging_app_dir = rel_path |> Path.split() |> List.first()
        app_name = app_name_from_dir(staging_app_dir)
        # Find the existing app dir in release_lib
        existing_app_dir = find_app_dir(release_lib, app_name)

        if existing_app_dir do
          # Replace the app dir prefix in the relative path
          rest = String.replace_prefix(rel_path, staging_app_dir, Path.basename(existing_app_dir))

          target = Path.join(release_lib, rest)
          File.mkdir_p!(Path.dirname(target))
          File.cp!(staging_path, target)
          true
        else
          false
        end
      end)

    {changed_beams, length(static_files)}
  end

  # Build an index of {app_name, beam_filename} → full_path for all beams in the release
  defp build_beam_index(release_lib) do
    release_lib
    |> Path.join("*/ebin/*.beam")
    |> Path.wildcard()
    |> Map.new(fn path ->
      beam_name = Path.basename(path)
      app_dir = path |> Path.dirname() |> Path.dirname() |> Path.basename()
      app_name = app_name_from_dir(app_dir)
      {{app_name, beam_name}, path}
    end)
  end

  # Extract app name from versioned dir: "my_app-1.2.3" → "my_app"
  defp app_name_from_dir(dir_name) do
    case String.split(dir_name, "-", parts: 2) do
      [name, _version] -> name
      [name] -> name
    end
  end

  # Find the ebin directory for a given app in the release lib
  defp find_app_ebin_dir(release_lib, app_name) do
    case find_app_dir(release_lib, app_name) do
      nil -> nil
      dir -> Path.join(dir, "ebin")
    end
  end

  # Find the app directory (with version) for a given app name
  defp find_app_dir(release_lib, app_name) do
    release_lib
    |> Path.join("#{app_name}-*")
    |> Path.wildcard()
    |> Enum.find(&File.dir?/1)
  end

  defp md5(path) do
    path
    |> File.read!()
    |> :erlang.md5()
  end

  # --- Module Change Detection ---

  defp detect_changed_modules do
    # :code.modified_modules/0 compares loaded modules against their .beam files on disk.
    # Since we just copied new .beam files, this returns exactly the changed modules.
    modules = :code.modified_modules()

    # Filter out modules that are NIFs (can't hot-reload those)
    Enum.reject(modules, &nif_module?/1)
  end

  defp nif_module?(mod) do
    # A module is a NIF if it has loaded native code
    case :code.get_object_code(mod) do
      {^mod, binary, _} ->
        # Check if the module's beam references on_load (NIF indicator)
        case :beam_lib.chunks(binary, [:attributes]) do
          {:ok, {_, [{:attributes, attrs}]}} ->
            Keyword.has_key?(attrs, :on_load)

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp log_changes([]) do
    Logger.info("[OpsCenter.Runtime] No modules changed, upgrade is a no-op")
  end

  defp log_changes(modules) do
    Logger.info(
      "[OpsCenter.Runtime] Changed modules (#{length(modules)}): #{inspect(Enum.take(modules, 20))}" <>
        if(length(modules) > 20, do: " ... and #{length(modules) - 20} more", else: "")
    )
  end

  # --- Process Suspend/Upgrade/Resume ---

  defp upgrade_processes([], _timeout, _concurrency) do
    {:ok, %{suspended: 0, upgraded: 0, failed: 0}}
  end

  defp upgrade_processes(changed_modules, suspend_timeout, concurrency) do
    module_set = MapSet.new(changed_modules)

    # Find all processes that use changed modules
    targets = find_target_processes(module_set)

    Logger.info("[OpsCenter.Runtime] Found #{length(targets)} processes to suspend")

    # Phase 1: Suspend all target processes in parallel
    suspend_start = System.monotonic_time()

    suspended =
      targets
      |> Task.async_stream(
        fn {pid, mod} -> {pid, mod, safe_suspend(pid, suspend_timeout)} end,
        max_concurrency: concurrency,
        timeout: suspend_timeout + 5_000
      )
      |> Enum.flat_map(fn
        {:ok, {pid, mod, :ok}} ->
          [{pid, mod}]

        {:ok, {pid, mod, {:error, reason}}} ->
          Logger.warning("[OpsCenter.Runtime] Failed to suspend #{inspect(pid)} (#{inspect(mod)}): #{inspect(reason)}")

          []

        {:exit, reason} ->
          Logger.warning("[OpsCenter.Runtime] Suspend task exited: #{inspect(reason)}")
          []
      end)

    :telemetry.execute(
      [:ops_center_runtime, :suspend, :stop],
      %{duration: System.monotonic_time() - suspend_start, count: length(suspended)},
      %{}
    )

    # Phase 2: Purge and reload all changed modules
    reload_start = System.monotonic_time()

    Enum.each(changed_modules, fn mod ->
      :code.purge(mod)

      case :code.get_object_code(mod) do
        {^mod, binary, filename} ->
          :code.load_binary(mod, filename, binary)

        :error ->
          Logger.warning("[OpsCenter.Runtime] Could not reload #{inspect(mod)}")
      end
    end)

    :telemetry.execute(
      [:ops_center_runtime, :reload, :stop],
      %{duration: System.monotonic_time() - reload_start, count: length(changed_modules)},
      %{}
    )

    # Phase 3: Call code_change on suspended processes
    {upgraded, failed} =
      Enum.reduce(suspended, {0, 0}, fn {pid, mod}, {ok_count, fail_count} ->
        case safe_change_code(pid, mod) do
          :ok -> {ok_count + 1, fail_count}
          {:error, _} -> {ok_count, fail_count + 1}
        end
      end)

    # Phase 4: Resume all suspended processes (guaranteed, even if change_code failed)
    resume_start = System.monotonic_time()

    Enum.each(suspended, fn {pid, _mod} ->
      safe_resume(pid)
    end)

    :telemetry.execute(
      [:ops_center_runtime, :resume, :stop],
      %{duration: System.monotonic_time() - resume_start, count: length(suspended)},
      %{}
    )

    {:ok, %{suspended: length(suspended), upgraded: upgraded, failed: failed}}
  end

  # Find processes whose initial_call module is in the changed set.
  # Only targets proc_lib-managed processes (GenServer, GenStateMachine, etc.)
  defp find_target_processes(module_set) do
    for pid <- Process.list(),
        Process.alive?(pid),
        info = Process.info(pid, [:dictionary]),
        info != nil,
        dict = Keyword.get(info, :dictionary, []),
        {mod, _fun, _arity} <- [get_initial_call(dict)],
        mod != nil,
        MapSet.member?(module_set, mod) do
      {pid, mod}
    end
  end

  defp get_initial_call(dict) do
    case List.keyfind(dict, :"$initial_call", 0) do
      {:"$initial_call", {mod, fun, arity}} -> {mod, fun, arity}
      _ -> {nil, nil, nil}
    end
  end

  defp safe_suspend(pid, timeout) do
    :sys.suspend(pid, timeout)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp safe_change_code(pid, mod) do
    :sys.change_code(pid, mod, nil, [])
  catch
    :exit, reason ->
      Logger.warning("[OpsCenter.Runtime] change_code failed for #{inspect(pid)} (#{inspect(mod)}): #{inspect(reason)}")

      {:error, reason}
  end

  defp safe_resume(pid) do
    :sys.resume(pid)
  catch
    :exit, reason ->
      Logger.warning("[OpsCenter.Runtime] Failed to resume #{inspect(pid)}: #{inspect(reason)}")
  end

  # --- Marker File ---

  defp save_marker(tarball_path, marker_path) do
    File.mkdir_p!(Path.dirname(marker_path))
    File.cp!(tarball_path, marker_path)
    Logger.info("[OpsCenter.Runtime] Saved upgrade marker to #{marker_path}")
  end

  @doc """
  Removes the upgrade marker file. Called after a cold deploy to
  prevent stale hot upgrades from being reapplied on restart.
  """
  def clear_marker(opts \\ []) do
    marker_path = marker_path(opts)
    File.rm(marker_path)
  end

  defp release_lib(opts), do: config_value(opts, :release_lib, "/opt/app/lib")
  defp staging_dir(opts), do: config_value(opts, :staging_dir, @staging_dir)

  defp marker_path(opts) do
    Path.join(
      config_value(opts, :marker_dir, @marker_dir),
      config_value(opts, :marker_file, @marker_file)
    )
  end

  defp config_value(opts, key, default) do
    Keyword.get(opts, key) ||
      :ops_center_runtime
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(key)
      |> case do
        nil -> Application.get_env(:ops_center_runtime, key, default)
        value -> value
      end
  end

  # --- LiveView Reload ---

  defp broadcast_reload(opts) do
    pubsub = Keyword.get(opts, :pubsub)
    otp_app = Keyword.get(opts, :otp_app)

    if pubsub do
      topic = "ops_center_runtime:reload"

      Phoenix.PubSub.broadcast(pubsub, topic, %{
        event: :code_upgraded,
        otp_app: otp_app,
        timestamp: System.system_time(:millisecond)
      })

      Logger.info("[OpsCenter.Runtime] Broadcast LiveView reload on #{topic}")
    end
  end
end
