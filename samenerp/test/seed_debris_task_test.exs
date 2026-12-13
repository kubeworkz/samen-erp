defmodule Samenerp.SeedDebrisTaskTest do
  @moduledoc """
  Proves `mix samenerp.seed_debris` reports REAL debris, not a constant zero.

  The test plants the exact debris shapes the old seeder left behind — an
  operator-plan org off the well-known id, a user and a membership pointing at
  it, and a credential no user references — asserts the report renders NONZERO
  counts, removes only those rows, and asserts the report renders zero again.

  The debris lives in this test's Ecto sandbox transaction and nothing else:
  the rows are inserted and deleted here, and the sandbox rolls the transaction
  back at the end. The test calls the task's counting query and its pure report
  formatter directly; it does not run the Mix task, so it starts nothing and
  captures no IO inside the suite.
  """
  use Samenerp.DataCase, async: false

  alias Mix.Tasks.Samenerp.SeedDebris
  alias Samenerp.Repo

  @org_id "11111111-1111-4111-8111-111111111111"
  @user_id "22222222-2222-4222-8222-222222222222"
  @membership_id "33333333-3333-4333-8333-333333333333"
  @credential_id "44444444-4444-4444-8444-444444444444"

  @zero %{
    debris_orgs: 0,
    users_in_debris_orgs: 0,
    memberships_in_debris_orgs: 0,
    credentials_without_user: 0
  }

  test "reports nonzero counts while debris exists and zero after it is removed" do
    well_known = Samenerp.Seeds.operator_org_id()

    assert SeedDebris.count_debris!(Repo, well_known) == @zero,
           "this test needs a debris-free test database to start from"

    insert_debris!()

    report =
      SeedDebris.count_debris!(Repo, well_known)

    assert report == %{
             debris_orgs: 1,
             users_in_debris_orgs: 1,
             memberships_in_debris_orgs: 1,
             credentials_without_user: 1
           }

    text = SeedDebris.format_report(report)

    assert text =~ "operator-plan orgs not on the well-known id : 1"
    assert text =~ "users in those orgs                         : 1"
    assert text =~ "memberships in those orgs                   : 1"
    assert text =~ "credentials with no user                    : 1"

    remove_debris!()

    report = SeedDebris.count_debris!(Repo, well_known)

    assert report == @zero

    text = SeedDebris.format_report(report)

    assert text =~ "operator-plan orgs not on the well-known id : 0"
    assert text =~ "users in those orgs                         : 0"
    assert text =~ "memberships in those orgs                   : 0"
    assert text =~ "credentials with no user                    : 0"
  end

  defp insert_debris! do
    Repo.query!("""
    INSERT INTO eoo_org (eoo_id, eoo_name, eoo_slug, eoo_plan, eoo_inserted_at, eoo_updated_at)
    VALUES ('#{@org_id}', 'Debris Probe', 'debris-probe', 'operator', now(), now())
    """)

    Repo.query!("""
    INSERT INTO eou_user (eou_id, eou_org_id, eou_status, eou_inserted_at, eou_updated_at)
    VALUES ('#{@user_id}', '#{@org_id}', 'active', now(), now())
    """)

    Repo.query!("""
    INSERT INTO eom_membership
      (eom_id, eom_org_id, eom_user_id, eom_role, eom_status, eom_inserted_at, eom_updated_at)
    VALUES
      ('#{@membership_id}', '#{@org_id}', '#{@user_id}', 'admin', 'active', now(), now())
    """)

    # No user points at this credential: the orphan the old seeder left on prod.
    Repo.query!("""
    INSERT INTO eoc_credential (eoc_id, eoc_email_bidx, eoc_inserted_at, eoc_updated_at)
    VALUES ('#{@credential_id}', 'debris-probe-bidx', now(), now())
    """)
  end

  defp remove_debris! do
    Repo.query!("DELETE FROM eom_membership WHERE eom_id = '#{@membership_id}'")
    Repo.query!("DELETE FROM eou_user WHERE eou_id = '#{@user_id}'")
    Repo.query!("DELETE FROM eoo_org WHERE eoo_id = '#{@org_id}'")
    Repo.query!("DELETE FROM eoc_credential WHERE eoc_id = '#{@credential_id}'")
  end
end
