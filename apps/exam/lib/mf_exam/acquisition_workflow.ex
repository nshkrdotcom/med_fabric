defmodule MedFabric.Exam.AcquisitionWorkflow do
  @moduledoc "Authorized acquisition read models and bounded immutable-index playback."
  alias MedEx.Storage.RootAuthority
  alias MedEx.Wire.FrameV1

  alias MedFabric.Exam.{
    AcquisitionManifest,
    ClockObservations,
    Context,
    DeviceRootLock,
    PreviewGateway
  }

  alias MedFabric.Store.AcquisitionSessions, as: S

  def list(context, enc, actor) do
    case S.list(Context.reads(context), enc, actor) do
      {:ok, rows} ->
        {:ok,
         Enum.map(
           rows,
           &Map.put(&1, :live, if(&1.phase == "capturing", do: latest(&1.id, &1.generation)))
         )}

      error ->
        error
    end
  end

  def register(context, bind, spec) do
    if spec.stream_id == "ecg",
      do: DeviceRootLock.register_latest(context.root_owner, bind, self())

    if spec.stream_id == "audio" and bind.source_kind == :browser do
      case PreviewGateway.register(context, bind, spec, self()) do
        {:ok, token} -> token
        _ -> nil
      end
    end
  end

  def publish(bind, spec, raw, preview_token \\ nil) do
    with {:ok, frame} <- FrameV1.decode(raw) do
      publish_ecg(bind, spec, frame)

      publish_preview(bind, spec, frame, preview_token)
    end

    :ok
  end

  defp publish_preview(%{source_kind: :browser}, %{stream_id: "audio"}, frame, token)
       when token not in [false, nil] do
    case FrameV1.encode(%{frame | stream_number: 3}) do
      {:ok, derived} -> PreviewGateway.feed(token, derived)
      _ -> :ok
    end
  end

  defp publish_preview(_, _, _, _), do: :ok

  defp publish_ecg(bind, %{stream_id: "ecg"} = spec, frame) do
    key = {bind.id, bind.generation, bind.connection}
    owner = self()

    case :ets.lookup(:mf_live_ecg, key) do
      [{^key, ^owner, expires, _}] ->
        if System.monotonic_time(:millisecond) < expires,
          do:
            :ets.update_element(:mf_live_ecg, key, [
              {3, System.monotonic_time(:millisecond) + 30_000},
              {4, {System.monotonic_time(:millisecond), spec, frame}}
            ])

      _ ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp publish_ecg(_, _, _), do: :ok

  defp latest(id, generation) do
    now = System.monotonic_time(:millisecond)

    case :ets.match_object(:mf_live_ecg, {{id, generation, :_}, :_, :_, :_}) do
      [{_, _, expires, {at, spec, frame}}] ->
        if now < expires and now - at <= 1500, do: trace(spec, frame.first_sample, frame.payload)

      _ ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  def stop(context, enc, id, actor), do: S.stop(Context.urgent(context), enc, id, actor)

  def retry_verification(context, enc, id, {actor, session}, expected) do
    with {:ok, target} <- normalize_retry_expected(expected),
         {:ok, uuid, proof} <- rearm_eligible(context.root_owner, id),
         {:ok, :ok} <- submit_retry(context, enc, id, {actor, session, uuid}, target) do
      case RootAuthority.check(context.root_owner, context.artifact_dir, proof) do
        :ok -> {:ok, :ok}
        _ -> {:error, :commit_unknown}
      end
    end
  end

  defp rearm_eligible(owner, id) do
    DeviceRootLock.rearm_eligible(owner, id)
  catch
    :exit, _ -> {:error, :root_owner_unavailable}
  end

  defp submit_retry(context, enc, id, authority, target) do
    S.retry_verification(Context.urgent(context), enc, id, authority, target)
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :commit_unknown}
  catch
    :exit, _ -> {:error, :commit_unknown}
  end

  defp normalize_retry_expected(%{"mode" => "verification_blocked", "frozen_digest" => digest}) do
    if MedEx.ContractRules.digest?(digest), do: {:ok, digest}, else: {:error, :retry_denied}
  end

  defp normalize_retry_expected(%{"mode" => "parked", "phase" => "settlement_pending"} = params) do
    if params["freeze_id"] in [nil, ""] and params["frozen_digest"] in [nil, ""],
      do: {:ok, {:parked, "settlement_pending", :no_frozen_input}},
      else: {:error, :retry_denied}
  end

  defp normalize_retry_expected(%{
         "mode" => "parked",
         "phase" => "finalizing",
         "freeze_id" => freeze_id,
         "frozen_digest" => digest
       }) do
    if S.identifier?(freeze_id) and MedEx.ContractRules.digest?(digest),
      do: {:ok, {:parked, "finalizing", {freeze_id, digest}}},
      else: {:error, :retry_denied}
  end

  defp normalize_retry_expected(%{}), do: {:error, :retry_denied}
  defp normalize_retry_expected(expected), do: {:ok, expected}

  @doc "Hold a root playback reservation through verified reads and synchronous local response handoff."
  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def with_segment(context, enc, id, actor, digest, name, first, sha, respond_fun)
      when name in ["audio", "ecg"] and is_function(respond_fun, 3) do
    with_read_admission(context, fn ->
      read_segment(
        %{
          context: context,
          enc: enc,
          id: id,
          actor: actor,
          digest: digest,
          name: name,
          first: first,
          sha: sha
        },
        respond_fun
      )
    end)
  end

  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  def with_segment(_, _, _, _, _, _, _, _, _), do: {:error, :unknown_stream}

  @doc false
  def acquire_read_admission(context) do
    owner = context.root_owner
    token = make_ref()
    deadline = System.monotonic_time(:millisecond) + 1_000

    try do
      case DeviceRootLock.acquire_playback(owner, token, deadline) do
        :ok -> {:ok, {owner, token}}
        _ -> {:error, :playback_busy}
      end
    catch
      :exit, _ ->
        # The same owner/token cancels any admission delivered after our timeout.
        if is_pid(owner), do: send(owner, {:release_playback, self(), token})
        {:error, :playback_busy}
    end
  end

  @doc false
  def release_read_admission({owner, token}) do
    send(owner, {:release_playback, self(), token})
    :ok
  end

  def release_read_admission(nil), do: :ok

  @doc false
  def with_read_admission(context, fun) do
    with {:ok, admission} <- acquire_read_admission(context) do
      try do
        fun.()
      after
        release_read_admission(admission)
      end
    end
  end

  defp read_segment(
         %{
           context: context,
           enc: enc,
           id: id,
           actor: actor,
           digest: digest,
           name: name,
           first: first,
           sha: sha
         },
         respond_fun
       ) do
    case verified_segment(context, enc, id, actor, digest, name, first, sha) do
      {:ok, {spec, segment, raw}} -> {:ok, respond_fun.(spec, segment, raw)}
      error -> error
    end
  end

  defp verified_segment(context, enc, id, actor, digest, name, first, sha) do
    with {:ok, manifest} <-
           AcquisitionManifest.promoted(
             context,
             enc,
             id,
             actor,
             digest,
             S.manifest_body_limit()
           ),
         %{"index" => index, "digest" => index_digest} <- manifest["streams"][name],
         [row] <-
           Enum.filter(index["segments"], &(&1["first_sample"] == first and &1["sha256"] == sha)),
         {:ok, spec} <- MedEx.Serialization.stream_spec(index["stream"]),
         {:ok, segment} <- MedEx.Serialization.segment_ref(row),
         expected = %{
           root_owner: context.root_owner,
           index_digest: index_digest,
           descriptor_ref: spec.descriptor_ref,
           fence: index["fence"],
           journal_id: index["journal_id"],
           stream_id: name,
           source_epoch: spec.source_epoch
         },
         {:ok, verified} <-
           MedEx.Storage.File.read_verified_index(
             AcquisitionManifest.attempt_dir(context, id, name, index["fence"]),
             index_digest,
             expected,
             16_777_216
           ),
         {:ok, raw} <-
           MedEx.Storage.File.read_verified_segment(verified, segment.first_sample, expected) do
      {:ok, {spec, segment, raw}}
    else
      _ -> {:error, :unverified_segment}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unverified_segment}
  catch
    :exit, _ -> {:error, :unverified_segment}
  end

  def trace(spec, first, raw) do
    bits = MedEx.SignalFormat.bytes_per_value(spec.encoding) * 8
    channels = length(spec.channels)
    channel = hd(spec.channels)
    rows = max(1, div(byte_size(raw) * 8, bits * channels))
    step = max(1, div(rows + 799, 800))

    points =
      for i <- 0..(rows - 1)//step do
        <<v::little-signed-size(^bits)>> =
          binary_part(raw, div(i * channels * bits, 8), div(bits, 8))

        case channel.calibration do
          :unknown -> {i, v}
          %{zero: z, scale_num: n, scale_den: d} -> {i, (v - z) * n / d}
        end
      end

    {{_, low}, {_, high}} = Enum.min_max_by(points, &elem(&1, 1))

    plotted =
      Enum.map_join(points, " ", fn {i, v} ->
        y = if high == low, do: 62.5, else: 120 - (v - low) * 115 / (high - low)
        "#{i * 800 / max(1, rows - 1)},#{y}"
      end)

    %{
      points: plotted,
      unit: if(channel.calibration == :unknown, do: "raw counts", else: channel.unit),
      low: low,
      high: high,
      first: first,
      end_sample: first + rows,
      step: step,
      label: channel.label
    }
  end

  def band(m, index) do
    a = m["streams"]["audio"]
    e = m["streams"]["ecg"]

    with {:ok, a_clock} <- ClockObservations.restore(a["clock"]),
         {:ok, e_clock} <- ClockObservations.restore(e["clock"]),
         true <-
           Enum.any?(
             a["index"]["segments"],
             &(n(&1["first_sample"]) <= index and index < n(&1["end_sample"]))
           ),
         {:ok, {lo, hi}} <- ClockObservations.interval(a_clock, index) do
      Enum.flat_map(e["index"]["segments"], &overlap(&1, e_clock, lo, hi))
    else
      _ -> :unavailable
    end
  catch
    :unavailable -> :unavailable
  end

  defp overlap(segment, clock, low, high) do
    first = n(segment["first_sample"])
    last = n(segment["end_sample"])
    left = lower(first, last, fn index -> elem(clock_interval!(clock, index), 1) >= low end)
    right = lower(left, last, fn index -> elem(clock_interval!(clock, index), 0) > high end)
    if left < right, do: [{left, right}], else: []
  end

  defp clock_interval!(clock, index) do
    case ClockObservations.interval(clock, index) do
      {:ok, interval} -> interval
      _ -> throw(:unavailable)
    end
  end

  defp lower(a, a, _), do: a

  defp lower(a, b, p) do
    k = div(a + b, 2)
    if p.(k), do: lower(a, k, p), else: lower(k + 1, b, p)
  end

  defp n(v), do: String.to_integer(v)
end
