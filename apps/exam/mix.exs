sources_path = Path.expand("../../config/sources.exs", __DIR__)
if File.regular?(sources_path), do: Code.require_file(sources_path)

defmodule MedFabric.Exam.MixProject do
  use Mix.Project

  @version Path.join(__DIR__, "VERSION") |> File.read!() |> String.trim()
  @source_url "https://github.com/nshkrdotcom/med_fabric"

  def project do
    {deps, paths} =
      if Code.ensure_loaded?(MedFabric.BuildSources) do
        MedFabric.BuildSources.resolve(
          deps(),
          __DIR__,
          Path.expand("../..", __DIR__)
        )
      else
        {deps(), []}
      end

    [
      app: :mf_exam,
      version: @version,
      elixir: "~> 1.20",
      name: "Med Fabric Exam",
      description: "Connected remote clinical examination server built on MedEx",
      source_url: @source_url,
      homepage_url: @source_url,
      dialyzer: [plt_add_apps: [:mix]],
      test_ignore_filters: [
        "test/test_helper.exs",
        ~r{^test/support/},
        ~r{^integration/support/}
      ],
      aliases: [
        quality: [
          "format --check-formatted",
          "compile --warnings-as-errors",
          "cmd env MIX_ENV=test mix test --warnings-as-errors",
          "credo --strict",
          "dialyzer",
          "docs --warnings-as-errors"
        ]
      ],
      deps: deps,
      docs: docs()
    ] ++ paths
  end

  def application do
    [mod: {MedFabric.Exam.Application, []}]
  end

  defp deps do
    med_ex_dep =
      if Code.ensure_loaded?(MedFabric.BuildSources),
        do: MedFabric.BuildSources.med_ex_dependency(:med_ex),
        else: {:med_ex, "~> 0.6.0"}

    [
      {:mf_domain, path: "../../core/domain"},
      {:mf_store, path: "../../core/store"},
      {:mf_interop, path: "../../core/interop"},
      med_ex_dep,
      {:decimal, "~> 3.2.0"},
      {:req, "~> 0.7.5"},
      {:finch, "~> 0.25.0"},
      {:phoenix, "~> 1.8.17"},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_view, "~> 1.2.15"},
      {:bandit, "~> 1.15"},
      {:websock_adapter, "~> 0.7.2"},
      {:credo, "~> 1.7.19", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4.9", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40.5", only: :dev, runtime: false}
    ]
  end

  defp docs do
    guides = [
      {"guides/getting_started.md", title: "Getting Started"},
      {"guides/browser_to_record.md", title: "Browser to Record"},
      {"guides/handheld_integration.md", title: "Handheld Integration"},
      {"guides/architecture.md", title: "Architecture"}
    ]

    [
      main: "readme",
      logo: "assets/exam.svg",
      assets: %{"assets" => "assets"},
      source_url: @source_url,
      source_ref: "mf_exam-v#{@version}",
      extras:
        [
          {"README.md", filename: "readme", title: "Overview"}
        ] ++
          guides ++
          [
            {"CHANGELOG.md", title: "Changelog"},
            {"LICENSE", title: "License"}
          ],
      groups_for_extras: [
        Overview: ["README.md"],
        Guides: Enum.map(guides, &elem(&1, 0)),
        Release: ["CHANGELOG.md", "LICENSE"]
      ],
      groups_for_modules: [
        "Application & Context": [
          MedFabric.Exam,
          MedFabric.Exam.Application,
          MedFabric.Exam.Context
        ],
        "Acquisition & Workflow": [
          MedFabric.Exam.AcquisitionIngress,
          MedFabric.Exam.AcquisitionManifest,
          MedFabric.Exam.AcquisitionWorkflow,
          MedFabric.Exam.AcquisitionReviews,
          MedFabric.Exam.DeliveryWorker,
          MedFabric.Exam.AcquisitionExpiry,
          MedFabric.Exam.AcquisitionRecovery,
          MedFabric.Exam.DeviceRootLock,
          MedFabric.Exam.ClockObservations
        ],
        "Optional Monitoring": [
          MedFabric.Exam.PreviewGateway,
          MedFabric.Exam.ICE
        ],
        "Web & LiveView": [
          MedFabric.ExamWeb.Endpoint,
          MedFabric.ExamWeb.Router,
          MedFabric.ExamWeb.Layout,
          MedFabric.ExamWeb.ExamLive,
          MedFabric.ExamWeb.DeviceLive,
          MedFabric.ExamWeb.DeviceAction,
          MedFabric.ExamWeb.DeviceSegment,
          MedFabric.ExamWeb.DeviceSocket,
          MedFabric.ExamWeb.BrowserStreamSocket,
          MedFabric.ExamWeb.AcquisitionSocket,
          MedFabric.ExamWeb.UserSocket,
          MedFabric.ExamWeb.TalkbackChannel,
          MedFabric.ExamWeb.ProxyIdentity
        ]
      ]
    ]
  end
end
