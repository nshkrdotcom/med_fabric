defmodule MedFabric.Preview.LogPrivacyFilterTest do
  use ExUnit.Case, async: true
  alias MedFabric.Preview.LogPrivacy
  alias MedFabric.Preview.LogPrivacyTest.Fault

  test "redaction retains exception type and call location, not arguments" do
    secret = "private-causal-trace-argument"

    report = %{
      label: {:proc_lib, :crash},
      report: [
        [
          initial_call: {Fault, :init, 1},
          error_info: {:error, %ArgumentError{message: secret}, [{Fault, :init, [secret], []}]}
        ],
        []
      ]
    }

    event = %{level: :error, msg: {:report, report}, meta: %{domain: [:otp, :sasl]}}
    assert %{msg: {:string, message}} = LogPrivacy.filter(event, [])
    assert message =~ "reason=ArgumentError"
    assert message =~ "Fault.init/1"
    refute message =~ secret
  end

  test "unrelated OTP reports are left intact and sanitized severity is unchanged" do
    unrelated = %{
      level: :warning,
      msg: {:report, %{label: {:unrelated, :event}, value: :safe}},
      meta: %{domain: [:otp]}
    }

    assert :ignore = LogPrivacy.filter(unrelated, [])

    sensitive = %{
      unrelated
      | msg: {:string, "secret"},
        meta: %{mfa: {ExWebRTC.PeerConnection, :query, 3}, token: "secret"}
    }

    assert %{
             level: :warning,
             msg: {:string, "mf_preview_dependency_event origin=ExWebRTC.PeerConnection.query/3"},
             meta: %{mfa: {ExWebRTC.PeerConnection, :query, 3}}
           } =
             LogPrivacy.filter(sensitive, [])
  end

  test "application exit reports redact only this system's executable hosts" do
    for app <- [:mf_exam, :mf_preview, :mf_handheld] do
      report = %{label: {:application_controller, :exit}, application: app, exited: "secret"}
      event = %{level: :notice, msg: {:report, report}, meta: %{domain: [:otp]}}

      assert %{level: :notice, msg: {:string, "mf_preview_otp_report"}} =
               LogPrivacy.filter(event, [])

      assert :ignore =
               LogPrivacy.filter(%{event | msg: {:report, %{report | application: :other}}}, [])
    end
  end
end
