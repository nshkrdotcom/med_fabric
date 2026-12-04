defmodule MedFabric.Handheld.DeviceControl do
  @moduledoc "Independent device command owner with one reserved committed boundary and exact durable command history."
  use GenServer, restart: :temporary
  alias MedEx.{ContractRules, ControlInterlock, Serialization, StreamSpec}
  alias MedEx.Wire.FrameV1
  alias MedFabric.Handheld.{Diagnostics, Spool}
  alias MedFabric.Handheld.Spool.Metadata
  @cache_limit Metadata.max_commands()
  @result_keys ~w(id fingerprint boot target generation expected_epoch gain status epoch application reason)

  def start_link(opts) do
    case GenServer.start_link(__MODULE__, {self(), opts}) do
      {:error, {:shutdown, reason}} -> {:error, reason}
      result -> result
    end
  end

  def format_status(status), do: Diagnostics.format_status(status)

  def batch_committed(table, spec, batch) when is_list(batch) and batch != [] do
    with [{:control, ticket, owner, command, authority, :apply, :waiting} = slot] <-
           :ets.lookup(table, :control),
         true <- spec.stream_id == "audio" and command["boot"] == spec.boot_id,
         [{:authority, binding, deadline}] <- :ets.lookup(table, :authority),
         true <-
           binding == authority.binding and binding["acquisition"] == spec.acquisition_id and
             binding["profile"] == "paired_exam" and
             System.monotonic_time(:millisecond) < min(deadline, authority.deadline),
         {q, <<"MEX1", _::binary>> = raw, _, _} <- hd(batch),
         {:ok, %{stream_number: 1} = frame} <- FrameV1.decode(raw),
         true <- frame.source_epoch == spec.source_epoch and frame.sequence == q,
         {_, _, end_sequence, end_sample} <- List.last(batch),
         [{:device_control, pid}] <- :ets.lookup(table, :device_control) do
      boundary = %{
        acquisition: spec.acquisition_id,
        source: spec.source_ref,
        boot: spec.boot_id,
        binding: binding,
        source_epoch: spec.source_epoch,
        descriptor_ref: spec.descriptor_ref,
        batch: "#{q}-#{frame.first_sample}.batch",
        first_sequence: q,
        first_sample: frame.first_sample,
        end_sequence: end_sequence,
        end_sample: end_sample,
        committed_at: System.monotonic_time(:millisecond)
      }

      replacement = {:control, ticket, owner, command, authority, :apply, boundary}

      if :ets.select_replace(table, [{slot, [], [{:const, replacement}]}]) == 1,
        do: send(pid, {:batch_committed, ticket})
    else
      _ -> :ok
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def batch_committed(_, _, _), do: :ok

  def control(pid, table, operation, command, authority) when operation in [:apply, :readback] do
    ticket = make_ref()

    with true <- is_pid(pid) and Process.alive?(pid),
         {:ok, _} <- technical_command(command, authority, System.monotonic_time(:millisecond)),
         true <-
           :ets.insert_new(
             table,
             {:control, ticket, self(), command, authority, operation, :waiting}
           ) do
      send(pid, {:control, ticket})
      {:ok, ticket}
    else
      false -> {:error, :busy}
      error -> error
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  def init({caller, opts}) do
    case initialize(opts) do
      {:stop, reason} ->
        Process.unlink(caller)
        {:stop, {:shutdown, reason}}

      success ->
        success
    end
  end

  defp initialize(
         {%{
            "spool" => root,
            "spool_owner" => owner,
            "source" => %StreamSpec{stream_id: "audio"} = source
          }, boot, table}
       )
       when is_binary(root) and is_pid(owner) and is_binary(boot) and source.boot_id == boot do
    file = Path.join(root, "monitor.json")

    with {:ok, ledger} <- load_ledger(file, boot),
         :ok <- register_control(table, boot, ledger) do
      {:ok,
       %{
         spool_owner: owner,
         ledger: ledger,
         table: table,
         pending: nil,
         boot: boot,
         source: Map.take(source, [:acquisition_id, :source_ref, :source_epoch, :descriptor_ref])
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp initialize(_), do: {:stop, :invalid_monitor_options}

  defp register_control(table, boot, ledger) do
    :ets.insert(table, [
      {:device_control, self()},
      {:derived_config, boot, ledger["epoch"], ledger["gain"], 0}
    ])

    :ok
  rescue
    ArgumentError -> {:error, :session_unavailable}
  end

  def load_ledger(file, boot) do
    case Spool.read_json(file, :missing) do
      :missing -> {:ok, %{"boot" => boot, "epoch" => "0", "gain" => "unity", "cache" => %{}}}
      ledger -> with :ok <- valid_ledger(ledger, boot), do: {:ok, ledger}
    end
  rescue
    _ in [File.Error, JSON.DecodeError, ArgumentError] -> {:error, :invalid_monitor_ledger}
  end

  defp valid_ledger(
         %{"boot" => boot, "epoch" => epoch, "gain" => gain, "cache" => cache} = ledger,
         boot
       )
       when map_size(ledger) == 4 and is_map(cache) and map_size(cache) <= @cache_limit do
    with true <- ContractRules.id?(boot) and gain in ["unity", "half"],
         {:ok, number} <- Serialization.parse_uint64(epoch),
         true <- number <= 0xFFFFFFFE,
         true <- Enum.all?(cache, fn {id, entry} -> valid_entry?(id, entry, boot, number) end) do
      :ok
    else
      _ -> {:error, :invalid_monitor_ledger}
    end
  end

  defp valid_ledger(_, _), do: {:error, :invalid_monitor_ledger}

  defp valid_entry?(id, %{"command" => command, "result" => result} = entry, boot, actual_epoch)
       when map_size(entry) == 2 and is_map(command) and is_map(result) do
    authority = %{boot: boot, generation: command["generation"], nonce: "ledger", deadline: 1}

    with true <- id == command["id"] and command["boot"] == boot,
         true <-
           Enum.sort(Map.keys(command)) ==
             Enum.sort(~w(id fingerprint boot target generation expected_epoch gain op)),
         {:ok, _} <- technical_command(command, authority, 0),
         true <- Enum.all?(Map.keys(result), &(&1 in @result_keys)),
         true <-
           Map.take(result, ~w(id fingerprint boot target generation expected_epoch gain)) ==
             Map.take(command, ~w(id fingerprint boot target generation expected_epoch gain)),
         true <- result["status"] in ["applied", "rejected", "outcome_unknown"],
         {:ok, epoch} <- Serialization.parse_uint64(result["epoch"]),
         true <- epoch <= actual_epoch,
         %{"observed_at" => observed, "first_sample" => first} = application <-
           result["application"],
         true <- map_size(application) == 2,
         {:ok, _} <- Serialization.parse_uint64(observed),
         true <- first == "unknown" or match?({:ok, _}, Serialization.parse_uint64(first)),
         true <-
           result["reason"] == nil or
             (is_binary(result["reason"]) and byte_size(result["reason"]) <= 96) do
      result["status"] != "applied" or
        (first != "unknown" and epoch == String.to_integer(command["expected_epoch"]) + 1)
    else
      _ -> false
    end
  end

  defp valid_entry?(_, _, _, _), do: false

  def handle_info(message, state),
    do: Diagnostics.protect("device_control", state, fn -> dispatch_info(message, state) end)

  defp dispatch_info({:control, ticket}, state) do
    case control_slot(state.table) do
      {:ok, {^ticket, owner, wire, authority, operation}} ->
        process_control(state, ticket, owner, wire, authority, operation)

      _ ->
        {:noreply, state}
    end
  end

  defp dispatch_info({:control_expired, ticket}, %{pending: %{ticket: ticket} = pending} = state) do
    if System.monotonic_time(:millisecond) >= pending.authority.deadline,
      do: reject(state, ticket, pending.owner, pending.wire, "expired"),
      else: {:noreply, state}
  end

  defp dispatch_info({:control_expired, _}, state), do: {:noreply, state}

  defp dispatch_info({:batch_committed, ticket}, %{pending: %{ticket: ticket} = pending} = state) do
    case :ets.lookup(state.table, :control) do
      [{:control, ^ticket, _, _, authority, :apply, boundary}] when is_map(boundary) ->
        with true <- current_authority?(state, authority),
             true <-
               boundary.boot == state.boot and boundary.binding == authority.binding and
                 boundary.acquisition == state.source.acquisition_id and
                 boundary.source == state.source.source_ref and
                 boundary.source_epoch == state.source.source_epoch and
                 boundary.descriptor_ref == state.source.descriptor_ref,
             true <- boundary.committed_at < authority.deadline,
             {:ok, %{expired: false}} <-
               technical_command(pending.wire, authority, System.monotonic_time(:millisecond)) do
          epoch = String.to_integer(state.ledger["epoch"]) + 1

          applied =
            result(pending.wire, state, "applied", to_string(boundary.first_sample), nil)
            |> Map.put("epoch", to_string(epoch))

          ledger =
            state.ledger
            |> Map.put("epoch", to_string(epoch))
            |> Map.put("gain", pending.wire["gain"])

          # Persist the exact effect boundary and new configuration before publication.
          next = persist_result(%{state | ledger: ledger}, pending.wire, applied)

          :ets.insert(
            state.table,
            {:derived_config, state.boot, to_string(epoch), pending.wire["gain"],
             boundary.first_sample}
          )

          complete(next, ticket, pending.owner, applied)
        else
          _ -> reject(state, ticket, pending.owner, pending.wire, "missed_committed_boundary")
        end

      _ ->
        reject(state, ticket, pending.owner, pending.wire, "missing_committed_boundary")
    end
  end

  defp dispatch_info({:batch_committed, _}, state), do: {:noreply, state}
  defp dispatch_info(_, state), do: {:noreply, state}

  defp reject(state, ticket, owner, wire, reason) do
    result = result(wire, state, "rejected", "unknown", reason)

    next =
      if map_size(state.ledger["cache"]) < @cache_limit,
        do: persist_result(state, wire, result),
        else: state

    complete(next, ticket, owner, result)
  end

  defp persist_result(state, command, result) do
    command = Map.take(command, ~w(id fingerprint boot target generation expected_epoch gain op))

    ledger =
      put_in(state.ledger, ["cache", command["id"]], %{"command" => command, "result" => result})

    :ok = Spool.write_metadata(state.spool_owner, "monitor.json", JSON.encode!(ledger))
    %{state | ledger: ledger}
  end

  defp complete(state, ticket, owner, result) do
    if state.pending && state.pending.ticket == ticket,
      do: Process.cancel_timer(state.pending.timer)

    release(state.table, ticket)
    send(owner, {:med_ex_monitor, ticket, result})
    {:noreply, %{state | pending: nil}}
  end

  defp result(command, state, status, first, reason) do
    Map.take(command, ~w(id fingerprint boot target generation expected_epoch gain))
    |> Map.merge(%{
      "status" => status,
      "epoch" => state.ledger["epoch"],
      "application" => %{
        "observed_at" => to_string(System.system_time(:microsecond)),
        "first_sample" => first
      }
    })
    |> then(fn result -> if reason, do: Map.put(result, "reason", reason), else: result end)
  end

  defp internal_result(result) do
    identity = %{
      id: result["id"],
      fingerprint: result["fingerprint"],
      boot_id: result["boot"],
      target: result["target"],
      generation: String.to_integer(result["generation"])
    }

    case result["status"] do
      "applied" ->
        first = result["application"]["first_sample"]

        Map.merge(identity, %{
          outcome: :applied,
          epoch: String.to_integer(result["epoch"]),
          application: %{
            observed_at: String.to_integer(result["application"]["observed_at"]),
            first_sample: if(first == "unknown", do: :unknown, else: String.to_integer(first))
          }
        })

      "rejected" ->
        Map.merge(identity, %{outcome: :rejected, reason: result["reason"]})

      "outcome_unknown" ->
        Map.put(identity, :outcome, :outcome_unknown)
    end
  end

  defp current_authority?(state, authority) do
    expected = authority[:binding]

    case :ets.lookup(state.table, :authority) do
      [{:authority, ^expected, deadline}] when is_map(expected) ->
        System.monotonic_time(:millisecond) < min(deadline, authority.deadline)

      _ ->
        false
    end
  rescue
    ArgumentError -> false
  end

  defp technical_command(wire, authority, now) when is_map(wire) and is_map(authority) do
    with true <- Enum.all?(~w(id boot target), &ContractRules.id?(wire[&1])),
         true <-
           is_binary(wire["fingerprint"]) and
             Regex.match?(~r/\A[0-9a-f]{64}\z/, wire["fingerprint"]),
         true <-
           wire["target"] == "handheld_monitor" and wire["gain"] in ["unity", "half"] and
             wire["op"] == "set_monitor_gain",
         {:ok, generation} <- Serialization.parse_uint64(wire["generation"]),
         true <- generation > 0 and generation <= 0x7FFFFFFFFFFFFFFF,
         {:ok, epoch} <- Serialization.parse_uint64(wire["expected_epoch"]),
         true <- epoch <= 0xFFFFFFFD,
         true <-
           authority[:boot] == wire["boot"] and authority[:generation] == wire["generation"] and
             ContractRules.id?(authority[:nonce]),
         true <- is_integer(authority[:deadline]) do
      {:ok,
       %{
         id: wire["id"],
         fingerprint: wire["fingerprint"],
         boot_id: wire["boot"],
         target: wire["target"],
         generation: generation,
         expected_epoch: epoch,
         value: wire["gain"],
         expired: now >= authority.deadline
       }}
    else
      _ -> {:error, :invalid_command}
    end
  end

  defp technical_command(_, _, _), do: {:error, :invalid_command}

  defp control_slot(table) do
    case :ets.lookup(table, :control) do
      [{:control, ticket, owner, command, authority, operation, _boundary}] ->
        {:ok, {ticket, owner, command, authority, operation}}

      _ ->
        :empty
    end
  rescue
    ArgumentError -> :empty
  end

  defp release(table, ticket) do
    :ets.select_delete(table, [{{:control, ticket, :_, :_, :_, :_, :_}, [], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  def terminate(_, state) do
    if state.pending do
      Process.cancel_timer(state.pending.timer)
      release(state.table, state.pending.ticket)
    end

    :ets.delete(state.table, :device_control)
    :ok
  rescue
    # The Session owns ETS and may already have exited before its children.
    ArgumentError -> :ok
  end

  defp command_cache(state, wire) do
    case Map.fetch(state.ledger["cache"], wire["id"]) do
      {:ok, entry} ->
        {:ok, technical} =
          technical_command(
            entry["command"],
            %{
              boot: entry["command"]["boot"],
              generation: entry["command"]["generation"],
              nonce: "ledger",
              deadline: 1
            },
            0
          )

        {:cached,
         %{
           fingerprint: technical.fingerprint,
           command: Map.delete(technical, :expired),
           result: internal_result(entry["result"])
         }}

      :error ->
        :missing
    end
  end

  defp schedule_command(state, ticket, owner, wire, authority, now) do
    if current_authority?(state, authority) do
      delay = max(0, authority.deadline - now)
      timer = Process.send_after(self(), {:control_expired, ticket}, delay)

      case :ets.lookup(state.table, :control) do
        [{:control, ^ticket, _, _, _, _, boundary}] when is_map(boundary) ->
          send(self(), {:batch_committed, ticket})

        _ ->
          :ok
      end

      {:noreply,
       %{
         state
         | pending: %{
             ticket: ticket,
             owner: owner,
             wire: wire,
             authority: authority,
             timer: timer
           }
       }}
    else
      reject(state, ticket, owner, wire, "expired")
    end
  end

  defp decide_command(state, ticket, owner, wire, authority, operation, now, {cache, command}) do
    capacity = map_size(state.ledger["cache"]) < @cache_limit

    case ControlInterlock.device_decide(
           cache,
           command,
           String.to_integer(state.ledger["epoch"]),
           capacity
         ) do
      {:cached, _} ->
        complete(state, ticket, owner, state.ledger["cache"][wire["id"]]["result"])

      {:execute_and_persist_result, _}
      when operation == :apply and capacity ->
        schedule_command(state, ticket, owner, wire, authority, now)

      decision
      when operation == :readback and decision != {:error, :command_id_conflict} ->
        complete(
          state,
          ticket,
          owner,
          result(wire, state, "outcome_unknown", "unknown", "no_exact_history")
        )

      {:error, :expired} ->
        reject(state, ticket, owner, wire, "expired")

      {:error, :command_id_conflict} ->
        complete(
          state,
          ticket,
          owner,
          result(wire, state, "outcome_unknown", "unknown", "command_conflict")
        )

      _ ->
        reject(state, ticket, owner, wire, "not_applied")
    end
  end

  defp process_control(state, ticket, owner, wire, authority, operation) do
    now = System.monotonic_time(:millisecond)

    case technical_command(wire, authority, now) do
      {:ok, command} ->
        cache = command_cache(state, wire)

        decide_command(state, ticket, owner, wire, authority, operation, now, {cache, command})

      {:error, _} ->
        complete(
          state,
          ticket,
          owner,
          result(wire, state, "rejected", "unknown", "invalid_authority")
        )
    end
  end
end
