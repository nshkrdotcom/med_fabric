defmodule FabricHexSmoke.MixProject do
  use Mix.Project

  def project do
    [
      app: :fabric_hex_smoke,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [
        {:med_ex, "0.6.0"},
        {:med_ex_opus, "0.4.0"},
        {:med_ex_rtc, "0.3.2"},
        {:mf_exam, "0.5.0"},
        {:mf_handheld, "0.5.0"},
        {:mf_preview, "0.5.0"}
      ]
    ]
  end
end
