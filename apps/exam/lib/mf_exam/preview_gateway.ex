defmodule MedFabric.Exam.PreviewGateway do
  @moduledoc "Exact registered latest slots, coalesced wakes and fixed independently bounded optional HTTP owners."
  use GenServer
  alias MedEx.Wire.FrameV1
  alias MedFabric.Exam.{Context, DeviceRootLock}
  alias MedFabric.Store.{AcquisitionSessions, Postgres}
  @slots __MODULE__.Slots
  @latest __MODULE__.Latest
  @ready __MODULE__.Ready
  @cap 64

  def children(context, config),
    do: [
      %{
        id: MedFabric.Exam.PreviewSupervisor,
        type: :supervisor,
        start: {MedFabric.Exam.PreviewSupervisor, :start_link, [{context, config}]}
      }
    ]

  def worker_children(context, config) do
    workers = Map.get(config, :feed_workers, 4)
    signals = Map.get(config, :signal_workers, 2)

    unless workers in 1..8 and signals in 1..4,
      do: raise(ArgumentError, "invalid preview concurrency")

    uri = URI.new!(config.url)

    unless uri.scheme == "http" and uri.host in ["127.0.0.1", "::1", "localhost"],
      do: raise(ArgumentError, "preview requires loopback HTTP")

    pool = fn size ->
      %{
        config.url => [
          size: size,
          count: 1,
          protocols: [:http1],
          conn_opts: [transport_opts: [timeout: 200]]
        ]
      }
    end

    [
      Supervisor.child_spec({Finch, name: MedFabric.Exam.PreviewFeedFinch, pools: pool.(workers)},
        id: MedFabric.Exam.PreviewFeedFinch
      ),
      Supervisor.child_spec(
        {Finch, name: MedFabric.Exam.PreviewSignalFinch, pools: pool.(signals)},
        id: MedFabric.Exam.PreviewSignalFinch
      ),
      {__MODULE__,
       {context, Map.merge(config, %{feed_workers: workers, signal_workers: signals})}}
    ]
  end

  def start_link({context, config}),
    do: GenServer.start_link(__MODULE__, {context, config}, name: __MODULE__)

  def init({context, config}) do
    Process.flag(:trap_exit, true)

    for table <- [@slots, @latest, @ready],
        do:
          :ets.new(table, [
            :named_table,
            :public,
            :set,
            write_concurrency: true,
            read_concurrency: true
          ])

    parent = self()

    workers =
      for _ <- 1..config.feed_workers do
        pid = spawn_link(fn -> worker(parent, context, config) end)
        ref = Process.monitor(pid)
        {pid, %{ref: ref, token: nil, timer: nil, retired: false}}
      end

    {:ok,
     %{
       context: context,
       config: config,
       workers: Map.new(workers),
       owners: %{},
       keys: %{},
       queue: [],
       busy: MapSet.new(),
       signals: %{}
     }}
  end

  def register(context, bind, spec, owner) do
    if GenServer.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:register, context, bind, spec, owner}, 1_000),
      else: {:error, :preview_disabled}
  catch
    :exit, _ -> {:error, :preview_unavailable}
  end

  def unregister(nil), do: :ok

  def unregister(token) do
    if pid = GenServer.whereis(__MODULE__), do: send(pid, {:unregister, token, self()})
    :ok
  end

  def feed(token, raw) when is_reference(token) and is_binary(raw) and byte_size(raw) == 1968 do
    with [{^token, _key, _bind, spec, _owner, expires}] <- :ets.lookup(@slots, token),
         true <- now() < expires,
         {:ok, frame} <- FrameV1.decode(raw),
         true <-
           frame.stream_number == 3 and frame.source_epoch == spec.source_epoch and
             frame.sample_count == 960 and byte_size(frame.payload) == 1920 do
      :ets.update_element(@slots, token, {6, now() + 30_000})
      :ets.insert(@latest, {token, now(), raw})
      if :ets.insert_new(@ready, {token}), do: send(__MODULE__, {:ready, token})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def feed(_, _), do: :ok

  def handle_call({:register, context, bind, spec, owner}, _, s) do
    key =
      {bind.id, to_string(bind.source_kind), bind.profile, bind.generation, spec.source_epoch,
       spec.descriptor_ref, bind.connection}

    old =
      Enum.find_value(s.keys, fn {k, t} ->
        if elem(k, 0) == bind.id and elem(k, 1) == to_string(bind.source_kind), do: t
      end)

    s = if old, do: remove(s, old), else: s

    if map_size(s.keys) < @cap and eligible_source?(owner, spec) do
      token = make_ref()
      ref = Process.monitor(owner)
      expires = now() + 30_000
      timer = Process.send_after(self(), {:expire, token}, 30_000)
      :ets.insert(@slots, {token, key, bind, spec, owner, expires})

      {:reply, {:ok, token},
       %{
         s
         | keys: Map.put(s.keys, key, token),
           owners: Map.put(s.owners, ref, %{token: token, owner: owner, timer: timer}),
           context: context
       }}
    else
      {:reply, {:error, :preview_capacity}, s}
    end
  end

  def handle_call({:signal_acquire, deadline}, {owner, _}, s) do
    if map_size(s.signals) < s.config.signal_workers and now() < deadline do
      token = make_ref()
      Process.link(owner)
      ref = Process.monitor(owner)
      timer = Process.send_after(self(), {:signal_deadline, token}, max(0, deadline - now()))

      {:reply, {:ok, token},
       %{
         s
         | signals:
             Map.put(s.signals, token, %{owner: owner, ref: ref, timer: timer, retired: false})
       }}
    else
      {:reply, {:error, :preview_busy}, s}
    end
  end

  def handle_call({:signal_returned, token}, {owner, _}, s) do
    case s.signals[token] do
      %{owner: ^owner, ref: ref, timer: timer} ->
        Process.demonitor(ref, [:flush])
        Process.cancel_timer(timer)
        Process.unlink(owner)
        {:reply, :ok, %{s | signals: Map.delete(s.signals, token)}}

      _ ->
        {:reply, {:error, :request_cleanup_unknown}, s}
    end
  end

  def handle_info({:ready, token}, s) do
    queue =
      if token in s.queue or not :ets.member(@slots, token), do: s.queue, else: s.queue ++ [token]

    {:noreply, dispatch(%{s | queue: queue})}
  end

  def handle_info({:feed_done, pid, token, result}, s) do
    case s.workers[pid] do
      %{token: ^token, timer: timer} = worker ->
        Process.cancel_timer(timer)
        # The synchronous HTTP call has returned only after its stream/connection cleanup.
        # A timed-out slot is unavailable until this acknowledgement; no replacement task.
        s = %{
          s
          | workers: Map.put(s.workers, pid, %{worker | token: nil, timer: nil, retired: false}),
            busy: MapSet.delete(s.busy, token)
        }

        _ = result
        {:noreply, dispatch(s)}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:feed_deadline, pid, token}, s) do
    case s.workers[pid] do
      %{token: ^token} = worker ->
        Process.exit(pid, :kill)
        {:noreply, %{s | workers: Map.put(s.workers, pid, %{worker | retired: true})}}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:signal_deadline, token}, s) do
    case s.signals[token] do
      nil ->
        {:noreply, s}

      signal ->
        Process.exit(signal.owner, :kill)
        {:noreply, %{s | signals: Map.put(s.signals, token, %{signal | retired: true})}}
    end
  end

  def handle_info({:unregister, token, owner}, s) do
    allowed = Enum.any?(s.owners, fn {_, r} -> r.token == token and r.owner == owner end)
    {:noreply, if(allowed, do: remove(s, token), else: s)}
  end

  def handle_info({:expire, token}, s) do
    case :ets.lookup(@slots, token) do
      [{^token, _, _, _, _, expires}] ->
        if expires > now() do
          Process.send_after(self(), {:expire, token}, expires - now())
          {:noreply, s}
        else
          {:noreply, remove(s, token)}
        end

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _}, s) do
    cond do
      registration = s.owners[ref] ->
        {:noreply, remove(s, registration.token)}

      Map.has_key?(s.workers, pid) ->
        # An owner exit alone is not proof of checked-out HTTP/DB cleanup.
        # Preserve this finite unavailable slot until optional-service restart.
        {:noreply, %{s | workers: Map.update!(s.workers, pid, &%{&1 | retired: true})}}

      true ->
        {:noreply, s}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  def terminate(_, s) do
    # Shutdown of this optional service terminates the actual request owners.
    # Linked owners also die on an untrappable gateway crash.
    Enum.each(Map.keys(s.workers), &Process.exit(&1, :kill))
    Enum.each(s.signals, fn {_, request} -> Process.exit(request.owner, :kill) end)
    :ok
  end

  defp eligible_source?(owner, spec) do
    is_pid(owner) and Process.alive?(owner) and spec.encoding == :s16le and
      spec.sample_rate == {48_000, 1} and length(spec.channels) == 1
  end

  defp dispatch(s) do
    idle = Enum.find(s.workers, fn {_, w} -> is_nil(w.token) and not w.retired end)
    token = Enum.find(s.queue, &(not MapSet.member?(s.busy, &1)))

    if idle && token do
      {pid, w} = idle
      :ets.delete(@ready, token)
      candidate = :ets.take(@latest, token)
      s = %{s | queue: List.delete(s.queue, token)}

      dispatch_candidate(s, pid, w, token, :ets.lookup(@slots, token), candidate)
    else
      s
    end
  end

  defp dispatch_candidate(s, pid, worker, token, [row], [{token, at, raw}]) do
    if now() - at <= 200 do
      deadline = now() + 200
      timer = Process.send_after(self(), {:feed_deadline, pid, token}, 200)
      send(pid, {:feed, token, row, at, raw, deadline})

      dispatch(%{
        s
        | busy: MapSet.put(s.busy, token),
          workers: Map.put(s.workers, pid, %{worker | token: token, timer: timer})
      })
    else
      dispatch(s)
    end
  end

  defp dispatch_candidate(s, _, _, _, _, _), do: dispatch(s)

  defp remove(s, token) do
    :ets.delete(@slots, token)
    :ets.delete(@latest, token)
    :ets.delete(@ready, token)
    {remove, keep} = Enum.split_with(s.owners, fn {_, r} -> r.token == token end)

    Enum.each(remove, fn {ref, r} ->
      Process.demonitor(ref, [:flush])
      Process.cancel_timer(r.timer)
    end)

    %{
      s
      | owners: Map.new(keep),
        keys: Map.reject(s.keys, fn {_, t} -> t == token end),
        queue: List.delete(s.queue, token)
    }
  end

  defp worker(parent, context, config) do
    parent_ref = Process.monitor(parent)
    worker_loop(parent, parent_ref, context, config)
  end

  defp worker_loop(parent, parent_ref, context, config) do
    receive do
      {:feed, token, {token, _key, bind, spec, _owner, expires}, at, raw, deadline} ->
        result =
          with true <- now() < min(expires, deadline) and now() - at <= 200,
               true <- :ets.member(@slots, token),
               :ok <- authorize_candidate(context, bind, deadline),
               true <- :ets.member(@slots, token) and now() < deadline do
            http(
              config,
              "feed",
              bind.id,
              raw,
              "application/octet-stream",
              [
                {"x-generation", to_string(bind.generation)},
                {"x-source-epoch", to_string(spec.source_epoch)},
                {"x-descriptor-ref", spec.descriptor_ref},
                {"x-source-kind", to_string(bind.source_kind)},
                {"x-profile", bind.profile}
              ],
              deadline,
              MedFabric.Exam.PreviewFeedFinch
            )
          else
            failure ->
              lab_diagnostic(bind.id, "before_feed_http", failure)
              {:error, :preview_dropped}
          end

        send(parent, {:feed_done, self(), token, result})
        worker_loop(parent, parent_ref, context, config)

      {:DOWN, ^parent_ref, :process, ^parent, _} ->
        :ok
    end
  end

  defp authorize_candidate(context, bind, deadline) do
    with {:ok, token} <- DeviceRootLock.preview_slot(context.root_owner) do
      result =
        Postgres.transaction(
          Context.effects(context),
          fn tx -> verify_preview_authority!(tx, bind) end,
          timeout: max(1, deadline - now())
        )

      :ok = DeviceRootLock.preview_done(context.root_owner, token)
      if result == {:ok, :ok} and now() < deadline, do: :ok, else: {:error, :preview_denied}
    end
  end

  defp verify_preview_authority!(tx, bind) do
    s = AcquisitionSessions.snapshot!(tx, bind.id, :read)

    unless s.state == "capturing" and s.generation == bind.generation and
             s.principal == bind.principal and
             s.lease_hash == AcquisitionSessions.hash(bind.lease),
           do: AcquisitionSessions.abort(tx, :preview_denied)

    AcquisitionSessions.authorize_source!(tx, s, :read)
    :ok
  end

  def capability(config, snapshot, actor, session) do
    now = System.system_time(:millisecond)
    audio = snapshot.descriptors["audio"]

    claims = %{
      "purpose" => "monitor",
      "acquisition" => snapshot.id,
      "source_kind" => snapshot.source_kind,
      "profile" => snapshot.profile,
      "generation" => to_string(snapshot.generation),
      "source_epoch" => audio["source_epoch"],
      "descriptor_ref" => audio["descriptor_ref"],
      "viewer" => actor,
      "viewer_session" => session,
      "issued_at_ms" => to_string(now),
      "expires_at_ms" => to_string(now + snapshot.preview_remaining_ms),
      "nonce" => AcquisitionSessions.nonce()
    }

    bytes = MedEx.CanonicalJSON.encode(claims)

    Base.url_encode64(bytes, padding: false) <>
      "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, config.secret, bytes), padding: false)
  end

  def request(config, path, id, body, content_type, headers \\ [])
      when path in ["offer", "status", "close", "renew"] do
    deadline = now() + if(path == "offer", do: 8_000, else: 2_000)

    with {:ok, token} <- GenServer.call(__MODULE__, {:signal_acquire, deadline}, 1_000) do
      result =
        http(
          config,
          path,
          id,
          body,
          content_type,
          headers,
          deadline,
          MedFabric.Exam.PreviewSignalFinch
        )

      :ok = GenServer.call(__MODULE__, {:signal_returned, token}, 1_000)
      result
    end
  catch
    :exit, _ -> {:error, :preview_unavailable}
  end

  # Req into:function and HTTP1 keep the actual stream in this process. The
  # absolute watchdog terminates this owner even during connect/header waits;
  # the optional admission slot remains unavailable after DOWN until the
  # optional subtree is restarted with its HTTP pools. No wrapper is recycled.
  defp http(config, path, id, body, type, headers, deadline, pool) do
    remaining = max(1, deadline - now())

    result =
      Req.post(config.url <> "/" <> path,
        body: body,
        headers: [
          {"authorization", "Bearer " <> config.secret},
          {"x-acquisition", id},
          {"content-type", type} | headers
        ],
        finch: [
          name: pool,
          pool_timeout: remaining,
          receive_timeout: remaining,
          request_timeout: remaining
        ],
        retry: false,
        redirect: false,
        decode_body: false,
        into: fn chunk, pair -> bounded_body(chunk, pair, deadline) end
      )

    lab_diagnostic(id, path, result)

    case result do
      {:ok, %{status: 200, body: bytes}} when is_binary(bytes) and byte_size(bytes) <= 65_536 ->
        if now() < deadline, do: {:ok, bytes}, else: {:error, :preview_deadline}

      _ ->
        {:error, :preview_unavailable}
    end
  end

  @doc false
  def lab_diagnostic("baseline-" <> _ = id, stage, result) do
    if match?(%{local?: true}, Application.get_env(:mf_exam, :lab)) do
      outcome =
        case result do
          {:ok, %{status: status}} -> status
          {:error, %{__struct__: module, reason: reason}} when is_atom(reason) -> {module, reason}
          {:error, %{__struct__: module}} -> module
          {:error, {reason, _}} when is_atom(reason) -> reason
          {:error, reason} when is_atom(reason) -> reason
          reason when is_atom(reason) -> reason
          _ -> :unexpected
        end

      key = {__MODULE__, :lab_diagnostic, id, stage, outcome}

      unless Process.put(key, true),
        do: IO.puts("preview-diagnostic #{id} #{stage} #{inspect(outcome)}")
    end

    :ok
  end

  def lab_diagnostic(_, _, _), do: :ok

  defp bounded_body({:data, data}, {request, response}, deadline) do
    body = response.body || ""

    if now() < deadline and byte_size(body) + byte_size(data) <= 65_536,
      do: {:cont, {request, %{response | body: body <> data}}},
      else: {:halt, {request, %{response | status: 502, body: ""}}}
  end

  defp bounded_body(_, pair, deadline),
    do: if(now() < deadline, do: {:cont, pair}, else: {:halt, pair})

  defp now, do: System.monotonic_time(:millisecond)
end

defmodule MedFabric.Exam.PreviewSupervisor do
  @moduledoc false
  alias MedFabric.Exam.PreviewGateway

  def start_link({context, config}) do
    Supervisor.start_link(PreviewGateway.worker_children(context, config),
      strategy: :one_for_all
    )
  end
end

defmodule MedFabric.ExamWeb.DevicePreview do
  @moduledoc false
  import Plug.Conn
  alias MedFabric.Exam.PreviewGateway
  alias MedFabric.Store.AcquisitionSessions
  def init(opts), do: opts

  def call(conn, _) do
    actor = get_session(conn, :exam_actor)
    session = get_session(conn, :exam_session)
    p = conn.path_params
    op = conn.body_params["operation"]
    sdp = conn.body_params["sdp"] || ""

    with "clinician" <- get_session(conn, :exam_role),
         true <- op in ["offer", "status", "close", "renew"],
         true <- is_binary(sdp) and byte_size(sdp) <= 32_768,
         %{url: _, secret: _} = config <- Application.get_env(:mf_exam, :sidecar),
         {:ok, snapshot} <-
           AcquisitionSessions.preview_authority(
             MedFabric.Exam.context().db,
             p["encounter_id"],
             p["id"],
             actor,
             session
           ),
         token = PreviewGateway.capability(config, snapshot, actor, session),
         {:ok, bytes} <-
           PreviewGateway.request(
             config,
             op,
             p["id"],
             JSON.encode!(
               if(op == "offer", do: %{"token" => token, "sdp" => sdp}, else: %{"token" => token})
             ),
             "application/json"
           ) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_content_type("application/json")
      |> send_resp(200, bytes)
    else
      failure ->
        PreviewGateway.lab_diagnostic(
          p["id"],
          "browser_#{op || "unknown"}_authority_or_signal",
          failure
        )

        send_resp(conn, 503, "Preview unavailable")
    end
  end
end
