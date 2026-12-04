defmodule Famichat.Repo.Migrations.CreateConversationMembers do
  @moduledoc """
  One table says who is in a direct, group or self conversation, and with
  which role (lexicon: "conversation member"). It replaces
  `conversation_users` (rows) and `group_conversation_privileges` (a second
  row per member that held the role). Family conversations still derive
  their members from `family_memberships`; they move here next.

  The database keeps these rules, so no caller has to:

    * A member row copies its conversation's `family_id` and
      `conversation_type`. A composite foreign key pins both copies, so they
      cannot drift, and a conversation that has members cannot change type or
      family.
    * A member is a member of the conversation's family. Leaving the family
      removes the person from its conversations (MEM-08), through
      `ON DELETE CASCADE` on `(family_id, user_id)`.
    * `role` is `admin` or `member`, and only a group has admins.
    * One self conversation per person.
    * `joined_seq` is the seq of the next log entry when the person joined.
      Only the database sets it; only `role` can change after insert.
    * A direct conversation has at most 2 members, a self conversation at
      most 1, and a group that has members has an admin. When a group's last
      admin leaves, the member who joined first becomes admin.
  """
  use Ecto.Migration

  def up do
    execute("ALTER TABLE conversation_users RENAME TO conversation_members")

    execute(
      "ALTER INDEX conversation_users_conversation_id_user_id_index RENAME TO conversation_members_conversation_id_user_id_index"
    )

    execute(
      "ALTER INDEX conversation_users_user_id_index RENAME TO conversation_members_user_id_index"
    )

    execute(
      "ALTER TABLE conversation_members RENAME CONSTRAINT conversation_users_user_id_fkey TO conversation_members_user_id_fkey"
    )

    execute(
      "ALTER TABLE conversation_members DROP CONSTRAINT conversation_users_conversation_id_fkey"
    )

    execute("DROP TRIGGER conversation_users_roster_bump ON conversation_members")
    execute("DROP FUNCTION conversation_users_roster_bump()")

    alter table(:conversation_members) do
      add :family_id, :uuid
      add :conversation_type, :string
      add :role, :string, null: false, default: "member"
      add :joined_seq, :bigint
    end

    # Backfill. Rows that break the new rules are the states the rules
    # forbid; report and remove them rather than keep them.
    execute("""
    UPDATE conversation_members m
      SET family_id = c.family_id,
          conversation_type = c.conversation_type,
          joined_seq = 1
      FROM conversations c
      WHERE c.id = m.conversation_id
    """)

    execute("""
    DO $$
    DECLARE
      n integer;
    BEGIN
      DELETE FROM conversation_members m
        WHERE m.conversation_type = 'family'
           OR NOT EXISTS (
             SELECT 1 FROM family_memberships fm
               WHERE fm.family_id = m.family_id AND fm.user_id = m.user_id
           );
      GET DIAGNOSTICS n = ROW_COUNT;
      RAISE NOTICE 'conversation_members: removed % rows outside the rules', n;
    END $$;
    """)

    execute("""
    UPDATE conversation_members m
      SET role = 'admin'
      FROM group_conversation_privileges p
      WHERE p.conversation_id = m.conversation_id
        AND p.user_id = m.user_id
        AND p.role = 'admin'
        AND m.conversation_type = 'group'
    """)

    execute("""
    UPDATE conversation_members m
      SET role = 'admin'
      FROM (
        SELECT DISTINCT ON (conversation_id) conversation_id, user_id
          FROM conversation_members
          WHERE conversation_type = 'group'
          ORDER BY conversation_id, inserted_at, user_id
      ) first_member
      WHERE m.conversation_id = first_member.conversation_id
        AND m.user_id = first_member.user_id
        AND NOT EXISTS (
          SELECT 1 FROM conversation_members a
            WHERE a.conversation_id = m.conversation_id AND a.role = 'admin'
        )
    """)

    drop table(:group_conversation_privileges)

    execute("""
    ALTER TABLE conversation_members
      ALTER COLUMN family_id SET NOT NULL,
      ALTER COLUMN conversation_type SET NOT NULL,
      ALTER COLUMN joined_seq SET NOT NULL
    """)

    create unique_index(:conversations, [:id, :family_id, :conversation_type],
             name: :conversations_id_family_type_index
           )

    execute("""
    ALTER TABLE conversation_members
      ADD CONSTRAINT conversation_members_conversation_fkey
        FOREIGN KEY (conversation_id, family_id, conversation_type)
        REFERENCES conversations (id, family_id, conversation_type)
        ON DELETE CASCADE,
      ADD CONSTRAINT conversation_members_family_member_fkey
        FOREIGN KEY (family_id, user_id)
        REFERENCES family_memberships (family_id, user_id)
        ON DELETE CASCADE,
      ADD CONSTRAINT conversation_members_role_check
        CHECK (role IN ('admin', 'member')),
      ADD CONSTRAINT conversation_members_admin_only_in_group
        CHECK (conversation_type = 'group' OR role = 'member'),
      ADD CONSTRAINT conversation_members_not_family
        CHECK (conversation_type <> 'family'),
      ADD CONSTRAINT conversation_members_joined_seq_positive
        CHECK (joined_seq >= 1)
    """)

    create unique_index(:conversation_members, [:user_id],
             where: "conversation_type = 'self'",
             name: :conversation_members_one_self_per_person
           )

    # Fill the copies and joined_seq. The conversation row is locked first,
    # the same lock and order as messages_accept_log_entry, so no log entry
    # can take a seq between reading it and committing.
    execute("""
    CREATE FUNCTION conversation_members_before_insert() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      SELECT c.family_id, c.conversation_type
        INTO NEW.family_id, NEW.conversation_type
        FROM conversations c
        WHERE c.id = NEW.conversation_id
        FOR NO KEY UPDATE;

      SELECT coalesce(s.latest_message_seq, 0) + 1
        INTO NEW.joined_seq
        FROM (SELECT NEW.conversation_id AS id) c
        LEFT JOIN conversation_summaries s ON s.conversation_id = c.id;

      RETURN NEW;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER conversation_members_before_insert
      BEFORE INSERT ON conversation_members
      FOR EACH ROW EXECUTE FUNCTION conversation_members_before_insert();
    """)

    execute("""
    CREATE FUNCTION conversation_members_only_role_changes() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF (NEW.conversation_id, NEW.user_id, NEW.family_id,
          NEW.conversation_type, NEW.joined_seq)
         IS DISTINCT FROM
         (OLD.conversation_id, OLD.user_id, OLD.family_id,
          OLD.conversation_type, OLD.joined_seq) THEN
        RAISE EXCEPTION 'only a conversation member''s role can change'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'conversation_members_only_role_changes';
      END IF;
      RETURN NEW;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER conversation_members_only_role_changes
      BEFORE UPDATE ON conversation_members
      FOR EACH ROW EXECUTE FUNCTION conversation_members_only_role_changes();
    """)

    # When a group's last admin leaves, the member who joined first takes
    # over. A write-time rule, so a group is never left with no admin.
    execute("""
    CREATE FUNCTION conversation_members_keep_an_admin() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF OLD.role = 'admin'
         AND EXISTS (SELECT 1 FROM conversations WHERE id = OLD.conversation_id)
         AND NOT EXISTS (
           SELECT 1 FROM conversation_members
             WHERE conversation_id = OLD.conversation_id AND role = 'admin'
         ) THEN
        UPDATE conversation_members
          SET role = 'admin'
          WHERE (conversation_id, user_id) = (
            SELECT conversation_id, user_id FROM conversation_members
              WHERE conversation_id = OLD.conversation_id
              ORDER BY joined_seq, inserted_at, user_id
              LIMIT 1
          );
      END IF;
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER conversation_members_keep_an_admin
      AFTER DELETE ON conversation_members
      FOR EACH ROW EXECUTE FUNCTION conversation_members_keep_an_admin();
    """)

    # Checked at commit, so a transaction can pass through an in-between
    # state (promote one admin, then demote another).
    execute("""
    CREATE FUNCTION conversation_members_shape() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      conv uuid := coalesce(NEW.conversation_id, OLD.conversation_id);
      kind text;
      members integer;
      admins integer;
    BEGIN
      SELECT conversation_type INTO kind
        FROM conversations WHERE id = conv FOR NO KEY UPDATE;

      IF NOT FOUND THEN
        RETURN NULL;
      END IF;

      SELECT count(*), count(*) FILTER (WHERE role = 'admin')
        INTO members, admins
        FROM conversation_members WHERE conversation_id = conv;

      IF kind = 'direct' AND members > 2 THEN
        RAISE EXCEPTION 'a direct conversation has at most 2 members'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'conversation_members_shape';
      ELSIF kind = 'self' AND members > 1 THEN
        RAISE EXCEPTION 'a self conversation has 1 member'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'conversation_members_shape';
      ELSIF kind = 'group' AND members > 0 AND admins = 0 THEN
        RAISE EXCEPTION 'a group with members has an admin'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'conversation_members_shape';
      END IF;

      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE CONSTRAINT TRIGGER conversation_members_shape
      AFTER INSERT OR UPDATE OR DELETE ON conversation_members
      DEFERRABLE INITIALLY DEFERRED
      FOR EACH ROW EXECUTE FUNCTION conversation_members_shape();
    """)

    # Roster (ADR 013): the same bump, on the renamed table. A row's
    # conversation cannot change, so only insert and delete bump.
    execute("""
    CREATE FUNCTION conversation_members_roster_bump() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM roster_bump(ARRAY[coalesce(NEW.conversation_id, OLD.conversation_id)]);
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER conversation_members_roster_bump
      AFTER INSERT OR DELETE ON conversation_members
      FOR EACH ROW EXECUTE FUNCTION conversation_members_roster_bump();
    """)

    execute("""
    CREATE OR REPLACE FUNCTION roster_conversations_of_user(member uuid)
    RETURNS uuid[] AS $$
      SELECT coalesce(array_agg(DISTINCT id), '{}')
        FROM (
          SELECT m.conversation_id AS id
            FROM conversation_members m
            WHERE m.user_id = member
          UNION
          SELECT c.id
            FROM conversations c
            JOIN family_memberships fm ON fm.family_id = c.family_id
            WHERE c.conversation_type = 'family' AND fm.user_id = member
        ) ids;
    $$ LANGUAGE sql STABLE;
    """)
  end

  def down do
    raise Ecto.MigrationError,
      message:
        "conversation_members cannot be split back into conversation_users " <>
          "and group_conversation_privileges; restore from a backup"
  end
end
