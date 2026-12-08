defmodule MedFabric.ExamWeb.DeviceLive do
  @moduledoc false
  use Phoenix.LiveView
  alias MedFabric.Domain.Review
  alias MedFabric.Exam
  alias MedFabric.Exam.{AcquisitionManifest, AcquisitionWorkflow, Context}
  alias MedFabric.ExamWeb.ProxyIdentity
  alias MedFabric.Store.{AcquisitionSessions, DeviceCommands, DeviceSessions, Encounters}

  def mount(
        %{"encounter_id" => enc},
        %{
          "lab_encounter" => enc,
          "exam_actor" => actor,
          "exam_role" => "clinician",
          "exam_session" => session
        },
        socket
      ) do
    if Encounters.session_authorized?(
         Context.reads(Exam.context()),
         session,
         enc,
         actor,
         :clinician,
         :read
       ) and
         (not connected?(socket) or
            ProxyIdentity.matches?(
              get_connect_info(socket, :x_headers) || [],
              actor,
              Exam.lab()
            )) do
      if connected?(socket), do: Process.send_after(self(), :refresh, 1000)

      {:ok,
       assign(socket,
         enc: enc,
         actor: actor,
         session: session,
         devices: DeviceSessions.list(Context.reads(Exam.context())),
         rows: acquisition_rows(enc, actor, []),
         bands: %{},
         opened_evidence: %{},
         evidence_admission: nil,
         gain_request: AcquisitionSessions.nonce(),
         message: nil
       )}
    else
      {:ok, redirect(socket, to: "/")}
    end
  end

  def mount(_, _, socket), do: {:ok, redirect(socket, to: "/")}

  def handle_info(:refresh, s) do
    if Encounters.session_authorized?(
         Context.reads(Exam.context()),
         s.assigns.session,
         s.assigns.enc,
         s.assigns.actor,
         :clinician,
         :read
       ) do
      Process.send_after(self(), :refresh, 1000)

      rows = acquisition_rows(s.assigns.enc, s.assigns.actor, s.assigns.rows)

      s =
        retain_current_evidence(s, rows)

      {:noreply, assign(s, :rows, rows)}
    else
      {:noreply, redirect(close_evidence(s), to: "/")}
    end
  end

  defp retain_current_evidence(s, rows) do
    if Enum.all?(Map.keys(s.assigns.opened_evidence), fn {id, digest} ->
         Enum.any?(rows, &(&1.id == id and &1.digest == digest))
       end),
       do: s,
       else: close_evidence(s)
  end

  defp acquisition_rows(enc, actor, previous) do
    case AcquisitionWorkflow.list(Exam.context(), enc, actor) do
      {:ok, rows} -> rows
      {:error, {:not_submitted, _}} -> previous
      {:error, {:rollback, :contention, _}} -> previous
      _ -> []
    end
  end

  def handle_event(event, params, s) do
    if Encounters.session_authorized?(
         Context.reads(Exam.context()),
         s.assigns.session,
         s.assigns.enc,
         s.assigns.actor,
         :clinician,
         :read
       ), do: event(event, params, s), else: {:noreply, redirect(close_evidence(s), to: "/")}
  end

  defp event("grant", p, s) do
    result =
      DeviceSessions.authorize(
        Exam.context().db,
        s.assigns.enc,
        p["device"],
        p["profile"],
        p["site"],
        s.assigns.actor
      )

    {:noreply,
     assign(
       s,
       :message,
       if(match?({:ok, _}, result), do: "Authorized", else: "Authorization refused")
     )}
  end

  defp event("open-evidence", %{"id" => id}, s) do
    # Only one full evidence value may be retained by this owner. The root
    # monitors the LiveView and keeps its charge until close or process exit.
    s = close_evidence(s)
    context = Exam.context()

    with %{digest: digest} when is_binary(digest) <- Enum.find(s.assigns.rows, &(&1.id == id)),
         {:ok, admission} <- AcquisitionWorkflow.acquire_read_admission(context) do
      case AcquisitionManifest.promoted(
             context,
             s.assigns.enc,
             id,
             s.assigns.actor,
             digest,
             AcquisitionSessions.manifest_body_limit()
           ) do
        {:ok, manifest} ->
          {:noreply,
           assign(s,
             opened_evidence: %{{id, digest} => manifest},
             evidence_admission: admission,
             message: nil
           )}

        _ ->
          AcquisitionWorkflow.release_read_admission(admission)
          {:noreply, assign(s, message: "Evidence unavailable")}
      end
    else
      _ -> {:noreply, assign(s, message: "Evidence unavailable or busy")}
    end
  end

  defp event("close-evidence", _, s), do: {:noreply, close_evidence(s)}

  defp event("band", %{"acquisition_id" => id, "sample" => sample}, s) do
    result =
      with {:ok, index} <- Review.counter(sample),
           row when not is_nil(row) <- Enum.find(s.assigns.rows, &(&1.id == id)),
           true <- is_binary(row.digest) and row.profile == "paired_exam" do
        case s.assigns.opened_evidence[{id, row.digest}] do
          nil ->
            read_band(s, id, row.digest, index)

          manifest ->
            AcquisitionWorkflow.band(manifest, index)
        end
      else
        _ -> :unavailable
      end

    result = if match?({:error, _}, result), do: :unavailable, else: result
    {:noreply, assign(s, :bands, Map.put(s.assigns.bands, id, result))}
  end

  defp event("deliver", %{"id" => id}, s) do
    result = Exam.deliver(s.assigns.enc, id, s.assigns.actor)

    {:noreply,
     assign(
       s,
       :message,
       if(match?({:ok, _}, result), do: "Delivery requested", else: "Delivery refused")
     )}
  end

  defp event("stop", %{"id" => id}, s) do
    result = AcquisitionWorkflow.stop(Exam.context(), s.assigns.enc, id, s.assigns.actor)

    {:noreply,
     assign(s, :message, if(match?({:ok, _}, result), do: "Stop requested", else: "Stop refused"))}
  end

  defp event("retry-settlement", %{"acquisition_id" => id} = p, s) do
    message =
      case AcquisitionWorkflow.retry_verification(
             Exam.context(),
             s.assigns.enc,
             id,
             {s.assigns.actor, s.assigns.session},
             p
           ) do
        {:ok, :ok} -> "Settlement retry requested"
        {:error, :commit_unknown} -> "Settlement retry outcome unknown; refresh status"
        _ -> "Settlement retry refused"
      end

    {:noreply,
     s
     |> assign(:message, message)
     |> assign(:rows, acquisition_rows(s.assigns.enc, s.assigns.actor, s.assigns.rows))}
  end

  defp event("gain", %{"acquisition_id" => id, "gain" => gain, "request_id" => request_id}, s) do
    result =
      DeviceCommands.request(
        Exam.context().db,
        s.assigns.enc,
        id,
        s.assigns.actor,
        request_id,
        gain
      )

    {:noreply,
     s
     |> assign(
       :message,
       if(match?({:ok, _}, result), do: "Monitor command requested", else: "Command refused")
     )
     |> assign(
       :gain_request,
       if(match?({:ok, _}, result), do: AcquisitionSessions.nonce(), else: s.assigns.gain_request)
     )}
  end

  defp event(_, _, s), do: {:noreply, s}
  defp metric_text(["value", m, e, unit]), do: m <> " × 10^" <> e <> " " <> unit
  defp metric_text(["missing", reason]), do: "Unavailable: " <> reason
  defp metric_text(value), do: Jason.encode!(value)

  defp provenance_text(facts) do
    facts
    |> Enum.filter(
      &(&1["name"] in ~w(source simulated phase time_basis peripheral_redelivery repeat_of))
    )
    |> Enum.map_join("; ", fn fact ->
      fact["name"] <> " (" <> fact["origin"] <> "): " <> Jason.encode!(fact["value"])
    end)
  end

  defp band_text(:unavailable), do: "Clock alignment unavailable; no correspondence inferred"

  defp band_text(ranges) when is_list(ranges),
    do: "Possible ECG ranges: " <> Enum.map_join(ranges, ", ", fn {a, b} -> "#{a}–#{b}" end)

  defp close_evidence(s) do
    AcquisitionWorkflow.release_read_admission(s.assigns.evidence_admission)
    assign(s, opened_evidence: %{}, evidence_admission: nil)
  end

  defp read_band(s, id, digest, index) do
    AcquisitionWorkflow.with_read_admission(Exam.context(), fn ->
      with {:ok, manifest} <-
             AcquisitionManifest.promoted(
               Exam.context(),
               s.assigns.enc,
               id,
               s.assigns.actor,
               digest,
               AcquisitionSessions.manifest_body_limit()
             ),
           do: AcquisitionWorkflow.band(manifest, index)
    end)
  end

  def render(assigns) do
    ~H"""
    <main><h1>Acquisitions</h1><a href={"/encounters/#{@enc}"}>Encounter</a><p>{@message}</p>
      <form phx-submit="grant"><select name="device"><option :for={device <- @devices} value={device}>{device}</option></select>
        <select name="profile"><option value="paired_exam">Paired audio / ECG</option><option value="plx_spot_check">PLX spot check</option></select>
        <input name="site" placeholder="Site" required /><button>Authorize device</button>
      </form>
      <article :for={row <- @rows} id={"acquisition-#{row.id}"} data-acquisition={row.id} data-digest={row.digest} data-state={row.phase}>
        <button :if={row.digest && !row.manifest && !Map.has_key?(@opened_evidence, {row.id, row.digest})} phx-click="open-evidence" phx-value-id={row.id}>Open evidence for review</button>
        <button :if={Map.has_key?(@opened_evidence, {row.id, row.digest})} phx-click="close-evidence">Close evidence</button>
        <% row = %{row | manifest: row.manifest || @opened_evidence[{row.id, row.digest}]} %>
        <h2>{row.profile}</h2><p>{row.site} · {row.phase}</p>
        <p :if={row.failure_class == "operator_retry_required"}>Settlement parked after repeated interrupted runs ({row.phase}); operator retry required.</p>
        <p :if={row.phase in ["verification_blocked", "integrity_blocked"] && row.blocked_reason}>Blocked reason: {row.blocked_reason}</p>
        <form :if={row.failure_class == "operator_retry_required" && row.phase in ["settlement_pending", "finalizing"]} phx-submit="retry-settlement">
          <input type="hidden" name="acquisition_id" value={row.id} /><input type="hidden" name="mode" value="parked" /><input type="hidden" name="phase" value={row.phase} />
          <input :if={row.phase == "finalizing"} type="hidden" name="freeze_id" value={row.freeze_id} /><input :if={row.phase == "finalizing"} type="hidden" name="frozen_digest" value={row.frozen_digest} />
          <button>Retry parked settlement</button>
        </form>
        <form :if={row.phase == "verification_blocked" && row.frozen_digest} phx-submit="retry-settlement">
          <input type="hidden" name="acquisition_id" value={row.id} /><input type="hidden" name="mode" value="verification_blocked" /><input type="hidden" name="frozen_digest" value={row.frozen_digest} />
          <button>Retry verification</button>
        </form>
        <button :if={row.phase == "capturing"} phx-click="stop" phx-value-id={row.id}>Request source stop</button>
        <div :if={row.live} id={"live-ecg-#{row.id}"}>
          <p>Live synthetic ECG · {row.live.unit} · samples {row.live.first}–{row.live.end_sample}; display only</p>
          <svg viewBox="0 0 800 125" role="img" aria-label="Live ECG"><polyline points={row.live.points} fill="none" stroke="currentColor" /></svg>
        </div>
        <form :if={row.profile == "paired_exam" && row.phase == "capturing"} phx-submit="gain">
          <input type="hidden" name="acquisition_id" value={row.id} /><input type="hidden" name="request_id" value={@gain_request} /><label>Monitor gain <select name="gain"><option value="unity">Unity</option><option value="half">Half</option></select></label><button>Request monitor gain</button>
        </form>
        <section :if={row.phase == "capturing"} id={"monitor-#{row.id}"} phx-hook="DeviceMonitor" phx-update="ignore" data-endpoint={"/encounters/#{@enc}/acquisitions/#{row.id}/preview"} data-encounter={@enc}>
          <button type="button">Monitor audio</button><audio autoplay controls></audio><output></output>
        </section>
        <p :if={row.manifest && row.manifest["defects"] != []}>Evidence contains explicit defects: {Enum.map_join(row.manifest["defects"],", ",& &1["code"])}</p>
        <div :if={row.manifest}>
          <section :if={row.profile == "plx_spot_check"}>
            <h3>Preserved spot-check events</h3>
            <p>Simulated PLXS source. Clinical acceptance checks exact values, device status and qualified source time. Unusable and unknown values remain visible.</p>
            <details :for={entry <- row.manifest["inventory"]} data-event={entry["event"]["event_id"]}>
              <summary>Event {entry["event"]["event_id"]} · gateway sequence {entry["event"]["gateway_sequence"]}</summary>
              <p :for={{code,value} <- Enum.sort(entry["event"]["metrics"])}>{code}: {metric_text(value)}</p>
              <p>Source status: {Jason.encode!(entry["event"]["device_status"])}</p>
              <p>Source time: {Jason.encode!(entry["event"]["device_time"])}</p>
              <p>Provenance: {provenance_text(entry["event"]["provenance"])}</p>
            </details>
            <p :if={row.manifest["inventory"] == []}>No measurements were committed.</p>
          </section>
          <div :for={{name,stream} <- row.manifest["streams"]}>
            <h3>{name}</h3>
            <p :if={name == "ecg"}>Open a verified segment to view its ECG waveform.</p>
            <div :for={segment <- Enum.sort_by(stream["index"]["segments"] || [], &String.to_integer(&1["first_sample"]))}>
              <audio :if={name == "audio"} controls preload="none" data-first-sample={segment["first_sample"]} src={"/encounters/#{@enc}/acquisitions/#{row.id}/segment/#{name}/#{segment["first_sample"]}/#{segment["sha256"]}?revision=#{row.digest}"}></audio>
              <a href={"/encounters/#{@enc}/acquisitions/#{row.id}/segment/#{name}/#{segment["first_sample"]}/#{segment["sha256"]}?revision=#{row.digest}"}>Verified segment {segment["first_sample"]}–{segment["end_sample"]}</a>
            </div>
            <p>Clock mapping: {stream["clock"]["state"]}. Source uncertainty remains part of the evidence.</p>
            <p :for={span <- stream["index"]["spans"] || []}>{span["code"]}: samples {span["first_sample"]}–{span["end_sample"]}</p>
          </div>
          <form :if={row.profile == "paired_exam"} phx-submit="band">
            <input type="hidden" name="acquisition_id" value={row.id} /><label>Audio sample <input name="sample" inputmode="numeric" required /></label><button>Find corresponding ECG ranges</button>
          </form>
          <output :if={Map.has_key?(@bands,row.id)}>{band_text(@bands[row.id])}</output>
          <form :if={!row.choice} id={"review-#{row.id}"} phx-hook="AcquisitionReview" phx-update="ignore" data-endpoint={"/encounters/#{@enc}/acquisitions/#{row.id}/action"} data-digest={row.digest} data-defects={Jason.encode!(row.manifest["defects"])}>
            <select name="decision"><option value="complete">Complete waveform review</option><option value="partial">Partial waveform review</option><option value="accept_metrics">Accept selected metrics</option><option value="reject">Reject</option><option value="repeat">Repeat</option></select>
            <input name="range" placeholder="audio:first:end" /><input name="event_id" placeholder="Event ID" />
            <label><input type="checkbox" name="spo2" />SpO₂</label><label><input type="checkbox" name="pulse_rate" />Pulse</label>
            <label><input type="checkbox" name="acknowledged" />Acknowledge defects</label><textarea name="note"></textarea><button type="submit">Save clinical decision</button><output></output>
          </form>
          <p :if={row.choice}>Clinical decision: {row.choice["decision"]}</p>
          <div :for={[id,kind,status] <- row.metrics} data-observation={id} data-delivery={status}>
            <p>{kind}: export {status}</p><button :if={status != "confirmed"} phx-click="deliver" phx-value-id={id}>Request delivery</button>
          </div>
        </div>
      </article>
    </main>
    """
  end
end
