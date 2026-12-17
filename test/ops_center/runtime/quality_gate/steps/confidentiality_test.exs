defmodule OpsCenter.Runtime.QualityGate.Steps.ConfidentialityTest do
  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.QualityGate.Steps.Confidentiality

  @envs ["OPS_CENTER_DENYLIST_FILE", "OPS_CENTER_DENYLIST", "CI"]

  setup do
    saved = Map.new(@envs, &{&1, System.get_env(&1)})
    Enum.each(@envs, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    root = Path.join(System.tmp_dir!(), "confidentiality_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {_, 0} = System.cmd("git", ["init", "-q"], cd: root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp put(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    {_, 0} = System.cmd("git", ["add", "-f", rel], cd: root)
  end

  defp run(root), do: Confidentiality.run(cwd: root)

  test "a clean tree passes (with a warning locally when no denylist is configured)", %{root: root} do
    put(root, "lib/a.ex", ~s|# talks to 10.0.0.1 and 203.0.113.5 (documentation)\n|)
    assert %{status: :warning, output: out} = run(root)
    assert out =~ "no denylist"
  end

  test "a missing denylist fails in CI", %{root: root} do
    put(root, "lib/a.ex", "ok\n")
    System.put_env("CI", "true")
    assert %{status: :error, output: out} = run(root)
    assert out =~ "denylist"
  end

  test "tracked agent/session directories and database files fail", %{root: root} do
    put(root, ".opencode/summary.md", "notes\n")
    put(root, ".claude/projects/x/memory/m.md", "x\n")
    put(root, ".serena/project.yml", "x\n")
    put(root, "dev.db", "x\n")
    assert %{status: :error, output: out} = run(root)
    assert out =~ ".opencode/summary.md"
    assert out =~ ".claude/projects/x/memory/m.md"
    assert out =~ ".serena/project.yml"
    assert out =~ "dev.db"
  end

  test "home-directory paths fail, generic container users do not", %{root: root} do
    put(root, "lib/a.ex", "# see /home/alice/code/thing\n")
    put(root, "Dockerfile", "WORKDIR /home/app\nUSER runner\n")
    assert %{status: :error, output: out} = run(root)
    assert out =~ "lib/a.ex:1"
    refute out =~ "Dockerfile"
    refute out =~ "alice", "the matched text itself is never echoed"
  end

  test "public IPv4 literals fail; private, documentation and version strings do not", %{root: root} do
    put(root, "lib/ok.ex", """
    a = "10.1.2.3"; b = "192.168.1.1"; c = "172.16.5.4"; d = "127.0.0.1"
    e = "192.0.2.1"; f = "198.51.100.7"; g = "203.0.113.9"; h = "0.0.0.0"
    v = "1.2.3.4.5"; w = "v28.5.0.7"; x = "8.8.8.8"
    """)

    put(root, "lib/bad.ex", ~s|host = "81.2.69.160"\n|)
    assert %{status: :error, output: out} = run(root)
    assert out =~ "lib/bad.ex:1"
    refute out =~ "lib/ok.ex"
    refute out =~ "81.2.69.160"
  end

  test "the in-repo allowlist exempts IPs/CIDRs and paths", %{root: root} do
    put(root, "lib/cdn.ex", ~s|ranges = ["104.16.0.0/13", "173.245.48.1"]\n|)
    put(root, "fixtures/vendor.txt", "/home/someone/x\n")

    put(root, "config/confidentiality_allowlist.txt", """
    # intentional: CDN ranges the edge trusts
    ip 104.16.0.0/13
    ip 173.245.48.0/20
    path fixtures/**
    """)

    assert %{status: :warning} = run(root)
  end

  test "operator denylist from a file outside the repo: hit reported without the term", %{root: root} do
    deny = Path.join(System.tmp_dir!(), "deny_#{System.unique_integer([:positive])}.txt")
    File.write!(deny, "# private list\nsecret[-_]?project\n\nacme\\.internal\n")
    on_exit(fn -> File.rm(deny) end)
    System.put_env("OPS_CENTER_DENYLIST_FILE", deny)

    put(root, "lib/a.ex", "# deployed for Secret-Project at db.acme.internal\n")
    put(root, "lib/b.ex", "clean\n")
    assert %{status: :error, output: out} = run(root)
    assert out =~ "lib/a.ex:1"
    assert out =~ "denylist pattern #1"
    assert out =~ "denylist pattern #2"
    refute out =~ ~r/secret.?project/i
    refute out =~ "acme"
  end

  test "denylist matches path names too", %{root: root} do
    System.put_env("OPS_CENTER_DENYLIST", "widgetco")
    put(root, "docs/widgetco-migration.md", "nothing inside\n")
    assert %{status: :error, output: out} = run(root)
    assert out =~ "docs/widgetco-migration.md: path matches denylist pattern #1"
  end

  test "denylist from env content works in CI and passes when clean", %{root: root} do
    System.put_env("CI", "1")
    System.put_env("OPS_CENTER_DENYLIST", "widgetco\n")
    put(root, "lib/a.ex", "clean\n")
    assert %{status: :ok} = run(root)
  end

  test "an invalid denylist regex is an error, not silently skipped", %{root: root} do
    System.put_env("OPS_CENTER_DENYLIST", "(unclosed")
    put(root, "lib/a.ex", "clean\n")
    assert %{status: :error, output: out} = run(root)
    assert out =~ "invalid denylist pattern #1"
  end

  test "binary files are skipped", %{root: root} do
    put(root, "priv/img.bin", <<0, 1, 2, "81.2.69.160", 0>>)
    put(root, "lib/a.ex", "clean\n")
    assert %{status: :warning} = run(root)
  end
end
