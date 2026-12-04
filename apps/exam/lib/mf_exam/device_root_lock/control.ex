defmodule MedFabric.Exam.DeviceRootLock.Control do
  @moduledoc "Pure bounded control policy preserving ordinary/urgent overlap and total headroom."
  alias MedFabric.Store.AcquisitionSessions

  def valid_request?(ids, class) do
    class in [:ordinary, :urgent] and is_list(ids) and length(ids) <= 64 and
      Enum.all?(ids, &AcquisitionSessions.identifier?/1)
  end

  def capacity?(state, class, ids) do
    ordinary = Enum.count(state.permits, fn {_, permit} -> permit.class == :ordinary end)
    requested = MapSet.new(ids)

    map_size(state.permits) < 3 and (class == :urgent or ordinary < 2) and
      Enum.all?(state.permits, fn {_, permit} ->
        permit.class != class or MapSet.disjoint?(permit.ids, requested)
      end)
  end

  def release(permits, token, owner) do
    case permits[token] do
      %{owner: ^owner, ref: ref, poisoned: false} ->
        {:ok, ref, Map.delete(permits, token)}

      _ ->
        {:error, :checkout_cleanup_unknown}
    end
  end

  def owner_down(permits, ref) do
    Map.new(permits, fn {key, permit} ->
      {key, if(permit.ref == ref, do: %{permit | poisoned: true}, else: permit)}
    end)
  end
end
