defmodule Famichat.Repo.Migrations.AddRosterVersion do
  use Ecto.Migration

  # The roster version of a conversation (ADR 013): a number that only goes
  # up. It goes up in the same transaction as each change that can change the
  # roster (`Famichat.Chat.Roster`), so a client can tell which of two roster
  # reads is newer.
  #
  # The roster is computed, not stored: every not revoked device with an MLS
  # credential, of every member. Triggers bump the version, so that no code
  # path that changes one of these rows can forget it:
  #
  #   * `conversation_users`: a member of a direct, group or self conversation
  #     joins or leaves;
  #   * `family_memberships`: a member of a family joins or leaves (the
  #     family conversation of that family);
  #   * `user_devices`: a device enters or leaves the roster (revoked, MLS
  #     credential set or cleared, row added or deleted). Each conversation of
  #     the device's user is bumped;
  #   * `conversations`: the type or the family of the conversation changes.
  #
  # A bump may also come for a change that leaves the roster the same (a
  # member without an enrolled device joins). That is safe: the version only
  # says "read again", never "nothing changed" when something did.
  #
  # Locks. `roster_bump` locks the conversation rows in id order, so two bumps
  # of the same rows cannot deadlock. It takes the FOR NO KEY UPDATE lock that
  # the commit path takes, so a revoke waits for a commit in flight, and the
  # other way round.
  def up do
    alter table(:conversations) do
      add :roster_version, :bigint, null: false, default: 1
    end

    create constraint(:conversations, :conversations_roster_version_positive,
             check: "roster_version >= 1"
           )

    execute("""
    CREATE OR REPLACE FUNCTION conversations_roster_version_only_up()
    RETURNS TRIGGER AS $$
    BEGIN
      IF NEW.roster_version < OLD.roster_version THEN
        RAISE EXCEPTION 'conversations.roster_version only goes up'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'conversations_roster_version_only_up';
      END IF;

      IF NEW.conversation_type IS DISTINCT FROM OLD.conversation_type
         OR NEW.family_id IS DISTINCT FROM OLD.family_id THEN
        NEW.roster_version := GREATEST(NEW.roster_version, OLD.roster_version + 1);
      END IF;

      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER conversations_roster_version_only_up
    BEFORE UPDATE ON conversations
    FOR EACH ROW
    EXECUTE FUNCTION conversations_roster_version_only_up();
    """)

    execute("""
    CREATE OR REPLACE FUNCTION roster_bump(conversation_ids uuid[])
    RETURNS void AS $$
    BEGIN
      UPDATE conversations
        SET roster_version = roster_version + 1
        WHERE id IN (
          SELECT id FROM conversations
            WHERE id = ANY (conversation_ids)
            ORDER BY id
            FOR NO KEY UPDATE
        );
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION roster_conversations_of_user(member uuid)
    RETURNS uuid[] AS $$
      SELECT coalesce(array_agg(DISTINCT id), '{}')
        FROM (
          SELECT cu.conversation_id AS id
            FROM conversation_users cu
            WHERE cu.user_id = member
          UNION
          SELECT c.id
            FROM conversations c
            JOIN family_memberships fm ON fm.family_id = c.family_id
            WHERE c.conversation_type = 'family' AND fm.user_id = member
        ) ids;
    $$ LANGUAGE sql STABLE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION roster_conversations_of_family(family uuid)
    RETURNS uuid[] AS $$
      SELECT coalesce(array_agg(c.id), '{}')
        FROM conversations c
        WHERE c.conversation_type = 'family' AND c.family_id = family;
    $$ LANGUAGE sql STABLE;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION conversation_users_roster_bump()
    RETURNS TRIGGER AS $$
    BEGIN
      IF TG_OP = 'INSERT' THEN
        PERFORM roster_bump(ARRAY[NEW.conversation_id]);
      ELSIF TG_OP = 'DELETE' THEN
        PERFORM roster_bump(ARRAY[OLD.conversation_id]);
      ELSIF (NEW.conversation_id, NEW.user_id)
            IS DISTINCT FROM (OLD.conversation_id, OLD.user_id) THEN
        PERFORM roster_bump(ARRAY[OLD.conversation_id, NEW.conversation_id]);
      END IF;

      RETURN NULL;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER conversation_users_roster_bump
    AFTER INSERT OR UPDATE OR DELETE ON conversation_users
    FOR EACH ROW
    EXECUTE FUNCTION conversation_users_roster_bump();
    """)

    execute("""
    CREATE OR REPLACE FUNCTION family_memberships_roster_bump()
    RETURNS TRIGGER AS $$
    BEGIN
      IF TG_OP = 'INSERT' THEN
        PERFORM roster_bump(roster_conversations_of_family(NEW.family_id));
      ELSIF TG_OP = 'DELETE' THEN
        PERFORM roster_bump(roster_conversations_of_family(OLD.family_id));
      ELSIF (NEW.family_id, NEW.user_id)
            IS DISTINCT FROM (OLD.family_id, OLD.user_id) THEN
        PERFORM roster_bump(
          roster_conversations_of_family(OLD.family_id)
            || roster_conversations_of_family(NEW.family_id)
        );
      END IF;

      RETURN NULL;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER family_memberships_roster_bump
    AFTER INSERT OR UPDATE OR DELETE ON family_memberships
    FOR EACH ROW
    EXECUTE FUNCTION family_memberships_roster_bump();
    """)

    # A device is in the roster when it is not revoked and has an MLS
    # credential (`Famichat.Chat.Roster.devices/1`). `user_id` cannot change
    # (migration 20261129100000).
    execute("""
    CREATE OR REPLACE FUNCTION user_devices_roster_bump()
    RETURNS TRIGGER AS $$
    DECLARE
      was_in boolean := false;
      is_in boolean := false;
      renamed boolean := false;
      member uuid;
    BEGIN
      IF TG_OP IN ('UPDATE', 'DELETE') THEN
        was_in := OLD.revoked_at IS NULL AND OLD.mls_credential IS NOT NULL;
        member := OLD.user_id;
      END IF;

      IF TG_OP IN ('INSERT', 'UPDATE') THEN
        is_in := NEW.revoked_at IS NULL AND NEW.mls_credential IS NOT NULL;
        member := NEW.user_id;
      END IF;

      IF TG_OP = 'UPDATE' THEN
        renamed := NEW.device_id IS DISTINCT FROM OLD.device_id;
      END IF;

      IF was_in <> is_in OR (is_in AND renamed) THEN
        PERFORM roster_bump(roster_conversations_of_user(member));
      END IF;

      RETURN NULL;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER user_devices_roster_bump
    AFTER INSERT OR UPDATE OR DELETE ON user_devices
    FOR EACH ROW
    EXECUTE FUNCTION user_devices_roster_bump();
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS user_devices_roster_bump ON user_devices;")
    execute("DROP FUNCTION IF EXISTS user_devices_roster_bump();")

    execute("DROP TRIGGER IF EXISTS family_memberships_roster_bump ON family_memberships;")

    execute("DROP FUNCTION IF EXISTS family_memberships_roster_bump();")

    execute("DROP TRIGGER IF EXISTS conversation_users_roster_bump ON conversation_users;")

    execute("DROP FUNCTION IF EXISTS conversation_users_roster_bump();")
    execute("DROP FUNCTION IF EXISTS roster_conversations_of_family(uuid);")
    execute("DROP FUNCTION IF EXISTS roster_conversations_of_user(uuid);")
    execute("DROP FUNCTION IF EXISTS roster_bump(uuid[]);")

    execute("DROP TRIGGER IF EXISTS conversations_roster_version_only_up ON conversations;")

    execute("DROP FUNCTION IF EXISTS conversations_roster_version_only_up();")

    drop constraint(:conversations, :conversations_roster_version_positive)

    alter table(:conversations) do
      remove :roster_version
    end
  end
end
