defmodule MedFabric.Handheld.DiagnosticsTest do
  use ExUnit.Case, async: true
  alias MedFabric.Handheld.{DeviceControl, Diagnostics, Monitor, Paired, Spool}

  test "status keeps failure codes and locations without state, messages or stack arguments" do
    secret = "private-status-payload-06fb1e"

    status = %{
      state: %{credential: secret},
      message: {:write_metadata, "monitor.json", secret},
      reason:
        {%File.Error{reason: :enospc, action: secret, path: secret},
         [{File, :write!, [secret, secret], [file: secret, line: 42]}]},
      log: [{:in, secret, self()}],
      future_field: secret
    }

    formatted = Diagnostics.format_status(status)
    assert MapSet.new(Map.keys(formatted)) == MapSet.new(Map.keys(status))
    assert formatted.reason == %{code: {File.Error, :enospc}, at: ["File.write!/2:42"]}
    assert formatted.log == []
    refute inspect(formatted) =~ secret
    assert status.state.credential == secret
  end

  test "shutdown reasons discard nested call arguments while retaining effect failure codes" do
    secret = "private-spool-call-9b7a14"

    cause =
      {{:shutdown, {:handheld_failure, {File.Error, :enospc}}},
       {GenServer, :call, [self(), {:write_metadata, "monitor.json", secret}, 30_000]}}

    reason = Diagnostics.shutdown_reason(cause)
    assert match?({:shutdown, {:handheld_failure, _}}, reason)
    assert inspect(reason) =~ "enospc"
    refute inspect(reason) =~ secret
    refute inspect(reason) =~ "write_metadata"
  end

  test "all live Handheld owners redact sys status without changing sys state" do
    secret = "private-owner-status-c87ab2"
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), secret <> "-" <> suffix)
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    owner = start_supervised!({Spool, root: root, queue: "root"})
    table = :ets.new(:status_test, [:set, :public])

    {_, source} =
      Paired.sources(%{
        "acquisition" => "acq",
        "device" => secret,
        "boot" => "boot",
        "seed" => 1
      })["audio"]

    config = %{"spool" => root, "spool_owner" => owner, "source" => source}
    control = start_supervised!({DeviceControl, {config, "boot", table}})
    monitor = start_supervised!({Monitor, {config, "boot", table}})

    for pid <- [owner, control, monitor] do
      state = :sys.get_state(pid)
      assert inspect(state, limit: :infinity) =~ secret
      refute inspect(:sys.get_status(pid)) =~ secret
      assert :sys.get_state(pid) == state
    end
  end
end
