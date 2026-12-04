defmodule MedFabric.Preview.ApplicationTest do
  use ExUnit.Case, async: true
  alias MedFabric.Preview.Application
  @secret "synthetic-preview-test-credential-32"

  test "untrusted clock and invalid listener configuration fail before child startup" do
    assert {:error, :invalid_preview_configuration} =
             Application.validate_config(port: 0, secret: @secret)

    assert {:error, _} =
             Application.validate_config(port: 0, secret: "short", trusted_clock: true)

    assert {:error, _} = Application.validate_config([:invalid])

    assert {:error, _} =
             Application.validate_config(
               port: 0,
               secret: @secret,
               secret: @secret,
               trusted_clock: true
             )

    assert {:error, _} =
             Application.validate_config(
               port: 0,
               secret: @secret,
               trusted_clock: true,
               ice_servers: [%{"urls" => ["https://remote.invalid"]}]
             )

    assert {:error, _} =
             Application.validate_config(
               port: 0,
               secret: @secret,
               trusted_clock: true,
               ice_transport_policy: :relay,
               ice_servers: []
             )
  end
end
