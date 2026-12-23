defmodule OpsCenter.Runtime.Toolchain do
  @moduledoc """
  Per-project asdf toolchains for tools that run `mix`/`npm` for MANY target
  repos (a build agent, a coding agent), and each repo pins its own Erlang/Elixir/Node in `.tool-versions`.

  Three rules make every pin work, whatever the command's working directory:

    1. **Resolve from the project, not the cwd.** `env/2` sets
       `ASDF_<TOOL>_VERSION` from the project's pins, so an asdf shim resolves
       the project's version even when a command runs outside the repo (the
       build cache root, `/tmp`). Without it, asdf falls back to a global
       `~/.tool-versions` — which on a fleet VM lives on the throwaway rootfs and
       is gone after every swap (build_agent, 2026-10-13: `No version is set for
       command escript`, exit 126).
    2. **Install what is pinned, before running.** `ensure_installed/2` installs
       any pinned version that is missing: Erlang compiled from source against
       musl (the runtime VMs are Alpine), Elixir via asdf, and Node staged as a
       version dir of symlinks to the system musl `node` (asdf's nodejs plugin
       downloads glibc binaries that do not run on Alpine). PHP is Alpine's
       `phpNN` package for the pinned minor version, staged the same way
       (B-5158). For both, a minimal local plugin (`plugins/<tool>`: lists
       the staged versions, refuses to install) is written when none exists,
       so `asdf reshim` makes real shims. A consequence: `asdf plugin add
       nodejs` then reports the plugin as already added; remove
       `plugins/nodejs` first to use the upstream plugin instead.
    3. **One `MIX_HOME` per Elixir.** Hex and rebar archives are built for the
       Elixir that installed them; `env/2` points `MIX_HOME` at a per-Elixir
       directory and `ensure_mix_archives/2` installs Hex/rebar there
       (`--if-missing`, so a warm cache is a no-op).

  Everything takes an `:asdf_dir` and an injectable `:run` so it is testable
  off the VM; nothing here reads application env.
  """

  require Logger

  # The tools these VMs manage through asdf, in install order (Erlang first:
  # Elixir needs an OTP to run its `mix local.*` steps).
  @tools ~w(erlang elixir nodejs php)

  # Musl-friendly, headless Erlang build — the flags both bootstrap scripts used.
  @kerl_configure_options "--without-javac --without-odbc --without-wx --without-debugger " <>
                            "--without-observer --without-et --disable-hipe"

  @typedoc ~s(Tool name => version, e.g. %{"erlang" => "28.5.0.7", "elixir" => "1.19.6-otp-28"}.)
  @type pins :: %{optional(String.t()) => String.t()}

  @typedoc "Runs `cmd args` and returns `{output, exit_status}` (System.cmd's shape)."
  @type runner :: (String.t(), [String.t()], keyword() -> {String.t(), non_neg_integer()})

  @doc "The tools resolved from `.tool-versions` and managed here."
  @spec tools() :: [String.t()]
  def tools, do: @tools

  @doc """
  The project's pins: the nearest `.tool-versions` at or above `dir`, restricted
  to `tools/0`, over `defaults` (the file wins).

  The upward search stops at `:root` (default: `dir` itself). asdf's own lookup
  walks to `/` and then `$HOME`, which on a build host reaches files that are
  not the project's (a cache root's or the developer's `~/.tool-versions`);
  pass the repo root so a subdirectory still finds the repo's file.

  With `package_files: true` (B-18), a tool `.tool-versions` does not pin is
  read from the project's package files in `dir`, see `package_pins/1`.
  Order: `.tool-versions`, then package files, then `defaults`.
  """
  @spec read_pins(Path.t(), pins(), keyword()) :: pins()
  def read_pins(dir, defaults \\ %{}, opts \\ []) do
    dir = Path.expand(dir)
    root = opts |> Keyword.get(:root, dir) |> Path.expand()

    file_pins =
      case find_tool_versions(dir, root) do
        nil -> %{}
        path -> path |> File.read!() |> parse()
      end

    package_pins = if Keyword.get(opts, :package_files, false), do: package_pins(dir), else: %{}

    defaults
    |> Map.take(@tools)
    |> Map.merge(package_pins)
    |> Map.merge(Map.take(file_pins, @tools))
  end

  @doc """
  Versions a Node or PHP project states in its package files (B-18):

    * Node: `.nvmrc`, then `.node-version`, then `package.json` `engines.node`;
    * PHP: `composer.json` `require.php`, as `major.minor`.

  Only a constraint that names ONE version line counts: Node `22`, `22.x`,
  `v22.11.0`; PHP `8.3`, `8.3.*`, `8.3.36`, `~8.3.0`. A range (`^8.2`,
  `>=20`, `^8.2|^8.3`, `~8.3`) gives nothing, so the default applies. The
  default is what the build ships, so a range must not quietly move a
  project to the oldest version it allows. A pin only ever holds digits and
  dots.
  """
  @spec package_pins(Path.t()) :: pins()
  def package_pins(dir) do
    %{"nodejs" => node_pin(dir), "php" => php_pin(dir)}
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp node_pin(dir) do
    Enum.find_value([".nvmrc", ".node-version"], fn name ->
      case File.read(Path.join(dir, name)) do
        {:ok, content} -> node_line(content)
        _ -> nil
      end
    end) || dir |> json_at("package.json", ["engines", "node"]) |> node_line()
  end

  defp php_pin(dir), do: dir |> json_at("composer.json", ["require", "php"]) |> php_line()

  # `22`, `v22.11.0`, `22.x`, `22.*`: the digits up to the first wildcard.
  defp node_line(constraint) when is_binary(constraint) do
    case Regex.run(~r/\A\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?\s*\z/, constraint, capture: :all_but_first) do
      nil -> nil
      parts -> parts |> Enum.take_while(&(&1 =~ ~r/\A\d+\z/)) |> Enum.join(".")
    end
  end

  defp node_line(_), do: nil

  # `8.3`, `8.3.36`, `8.3.*`, `8.3.x`, `~8.3.0` -> `8.3`.
  defp php_line(constraint) when is_binary(constraint) do
    case Regex.run(~r/\A\s*(?:(\d+)\.(\d+)(?:\.(?:\d+|\*|x))?|~(\d+)\.(\d+)\.\d+)\s*\z/, constraint) do
      [_, major, minor] -> "#{major}.#{minor}"
      [_, major, minor, _] -> "#{major}.#{minor}"
      [_, "", "", major, minor] -> "#{major}.#{minor}"
      _ -> nil
    end
  end

  defp php_line(_), do: nil

  defp json_at(dir, file, path) do
    with {:ok, json} <- File.read(Path.join(dir, file)),
         {:ok, %{} = data} <- Jason.decode(json) do
      get_in(data, path)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Parse `.tool-versions` content: `tool version [fallback...]` per line, `#`
  comments ignored. The FIRST version on a line is the pin.
  """
  @spec parse(String.t()) :: pins()
  def parse(content) do
    for line <- String.split(content, "\n"),
        line = line |> String.replace(~r/#.*$/, "") |> String.trim(),
        [tool, version | _] <- [String.split(line, ~r/\s+/, trim: true)],
        into: %{},
        do: {tool, version}
  end

  defp find_tool_versions(dir, root) do
    candidate = Path.join(dir, ".tool-versions")
    parent = Path.dirname(dir)

    cond do
      File.regular?(candidate) -> candidate
      dir == root or parent == dir or not String.starts_with?(dir, root) -> nil
      true -> find_tool_versions(parent, root)
    end
  end

  @doc """
  Environment pinning a command to `pins`: `ASDF_<TOOL>_VERSION` per pin, plus
  `MIX_HOME` per Elixir when `:mix_home_base` is given (see `mix_home/2`).
  """
  @spec env(pins(), keyword()) :: [{String.t(), String.t()}]
  def env(pins, opts \\ []) do
    versions =
      for tool <- @tools, version = pins[tool], do: {"ASDF_#{String.upcase(tool)}_VERSION", version}

    case Keyword.get(opts, :mix_home_base) do
      nil -> versions
      base -> versions ++ [{"MIX_HOME", mix_home(base, pins)}]
    end
  end

  @doc """
  The `MIX_HOME` for the pinned Elixir: `<base>/per-elixir/<version>`, or `base`
  itself when nothing pins Elixir.
  """
  @spec mix_home(Path.t(), pins()) :: Path.t()
  def mix_home(base, %{"elixir" => version}), do: Path.join([base, "per-elixir", version])
  def mix_home(base, _pins), do: base

  @asdf_release "v0.15.0"

  @doc """
  Install asdf itself into `:asdf_dir` if `bin/asdf` is absent: a shallow clone
  of `:asdf_version` (default `#{@asdf_release}`, what the fleet VMs run). This
  is what lets a FRESH cache bootstrap with no script baked into the image —
  build_agent's previous bootstrap looked for `setup-toolchain.sh` in the
  rootfs, where it did not exist, so a fresh sidecar could never self-heal
  (2026-08-21, 2026-10-13).

  `asdf_dir` may already exist empty (a bind/symlink onto the sidecar), and
  `git clone` refuses a non-empty target, so it clones to a temp dir and copies
  the contents in. Options: `:asdf_dir` (required), `:asdf_version`, `:run`,
  `:env`, `:git` (default: `git` on the BEAM's PATH, else `/usr/bin/git`).
  """
  @spec ensure_asdf(keyword()) :: :ok | {:error, String.t()}
  def ensure_asdf(opts) do
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)

    if File.exists?(asdf(asdf_dir)) do
      :ok
    else
      :global.trans({{__MODULE__, asdf_dir}, self()}, fn -> clone_asdf(opts) end, [node()])
    end
  end

  defp clone_asdf(opts) do
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)

    if File.exists?(asdf(asdf_dir)) do
      :ok
    else
      log(opts, "==> Installing asdf #{Keyword.get(opts, :asdf_version, @asdf_release)} into #{asdf_dir}...")
      stage = Path.join(System.tmp_dir!(), "asdf-stage-#{System.unique_integer([:positive])}")
      git = Keyword.get(opts, :git) || System.find_executable("git") || "/usr/bin/git"

      args = [
        "clone",
        "--depth",
        "1",
        "--branch",
        Keyword.get(opts, :asdf_version, @asdf_release),
        "https://github.com/asdf-vm/asdf.git",
        stage
      ]

      try do
        case run(Keyword.put(opts, :cd, System.tmp_dir!()), git, args) do
          {_, 0} ->
            File.mkdir_p!(asdf_dir)
            File.cp_r!(stage, asdf_dir)
            if File.exists?(asdf(asdf_dir)), do: :ok, else: {:error, "asdf clone has no bin/asdf"}

          {output, _} ->
            {:error, output}
        end
      after
        File.rm_rf(stage)
      end
    end
  end

  @doc """
  Everything a project's pins need, in order: asdf itself (`ensure_asdf/1`),
  every missing pin (`ensure_installed/2`), then Hex and rebar for the pinned
  Elixir (`ensure_mix_archives/2`, only with an Elixir pin and
  `:mix_home_base`). The one call every consumer makes (B-18): a fresh disk
  has no asdf, and a consumer that skipped `ensure_asdf/1` failed every
  install with `bin/asdf: :enoent`.

  Takes the options of all three. Returns `:ok` or the first error:
  `{:error, {"asdf", asdf_version, output}}`, an `ensure_installed/2` error,
  or an `ensure_mix_archives/2` error.
  """
  @spec ensure(pins(), keyword()) ::
          :ok | {:error, {String.t(), String.t(), String.t()}} | {:error, {String.t(), String.t()}}
  def ensure(pins, opts) do
    with :ok <- asdf_step(opts),
         :ok <- ensure_installed(pins, opts) do
      if Map.has_key?(pins, "elixir") and Keyword.has_key?(opts, :mix_home_base),
        do: ensure_mix_archives(pins, opts),
        else: :ok
    end
  end

  defp asdf_step(opts) do
    case ensure_asdf(opts) do
      :ok -> :ok
      {:error, output} -> {:error, {"asdf", Keyword.get(opts, :asdf_version, @asdf_release), output}}
    end
  end

  @doc "Pinned `{tool, version}`s not installed under `asdf_dir`, in install order."
  @spec missing(pins(), Path.t()) :: [{String.t(), String.t()}]
  def missing(pins, asdf_dir) do
    for tool <- @tools,
        version = pins[tool],
        not File.dir?(install_dir(asdf_dir, tool, version)),
        do: {tool, version}
  end

  @doc "Where asdf keeps `tool` `version`."
  @spec install_dir(Path.t(), String.t(), String.t()) :: Path.t()
  def install_dir(asdf_dir, tool, version), do: Path.join([asdf_dir, "installs", tool, version])

  @doc """
  Install every missing pin. Serialised per `asdf_dir` (two jobs pinning the
  same new Erlang must not both compile it into the same dir).

  Options: `:asdf_dir` (required), `:env` (base environment for the child,
  e.g. a PATH), `:run` (a `t:runner/0`, default `System.cmd/3`), `:system_node`
  (default `/usr/bin/node`), `:log` (a 1-arity fun for progress lines).

  Returns `:ok` or `{:error, {tool, version, output}}`. A first-time Erlang is a
  from-source compile: minutes, not seconds.
  """
  @spec ensure_installed(pins(), keyword()) :: :ok | {:error, {String.t(), String.t(), String.t()}}
  def ensure_installed(pins, opts) do
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)

    case missing(pins, asdf_dir) do
      [] ->
        :ok

      _ ->
        :global.trans({{__MODULE__, asdf_dir}, self()}, fn -> install_missing(pins, opts) end, [node()])
    end
  end

  defp install_missing(pins, opts) do
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)

    # Re-read under the lock: whoever held it may have installed ours.
    pins
    |> missing(asdf_dir)
    |> Enum.reduce_while(:ok, fn {tool, version}, :ok ->
      log(opts, "==> Installing #{tool} #{version} (pinned by .tool-versions)...")

      case install(tool, version, opts) do
        :ok -> {:cont, :ok}
        {:error, output} -> {:halt, {:error, {tool, version, output}}}
      end
    end)
  end

  # Node: asdf's nodejs plugin downloads glibc builds that cannot run on Alpine.
  # Stage the version dir as symlinks to the system (musl) node/npm/npx, so the
  # shim resolves and the pin "is installed". Every staged version runs the same
  # system node; the pin selects nothing real, it only stops asdf refusing.
  defp install("nodejs", version, opts) do
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)
    node = Keyword.get(opts, :system_node, "/usr/bin/node")
    bin = Path.join(install_dir(asdf_dir, "nodejs", version), "bin")
    File.mkdir_p!(bin)

    for name <- ~w(node npm npx),
        source = Path.join(Path.dirname(node), name),
        File.exists?(source) do
      link = Path.join(bin, name)
      _ = File.rm(link)
      File.ln_s!(source, link)
    end

    ensure_local_plugin(asdf_dir, "nodejs")
    _ = run(opts, asdf(asdf_dir), ["reshim", "nodejs"])
    :ok
  end

  # PHP (B-5158): Alpine ships php82/php83/php84 side by side; the pin's
  # major.minor picks the package, Alpine decides the patch level. The asdf-php
  # plugin would compile PHP and every extension from source instead.
  defp install("php", version, opts) do
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)
    sys = Keyword.get(opts, :system_bin_dir, "/usr/bin")

    with {:ok, package} <- php_package(version),
         binary = Path.join(sys, package),
         :ok <- ensure_system_php(binary, package, opts) do
      bin = Path.join(install_dir(asdf_dir, "php", version), "bin")
      File.mkdir_p!(bin)
      link = Path.join(bin, "php")
      _ = File.rm(link)
      File.ln_s!(binary, link)

      if version =~ ~r/\A\d\.\d\.\d+\z/,
        do: log(opts, "==> php #{version}: #{package} from Alpine; Alpine sets the patch level")

      ensure_local_plugin(asdf_dir, "php")
      _ = run(opts, asdf(asdf_dir), ["reshim", "php"])
      :ok
    end
  end

  defp install(tool, version, opts) do
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)
    asdf = asdf(asdf_dir)

    # Idempotent: "already added" is a non-zero exit we ignore.
    _ = run(opts, asdf, ["plugin", "add", tool])

    extra = if tool == "erlang", do: [{"KERL_CONFIGURE_OPTIONS", @kerl_configure_options}], else: []

    case run(opts, asdf, ["install", tool, version], extra) do
      {output, 0} ->
        if File.dir?(install_dir(asdf_dir, tool, version)), do: :ok, else: {:error, output}

      {output, _} ->
        {:error, output}
    end
  end

  @doc """
  Alpine's package for a PHP pin: `"8.3"` or `"8.3.36"` -> `{:ok, "php83"}`.
  Anything that is not `<major>.<minor>[.<patch>]` is refused, so a pin never
  reaches apk as anything but a package name.
  """
  @spec php_package(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def php_package(version) when is_binary(version) do
    case Regex.run(~r/\A(\d)\.(\d)(?:\.\d+)?\z/, version) do
      [_, major, minor] -> {:ok, "php#{major}#{minor}"}
      _ -> {:error, "php #{inspect(version)}: pin a major.minor version, e.g. 8.4 or 8.4.27"}
    end
  end

  # `system_packages: :require` (B-18): the caller cannot run apk (the coding
  # agent runs unprivileged), so a missing binary is an image problem to name,
  # not an install to attempt.
  defp ensure_system_php(binary, package, opts) do
    cond do
      File.exists?(binary) ->
        :ok

      Keyword.get(opts, :system_packages, :install) == :require ->
        {:error,
         "#{binary} is missing and this service does not install system packages: " <>
           "add #{package} (and the extensions the project needs) to the image's packages file"}

      true ->
        apk_add_php(binary, package, opts)
    end
  end

  defp apk_add_php(binary, package, opts) do
    log(opts, "==> Installing #{package} (Alpine) for the PHP pin...")

    {output, status} = run(opts, Keyword.get(opts, :apk, "apk"), ["add", "--no-cache", package])

    cond do
      File.exists?(binary) -> :ok
      status == 0 -> {:error, "#{package} installed but #{binary} is missing: #{output}"}
      true -> {:error, "apk add #{package} failed: #{output}"}
    end
  end

  @doc """
  asdf only makes shims for a tool that has a plugin. Tools staged here (Node,
  PHP) have no upstream plugin installed, so write a minimal one when
  `plugins/<tool>` does not exist: `bin/list-all` lists the staged versions
  and `bin/install` refuses (this module installs). An existing plugin, such
  as the upstream nodejs one, is left alone.
  """
  @spec ensure_local_plugin(Path.t(), String.t()) :: :ok
  def ensure_local_plugin(asdf_dir, tool) do
    plugin = Path.join([asdf_dir, "plugins", tool])

    if !File.exists?(plugin) do
      bin = Path.join(plugin, "bin")
      File.mkdir_p!(bin)

      write_script(Path.join(bin, "list-all"), """
      #!/bin/sh
      # Written by OpsCenter.Runtime.Toolchain: #{tool} versions are staged, not downloaded.
      ls "${ASDF_DATA_DIR:-$HOME/.asdf}/installs/#{tool}" 2>/dev/null | tr '\\n' ' '
      """)

      write_script(Path.join(bin, "install"), """
      #!/bin/sh
      echo "#{tool} is installed by OpsCenter.Runtime.Toolchain (.tool-versions pin), not by asdf" >&2
      exit 1
      """)
    end

    :ok
  end

  defp write_script(path, content) do
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  @doc """
  Install Hex and rebar into the pinned Elixir's `MIX_HOME` if absent.

  Options: `:asdf_dir`, `:mix_home_base` (both required), `:env`, `:run`, `:cd`.
  Returns `:ok` or `{:error, {task, output}}`.
  """
  @spec ensure_mix_archives(pins(), keyword()) :: :ok | {:error, {String.t(), String.t()}}
  def ensure_mix_archives(pins, opts) do
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)
    mix = Path.join([asdf_dir, "shims", "mix"])
    pin_env = env(pins, mix_home_base: Keyword.fetch!(opts, :mix_home_base))

    Enum.reduce_while(["local.hex", "local.rebar"], :ok, fn task, :ok ->
      case run(opts, mix, [task, "--force", "--if-missing"], pin_env) do
        {_, 0} -> {:cont, :ok}
        {output, _} -> {:halt, {:error, {task, output}}}
      end
    end)
  end

  defp asdf(asdf_dir), do: Path.join([asdf_dir, "bin", "asdf"])

  # Child env = caller's base env, then ASDF_DIR, then call-specific vars (later
  # wins). The executable is always an absolute path: System.cmd resolves bare
  # names against the BEAM's own PATH, not the env it is given.
  defp run(opts, exe, args, extra \\ []) do
    runner = Keyword.get(opts, :run, &System.cmd/3)
    asdf_dir = Keyword.fetch!(opts, :asdf_dir)

    env =
      opts
      |> Keyword.get(:env, [])
      |> merge_env([{"ASDF_DIR", asdf_dir} | extra])

    runner.(exe, args, cd: Keyword.get(opts, :cd, asdf_dir), env: env, stderr_to_stdout: true)
  rescue
    e in ErlangError -> {"#{exe} could not be executed: #{Exception.message(e)}", 127}
  end

  @doc "Merge two env lists; a key in `overrides` replaces the same key in `base`."
  @spec merge_env([{String.t(), String.t() | nil}], [{String.t(), String.t() | nil}]) ::
          [{String.t(), String.t() | nil}]
  def merge_env(base, overrides) do
    keys = MapSet.new(overrides, &elem(&1, 0))
    Enum.reject(base, fn {k, _} -> MapSet.member?(keys, k) end) ++ overrides
  end

  defp log(opts, line) do
    case Keyword.get(opts, :log) do
      nil -> Logger.info(line)
      fun -> fun.(line)
    end
  end
end
