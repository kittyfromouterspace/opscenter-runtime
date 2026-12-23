defmodule OpsCenter.Runtime.Toolchain.PHPTest do
  # Moved from the build agent (BuildAgent.Profiles.Toolchain) so the coding
  # agent uses the same mapping (B-18).
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.Toolchain.PHP

  @moduletag :tmp_dir

  defp lock(tmp, content) do
    path = Path.join(tmp, "composer#{System.unique_integer([:positive])}.lock")
    File.write!(path, Jason.encode!(content))
    path
  end

  test "default version is 8.4" do
    assert PHP.default_version() == "8.4"
  end

  test "composer.lock ext requirements map to apk packages, unknown exts skipped", %{tmp_dir: tmp} do
    path =
      lock(tmp, %{
        "packages" => [%{"require" => %{"ext-intl" => "*", "ext-gd" => "*", "ext-unknownthing" => "*"}}]
      })

    pkgs = PHP.packages_for_lock(path)
    assert "php84-intl" in pkgs
    assert "php84-gd" in pkgs
    assert "php84" in pkgs
    refute Enum.any?(pkgs, &String.contains?(&1, "unknownthing"))
  end

  test "the root's ext requirements (lock platform) map too", %{tmp_dir: tmp} do
    path = lock(tmp, %{"packages" => [], "platform" => %{"ext-intl" => "*", "php" => "^8.4"}})
    assert "php84-intl" in PHP.packages_for_lock(path)
  end

  test "packages follow the prefix, extensions included", %{tmp_dir: tmp} do
    path = lock(tmp, %{"packages" => [%{"require" => %{"ext-redis" => "*"}}], "platform" => %{}})
    pkgs = PHP.packages_for_lock(path, "php83")
    assert "php83" in pkgs and "php83-pecl-redis" in pkgs and "php83-mbstring" in pkgs
    refute Enum.any?(pkgs, &String.starts_with?(&1, "php84"))
  end

  test "no lock: the base set only", %{tmp_dir: tmp} do
    assert PHP.packages_for_lock(Path.join(tmp, "missing.lock")) == PHP.base_packages("php84")
    assert PHP.extension_packages_for_lock(Path.join(tmp, "missing.lock")) == []
  end

  test "every name the mapping can produce is a real Alpine package" do
    # Checked against Alpine 3.21 and 3.22 (apk search -x) for php82, php83
    # and php84, 2026-12-22.
    suffixes = ~w(bcmath bz2 calendar ctype curl dom exif fileinfo ftp gd gettext gmp
      iconv intl ldap mbstring mysqli mysqlnd opcache openssl pcntl pdo pdo_mysql pdo_pgsql
      pdo_sqlite pecl-apcu pecl-igbinary pecl-imagick pecl-redis pgsql phar posix session
      simplexml soap sockets sodium sqlite3 tokenizer xml xmlreader xmlwriter xsl zip)

    for prefix <- ~w(php82 php83 php84) do
      known = [prefix | Enum.map(suffixes, &"#{prefix}-#{&1}")]
      all = PHP.base_packages(prefix) ++ PHP.ext_package_names(prefix)
      assert Enum.reject(all, &(&1 in known)) == []
    end
  end

  describe "verify_composer_installer/2" do
    setup %{tmp_dir: tmp} do
      installer = Path.join(tmp, "composer-setup.php")
      File.write!(installer, "<?php echo 'installer';")
      %{installer: installer}
    end

    test "accepts an installer whose SHA-384 matches the published signature", %{installer: installer} do
      sig = :sha384 |> :crypto.hash(File.read!(installer)) |> Base.encode16(case: :lower)
      assert :ok = PHP.verify_composer_installer(installer, sig <> "\n")
      assert File.exists?(installer)
    end

    test "refuses and deletes an installer whose hash does not match", %{installer: installer} do
      assert {:error, :composer_installer_checksum_mismatch} =
               PHP.verify_composer_installer(installer, String.duplicate("0", 96))

      refute File.exists?(installer)
    end

    test "refuses a malformed signature", %{installer: installer} do
      assert {:error, :composer_installer_checksum_mismatch} =
               PHP.verify_composer_installer(installer, "<html>not a sig</html>")
    end
  end
end
