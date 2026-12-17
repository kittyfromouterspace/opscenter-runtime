defmodule OpsCenter.Xmpp.AskTest do
  # Drives OpsCenter.Xmpp.Client.ask/4 against a stub session pid — no live bus. The
  # blocking receive lives in the caller (here, a Task), the "session-side" reply
  # is simulated by OpsCenter.Xmpp.Waiters.resolve/2, and the crash path kills the stub.
  use ExUnit.Case, async: false

  alias OpsCenter.Xmpp.Client
  alias OpsCenter.Xmpp.Waiters

  setup do
    Waiters.ensure_table()
    :ok
  end

  # A stand-in for a running session: alive, resolvable by `GenServer.whereis`,
  # and it silently swallows the outbound `:gen_statem.cast` from ask/4.
  defp stub_session do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  # Wait until ask/4 (running in a Task) has registered its waiter, so a test-side
  # resolve/kill can't race ahead of the registration.
  defp await_registered(token, tries \\ 200)
  defp await_registered(_token, 0), do: flunk("waiter never registered")

  defp await_registered(token, tries) do
    if Waiters.waiting?(token) do
      :ok
    else
      Process.sleep(5)
      await_registered(token, tries - 1)
    end
  end

  defp ask_task(session, opts) do
    Task.async(fn -> Client.ask(session, "human@chat.example.org", "Deploy build a1b2c3?", opts) end)
  end

  test "a matching reply resolves the ask to :approved" do
    session = stub_session()
    task = ask_task(session, token: "ask-ok", timeout: 5_000)
    await_registered("ask-ok")

    assert Waiters.resolve("ask-ok", "yes please") == :ok
    assert Task.await(task) == {:ok, :approved}
  end

  test "a matching reply resolves the ask to :denied" do
    session = stub_session()
    task = ask_task(session, token: "ask-no", timeout: 5_000)
    await_registered("ask-no")

    Waiters.resolve("ask-no", "no")
    assert Task.await(task) == {:ok, :denied}
  end

  test "freeform mode returns the raw reply text" do
    session = stub_session()
    task = ask_task(session, mode: :freeform, token: "ask-free", timeout: 5_000)
    await_registered("ask-free")

    Waiters.resolve("ask-free", "use staging first")
    assert Task.await(task) == {:ok, "use staging first"}
  end

  test "permission: an unrecognised reply is returned verbatim" do
    session = stub_session()
    task = ask_task(session, token: "ask-huh", timeout: 5_000)
    await_registered("ask-huh")

    Waiters.resolve("ask-huh", "who is asking?")
    assert Task.await(task) == {:ok, "who is asking?"}
  end

  test "timeout returns the permission fail-safe (:denied) and drops the waiter" do
    session = stub_session()
    task = ask_task(session, token: "ask-to", timeout: 30)

    assert Task.await(task) == {:timeout, :denied}
    refute Waiters.waiting?("ask-to")
  end

  test "timeout returns the caller's declared freeform fallback" do
    session = stub_session()
    task = ask_task(session, mode: :freeform, default: :keep_running, token: "ask-fb", timeout: 30)

    assert Task.await(task) == {:timeout, :keep_running}
  end

  test "session crash releases the waiter with the fail-safe default" do
    session = stub_session()
    task = ask_task(session, token: "ask-crash", timeout: 5_000)
    await_registered("ask-crash")

    Process.exit(session, :kill)
    assert Task.await(task) == {:timeout, :denied}
    refute Waiters.waiting?("ask-crash")
  end
end
