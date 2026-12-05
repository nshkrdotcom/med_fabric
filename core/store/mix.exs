sources_path = Path.expand("../../config/sources.exs", __DIR__)
if File.regular?(sources_path), do: Code.require_file(sources_path)

defmodule MedFabric.Store.MixProject do
  use Mix.Project

  @version Path.join(__DIR__, "VERSION") |> File.read!() |> String.trim()
  @release_version "0.6.0"
  @source_url "https://github.com/nshkrdotcom/med_fabric"

  def project do
    defaults = [
      {:med_ex, "~> 0.7.0"},
      {:mf_domain, path: "../domain"},
      {:postgrex, "~> 0.23.0"},
      {:db_connection, "~> 2.10.3"},
      {:jason, "~> 1.4.5"},
      {:decimal, "~> 3.2.0"},
      {:credo, "~> 1.7.19", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4.9", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40.5", only: :dev, runtime: false}
    ]

    {deps, paths} =
      if Code.ensure_loaded?(MedFabric.BuildSources) do
        MedFabric.BuildSources.resolve(defaults, __DIR__, Path.expand("../..", __DIR__))
      else
        {defaults, []}
      end

    [
      app: :mf_store,
      version: @version,
      elixir: "~> 1.20",
      name: "Med Fabric Store",
      description: "Transactional PostgreSQL persistence and FHIR outbox storage for Med Fabric",
      source_url: @source_url,
      homepage_url: @source_url,
      dialyzer: [plt_add_apps: [:mix]],
      test_ignore_filters: [
        "test/test_helper.exs",
        "integration/support/fixture.exs"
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
      docs: docs(),
      package: package()
    ] ++ paths
  end

  defp package do
    [
      files: ~w(.formatter.exs mix.exs VERSION LICENSE README.md CHANGELOG.md assets lib priv),
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  defp docs do
    [
      main: "readme",
      logo: "assets/store.svg",
      assets: %{"assets" => "assets"},
      source_url: @source_url,
      source_ref: "mf_exam-v#{@release_version}",
      source_url_pattern:
        "#{@source_url}/blob/mf_exam-v#{@release_version}/core/store/%{path}#L%{line}",
      extras: [
        {"README.md", filename: "readme", title: "Overview"},
        {"CHANGELOG.md", title: "Changelog"},
        {"LICENSE", title: "License"}
      ],
      groups_for_extras: [
        Overview: ["README.md"],
        Release: ["CHANGELOG.md", "LICENSE"]
      ]
    ]
  end
end
