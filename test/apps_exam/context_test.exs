defmodule MedFabric.Exam.ContextTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.Context
  alias MedFabric.Store.Postgres

  test "explicit runtime handles have independent lanes" do
    ordinary = %Postgres{pool: :ordinary_pool, lane: :ordinary}
    urgent = %Postgres{pool: :urgent_pool, lane: :urgent}
    effects = %Postgres{pool: :effects_pool, lane: :effects}
    context = %{db: ordinary, urgent_db: urgent, effect_db: effects}
    assert Context.reads(context) == ordinary
    assert Context.urgent(context) == urgent
    assert Context.effects(context) == effects
    assert_raise FunctionClauseError, fn -> Enum.each([%{db: ordinary}], &Context.effects/1) end
  end
end
