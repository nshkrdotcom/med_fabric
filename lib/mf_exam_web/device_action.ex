defmodule MedFabric.ExamWeb.DeviceAction do
  @moduledoc false
  import Plug.Conn
  alias MedFabric.Exam
  alias MedFabric.Exam.{AcquisitionReviews, AcquisitionWorkflow, Context}
  alias MedFabric.Store.{DeviceCommands, Encounters, Records}
  def init(opts), do: opts

  def call(conn, operation) do
    enc = conn.path_params["encounter_id"]
    id = conn.path_params["id"]
    actor = get_session(conn, :exam_actor)

    body =
      case operation do
        :deliver -> %{"action" => "deliver"}
        :settle_delivery -> Map.put(conn.body_params, "action", "settle_delivery")
        _ -> conn.body_params
      end

    context = Exam.context()

    with "clinician" <- get_session(conn, :exam_role),
         true <-
           Encounters.session_authorized?(
             Context.reads(context),
             get_session(conn, :exam_session),
             enc,
             actor,
             :clinician,
             :read
           ),
         {:ok, result} <-
           dispatch(body, context, enc, id, actor, get_session(conn, :exam_session)) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{status: "saved", result: result}))
    else
      {:error, {:not_submitted, _}} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(503, "Control busy")

      {:error, :commit_unknown} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(503, "Outcome unknown")

      _ ->
        send_resp(conn, 409, "Action refused")
    end
  end

  defp dispatch(%{"action" => "retry_settlement"} = b, c, e, id, actor, session),
    do: AcquisitionWorkflow.retry_verification(c, e, id, {actor, session}, b)

  defp dispatch(body, c, e, id, actor, _session), do: action(body, c, e, id, actor)

  defp action(%{"action" => "review_status", "digest" => digest}, c, e, id, a),
    do: Records.review_for_source(Context.reads(c), e, a, :acquisition, id, digest)

  defp action(%{"action" => "review"} = b, c, e, id, a),
    do:
      AcquisitionReviews.review(
        c,
        e,
        id,
        a,
        b["digest"],
        b["request_id"],
        b["choice"]
      )

  defp action(
         %{"action" => "monitor_gain", "gain" => gain, "request_id" => request_id},
         c,
         e,
         id,
         a
       ),
       do: DeviceCommands.request(c.db, e, id, a, request_id, gain)

  defp action(%{"action" => "stop"}, c, e, id, a),
    do: AcquisitionWorkflow.stop(c, e, id, a)

  defp action(
         %{"action" => "settle_delivery", "attempt_id" => attempt, "evidence" => evidence},
         c,
         e,
         id,
         a
       ),
       do: Exam.settle_delivery(e, id, attempt, a, evidence, c)

  defp action(%{"action" => "deliver"}, c, e, id, a), do: Exam.deliver(e, id, a, c)
  defp action(_, _, _, _, _), do: {:error, :invalid_action}
end
