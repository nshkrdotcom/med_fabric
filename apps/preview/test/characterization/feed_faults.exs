# Run in an isolated VM: mix test test/characterization/feed_faults.exs
# MF_FAULT_SOURCE_ROOT may select the pinned baseline for reproduction. These
# assert release invariants; a demonstrated baseline failure is expected evidence,
# not a reason to weaken the assertion or silently skip the barrier.
Code.require_file("../support/source_barrier.exs", __DIR__)

defmodule MedFabric.Preview.FeedFaults do
  use ExUnit.Case, async: false
  alias MedFabric.MediaSourceBarrier, as: Barrier
  alias MedFabric.Preview.{Capability, Feed}
  alias MedEx.Wire.FrameV1
  @table :mf_preview_feed
  @root Path.expand("../../../..", __DIR__)

  setup do
    restart_feed()
    on_exit(fn -> restart_feed() end)
    :ok
  end

  for {kind, limit} <- [feed: 8, http_signal: 4, signal: 4],
      {name, point, needle, operation} <- [
    {"killed increment owner leaves every feed slot reusable", :increment,
     ":ets.update_counter(@table, kind, {2, 1})", :enter},
    {"killed release owner leaves every feed slot reusable", :delete,
     ":ets.select_delete(@table, [{entry, [], [true]}])", :leave}
  ] do
    test "#{kind}: #{name}" do
      kind = unquote(kind)
      limit = unquote(limit)
      point = unquote(point)
      needle = unquote(needle)
      operation = unquote(operation)
      replacement = "MedFabric.MediaSourceBarrier.after_call(:#{point}, #{needle})"
      with_feed([{needle, replacement}], fn ->
        test = self()
        token = make_ref()
        {owner, monitor} = spawn_monitor(fn ->
          if operation == :leave, do: true = admit(kind, token)
          send(test, {:holder_ready, self()})
          receive do
            :run -> if operation == :enter, do: admit(kind, token), else: release(kind, token)
          end
        end)
        assert_receive {:holder_ready, ^owner}
        Barrier.arm(point, owner)
        send(owner, :run)
        assert_receive {:media_barrier, ^owner, ^point, _, _}, 1_000
        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
        Barrier.disarm()
        sweep()
        slots = for _ <- 1..limit, do: make_ref()
        admitted = Enum.map(slots, &admit(kind, &1))
        Barrier.record("#{kind}_#{point}", %{admitted: Enum.count(admitted, & &1), required: limit})
        for token <- slots, do: release(kind, token)
        assert Enum.all?(admitted), "a killed holder leaked finite request capacity"
      end)
    end
  end

  for disposition <- [:resume, :kill] do
    test "retired ticket cannot be republished by a late publisher: #{disposition}" do
      needle = ":ets.insert(@table, {{:frame, key, ticket}, now, source, claims, frame})"
      wrapped = "MedFabric.MediaSourceBarrier.before_call(:publish, fn -> #{needle} end)"
      with_feed([{needle, wrapped}], fn ->
        {grant, key, ticket} = registration()
        source = Capability.source(grant)
        {publisher, monitor} = spawn_monitor(fn ->
          receive do
            :run -> Feed.offer(source, frame())
          end
        end)
        Barrier.arm(:publish, publisher)
        send(publisher, :run)
        assert_receive {:media_barrier, ^publisher, :publish, token, :before}, 1_000
        Feed.release(key, ticket)
        :sys.get_state(Feed)
        assert Feed.reserve(grant, false) == :absent
        if unquote(disposition) == :resume,
          do: send(publisher, {:media_continue, token}),
          else: Process.exit(publisher, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^publisher, _}, 1_000
        Barrier.disarm()
        sweep()
        result = Feed.take(key, ticket)
        Barrier.record("late_publish_#{unquote(disposition)}", %{empty: result == :empty})
        assert result == :empty
        assert :ets.lookup(:mf_preview_sources, source) == []
      end)
    end
  end

  test "publisher death between wake flag and notification cannot strand current media" do
    needle = ":ets.insert_new(@table, {{:wake, key, ticket}, true})"
    wrapped = "MedFabric.MediaSourceBarrier.after_call(:wake, #{needle})"
    with_feed([{needle, wrapped}], fn ->
      {grant, key, ticket} = registration()
      source = Capability.source(grant)
      {publisher, monitor} = spawn_monitor(fn ->
        receive do
          :run -> Feed.offer(source, frame())
        end
      end)
      Barrier.arm(:wake, publisher)
      send(publisher, :run)
      assert_receive {:media_barrier, ^publisher, :wake, _, true}, 1_000
      Process.exit(publisher, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^publisher, :killed}
      Barrier.disarm()
      sweep()
      assert_receive {:preview_ready, ^ticket}, 1_000
      assert {:ok, _, ^source, _, _} = Feed.take(key, ticket)
    end)
  end

  test "identical claims update preserves publication during the lifecycle write" do
    needle = ":ets.insert(@table, {{:peer, key}, ticket, pid, grant})"
    replacement = "MedFabric.MediaSourceBarrier.before_call(:update, fn -> #{needle} end)"
    with_feed([{needle, replacement}], fn ->
      {grant, key, ticket} = registration()
      source = Capability.source(grant)
      owner = self()
      Barrier.arm(:update, Process.whereis(Feed))
      update = Task.async(fn -> Feed.update(key, ticket, owner, grant) end)
      assert_receive {:media_barrier, feed, :update, token, :before}, 1_000
      latest = %{frame() | sequence: 2, first_sample: 1_920}
      assert :ok = Feed.offer(source, latest)
      send(feed, {:media_continue, token})
      assert Task.await(update) == :ok
      assert {:ok, _, ^source, claims, ^latest} = Feed.take(key, ticket)
      assert claims == grant.claims
      assert Feed.take(key, ticket) == :empty
      Feed.release(key, ticket)
    end)
  end

  test "changed claims revoke pending old media before acknowledging the update" do
    anchor = "      _ -> clear(key, ticket)\n    end\n\n    :ets.insert(@table, {{:peer, key}, ticket, pid, grant})"
    replacement = String.replace(anchor, "clear(key, ticket)",
      "MedFabric.MediaSourceBarrier.after_call(:changed_clear, clear(key, ticket))")
    insert = ":ets.insert(@table, {{:frame, key, ticket}, now, source, claims, frame})"
    publish = "MedFabric.MediaSourceBarrier.before_call(:old_publish, fn -> #{insert} end)"
    with_feed([{anchor, replacement}, {insert, publish}], fn ->
      {grant, key, ticket} = registration()
      source = Capability.source(grant)
      changed = %{grant | claims: Map.merge(grant.claims,
        %{"generation" => "2", "source_epoch" => "1", "nonce" => "replacement"})}
      owner = self()
      {publisher, monitor} = spawn_monitor(fn ->
        receive do
          :publish -> Feed.offer(source, frame())
        end
      end)
      Barrier.arm(:old_publish, publisher)
      send(publisher, :publish)
      assert_receive {:media_barrier, ^publisher, :old_publish, publication, :before}, 1_000
      Barrier.arm(:changed_clear, Process.whereis(Feed))
      update = Task.async(fn -> Feed.update(key, ticket, owner, changed) end)
      assert_receive {:media_barrier, feed, :changed_clear, token, :ok}, 1_000
      send(publisher, {:media_continue, publication})
      assert_receive {:DOWN, ^monitor, :process, ^publisher, :normal}, 1_000
      send(feed, {:media_continue, token})
      assert Task.await(update) == :ok
      Barrier.disarm()
      pending = Feed.take(key, ticket)
      Barrier.record("changed_claims_update", %{old_frame_retained: pending != :empty})
      assert pending == :empty, "update acknowledged while retaining revoked claims"
      assert :ets.lookup(:mf_preview_sources, source) == []
      fresh = %{frame() | source_epoch: 1}
      assert :ok = Feed.offer(Capability.source(changed), fresh)
      assert {:ok, _, _, claims, ^fresh} = Feed.take(key, ticket)
      assert claims == changed.claims
      Feed.release(key, ticket)
    end)
  end

  test "a serialized clear fences a publisher that already observed the ticket" do
    needle = ":ets.insert(@table, {{:frame, key, ticket}, now, source, claims, frame})"
    replacement = "MedFabric.MediaSourceBarrier.before_call(:clear_race, fn -> #{needle} end)"
    with_feed([{needle, replacement}], fn ->
      {grant, key, ticket} = registration()
      source = Capability.source(grant)
      {publisher, monitor} = spawn_monitor(fn ->
        receive do
          :run -> Feed.offer(source, frame())
        end
      end)
      Barrier.arm(:clear_race, publisher)
      send(publisher, :run)
      assert_receive {:media_barrier, ^publisher, :clear_race, token, :before}, 1_000
      assert Feed.clear(key, ticket) == :ok
      send(publisher, {:media_continue, token})
      assert_receive {:DOWN, ^monitor, :process, ^publisher, :normal}, 1_000
      Barrier.disarm()
      assert Feed.take(key, ticket) == :empty, "a pre-clear publisher restored cleared media"
      assert :ok = Feed.offer(source, frame())
      assert {:ok, _, ^source, _, _} = Feed.take(key, ticket)
      Feed.release(key, ticket)
    end)
  end

  test "bounded update publish take and retirement churn measures row and wake high water" do
    high = Enum.reduce(1..40, %{rows: 0, sources: 0, wakes: 0, entries: 0}, fn cycle, high ->
      registrations = for viewer <- 1..2, do: registration(self(), "churn-#{cycle}-#{viewer}")
      publisher = self()
      sources = registrations |> Enum.map(fn {grant, _, _} -> Capability.source(grant) end) |> Enum.uniq()
      {worker, monitor} = spawn_monitor(fn ->
        receive do
          :publish ->
            for n <- 0..15, source <- sources do
              :ok = Feed.offer(source, %{frame() | sequence: n, first_sample: n * 960})
            end
            send(publisher, {:published, self()})
        end
      end)
      send(worker, :publish)
      # Same-claims lifecycle updates run concurrently with publication; media
      # contention must never deny an otherwise valid update.
      for {grant, key, ticket} <- registrations, _ <- 1..8 do
        assert :ok == Feed.update(key, ticket, self(), grant)
        case Feed.take(key, ticket) do
          :empty -> :ok
          {:ok, _, source, claims, _} ->
            assert source == Capability.source(grant) and claims == grant.claims
        end
      end
      assert_receive {:published, ^worker}, 1_000
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000
      for source <- sources,
        do: assert(:ok == Feed.offer(source, %{frame() | sequence: 16, first_sample: 15_360}))
      measured = measurements()
      high = Map.new(high, fn {key, value} -> {key, max(value, Map.fetch!(measured, key))} end)
      assert measured.rows <= 11 and measured.sources <= 2 and measured.wakes <= 2 and measured.entries == 2
      for {grant, key, ticket} <- registrations do
        assert {:ok, _, source, claims, _} = Feed.take(key, ticket)
        assert source == Capability.source(grant) and claims == grant.claims
        assert :empty = Feed.take(key, ticket)
        Feed.release(key, ticket)
      end
      sweep()
      assert measurements() == %{rows: 3, sources: 0, wakes: 0, entries: 0}
      flush_wakes()
      high
    end)
    Barrier.record("feed_churn_high_water", Map.put(high, :cycles, 40))
  end

  test "HTTP-owner death after transfer cannot reclaim an active peer's action" do
    {grant, key, ticket} = registration()
    token = make_ref()
    test = self()
    {http, monitor} = spawn_monitor(fn ->
      true = Feed.enter(key, token)
      send(test, {:http_admitted, self()})
      receive do
        :done -> :ok
      end
    end)
    assert_receive {:http_admitted, ^http}
    assert :ok = Feed.bind_request(key, token, self())
    assert :ok = Feed.media_active(key, ticket)
    send(http, :done)
    assert_receive {:DOWN, ^monitor, :process, ^http, :normal}
    sweep()
    refute Feed.enter(key, make_ref())
    assert Feed.reserve(grant, false) == {:ok, self()}
    assert :ok = apply(Feed, :media_quiescent, quiescent_args(key, ticket))
    Feed.release(key, ticket)
    :sys.get_state(Feed)
    assert Feed.enter(key, token)
    Feed.leave(key, token)
  end

  test "stale owner cleanup after transfer cannot release the current native action" do
    {_grant, key, ticket} = registration()
    token = make_ref()
    test = self()
    {http, monitor} = spawn_monitor(fn ->
      true = Feed.enter(key, token)
      send(test, {:http_admitted, self()})
      receive do
        :leave -> Feed.leave(key, token)
      end
    end)
    assert_receive {:http_admitted, ^http}
    assert :ok = Feed.bind_request(key, token, self())
    assert :ok = Feed.media_active(key, ticket)
    send(http, :leave)
    assert_receive {:DOWN, ^monitor, :process, ^http, :normal}
    sweep()
    refute Feed.enter(key, make_ref()), "stale HTTP cleanup released transferred ownership"
    assert :ok = apply(Feed, :media_quiescent, quiescent_args(key, ticket))
    Feed.release(key, ticket)
  end

  for ordering <- [:sweep_first, :down_first] do
    test "active media quarantine survives #{ordering} owner death ordering" do
      test = self()
      {owner, monitor} = spawn_monitor(fn ->
        receive do
          {:active, key, ticket} ->
            :ok = Feed.media_active(key, ticket)
            send(test, {:media_active, self()})
        end
        receive do
          :done -> :ok
        end
      end)
      {grant, key, ticket} = registration(owner)
      token = make_ref()
      assert Feed.enter(key, token)
      assert :ok = Feed.bind_request(key, token, owner)
      send(owner, {:active, key, ticket})
      assert_receive {:media_active, ^owner}
      :ok = :sys.suspend(Feed)
      try do
        if unquote(ordering) == :sweep_first, do: send(Feed, :sweep)
        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
        if unquote(ordering) == :down_first do
          await_owner_down(owner, System.monotonic_time(:millisecond) + 1_000)
          send(Feed, :sweep)
        end
      after
        :ok = :sys.resume(Feed)
      end
      :sys.get_state(Feed)
      assert {:error, :retiring} = Feed.reserve(grant, true)
      refute Feed.enter(key, make_ref()), "owner death released quarantined action capacity"
    end
  end

  defp await_owner_down(owner, deadline) do
    {:messages, messages} = Process.info(Process.whereis(Feed), :messages)
    unless Enum.any?(messages, &match?({:DOWN, _, :process, ^owner, _}, &1)) do
      assert System.monotonic_time(:millisecond) < deadline, "Feed owner DOWN was not enqueued"
      receive do
      after
        1 -> await_owner_down(owner, deadline)
      end
    end
  end

  defp admit(:feed, token), do: Feed.enter_feed(token)
  defp admit(:http_signal, token), do: Feed.enter_signal(token)
  defp admit(:signal, token), do: Feed.enter(token, token)
  defp release(:feed, token), do: Feed.leave_feed(token)
  defp release(:http_signal, token), do: Feed.leave_signal(token)
  defp release(:signal, token), do: Feed.leave(token, token)

  defp with_feed(substitutions, fun) do
    path = Barrier.source("apps/preview/lib/mf_preview/feed.ex", @root)
    Barrier.with_source(Feed, path, substitutions, fun)
  end

  defp registration(owner \\ self(), session \\ "session") do
    mono = System.monotonic_time(:millisecond)
    wall = System.system_time(:millisecond)
    claims = %{"purpose" => "monitor", "acquisition" => "a18", "source_kind" => "device",
      "profile" => "paired_exam", "generation" => "1", "source_epoch" => "0",
      "descriptor_ref" => String.duplicate("a", 64), "viewer" => "viewer", "viewer_session" => session,
      "issued_at_ms" => to_string(wall), "expires_at_ms" => to_string(wall + 25_000), "nonce" => "nonce"}
    grant = %Capability{claims: claims, issued: wall, expires: wall + 25_000, deadline: mono + 25_000,
      received_wall: wall, received_mono: mono, clock_error: 2_000}
    key = Capability.key(grant)
    {:reserved, ticket} = Feed.reserve(grant, true)
    :ok = Feed.attach(key, ticket, owner)
    :ok = Feed.update(key, ticket, owner, grant)
    {grant, key, ticket}
  end

  defp frame, do: %FrameV1{stream_number: 3, source_epoch: 0, config_epoch: 0, sequence: 0,
    first_sample: 0, sample_count: 960, payload: :binary.copy(<<0>>, 1_920)}

  defp sweep do
    send(Feed, :sweep)
    :sys.get_state(Feed)
  end

  defp measurements do
    rows = :ets.tab2list(@table)
    %{rows: length(rows), sources: :ets.info(:mf_preview_sources, :size),
      wakes: Enum.count(rows, &match?({{:wake, _, _}, _}, &1)),
      entries: map_size(:sys.get_state(Feed).entries)}
  end

  defp flush_wakes do
    receive do
      {:preview_ready, _} -> flush_wakes()
    after
      0 -> :ok
    end
  end

  defp quiescent_args(key, ticket),
    do: if(function_exported?(Feed, :media_quiescent, 3), do: [key, ticket, 1_000], else: [key, ticket])

  defp restart_feed do
    :ok = Supervisor.terminate_child(MedFabric.Preview.Supervisor, Feed)
    {:ok, _} = Supervisor.restart_child(MedFabric.Preview.Supervisor, Feed)
  end
end
