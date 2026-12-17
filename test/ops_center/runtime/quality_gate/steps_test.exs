defmodule OpsCenter.Runtime.QualityGate.StepsTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.QualityGate.Steps.Grep
  alias OpsCenter.Runtime.QualityGate.Steps.LicenseCheck
  alias OpsCenter.Runtime.QualityGate.Steps.NoDebugOutput
  alias OpsCenter.Runtime.QualityGate.Steps.NoUnsafeAtoms

  defp tmp_root do
    root = Path.join(System.tmp_dir!(), "best_steps_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join([root, "lib", "my_app"]))
    File.mkdir_p!(Path.join(root, "config"))
    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  defp write(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  describe "Grep.scan/4 ratchet" do
    test "unlisted violations fail; allowlisted files pass" do
      root = tmp_root()
      write(root, "lib/my_app/bad.ex", "defmodule Bad do\n  def x, do: IO.inspect(:hi)\nend\n")
      write(root, "lib/my_app/good.ex", "defmodule Good do\n  def x, do: :ok\nend\n")

      assert {:error, hits} = Grep.scan(root, ~r/IO\.inspect/, "no_debug_output")
      assert Enum.any?(hits, &String.contains?(&1, "lib/my_app/bad.ex:2"))

      write(
        root,
        "config/quality_allowlist.txt",
        "# <category><TAB><path>\nno_debug_output\tlib/my_app/bad.ex\n"
      )

      assert :ok == Grep.scan(root, ~r/IO\.inspect/, "no_debug_output")
    end

    test "doc-string and comment mentions do not count" do
      root = tmp_root()

      write(
        root,
        "lib/my_app/doc.ex",
        ~s("""\nUses IO.inspect in docs only.\n"""\ndefmodule Doc do\n  # IO.inspect mentioned in a comment\n  def x, do: :ok\nend\n)
      )

      assert :ok == Grep.scan(root, ~r/IO\.inspect/, "no_debug_output")
    end

    test "roots option narrows the scan" do
      root = tmp_root()
      write(root, "lib/mix/tasks/bad.ex", "defmodule T do\n  def x, do: IO.puts(\"hi\")\nend\n")
      write(root, "lib/my_app/ok.ex", "defmodule Ok do\n  def x, do: :ok\nend\n")

      assert :ok == Grep.scan(root, ~r/IO\.puts/, "no_debug_output", roots: ["lib/my_app"])
    end
  end

  describe "NoDebugOutput / NoUnsafeAtoms" do
    test "no_debug_output reports error result shape" do
      root = tmp_root()
      write(root, "lib/my_app/bad.ex", "defmodule Bad do\n  def x, do: dbg(:hi)\nend\n")

      result = NoDebugOutput.run(cwd: root)
      assert result.status == :error
      assert result.output =~ "debug output"
    end

    test "no_unsafe_atoms passes String.to_existing_atom" do
      root = tmp_root()
      write(root, "lib/my_app/ok.ex", "defmodule Ok do\n  def x(s), do: String.to_existing_atom(s)\nend\n")

      assert %{status: :ok} = NoUnsafeAtoms.run(cwd: root)
    end
  end

  describe "LicenseCheck" do
    test "passes with a LICENSE, fails without one" do
      root = tmp_root()
      assert %{status: :error} = LicenseCheck.run(cwd: root)

      write(root, "LICENSE", "Apache License\nVersion 2.0\n")
      assert %{status: :ok} = LicenseCheck.run(cwd: root)
    end
  end
end
