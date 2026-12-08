defmodule MedFabric.Handheld.Diagnostics do
  @moduledoc false
  require Logger

  defmodule PermanentError do
    defexception [:message]
  end

  def exit_status({:shutdown, {:handheld_failure, PermanentError}}), do: 78
  def exit_status(%{"status" => "complete"}), do: 0
  def exit_status(%{"status" => "interrupted", "failure_class" => "permanent"}), do: 78
  def exit_status(_), do: 1

  defp permanent?({:error, {phase, _}}) when phase in ~w(verification_blocked integrity_blocked),
    do: true

  defp permanent?({:error, reason})
       when reason in [
              :final_inventory_missing,
              :final_inventory_conflict,
              :invalid_final_inventory,
              :invalid_admission_phase,
              :phase_regression,
              :permanent_source_refusal
            ],
       do: true

  defp permanent?(_), do: false

  # Only local codes and exception classes are diagnostic data. Replies, call
  # arguments, credentials, source bytes and exception messages are not.
  def reason(value), do: value |> safe_reason(8) |> inspect(limit: 16, printable_limit: 128)

  def shutdown_reason({:shutdown, {:handheld_failure, cause}}),
    do: {:shutdown, {:handheld_failure, safe_reason(cause, 8)}}

  def shutdown_reason(cause), do: {:shutdown, {:handheld_failure, safe_reason(cause, 8)}}

  def format_status(status) do
    Map.new(status, fn
      {:reason, value} -> {:reason, status_reason(value)}
      {:log, _} -> {:log, []}
      {key, _} -> {key, :redacted}
    end)
  end

  # A callback failure remains an error exit, with terminate/2 still responsible
  # for quiescence. A quiet shutdown avoids proc_lib reprinting raw arguments
  # and queued messages after the sanitized diagnostic below.
  def protect(stage, state, callback) do
    callback.()
  rescue
    error -> stop(stage, error, __STACKTRACE__, state)
  catch
    kind, cause -> stop(stage, {kind, cause}, __STACKTRACE__, state)
  end

  defp stop(stage, cause, stacktrace, state) do
    warning(stage, cause, stacktrace)
    {:stop, shutdown_reason(cause), state}
  end

  defp status_reason({cause, stacktrace}) when is_list(stacktrace),
    do: %{code: safe_reason(cause, 8), at: Enum.take(stacktrace, 8) |> Enum.map(&location/1)}

  defp status_reason(cause), do: safe_reason(cause, 8)

  defp safe_reason(_, 0), do: :details_redacted
  defp safe_reason({:error, value}, depth), do: safe_reason(value, depth - 1)

  defp safe_reason(%{__exception__: true, __struct__: module, reason: value}, depth)
       when is_atom(module),
       do: {module, safe_reason(value, depth - 1)}

  defp safe_reason(%{__exception__: true, __struct__: module}, _) when is_atom(module),
    do: module

  defp safe_reason(value, _) when is_atom(value), do: value

  defp safe_reason({phase, _}, _) when phase in ~w(verification_blocked integrity_blocked),
    do: phase

  defp safe_reason({%{__exception__: true} = exception, trace}, depth) when is_list(trace),
    do: safe_reason(exception, depth - 1)

  defp safe_reason({cause, {module, function, args}}, depth)
       when is_atom(module) and is_atom(function) and is_list(args),
       do: safe_reason(cause, depth - 1)

  defp safe_reason({code, detail}, depth) when is_atom(code),
    do: {code, safe_reason(detail, depth - 1)}

  defp safe_reason(_, _), do: :details_redacted

  def warning(stage, failure, stacktrace \\ []) do
    locations = stacktrace |> Enum.take(8) |> Enum.map_join(" <- ", &location/1)
    suffix = if locations == "", do: "", else: " at=" <> locations
    Logger.warning("handheld_failure stage=#{stage} reason=#{reason(failure)}#{suffix}")
  end

  defp location({module, function, args, info}) when is_list(args),
    do: location({module, function, length(args), info})

  defp location({module, function, arity, info})
       when is_atom(module) and is_atom(function) and is_integer(arity) and is_list(info) do
    mfa = Exception.format_mfa(module, function, arity)

    case List.keyfind(info, :line, 0) do
      {:line, line} when is_integer(line) -> "#{mfa}:#{line}"
      _ -> mfa
    end
  end

  defp location(_), do: "redacted"

  def outcome({:ok, digest}) when is_binary(digest),
    do: %{"status" => "complete", "manifest_digest" => digest}

  def outcome(failure) do
    %{
      "status" => "interrupted",
      "manifest_digest" => nil,
      "failure" => reason(failure),
      "failure_class" => if(permanent?(failure), do: "permanent", else: "retryable")
    }
  end
end
