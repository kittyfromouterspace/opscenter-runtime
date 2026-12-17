defmodule OpsCenter.Runtime.QualityGate.AllowlistTest do
  @moduledoc """
  The allowlist ratchet: known debt tolerated, new violations fail.
  """

  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.QualityGate.Allowlist

  setup do
    tmp = Path.join(System.tmp_dir!(), "allowlist_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    path = Path.join(tmp, "quality_allowlist.txt")

    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, %{path: path}}
  end

  describe "check/2" do
    test "a violation not in the allowlist is :new", %{path: path} do
      assert Allowlist.check({"compile", "lib/foo.ex", nil}, path: path) == :new
    end

    test "a violation in the allowlist is :known", %{path: path} do
      Allowlist.record({"compile", "lib/foo.ex", nil}, path: path)
      assert Allowlist.check({"compile", "lib/foo.ex", nil}, path: path) == :known
    end

    test "a line-specific violation is known if the file is listed without a line", %{path: path} do
      Allowlist.record({"compile", "lib/foo.ex", nil}, path: path)
      assert Allowlist.check({"compile", "lib/foo.ex", 42}, path: path) == :known
    end

    test "a different file is still :new", %{path: path} do
      Allowlist.record({"compile", "lib/foo.ex", nil}, path: path)
      assert Allowlist.check({"compile", "lib/bar.ex", nil}, path: path) == :new
    end

    test "a missing allowlist file means everything is :new", %{path: path} do
      assert Allowlist.check({"compile", "lib/foo.ex", nil}, path: path) == :new
    end
  end

  describe "record/2" do
    test "appends a new entry", %{path: path} do
      Allowlist.record({"compile", "lib/foo.ex", nil}, path: path)
      assert File.read!(path) =~ "compile:lib/foo.ex"
    end

    test "does not duplicate an existing entry", %{path: path} do
      Allowlist.record({"compile", "lib/foo.ex", nil}, path: path)
      Allowlist.record({"compile", "lib/foo.ex", nil}, path: path)
      assert path |> File.read!() |> String.split("\n", trim: true) |> length() == 1
    end

    test "records line-specific entries", %{path: path} do
      Allowlist.record({"compile", "lib/foo.ex", 42}, path: path)
      assert File.read!(path) =~ "compile:lib/foo.ex:42"
    end
  end

  describe "update/2" do
    test "re-seeds the allowlist from a list of violations", %{path: path} do
      violations = [
        {"compile", "lib/a.ex", nil},
        {"format", "lib/b.ex", 10},
        {"compile", "lib/a.ex", nil}
      ]

      Allowlist.update(violations, path: path)

      entries = path |> File.read!() |> String.split("\n", trim: true)
      assert length(entries) == 2
      assert "compile:lib/a.ex" in entries
      assert "format:lib/b.ex:10" in entries
    end

    test "replaces the entire file", %{path: path} do
      Allowlist.record({"compile", "lib/old.ex", nil}, path: path)
      Allowlist.update([{"compile", "lib/new.ex", nil}], path: path)

      content = File.read!(path)
      refute content =~ "old.ex"
      assert content =~ "new.ex"
    end
  end

  describe "load/1" do
    test "returns an empty list for a missing file", %{path: path} do
      assert Allowlist.load(path: path) == []
    end

    test "parses entries into tuples", %{path: path} do
      Allowlist.record({"compile", "lib/foo.ex", nil}, path: path)
      Allowlist.record({"format", "lib/bar.ex", 42}, path: path)

      violations = Allowlist.load(path: path)
      assert {"compile", "lib/foo.ex", nil} in violations
      assert {"format", "lib/bar.ex", 42} in violations
    end

    test "ignores comments and blank lines", %{path: path} do
      File.write!(path, "# comment\n\ncompile:lib/foo.ex\n")
      assert Allowlist.load(path: path) == [{"compile", "lib/foo.ex", nil}]
    end
  end
end
