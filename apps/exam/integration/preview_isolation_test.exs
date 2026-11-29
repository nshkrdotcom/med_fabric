Code.require_file("support/fixtures.exs", __DIR__)

defmodule MedFabric.Exam.PreviewIsolationTest do
  use ExUnit.Case, async: false

  alias MedEx.Wire.FrameV1

  alias MedFabric.Exam.{AcquisitionIngress, IntegrationFixtures, PreviewGateway}

  alias MedFabric.Store.{AcquisitionSessions, Encounters}

  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "absent and restarted disposable preview cannot stop the common authoritative writer", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    assert {:error, :preview_disabled} = PreviewGateway.register(c, bind, spec, self())
    {:ok, owner, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame()})
    assert {:ok, %{receipt: %{durable_sample: 2}}} = AcquisitionIngress.call(owner, :checkpoint)

    start_preview(c)
    gateway = Process.whereis(PreviewGateway)
    assert {:ok, token} = PreviewGateway.register(c, bind, spec, owner)
    assert :ok = PreviewGateway.feed(token, monitor_frame())

    ref = Process.monitor(gateway)
    Process.exit(gateway, :kill)
    assert_receive {:DOWN, ^ref, :process, ^gateway, :killed}
    assert Process.alive?(owner)
    {:ok, _} = AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame(1, 2)})
    assert {:ok, %{receipt: %{durable_sample: 4}}} = AcquisitionIngress.call(owner, :checkpoint)
  end

  test "latest monitor slots stay finite under concurrent producers and failed sidecar requests",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)

    start_preview(c)
    raw = monitor_frame()

    tokens =
      for n <- 1..64 do
        source = if n == 1, do: bind, else: %{bind | id: "feed_#{n}"}
        assert {:ok, token} = PreviewGateway.register(c, source, spec, self())
        token
      end

    assert {:error, :preview_capacity} =
             PreviewGateway.register(c, %{bind | id: "overflow"}, spec, self())

    tokens
    |> Task.async_stream(fn token ->
      for _ <- 1..4, do: :ok = PreviewGateway.feed(token, raw)
      :ok
    end)
    |> Enum.each(fn result -> assert result == {:ok, :ok} end)

    assert :ets.info(PreviewGateway.Slots, :size) == 64
    assert :ets.info(PreviewGateway.Latest, :size) in 0..64
  end

  test "viewing capability lifetime is capped by both source and current viewer session", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, _, _, _} = IntegrationFixtures.browser(c)
    {:ok, :ok} = Encounters.browser_session(c.db, "viewer", "encounter", "clinician", :clinician)

    AcquisitionSessions.rows(
      c.db,
      "UPDATE browser_sessions SET expires_at=clock_timestamp()+interval '2 seconds' WHERE id='viewer'",
      []
    )

    assert {:ok, snapshot} =
             AcquisitionSessions.preview_authority(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               "viewer"
             )

    assert snapshot.preview_remaining_ms in 1..2000

    [body, _signature] =
      String.split(
        PreviewGateway.capability(
          %{secret: String.duplicate("s", 32)},
          snapshot,
          "clinician",
          "viewer"
        ),
        "."
      )

    {:ok, bytes} = Base.url_decode64(body, padding: false)
    {:ok, claims} = MedEx.CanonicalJSON.decode(bytes)

    assert String.to_integer(claims["expires_at_ms"]) - String.to_integer(claims["issued_at_ms"]) ==
             snapshot.preview_remaining_ms

    assert claims["viewer_session"] == "viewer" and
             claims["descriptor_ref"] == snapshot.descriptors["audio"]["descriptor_ref"]

    AcquisitionSessions.rows(
      c.db,
      "UPDATE acquisition_sessions SET expires_at=clock_timestamp()+interval '1 second' WHERE id=$1",
      [bind.id]
    )

    assert {:ok, shorter} =
             AcquisitionSessions.preview_authority(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               "viewer"
             )

    assert shorter.preview_remaining_ms in 1..1000

    AcquisitionSessions.rows(
      c.db,
      "UPDATE browser_sessions SET revoked=true WHERE id='viewer'",
      []
    )

    assert {:error, :session_expired} =
             AcquisitionSessions.preview_authority(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               "viewer"
             )
  end

  defp start_preview(context) do
    config = %{url: "http://127.0.0.1:1", secret: String.duplicate("s", 32)}
    [spec] = PreviewGateway.children(context, config)
    start_supervised!(spec)
  end

  defp monitor_frame do
    {:ok, raw} =
      FrameV1.encode(%FrameV1{
        stream_number: 3,
        source_epoch: 0,
        config_epoch: :unknown,
        sequence: 0,
        first_sample: 0,
        sample_count: 960,
        payload: :binary.copy(<<0>>, 1920)
      })

    raw
  end
end
