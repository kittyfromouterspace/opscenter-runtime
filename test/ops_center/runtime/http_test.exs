defmodule OpsCenter.Runtime.HTTPTest do
  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.HTTP

  setup do
    prev = Application.get_env(:ops_center_runtime, :plain_http_hosts)
    on_exit(fn -> restore(:plain_http_hosts, prev) end)
    Application.delete_env(:ops_center_runtime, :plain_http_hosts)
    :ok
  end

  describe "check_url/1" do
    test "https is always allowed" do
      assert :ok = HTTP.check_url("https://ops.example.org/api/internal/heartbeat")
    end

    test "plain http to loopback and private-range IP literals is allowed" do
      for url <- [
            "http://127.0.0.1:4000/x",
            "http://localhost:4000/x",
            "http://[::1]:4000/x",
            "http://10.1.2.3/x",
            "http://172.16.0.1/x",
            "http://172.31.255.254/x",
            "http://192.168.1.1:4000/x",
            "http://[fd00::1]/x"
          ] do
        assert :ok = HTTP.check_url(url), url
      end
    end

    test "plain http to a public address or a hostname is refused" do
      for url <- [
            "http://203.0.113.5/x",
            "http://172.32.0.1/x",
            "http://ops.example.org/x",
            "http://[2001:db8::1]/x"
          ] do
        assert {:error, {:insecure_url, _}} = HTTP.check_url(url), url
      end
    end

    test "plain http to an explicitly allowlisted host is allowed" do
      Application.put_env(:ops_center_runtime, :plain_http_hosts, ["ops.bridge.internal"])
      assert :ok = HTTP.check_url("http://ops.bridge.internal:4000/x")
      assert {:error, {:insecure_url, _}} = HTTP.check_url("http://other.internal/x")
    end

    test "other schemes and garbage are refused" do
      assert {:error, {:insecure_url, _}} = HTTP.check_url("ftp://10.0.0.1/x")
      assert {:error, {:insecure_url, _}} = HTTP.check_url("not a url")
      assert {:error, {:insecure_url, _}} = HTTP.check_url(nil)
    end
  end

  describe "http_options/2" do
    test "https requests verify the peer against the system CA store with hostname check" do
      opts = HTTP.http_options("https://ops.example.org/x", timeout: 5_000)
      ssl = Keyword.fetch!(opts, :ssl)
      assert Keyword.fetch!(ssl, :verify) == :verify_peer
      assert is_list(Keyword.fetch!(ssl, :cacerts))
      assert Keyword.has_key?(ssl, :customize_hostname_check)
      assert Keyword.fetch!(opts, :timeout) == 5_000
      # never follow redirects automatically: a redirect could carry the bearer elsewhere
      assert Keyword.fetch!(opts, :autoredirect) == false
    end

    test "plain http requests carry no ssl options but still refuse redirects" do
      opts = HTTP.http_options("http://10.0.0.1/x", [])
      refute Keyword.has_key?(opts, :ssl)
      assert Keyword.fetch!(opts, :autoredirect) == false
    end
  end

  describe "post/4" do
    test "refuses an insecure URL without making a request" do
      assert {:error, {:insecure_url, "http://203.0.113.5/x"}} =
               HTTP.post("http://203.0.113.5/x", [{"authorization", "Bearer t"}], "{}", timeout: 50)
    end
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center_runtime, key)
  defp restore(key, v), do: Application.put_env(:ops_center_runtime, key, v)
end
