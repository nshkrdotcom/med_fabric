defmodule MedFabric.Exam.RootBudgetTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.DeviceRootLock
  @uuid "00000000-0000-0000-0000-000000000044"

  for {key, value} <- [
        disk_bytes: 0,
        disk_bytes: :unbounded,
        disk_bytes: 1.5,
        disk_entries: -1,
        disk_entries: "4000000",
        disk_entries: 1.5,
        verification_workers: 0,
        verification_workers: 2,
        verification_workers: 9,
        memory_bytes: 536_870_911,
        memory_bytes: "2147483648"
      ] do
    test "refuses #{key}=#{inspect(value)} before acquiring root ownership" do
      suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      root = Path.join(System.tmp_dir!(), "mf-budget-" <> suffix)
      on_exit(fn -> File.rm_rf!(root) end)

      opts = [
        {unquote(key), unquote(value)},
        name: nil,
        root: root,
        deployment_uuid: @uuid
      ]

      assert {:error, :invalid_root_admission_budgets} = DeviceRootLock.start_link(opts)
      refute File.exists?(root)
    end
  end
end
