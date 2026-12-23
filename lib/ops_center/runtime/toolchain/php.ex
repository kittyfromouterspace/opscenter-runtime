defmodule OpsCenter.Runtime.Toolchain.PHP do
  @moduledoc """
  PHP knowledge shared by every service that installs a PHP project's
  toolchain: the build agent and the coding agent (B-18; moved here from the
  build agent's `BuildAgent.Profiles.Toolchain`).

  PHP comes from Alpine's `phpNN` packages (B-5158): the project's pin picks
  the prefix (`php84` for 8.4), and its `composer.lock` the extensions.
  """

  # Suffixes of Alpine's phpNN-<suffix> packages every PHP project gets.
  @base_suffixes ~w(
    bcmath ctype curl fileinfo mbstring mysqlnd openssl pdo_mysql phar tokenizer xml zip
  )

  @default_version "8.4"

  # composer.lock ext-* name -> Alpine package suffix (where one exists; every
  # name is checked against Alpine in the tests). Extensions built into
  # Alpine's phpNN (json, hash, pcre, filter, ...) need none.
  @ext_packages %{
    "apcu" => "pecl-apcu",
    "bcmath" => "bcmath",
    "bz2" => "bz2",
    "calendar" => "calendar",
    "ctype" => "ctype",
    "curl" => "curl",
    "dom" => "dom",
    "exif" => "exif",
    "fileinfo" => "fileinfo",
    "ftp" => "ftp",
    "gd" => "gd",
    "gettext" => "gettext",
    "gmp" => "gmp",
    "iconv" => "iconv",
    "igbinary" => "pecl-igbinary",
    "imagick" => "pecl-imagick",
    "intl" => "intl",
    "ldap" => "ldap",
    "mbstring" => "mbstring",
    "mysqli" => "mysqli",
    "opcache" => "opcache",
    "openssl" => "openssl",
    "pcntl" => "pcntl",
    "pdo" => "pdo",
    "pdo_mysql" => "pdo_mysql",
    "pdo_pgsql" => "pdo_pgsql",
    "pdo_sqlite" => "pdo_sqlite",
    "pgsql" => "pgsql",
    "phar" => "phar",
    "posix" => "posix",
    "redis" => "pecl-redis",
    "session" => "session",
    "simplexml" => "simplexml",
    "soap" => "soap",
    "sockets" => "sockets",
    "sodium" => "sodium",
    "sqlite3" => "sqlite3",
    "tokenizer" => "tokenizer",
    "xml" => "xml",
    "xmlreader" => "xmlreader",
    "xmlwriter" => "xmlwriter",
    "xsl" => "xsl",
    "zip" => "zip"
  }

  @doc "The PHP used when a project pins none."
  @spec default_version() :: String.t()
  def default_version, do: @default_version

  @doc "The packages every PHP project gets: `prefix` itself and the base extensions."
  @spec base_packages(String.t()) :: [String.t()]
  def base_packages(prefix \\ "php84"), do: [prefix | Enum.map(@base_suffixes, &"#{prefix}-#{&1}")]

  @doc "Every Alpine package name the extension mapping can produce."
  @spec ext_package_names(String.t()) :: [String.t()]
  def ext_package_names(prefix \\ "php84"),
    do: @ext_packages |> Map.values() |> Enum.uniq() |> Enum.map(&"#{prefix}-#{&1}")

  @doc """
  Alpine packages for a project: the base set plus every `ext-*` requirement
  in `composer.lock` that has a known mapping.
  """
  @spec packages_for_lock(Path.t(), String.t()) :: [String.t()]
  def packages_for_lock(lock_path, prefix \\ "php84"),
    do: Enum.uniq(base_packages(prefix) ++ extension_packages_for_lock(lock_path, prefix))

  @doc """
  Alpine packages for the `ext-*` requirements in `composer.lock`: every
  package's `require` and the root's (`platform`; not `platform-dev`).
  Unknown extensions are skipped; a missing or unreadable lock gives `[]`.
  """
  @spec extension_packages_for_lock(Path.t(), String.t()) :: [String.t()]
  def extension_packages_for_lock(lock_path, prefix \\ "php84") do
    with {:ok, json} <- File.read(lock_path),
         {:ok, %{} = lock} <- Jason.decode(json) do
      package_reqs =
        lock
        |> Map.get("packages", [])
        |> List.wrap()
        |> Enum.flat_map(fn pkg -> Map.keys((is_map(pkg) && pkg["require"]) || %{}) end)

      root_reqs = Map.keys(lock["platform"] || %{})

      (package_reqs ++ root_reqs)
      |> Enum.filter(&String.starts_with?(&1, "ext-"))
      |> Enum.map(&(&1 |> String.trim_leading("ext-") |> String.downcase()))
      |> Enum.uniq()
      |> Enum.map(&@ext_packages[&1])
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&"#{prefix}-#{&1}")
    else
      _ -> []
    end
  end

  @doc """
  Checks a downloaded Composer installer against the SHA-384 signature
  Composer publishes at https://composer.github.io/installer.sig (the
  procedure documented at getcomposer.org/download). A mismatch deletes the
  installer so it can never be run.
  """
  @spec verify_composer_installer(Path.t(), binary()) ::
          :ok | {:error, :composer_installer_checksum_mismatch}
  def verify_composer_installer(installer_path, published_sig) do
    expected = published_sig |> String.trim() |> String.downcase()
    actual = :sha384 |> :crypto.hash(File.read!(installer_path)) |> Base.encode16(case: :lower)

    if Regex.match?(~r/\A[0-9a-f]{96}\z/, expected) and actual == expected do
      :ok
    else
      File.rm(installer_path)
      {:error, :composer_installer_checksum_mismatch}
    end
  end
end
