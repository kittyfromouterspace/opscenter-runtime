defmodule OpsCenter.Runtime.Toolchain.PackagePinsTest do
  # B-18: a Node or PHP project states its version in its package files.
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.Toolchain

  @moduletag :tmp_dir

  defp project(tmp, files) do
    dir = Path.join(tmp, "p#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    for {name, content} <- files, do: File.write!(Path.join(dir, name), content)
    dir
  end

  defp pins(dir, defaults \\ %{}), do: Toolchain.read_pins(dir, defaults, package_files: true)

  test "Node from .nvmrc, with or without a v", %{tmp_dir: tmp} do
    assert pins(project(tmp, [{".nvmrc", "v22.11.0\n"}]))["nodejs"] == "22.11.0"
    assert pins(project(tmp, [{".nvmrc", "20\n"}]))["nodejs"] == "20"
  end

  test "Node from .node-version", %{tmp_dir: tmp} do
    assert pins(project(tmp, [{".node-version", "22.14.0"}]))["nodejs"] == "22.14.0"
  end

  test "Node from package.json engines.node: only one version line counts", %{tmp_dir: tmp} do
    for {constraint, want} <- [
          {"22", "22"},
          {"v22.11.0", "22.11.0"},
          {"22.x", "22"},
          {"22.*", "22"},
          {">=20", nil},
          {"^22.11.0", nil},
          {">=18.17.0 <23", nil},
          {"~20.9", nil},
          {"20 || 22", nil}
        ] do
      dir = project(tmp, [{"package.json", Jason.encode!(%{"engines" => %{"node" => constraint}})}])
      assert pins(dir)["nodejs"] == want, "engines.node #{constraint}"
    end
  end

  test ".nvmrc wins over .node-version, which wins over package.json", %{tmp_dir: tmp} do
    pkg = Jason.encode!(%{"engines" => %{"node" => "18"}})

    assert pins(project(tmp, [{".nvmrc", "22"}, {".node-version", "20"}, {"package.json", pkg}]))[
             "nodejs"
           ] == "22"

    assert pins(project(tmp, [{".node-version", "20"}, {"package.json", pkg}]))["nodejs"] == "20"
  end

  test "PHP from composer.json require.php: only one minor line counts", %{tmp_dir: tmp} do
    for {constraint, want} <- [
          {"8.3", "8.3"},
          {"8.3.36", "8.3"},
          {"8.3.*", "8.3"},
          {"8.3.x", "8.3"},
          {"~8.3.0", "8.3"},
          {"^8.2", nil},
          {">=8.3 <9", nil},
          {"^8.2|^8.3", nil},
          {">=8.2.0", nil},
          {"~8.3", nil},
          {"8", nil}
        ] do
      dir = project(tmp, [{"composer.json", Jason.encode!(%{"require" => %{"php" => constraint}})}])
      assert pins(dir)["php"] == want, "require.php #{constraint}"
    end
  end

  test "a PHP range keeps the default, so the agent tests what the build ships", %{tmp_dir: tmp} do
    dir = project(tmp, [{"composer.json", Jason.encode!(%{"require" => %{"php" => "^8.2"}})}])
    assert pins(dir, %{"php" => "8.4"})["php"] == "8.4"
  end

  test ".tool-versions wins over package files", %{tmp_dir: tmp} do
    dir =
      project(tmp, [
        {".tool-versions", "nodejs 22.11.0\nphp 8.4\n"},
        {".nvmrc", "20"},
        {"composer.json", Jason.encode!(%{"require" => %{"php" => "8.2.*"}})}
      ])

    assert %{"nodejs" => "22.11.0", "php" => "8.4"} = pins(dir)
  end

  test "package files fill only what .tool-versions leaves out", %{tmp_dir: tmp} do
    dir = project(tmp, [{".tool-versions", "erlang 29.1.2\n"}, {".nvmrc", "22"}])
    assert %{"erlang" => "29.1.2", "nodejs" => "22"} = pins(dir)
  end

  test "package files win over defaults", %{tmp_dir: tmp} do
    dir = project(tmp, [{".nvmrc", "20"}])
    assert pins(dir, %{"nodejs" => "22.14.0", "php" => "8.4"}) == %{"nodejs" => "20", "php" => "8.4"}
  end

  test "unreadable values give nothing, so the default applies", %{tmp_dir: tmp} do
    dir =
      project(tmp, [
        {".nvmrc", "lts/*"},
        {"composer.json", Jason.encode!(%{"require" => %{"php" => "*"}})}
      ])

    assert pins(dir, %{"nodejs" => "22.14.0", "php" => "8.4"}) == %{"nodejs" => "22.14.0", "php" => "8.4"}
    assert pins(project(tmp, [{"package.json", "{not json"}]))["nodejs"] == nil
    assert pins(project(tmp, [{"package.json", Jason.encode!(%{"engines" => %{}})}])) == %{}
  end

  test "a version string never reaches a pin with anything but digits and dots", %{tmp_dir: tmp} do
    assert pins(project(tmp, [{".nvmrc", "22; rm -rf /"}]))["nodejs"] == nil
  end

  test "without the option, package files are ignored", %{tmp_dir: tmp} do
    dir = project(tmp, [{".nvmrc", "20"}])
    assert Toolchain.read_pins(dir, %{}) == %{}
  end
end
