defmodule MedFabric.Store.PostgresAdmissionTest do
  use ExUnit.Case, async: true
  alias MedFabric.Store.Postgres
  @policy %{commit: :local_durable, schema: "public", database: "medfabric"}

  test "all supported durable commit strengths remain eligible" do
    for mode <- ~w(local remote_write on remote_apply) do
      assert Postgres.safe_settings?(
               ["on", "on", mode, false, "off", "public", "medfabric"],
               @policy
             )
    end
  end

  test "unsafe configuration is refused rather than weakened" do
    for settings <- [
          ["off", "on", "on", false, "off", "public", "medfabric"],
          ["on", "off", "on", false, "off", "public", "medfabric"],
          ["on", "on", "off", false, "off", "public", "medfabric"],
          ["on", "on", "on", true, "off", "public", "medfabric"],
          ["on", "on", "on", false, "on", "public", "medfabric"],
          ["on", "on", "on", false, "off", "other", "medfabric"]
        ],
        do: refute(Postgres.safe_settings?(settings, @policy))
  end

  test "SQLSTATE classifier does not conflate constraints and contention" do
    assert Postgres.rollback_kind("55P03") == :contention
    assert Postgres.rollback_kind("40001") == :contention
    assert Postgres.rollback_kind("23505") == :constraint
    assert Postgres.rollback_kind("57014") == :cancelled
  end
end
