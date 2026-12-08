defmodule MedFabric.Interop.FhirClientTest do
  use ExUnit.Case, async: false
  alias MedFabric.Interop.{FhirClient, JSON}

  defp observation do
    {:ok, resource} =
      FhirClient.resource_checked(
        %{
          "kind" => "pulse_rate",
          "value" => %{"mantissa" => "76", "exponent" => "0"},
          "unit" => "/min",
          "actor" => "clinician-1",
          "source_digest" => String.duplicate("a", 64),
          "effective_at" => "2026-12-05T10:00:00Z",
          "issued" => "2026-12-05T10:00:05Z",
          "provenance" => %{"kind" => "manual"}
        },
        %{
          "system" => "urn:uuid:11111111-1111-4111-8111-111111111111",
          "value" => "obs-char-1"
        },
        %{"patient_ref" => "Patient/p-1", "encounter_ref" => "Encounter/e-1"}
      )

    resource
  end

  defp start_tcp_server(handler) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    parent = self()

    pid =
      spawn_link(fn ->
        case :gen_tcp.accept(listen, 5_000) do
          {:ok, sock} ->
            send(parent, :server_accepted)
            handler.(sock)
            :gen_tcp.close(sock)

          _ ->
            :ok
        end

        :gen_tcp.close(listen)
      end)

    on_exit(fn ->
      :gen_tcp.close(listen)
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    "http://127.0.0.1:#{port}/fhir"
  end

  test "expired cutoff fails closed as noncommitted before_http without touching the socket" do
    base_url =
      start_tcp_server(fn sock ->
        _ = :gen_tcp.recv(sock, 0, 500)
      end)

    cutoff = System.monotonic_time(:millisecond) + 500

    assert {:noncommitted, :before_http} =
             FhirClient.deliver(observation(), base_url: base_url, cutoff_ms: cutoff)

    refute_receive :server_accepted, 200
  end

  test "real HTTP POST succeeds with pinned Req/Finch options" do
    obs = observation()
    body = JSON.encode!(Map.put(obs, "id", "remote-42"))

    base_url =
      start_tcp_server(fn sock ->
        {:ok, _req} = :gen_tcp.recv(sock, 0, 2_000)

        response =
          "HTTP/1.1 201 Created\r\n" <>
            "content-type: application/fhir+json\r\n" <>
            "content-length: #{byte_size(body)}\r\n" <>
            "connection: close\r\n\r\n" <> body

        :ok = :gen_tcp.send(sock, response)
      end)

    cutoff = System.monotonic_time(:millisecond) + 5_000

    assert {:matched, "Observation/remote-42"} =
             FhirClient.deliver(obs, base_url: base_url, cutoff_ms: cutoff)

    assert_receive :server_accepted, 1_000
  end

  test "oversized response with a valid JSON prefix is never accepted as matched" do
    obs = observation()
    prefix = JSON.encode!(Map.put(obs, "id", "remote-42"))
    body = prefix <> String.duplicate(" ", 1_048_576)

    base_url =
      start_tcp_server(fn sock ->
        {:ok, _req} = :gen_tcp.recv(sock, 0, 2_000)

        _ =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 201 Created\r\ncontent-type: application/fhir+json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
              body
          )
      end)

    cutoff = System.monotonic_time(:millisecond) + 5_000

    assert {:unknown, :transport_retirement_unconfirmed} =
             FhirClient.deliver(obs, base_url: base_url, cutoff_ms: cutoff)
  end

  test "default delivery cutoff is shared with confirmation readback" do
    parent = self()

    adapter = fn request ->
      send(parent, {:method, request.method})
      Process.sleep(4_200)
      {request, %Req.Response{status: 201, body: "{}"}}
    end

    assert {:unknown, :reconciliation_unavailable} =
             FhirClient.deliver(observation(),
               base_url: "http://127.0.0.1:12345",
               adapter: adapter
             )

    assert_received {:method, :post}
    refute_received {:method, :get}
  end

  test "stalled headers crossing cutoff abort deterministically as unknown" do
    base_url =
      start_tcp_server(fn sock ->
        {:ok, _req} = :gen_tcp.recv(sock, 0, 2_000)
        Process.sleep(4_000)
      end)

    started = System.monotonic_time(:millisecond)
    cutoff = started + 1_300

    assert {:unknown, reason} =
             FhirClient.deliver(observation(), base_url: base_url, cutoff_ms: cutoff)

    assert reason in [:possible_remote_effect, :transport_retirement_unconfirmed]

    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed < 3_000
    assert_receive :server_accepted, 1_000
  end

  test "trickle body crossing cutoff halts deterministically as unknown" do
    base_url =
      start_tcp_server(fn sock ->
        {:ok, _req} = :gen_tcp.recv(sock, 0, 2_000)

        :ok =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 201 Created\r\ncontent-type: application/fhir+json\r\ntransfer-encoding: chunked\r\n\r\n"
          )

        Enum.each(1..20, fn _ ->
          _ = :gen_tcp.send(sock, "1\r\n \r\n")
          Process.sleep(150)
        end)
      end)

    started = System.monotonic_time(:millisecond)
    cutoff = started + 1_400

    assert {:unknown, reason} =
             FhirClient.deliver(observation(), base_url: base_url, cutoff_ms: cutoff)

    assert reason in [:possible_remote_effect, :transport_retirement_unconfirmed]

    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed < 3_000
    assert_receive :server_accepted, 1_000
  end
end
