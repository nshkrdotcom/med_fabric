defmodule MedFabric.Preview.Feed do
  @moduledoc false
  use GenServer
  alias MedEx.Wire.FrameV1
  alias MedFabric.Preview.Capability
  @table :mf_preview_feed
  @sources :mf_preview_sources
  @cas_attempts 3

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  def init(config) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.new(@sources, [:named_table, :bag, :protected, read_concurrency: true])
    Process.send_after(self(), :sweep, 1_000)
    {:ok, %{entries: %{}, refs: %{}, config: config}}
  end

  def reserve(grant, create?), do: GenServer.call(__MODULE__, {:reserve, grant, create?}, 1_000)
  def attach(key, ticket, pid), do: GenServer.call(__MODULE__, {:attach, key, ticket, pid}, 1_000)
  def release(key, ticket), do: GenServer.cast(__MODULE__, {:release, key, ticket})

  def update(key, ticket, pid, grant),
    do: GenServer.call(__MODULE__, {:update, key, ticket, pid, grant}, 1_000)

  def bind_request(key, token, pid),
    do: GenServer.call(__MODULE__, {:bind_request, key, token, pid}, 1_000)

  def retire_request(key, token, pid),
    do: GenServer.call(__MODULE__, {:retire_request, key, token, pid}, 1_000)

  def media_active(key, ticket),
    do: GenServer.call(__MODULE__, {:media, key, ticket, :active}, 1_000)

  def media_quiescent(key, ticket, timeout),
    do: GenServer.call(__MODULE__, {:media, key, ticket, :none}, timeout)

  def offer(source, %FrameV1{stream_number: 3, sample_count: 960, payload: pcm} = frame)
      when byte_size(pcm) == 1920 do
    now = System.monotonic_time(:millisecond)
    wall = System.system_time(:millisecond)

    for {^source, key, ticket} <- :ets.lookup(@sources, source) do
      offer_peer(key, ticket, source, frame, now, wall)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def offer(_, _), do: :ok

  defp offer_peer(key, ticket, source, frame, now, wall) do
    case :ets.lookup(@table, {:peer, key}) do
      [{{:peer, ^key}, ^ticket, {epoch, seq}, pid, grant, _latest, wake}] ->
        if Capability.source(grant) == source and Capability.current?(grant, now, wall) and
             to_string(frame.source_epoch) == grant.claims["source_epoch"] and
             feed_credit?(key, ticket) do
          publish_frame(
            key,
            ticket,
            epoch,
            seq,
            pid,
            source,
            frame,
            now,
            grant.claims,
            wake,
            @cas_attempts
          )
        end

      _ ->
        :ok
    end
  end

  defp publish_frame(_key, _ticket, _epoch, _seq, _pid, _source, _frame, _now, _claims, _wake, 0),
    do: :ok

  defp publish_frame(key, ticket, epoch, seq, pid, source, frame, now, claims, wake, attempts) do
    latest = {now, source, claims, frame}

    spec = [
      {
        {{:peer, key}, ticket, {epoch, seq}, :"$1", :"$2", :_, :"$3"},
        [],
        [
          {{{:const, {:peer, key}}, {:const, ticket}, {:const, {epoch, seq + 1}}, :"$1", :"$2",
            {:const, latest}, true}}
        ]
      }
    ]

    case :ets.select_replace(@table, spec) do
      1 ->
        if not wake, do: send(pid, {:preview_ready, ticket})
        :ok

      0 ->
        retry_publish(key, ticket, epoch, source, frame, now, attempts - 1)
    end
  end

  defp retry_publish(_key, _ticket, _epoch, _source, _frame, _now, 0), do: :ok

  defp retry_publish(key, ticket, epoch, source, frame, now, attempts) do
    wall = System.system_time(:millisecond)

    case :ets.lookup(@table, {:peer, key}) do
      [{{:peer, ^key}, ^ticket, {^epoch, seq}, pid, grant, _latest, wake}] ->
        if Capability.source(grant) == source and Capability.current?(grant, now, wall) and
             to_string(frame.source_epoch) == grant.claims["source_epoch"] do
          publish_frame(
            key,
            ticket,
            epoch,
            seq,
            pid,
            source,
            frame,
            now,
            grant.claims,
            wake,
            attempts
          )
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  def take(key, ticket), do: take_cas(key, ticket, @cas_attempts)

  defp take_cas(_key, _ticket, 0), do: :empty

  defp take_cas(key, ticket, attempts) do
    case :ets.lookup(@table, {:peer, key}) do
      [{{:peer, ^key}, ^ticket, {epoch, seq}, _pid, _grant, {at, source, claims, frame}, _wake}] ->
        spec = [
          {
            {{:peer, key}, ticket, {epoch, seq}, :"$1", :"$2", :_, :_},
            [],
            [
              {{{:const, {:peer, key}}, {:const, ticket}, {:const, {epoch, seq + 1}}, :"$1",
                :"$2", nil, false}}
            ]
          }
        ]

        if :ets.select_replace(@table, spec) == 1,
          do: {:ok, at, source, claims, frame},
          else: take_cas(key, ticket, attempts - 1)

      _ ->
        :empty
    end
  rescue
    ArgumentError -> :empty
  end

  def clear(key, ticket), do: clear_cas(key, ticket, @cas_attempts)

  defp clear_cas(key, ticket, 0) do
    GenServer.call(__MODULE__, {:clear, key, ticket}, 1_000)
  catch
    :exit, _ -> :ok
  end

  defp clear_cas(key, ticket, attempts) do
    case :ets.lookup(@table, {:peer, key}) do
      [{{:peer, ^key}, ^ticket, {epoch, seq}, _pid, _grant, _latest, _wake}] ->
        spec = [
          {
            {{:peer, key}, ticket, {epoch, seq}, :"$1", :"$2", :_, :_},
            [],
            [
              {{{:const, {:peer, key}}, {:const, ticket}, {:const, {epoch + 1, 0}}, :"$1", :"$2",
                nil, false}}
            ]
          }
        ]

        if :ets.select_replace(@table, spec) == 1,
          do: :ok,
          else: clear_cas(key, ticket, attempts - 1)

      _ ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  def enter_feed(token), do: enter_slot(:feed, 8, token)
  def leave_feed(token), do: leave_slot(:feed, token)
  def enter_signal(token), do: enter_slot(:http_signal, 4, token)
  def leave_signal(token), do: leave_slot(:http_signal, token)

  def enter(key, token) do
    GenServer.call(__MODULE__, {:enter_action, key, token, self()}, 1_000)
  catch
    :exit, _ -> false
  end

  def leave(key, token) do
    GenServer.call(__MODULE__, {:leave_action, key, token, self()}, 1_000)
  catch
    :exit, _ -> :ok
  end

  defp enter_slot(class, limit, token) do
    owner = self()

    Enum.any?(1..limit, fn index ->
      :ets.insert_new(@table, {{:slot, class, index}, token, owner})
    end)
  rescue
    ArgumentError -> false
  end

  defp leave_slot(class, token) do
    owner = self()
    :ets.select_delete(@table, [{{{:slot, class, :_}, token, owner}, [], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp feed_credit?(key, ticket) do
    case :ets.lookup(@table, {:rate, key, ticket}) do
      [{_, ref}] ->
        take_rate(
          ref,
          div(System.monotonic_time(:millisecond) + 9_223_372_036_854_775_808, 1_000),
          5
        )

      _ ->
        false
    end
  end

  defp take_rate(_, _, 0), do: false

  defp take_rate(ref, second, attempts) do
    old = :atomics.get(ref, 1)
    current = div(old, 256)
    count = rem(old, 256)
    next = if current == second, do: old + 1, else: second * 256 + 1

    cond do
      current == second and count >= 100 -> false
      :atomics.compare_exchange(ref, 1, old, next) == :ok -> true
      true -> take_rate(ref, second, attempts - 1)
    end
  end

  def handle_call({:enter_action, key, token, owner}, _, state) do
    cond do
      match?(%{retiring: true}, state.entries[key]) ->
        {:reply, false, state}

      :ets.lookup(@table, {:action, key}) != [] ->
        {:reply, false, state}

      true ->
        admitted =
          Enum.any?(1..4, fn index ->
            :ets.insert_new(@table, [
              {{:slot, :signal, index}, token, owner},
              {{:action, key}, index, token, owner}
            ])
          end)

        {:reply, admitted, state}
    end
  end

  def handle_call({:leave_action, key, token, caller}, _, state) do
    case :ets.lookup(@table, {:action, key}) do
      [{{:action, ^key}, index, ^token, ^caller}] ->
        delete_action_pair(key, index, token)
        {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:clear, key, ticket}, _, state) do
    clear_serialized(key, ticket)
    {:reply, :ok, state}
  end

  def handle_call({:reserve, grant, create?}, _, state) do
    key = Capability.key(grant)
    source = Capability.source(grant)
    count = Enum.count(state.entries, fn {_, entry} -> entry.source == source end)

    if current?(grant) do
      reserve_entry(state, key, state.entries[key], source, count, create?)
    else
      {:reply, {:error, :expired}, state}
    end
  end

  def handle_call({:attach, key, ticket, pid}, _, state) do
    case state.entries[key] do
      %{ticket: ^ticket, pid: nil} = entry ->
        ref = Process.monitor(pid)

        {:reply, :ok,
         %{
           state
           | entries: Map.put(state.entries, key, %{entry | pid: pid}),
             refs: Map.put(state.refs, ref, {key, ticket})
         }}

      _ ->
        {:reply, {:error, :reservation_lost}, state}
    end
  end

  def handle_call({:update, key, ticket, pid, grant}, _, state) do
    case state.entries[key] do
      %{ticket: ^ticket} = entry ->
        update_entry(state, key, entry, pid, grant)

      _ ->
        {:reply, {:error, :reservation_lost}, state}
    end
  end

  def handle_call({:bind_request, key, token, pid}, _, state) do
    with %{pid: ^pid, retiring: false} <- state.entries[key],
         [{{:action, ^key}, index, ^token, _owner}] <- :ets.lookup(@table, {:action, key}),
         [{{:slot, :signal, ^index}, ^token, _}] <- :ets.lookup(@table, {:slot, :signal, index}) do
      :ets.insert(@table, [
        {{:slot, :signal, index}, token, pid},
        {{:action, key}, index, token, pid}
      ])

      {:reply, :ok, state}
    else
      _ -> {:reply, {:error, :reservation_lost}, state}
    end
  end

  def handle_call({:retire_request, key, token, pid}, _, state) do
    case {state.entries[key], :ets.lookup(@table, {:action, key})} do
      {%{pid: ^pid} = entry, [{{:action, ^key}, _index, ^token, ^pid}]} ->
        :ets.delete_object(@sources, {entry.source, key, entry.ticket})
        :ets.delete(@table, {:peer, key})
        {:reply, :ok, %{state | entries: Map.put(state.entries, key, %{entry | retiring: true})}}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:media, key, ticket, status}, {pid, _}, state)
      when status in [:none, :active] do
    case state.entries[key] do
      %{ticket: ^ticket, pid: ^pid} = entry ->
        {:reply, :ok, %{state | entries: Map.put(state.entries, key, %{entry | media: status})}}

      _ ->
        {:reply, {:error, :reservation_lost}, state}
    end
  end

  def handle_cast({:release, key, ticket}, state),
    do: {:noreply, remove(state, key, ticket, false)}

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    case Map.pop(state.refs, ref) do
      {nil, _} -> {:noreply, state}
      {{key, ticket}, refs} -> {:noreply, remove(%{state | refs: refs}, key, ticket, true)}
    end
  end

  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    wall = System.system_time(:millisecond)

    next =
      Enum.reduce(state.entries, state, fn {key, entry}, acc ->
        if entry.pid == nil and entry.media == :none and now - entry.at >= 8_000,
          do: remove(acc, key, entry.ticket, false),
          else: acc
      end)

    sweep_unkeyed_slots()
    next = sweep_keyed_actions(next)
    sweep_pending_wakes(now, wall)

    Process.send_after(self(), :sweep, 1_000)
    {:noreply, next}
  end

  defp sweep_unkeyed_slots do
    for {{:slot, class, index}, token, owner} <-
          :ets.match_object(@table, {{:slot, :_, :_}, :_, :_}),
        class in [:feed, :http_signal],
        not Process.alive?(owner) do
      :ets.select_delete(@table, [{{{:slot, class, index}, token, owner}, [], [true]}])
    end
  end

  defp sweep_keyed_actions(state) do
    feed_pid = self()

    next =
      Enum.reduce(:ets.match_object(@table, {{:action, :_}, :_, :_, :_}), state, fn
        {{:action, key}, index, token, owner}, acc when owner != feed_pid ->
          if Process.alive?(owner) do
            acc
          else
            case acc.entries[key] do
              %{media: :active} = entry ->
                remove(acc, key, entry.ticket, true)

              _ ->
                delete_action_pair(key, index, token)
                acc
            end
          end

        _, acc ->
          acc
      end)

    # Clean up any partial orphaned :signal slots whose action row is absent.
    live_indices =
      for {{:action, _}, idx, _, _} <- :ets.match_object(@table, {{:action, :_}, :_, :_, :_}),
          into: MapSet.new(),
          do: idx

    for {{:slot, :signal, index}, token, owner} <-
          :ets.match_object(@table, {{:slot, :signal, :_}, :_, :_}),
        owner != feed_pid and not MapSet.member?(live_indices, index) and
          not Process.alive?(owner) do
      :ets.select_delete(@table, [{{{:slot, :signal, index}, token, owner}, [], [true]}])
    end

    next
  end

  defp sweep_pending_wakes(now, wall) do
    for {{:peer, key}, ticket, _version, pid, grant, latest, true} <-
          :ets.match_object(@table, {{:peer, :_}, :_, :_, :_, :_, :_, true}),
        latest != nil do
      if Capability.current?(grant, now, wall) and is_pid(pid) and Process.alive?(pid) do
        send(pid, {:preview_ready, ticket})
      else
        clear_serialized(key, ticket)
      end
    end
  end

  defp delete_action_pair(key, index, token) do
    :ets.select_delete(@table, [{{{:action, key}, index, token, :_}, [], [true]}])
    :ets.select_delete(@table, [{{{:slot, :signal, index}, token, :_}, [], [true]}])
  end

  defp quarantine_action_pair(key) do
    case :ets.lookup(@table, {:action, key}) do
      [{{:action, ^key}, index, token, _owner}] ->
        :ets.insert(@table, [
          {{:slot, :signal, index}, token, self()},
          {{:action, key}, index, token, self()}
        ])

      _ ->
        :ok
    end
  end

  defp clear_serialized(key, ticket) do
    spec = [
      {
        {{:peer, key}, ticket, {:"$1", :_}, :"$2", :"$3", :_, :_},
        [],
        [
          {{{:const, {:peer, key}}, {:const, ticket}, {{{:+, :"$1", 1}, 0}}, :"$2", :"$3", nil,
            false}}
        ]
      }
    ]

    :ets.select_replace(@table, spec)
    :ok
  end

  defp reserve_entry(state, key, nil, source, count, create?) do
    cond do
      not create? ->
        {:reply, :absent, state}

      map_size(state.entries) >= state.config[:max_peers] or
          count >= state.config[:max_source_peers] ->
        {:reply, {:error, :capacity}, state}

      true ->
        reserve_new_entry(state, key, source)
    end
  end

  defp reserve_entry(state, _key, %{retiring: true}, _source, _count, _create?),
    do: {:reply, {:error, :retiring}, state}

  defp reserve_entry(state, _key, entry, source, count, _create?) do
    cond do
      entry.source != source and count >= state.config[:max_source_peers] ->
        {:reply, {:error, :capacity}, state}

      is_pid(entry.pid) ->
        {:reply, {:ok, entry.pid}, state}

      true ->
        {:reply, {:error, :busy}, state}
    end
  end

  defp reserve_new_entry(state, key, source) do
    ticket = make_ref()

    entry = %{
      ticket: ticket,
      pid: nil,
      at: System.monotonic_time(:millisecond),
      source: source,
      media: :none,
      retiring: false
    }

    {:reply, {:reserved, ticket}, %{state | entries: Map.put(state.entries, key, entry)}}
  end

  defp update_entry(state, key, entry, pid, grant) do
    source = Capability.source(grant)

    source_count =
      Enum.count(state.entries, fn {other, item} -> other != key and item.source == source end)

    if valid_update?(entry, pid, key, grant) and source_count < state.config[:max_source_peers] do
      case replace_source(entry, key, pid, grant, source) do
        :ok ->
          {:reply, :ok,
           %{state | entries: Map.put(state.entries, key, %{entry | source: source})}}

        :error ->
          {:reply, {:error, :source_or_grant_conflict}, state}
      end
    else
      {:reply, {:error, :source_or_grant_conflict}, state}
    end
  end

  defp valid_update?(entry, pid, key, grant) do
    not entry.retiring and current?(grant) and Capability.key(grant) == key and
      (is_nil(entry.pid) or entry.pid == pid)
  end

  defp replace_source(entry, key, pid, grant, source) do
    ticket = entry.ticket

    case :ets.lookup(@table, {:peer, key}) do
      [{{:peer, ^key}, ^ticket, _version, ^pid, old, _latest, _wake}]
      when old.claims == grant.claims ->
        spec = [
          {
            {{:peer, key}, ticket, {:"$1", :"$2"}, pid, old, :"$3", :"$4"},
            [],
            [
              {{{:const, {:peer, key}}, {:const, ticket}, {{:"$1", {:+, :"$2", 1}}},
                {:const, pid}, {:const, grant}, :"$3", :"$4"}}
            ]
          }
        ]

        if :ets.select_replace(@table, spec) == 1, do: :ok, else: :error

      _ ->
        # Revoke the old registration before installing the replacement row.
        :ets.delete_object(@sources, {entry.source, key, ticket})
        :ets.delete(@table, {:peer, key})
        :ets.insert(@table, {{:peer, key}, ticket, {1, 0}, pid, grant, nil, false})
        :ets.insert_new(@table, {{:rate, key, ticket}, :atomics.new(1, signed: false)})
        :ets.insert(@sources, {source, key, ticket})
        :ok
    end
  end

  defp remove(state, key, ticket, from_down?) do
    case state.entries[key] do
      %{ticket: ^ticket, media: :active} = entry ->
        # An owner exit is not evidence that its native Port/RTC resources stopped.
        # Keep both peer and signaling capacity unavailable until acknowledged cleanup.
        :ets.delete_object(@sources, {entry.source, key, ticket})
        :ets.delete(@table, {:peer, key})

        if from_down? or is_nil(entry.pid) or not Process.alive?(entry.pid) do
          quarantine_action_pair(key)
          %{state | entries: Map.put(state.entries, key, %{entry | pid: nil, retiring: true})}
        else
          # The peer process is still alive and owns cleanup; keep entry.pid so it can
          # report media_quiescent/3 and cleanly release capacity after native teardown.
          %{state | entries: Map.put(state.entries, key, %{entry | retiring: true})}
        end

      %{ticket: ^ticket} = entry ->
        :ets.delete_object(@sources, {entry.source, key, ticket})
        :ets.delete(@table, {:peer, key})
        :ets.delete(@table, {:rate, key, ticket})

        case :ets.lookup(@table, {:action, key}) do
          [{{:action, ^key}, index, token, _}] -> delete_action_pair(key, index, token)
          _ -> :ok
        end

        refs = Map.reject(state.refs, &release_ref(&1, {key, ticket}))
        %{state | entries: Map.delete(state.entries, key), refs: refs}

      _ ->
        state
    end
  end

  defp release_ref({ref, pair}, pair) do
    Process.demonitor(ref, [:flush])
    true
  end

  defp release_ref(_, _), do: false

  defp current?(grant),
    do:
      Capability.current?(
        grant,
        System.monotonic_time(:millisecond),
        System.system_time(:millisecond)
      )
end
