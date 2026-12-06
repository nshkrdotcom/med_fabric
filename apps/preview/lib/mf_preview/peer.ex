defmodule MedFabric.Preview.Peer do
  @moduledoc "One temporary viewer owns one encoder and one opaque RTC peer."
  use GenServer, restart: :temporary, shutdown: 9_000
  alias MedEx.Opus.Provider, as: Opus
  alias MedEx.RTC.Provider, as: RTC
  alias MedFabric.Preview.{Capability, Feed, LogPrivacy, Timeline}
  @close_ms 8_000

  def start_link(opts) do
    case GenServer.start_link(__MODULE__, {self(), opts},
           name: {:via, Registry, {MedFabric.Preview.Registry, Capability.key(opts.grant)}}
         ) do
      {:error, {:shutdown, reason}} -> {:error, reason}
      result -> result
    end
  end

  def action(grant, operation, body, config) do
    key = Capability.key(grant)
    token = make_ref()
    deadline = min(grant.deadline, now() + action_budget(operation))

    cond do
      now() >= deadline or not current?(grant) ->
        {:error, :expired}

      Feed.enter(key, token) ->
        start_request(key, token, operation, grant, body, config, deadline)

      true ->
        {:error, :busy}
    end
  catch
    :exit, reason ->
      LogPrivacy.failure("peer_action", reason, __STACKTRACE__)
      {:error, :unavailable}
  end

  defp start_request(key, token, operation, grant, body, config, deadline) do
    with {:ok, pid} <- find_peer(grant, operation, config),
         :ok <- Feed.bind_request(key, token, pid) do
      call_peer(pid, key, token, operation, grant, body, deadline)
    else
      error ->
        Feed.leave(key, token)
        error
    end
  end

  defp call_peer(pid, key, token, operation, grant, body, deadline) do
    GenServer.call(
      pid,
      {:action, token, operation, grant, body, deadline},
      max(1, deadline - now())
    )
  catch
    :exit, reason ->
      # Retain the slot until the native owner has settled.
      Feed.retire_request(key, token, pid)
      send(pid, {:retire_request, token})
      LogPrivacy.failure("peer_call", reason, __STACKTRACE__)
      {:error, :media_outcome_unknown}
  end

  defp find_peer(grant, operation, config) do
    case Feed.reserve(grant, operation == "offer") do
      {:ok, pid} ->
        {:ok, pid}

      :absent ->
        {:error, :disconnected}

      {:reserved, ticket} ->
        key = Capability.key(grant)
        opts = %{grant: grant, ticket: ticket, config: config}

        start_reserved_peer(key, ticket, opts)

      error ->
        error
    end
  end

  defp start_reserved_peer(key, ticket, opts) do
    case DynamicSupervisor.start_child(MedFabric.Preview.Peers, {__MODULE__, opts}) do
      {:ok, pid} ->
        attach_reserved_peer(key, ticket, pid)

      error ->
        Feed.release(key, ticket)
        error
    end
  end

  defp attach_reserved_peer(key, ticket, pid) do
    case Feed.attach(key, ticket, pid) do
      :ok ->
        {:ok, pid}

      error ->
        Process.exit(pid, :kill)
        Feed.release(key, ticket)
        error
    end
  end

  def init({caller, opts}) do
    Process.flag(:trap_exit, true)
    key = Capability.key(opts.grant)

    with true <- current?(opts.grant), :ok <- Feed.update(key, opts.ticket, self(), opts.grant) do
      token = make_ref()

      timer =
        Process.send_after(
          self(),
          {:deadline, token},
          max(0, opts.grant.deadline - System.monotonic_time(:millisecond))
        )

      {:ok,
       %{
         key: key,
         ticket: opts.ticket,
         config: opts.config,
         grant: opts.grant,
         encoder: nil,
         encoder_ref: nil,
         peer: nil,
         peer_ref: nil,
         pending: nil,
         status: "disconnected",
         timeline: Timeline.new(),
         timer: timer,
         timer_token: token,
         last_operation: 0,
         media_unknown: false,
         cleanup: :pending,
         last_activity: System.monotonic_time(:millisecond),
         drops: 0
       }}
    else
      _ ->
        Process.unlink(caller)
        {:stop, {:shutdown, :expired_authority}}
    end
  end

  def handle_call({:action, token, operation, grant, body, deadline}, _from, state) do
    result =
      if now() < deadline and current?(grant),
        do: action_call({operation, grant, body}, deadline, state),
        else: {:stop, :normal, {:error, :expired}, state}

    case result do
      {:reply, reply, next} ->
        Feed.leave(state.key, token)
        {:reply, reply, next}

      stopped ->
        stopped
    end
  end

  def handle_call(_, _, state), do: {:reply, {:error, :denied}, state}

  defp action_call({"offer", grant, %{"sdp" => sdp}}, deadline, state) do
    with true <- current?(state.grant) and current?(grant),
         :ok <- replacement_allowed(state.grant, grant) do
      replace_media(state, grant, sdp, deadline)
    else
      _ -> {:reply, {:error, :denied}, state}
    end
  end

  defp action_call({"renew", grant, _}, _, state) do
    with true <- current?(state.grant) and current?(grant),
         {:ok, fresh} <- Capability.renew(state.grant, grant),
         :ok <- Feed.update(state.key, state.ticket, self(), fresh) do
      renew_media(state, fresh)
    else
      _ -> {:reply, {:error, :denied}, state}
    end
  end

  defp action_call({operation, grant, _}, _, state) when operation in ["status", "close"] do
    peer_current? = current?(state.grant)
    request_current? = current?(grant)
    same_viewer? = Capability.key(state.grant) == Capability.key(grant)
    same_source? = Capability.source(state.grant) == Capability.source(grant)

    cond do
      not (peer_current? and request_current? and same_viewer?) ->
        {:reply, {:error, :denied}, state}

      same_source? ->
        if operation == "close",
          do: close_media(state),
          else:
            {:reply, {:ok, %{"state" => state.status, "dropped_frames" => state.drops}}, state}

      operation == "status" and replacement_allowed(state.grant, grant) == :ok ->
        {:reply, {:ok, %{"state" => "source_changed"}}, state}

      true ->
        {:reply, {:error, :denied}, state}
    end
  end

  defp action_call(_, _, state), do: {:reply, {:error, :denied}, state}

  defp close_media(state) do
    # Authority was checked before admission. Cleanup owns its budget even if
    # the shorter grant/request deadline ends the HTTP caller's wait.
    case retire_media(state, now() + @close_ms) do
      {:ok, cleaned} -> {:stop, :normal, {:ok, %{"state" => "closed"}}, cleaned}
      _ -> {:stop, :normal, {:error, :media_outcome_unknown}, %{state | media_unknown: true}}
    end
  end

  defp action_budget("offer"), do: 8_000
  defp action_budget("close"), do: @close_ms
  defp action_budget(_), do: 2_000

  defp renew_media(state, fresh) do
    case RTC.renew_lease(state.peer, fresh.deadline) do
      :ok ->
        if current?(fresh),
          do: {:reply, {:ok, %{"state" => state.status}}, arm_deadline(%{state | grant: fresh})},
          else: {:stop, :normal, {:error, :expired_authority}, state}

      {:error, {:outcome_unknown, _}} = failure ->
        LogPrivacy.failure("peer_renew", failure)
        # As with unknown startup cleanup, do not release native capacity
        # merely because the owner or its wrapper has died.
        {:stop, :normal, {:error, :media_outcome_unknown}, %{state | media_unknown: true}}

      failure ->
        LogPrivacy.failure("peer_renew", failure)
        {:stop, :normal, {:error, :denied}, state}
    end
  end

  def handle_info({:retire_request, _}, state), do: {:stop, :normal, state}

  def handle_info({:preview_ready, ticket}, %{ticket: ticket, pending: nil} = state) do
    advance_feed(state)
  end

  # While encoding, leave one replacement in the slot; completion consumes it.
  def handle_info({:preview_ready, _}, state), do: {:noreply, state}

  def handle_info({:deadline, token}, %{timer_token: token} = state) do
    now = System.monotonic_time(:millisecond)

    if not current?(state.grant) or now - state.last_activity >= 65_000,
      do: {:stop, :normal, state},
      else: {:noreply, arm_deadline(state)}
  end

  def handle_info({:deadline, _}, state), do: {:noreply, state}

  def handle_info({:med_ex_rtc, ref, status}, %{peer_ref: ref} = state)
      when status in [:closed, :failed, :disconnected] do
    LogPrivacy.failure("peer_rtc_state", status)
    {:stop, :normal, state}
  end

  def handle_info({:med_ex_rtc, ref, status}, %{peer_ref: ref} = state)
      when status in [:connecting, :connected, :new],
      do: {:noreply, %{state | status: to_string(status)}}

  def handle_info(
        {:DOWN, ref, :process, encoder, _},
        %{encoder_ref: ref, encoder: encoder} = state
      ),
      do: {:stop, :normal, %{state | media_unknown: true}}

  def handle_info({:EXIT, encoder, _}, %{encoder: encoder} = state),
    do: {:stop, :normal, %{state | media_unknown: true}}

  def handle_info({:med_ex_encode_failed, id, reason}, %{pending: %{id: id}} = state) do
    LogPrivacy.failure("peer_encode", reason)
    {:stop, :normal, state}
  end

  def handle_info(
        {:med_ex_encoded, id, sample, packet},
        %{pending: %{id: id, sample: sample} = pending} = state
      ) do
    now = System.monotonic_time(:millisecond)

    cond do
      not current?(state.grant) ->
        {:stop, :normal, state}

      now - pending.at > 200 or state.status != "connected" or
          pending.claims != state.grant.claims ->
        advance_feed(%{state | pending: nil, drops: state.drops + 1})

      true ->
        case RTC.send_opus(
               state.peer,
               packet,
               pending.plan.sequence,
               pending.plan.tick,
               min(state.grant.deadline, pending.at + 200)
             ) do
          :ok ->
            advance_feed(
              arm_deadline(%{
                state
                | pending: nil,
                  timeline: Timeline.submitted(pending.plan),
                  last_activity: now
              })
            )

          {:error, {:not_committed, :expired}} ->
            advance_feed(%{state | pending: nil, drops: state.drops + 1})

          failure ->
            LogPrivacy.failure("peer_rtp_send", failure)
            {:stop, :normal, state}
        end
    end
  end

  def handle_info({:med_ex_encoded, _, _, _}, state), do: {:stop, :normal, state}
  def handle_info({:med_ex_encode_failed, _, _}, state), do: {:stop, :normal, state}
  def handle_info(_, state), do: {:noreply, state}

  defp accept_media(key, grant, answer, next, deadline) do
    with true <- now() < deadline and current?(grant),
         :ok <- Feed.update(key, next.ticket, self(), grant),
         true <- now() < deadline and current?(grant) do
      {:reply, {:ok, %{"sdp" => answer, "state" => "connecting"}}, arm_deadline(next)}
    else
      _ -> {:stop, :normal, {:error, :expired_authority}, next}
    end
  end

  defp arm_deadline(state) do
    Process.cancel_timer(state.timer)
    token = make_ref()
    deadline = min(state.grant.deadline, state.last_activity + 65_000)

    timer =
      Process.send_after(
        self(),
        {:deadline, token},
        max(0, deadline - System.monotonic_time(:millisecond))
      )

    %{state | timer: timer, timer_token: token}
  end

  defp advance_feed(state) do
    if current?(state.grant) do
      case feed(state, System.monotonic_time(:millisecond)) do
        {:stop, next} -> {:stop, :normal, next}
        next -> {:noreply, next}
      end
    else
      {:stop, :normal, state}
    end
  end

  defp feed(state, now) do
    case Feed.take(state.key, state.ticket) do
      {:ok, at, source, claims, frame} ->
        if claims == state.grant.claims,
          do: admit_frame(state, now, at, source, frame),
          else: %{state | drops: state.drops + 1}

      :empty ->
        state
    end
  end

  defp admit_frame(state, now, at, source, frame) do
    epoch = state.grant.claims["source_epoch"]

    cond do
      source != Capability.source(state.grant) ->
        %{state | drops: state.drops + 1}

      to_string(frame.source_epoch) != epoch ->
        {:stop, state}

      now - at > 200 or state.status != "connected" or state.pending != nil ->
        %{state | drops: state.drops + 1}

      not current?(state.grant) ->
        {:stop, state}

      true ->
        plan_frame(state, frame, at)
    end
  end

  defp plan_frame(state, frame, at) do
    case Timeline.plan(state.timeline, frame.first_sample, {48_000, 1}) do
      {:ok, plan} -> offer_frame(state, frame, at, plan)
      _ -> {:stop, state}
    end
  end

  defp offer_frame(state, frame, at, plan) do
    id = state.last_operation + 1

    case Opus.offer(state.encoder, id, frame.first_sample, frame.payload) do
      :ok ->
        %{
          state
          | last_operation: id,
            pending: %{
              id: id,
              sample: frame.first_sample,
              plan: plan,
              at: at,
              claims: state.grant.claims
            }
        }

      {:error, :busy} ->
        %{state | drops: state.drops + 1}

      _ ->
        {:stop, state}
    end
  end

  defp replacement_allowed(old, next) do
    cond do
      Capability.key(old) != Capability.key(next) ->
        {:error, :wrong_owner}

      old.claims == next.claims ->
        :ok

      next.issued <= old.issued ->
        {:error, :stale_authority}

      Map.take(old.claims, ~w(source_kind profile)) !=
          Map.take(next.claims, ~w(source_kind profile)) ->
        {:error, :wrong_source}

      String.to_integer(next.claims["generation"]) < String.to_integer(old.claims["generation"]) ->
        {:error, :stale_generation}

      next.claims["generation"] == old.claims["generation"] and
          Capability.source(old) != Capability.source(next) ->
        {:error, :source_conflict}

      true ->
        :ok
    end
  end

  defp replace_media(state, grant, sdp, deadline) do
    case retire_media(state, now() + @close_ms) do
      {:ok, stopped} -> activate_replacement(state, stopped, grant, sdp, deadline)
      _ -> {:stop, :normal, {:error, :media_outcome_unknown}, %{state | media_unknown: true}}
    end
  end

  defp activate_replacement(state, stopped, grant, sdp, deadline) do
    if now() < deadline and current?(grant) do
      start_replacement(state, stopped, grant, sdp, deadline)
    else
      {:stop, :normal, {:error, :expired}, stopped}
    end
  end

  defp start_replacement(state, stopped, grant, sdp, deadline) do
    case Feed.media_active(state.key, state.ticket) do
      :ok ->
        # Replayed authority retains its original monotonic deadline.
        grant = if state.grant.claims == grant.claims, do: state.grant, else: grant
        Feed.clear(state.key, state.ticket)
        negotiate(%{stopped | cleanup: :pending}, grant, sdp, deadline)

      _ ->
        {:stop, :normal, {:error, :media_outcome_unknown}, %{stopped | media_unknown: true}}
    end
  end

  defp negotiate(stopped, grant, sdp, deadline) do
    case open_media(grant, sdp, stopped.config, deadline, stopped.ticket) do
      {:ok, encoder, peer, answer} ->
        next = %{
          stopped
          | grant: grant,
            encoder: encoder,
            encoder_ref: Process.monitor(encoder),
            peer: peer,
            peer_ref: RTC.peer_ref(peer),
            status: "connecting",
            timeline: Timeline.new(),
            last_operation: 0,
            last_activity: System.monotonic_time(:millisecond)
        }

        accept_media(stopped.key, grant, answer, next, deadline)

      {:error, reason, cleanup} ->
        LogPrivacy.failure("peer_negotiate", reason)

        {:stop, :normal, {:error, reason},
         %{stopped | media_unknown: cleanup == :unknown, cleanup: cleanup}}
    end
  end

  defp open_media(grant, sdp, config, deadline, ticket) do
    if current?(grant) and now() < deadline do
      case Opus.start_link(owner: self()) do
        {:ok, encoder} ->
          open_rtc(grant, sdp, config, encoder, deadline, ticket)

        _ ->
          {:error, :encoder_unavailable, :unknown}
      end
    else
      {:error, :expired, :quiescent}
    end
  end

  defp open_rtc(grant, sdp, config, encoder, deadline, ticket) do
    result =
      if current?(grant) and now() < deadline,
        do:
          RTC.answer(sdp,
            owner: self(),
            lease_deadline: grant.deadline,
            ice_servers: config[:ice_servers],
            ice_transport_policy: config[:ice_transport_policy]
          ),
        else: {:error, :expired}

    finish_negotiation(result, grant, encoder, deadline, ticket)
  end

  defp finish_negotiation({:ok, peer, answer}, grant, encoder, deadline, ticket) do
    if current?(grant) and now() < deadline do
      {:ok, encoder, peer, answer}
    else
      cleanup_deadline = now() + @close_ms
      rtc = RTC.close(peer)
      opus = stop_encoder(encoder, cleanup_deadline)
      negotiation_failed(grant, ticket, rtc == :ok and opus == :ok, cleanup_deadline)
    end
  end

  defp finish_negotiation({:error, reason}, grant, encoder, _deadline, ticket) do
    cleanup_deadline = now() + @close_ms
    opus = stop_encoder(encoder, cleanup_deadline)

    known_refusal =
      reason in [
        :expired,
        :invalid_offer,
        :invalid_owner_or_options,
        :invalid_offer_or_options,
        :negotiation_failed,
        :negotiation_abandoned
      ]

    negotiation_failed(grant, ticket, opus == :ok and known_refusal, cleanup_deadline)
  end

  defp negotiation_failed(grant, ticket, true, deadline) do
    case acknowledge_quiescence(Capability.key(grant), ticket, deadline) do
      :ok -> {:error, :negotiation_failed, :complete}
      _ -> {:error, :negotiation_failed, :unknown}
    end
  end

  defp negotiation_failed(_grant, _ticket, false, _deadline),
    do: {:error, :negotiation_failed, :unknown}

  defp current?(grant),
    do:
      Capability.current?(
        grant,
        System.monotonic_time(:millisecond),
        System.system_time(:millisecond)
      )

  defp retire_media(%{media_unknown: true}, _deadline), do: {:error, :media_outcome_unknown}
  defp retire_media(%{cleanup: :complete} = state, _deadline), do: {:ok, state}

  defp retire_media(state, deadline) do
    rtc = if state.peer, do: RTC.close(state.peer), else: :ok
    opus = if state.encoder, do: stop_encoder(state.encoder, deadline), else: :ok

    with :ok <- rtc,
         :ok <- opus,
         :ok <- acknowledge_quiescence(state.key, state.ticket, deadline) do
      if state.encoder_ref, do: Process.demonitor(state.encoder_ref, [:flush])
      # Old provider death precedes draining its untagged completion messages.
      # No new encoder exists yet, so IDs from another incarnation cannot match.
      flush_encoder_messages()

      {:ok,
       %{
         state
         | peer: nil,
           peer_ref: nil,
           encoder: nil,
           encoder_ref: nil,
           pending: nil,
           status: "disconnected",
           media_unknown: false,
           cleanup: :complete
       }}
    else
      _ -> {:error, :media_outcome_unknown}
    end
  end

  defp acknowledge_quiescence(key, ticket, deadline) do
    remaining = deadline - now()

    if remaining > 0,
      do: Feed.media_quiescent(key, ticket, min(1_000, remaining)),
      else: {:error, :media_outcome_unknown}
  catch
    :exit, _ -> {:error, :media_outcome_unknown}
  end

  defp stop_encoder(encoder, deadline) do
    ref = Process.monitor(encoder)
    result = if now() < deadline, do: Opus.stop(encoder), else: {:error, :encoder_cleanup_unknown}

    stopped =
      if result == :ok do
        receive do
          {:DOWN, ^ref, :process, ^encoder, _} -> :ok
        after
          min(1_000, max(0, deadline - now())) -> {:error, :encoder_cleanup_unknown}
        end
      else
        result
      end

    Process.demonitor(ref, [:flush])
    stopped
  end

  defp flush_encoder_messages do
    receive do
      {:med_ex_encoded, _, _, _} -> flush_encoder_messages()
      {:med_ex_encode_failed, _, _} -> flush_encoder_messages()
    after
      0 -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  def terminate(_, state) do
    Process.cancel_timer(state.timer)

    case retire_media(state, now() + @close_ms) do
      {:ok, _} -> Feed.release(state.key, state.ticket)
      _ -> System.halt(1)
    end

    Feed.clear(state.key, state.ticket)
    :ok
  end
end
