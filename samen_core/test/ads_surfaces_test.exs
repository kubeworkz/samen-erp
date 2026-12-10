defmodule Samen.Ads.SurfacesTest do
  @moduledoc """
  The deny-list backstop (ADR-057 D8): money, settings, the auth spine, the
  first-run wizard, personnel/import-export, the trust inbox, the assistant
  transcripts and vaulted notes are refused as surfaces — including a page added
  inside one of those namespaces later, which this predicate refuses without
  anyone remembering to add it.

  Sabotage: `444` removes the Billing namespace and must fail
  "every denied namespace is refused ... Billing".
  """
  use ExUnit.Case, async: true

  alias Samen.Ads.Surfaces

  defp mod(name), do: Module.concat([name])

  describe "denied namespaces (54 of the 83 wrapper pages)" do
    for prefix <- Samen.Ads.Surfaces.denied_prefixes() do
      test "#{prefix} is refused" do
        assert Surfaces.allowed?(mod(unquote(prefix) <> ".SomeLive")) == false
        assert Surfaces.allowed?(mod(unquote(prefix))) == false
      end
    end

    test "every denied namespace is refused, including a page added later" do
      denied = [
        "Samen.Web.Billing.InvoicesLive",
        "Samen.Web.Erp.PurchaseOrdersLive",
        "Samen.Web.Finance.LedgerLive",
        "Samen.Web.Banking.ReconciliationLive",
        "Samen.Web.Settings.SecurityLive",
        "Samen.Web.Auth.SignInLive",
        "Samen.Web.Onboarding.WizardLive",
        "Samen.Web.Tenant.AnalyticsLive",
        "Samen.Web.GrantPersonnel.RosterLive",
        "Samen.Web.Csv.ImportLive",
        "Samen.Web.Notifications.InboxLive",
        "Samen.Web.Chat.ThreadLive",
        "Samen.Web.AI.AssistantLive",
        "Samen.Web.Notes.VaultLive",
        "Samen.Web.Billing.BrandNewPageNobodyHasWrittenYet"
      ]

      for name <- denied do
        refute Surfaces.allowed?(mod(name)), "#{name} must be refused"
      end
    end
  end

  describe "permitted namespaces (the 29 that may be named by config)" do
    test "CRM, Marketing, Work, Support, Files, Search, Automation and Flags pass the backstop" do
      permitted = [
        "Samen.Web.CRM.ContactsLive",
        "Samen.Web.Marketing.CampaignsLive",
        "Samen.Web.Work.TasksLive",
        "Samen.Web.Support.TicketsLive",
        "Samen.Web.Files.LibraryLive",
        "Samen.Web.Search.ResultsLive",
        "Samen.Web.Automation.RulesLive",
        "Samen.Web.Flags.OverridesLive"
      ]

      for name <- permitted do
        assert Surfaces.allowed?(mod(name)), "#{name} must pass the backstop"
      end
    end
  end

  describe "not a module" do
    test "nil, atoms, strings and plain lists are refused" do
      refute Surfaces.allowed?(nil)
      refute Surfaces.allowed?(:ok)
      refute Surfaces.allowed?("Samen.Web.CRM.ContactsLive")
      refute Surfaces.allowed?([])
      refute Surfaces.allowed?(%{})
    end

    test "a prefix match does not spill into a neighbouring namespace" do
      # `Samen.Web.Billing` must not swallow `Samen.Web.Billington.*`.
      assert Surfaces.allowed?(mod("Samen.Web.Billington.ContactsLive"))
    end
  end
end
