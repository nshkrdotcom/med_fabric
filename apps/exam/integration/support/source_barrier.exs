defmodule MedFabric.Exam.SourceBarrier do
  @moduledoc false
  @key {__MODULE__, :armed}

  # Test-only, separately identified executable. Never report these interleavings
  # as qualification of unchanged installed bytes. No product hook is added.
  def with_source(module, substitutions, run) do
    {^module, original, filename} = :code.get_object_code(module)
    path = module.module_info(:compile) |> Keyword.fetch!(:source) |> to_string()
    source = File.read!(path)
    modified = Enum.reduce(substitutions, source, fn {needle, replacement}, text ->
      unless length(:binary.matches(text, needle)) == 1,
        do: raise("source barrier anchor drift: #{inspect(needle)}")
      String.replace(text, needle, replacement, global: false)
    end)
    options = Code.compiler_options()
    Code.compiler_options(ignore_module_conflict: true)
    try do
      [{^module, beam}] = Code.compile_string(modified, path)
      IO.puts("FABRIC_FAULT_BUILD " <> JSON.encode!(%{
        module: inspect(module), source_sha256: sha(source),
        instrumented_source_sha256: sha(modified), instrumented_beam_sha256: sha(beam),
        classification: "instrumented-test-build", unchanged_installed_candidate: false
      }))
      run.()
    after
      disarm()
      {:module, ^module} = :code.load_binary(module, filename, original)
      Code.compiler_options(ignore_module_conflict: options.ignore_module_conflict)
    end
  end

  def arm(point, owner), do: :persistent_term.put(@key, {point, owner, self()})
  def disarm, do: :persistent_term.erase(@key)
  def pause(point, value) do
    case :persistent_term.get(@key, nil) do
      {^point, owner, controller} when owner == self() or owner == :any ->
        token = make_ref()
        send(controller, {:fabric_barrier, self(), point, token, value})
        receive do
          {:fabric_continue, ^token} -> value
          {:fabric_exit, ^token, reason} -> exit(reason)
        after
          10_000 -> exit({:unreleased_fault_barrier, point})
        end
      _ -> value
    end
  end

  def before(point, fun) do
    pause(point, :before)
    fun.()
  end
  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
