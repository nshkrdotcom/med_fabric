defmodule MedFabric.Preview.FatalFixture do
  @moduledoc false
  import ExUnit.Assertions

  def run(file, label, fault) do
    if System.get_env("MF_PREVIEW_FATAL_CASE") == label do
      fault.()
      # A successful return is never evidence of the required domain stop.
      Process.sleep(10_000)
      System.halt(42)
    else
      config = Application.fetch_env!(:mf_preview, :listen)

      script = """
      Application.load(:mf_preview)
      Application.put_env(:mf_preview, :listen, #{inspect(config)})
      {:ok, _} = Application.ensure_all_started(:mf_preview)
      ExUnit.start(autorun: false)
      ExUnit.configure(exclude: [:test], include: [preview_fault: #{inspect(label)}])
      Code.require_file(#{inspect(file)})
      ExUnit.run()
      System.halt(42)
      """

      paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

      {output, status} =
        System.cmd(
          System.find_executable("elixir"),
          ["--erl", "+S 2:2"] ++ paths ++ ["-e", script],
          env: [{"MF_PREVIEW_FATAL_CASE", label}],
          stderr_to_stdout: true
        )

      assert output =~ "preview-fault-admitted:" <> label, output
      assert status == 1, output
    end
  end

  def cut(label) do
    IO.puts("preview-fault-admitted:" <> label)
  end
end
