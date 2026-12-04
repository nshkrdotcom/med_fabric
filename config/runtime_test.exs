# Run with plain Elixir: elixir config/runtime_test.exs
ExUnit.start()

defmodule MedFabric.RuntimeConfigTest do
  # Config.Reader evaluates deployment files against the VM's OS environment.
  # These tests exercise that boundary by changing MF_EXAM_CONFIG/MF_PREVIEW_CONFIG.
  use ExUnit.Case, async: false

  @root Path.expand("..", __DIR__)
  @env ~w(MF_EXAM_CONFIG MF_PREVIEW_CONFIG)

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    dir = Path.join(System.tmp_dir!(), "mf-runtime-" <> suffix)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    previous = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)
    credential = Path.join(dir, "preview.credential")
    File.write!(credential, "synthetic-preview-test-credential\n")
    config = Path.join(dir, "preview.json")

    File.write!(
      config,
      JSON.encode!(%{
        "port" => 4090,
        "credential_file" => credential,
        "trusted_clock" => true,
        "clock_error_ms" => 100
      })
    )

    System.put_env("MF_PREVIEW_CONFIG", config)

    on_exit(fn ->
      Enum.each(previous, fn {key, value} ->
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end)

      File.rm_rf!(dir)
    end)

    %{credential: credential, root: dir, preview: config}
  end

  test "Preview accepts its bounded loopback port and trims the credential" do
    config = read("preview")
    assert config[:mf_preview][:listen][:port] == 4090
    assert config[:mf_preview][:listen][:secret] == "synthetic-preview-test-credential"
    refute Keyword.has_key?(config, :med_ex)
  end

  test "Preview refuses empty credentials", %{credential: credential} do
    File.write!(credential, " \n\t")
    assert_raise RuntimeError, ~r/Unreadable Preview credential/, fn -> read("preview") end
  end

  test "Preview refuses out-of-range configured ports", c do
    for port <- [0, -1, 65_536] do
      update_config(c.preview, "port", port)
      assert_raise RuntimeError, ~r/Invalid Preview port/, fn -> read("preview") end
    end
  end

  test "Exam refuses an empty Preview signing credential", c do
    {config, _} = exam_config(c)
    update_config(config, "preview_url", "http://127.0.0.1:4090")

    File.write!(c.credential, String.duplicate("p", 32))

    assert %{url: "http://127.0.0.1:4090", feed_workers: 4, signal_workers: 2} =
             read("exam")[:mf_exam][:sidecar]

    update_config(config, "preview_feed_workers", 8)
    assert read("exam")[:mf_exam][:sidecar][:feed_workers] == 8
    update_config(config, "preview_feed_workers", 9)
    assert_raise RuntimeError, "Invalid Exam resource budget", fn -> read("exam") end
    update_config(config, "preview_feed_workers", 4)

    File.write!(c.credential, "\n")

    assert_raise RuntimeError, ~r/Preview credential requires at least 32 bytes/, fn ->
      read("exam")
    end
  end

  test "Exam startup configuration refusals cannot print encounter credentials or bodies", c do
    {_, path} = exam_config(c)
    sentinel = "synthetic-clinical-config-secret-c4d804e1"

    for value <- [
          [%{"exam" => sentinel, "patient_key" => sentinel}],
          [%{"exam" => sentinel, "patient_actor" => nil, "clinician_actor" => sentinel}],
          %{"patient_body" => sentinel},
          [],
          [sentinel]
        ] do
      File.write!(path, JSON.encode!(value))
      error = assert_raise RuntimeError, "Invalid encounter configuration", fn -> read("exam") end
      refute Exception.message(error) =~ sentinel
    end

    File.write!(path, "{\"patient_body\":\"#{sentinel}\"")
    error = assert_raise RuntimeError, "Invalid encounter configuration", fn -> read("exam") end
    refute Exception.message(error) =~ sentinel
  end

  test "Exam malformed deployment values report fixed categories before host startup", c do
    {config, _} = exam_config(c)
    sentinel = "synthetic-startup-credential-3742802a"

    for {key, value, message} <- [
          {"encounters_file", Path.join(c.root, sentinel), "Invalid encounter configuration"},
          {"http_port", sentinel, "Invalid Exam HTTP port"},
          {"public_origin", "http://[#{sentinel}", "Invalid Exam public origin"},
          {"preview_url", "http://[#{sentinel}", "Invalid Preview feed URL"}
        ] do
      before = File.read!(config)
      update_config(config, key, value)
      error = assert_raise RuntimeError, message, fn -> read("exam") end
      refute Exception.message(error) =~ sentinel
      File.write!(config, before)
    end

    update_config(config, "device_tls_certfile", Path.join(c.root, "certificate"))
    update_config(config, "device_tls_keyfile", Path.join(c.root, "key"))
    update_config(config, "device_bind_ip", sentinel)

    assert_raise RuntimeError, "Invalid Exam device bind address", fn -> read("exam") end
    update_config(config, "device_bind_ip", "127.0.0.1")
    update_config(config, "device_tls_port", sentinel)
    assert_raise RuntimeError, "Invalid Exam device TLS port", fn -> read("exam") end
  end

  defp exam_config(c) do
    encounters = Path.join(c.root, "encounters.json")

    File.write!(
      encounters,
      JSON.encode!([
        %{
          "exam" => "fixture",
          "patient_actor" => "patient",
          "clinician_actor" => "clinician",
          "patient_ref" => "Patient/fixture",
          "encounter_ref" => "Encounter/fixture",
          "destination" => "synthetic",
          "patient_key" => String.duplicate("p", 32),
          "clinician_key" => String.duplicate("c", 32)
        }
      ])
    )

    database = Path.join(c.root, "database.credential")
    secret = Path.join(c.root, "cookie.credential")
    File.write!(database, "postgres://synthetic:synthetic@localhost/synthetic")
    File.write!(secret, String.duplicate("s", 64))
    config = Path.join(c.root, "exam.json")

    File.write!(
      config,
      JSON.encode!(%{
        "encounters_file" => encounters,
        "artifact_dir" => c.root,
        "deployment_uuid" => "129485fb-78f2-4bb1-9731-4fa6506c570b",
        "secret_key_base_file" => secret,
        "database_url_file" => database,
        "preview_credential_file" => c.credential
      })
    )

    System.put_env("MF_EXAM_CONFIG", config)
    {config, encounters}
  end

  defp update_config(path, key, value) do
    config = path |> File.read!() |> JSON.decode!()
    File.write!(path, JSON.encode!(Map.put(config, key, value)))
  end

  defp read(app) do
    @root
    |> Path.join("apps/#{app}/config/runtime.exs")
    |> Config.Reader.read!(env: if(app == "preview", do: :prod, else: :test), target: :host)
  end
end
