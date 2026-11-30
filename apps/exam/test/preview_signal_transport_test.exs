defmodule MedFabric.Exam.PreviewSignalTransportTest do
  use ExUnit.Case, async: false
  alias MedFabric.Exam.PreviewGateway

  test "signaling does not reuse a socket subject to idle retirement" do
    steps = Enum.map(~w(offer status renew close), &{&1, :reply})
    {outcomes, events} = exercise(steps)
    emit("reuse", outcomes, events)

    assert outcomes == List.duplicate("ok", 4)
    assert events == Enum.map(steps, fn {op, _} -> event(op, true, false, false) end)
  end

  test "a lost signaling response is not replayed and does not consume the next slot" do
    {outcomes, events} = exercise([{"renew", :drop}, {"status", :reply}])
    emit("no-replay", outcomes, events)

    assert outcomes == ["unavailable", "ok"]

    assert Enum.map(events, &{&1.operation, &1.reused, &1.dropped}) ==
             [{"renew", false, true}, {"status", false, false}]
  end

  defp exercise(steps) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, ip: {127, 0, 0, 1}])

    try do
      {:ok, {_, port}} = :inet.sockname(listener)

      config = %{
        url: "http://127.0.0.1:#{port}",
        secret: String.duplicate("x", 32),
        signal_workers: 1
      }

      [spec] = PreviewGateway.children(%{}, config)
      start_supervised!(spec)
      server = Task.async(fn -> serve(listener, nil, false, steps) end)

      outcomes =
        Enum.map(steps, fn {operation, _} ->
          PreviewGateway.request(config, operation, "signal-fixture", "{}", "application/json")
          |> classify()
        end)

      {outcomes, Task.await(server, 5_000)}
    after
      :gen_tcp.close(listener)
    end
  end

  defp classify({:ok, "{}"}), do: "ok"
  defp classify({:error, :preview_unavailable}), do: "unavailable"
  defp classify(_), do: "unexpected"

  defp emit(scenario, outcomes, events) do
    IO.puts(
      "MF_SIGNAL_PROBE " <>
        JSON.encode!(%{scenario: scenario, outcomes: outcomes, events: events})
    )
  end

  defp event(op, close?, reused?, dropped?) do
    %{operation: op, connection_close: close?, reused: reused?, dropped: dropped?}
  end

  defp serve(_, socket, _, []) do
    if socket, do: :gen_tcp.close(socket)
    []
  end

  defp serve(listener, nil, _, steps) do
    {:ok, socket} = :gen_tcp.accept(listener, 5_000)
    serve(listener, socket, false, steps)
  end

  defp serve(listener, socket, reused?, [{op, action} | rest] = steps) do
    case request(socket, <<>>) do
      {:ok, header} ->
        assert String.starts_with?(header, "POST /#{op} HTTP/1.1\r\n")
        close? = Regex.match?(~r/\r\nconnection:\s*close(?:\r\n|$)/i, header)
        dropped? = reused? or action == :drop
        next = respond(socket, close?, dropped?)
        [event(op, close?, reused?, dropped?) | serve(listener, next, true, rest)]

      {:error, :closed} ->
        serve(listener, nil, false, steps)
    end
  end

  # Close a reused connection before its reply, the failure boundary at which
  # the caller cannot know whether the operation was applied. A fresh request
  # must not be replayed either when the server deliberately loses its reply.
  defp respond(socket, _, true) do
    :ok = :gen_tcp.close(socket)
    nil
  end

  defp respond(socket, close?, false) do
    connection = if close?, do: "close", else: "keep-alive"

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: ",
        connection,
        "\r\n\r\n{}"
      ])

    if close?, do: respond(socket, true, true), else: socket
  end

  defp request(socket, bytes) when byte_size(bytes) <= 8_192 do
    case :binary.split(bytes, "\r\n\r\n") do
      [header, rest] ->
        assert Regex.match?(~r/\r\ncontent-length:\s*2(?:\r\n|$)/i, header)
        assert body(socket, rest) == "{}"
        {:ok, header}

      [_] ->
        with {:ok, data} <- :gen_tcp.recv(socket, 0, 3_000), do: request(socket, bytes <> data)
    end
  end

  defp body(_, bytes) when byte_size(bytes) == 2, do: bytes

  defp body(socket, bytes) when byte_size(bytes) < 2 do
    {:ok, rest} = :gen_tcp.recv(socket, 2 - byte_size(bytes), 3_000)
    bytes <> rest
  end
end
