defmodule MedFabric.Qualification.FaultBuild do
  @moduledoc """
  Explicit, separately identified qualification build. This file is not part of
  any package or production application. It recompiles three installed modules
  in memory before application startup, records their source and BEAM hashes,
  and uses only the SDK's internal, explicitly supplied test hook.

  Normal installed-artifact cases and both soaks never load this module. A
  deterministic seam is not evidence of unchanged installed executable bytes.
  """
  @table __MODULE__

  def install!(directory) do
    directory = Path.expand(directory)
    %{type: :directory, mode: mode} = File.lstat!(directory)
    if Bitwise.band(mode, 0o077) != 0, do: raise("Private fault-build directory required")
    table = :ets.new(@table, [:named_table, :public, :set])
    :ets.insert(@table, {:directory, directory})
    :ets.give_away(table, spawn(fn -> Process.sleep(:infinity) end), :ok)

    modules = [
      {MedFabric.Exam.AcquisitionIngress, %{start_writer: 1, checkpoint: 1, stage: 1, stall: 1}},
      {MedFabric.Exam.AcquisitionManifest, %{install: 1, promote: 1}},
      {MedFabric.ExamWeb.AcquisitionSocket, %{measurement: 1, command_result: 1}}
    ]

    previous = Code.compiler_options(ignore_module_conflict: true)

    try do
      records = for {module, expected} <- modules, do: compile!(module, expected)

      identity = %{
        schema: "medfabric.qualification-fault-build.v1",
        classification: "instrumented-test-build",
        unchanged_installed_candidate: false,
        modules: records
      }

      filename = "build-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower) <> ".json"
      File.write!(Path.join(directory, filename), JSON.encode_to_iodata!(identity), [:exclusive])
      IO.puts("Explicit qualification fault build loaded; executable identity is instrumented")
    after
      Code.compiler_options(previous)
    end
  end

  defp compile!(module, expected) do
    Code.ensure_loaded!(module)
    source = module.module_info(:compile) |> Keyword.fetch!(:source) |> to_string()
    bytes = File.read!(source)
    tree = Code.string_to_quoted!(bytes, file: source)

    {modified, counts} =
      Macro.postwalk(tree, %{}, fn node, counts ->
        {replacement, added} = rewrite(node, %{})

        if Enum.all?(Map.keys(added), &Map.has_key?(expected, &1)) do
          {replacement, Map.merge(counts, added, fn _, left, right -> left + right end)}
        else
          {node, counts}
        end
      end)

    unless counts == expected, do: raise("Fault seam drift in #{module}: #{inspect(counts)}")
    [{^module, beam}] = Code.compile_quoted(modified, source)

    %{
      module: to_string(module),
      source_sha256: sha(bytes),
      instrumented_source_sha256: sha(Macro.to_string(modified)),
      instrumented_beam_sha256: sha(beam),
      seams: counts
    }
  end

  defp rewrite({{:., _, [{:__aliases__, _, [:StreamWriter]}, :start_link]}, _, [opts]}, counts) do
    {quote(do: unquote(__MODULE__).start_writer(unquote(opts))), add(counts, :start_writer)}
  end

  defp rewrite({{:., _, [{:__aliases__, _, [:StreamWriter]}, :checkpoint]}, _, args}, counts) do
    [writer, fence, deadlines] = args
    tx = Macro.var(:tx, nil)
    state = Macro.var(:s, nil)

    tree =
      quote do
        unquote(__MODULE__).checkpoint(
          unquote(tx),
          unquote(state),
          unquote(writer),
          unquote(fence),
          unquote(deadlines)
        )
      end

    {tree, add(counts, :checkpoint)}
  end

  defp rewrite(
         {:defp, meta,
          [
            {:staged_result, head, [{:s, _, _}, {:staged, _, _}, {:drain, _, _}]} = signature,
            [do: body]
          ]},
         counts
       ) do
    state = Macro.var(:s, nil)

    prefix =
      quote(
        do:
          unquote(__MODULE__).hit(
            "staged_before_checkpoint",
            elem(unquote(state).key, 1)
          )
      )

    {{:defp, meta, [{:staged_result, head, elem(signature, 2)}, [do: block(prefix, body)]]},
     add(counts, :stage)}
  end

  defp rewrite(
         {:defp, meta, [{:protected, _, [{:s, _, _}, {:operation, _, _}]} = signature, clauses]},
         counts
       ) do
    state = Macro.var(:s, nil)

    prefix =
      quote(do: unquote(__MODULE__).hit("writer_stall", elem(unquote(state).key, 1)))

    clauses = Keyword.update!(clauses, :do, &block(prefix, &1))
    {{:defp, meta, [signature, clauses]}, add(counts, :stall)}
  end

  defp rewrite({:<-, meta, [left, {:install, _, [_, id, _, _, _]} = call]}, counts) do
    wrapped =
      quote do
        unquote(__MODULE__).after_result(
          fn -> unquote(call) end,
          "manifest_install",
          "all",
          unquote(id)
        )
      end

    {{:<-, meta, [left, wrapped]}, add(counts, :install)}
  end

  defp rewrite({{:., _, [{:__aliases__, _, [:S]}, :promote]}, _, [_, id, _, _]} = call, counts) do
    wrapped =
      quote do
        unquote(__MODULE__).after_result(
          fn -> unquote(call) end,
          "db_completion",
          "all",
          unquote(id)
        )
      end

    {wrapped, add(counts, :promote)}
  end

  defp rewrite({{:., _, [{:__aliases__, _, [:MeasurementEvents]}, :put]}, _, _} = call, counts) do
    wrapped =
      quote do
        unquote(__MODULE__).after_result(
          fn -> unquote(call) end,
          "measurement_commit",
          "all",
          "committed"
        )
      end

    {wrapped, add(counts, :measurement)}
  end

  defp rewrite(
         {{:., _, [{:__aliases__, _, [:DeviceCommands]}, :result]}, _, [_, _, result]} = call,
         counts
       ) do
    wrapped =
      quote do
        unquote(__MODULE__).command_result(fn -> unquote(call) end, unquote(result))
      end

    {wrapped, add(counts, :command_result)}
  end

  defp rewrite(node, counts), do: {node, counts}
  defp add(counts, key), do: Map.update(counts, key, 1, &(&1 + 1))
  defp block(prefix, body), do: {:__block__, [], [prefix, body]}
  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  def start_writer(opts) do
    stream = opts[:stream].stream_id
    fence = opts[:fence]
    hook = fn point -> storage(point, stream, fence) end
    MedEx.StreamWriter.start_link_internal(opts, MedEx.Storage.File, hook)
  end

  def checkpoint(tx, state, writer, fence, deadlines) do
    %{rows: [[backend]]} = Postgrex.query!(tx, "SELECT pg_backend_pid()", [])
    :ets.insert(@table, {{:backend, fence}, backend})
    result = MedEx.StreamWriter.checkpoint(writer, fence, deadlines)

    if match?({:ok, %MedEx.Receipt{}}, result),
      do: hit("durable_before_projection", elem(state.key, 1))

    result
  end

  defp storage(:after_journal_sync, stream, fence) do
    # The identity record is a real effect but is not the checkpoint under test.
    generation = Process.get({__MODULE__, :generation}, 0) + 1
    Process.put({__MODULE__, :generation}, generation)

    if generation > 1 do
      case :ets.lookup(@table, {:backend, fence}) do
        [{_, backend}] -> hit("journal_sync", stream, Integer.to_string(backend))
        [] -> :ok
      end
    end

    :ok
  end

  defp storage(:after_object_install, stream, _), do: hit("after_object_install", stream)
  defp storage(_, _, _), do: :ok

  # Refuse one actual applied result before SQL, forcing the normal recoverable
  # socket close. The independent Handheld has already persisted its result.
  def command_result(fun, %{"status" => "applied"} = result) do
    [{:directory, directory}] = :ets.lookup(@table, :directory)
    path = Path.join(directory, "command_result.all.armed")

    case File.rename(path, path <> ".claimed") do
      :ok ->
        File.write!(String.replace_suffix(path, ".armed", ".reached"), JSON.encode!(result), [
          :exclusive
        ])

        {:error, :control_busy}

      {:error, :enoent} ->
        fun.()

      error ->
        raise "Could not claim command result fault: #{inspect(error)}"
    end
  end

  def command_result(fun, _), do: fun.()

  def after_result(fun, point, stream, payload) do
    result = fun.()
    if result == :ok or match?({:ok, _}, result), do: hit(point, stream, payload)
    result
  end

  def hit(point, stream, payload \\ "reached") do
    [{:directory, directory}] = :ets.lookup(@table, :directory)
    path = Path.join(directory, point <> "." <> stream <> ".armed")
    claimed = path <> ".claimed"

    case File.rename(path, claimed) do
      :ok ->
        reached = String.replace_suffix(path, ".armed", ".reached")
        File.write!(reached, payload, [:exclusive])
        wait!(reached, System.monotonic_time(:millisecond) + 30_000)
        File.rm!(claimed)
        :ok

      {:error, :enoent} ->
        :ok

      error ->
        raise "Fault seam could not claim request: #{inspect(error)}"
    end
  end

  defp wait!(path, deadline) do
    cond do
      not File.exists?(path) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise "Qualification seam timed out: #{path}"

      true ->
        Process.sleep(20)
        wait!(path, deadline)
    end
  end
end
