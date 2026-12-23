defmodule OpsCenter.Runtime.Toolchain.EnsureTest do
  # B-18: one entry point for every consumer, so none can skip a step.
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.Toolchain

  @moduletag :tmp_dir

  # Records {basename, args}; `clone` makes bin/asdf, `asdf install` makes the
  # install dir, `results` overrides by {basename, first two args}.
  defp runner(asdf_dir, results \\ %{}) do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    run = fn exe, args, _opts ->
      name = Path.basename(exe)
      Agent.update(agent, &[{name, args} | &1])

      case Map.get(results, {name, Enum.take(args, 2)}) do
        nil ->
          case {name, args} do
            {"git", ["clone" | rest]} ->
              stage = List.last(rest)
              File.mkdir_p!(Path.join(stage, "bin"))
              File.write!(Path.join(stage, "bin/asdf"), "#!/bin/sh\n")

            {"asdf", ["install", tool, version]} ->
              File.mkdir_p!(Toolchain.install_dir(asdf_dir, tool, version))

            _ ->
              :ok
          end

          {"", 0}

        result ->
          result
      end
    end

    {run, fn -> agent |> Agent.get(& &1) |> Enum.reverse() end}
  end

  defp opts(asdf, run, extra \\ []), do: [asdf_dir: asdf, run: run, git: "/fake/git", log: fn _ -> :ok end] ++ extra

  test "a fresh dir: asdf first, then the pins, then Hex and rebar", %{tmp_dir: tmp} do
    asdf = Path.join(tmp, "asdf")
    {run, calls} = runner(asdf)
    pins = %{"erlang" => "29.1.2", "elixir" => "1.20.5-otp-29"}

    assert :ok = Toolchain.ensure(pins, opts(asdf, run, mix_home_base: Path.join(tmp, "mix")))

    assert [
             {"git", ["clone" | _]},
             {"asdf", ["plugin", "add", "erlang"]},
             {"asdf", ["install", "erlang", "29.1.2"]},
             {"asdf", ["plugin", "add", "elixir"]},
             {"asdf", ["install", "elixir", "1.20.5-otp-29"]},
             {"mix", ["local.hex" | _]},
             {"mix", ["local.rebar" | _]}
           ] = calls.()
  end

  test "no Hex or rebar without an Elixir pin", %{tmp_dir: tmp} do
    asdf = Path.join(tmp, "asdf")
    {run, calls} = runner(asdf)

    assert :ok = Toolchain.ensure(%{"erlang" => "29.1.2"}, opts(asdf, run, mix_home_base: "/m"))
    refute Enum.any?(calls.(), fn {name, _} -> name == "mix" end)
  end

  test "no Hex or rebar without :mix_home_base", %{tmp_dir: tmp} do
    asdf = Path.join(tmp, "asdf")
    {run, calls} = runner(asdf)

    assert :ok = Toolchain.ensure(%{"elixir" => "1.20.5-otp-29"}, opts(asdf, run))
    refute Enum.any?(calls.(), fn {name, _} -> name == "mix" end)
  end

  test "a failed asdf clone stops before any install", %{tmp_dir: tmp} do
    asdf = Path.join(tmp, "asdf")
    {run, calls} = runner(asdf, %{{"git", ["clone", "--depth"]} => {"could not resolve host", 128}})

    assert {:error, {"asdf", "v0.15.0", "could not resolve host"}} =
             Toolchain.ensure(%{"erlang" => "29.1.2"}, opts(asdf, run))

    assert [{"git", _}] = calls.()
  end

  test "a failed install stops before Hex and rebar", %{tmp_dir: tmp} do
    asdf = Path.join(tmp, "asdf")
    {run, calls} = runner(asdf, %{{"asdf", ["install", "elixir"]} => {"no such version", 1}})

    assert {:error, {"elixir", "9.9", "no such version"}} =
             Toolchain.ensure(%{"elixir" => "9.9"}, opts(asdf, run, mix_home_base: "/m"))

    refute Enum.any?(calls.(), fn {name, _} -> name == "mix" end)
  end

  test "a failed Hex install is reported", %{tmp_dir: tmp} do
    asdf = Path.join(tmp, "asdf")
    {run, _} = runner(asdf, %{{"mix", ["local.hex", "--force"]} => {"no network", 1}})

    assert {:error, {"local.hex", "no network"}} =
             Toolchain.ensure(%{"elixir" => "1.20.5-otp-29"}, opts(asdf, run, mix_home_base: "/m"))
  end

  test "PHP with system_packages: :require and no binary names the package, runs no apk",
       %{tmp_dir: tmp} do
    asdf = Path.join(tmp, "asdf")
    File.mkdir_p!(Path.join(asdf, "bin"))
    File.write!(Path.join(asdf, "bin/asdf"), "")
    sys = Path.join(tmp, "usr/bin")
    File.mkdir_p!(sys)
    {run, calls} = runner(asdf)

    assert {:error, {"php", "8.3", msg}} =
             Toolchain.ensure(
               %{"php" => "8.3"},
               opts(asdf, run, system_bin_dir: sys, system_packages: :require)
             )

    assert msg =~ "php83"
    assert msg =~ "image"
    refute Enum.any?(calls.(), fn {name, _} -> name == "apk" end)
    refute File.exists?(Toolchain.install_dir(asdf, "php", "8.3"))
  end

  test "PHP with system_packages: :require and the binary present stages it", %{tmp_dir: tmp} do
    asdf = Path.join(tmp, "asdf")
    File.mkdir_p!(Path.join(asdf, "bin"))
    File.write!(Path.join(asdf, "bin/asdf"), "")
    sys = Path.join(tmp, "usr/bin")
    File.mkdir_p!(sys)
    File.write!(Path.join(sys, "php84"), "")
    {run, _} = runner(asdf)

    assert :ok =
             Toolchain.ensure(
               %{"php" => "8.4"},
               opts(asdf, run, system_bin_dir: sys, system_packages: :require)
             )

    assert File.read_link!(Path.join([Toolchain.install_dir(asdf, "php", "8.4"), "bin", "php"])) ==
             Path.join(sys, "php84")
  end
end
