Code.require_file("support/fixtures.exs", __DIR__)
Code.require_file("support/manifest_body_candidate.exs", __DIR__)

defmodule MedFabric.Exam.PlaybackBudgetTest do
  use ExUnit.Case, async: false
  alias MedFabric.Exam.{AcquisitionIngress, AcquisitionManifest, AcquisitionWorkflow, Context,
    DeviceRootLock, IntegrationFixtures, ManifestBodyCandidate}
  alias MedFabric.Store.{AcquisitionSessions, DeviceSessions, Encounters, Postgres, Records}
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "candidate SQL cap refuses before returning body and accepts its exact text length", %{tmp_dir: root} do
    {c, bind, digest, manifest} = recorded(root)
    [[size, compressed]] = AcquisitionSessions.rows(Context.reads(c),
      "SELECT octet_length(body::text),pg_column_size(body) FROM acquisition_manifests WHERE acquisition_id=$1", [bind.id])
    assert is_integer(compressed)
    ManifestBodyCandidate.with_query(fn ->
      args = [Context.reads(c), "encounter", bind.id, "clinician", digest]
      assert {:error, :unverified_manifest} = apply(AcquisitionSessions, :manifest, args ++ [size - 1])
      assert {:ok, ^manifest} = apply(AcquisitionSessions, :manifest, args ++ [size])
      assert {:ok, bytes} = AcquisitionManifest.read_manifest(c, bind.id, digest)
      assert MedEx.CanonicalJSON.encode(manifest) == bytes
      assert {:error, _} = apply(AcquisitionSessions, :manifest,
        [Context.reads(c), "encounter", bind.id, "patient", digest, size])
      for invalid <- [nil, 0, -1, "134217728"] do
        assert {:error, :unverified_manifest} = apply(AcquisitionSessions, :manifest, args ++ [invalid])
      end
    end)
    IO.puts("MANIFEST_WIDTH " <> JSON.encode!(%{canonical: byte_size(MedEx.CanonicalJSON.encode(manifest)),
      pg_text: size, stored: compressed, fixture: "real_recorded_v3"}))
  end

  test "the callback owns the slot through local handoff and a third reader is refused", %{tmp_dir: root} do
    {c, bind, digest, manifest} = recorded(root)
    [segment] = manifest["streams"]["audio"]["index"]["segments"]
    parent = self()
    make_reader = fn -> Task.async(fn ->
      read(c, bind.id, digest, segment, fn spec, seg, raw ->
        send(parent, {:response_ready, self(), raw})
        receive do :handoff -> {spec, seg, raw} end
      end)
    end) end
    first = make_reader.()
    assert_receive {:response_ready, first_pid, raw}
    second = make_reader.()
    assert_receive {:response_ready, second_pid, ^raw}
    assert map_size(:sys.get_state(c.root_owner).playbacks) == 2
    assert {:error, :playback_busy} = read(c, bind.id, digest, segment, fn _, _, _ -> flunk("unadmitted read") end)
    assert {:ok, urgent} = DeviceRootLock.acquire_control(c.root_owner, [bind.id], :urgent)
    assert :ok = DeviceRootLock.return_control(c.root_owner, urgent)
    send(first_pid, :handoff)
    send(second_pid, :handoff)
    assert {:ok, {_, _, ^raw}} = Task.await(first)
    assert {:ok, {_, _, ^raw}} = Task.await(second)
    assert :sys.get_state(c.root_owner).playbacks == %{}
  end

  test "callback failure closes the file work and returns only its own reservation", %{tmp_dir: root} do
    {c, bind, digest, manifest} = recorded(root)
    [segment] = manifest["streams"]["audio"]["index"]["segments"]
    assert_raise RuntimeError, "response failure", fn ->
      read(c, bind.id, digest, segment, fn _, _, _ -> raise "response failure" end)
    end
    assert :sys.get_state(c.root_owner).playbacks == %{}
    refute :sys.get_state(c.root_owner).unsafe_consumer
  end

  test "read models and default membership work with all control permits occupied and no lab config", %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {_bind, _, _, _} = IntegrationFixtures.browser(c)
    permits = for {id, class} <- [{"a", :ordinary}, {"b", :ordinary}, {"a", :urgent}] do
      {:ok, token} = DeviceRootLock.acquire_control(c.root_owner, [id], class)
      token
    end
    before = :sys.get_state(c.root_owner).permits
    reads = Context.reads(c)
    assert Records.member?(reads, "encounter", "clinician", :clinician)
    assert {:ok, _} = Records.list(reads, "encounter", "clinician")
    assert is_list(DeviceSessions.list(reads))
    assert {:ok, remaining} = Encounters.authority_remaining(reads, "patient_session",
      "encounter", "patient", :patient)
    assert remaining > 0
    assert :sys.get_state(c.root_owner).permits == before
    old_lab = Application.get_env(:mf_exam, :lab)
    Application.delete_env(:mf_exam, :lab)
    true = Process.register(Postgres.pool(c.effect_db), MedFabric.Exam.EffectDatabase)
    try do
      assert MedFabric.Exam.member?("encounter", "clinician", :clinician)
      refute MedFabric.Exam.member?("encounter", "patient", :clinician)
    after
      Process.unregister(MedFabric.Exam.EffectDatabase)
      if old_lab, do: Application.put_env(:mf_exam, :lab, old_lab)
      for token <- permits, do: DeviceRootLock.return_control(c.root_owner, token)
    end
  end

  defp recorded(root) do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    {:ok, ingress, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(ingress, {:frame, IntegrationFixtures.frame()})
    {:ok, _} = AcquisitionIngress.call(ingress, {:finish, "1", "2", nil})
    {:ok, digest} = IntegrationFixtures.finalize(c, bind)
    {:ok, manifest} = AcquisitionManifest.promoted(c, "encounter", bind.id, "clinician", digest)
    {c, bind, digest, manifest}
  end

  defp read(c, id, digest, segment, callback),
    do: AcquisitionWorkflow.with_segment(c, "encounter", id, "clinician", digest,
      "audio", segment["first_sample"], segment["sha256"], callback)
end
