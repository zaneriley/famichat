defmodule Famichat.Repo.Migrations.FamilyConversationMembers do
  @moduledoc """
  The family conversation keeps its members in `conversation_members`, like
  every other conversation (CNV-03). Before this, its members were derived
  from `family_memberships` in three places: the member query, the
  conversation list and the roster SQL.

  The database keeps these rules:

    * A conversation belongs to a family that exists. Deleting the family
      deletes its conversations.
    * Every family has exactly one family conversation. Adding a family
      adds it; it cannot be deleted or change type while the family exists.
    * The family conversation's members are the family's members. Joining
      the family adds the member row; leaving removes it (the cascade from
      slice 2). A member row cannot be removed any other way.
  """
  use Ecto.Migration

  def up do
    # Rows that break the new rules are states the rules forbid: report and
    # remove them, as in 20261204110000.
    execute("""
    DO $$
    DECLARE
      orphans integer;
      extras integer;
    BEGIN
      DELETE FROM conversations c
        WHERE NOT EXISTS (SELECT 1 FROM families f WHERE f.id = c.family_id);
      GET DIAGNOSTICS orphans = ROW_COUNT;

      DELETE FROM conversations c
        WHERE c.conversation_type = 'family'
          AND EXISTS (
            SELECT 1 FROM conversations older
              WHERE older.family_id = c.family_id
                AND older.conversation_type = 'family'
                AND (older.inserted_at, older.id) < (c.inserted_at, c.id)
          );
      GET DIAGNOSTICS extras = ROW_COUNT;

      RAISE NOTICE 'conversations: removed % without a family, % extra family conversations',
        orphans, extras;
    END $$;
    """)

    execute("""
    ALTER TABLE conversations
      ADD CONSTRAINT conversations_family_id_fkey
        FOREIGN KEY (family_id) REFERENCES families (id) ON DELETE CASCADE
    """)

    create unique_index(:conversations, [:family_id],
             where: "conversation_type = 'family'",
             name: :conversations_one_family_conversation
           )

    execute("""
    INSERT INTO conversations (id, family_id, conversation_type, metadata, inserted_at, updated_at)
      SELECT gen_random_uuid(), f.id, 'family', '{}', now(), now()
        FROM families f
        WHERE NOT EXISTS (
          SELECT 1 FROM conversations c
            WHERE c.family_id = f.id AND c.conversation_type = 'family'
        )
    """)

    execute("ALTER TABLE conversation_members DROP CONSTRAINT conversation_members_not_family")

    execute("""
    INSERT INTO conversation_members
        (conversation_id, user_id, inserted_at, updated_at)
      SELECT c.id, fm.user_id, fm.inserted_at, now()
        FROM family_memberships fm
        JOIN conversations c
          ON c.family_id = fm.family_id AND c.conversation_type = 'family'
    """)

    # Backfilled rows joined before any message they can see was written.
    execute("""
    ALTER TABLE conversation_members DISABLE TRIGGER conversation_members_only_role_changes
    """)

    execute("""
    UPDATE conversation_members SET joined_seq = 1 WHERE conversation_type = 'family'
    """)

    execute("""
    ALTER TABLE conversation_members ENABLE TRIGGER conversation_members_only_role_changes
    """)

    execute("""
    CREATE FUNCTION families_add_family_conversation() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO conversations
          (id, family_id, conversation_type, metadata, inserted_at, updated_at)
        VALUES (gen_random_uuid(), NEW.id, 'family', '{}', now(), now());
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER families_add_family_conversation
      AFTER INSERT ON families
      FOR EACH ROW EXECUTE FUNCTION families_add_family_conversation();
    """)

    execute("""
    CREATE FUNCTION family_memberships_join_family_conversation() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO conversation_members
          (conversation_id, user_id, inserted_at, updated_at)
        SELECT c.id, NEW.user_id, now(), now()
          FROM conversations c
          WHERE c.family_id = NEW.family_id AND c.conversation_type = 'family';
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER family_memberships_join_family_conversation
      AFTER INSERT ON family_memberships
      FOR EACH ROW EXECUTE FUNCTION family_memberships_join_family_conversation();
    """)

    # Checked at commit: the family conversation exists while its family
    # does, and its members are the family's members.
    execute("""
    CREATE FUNCTION family_conversation_matches_family(family uuid)
    RETURNS void LANGUAGE plpgsql AS $$
    DECLARE
      conv uuid;
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM families WHERE id = family) THEN
        RETURN;
      END IF;

      SELECT id INTO conv FROM conversations
        WHERE family_id = family AND conversation_type = 'family';

      IF NOT FOUND THEN
        RAISE EXCEPTION 'every family has a family conversation'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'family_conversation_matches_family';
      END IF;

      IF EXISTS (
        SELECT user_id FROM family_memberships WHERE family_id = family
        EXCEPT
        SELECT user_id FROM conversation_members WHERE conversation_id = conv
      ) THEN
        RAISE EXCEPTION 'the family conversation''s members are the family''s members'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'family_conversation_matches_family';
      END IF;
    END;
    $$;
    """)

    execute("""
    CREATE FUNCTION conversations_family_conversation_kept() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF OLD.conversation_type = 'family' THEN
        PERFORM family_conversation_matches_family(OLD.family_id);
      END IF;
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE CONSTRAINT TRIGGER conversations_family_conversation_kept
      AFTER UPDATE OR DELETE ON conversations
      DEFERRABLE INITIALLY DEFERRED
      FOR EACH ROW EXECUTE FUNCTION conversations_family_conversation_kept();
    """)

    execute("""
    CREATE FUNCTION conversation_members_family_kept() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF OLD.conversation_type = 'family' THEN
        PERFORM family_conversation_matches_family(OLD.family_id);
      END IF;
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE CONSTRAINT TRIGGER conversation_members_family_kept
      AFTER DELETE ON conversation_members
      DEFERRABLE INITIALLY DEFERRED
      FOR EACH ROW EXECUTE FUNCTION conversation_members_family_kept();
    """)

    # Roster (ADR 013): the family conversation's member rows bump it now,
    # so the family-derived path goes.
    execute("DROP TRIGGER family_memberships_roster_bump ON family_memberships")
    execute("DROP FUNCTION family_memberships_roster_bump()")
    execute("DROP FUNCTION roster_conversations_of_family(uuid)")

    execute("""
    CREATE OR REPLACE FUNCTION roster_conversations_of_user(member uuid)
    RETURNS uuid[] AS $$
      SELECT coalesce(array_agg(m.conversation_id), '{}')
        FROM conversation_members m
        WHERE m.user_id = member;
    $$ LANGUAGE sql STABLE;
    """)
  end

  def down do
    raise Ecto.MigrationError,
      message:
        "family conversation members cannot be moved back to a derived " <>
          "list; restore from a backup"
  end
end
