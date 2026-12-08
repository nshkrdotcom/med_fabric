defmodule MedFabric.Exam.DeviceRootLock.Ledger do
  @moduledoc """
  Pure root capacity and reservation policy; bytes and entries include retained evidence.
  """
  alias MedFabric.Store.AcquisitionSessions

  def measurement(token, epoch, measured_token, measured_epoch) do
    cond do
      token != measured_token -> {:error, :root_ownership_lost}
      epoch != measured_epoch -> {:error, :resource_measurement_changed}
      true -> :ok
    end
  end

  def remeasure?({:error, :resource_measurement_changed}, retries), do: retries > 0
  def remeasure?(_, _), do: false

  def maintenance_eligible?(s, now) do
    due = is_nil(s.last_maintenance) or now - s.last_maintenance >= 30_000

    due and s.reconciled and is_nil(s.maintenance) and not s.unsafe_consumer and
      Enum.all?(
        [
          s.sessions,
          s.consumers,
          Map.get(s, :scopes, %{}),
          s.gates,
          s.openings,
          s.resources,
          s.playbacks,
          s.jobs
        ],
        &(map_size(&1) == 0)
      )
  end

  def source_eligible?(s, id, owner) do
    is_nil(s.maintenance) and AcquisitionSessions.identifier?(id) and is_pid(owner) and
      (Map.has_key?(s.sessions, id) or (map_size(s.sessions) == 0 and map_size(s.jobs) < 2))
  end

  def source_quiescent?(s, id),
    do:
      not match?(%{confirmed: false}, s.sessions[id]) and
        not Enum.any?(s.resources, fn {_, r} -> r.id == id and r.active end)

  def reservation(s, owner, r) do
    with :ok <- measurement(s.token, s.allocation_epoch, r.token, r.epoch) do
      if is_nil(s.maintenance) and reserve_eligible?(s, owner, r) and reserve_disk_fits?(s, r),
        do: reservation_capacity(s, r.purpose),
        else: {:error, :root_resource_capacity}
    end
  end

  defp reservation_capacity(s, purpose) do
    cond do
      memory_fits?(s, :capture, map_size(s.playbacks)) -> :ok
      purpose != :capture and memory_fits?(s, :capture, 0) -> {:error, :verification_busy}
      true -> {:error, :root_resource_capacity}
    end
  end

  def verification(s, id, token, epoch, bytes, entries, prior_owner_alive) do
    with :ok <- measurement(s.token, s.allocation_epoch, token, epoch),
         do: verification_capacity(s, id, bytes, entries, prior_owner_alive)
  end

  defp verification_capacity(s, id, bytes, entries, prior_owner_alive) do
    reserved = Map.has_key?(s.jobs, id)
    eligible = verification_available?(s, reserved)
    fits = verification_fits?(s, bytes, entries, map_size(s.playbacks))

    cond do
      eligible and fits -> :ok
      eligible and verification_fits?(s, bytes, entries, 0) -> {:error, :verification_busy}
      reserved and not prior_owner_alive -> {:error, :verification_cleanup_unknown}
      not fits -> {:error, :verification_resource_capacity}
      true -> {:error, :verification_busy}
    end
  end

  defp verification_available?(_s, true), do: false

  defp verification_available?(s, false),
    do: is_nil(s.maintenance) and map_size(s.jobs) < verification_limit(s)

  def reserve_eligible?(s, owner, r) do
    reserve_request_valid?(s, r) and reserve_capacity_open?(s, r) and
      settlement_owner?(s, owner, r.id, r.purpose)
  end

  defp reserve_request_valid?(s, r) do
    r.token == s.token and r.epoch == s.allocation_epoch and
      AcquisitionSessions.identifier?(r.id) and AcquisitionSessions.identifier?(r.fence) and
      is_integer(r.bytes) and r.bytes > 0 and is_integer(r.entries) and r.entries > 0
  end

  defp reserve_capacity_open?(s, r) do
    active = Enum.filter(s.resources, fn {_, res} -> res.active end)

    length(active) < 2 and Enum.all?(active, fn {_, res} -> res.id == r.id end) and
      not Map.has_key?(s.resources, r.fence)
  end

  def reserve_disk_fits?(s, r) do
    {retained_bytes, retained_entries} =
      Enum.reduce(s.resources, {0, 0}, fn {_, res}, {b, e} ->
        {b + res.bytes, e + res.entries}
      end)

    r.disk_bytes + retained_bytes + r.bytes + map_size(s.jobs) * 201_326_592 <= s.quotas.bytes and
      r.disk_entries + retained_entries + r.entries + map_size(s.jobs) * 8 <= s.quotas.entries
  end

  defp settlement_owner?(_, _, _, :capture), do: true

  defp settlement_owner?(s, owner, id, {:settlement, name}) do
    match?(%{owner: ^owner}, s.jobs[id]) and
      match?(%{owner: ^owner, poisoned: false}, s.gates[{id, name}])
  end

  defp settlement_owner?(_, _, _, _), do: false

  def verification_limit(s) do
    capturing =
      map_size(s.sessions) > 0 or Enum.any?(s.resources, fn {_, resource} -> resource.active end)

    if capturing, do: 1, else: s.quotas.workers
  end

  def verification_fits?(s, disk_bytes, disk_entries, playbacks) do
    reserved_bytes = Enum.reduce(s.resources, 0, fn {_, r}, n -> n + r.bytes end)
    reserved_entries = Enum.reduce(s.resources, 0, fn {_, r}, n -> n + r.entries end)

    disk_bytes + reserved_bytes + (map_size(s.jobs) + 1) * 201_326_592 <= s.quotas.bytes and
      disk_entries + reserved_entries + (map_size(s.jobs) + 1) * 8 <= s.quotas.entries and
      memory_fits?(s, :verification, playbacks)
  end

  def memory_fits?(s, kind, playbacks) do
    active = Enum.count(s.resources, fn {_, r} -> r.active end)
    charged = if kind == :capture, do: active, else: map_size(s.resources)
    capturing = map_size(s.sessions) > 0 or active > 0
    headroom = if kind == :playback and capturing and map_size(s.jobs) == 0, do: 1, else: 0

    (charged + map_size(s.jobs) + playbacks + 1 + headroom) * 536_870_912 <=
      s.quotas.memory_bytes
  end

  def quotas(opts) do
    quotas = %{
      bytes: Keyword.get(opts, :disk_bytes, 17_179_869_184),
      entries: Keyword.get(opts, :disk_entries, 4_000_000),
      workers: Keyword.get(opts, :verification_workers, 1),
      memory_bytes: Keyword.get(opts, :memory_bytes, 2_147_483_648)
    }

    if is_integer(quotas.bytes) and quotas.bytes > 0 and is_integer(quotas.entries) and
         quotas.entries > 0 and quotas.workers == 1 and is_integer(quotas.memory_bytes) and
         quotas.memory_bytes >= 536_870_912,
       do: {:ok, quotas},
       else: {:error, :invalid_root_admission_budgets}
  end
end
