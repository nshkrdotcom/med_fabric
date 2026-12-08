defmodule MedFabric.Store.DeviceCommands do
  @moduledoc "Device grant authority and durable command attempts; MedEx owns technical decisions."
  alias MedEx.ControlInterlock
  alias MedFabric.Domain.Review
  alias MedFabric.Store.AcquisitionSessions, as: S

  def request(db, enc, id, actor, request_id, gain) when gain in ["unity", "half"] do
    S.write(
      db,
      fn tx ->
        S.writable!(tx)
        s = S.snapshot!(tx, id, :update)

        unless S.identifier?(request_id) and s.encounter == enc and s.clinician == actor,
          do: S.abort(tx, :unauthorized)

        case S.rows(
               tx,
               "SELECT id,fingerprint,request,state,result FROM device_commands WHERE acquisition_id=$1 AND request_id=$2",
               [id, request_id]
             ) do
          [
            [
              command_id,
              fp,
              %{
                "actor" => ^actor,
                "gain" => ^gain,
                "target" => "handheld_monitor",
                "op" => "set_monitor_gain"
              },
              state,
              result
            ]
          ] ->
            %{id: command_id, fingerprint: fp, state: state, result: result}

          [] ->
            request_new!(tx, s, enc, id, actor, request_id, gain)

          _ ->
            S.abort(tx, :request_conflict)
        end
      end
    )
  end

  def request(_, _, _, _, _, _), do: {:error, :invalid_command}

  defp request_new!(tx, s, enc, id, actor, request_id, gain) do
    authorize_request!(tx, s, enc, id, actor)

    [[epoch_text]] =
      S.rows(
        tx,
        "SELECT COALESCE(MAX((result->>'epoch')::numeric),0)::text FROM device_commands WHERE acquisition_id=$1 AND state='applied'",
        [id]
      )

    epoch =
      case MedEx.Serialization.parse_uint64(epoch_text) do
        {:ok, n} -> n
        _ -> S.abort(tx, :invalid_epoch)
      end

    watermarks =
      Map.new(
        S.rows(
          tx,
          "SELECT DISTINCT ON(stream) stream,COALESCE(receipt->>'durable_sample','0') FROM stream_attempts WHERE acquisition_id=$1 ORDER BY stream,generation DESC",
          [id]
        ),
        fn [name, text] ->
          case MedEx.Serialization.parse_uint64(text) do
            {:ok, n} -> {name, n}
            _ -> S.abort(tx, :invalid_receipt)
          end
        end
      )

    request = %{
      "id" => S.nonce(),
      "actor" => actor,
      "boot" => s.boot,
      "generation" => to_string(s.generation),
      "op" => "set_monitor_gain",
      "target" => "handheld_monitor",
      "expected_epoch" => to_string(epoch),
      "gain" => gain,
      "watermarks" => Map.new(watermarks, fn {k, v} -> {k, to_string(v)} end)
    }

    fingerprint = MedEx.Serialization.sha256(MedEx.CanonicalJSON.encode(request))

    state = %ControlInterlock{
      target: "handheld_monitor",
      boot_id: s.boot,
      current_epoch: epoch,
      generation: s.generation
    }

    case ControlInterlock.request(state, command(request, fingerprint), watermarks) do
      {:ok, _, _} ->
        insert_command!(tx, id, request_id, request, fingerprint)
        %{id: request["id"], state: "requested"}

      _ ->
        S.abort(tx, :invalid_command)
    end
  end

  defp insert_command!(tx, id, request_id, request, fingerprint) do
    unless S.rows(tx, "SELECT count(*) FROM device_commands WHERE acquisition_id=$1", [id]) <
             [[4096]],
           do: S.abort(tx, :command_capacity)

    S.charge!(
      tx,
      id,
      %{"request" => request, "result" => nil, "state" => "requested"},
      :command
    )

    S.rows(
      tx,
      "INSERT INTO device_commands(id,acquisition_id,fingerprint,request,state,expires_at,request_id) VALUES($1,$2,$3,$4,'requested',clock_timestamp()+interval '30 seconds',$5)",
      [request["id"], id, fingerprint, request, request_id]
    )

    S.fact(tx, id, "command_requested", Map.put(request, "fingerprint", fingerprint))
  end

  def poll(db, bind, nonce, opts \\ []) do
    S.scoped(
      db,
      bind,
      fn tx, s ->
        S.evidence_phase!(tx, s.id, :ordinary)

        base = %{
          "type" => "heartbeat_reply",
          "nonce" => nonce,
          "boot" => s.boot,
          "generation" => to_string(s.generation),
          "remaining_ms" => S.authority_ms(tx, s.id)
        }

        case S.rows(
               tx,
               "SELECT id,fingerprint,request,state,GREATEST(0,FLOOR(EXTRACT(EPOCH FROM (expires_at-clock_timestamp()))*1000))::integer,updated_at<=clock_timestamp()-interval '3 seconds' FROM device_commands WHERE acquisition_id=$1 AND state IN ('requested','dispatching','outcome_unknown') ORDER BY updated_at LIMIT 1 FOR UPDATE",
               [s.id]
             ) do
          [[_, _, _, _, _, _] = row] ->
            poll_command(tx, s, base, row)

          [] ->
            base
        end
      end,
      :update,
      opts
    )
  end

  defp poll_command(tx, s, base, [id, fp, request, state, command_ms, timed_out]) do
    remaining = min(base["remaining_ms"], command_ms)

    cond do
      state == "requested" and remaining > 0 and request["generation"] == to_string(s.generation) ->
        dispatch_command(tx, s, base, id, fp, request, remaining)

      state == "requested" ->
        transition(tx, s.id, id, "rejected", %{"reason" => "expired_before_dispatch"})
        base

      state == "dispatching" and timed_out ->
        time_out_command(tx, s, base, id, fp, request)

      state == "outcome_unknown" ->
        readback_command(tx, base, id, fp, request)

      true ->
        base
    end
  end

  defp dispatch_command(tx, s, base, id, fp, request, remaining) do
    interlock = interlock(request, fp, :requested)

    case ControlInterlock.step(interlock, {:intent_committed, id}) do
      {:ok, _, _} ->
        transition(tx, s.id, id, "dispatching", nil)

        Map.merge(base, %{
          "type" => "command",
          "command" => Map.put(request, "fingerprint", fp),
          "command_remaining_ms" => remaining
        })

      _ ->
        S.abort(tx, :invalid_command_state)
    end
  end

  defp time_out_command(tx, s, base, id, fp, request) do
    case ControlInterlock.step(interlock(request, fp, :dispatched), {:timeout, id}) do
      {:ok, _, _} ->
        transition(tx, s.id, id, "outcome_unknown", nil)
        state_query(base, id, fp, request)

      _ ->
        S.abort(tx, :invalid_command_state)
    end
  end

  defp readback_command(tx, base, id, fp, request) do
    [[acq]] = S.rows(tx, "SELECT acquisition_id FROM device_commands WHERE id=$1", [id])
    S.evidence_phase!(tx, acq, :ordinary)

    if S.rows(
         tx,
         "UPDATE device_commands SET readback_count=readback_count+1,updated_at=clock_timestamp() WHERE id=$1 AND readback_count<3 AND updated_at<clock_timestamp()-interval '1 second' RETURNING id",
         [id]
       ) == [[id]] do
      state_query(base, id, fp, request)
    else
      maybe_mark_readback_exhausted(tx, acq, base, id)
    end
  end

  defp maybe_mark_readback_exhausted(tx, acq, base, id) do
    exhausted = %{"status" => "outcome_unknown", "reason" => "readback_exhausted"}

    if S.rows(
         tx,
         "UPDATE device_commands SET result=$2,updated_at=clock_timestamp() WHERE id=$1 AND state='outcome_unknown' AND readback_count>=3 AND result IS NULL RETURNING id",
         [id, exhausted]
       ) == [[id]] do
      S.fact(tx, acq, "command_readback_exhausted", Map.put(exhausted, "id", id), :ordinary)
    end

    base
  end

  defp state_query(base, id, fp, request) do
    Map.merge(base, %{
      "type" => "state_query",
      "id" => id,
      "fingerprint" => fp,
      "command" => Map.put(request, "fingerprint", fp),
      "command_remaining_ms" => 0
    })
  end

  def result(db, bind, result) when is_map(result) do
    S.scoped(
      db,
      bind,
      fn tx, s ->
        unless s.state == "capturing" and is_nil(s.frozen_at), do: S.abort(tx, :frozen_evidence)

        case S.rows(
               tx,
               "SELECT request,fingerprint,state,result FROM device_commands WHERE acquisition_id=$1 AND id=$2 FOR UPDATE",
               [s.id, result["id"]]
             ) do
          [[_, _, _, ^result]] ->
            :ok

          [[request, fp, state, _]] when state in ["dispatching", "outcome_unknown"] ->
            apply_result(tx, s, request, fp, state, result)

          _ ->
            S.abort(tx, :command_conflict)
        end
      end,
      :update
    )
  end

  def result(_, _, _), do: {:error, :invalid_result}

  defp apply_result(tx, s, request, fp, state, result) do
    unless result["gain"] == request["gain"] and
             result["expected_epoch"] == request["expected_epoch"],
           do: S.abort(tx, :command_conflict)

    technical = historical(result)
    phase = if state == "dispatching", do: :dispatched, else: :outcome_unknown

    case ControlInterlock.step(interlock(request, fp, phase), {:historical_result, technical}) do
      {:ok, _, _} ->
        transition(tx, s.id, result["id"], result_state(technical.outcome), result)

      _ ->
        S.abort(tx, :command_conflict)
    end
  end

  defp result_state(:applied), do: "applied"
  defp result_state(:rejected), do: "rejected"
  defp result_state(:outcome_unknown), do: "outcome_unknown"

  def close_pending(tx, id) do
    for [command, state] <-
          S.rows(
            tx,
            "SELECT id,state FROM device_commands WHERE acquisition_id=$1 AND state IN ('requested','dispatching') FOR UPDATE",
            [id]
          ) do
      if state == "requested",
        do:
          transition(
            tx,
            id,
            command,
            "rejected",
            %{
              "reason" => "collection_ended_before_dispatch"
            },
            :settlement
          ),
        else:
          transition(
            tx,
            id,
            command,
            "outcome_unknown",
            %{"reason" => "collection_ended"},
            :settlement
          )
    end

    :ok
  end

  defp interlock(request, fp, phase),
    do: %ControlInterlock{
      target: request["target"],
      boot_id: request["boot"],
      generation: String.to_integer(request["generation"]),
      current_epoch: String.to_integer(request["expected_epoch"]),
      pending: %{
        command: command(request, fp),
        phase: phase,
        watermarks: Map.new(request["watermarks"], fn {k, v} -> {k, String.to_integer(v)} end)
      }
    }

  defp command(r, fp),
    do: %{
      id: r["id"],
      fingerprint: fp,
      boot_id: r["boot"],
      target: r["target"],
      generation: String.to_integer(r["generation"]),
      expected_epoch: String.to_integer(r["expected_epoch"]),
      value: r["gain"],
      expired: false
    }

  defp historical(r) do
    base = %{
      id: r["id"],
      fingerprint: r["fingerprint"],
      boot_id: r["boot"],
      target: r["target"],
      generation: counter(r["generation"])
    }

    case r["status"] do
      "applied" ->
        application = r["application"] || %{}

        Map.merge(base, %{
          outcome: :applied,
          epoch: counter(r["epoch"]),
          application: %{
            observed_at: counter(application["observed_at"]),
            first_sample:
              if(application["first_sample"] == "unknown",
                do: :unknown,
                else: counter(application["first_sample"])
              )
          }
        })

      "rejected" ->
        Map.merge(base, %{outcome: :rejected, reason: r["reason"] || ""})

      _ ->
        Map.put(base, :outcome, :outcome_unknown)
    end
  end

  defp counter(s) do
    case Review.counter(s) do
      {:ok, n} -> n
      _ -> :invalid
    end
  end

  defp transition(tx, acq, id, state, result, mode \\ :ordinary) do
    [[request, previous, previous_state]] =
      S.rows(tx, "SELECT request,result,state FROM device_commands WHERE id=$1 FOR UPDATE", [id])

    S.charge!(
      tx,
      acq,
      %{"request" => request, "result" => result, "state" => state},
      :command,
      mode,
      %{"request" => request, "result" => previous, "state" => previous_state}
    )

    S.rows(
      tx,
      "UPDATE device_commands SET state=$2,result=$3,updated_at=clock_timestamp() WHERE id=$1",
      [id, state, result]
    )

    S.fact(tx, acq, "command_" <> state, Map.put(result || %{}, "id", id), mode)
  end

  defp authorize_request!(tx, s, enc, id, actor) do
    unless s.encounter == enc and s.clinician == actor and is_nil(s.closed_at),
      do: S.abort(tx, :unauthorized)

    S.authorize_source!(tx, s)

    unless s.encounter == enc and s.profile == "paired_exam" and s.state == "capturing" and
             s.authority == "authorized",
           do: S.abort(tx, :inactive)

    unless S.rows(
             tx,
             "SELECT id FROM device_commands WHERE acquisition_id=$1 AND state IN ('requested','dispatching','outcome_unknown')",
             [id]
           ) == [], do: S.abort(tx, :reconciliation_required)
  end
end
