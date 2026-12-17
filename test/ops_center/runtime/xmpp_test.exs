defmodule OpsCenter.Runtime.XmppTest do
  # Mutates app env for OpsCenter.Runtime.Xmpp — not async.
  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.Xmpp
  alias OpsCenter.Xmpp.Session

  setup do
    prior = Application.get_env(:ops_center_runtime, Xmpp)
    System.delete_env("XMPP_JID")
    System.delete_env("XMPP_PASSWORD")

    on_exit(fn ->
      if prior,
        do: Application.put_env(:ops_center_runtime, Xmpp, prior),
        else: Application.delete_env(:ops_center_runtime, Xmpp)

      System.delete_env("XMPP_JID")
      System.delete_env("XMPP_PASSWORD")
    end)

    :ok
  end

  defp put_cfg(cfg), do: Application.put_env(:ops_center_runtime, Xmpp, cfg)

  test "disabled by default: no config is a genuine no-op" do
    Application.delete_env(:ops_center_runtime, Xmpp)
    refute Xmpp.enabled?()
    assert Xmpp.child_specs() == []
  end

  test "enabled: false is a no-op even with full credentials" do
    put_cfg(enabled: false, jid: "a@chat.example.org", password: "pw")
    refute Xmpp.enabled?()
    assert Xmpp.child_specs() == []
  end

  test "enabled but missing credentials stays a no-op" do
    put_cfg(enabled: true)
    refute Xmpp.enabled?()
    assert Xmpp.child_specs() == []
  end

  test "enabled with jid + password produces a session child spec" do
    put_cfg(
      enabled: true,
      jid: "agent-7@chat.example.org",
      password: "s3cr3t",
      host: "chat.example.org",
      rooms: [{"#ops@conference.chat.example.org", "deploy-bot"}]
    )

    assert Xmpp.enabled?()
    assert [{Session, opts}] = Xmpp.child_specs()
    assert opts[:jid] == "agent-7@chat.example.org"
    assert opts[:password] == "s3cr3t"
    assert opts[:host] == "chat.example.org"
    assert opts[:name] == Session
    assert opts[:rooms] == [{"#ops@conference.chat.example.org", "deploy-bot"}]
    # Unset optional keys are omitted, not passed as nil.
    refute Keyword.has_key?(opts, :port)
    refute Keyword.has_key?(opts, :handler)
  end

  test "credentials fall back to XMPP_JID / XMPP_PASSWORD env" do
    put_cfg(enabled: true)
    System.put_env("XMPP_JID", "agent-9@chat.example.org")
    System.put_env("XMPP_PASSWORD", "envpw")

    assert Xmpp.enabled?()
    assert [{Session, opts}] = Xmpp.child_specs()
    assert opts[:jid] == "agent-9@chat.example.org"
    assert opts[:password] == "envpw"
  end

  test "session_ref defaults to OpsCenter.Xmpp.Session, honours a config override" do
    Application.delete_env(:ops_center_runtime, Xmpp)
    assert Xmpp.session_ref() == Session

    put_cfg(name: MyApp.Session)
    assert Xmpp.session_ref() == MyApp.Session
  end
end
