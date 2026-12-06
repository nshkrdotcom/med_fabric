defmodule MedFabric.Store.ControlRetry do
  @moduledoc "One phase retry after a known lock-timeout rollback, within its original budget."

  @doc "The callback has completed transaction cleanup before returning a retryable result."
  def run(phase, deadline, fun)
      when is_atom(phase) and is_integer(deadline) and is_function(fun, 0) do
    attempt(phase, deadline, fun, 0)
  end

  defp attempt(phase, deadline, fun, count) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, {:control_deadline, phase}}
    else
      result = fun.()

      if retry?(result, count, System.monotonic_time(:millisecond), deadline),
        do: attempt(phase, deadline, fun, count + 1),
        else: finish(result, phase, deadline)
    end
  end

  @doc "Only SQLSTATE 55P03 after conclusive rollback is retryable."
  def retry?({:error, {:rollback, :contention, code}}, 0, now, deadline)
      when code in ["55P03", "40001", "40P01"], do: now < deadline

  def retry?({:error, {:not_submitted, _}}, 0, now, deadline), do: now < deadline

  def retry?(_, _, _, _), do: false

  defp finish({:ok, _} = result, phase, deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: result,
      else: {:error, {:control_deadline, phase}}
  end

  defp finish(result, _phase, _deadline), do: result
end
