defmodule MedFabric.Acceptance.ProcessLab do
  @moduledoc false
  # This script owns only the subprocess groups it created. Output stays in the
  # private lab, and every wait (including cleanup) has a monotonic deadline.
  def init(directory, deadline) do
    Process.put({__MODULE__, :directory}, directory)
    Process.put({__MODULE__, :deadline}, System.monotonic_time(:millisecond) + deadline)
    Process.put({__MODULE__, :children}, [])
    Process.put({__MODULE__, :statuses}, %{})
    Process.put({__MODULE__, :interrupted}, false)
    owner = self()

    for signal <- [:sigterm] do
      {:ok, _handler_id} =
        System.trap_signal(signal, {__MODULE__, signal}, fn ->
          send(owner, :mf_lab_interrupt)
          :ok
        end)
    end
  end

  def launch!(name, executable, args, cwd, env) do
    drain()
    children = children()
    number = length(children) + 1
    directory = Process.get({__MODULE__, :directory})
    log = Path.join([directory, "logs", "#{number}-#{name}.log"])
    pidfile = log <> ".pid"
    started = System.monotonic_time(:millisecond)
    File.mkdir_p!(Path.dirname(log))

    File.write!(
      log <> ".command.json",
      JSON.encode_to_iodata!(%{
        name: name,
        cwd: cwd,
        command: sanitize([executable | args]),
        started_monotonic_ms: started,
        status: "incomplete"
      }),
      [:exclusive, :sync]
    )

    executable = System.find_executable(executable) || raise("Missing prerequisite #{executable}")
    python = System.find_executable("python3") || raise("Missing python3")
    supervisor = Path.expand("../../build_support/qualification_process.py", __DIR__)
    seconds = min(5400, max(1, div(Process.get({__MODULE__, :deadline}) - started, 1000)))

    port =
      Port.open({:spawn_executable, python}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:cd, cwd},
        {:args,
         [supervisor, "--pidfile", pidfile, "--log", log, to_string(seconds), executable | args]},
        {:env, port_env(env)}
      ])

    child = %{
      name: name,
      port: port,
      log: log,
      pidfile: pidfile,
      started: started,
      command: sanitize([executable | args]),
      cwd: cwd
    }

    Process.put({__MODULE__, :children}, [child | children])
    # A fast command may exit before the next poll, but must have written PID.
    pid =
      wait!(
        fn -> owned_pid(pidfile) end,
        5_000,
        nil,
        "#{name} session creation"
      )

    if pid <= 1, do: raise("Unsafe process group identity")
    child = Map.put(child, :pid, pid)
    Process.put({__MODULE__, :children}, [child | children])
    child
  end

  defp port_env(env) do
    Map.merge(Map.new(System.get_env(), fn {key, _} -> {key, false} end), env)
    |> Enum.map(fn {key, value} ->
      {String.to_charlist(key),
       if(value == false or is_nil(value), do: false, else: String.to_charlist(value))}
    end)
  end

  def run!(name, executable, args, cwd, env, timeout \\ 180_000) do
    child = launch!(name, executable, args, cwd, env)
    await_success!(child, timeout)
    child
  end

  def await_success!(child, timeout) do
    code = await!(child, timeout)
    unless code == 0, do: raise(failure(child, code))
    :ok
  end

  def result(%{result: {path, previous}}) do
    # Spool.write! installs a new inode by rename. Never attribute an old
    # result from a prior process to a failed restart.
    with {:ok, %{type: :regular, size: size}} = current <- File.stat(path),
         true <- current != previous and size <= 65_536,
         {:ok, bytes} <- File.read(path),
         {:ok, result} when is_map(result) <- JSON.decode(bytes) do
      Map.take(result, ["status", "failure", "manifest_digest"])
    else
      _ -> nil
    end
  end

  def result(_), do: nil

  def failure(child, code) do
    message = "#{child.name} exited #{code}; see #{Path.basename(child.log)}"

    case result(child) do
      %{"status" => "interrupted", "failure" => reason} when is_binary(reason) ->
        message <> "; " <> reason

      _ ->
        message
    end
  end

  def await!(child, timeout) do
    deadline =
      min(
        System.monotonic_time(:millisecond) + timeout,
        Process.get({__MODULE__, :deadline}, :infinity)
      )

    await_exit!(child, deadline)
  end

  defp await_exit!(child, deadline) do
    case status(child) do
      nil ->
        remaining = deadline - System.monotonic_time(:millisecond)
        if remaining <= 0, do: raise("Deadline expired: #{child.name} exit")

        receive do
          message ->
            observe(message)
            await_exit!(child, deadline)
        after
          remaining -> raise "Deadline expired: #{child.name} exit"
        end

      code ->
        code
    end
  end

  def observe(:mf_lab_interrupt), do: raise("Acceptance interrupted")

  def observe({port, {:exit_status, status}}) when is_port(port) do
    Process.put(
      {__MODULE__, :statuses},
      Map.put(Process.get({__MODULE__, :statuses}, %{}), port, status)
    )

    child = Enum.find(children(), &(&1.port == port))

    if child do
      File.write!(
        child.log <> ".result.json",
        JSON.encode_to_iodata!(%{
          name: child.name,
          command: child.command,
          cwd: child.cwd,
          exit: status,
          signal: if(status in 129..192, do: status - 128),
          elapsed_ms: System.monotonic_time(:millisecond) - child.started,
          cleanup: if(status == 125, do: "unknown", else: "complete"),
          log: Path.basename(child.log)
        }),
        [:sync]
      )
    end

    :ok
  end

  def observe({port, {:data, bytes}}) when is_port(port) do
    child = Enum.find(children(), &(&1.port == port))
    if child, do: File.write!(child.log <> ".supervisor.log", bytes, [:append])

    :ok
  end

  def observe({:EXIT, port, _}) when is_port(port), do: :ok
  def observe(_), do: :ok

  defp sanitize(args) do
    args
    |> Enum.map_reduce(false, fn arg, hide ->
      {if(hide,
         do: "[REDACTED]",
         else: String.replace(arg, ~r{(https?://)[^/@[:space:]]+@}, "\\1[REDACTED]@")
       ), Regex.match?(~r/\A--?(password|secret|token|credential|key)\z/i, arg)}
    end)
    |> elem(0)
  end

  def wait!(fun, timeout, child \\ nil, label \\ "readiness/evidence") do
    deadline =
      min(
        System.monotonic_time(:millisecond) + timeout,
        Process.get({__MODULE__, :deadline}, :infinity)
      )

    poll!(fun, deadline, child, label)
  end

  defp poll!(fun, deadline, child, label) do
    drain()
    if Process.get({__MODULE__, :interrupted}), do: raise("Acceptance interrupted")

    if child do
      if code = status(child), do: raise("#{failure(child, code)} before #{label}")
    end

    if System.monotonic_time(:millisecond) >= deadline, do: raise("Deadline expired: #{label}")

    case fun.() do
      value when value not in [false, nil] ->
        value

      _ ->
        Process.sleep(50)
        poll!(fun, deadline, child, label)
    end
  end

  def status(child) do
    drain()
    Map.get(Process.get({__MODULE__, :statuses}, %{}), child.port)
  end

  defp drain do
    receive do
      :mf_lab_interrupt ->
        Process.put({__MODULE__, :interrupted}, true)
        drain()

      {port, {:exit_status, _status}} = message when is_port(port) ->
        observe(message)
        drain()

      {port, {:data, _bytes}} = message when is_port(port) ->
        observe(message)
        drain()

      {:EXIT, port, _reason} when is_port(port) ->
        drain()
    after
      0 -> :ok
    end
  end

  def kill!(child) do
    unless status(child) == nil, do: raise("#{child.name} exited before deliberate fault")
    signal!(child, "KILL")

    unless bounded_exit(child, 10_000) == 137,
      do: raise("#{child.name} did not report SIGKILL exit 137")

    :ok
  end

  def stop!(nil, _signal), do: :ok

  def stop!(child, signal) do
    if status(child) == nil do
      signal!(child, signal)

      case bounded_exit(child, 8_000) do
        nil ->
          signal!(child, "KILL")
          bounded_exit(child, 2_000) || raise("Failed to stop #{child.name}")

        code ->
          code
      end
    else
      status(child)
    end
  end

  defp owned_pid(path) do
    with {:ok, value} <- File.read(path),
         {pid, ""} when pid > 1 <- Integer.parse(String.trim(value)) do
      pid
    else
      _ -> false
    end
  end

  defp signal!(child, signal) do
    # The session ID comes from our private pidfile; a live Port is required.
    # A normal completed command cannot be signalled using a stale PID.
    if status(child) == nil do
      case System.cmd("kill", ["-#{signal}", "--", "-#{child.pid}"], stderr_to_stdout: true) do
        {_, 0} -> :ok
        {_, _} -> verify_signal_race!(child)
      end
    end
  end

  defp verify_signal_race!(child) do
    if is_nil(status(child)), do: raise("Could not signal #{child.name}")
  end

  defp bounded_exit(child, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_exit(child, deadline)
  end

  defp do_exit(child, deadline) do
    case status(child) do
      nil ->
        remaining = max(0, deadline - System.monotonic_time(:millisecond))

        receive do
          message ->
            observe(message)
            do_exit(child, deadline)
        after
          remaining -> nil
        end

      code ->
        code
    end
  end

  def children, do: Process.get({__MODULE__, :children}, [])

  def close! do
    failures =
      Enum.flat_map(children(), fn child ->
        try do
          if Map.has_key?(child, :pid) do
            code = stop!(child, "TERM")
            if code == 125, do: raise("Unknown descendant cleanup")
          else
            Port.close(child.port)
          end

          []
        rescue
          _ -> [child.name]
        end
      end)

    for signal <- [:sigterm], do: System.untrap_signal(signal, {__MODULE__, signal})
    if failures != [], do: raise("Failed to clean up: #{Enum.join(failures, ", ")}")
    :ok
  end

  def evidence do
    Enum.map(Enum.reverse(children()), fn child ->
      %{
        name: child.name,
        pid: child[:pid],
        exit: status(child),
        log: Path.basename(child.log),
        command: child.command,
        cwd: child.cwd,
        elapsed_ms: System.monotonic_time(:millisecond) - child.started,
        cleanup: if(status(child) in [nil, 125], do: "unknown", else: "complete")
      }
    end)
  end
end
