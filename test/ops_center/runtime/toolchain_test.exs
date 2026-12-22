defmodule OpsCenter.Runtime.ToolchainTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.Toolchain

  @moduletag :tmp_dir

  defp write_tv(dir, content) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, ".tool-versions"), content)
  end

  # Records every call; `results` maps {basename(exe), first_arg} to a result
  # (default {"", 0}). `on_install` simulates asdf creating the install dir.
  defp fake_runner(asdf_dir, results \\ %{}) do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    run = fn exe, args, opts ->
      Agent.update(agent, &[{Path.basename(exe), args, opts} | &1])

      case {Path.basename(exe), args} do
        {"asdf", ["install", tool, version]} = key ->
          result = Map.get(results, key, {"", 0})
          if elem(result, 1) == 0, do: File.mkdir_p!(Toolchain.install_dir(asdf_dir, tool, version))
          result

        key ->
          Map.get(results, key, {"", 0})
      end
    end

    {run, fn -> agent |> Agent.get(& &1) |> Enum.reverse() end}
  end

  describe "parse/1 and read_pins/2" do
    test "first version per line, comments and blank lines ignored" do
      assert Toolchain.parse("""
             # pinned
             erlang 28.5.0.7 28.5   # fallback ignored
             elixir 1.19.6-otp-28

             nodejs 22.23.2
             rust 1.97
             """) == %{
               "erlang" => "28.5.0.7",
               "elixir" => "1.19.6-otp-28",
               "nodejs" => "22.23.2",
               "rust" => "1.97"
             }
    end

    test "the project file wins over defaults; unmanaged tools are dropped", %{tmp_dir: tmp} do
      write_tv(tmp, "erlang 27.3\nrust 1.97\n")

      assert Toolchain.read_pins(tmp, %{"erlang" => "28.5.0.7", "elixir" => "1.19.6-otp-28"}) ==
               %{"erlang" => "27.3", "elixir" => "1.19.6-otp-28"}
    end

    test "found from a subdirectory up to :root", %{tmp_dir: tmp} do
      write_tv(tmp, "elixir 1.18.4-otp-27\n")
      sub = Path.join(tmp, "apps/web/assets")
      File.mkdir_p!(sub)

      assert Toolchain.read_pins(sub, %{}, root: tmp) == %{"elixir" => "1.18.4-otp-27"}
    end

    test "never above :root: a cache root's or $HOME's file is not the project's", %{tmp_dir: tmp} do
      write_tv(tmp, "erlang 1.0-not-ours\n")
      repo = Path.join(tmp, "repo")
      File.mkdir_p!(repo)

      assert Toolchain.read_pins(repo, %{"erlang" => "28.5.0.7"}) == %{"erlang" => "28.5.0.7"}

      assert Toolchain.read_pins(Path.join(repo, "lib"), %{"erlang" => "28.5.0.7"}, root: repo) ==
               %{"erlang" => "28.5.0.7"}
    end

    test "no file: the defaults", %{tmp_dir: tmp} do
      assert Toolchain.read_pins(Path.join(tmp, "nothing-here"), %{"erlang" => "28.5.0.7"}) ==
               %{"erlang" => "28.5.0.7"}
    end
  end

  describe "php (B-5158)" do
    test "php_package/1 maps a minor or patch pin to Alpine's phpNN" do
      assert Toolchain.php_package("8.3") == {:ok, "php83"}
      assert Toolchain.php_package("8.4.27") == {:ok, "php84"}
      assert Toolchain.php_package("8.2.35") == {:ok, "php82"}
      assert {:error, _} = Toolchain.php_package("8")
      assert {:error, _} = Toolchain.php_package("latest")
      assert {:error, _} = Toolchain.php_package("8.4;rm")
    end

    test "php is a managed tool: pinned, and in the env", %{tmp_dir: tmp} do
      write_tv(tmp, "php 8.3.36\nnodejs 22.23.5\n")
      assert Toolchain.read_pins(tmp) == %{"php" => "8.3.36", "nodejs" => "22.23.5"}

      assert {"ASDF_PHP_VERSION", "8.3"} in Toolchain.env(%{"php" => "8.3"})
    end

    test "installs phpNN when missing, stages php, makes the plugin, reshims", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      sys = Path.join(tmp, "usr/bin")
      File.mkdir_p!(sys)
      {:ok, agent} = Agent.start_link(fn -> [] end)

      run = fn exe, args, _opts ->
        Agent.update(agent, &[{Path.basename(exe), args} | &1])
        # apk "installs" the binary
        if Path.basename(exe) == "apk", do: File.write!(Path.join(sys, "php83"), "")
        {"", 0}
      end

      assert :ok =
               Toolchain.ensure_installed(%{"php" => "8.3.30"},
                 asdf_dir: asdf,
                 run: run,
                 system_bin_dir: sys,
                 log: fn _ -> :ok end
               )

      assert [{"apk", ["add", "--no-cache", "php83"]}, {"asdf", ["reshim", "php"]}] =
               agent |> Agent.get(& &1) |> Enum.reverse()

      php = Path.join([Toolchain.install_dir(asdf, "php", "8.3.30"), "bin", "php"])
      assert File.read_link!(php) == Path.join(sys, "php83")
      assert File.regular?(Path.join([asdf, "plugins", "php", "bin", "list-all"]))
      assert File.regular?(Path.join([asdf, "plugins", "php", "bin", "install"]))
    end

    test "no apk when the binary is already there", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      sys = Path.join(tmp, "usr/bin")
      File.mkdir_p!(sys)
      File.write!(Path.join(sys, "php84"), "")
      {run, calls} = fake_runner(asdf)

      assert :ok =
               Toolchain.ensure_installed(%{"php" => "8.4"},
                 asdf_dir: asdf,
                 run: run,
                 system_bin_dir: sys,
                 log: fn _ -> :ok end
               )

      assert [{"asdf", ["reshim", "php"], _}] = calls.()
    end

    test "a pin that is not a PHP version is an install error", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      {run, calls} = fake_runner(asdf)

      assert {:error, {"php", "latest", msg}} =
               Toolchain.ensure_installed(%{"php" => "latest"}, asdf_dir: asdf, run: run, log: fn _ -> :ok end)

      assert msg =~ "major.minor"
      assert calls.() == []
    end

    test "apk without the binary afterwards is an install error", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      sys = Path.join(tmp, "usr/bin")
      File.mkdir_p!(sys)
      run = fn _exe, _args, _opts -> {"ERROR: unable to select packages: php79", 1} end

      assert {:error, {"php", "7.9", msg}} =
               Toolchain.ensure_installed(%{"php" => "7.9"},
                 asdf_dir: asdf,
                 run: run,
                 system_bin_dir: sys,
                 log: fn _ -> :ok end
               )

      assert msg =~ "php79"
      refute File.exists?(Toolchain.install_dir(asdf, "php", "7.9"))
    end
  end

  describe "env/2 and mix_home/2" do
    test "pins every tool via ASDF_<TOOL>_VERSION, so the cwd does not matter" do
      assert Toolchain.env(%{"erlang" => "27.3", "elixir" => "1.18.4-otp-27", "nodejs" => "22"}) == [
               {"ASDF_ERLANG_VERSION", "27.3"},
               {"ASDF_ELIXIR_VERSION", "1.18.4-otp-27"},
               {"ASDF_NODEJS_VERSION", "22"}
             ]
    end

    test "MIX_HOME is per Elixir, so Hex/rebar archives match the Elixir running them" do
      a = Toolchain.env(%{"elixir" => "1.18.4-otp-27"}, mix_home_base: "/build/.mix")
      b = Toolchain.env(%{"elixir" => "1.19.6-otp-28"}, mix_home_base: "/build/.mix")

      assert {"MIX_HOME", "/build/.mix/per-elixir/1.18.4-otp-27"} in a
      assert {"MIX_HOME", "/build/.mix/per-elixir/1.19.6-otp-28"} in b
      assert Toolchain.mix_home("/build/.mix", %{}) == "/build/.mix"
    end
  end

  describe "ensure_installed/2" do
    test "installs only the missing pins, Erlang first, with the musl build flags", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      File.mkdir_p!(Toolchain.install_dir(asdf, "elixir", "1.19.6-otp-28"))
      {run, calls} = fake_runner(asdf)

      assert :ok =
               Toolchain.ensure_installed(%{"erlang" => "27.3", "elixir" => "1.19.6-otp-28"},
                 asdf_dir: asdf,
                 run: run,
                 log: fn _ -> :ok end
               )

      assert [{"asdf", ["plugin", "add", "erlang"], _}, {"asdf", ["install", "erlang", "27.3"], opts}] = calls.()
      assert {"KERL_CONFIGURE_OPTIONS", kerl} = List.keyfind(opts[:env], "KERL_CONFIGURE_OPTIONS", 0)
      assert kerl =~ "--without-javac"
      assert {"ASDF_DIR", ^asdf} = List.keyfind(opts[:env], "ASDF_DIR", 0)
    end

    test "nothing missing: no commands at all", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      File.mkdir_p!(Toolchain.install_dir(asdf, "erlang", "28.5.0.7"))
      {run, calls} = fake_runner(asdf)

      assert :ok = Toolchain.ensure_installed(%{"erlang" => "28.5.0.7"}, asdf_dir: asdf, run: run)
      assert calls.() == []
    end

    test "a failed install stops and names the tool, version and output", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      {run, _} = fake_runner(asdf, %{{"asdf", ["install", "erlang", "26.0"]} => {"configure: error", 1}})

      assert {:error, {"erlang", "26.0", "configure: error"}} =
               Toolchain.ensure_installed(%{"erlang" => "26.0", "elixir" => "1.17.3-otp-26"},
                 asdf_dir: asdf,
                 run: run,
                 log: fn _ -> :ok end
               )

      refute File.dir?(Toolchain.install_dir(asdf, "elixir", "1.17.3-otp-26"))
    end

    test "exit 0 without the install dir is still a failure", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")

      run = fn _exe, _args, _opts -> {"pretended", 0} end

      assert {:error, {"elixir", "1.18.0", "pretended"}} =
               Toolchain.ensure_installed(%{"elixir" => "1.18.0"}, asdf_dir: asdf, run: run, log: fn _ -> :ok end)
    end

    test "Node is staged as symlinks to the system musl node, not downloaded", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      sys = Path.join(tmp, "usr/bin")
      File.mkdir_p!(sys)
      for n <- ~w(node npm), do: File.write!(Path.join(sys, n), "#!/bin/sh\n")
      {run, calls} = fake_runner(asdf)

      assert :ok =
               Toolchain.ensure_installed(%{"nodejs" => "24.1.0"},
                 asdf_dir: asdf,
                 run: run,
                 system_node: Path.join(sys, "node"),
                 log: fn _ -> :ok end
               )

      bin = Path.join(Toolchain.install_dir(asdf, "nodejs", "24.1.0"), "bin")
      assert File.read_link!(Path.join(bin, "node")) == Path.join(sys, "node")
      assert File.read_link!(Path.join(bin, "npm")) == Path.join(sys, "npm")
      refute File.exists?(Path.join(bin, "npx"))
      assert [{"asdf", ["reshim", "nodejs"], _}] = calls.()

      # B-5158: asdf only shims a tool that has a plugin; without one the
      # reshim above failed and no node shim existed.
      assert File.regular?(Path.join([asdf, "plugins", "nodejs", "bin", "list-all"]))
    end

    test "an existing nodejs plugin is left alone", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      plugin_bin = Path.join([asdf, "plugins", "nodejs", "bin"])
      File.mkdir_p!(plugin_bin)
      File.write!(Path.join(plugin_bin, "install"), "upstream")
      sys = Path.join(tmp, "usr/bin")
      File.mkdir_p!(sys)
      File.write!(Path.join(sys, "node"), "")
      {run, _calls} = fake_runner(asdf)

      assert :ok =
               Toolchain.ensure_installed(%{"nodejs" => "22.23.5"},
                 asdf_dir: asdf,
                 run: run,
                 system_node: Path.join(sys, "node"),
                 log: fn _ -> :ok end
               )

      assert File.read!(Path.join(plugin_bin, "install")) == "upstream"
      refute File.exists?(Path.join(plugin_bin, "list-all"))
    end

    test "concurrent callers install a version once", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      run = fn _exe, args, _opts ->
        case args do
          ["install", tool, version] ->
            Agent.update(counter, &(&1 + 1))
            Process.sleep(50)
            File.mkdir_p!(Toolchain.install_dir(asdf, tool, version))
            {"", 0}

          _ ->
            {"", 0}
        end
      end

      1..5
      |> Enum.map(fn _ ->
        Task.async(fn ->
          Toolchain.ensure_installed(%{"erlang" => "27.3"}, asdf_dir: asdf, run: run, log: fn _ -> :ok end)
        end)
      end)
      |> Enum.each(&assert(Task.await(&1) == :ok))

      assert Agent.get(counter, & &1) == 1
    end
  end

  describe "ensure_asdf/1" do
    test "present: nothing runs", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      File.mkdir_p!(Path.join(asdf, "bin"))
      File.write!(Path.join(asdf, "bin/asdf"), "")

      assert :ok = Toolchain.ensure_asdf(asdf_dir: asdf, run: fn _, _, _ -> flunk("must not run") end)
    end

    test "absent: clones the pinned release and copies it into an existing empty dir", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      File.mkdir_p!(asdf)

      run = fn git, ["clone", "--depth", "1", "--branch", "v0.15.0", _url, stage], _opts ->
        assert git == "/fake/git"
        File.mkdir_p!(Path.join(stage, "bin"))
        File.write!(Path.join(stage, "bin/asdf"), "#!/bin/sh\n")
        {"", 0}
      end

      assert :ok = Toolchain.ensure_asdf(asdf_dir: asdf, run: run, git: "/fake/git", log: fn _ -> :ok end)
      assert File.exists?(Path.join(asdf, "bin/asdf"))
    end

    test "a failed clone is an error, not a half-installed dir", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      run = fn _, _, _ -> {"could not resolve host", 128} end

      assert {:error, "could not resolve host"} =
               Toolchain.ensure_asdf(asdf_dir: asdf, run: run, git: "/fake/git", log: fn _ -> :ok end)

      refute File.exists?(Path.join(asdf, "bin/asdf"))
    end
  end

  describe "ensure_mix_archives/2" do
    test "hex then rebar, --if-missing, in the pinned Elixir's MIX_HOME", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      {run, calls} = fake_runner(asdf)

      assert :ok =
               Toolchain.ensure_mix_archives(%{"erlang" => "27.3", "elixir" => "1.18.4-otp-27"},
                 asdf_dir: asdf,
                 mix_home_base: "/build/.mix",
                 env: [{"PATH", "/usr/bin"}],
                 run: run
               )

      assert [{"mix", ["local.hex", "--force", "--if-missing"], opts}, {"mix", ["local.rebar" | _], _}] = calls.()
      env = Map.new(opts[:env])
      assert env["MIX_HOME"] == "/build/.mix/per-elixir/1.18.4-otp-27"
      assert env["ASDF_ERLANG_VERSION"] == "27.3"
      assert env["PATH"] == "/usr/bin"
    end

    test "a failing task is reported", %{tmp_dir: tmp} do
      asdf = Path.join(tmp, "asdf")
      {run, _} = fake_runner(asdf, %{{"mix", ["local.hex", "--force", "--if-missing"]} => {"no network", 1}})

      assert {:error, {"local.hex", "no network"}} =
               Toolchain.ensure_mix_archives(%{"elixir" => "1.19.6-otp-28"},
                 asdf_dir: asdf,
                 mix_home_base: "/m",
                 run: run
               )
    end
  end

  test "merge_env/2: overrides replace, base order kept" do
    assert Toolchain.merge_env([{"A", "1"}, {"B", "2"}], [{"B", "3"}, {"C", nil}]) ==
             [{"A", "1"}, {"B", "3"}, {"C", nil}]
  end
end
