defmodule MedFabric.SourceBarrier do
  @moduledoc false
  # Test-only, separately identified executable instrumentation. Never report
  # these interleavings as qualification of unchanged installed bytes.
  @key {__MODULE__, :armed}

  def with_source(module, substitutions, run)
      when is_list(substitutions) and is_function(run, 0) do
    path = module.module_info(:compile) |> Keyword.fetch!(:source) |> to_string()
    with_source(module, path, substitutions, run, "FABRIC_FAULT_BUILD")
  end

  def with_source(module, path, substitutions, run, label \\ "MEDIA_FAULT_BUILD")
      when is_binary(path) and is_list(substitutions) and is_function(run, 0) do
    {^module, original, filename} = :code.get_object_code(module)
    source = File.read!(path)

    modified =
      Enum.reduce(substitutions, source, fn {needle, replacement}, text ->
        unless length(:binary.matches(text, needle)) == 1,
          do: raise("source barrier anchor drift: #{inspect(needle)}")

        String.replace(text, needle, replacement, global: false)
      end)

    options = Code.compiler_options()
    Code.compiler_options(ignore_module_conflict: true)

    try do
      {^module, beam} = modified |> Code.compile_string(path) |> List.keyfind(module, 0)

      IO.puts(
        label <>
          " " <>
          JSON.encode!(%{
            module: inspect(module),
            source_sha256: MedEx.Serialization.sha256(source),
            instrumented_source_sha256: MedEx.Serialization.sha256(modified),
            instrumented_beam_sha256: MedEx.Serialization.sha256(beam),
            classification: "instrumented-test-build",
            unchanged_installed_candidate: false
          })
      )

      run.()
    after
      disarm()
      {:module, ^module} = :code.load_binary(module, filename, original)
      Code.compiler_options(ignore_module_conflict: options.ignore_module_conflict)
    end
  end

  def arm(point, owner),
    do:
      :persistent_term.put(@key, Map.put(:persistent_term.get(@key, %{}), point, {owner, self()}))

  def disarm, do: :persistent_term.erase(@key)

  def pause(point, value) do
    case Map.get(:persistent_term.get(@key, %{}), point) do
      {owner, controller} when owner == self() or owner == :any ->
        token = make_ref()
        send(controller, {:fabric_barrier, self(), point, token, value})

        receive do
          {:fabric_continue, ^token} -> value
          {:fabric_exit, ^token, reason} -> exit(reason)
        after
          10_000 -> exit({:unreleased_fault_barrier, point})
        end

      _ ->
        value
    end
  end

  def before(point, fun) do
    pause(point, :before)
    fun.()
  end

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

      _ ->
        value
    end
  end

  def before_call(point, fun) do
    after_call(point, :before)
    fun.()
  end

  def source(relative, current_root),
    do: Path.join(System.get_env("MF_FAULT_SOURCE_ROOT", current_root), relative)

  def record(scenario, observation),
    do: IO.puts("MEDIA_FAULT " <> JSON.encode!(%{scenario: scenario, observation: observation}))
end
