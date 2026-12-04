defmodule MedFabric.Exam.ContextTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.Context
  alias MedFabric.Store.Postgres

  test "managed observational reads use a distinct explicit effect pool" do
    control = %Postgres{pool: :control_pool, lane: :control}
    effect = %Postgres{pool: :effect_pool, lane: :effect}
    assert Context.effects(%{db: control, effect_db: effect}) == effect

    assert Context.reads(%{db: control, effect_db: effect}) ==
             %Postgres{pool: :effect_pool, lane: :read, admission: nil}

    for wrong <- [
          nil,
          control,
          %{effect | pool: :control_pool},
          %{effect | lane: :read},
          %{effect | admission: {fn _, _ -> :ok end, fn _ -> :ok end}}
        ] do
      assert_raise ArgumentError, fn -> Context.reads(%{db: control, effect_db: wrong}) end
    end
  end

  test "explicitly unmanaged fixtures remain unmanaged" do
    assert Context.reads(%{db: :raw_pool, effect_db: nil}) == :raw_pool
  end
end
