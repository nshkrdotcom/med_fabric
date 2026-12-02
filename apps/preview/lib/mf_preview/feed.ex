defmodule MedFabric.Preview.Feed do
  @moduledoc false
  use GenServer
  alias MedEx.Wire.FrameV1
  alias MedFabric.Preview.Capability
  @table :mf_preview_feed
  @sources :mf_preview_sources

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
    :ets.insert(@table, [{:feed_requests, 0}, {:signal_requests, 0}, {:http_signal_requests, 0}])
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
      [{{:peer, ^key}, ^ticket, pid, grant}] ->
        if Capability.source(grant) == source and Capability.current?(grant, now, wall) and
             to_string(frame.source_epoch) == grant.claims["source_epoch"] and
             feed_credit?(key, ticket) do
          publish_frame(key, ticket, source, frame, now, pid, grant.claims)
        end

      _ ->
        :ok
    end
  end

  defp publish_frame(key, ticket, source, frame, now, pid, claims) do
    :ets.insert(@table, {{:frame, key, ticket}, now, source, claims, frame})

    if :ets.insert_new(@table, {{:wake, key, ticket}, true}),
      do: send(pid, {:preview_ready, ticket})
  end

  def take(key, ticket) do
    # Clear before atomic take: a racing offer is included or leaves another wake.
    :ets.delete(@table, {:wake, key, ticket})

    case :ets.take(@table, {:frame, key, ticket}) do
      [{_, at, source, claims, frame}] -> {:ok, at, source, claims, frame}
      [] -> :empty
    end
  rescue
    ArgumentError -> :empty
  end

  def clear(key, ticket) do
    for kind <- [:frame, :wake], do: :ets.delete(@table, {kind, key, ticket})
    :ok
  rescue
    ArgumentError -> :ok
  end

  def enter(key, token), do: enter_request(:signal_requests, 4, key, token)
  def enter_signal(token), do: enter_request(:http_signal_requests, 4, token, token)
  def leave_signal(token), do: leave_request(:http_signal_requests, token, token)
  def enter_feed(token), do: enter_request(:feed_requests, 8, token, token)
  def leave(key, token), do: leave_request(:signal_requests, key, token)
  def leave_feed(token), do: leave_request(:feed_requests, token, token)

  defp enter_request(kind, limit, key, token) do
    count = :ets.update_counter(@table, kind, {2, 1})

    if count <= limit and :ets.insert_new(@table, {{:request, kind, key}, token, self()}) do
      true
    else
      :ets.update_counter(@table, kind, {2, -1})
      false
    end
  rescue
    ArgumentError -> false
  end

  defp leave_request(kind, key, token) do
    case :ets.lookup(@table, {:request, kind, key}) do
      [{_, ^token, owner} = entry] ->
        if :ets.select_delete(@table, [{entry, [], [true]}]) == 1,
          do: :ets.update_counter(@table, kind, {2, -1})

        owner

      _ ->
        :ok
    end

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
    case {state.entries[key], :ets.lookup(@table, {:request, :signal_requests, key})} do
      {%{pid: ^pid, retiring: false}, [{request, ^token, _}]} ->
        :ets.insert(@table, {request, token, pid})
        {:reply, :ok, state}

      _ ->
        {:reply, {:error, :reservation_lost}, state}
    end
  end

  def handle_call({:retire_request, key, token, pid}, _, state) do
    case {state.entries[key], :ets.lookup(@table, {:request, :signal_requests, key})} do
      {%{pid: ^pid} = entry, [{_, ^token, ^pid}]} ->
        :ets.delete_object(@sources, {entry.source, key, entry.ticket})
        clear(key, entry.ticket)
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

  def handle_cast({:release, key, ticket}, state), do: {:noreply, remove(state, key, ticket)}

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    case Map.pop(state.refs, ref) do
      {nil, _} -> {:noreply, state}
      {{key, ticket}, refs} -> {:noreply, remove(%{state | refs: refs}, key, ticket)}
    end
  end

  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)

    next =
      Enum.reduce(state.entries, state, fn {key, entry}, acc ->
        if entry.pid == nil and entry.media == :none and now - entry.at >= 8_000,
          do: remove(acc, key, entry.ticket),
          else: acc
      end)

    for {{:request, kind, key}, token, owner} <-
          :ets.match_object(@table, {{:request, :_, :_}, :_, :_}),
        not Process.alive?(owner),
        do: leave_request(kind, key, token)

    Process.send_after(self(), :sweep, 1_000)
    {:noreply, next}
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
      replace_source(entry, key, pid, grant, source)
      {:reply, :ok, %{state | entries: Map.put(state.entries, key, %{entry | source: source})}}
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
    :ets.delete_object(@sources, {entry.source, key, ticket})

    case :ets.lookup(@table, {:peer, key}) do
      [{_, ^ticket, ^pid, old}] when old.claims == grant.claims -> :ok
      _ -> clear(key, ticket)
    end

    :ets.insert(@table, {{:peer, key}, ticket, pid, grant})
    :ets.insert_new(@table, {{:rate, key, ticket}, :atomics.new(1, signed: false)})
    :ets.insert(@sources, {source, key, ticket})
  end

  defp remove(state, key, ticket) do
    case state.entries[key] do
      %{ticket: ^ticket, media: :active} = entry ->
        # An owner exit is not evidence that its native Port/RTC resources stopped.
        # Keep both peer and signaling capacity unavailable until acknowledged cleanup.
        :ets.delete_object(@sources, {entry.source, key, ticket})
        clear(key, ticket)
        :ets.delete(@table, {:peer, key})

        case :ets.lookup(@table, {:request, :signal_requests, key}) do
          [{request, token, _}] -> :ets.insert(@table, {request, token, self()})
          _ -> :ok
        end

        %{state | entries: Map.put(state.entries, key, %{entry | pid: nil, retiring: true})}

      %{ticket: ^ticket} = entry ->
        :ets.delete_object(@sources, {entry.source, key, ticket})
        clear(key, ticket)
        :ets.delete(@table, {:peer, key})
        :ets.delete(@table, {:rate, key, ticket})

        case :ets.lookup(@table, {:request, :signal_requests, key}) do
          [{_, token, _}] -> leave_request(:signal_requests, key, token)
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
