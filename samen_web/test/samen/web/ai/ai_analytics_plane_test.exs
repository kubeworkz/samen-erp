defmodule Samen.Web.AI.AnalyticsPlaneTest do
  @moduledoc """
  T144 / ADR-043 §5.3 — the analytics ask-box is authorized for a platform/operator caller
  ONLY (`Samen.AI.Analytics.ask/4` → `platform_caller?/1`), so a TENANT-plane AI kit mounting
  `/<path>/analytics` would ship a route whose every question is refused
  `{:error, :unauthorized}` before a row is read: dead weight, not a surface.

  These tests pin BOTH halves of the plane rule at the framework seam:

    * the ROUTE table — `ai_routes_for/2` (which `samen_ai_routes/3` mounts) drops
      `/<path>/analytics` for every non-operator plane, and keeps it for `:operator`;
    * the NAV — `Components.surfaces/1` drops the analytics tab on a tenant-plane mount so
      the kit can never link a page it did not mount (the X1 dead-link rule).

  The kernel gate itself is unchanged and still proven in `samen_core`
  (`test/ai/analytics_test.exs`, sabotage 55): this file only proves the surface is not
  mounted where that gate must refuse.
  """

  use ExUnit.Case, async: true

  alias Samen.Web.AI.Components

  defp mount(plane_kind) do
    plane =
      if plane_kind == :operator,
        do: Samen.Web.Plane.operator("operator", nil),
        else: Samen.Web.Plane.tenant()

    Samen.Web.Mount.new(:ai, Samen.WebTest.Crm, Samen.WebTest.Repo, plane: plane)
  end

  test "a tenant-plane kit does not mount the operator-only T144 analytics route" do
    tenant = Samen.Web.Router.ai_routes_for("/ai", :tenant) |> Enum.map(&elem(&1, 0))
    operator = Samen.Web.Router.ai_routes_for("/ai", :operator) |> Enum.map(&elem(&1, 0))

    refute "/ai/analytics" in tenant,
           "a tenant-plane AI kit must not mount /ai/analytics — its kernel gate refuses every tenant question"

    assert "/ai/analytics" in operator, "an operator-plane kit must keep the ask-box it can answer"
    assert tenant == operator -- ["/ai/analytics"], "the ONLY plane-conditional route is /analytics"
  end

  test "__routes__(:ai, path) is the tenant table and carries no analytics route" do
    routes = Samen.Web.Router.__routes__(:ai, "/ai") |> Enum.map(&elem(&1, 0))

    refute "/ai/analytics" in routes
    assert "/ai" in routes and "/ai/search" in routes and "/ai/agents" in routes
  end

  test "the kit nav offers the analytics tab only on an operator-plane mount" do
    kinds = fn mount -> Components.surfaces(mount) |> Enum.map(&elem(&1, 0)) end

    refute :analytics in kinds.(mount(:tenant))
    assert :analytics in kinds.(mount(:operator))
  end
end
