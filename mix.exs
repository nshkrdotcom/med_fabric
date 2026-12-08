defmodule MfExam.MixProject do
  use Mix.Project

  def project do
    [
      app: :mf_exam,
      version: "0.6.1",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      erlc_paths: erlc_paths(Mix.env()),
      erlc_options: erlc_options(Mix.env()),
      test_paths: ["test"],
      test_ignore_filters: [
        "test/support/core_domain/measurement_fixture.exs",
        "test/support/apps_exam/integration_fixtures.exs",
        "test/support/apps_exam/source_barrier.exs",
        "test/test_helper.exs",
        "test/support/weld_helpers/apps_exam_test_helper.exs",
        "test/support/weld_helpers/core_domain_test_helper.exs",
        "test/support/weld_helpers/core_interop_test_helper.exs",
        "test/support/weld_helpers/core_store_test_helper.exs"
      ],
      build_path: "_build",
      deps: deps(),
      description: "Connected remote clinical examination server built on MedEx",
      package: package(),
      docs: docs()
    ]
  end

  def application, do: [mod: {MfExam.Application, []}, extra_applications: [:logger]]
  def elixirc_paths(:test), do: ["lib", "test/support"]
  def elixirc_paths(_), do: ["lib"]
  def erlc_paths(:test), do: []
  def erlc_paths(_), do: []

  defp erlc_options(env) do
    paths = if env == :test, do: [], else: []
    Enum.map(paths, &{:i, &1 |> Path.expand(__DIR__) |> String.to_charlist()})
  end

  defp deps,
    do: [
      {:bandit, "~> 1.15"},
      {:credo, "~> 1.7.19", [only: [:dev, :test], runtime: false]},
      {:db_connection, "~> 2.10.3"},
      {:decimal, "~> 3.2.0"},
      {:dialyxir, "~> 1.4.9", [only: [:dev, :test], runtime: false]},
      {:ex_doc, "~> 0.40.5", [only: [:dev], runtime: false]},
      {:finch, "~> 0.25.0"},
      {:jason, "~> 1.4.5"},
      {:med_ex, "~> 0.7.1"},
      {:phoenix, "~> 1.8.17"},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_view, "~> 1.2.15"},
      {:postgrex, "~> 0.23.0"},
      {:req, "~> 0.7.5"},
      {:websock_adapter, "~> 0.7.2"}
    ]

  defp package do
    [
      name: "mf_exam",
      licenses: ["MIT"],
      links: %{"Source" => "https://github.com/nshkrdotcom/med_fabric"},
      files: [
        ".formatter.exs",
        "README.md",
        "apps/exam/CHANGELOG.md",
        "apps/exam/LICENSE",
        "apps/exam/assets/exam.svg",
        "apps/exam/guides/architecture.md",
        "apps/exam/guides/browser_to_record.md",
        "apps/exam/guides/getting_started.md",
        "apps/exam/guides/handheld_integration.md",
        "config/config.exs",
        "config/dev.exs",
        "config/prod.exs",
        "config/runtime.exs",
        "config/runtime_sources/apps_exam/config.exs",
        "config/runtime_sources/apps_exam/runtime.exs",
        "config/runtime_sources/apps_exam/test.exs",
        "config/sources/apps_exam/config.exs",
        "config/sources/apps_exam/runtime.exs",
        "config/sources/apps_exam/test.exs",
        "config/test.exs",
        "guides/clinical_core.md",
        "guides/failure_matrix.md",
        "guides/operations_and_telemetry.md",
        "guides/resource_qualification.md",
        "guides/security_and_clinical_boundary.md",
        "lib/mf_domain.ex",
        "lib/mf_domain/device_measurement.ex",
        "lib/mf_domain/evidence.ex",
        "lib/mf_domain/native_value.ex",
        "lib/mf_domain/review.ex",
        "lib/mf_exam.ex",
        "lib/mf_exam/acquisition_expiry.ex",
        "lib/mf_exam/acquisition_finalizer.ex",
        "lib/mf_exam/acquisition_ingress.ex",
        "lib/mf_exam/acquisition_manifest.ex",
        "lib/mf_exam/acquisition_recovery.ex",
        "lib/mf_exam/acquisition_reviews.ex",
        "lib/mf_exam/acquisition_wire.ex",
        "lib/mf_exam/acquisition_workflow.ex",
        "lib/mf_exam/application.ex",
        "lib/mf_exam/chunk_reclamation.ex",
        "lib/mf_exam/chunk_reclamation_worker.ex",
        "lib/mf_exam/clock_observations.ex",
        "lib/mf_exam/context.ex",
        "lib/mf_exam/delivery_worker.ex",
        "lib/mf_exam/destination_audit.ex",
        "lib/mf_exam/device_root_lock.ex",
        "lib/mf_exam/device_root_lock/filesystem.ex",
        "lib/mf_exam/device_root_lock/gate.ex",
        "lib/mf_exam/device_root_lock/ledger.ex",
        "lib/mf_exam/exam_application.ex",
        "lib/mf_exam/ice.ex",
        "lib/mf_exam/log_privacy.ex",
        "lib/mf_exam/persisted_frame.ex",
        "lib/mf_exam/preview_gateway.ex",
        "lib/mf_exam_web/acquisition_socket.ex",
        "lib/mf_exam_web/browser_stream_socket.ex",
        "lib/mf_exam_web/device_action.ex",
        "lib/mf_exam_web/device_live.ex",
        "lib/mf_exam_web/device_segment.ex",
        "lib/mf_exam_web/device_socket.ex",
        "lib/mf_exam_web/endpoint.ex",
        "lib/mf_exam_web/error_html.ex",
        "lib/mf_exam_web/exam_live.ex",
        "lib/mf_exam_web/layout.ex",
        "lib/mf_exam_web/proxy_identity.ex",
        "lib/mf_exam_web/router.ex",
        "lib/mf_exam_web/talkback_channel.ex",
        "lib/mf_exam_web/user_socket.ex",
        "lib/mf_interop.ex",
        "lib/mf_interop/fhir_client.ex",
        "lib/mf_interop/json.ex",
        "lib/mf_interop/observation.ex",
        "lib/mf_store.ex",
        "lib/mf_store/acquisition_sessions.ex",
        "lib/mf_store/acquisition_sessions/attempts.ex",
        "lib/mf_store/acquisition_sessions/authority.ex",
        "lib/mf_store/acquisition_sessions/effects.ex",
        "lib/mf_store/acquisition_sessions/policy.ex",
        "lib/mf_store/acquisition_sessions/settlement.ex",
        "lib/mf_store/control_retry.ex",
        "lib/mf_store/deliveries.ex",
        "lib/mf_store/device_commands.ex",
        "lib/mf_store/device_sessions.ex",
        "lib/mf_store/encounters.ex",
        "lib/mf_store/json.ex",
        "lib/mf_store/measurement_events.ex",
        "lib/mf_store/postgres.ex",
        "lib/mf_store/records.ex",
        "lib/mf_store/recovery.ex",
        "lib/mf_store/recovery/inventory.ex",
        "mix.exs",
        "priv/sql/001_schema_v3.sql",
        "priv/static/acquisition.js",
        "priv/static/acquisition_worklet.js",
        "priv/static/exam.js",
        "priv/weld/config/runtime_sources/apps_exam/config.exs",
        "priv/weld/config/runtime_sources/apps_exam/runtime.exs",
        "priv/weld/config/runtime_sources/apps_exam/test.exs"
      ]
    ]
  end

  defp docs,
    do:
      Keyword.put(
        [
          groups_for_extras: [
            {"Overview", ["README.md"]},
            {"Guides",
             [
               "apps/exam/guides/getting_started.md",
               "apps/exam/guides/browser_to_record.md",
               "apps/exam/guides/handheld_integration.md",
               "apps/exam/guides/architecture.md",
               "guides/failure_matrix.md",
               "guides/operations_and_telemetry.md",
               "guides/security_and_clinical_boundary.md",
               "guides/clinical_core.md",
               "guides/resource_qualification.md"
             ]},
            {"Release", ["apps/exam/CHANGELOG.md", "apps/exam/LICENSE"]}
          ],
          assets: %{"apps/exam/assets" => "assets"},
          source_ref: "mf_exam-v0.6.1",
          source_url: "https://github.com/nshkrdotcom/med_fabric",
          logo: "apps/exam/assets/exam.svg",
          main: "readme",
          extras: [
            {"README.md", [title: "Overview"]},
            {"apps/exam/CHANGELOG.md", [title: "Changelog"]},
            {"apps/exam/LICENSE", [title: "License"]},
            {"apps/exam/guides/architecture.md", [title: "Architecture"]},
            {"apps/exam/guides/browser_to_record.md", [title: "Browser to Record"]},
            {"apps/exam/guides/getting_started.md", [title: "Getting Started"]},
            {"apps/exam/guides/handheld_integration.md", [title: "Handheld Integration"]},
            {"guides/clinical_core.md", [title: "Private Clinical Core"]},
            {"guides/failure_matrix.md", [title: "Failure Matrix"]},
            {"guides/operations_and_telemetry.md", [title: "Operations and Telemetry"]},
            {"guides/resource_qualification.md", [title: "Resource and Deadline Qualification"]},
            {"guides/security_and_clinical_boundary.md",
             [title: "Security and Clinical Boundary"]}
          ]
        ],
        :before_closing_body_tag,
        fn
          :html ->
            "<script src=\"https://cdn.jsdelivr.net/npm/mermaid@11.12.2/dist/mermaid.min.js\"></script>\n<script>\nwindow.addEventListener(\"exdoc:loaded\", () => {\nconst codeBlocks = document.querySelectorAll(\"pre code.mermaid\");\nif (!codeBlocks.length || !window.mermaid) return;\nmermaid.initialize({\nstartOnLoad: false,\nsecurityLevel: \"strict\",\ntheme: document.body.classList.contains(\"dark\") ? \"dark\" : \"default\"\n});\nconst nodes = Array.from(codeBlocks, code => {\nconst diagram = document.createElement(\"div\");\ndiagram.className = \"mermaid\";\ndiagram.textContent = code.textContent;\ncode.parentElement.replaceWith(diagram);\nreturn diagram;\n});\nmermaid.run({nodes});\n});\n</script>\n"

          _ ->
            ""
        end
      )
end
