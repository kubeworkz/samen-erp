defmodule Samenerp.OperatorAnalyticsGroundingTest do
  @moduledoc """
  T149 B2b (samenerp side) — the T144 ask-box on `/operator/analytics` must be GROUNDED on
  this host: `samen_operator_routes` carries `analytics_ask_resource:
  Samenerp.Aggregate.RecordCountBySegment`, so the page renders a real input and its `ask`
  event reaches `Samen.AI.Analytics.ask/4` with that projection.

  The mount below is read from `SamenerpWeb.Router`'s OWN compiled operator `live_session`
  (`Mount.from_session/1` over the route metadata), never hand-built — the discipline
  `fleet_cockpit_mount_test.exs` holds — so if the router loses the label (or names another
  projection), THIS test follows the router and fails with it.

  ## What the ask event proves here

  Without the label, `AnalyticsLive.handle_event("ask", …)` short-circuits to
  `{:error, :not_configured}` in its own `cond` and **never calls the kernel**. So "the
  kernel was reached with a completion" is exactly "the labeled resource was resolved AND the
  completion's grounding survived the chokepoint", and that is what this file pins.

  That second half is a real proof and not a formality: `Samen.AI.Catalog.grounding/2` dumps
  every table's columns into the completion's `:grounding`, and samenerp's Calendar table has
  `evt_*` columns (`evt_archived_at`, …). A prefix-only `vt_` sentinel scan read
  `evt_archived_at` as a raw vault token and refused EVERY completion on this host with
  `{:error, :pii_egress_refused}`. `Samen.AI.Chokepoint`'s sentinel rule now refuses the
  minted token SHAPE anywhere plus a `vt_` standing at a token boundary, so schema NAMES seal
  while tokens still refuse — pinned from the framework side by
  `ai_prompt_masking_test.exs`'s "identifier collision" describe (sabotage 457).
  """

  use Samenerp.DataCase, async: false

  alias Samen.Web.Mount
  alias Samen.Web.Operator.AnalyticsLive

  # The route the operator macro compiles for the ask-box, and the mount it threads into
  # that live_session — read from Phoenix's route metadata, not rebuilt by hand.
  defp operator_live_session do
    SamenerpWeb.Router.__routes__()
    |> Enum.find(fn route -> route.path == "/operator/analytics" end)
    |> Map.fetch!(:metadata)
    |> Map.fetch!(:phoenix_live_view)
    |> elem(3)
  end

  defp real_mount, do: Mount.from_session(operator_live_session().extra.session["samen_mount"])

  defp socket do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, real_mount())
    # What `{Samen.Web.Operator.Authz, :require_operator}` assigns on the real armed route;
    # the socket helper bypasses on_mount, so the T144 ask-scope mirrors the route.
    |> Phoenix.Component.assign(:samen_operator_id, "op-user-1")
    |> Phoenix.Component.assign(:samen_operator_role, :operator_admin)
    |> AnalyticsLive.load()
  end

  defp render_html(module, assigns) do
    assigns
    |> Map.put(:__changed__, %{})
    |> module.render()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  test "the compiled operator mount grounds the ask-box on RecordCountBySegment" do
    assert Mount.label(real_mount(), :analytics_ask_resource, nil) ==
             Samenerp.Aggregate.RecordCountBySegment
  end

  test "the ask box renders the REAL input, not the unwired notice" do
    html = render_html(AnalyticsLive, socket().assigns)

    assert html =~ ~s(id="analytics-ask-form")
    assert html =~ ~s(id="analytics-ask-input")
    refute html =~ ~s(id="ask-unwired")
  end

  test "an ask reaches the kernel with the labeled projection and narrates (never the short-circuit)" do
    {:noreply, sock} =
      AnalyticsLive.handle_event("ask", %{"q" => "How many segments are there?"}, socket())

    # `ask_resource == nil` (label absent) returns `{:error, :not_configured}` WITHOUT calling
    # `Samen.AI.Analytics.ask/4` at all — so a COMPLETION is the proof that the labeled
    # projection was resolved, the cross-tenant read ran as the T144 operator, and the
    # catalog-derived grounding passed the chokepoint (it used to be refused wholesale: every
    # `evt_*` column name read as a `vt_` token).
    assert {:ok, %Samen.AI.Completion{text: text}} = sock.assigns.ask_result,
           "expected a grounded completion, got: #{inspect(sock.assigns.ask_result)}"

    assert is_binary(text) and text != ""

    # The page narrates it — never the honest-refusal branch.
    html = render_html(AnalyticsLive, sock.assigns)
    assert html =~ "ask-narration"
    refute html =~ "ask-honest"
  end
end
