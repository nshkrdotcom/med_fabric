defmodule MedFabric.Store.AcquisitionSessions.Policy do
  @moduledoc "Pure authority and evidence-phase predicates; SQL locks supply the snapshot."

  def capturing?(s), do: s.state == "capturing" and is_nil(s.frozen_at)

  def evidence_writable?(state, frozen_at, kind) do
    is_nil(frozen_at) and
      (state == "capturing" or
         (kind == :settlement and state in ["settlement_pending", "integrity_blocked"]))
  end

  def freeze_ready?(s), do: s.state == "settlement_pending" and is_nil(s.frozen_at)

  def same_binding?(s, bind) do
    s.closed_at == nil and s.authority == "authorized" and s.generation == bind.generation and
      s.principal == bind.principal and s.profile == bind.profile and
      s.source_kind == to_string(bind.source_kind) and
      (s.source_kind != "browser" or s.browser_session == bind.browser_session)
  end
end
