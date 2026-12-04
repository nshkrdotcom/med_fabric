defmodule MedFabric.Exam.DeviceRootLock.Gate do
  @moduledoc "Pure stream ownership, retirement, poison and single-use effect transitions."

  def new(owner, ref),
    do: %{owner: owner, ref: ref, poisoned: false, retiring: false, last_effect_sequence: 0}

  def acquire(nil, _owner), do: :new
  def acquire(%{owner: owner, poisoned: false}, owner), do: :owned
  def acquire(%{poisoned: true}, _owner), do: {:error, :prior_effect_quiescence_required}
  def acquire(_, _owner), do: {:error, :effect_in_flight}

  def begin_open(gate, opening, incoming), do: begin_open(gate, opening, incoming, true)

  def begin_open(_gate, opening, _incoming, _alive) when not is_nil(opening),
    do: {:error, :stream_open_busy}

  def begin_open(nil, nil, _incoming, _alive), do: {:ok, nil}

  def begin_open(gate, nil, _incoming, false), do: {:ok, poison(gate)}

  def begin_open(%{owner: owner} = gate, nil, %{owner: owner} = incoming, true) do
    cond do
      Map.get(gate, :connection) == incoming.connection -> {:error, :same_incarnation}
      Map.get(gate, :generation, 0) > incoming.generation -> {:error, :stale_binding}
      true -> {:ok, Map.put(gate, :retiring, true)}
    end
  end

  def begin_open(_, _, _, _), do: {:error, :prior_owner_alive}

  def recovered_owner(gate, owner, ref),
    do: gate |> Map.merge(%{owner: owner, ref: ref}) |> poison()

  def poison(gate), do: gate |> Map.put(:poisoned, true) |> Map.put(:retiring, true)

  def admit(%{owner: owner, poisoned: false} = gate, opening, authorization, owner, now) do
    permitted_open =
      authorization.operation == :open and
        (is_nil(authorization.connection) or
           match?(%{connection: connection} when connection == authorization.connection, opening))

    cond do
      authorization.owner != owner ->
        {:error, :effect_owner_required}

      not permitted_open and not is_nil(authorization.connection) and
          Map.get(gate, :connection) != authorization.connection ->
        {:error, :stale_connection}

      not permitted_open and not is_nil(authorization.connection) and
          Map.get(gate, :generation) != authorization.generation ->
        {:error, :stale_binding}

      permitted_open and not is_nil(authorization.connection) and
          opening.generation != authorization.generation ->
        {:error, :stale_binding}

      authorization.admit_by <= now ->
        {:error, :admission_expired}

      not is_reference(authorization.token) or
          authorization.sequence <= gate.last_effect_sequence ->
        {:error, :authorization_consumed}

      Map.get(gate, :retiring, false) and not permitted_open ->
        {:error, :owner_retiring}

      true ->
        {:ok, Map.put(gate, :last_effect_sequence, authorization.sequence)}
    end
  end

  def admit(_, _, _, _, _), do: {:error, :gate_owner_required}
end
