defmodule MedFabric.Exam.PreviewGateway do
  @moduledoc "Exact registered latest slots, coalesced wakes and fixed independently bounded optional HTTP owners."
  use GenServer
  alias MedEx.Wire.FrameV1
  alias MedFabric.Exam.{Context, LogPrivacy}
  alias MedFabric.Store.{AcquisitionSessions, Postgres}
  @slots __MODULE__.Slots
  @cap 64
  @cas_attempts 3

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

    :ets.new(@slots, [
      :named_table,
      :public,
      :set,
      write_concurrency: true,
      read_concurrency: true
    ])

    parent = self()

    workers =
      for _ <- 1..config.feed_workers do
        pid = spawn_link(fn -> worker(parent, config) end)
        ref = Process.monitor(pid)
        {pid, %{ref: ref, token: nil, version: nil, timer: nil, retired: false}}
      end

    Process.send_after(self(), :recover_wakes, 100)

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
    with {:ok, frame} <- FrameV1.decode(raw),
         true <-
           frame.stream_number == 3 and frame.sample_count == 960 and
             byte_size(frame.payload) == 1920 do
      publish_slot(token, frame.source_epoch, raw, @cas_attempts)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def feed(_, _), do: :ok

  def registered?(token) when is_reference(token) do
    :ets.member(@slots, token)
  rescue
    ArgumentError -> false
  end

  def registered?(_), do: false

  defp publish_slot(_token, _source_epoch, _raw, 0), do: :ok

  defp publish_slot(token, source_epoch, raw, attempts) do
    t = now()

    case :ets.lookup(@slots, token) do
      [{^token, version, _key, _bind, spec, _owner, expires, _latest, ready}]
      when t < expires and spec.source_epoch == source_epoch ->
        replace_publish_slot(token, version, source_epoch, raw, t, ready, attempts)

      _ ->
        :ok
    end
  end

  defp replace_publish_slot(token, version, source_epoch, raw, t, ready, attempts) do
    spec_replace = [
      {
        {token, version, :"$1", :"$2", :"$3", :"$4", :_, :_, :"$5"},
        [],
        [
          {{{:const, token}, version + 1, :"$1", :"$2", :"$3", :"$4", t + 30_000,
            {:const, {t, raw}}, true}}
        ]
      }
    ]

    case :ets.select_replace(@slots, spec_replace) do
      1 ->
        if not ready, do: send(__MODULE__, {:ready, token})
        :ok

      0 ->
        publish_slot(token, source_epoch, raw, attempts - 1)
    end
  end

  def handle_call({:register, context, bind, spec, owner}, _, s) do
    key =
      {bind.id, to_string(bind.source_kind), bind.profile, bind.generation, spec.source_epoch,
       spec.descriptor_ref, bind.connection}

    old =
      Enum.find_value(s.keys, fn {k, t} ->
        if elem(k, 0) == bind.id and elem(k, 1) == to_string(bind.source_kind), do: t
      end)

    if (not is_nil(old) or map_size(s.keys) < @cap) and eligible_source?(owner, spec) do
      s = if old, do: remove(s, old), else: s
      token = make_ref()
      ref = Process.monitor(owner)
      expires = now() + 30_000
      timer = Process.send_after(self(), {:expire, token}, 30_000)
      :ets.insert(@slots, {token, 1, key, bind, spec, owner, expires, nil, false})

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
      %{owner: ^owner, ref: ref, timer: timer, retired: false} ->
        if Process.cancel_timer(timer) != false do
          Process.demonitor(ref, [:flush])
          Process.unlink(owner)
          {:reply, :ok, %{s | signals: Map.delete(s.signals, token)}}
        else
          {:reply, {:error, :request_cleanup_unknown}, s}
        end

      _ ->
        {:reply, {:error, :request_cleanup_unknown}, s}
    end
  end

  def handle_info(:recover_wakes, s) do
    # A publisher may exit after setting ready but before sending its wake.
    # Select only the tokens, including any left pending after a contended take.
    pending = :ets.select(@slots, [{{:"$1", :_, :_, :_, :_, :_, :_, :_, true}, [], [:"$1"]}])
    Process.send_after(self(), :recover_wakes, 100)
    {:noreply, dispatch(%{s | queue: Enum.uniq(s.queue ++ pending)})}
  end

  def handle_info({:ready, token}, s) do
    queue =
      if token in s.queue or not :ets.member(@slots, token), do: s.queue, else: s.queue ++ [token]

    {:noreply, dispatch(%{s | queue: queue})}
  end

  def handle_info({:feed_done, pid, token, version, result}, s) do
    case s.workers[pid] do
      %{token: ^token, version: ^version, timer: timer, retired: false} = worker ->
        if Process.cancel_timer(timer) != false do
          # A completed synchronous request can free its logical slot. Native checkout
          # retirement still requires pinned dependency qualification; a retired slot never revives here.
          s = %{
            s
            | workers:
                Map.put(s.workers, pid, %{
                  worker
                  | token: nil,
                    version: nil,
                    timer: nil,
                    retired: not Process.alive?(pid)
                }),
              busy: MapSet.delete(s.busy, token)
          }

          _ = result
          {:noreply, dispatch(s)}
        else
          # The deadline message already owns retirement; leave it actionable.
          {:noreply, s}
        end

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:feed_deadline, pid, token, version}, s) do
    case s.workers[pid] do
      %{token: ^token, version: ^version, retired: false} = worker ->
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
      [{^token, _, _, _, _, _, expires, _, _}] ->
        if expires > now() do
          Process.send_after(self(), {:expire, token}, max(0, expires - now()))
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

      match?(%{ref: ^ref}, s.workers[pid]) ->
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
      s = %{s | queue: List.delete(s.queue, token)}
      dispatch_candidate(s, pid, w, token, take_slot(token, @cas_attempts))
    else
      s
    end
  end

  defp take_slot(_token, 0), do: :empty

  defp take_slot(token, attempts) do
    case :ets.lookup(@slots, token) do
      [{^token, version, key, bind, spec, owner, expires, {at, raw}, _ready}] ->
        spec_replace = [
          {
            {token, version, :"$1", :"$2", :"$3", :"$4", :"$5", :_, :_},
            [],
            [{{{:const, token}, version + 1, :"$1", :"$2", :"$3", :"$4", :"$5", nil, false}}]
          }
        ]

        if :ets.select_replace(@slots, spec_replace) == 1,
          do: {:ok, {token, key, bind, spec, owner, expires}, version, at, raw},
          else: take_slot(token, attempts - 1)

      _ ->
        :empty
    end
  end

  defp dispatch_candidate(s, pid, worker, token, {:ok, row, version, at, raw}) do
    {^token, _key, _bind, _spec, _owner, expires} = row
    deadline = min(expires, at + 200)

    if :ets.member(@slots, token) and now() < deadline do
      timer =
        Process.send_after(
          self(),
          {:feed_deadline, pid, token, version},
          max(1, deadline - now())
        )

      send(pid, {:feed, token, version, row, at, raw, deadline, s.context})

      dispatch(%{
        s
        | busy: MapSet.put(s.busy, token),
          workers:
            Map.put(s.workers, pid, %{worker | token: token, version: version, timer: timer})
      })
    else
      dispatch(s)
    end
  end

  defp dispatch_candidate(s, _, _, _, _), do: dispatch(s)

  defp remove(s, token) do
    :ets.delete(@slots, token)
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

  defp worker(parent, config) do
    parent_ref = Process.monitor(parent)
    worker_loop(parent, parent_ref, config)
  end

  defp worker_loop(parent, parent_ref, config) do
    receive do
      {:feed, token, version, {token, _key, bind, spec, _owner, expires}, at, raw, deadline,
       context} ->
        result =
          with true <- now() < min(expires, deadline) and now() - at <= 200,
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
            _ -> {:error, :preview_dropped}
          end

        send(parent, {:feed_done, self(), token, version, result})
        worker_loop(parent, parent_ref, config)

      {:DOWN, ^parent_ref, :process, ^parent, _} ->
        :ok
    end
  end

  defp authorize_candidate(context, bind, deadline) do
    result =
      Postgres.read(
        Context.reads(context),
        fn tx -> verify_preview_authority!(tx, bind) end,
        timeout: max(1, min(100, deadline - now()))
      )

    if result == {:ok, :ok} and now() < deadline, do: :ok, else: {:error, :preview_denied}
  rescue
    _ -> {:error, :preview_denied}
  catch
    :exit, _ -> {:error, :preview_denied}
  end

  defp verify_preview_authority!(tx, bind) do
    s = AcquisitionSessions.snapshot!(tx, bind.id, :read)

    unless s.state == "capturing" and s.generation == bind.generation and
             s.principal == bind.principal and
             s.lease_hash == MedEx.Serialization.sha256(bind.lease),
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
    deadline = now() + signal_budget(path)

    with {:ok, token} <- GenServer.call(__MODULE__, {:signal_acquire, deadline}, 1_000) do
      # Status polling can race the sidecar's HTTP/1 idle timeout. Do not
      # reuse a signaling socket or replay a possibly applied operation.
      result =
        http(
          config,
          path,
          id,
          body,
          content_type,
          [{"connection", "close"} | headers],
          deadline,
          MedFabric.Exam.PreviewSignalFinch
        )

      with :ok <- GenServer.call(__MODULE__, {:signal_returned, token}, 1_000), do: result
    end
  catch
    :exit, reason ->
      LogPrivacy.failure("preview_signal_#{path}", reason, __STACKTRACE__)
      {:error, :preview_unavailable}
  end

  defp signal_budget("offer"), do: 8_000
  defp signal_budget("close"), do: 11_000
  defp signal_budget(_), do: 2_000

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

    case result do
      {:ok, %{status: 200, body: bytes}} when is_binary(bytes) and byte_size(bytes) <= 65_536 ->
        if now() < deadline, do: {:ok, bytes}, else: {:error, :preview_deadline}

      failure ->
        report_http_failure(path, failure)
        {:error, :preview_unavailable}
    end
  end

  defp report_http_failure("feed", _failure), do: :ok

  defp report_http_failure(path, {:ok, %{status: status}}) when status in 100..599,
    do: LogPrivacy.failure("preview_signal_#{path}_#{status}", :http_response)

  defp report_http_failure(path, failure),
    do: LogPrivacy.failure("preview_signal_#{path}", failure)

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
  alias MedFabric.Exam.{Context, PreviewGateway}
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
             Context.reads(MedFabric.Exam.context()),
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
      _ -> send_resp(conn, 503, "Preview unavailable")
    end
  end
end
