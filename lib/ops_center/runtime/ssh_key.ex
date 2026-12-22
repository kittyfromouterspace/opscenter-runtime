defmodule OpsCenter.Runtime.SshKey do
  @moduledoc """
  One way to handle an SSH private key that comes from a secret (B-5143).

  A key pasted into a single-line form field loses its line breaks, and a
  textarea sends CRLF; OpenSSH refuses both (`Load key ...: error in
  libcrypto`). Every repo that writes such a key to a file, or stores one,
  goes through this module, so a repair lands everywhere at once.
  """

  @pem_block ~r/-----BEGIN ([A-Z0-9 ]+)-----(.*?)-----END \1-----/s
  @private_key ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/

  @doc "True when `value` holds a `-----BEGIN ... PRIVATE KEY-----` block."
  @spec private_key?(term()) :: boolean()
  def private_key?(value) when is_binary(value), do: Regex.match?(@private_key, value)
  def private_key?(_), do: false

  @doc """
  The key file OpenSSH will read. Line endings become LF and the value ends
  in one newline. A PEM block whose body has no line breaks (collapsed, or
  spaces in their place) is re-wrapped: 70 columns for OpenSSH keys, 64 for
  the rest. A well-formed key comes out unchanged.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(value) when is_binary(value) do
    text = value |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")

    case Regex.run(@pem_block, text) do
      [_block, label, body] ->
        if String.contains?(String.trim(body), "\n") do
          ensure_newline(text)
        else
          width = if label == "OPENSSH PRIVATE KEY", do: 70, else: 64
          lines = body |> String.replace(~r/\s+/, "") |> chunk(width)

          Enum.join(["-----BEGIN #{label}-----" | lines] ++ ["-----END #{label}-----"], "\n") <>
            "\n"
        end

      nil ->
        ensure_newline(text)
    end
  end

  @doc """
  Writes the normalized key to `path`. The file is 0600 before it holds the
  key; it is written beside `path` and renamed over it, so a symlink at
  `path` is replaced, not followed.
  """
  @spec write!(Path.t(), String.t()) :: :ok
  def write!(path, key) when is_binary(key) do
    tmp = Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{System.unique_integer([:positive])}")

    try do
      File.write!(tmp, "", [:exclusive])
      File.chmod!(tmp, 0o600)
      File.write!(tmp, normalize(key))
      File.rename!(tmp, path)
    after
      File.rm(tmp)
    end

    :ok
  end

  @doc """
  Calls `fun` with the path of a file holding the normalized key, in a
  private 0700 directory under the system temp dir, and removes the
  directory afterwards whatever happens. Returns what `fun` returns.
  Companion files (a known_hosts pin) may go in `Path.dirname(path)`.
  """
  @spec with_key_file(String.t(), (Path.t() -> result)) :: result when result: var
  def with_key_file(key, fun) when is_binary(key) and is_function(fun, 1) do
    dir = Path.join(System.tmp_dir!(), "ssh-key-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)

    try do
      File.chmod!(dir, 0o700)
      path = Path.join(dir, "key")
      write!(path, key)
      fun.(path)
    after
      File.rm_rf(dir)
    end
  end

  defp ensure_newline(text), do: String.trim_trailing(text, "\n") <> "\n"

  defp chunk("", _width), do: []
  defp chunk(text, width) when byte_size(text) <= width, do: [text]

  defp chunk(text, width) do
    <<line::binary-size(^width), rest::binary>> = text
    [line | chunk(rest, width)]
  end
end
