defmodule Famichat.Auth.Recovery.IssueTest do
  use Famichat.DataCase, async: true

  alias Famichat.Accounts.CommunityScope
  alias Famichat.Auth.Recovery
  alias Famichat.Auth.Runtime.AuditLog
  alias Famichat.ChatFixtures
  alias Famichat.Repo
  alias Famichat.TestSupport.{RedactionHelpers, TelemetryHelpers}

  @issue_event [:famichat, :auth, :recovery, :issue]

  describe "issue_recovery/3" do
    test "defaults to target_user scope and logs audit + telemetry" do
      family = ChatFixtures.family_fixture()
      admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})
      member = ChatFixtures.user_fixture(%{family_id: family.id, role: :member})

      events =
        TelemetryHelpers.capture([@issue_event], fn ->
          assert {:ok, token, record} =
                   Recovery.issue_recovery(admin.id, member.id)

          assert is_binary(token)
          assert record.user_id == admin.id
          assert record.payload["scope"] == "target_user"
          refute Map.has_key?(record.payload, "family_id")
        end)

      assert [%{metadata: metadata}] = events
      assert metadata[:scope] == :target_user
      assert metadata[:subject_id] == member.id
      assert metadata[:admin_id] == admin.id
      assert metadata[:family_id] == nil
      RedactionHelpers.pii_free!(metadata)

      [audit] = Repo.all(AuditLog)
      assert audit.event == "recovery.issue"
      assert audit.actor_id == admin.id
      assert audit.subject_id == member.id
      assert audit.community_id == CommunityScope.default_id()
      assert audit.scope == "target_user"
      assert audit.family_id == nil
    end

    test "issues family scoped recovery when a single family matches" do
      family = ChatFixtures.family_fixture()
      admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})
      member = ChatFixtures.user_fixture(%{family_id: family.id, role: :member})

      events =
        TelemetryHelpers.capture([@issue_event], fn ->
          assert {:ok, _token, record} =
                   Recovery.issue_recovery(admin.id, member.id, scope: :family)

          assert record.payload["scope"] == "family"
          assert record.payload["family_id"] == family.id
        end)

      assert [%{metadata: metadata}] = events
      assert metadata[:scope] == :family
      assert metadata[:family_id] == family.id
      RedactionHelpers.pii_free!(metadata)

      [audit] = Repo.all(AuditLog)
      assert audit.community_id == CommunityScope.default_id()
      assert audit.scope == "family"
      assert audit.family_id == family.id
    end

    test "rejects family scope when multiple shared families exist" do
      family_one = ChatFixtures.family_fixture()
      family_two = ChatFixtures.family_fixture()

      admin =
        ChatFixtures.user_fixture(%{family_id: family_one.id, role: :admin})

      member =
        ChatFixtures.user_fixture(%{family_id: family_one.id, role: :member})

      ChatFixtures.membership_fixture(admin, family_two, :admin)
      ChatFixtures.membership_fixture(member, family_two, :member)

      assert {:error, :ambiguous_family} =
               Recovery.issue_recovery(admin.id, member.id, scope: :family)
    end

    test "rejects family scope without shared membership" do
      family = ChatFixtures.family_fixture()
      other_family = ChatFixtures.family_fixture()

      admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})

      outsider =
        ChatFixtures.user_fixture(%{family_id: other_family.id, role: :member})

      assert {:error, :forbidden} =
               Recovery.issue_recovery(admin.id, outsider.id, scope: :family)
    end

    test "rejects unsupported scopes" do
      family = ChatFixtures.family_fixture()
      admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})
      member = ChatFixtures.user_fixture(%{family_id: family.id, role: :member})

      assert {:error, :unsupported_scope} =
               Recovery.issue_recovery(admin.id, member.id, scope: :global)
    end
  end
end
