defmodule MedFabric.MediaSourceBarrier do
  @moduledoc false
  # Isolated test-VM instrumentation of actual source entry points. No hook is
  # compiled into a product. Missing/changed anchors fail instead of passing a
  # scenario whose required interleaving did not execute.
  @key {__MODULE__, :armed}

  def with_source(module, path, substitutions, fun) do
    {^module, original, filename} = :code.get_object_code(module)
    source = File.read!(path)

    patched = Enum.reduce(substitutions, source, fn {needle, replacement}, text ->
      if length(:binary.matches(text, needle)) != 1,
        do: raise("fault barrier source anchor must occur exactly once: #{inspect(needle)}")
      String.replace(text, needle, replacement, global: false)
    end)

    previous = Code.compiler_options()
    Code.compiler_options(ignore_module_conflict: true)
    try do
      {^module, beam} = patched |> Code.compile_string(path) |> List.keyfind(module, 0)
      IO.puts("MEDIA_FAULT_BUILD " <> JSON.encode!(%{module: inspect(module),
        source_sha256: sha(source), instrumented_source_sha256: sha(patched),
        instrumented_beam_sha256: sha(beam), classification: "instrumented-test-build",
        unchanged_installed_candidate: false}))
      fun.()
    after
      disarm()
      {:module, ^module} = :code.load_binary(module, filename, original)
      Code.compiler_options(ignore_module_conflict: previous.ignore_module_conflict)
    end
  end

  def arm(point, owner),
    do: :persistent_term.put(@key, Map.put(:persistent_term.get(@key, %{}), point, {owner, self()}))
  def disarm, do: :persistent_term.erase(@key)

  def after_call(point, value) do
    case Map.get(:persistent_term.get(@key, %{}), point) do
      {owner, controller} when owner == self() ->
        token = make_ref()
        send(controller, {:media_barrier, self(), point, token, value})
        receive do
          {:media_continue, ^token} -> value
        after
          10_000 -> exit({:barrier_not_released, point})
        end
      _ -> value
    end
  end

  def before_call(point, fun) do
    after_call(point, :before)
    fun.()
  end

  def source(relative, current_root) do
    Path.join(System.get_env("MF_FAULT_SOURCE_ROOT", current_root), relative)
  end

  def record(scenario, observation),
    do: IO.puts("MEDIA_FAULT " <> JSON.encode!(%{scenario: scenario, observation: observation}))
  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
