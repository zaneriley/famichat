defmodule Famichat.Repo.Migrations.MembershipEvents do
  @moduledoc """
  A change to a group's members is a row of the conversation log (MEM-05).

  The database writes the row, so no path that changes members can skip it:

    * A new member row writes one `added` row.
    * A removed member row writes one `removed` row when another person
      removed it, and one `left` row when the person left. A cascade (the
      person left the family) is `left` too.

  The row has kind `system`, the person it is about in `subject_id`, and the
  person who made the change in `sender_id` (the subject when the person left
  or the change came from a cascade). It has no MLS content. It takes the next
  seq like every other row, so the order of events is the log order. An
  `added` row takes the member's `joined_seq`, so the new member reads it.

  `Famichat.Chat.Membership` names the person who makes the change with the
  transaction setting `famichat.actor`.

  No row is written when the conversation or the person is being deleted:
  nobody is left to read it, and the foreign keys would refuse it.
  """
  use Ecto.Migration

  def up do
    alter table(:messages) do
      add :event, :string
      add :subject_id, references(:users, type: :binary_id, on_delete: :delete_all)
    end

    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_valid")
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_shape")

    create constraint(:messages, :messages_kind_valid,
             check: "kind IN ('plain', 'application', 'commit', 'system')"
           )

    # As in 20261130100000, plus a system row: no MLS field, no plain text,
    # an event and its subject. Only a system row has an event.
    create constraint(:messages, :messages_kind_shape,
             check: """
             (
               kind = 'plain'
               AND ciphertext IS NULL
               AND epoch IS NULL
             )
             OR
             (
               kind IN ('application', 'commit')
               AND ciphertext IS NOT NULL
               AND epoch IS NOT NULL
               AND epoch >= 0
               AND sender_device_id IS NOT NULL
               AND client_message_id IS NOT NULL
               AND content IS NULL
               AND media_url IS NULL
             )
             OR
             (
               kind = 'system'
               AND ciphertext IS NULL
               AND epoch IS NULL
               AND sender_device_id IS NULL
               AND client_message_id IS NULL
               AND content IS NULL
               AND media_url IS NULL
             )
             """
           )

    create constraint(:messages, :messages_system_fields,
             check: """
             (kind = 'system') = (event IS NOT NULL)
             AND (kind = 'system') = (subject_id IS NOT NULL)
             AND (event IS NULL OR event IN ('added', 'removed', 'left'))
             """
           )

    create index(:messages, [:subject_id], where: "subject_id IS NOT NULL")

    execute("""
    CREATE FUNCTION conversation_members_write_event() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      member conversation_members;
      actor uuid := nullif(current_setting('famichat.actor', true), '')::uuid;
      event text;
    BEGIN
      IF TG_OP = 'INSERT' THEN
        member := NEW;
        event := 'added';
      ELSE
        member := OLD;
        event := CASE
          WHEN actor IS NULL OR actor = OLD.user_id THEN 'left'
          ELSE 'removed'
        END;
      END IF;

      IF member.conversation_type <> 'group' THEN
        RETURN NULL;
      END IF;

      actor := coalesce(actor, member.user_id);

      IF NOT EXISTS (SELECT 1 FROM conversations WHERE id = member.conversation_id)
         OR NOT EXISTS (SELECT 1 FROM users WHERE id = member.user_id)
         OR NOT EXISTS (SELECT 1 FROM users WHERE id = actor) THEN
        RETURN NULL;
      END IF;

      -- message_type is a retired column that is still NOT NULL.
      INSERT INTO messages
          (id, conversation_id, sender_id, kind, event, subject_id,
           message_type, inserted_at, updated_at)
        VALUES
          (gen_random_uuid(), member.conversation_id, actor, 'system', event,
           member.user_id, 'text', now(), now());

      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER conversation_members_write_event
      AFTER INSERT OR DELETE ON conversation_members
      FOR EACH ROW EXECUTE FUNCTION conversation_members_write_event();
    """)
  end

  def down do
    execute("DROP TRIGGER conversation_members_write_event ON conversation_members")
    execute("DROP FUNCTION conversation_members_write_event()")
    execute("DELETE FROM messages WHERE kind = 'system'")
    drop constraint(:messages, :messages_system_fields)
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_shape")
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_valid")

    create constraint(:messages, :messages_kind_valid,
             check: "kind IN ('plain', 'application', 'commit')"
           )

    create constraint(:messages, :messages_kind_shape,
             check: """
             (
               kind = 'plain'
               AND ciphertext IS NULL
               AND epoch IS NULL
             )
             OR
             (
               kind IN ('application', 'commit')
               AND ciphertext IS NOT NULL
               AND epoch IS NOT NULL
               AND epoch >= 0
               AND sender_device_id IS NOT NULL
               AND client_message_id IS NOT NULL
               AND content IS NULL
               AND media_url IS NULL
             )
             """
           )

    drop index(:messages, [:subject_id], where: "subject_id IS NOT NULL")

    alter table(:messages) do
      remove :subject_id
      remove :event
    end
  end
end
