defmodule OpsCenter.Runtime.SshKeyTest do
  @moduledoc """
  B-5143: one SSH key handling for every repo. A key stored through a
  single-line form field loses its line breaks (and a textarea sends CRLF);
  OpenSSH refuses both. These cases came from the build agent (B-5116).
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.SshKey

  # Built at runtime from random bytes: no key material lives in the repo.
  defp good_key(label \\ "OPENSSH PRIVATE " <> "KEY", width \\ 70) do
    body = 400 |> :crypto.strong_rand_bytes() |> Base.encode64()
    lines = for <<chunk::binary-size(^width) <- body>>, do: chunk
    rest = binary_part(body, length(lines) * width, byte_size(body) - length(lines) * width)
    lines = if rest == "", do: lines, else: lines ++ [rest]

    Enum.join(["-----BEGIN #{label}-----" | lines] ++ ["-----END #{label}-----"], "\n") <> "\n"
  end

  defp tmp_dir(context) do
    dir = Path.join(System.tmp_dir!(), "ssh-key-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    Map.put(context, :dir, dir)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  describe "private_key?/1" do
    test "true for an OpenSSH, RSA or PKCS#8 private key, also collapsed" do
      assert SshKey.private_key?(good_key())
      assert SshKey.private_key?(good_key("RSA PRIVATE " <> "KEY", 64))
      assert SshKey.private_key?(good_key("PRIVATE " <> "KEY", 64))
      assert SshKey.private_key?(String.replace(good_key(), "\n", " "))
    end

    test "false for anything else" do
      refute SshKey.private_key?("hunter2")
      refute SshKey.private_key?("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI comment")
      refute SshKey.private_key?(good_key("PUBLIC " <> "KEY", 64))
      refute SshKey.private_key?(nil)
    end
  end

  describe "normalize/1" do
    test "a well-formed key comes out byte for byte the same" do
      key = good_key()
      assert SshKey.normalize(key) == key
    end

    test "a key whose line breaks were stripped is re-wrapped" do
      key = good_key()
      assert SshKey.normalize(String.replace(key, "\n", "")) == key
    end

    test "a key with spaces where the line breaks were is re-wrapped" do
      key = good_key()
      assert key |> String.trim_trailing() |> String.replace("\n", " ") |> SshKey.normalize() == key
    end

    test "a non-OpenSSH key is re-wrapped at 64 columns" do
      key = good_key("RSA PRIVATE " <> "KEY", 64)
      assert SshKey.normalize(String.replace(key, "\n", "")) == key
    end

    test "CRLF line endings become LF" do
      key = good_key()
      assert SshKey.normalize(String.replace(key, "\n", "\r\n")) == key
    end

    test "a missing final newline is added, extra ones are dropped" do
      key = good_key()
      assert SshKey.normalize(String.trim_trailing(key)) == key
      assert SshKey.normalize(key <> "\n\n") == key
    end

    test "a value with no PEM block only has its line endings normalised" do
      assert SshKey.normalize("not a key\r\nsecond line") == "not a key\nsecond line\n"
    end
  end

  describe "write!/2" do
    setup :tmp_dir

    test "writes the normalized key with mode 0600", %{dir: dir} do
      key = good_key()
      path = Path.join(dir, "id")

      assert :ok = SshKey.write!(path, String.replace(key, "\n", "\r\n"))
      assert File.read!(path) == key
      assert mode(path) == 0o600
    end

    test "overwrites an existing key and leaves no temp files", %{dir: dir} do
      path = Path.join(dir, "id")
      File.write!(path, "old")

      SshKey.write!(path, good_key())

      assert SshKey.private_key?(File.read!(path))
      assert File.ls!(dir) == ["id"]
    end

    test "replaces a symlink at the target instead of writing through it", %{dir: dir} do
      victim = Path.join(dir, "victim")
      File.write!(victim, "keep me")
      path = Path.join(dir, "id")
      File.ln_s!(victim, path)

      SshKey.write!(path, good_key())

      assert File.read!(victim) == "keep me"
      assert {:ok, %File.Stat{type: :regular}} = File.lstat(path)
    end
  end

  describe "with_key_file/2" do
    test "hands over a 0600 key in a private 0700 directory, then removes it" do
      key = good_key()

      {path, seen} =
        SshKey.with_key_file(String.replace(key, "\n", ""), fn path ->
          {path, {File.read!(path), mode(path), mode(Path.dirname(path))}}
        end)

      assert seen == {key, 0o600, 0o700}
      refute File.exists?(path)
      refute File.exists?(Path.dirname(path))
    end

    test "returns what the function returns" do
      assert SshKey.with_key_file(good_key(), fn _ -> :done end) == :done
    end

    test "removes the directory when the function raises" do
      parent = self()

      assert_raise RuntimeError, fn ->
        SshKey.with_key_file(good_key(), fn path ->
          send(parent, {:path, path})
          raise "boom"
        end)
      end

      assert_received {:path, path}
      refute File.exists?(Path.dirname(path))
    end
  end
end
