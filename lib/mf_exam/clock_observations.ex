defmodule MedFabric.Exam.ClockObservations do
  @moduledoc "Qualified synthetic acquisition anchors and transport probes pinned at review."
  alias MedEx.{ClockAlign, Serialization}

  @key {__MODULE__, :generation}

  def host_generation, do: :persistent_term.get(@key)

  def initialize_host_generation do
    case :persistent_term.get(@key, nil) do
      nil ->
        gen = Base.encode16(:crypto.strong_rand_bytes(12))
        :persistent_term.put(@key, gen)
        gen

      gen ->
        gen
    end
  end

  def wall_mapping do
    before_us = System.system_time(:microsecond)
    mono = System.monotonic_time(:microsecond)
    after_us = System.system_time(:microsecond)

    %{
      "host_monotonic_us" => to_string(mono),
      "wall_before_us" => to_string(before_us),
      "wall_after_us" => to_string(after_us),
      "host_generation" => host_generation(),
      "method" => "same_host_lab_bracket"
    }
  end

  def now, do: System.monotonic_time(:microsecond)

  def freeze(name, spec, facts) do
    frozen =
      Enum.find_value(Enum.reverse(facts), fn
        %{"type" => "clock_freeze", "body" => body} -> body
        _ -> nil
      end)

    with %{"host_generation" => generation, "host_monotonic_us" => host_now} <- frozen,
         %{"body" => a} <-
           Enum.find(facts, &(&1["type"] == "anchor" and &1["body"]["stream"] == name)),
         "fixture_acquisition_tick" <- a["method"],
         probes when probes != [] <-
           fresh_probes(facts, name, generation, host_now),
         %{domain_id: _, tick_rate: {tick, den}} <- spec.clock,
         true <- tick > 0 do
      gen = {generation, spec.boot_id}

      ps =
        probes
        |> Enum.sort_by(fn p -> {n(p["h4"]), n(p["h1"]), n(p["d2"]), n(p["d3"])} end, :desc)
        |> Enum.take(64)
        |> Enum.map(fn p ->
          %{generation: gen, h1: n(p["h1"]), h4: n(p["h4"]), d2: n(p["d2"]), d3: n(p["d3"])}
        end)

      {rn, rd} = spec.sample_rate

      anchor = %{
        generation: gen,
        sample_index: n(a["sample_index"]),
        device_us: {n(a["tick"]) * 1_000_000 * den, tick},
        period_min_us: {1_000_000 * rd, rn},
        period_max_us: {1_000_000 * rd, rn},
        error_us: n(a["error_us"])
      }

      {min_d, max_d} =
        ps
        |> Enum.flat_map(&[&1.d2, &1.d3])
        |> Enum.min_max()

      margin_us = 3_600_000_000

      policy = %{
        generation: gen,
        a_min: {999_900, 1_000_000},
        a_max: {1_000_100, 1_000_000},
        epsilon_us: 2,
        host_now_us: n(host_now),
        max_probe_age_us: 1_800_000_000,
        valid_device_us: {max(0, min_d - margin_us), max_d + margin_us},
        holdover_rate: {1, 10_000}
      }

      case ClockAlign.fit(ps, policy) do
        {:ok, est} ->
          %{
            "state" => "bounded",
            "estimate" => Serialization.to_map(est),
            "wall_mapping" => frozen,
            "anchor" => Serialization.to_map(anchor),
            "qualification" => "synthetic reference peripheral only"
          }

        {:unavailable, r} ->
          unavailable(r)
      end
    else
      _ -> unavailable(:missing_qualified_observations)
    end
  end

  defp fresh_probes(facts, name, generation, host_now) do
    for(
      %{"type" => "probe", "body" => p} <- facts,
      p["stream"] == name and p["host_generation"] == generation and
        n(p["h1"]) <= n(p["h4"]) and n(p["d2"]) <= n(p["d3"]) and
        n(p["h4"]) <= n(host_now) and n(host_now) - n(p["h4"]) <= 1_800_000_000,
      do: p
    )
  end

  def restore(%{"state" => "bounded", "estimate" => e, "anchor" => a}) do
    generation = List.to_tuple(e["generation"])

    probes =
      Enum.map(e["probes"], fn p ->
        %{generation: generation, h1: n(p["h1"]), h4: n(p["h4"]), d2: n(p["d2"]), d3: n(p["d3"])}
      end)

    p = e["policy"]

    policy = %{
      generation: generation,
      a_min: q(p["a_min"]),
      a_max: q(p["a_max"]),
      epsilon_us: q(p["epsilon_us"]),
      host_now_us: n(p["host_now_us"]),
      max_probe_age_us: n(p["max_probe_age_us"]),
      valid_device_us: pair(p["valid_device_us"]),
      holdover_rate: q(p["holdover_rate"])
    }

    anchor = %{
      generation: generation,
      sample_index: n(a["sample_index"]),
      device_us: q(a["device_us"]),
      period_min_us: q(a["period_min_us"]),
      period_max_us: q(a["period_max_us"]),
      error_us: q(a["error_us"])
    }

    with {:ok, estimate} <- ClockAlign.fit(probes, policy),
         true <- Serialization.to_map(estimate) == e,
         true <- Serialization.to_map(anchor) == a,
         {:ok, _} <- ClockAlign.interval(estimate, anchor, anchor.sample_index),
         do: {:ok, %{fit: estimate, anchor: anchor}},
         else: (_ -> {:unavailable, :invalid_frozen_clock})
  rescue
    _ -> {:unavailable, :invalid_frozen_clock}
  end

  def restore(_), do: {:unavailable, :clock_unavailable}

  def interval(%{fit: estimate, anchor: anchor}, index),
    do: ClockAlign.interval(estimate, anchor, index)

  def interval(%{"state" => "bounded"} = clock, index) do
    with {:ok, prepared} <- restore(clock), do: interval(prepared, index)
  end

  def interval(_, _), do: {:unavailable, :clock_unavailable}
  defp pair([a, b]), do: {n(a), n(b)}
  defp q([a, b]), do: {n(a), n(b)}
  defp q(s), do: n(s)
  defp n(s), do: String.to_integer(s)
  defp unavailable(reason), do: %{"state" => "unavailable", "reason" => to_string(reason)}
end
