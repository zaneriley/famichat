defmodule Famichat.Repo.Migrations.EraseLogEntries do
  @moduledoc """
  The server erases a log entry (ADR 014): the row becomes a `tombstone`
  that keeps its id, conversation, seq, time and client message id, and
  nothing else. No bytes, no sender, no device, no size.

  The client message id is a random id that the sending device chose. It
  stays so that a retry of an erased message is a repeat and not a new
  message: a client message id is now unique per conversation, not per
  sender, so the database refuses the second insert whoever sends it.

    * A log entry never changes, except to become a tombstone. A tombstone
      never changes again. (`messages_only_erase`)
    * A message (`plain` or `application`) is erased by its sender: unsend
      (MSG-09). The sender is the person in `famichat.actor`.
    * Any entry is erased when its conversation is closed (CNV-11). Closing
      a group erases every entry before the `closed` row, in the same
      transaction as the close.

  Other reasons to erase (delivered to every device, past the cap) come
  with RET-01 and RET-02 and add a case to `messages_only_erase`.
  """
  use Ecto.Migration

  @erased """
  kind = 'tombstone'
  AND content IS NULL
  AND ciphertext IS NULL
  AND epoch IS NULL
  AND sender_id IS NULL
  AND sender_device_id IS NULL
  AND event IS NULL
  AND subject_id IS NULL
  """

  @shape """
  (
    kind = 'plain'
    AND sender_id IS NOT NULL
    AND ciphertext IS NULL
    AND epoch IS NULL
  )
  OR
  (
    kind IN ('application', 'commit')
    AND sender_id IS NOT NULL
    AND ciphertext IS NOT NULL
    AND epoch IS NOT NULL
    AND epoch >= 0
    AND sender_device_id IS NOT NULL
    AND client_message_id IS NOT NULL
    AND content IS NULL
  )
  OR
  (
    kind = 'system'
    AND sender_id IS NOT NULL
    AND ciphertext IS NULL
    AND epoch IS NULL
    AND sender_device_id IS NULL
    AND client_message_id IS NULL
    AND content IS NULL
  )
  OR
  (
  #{@erased}
  )
  """

  @old_shape """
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
  )
  OR
  (
    kind = 'system'
    AND ciphertext IS NULL
    AND epoch IS NULL
    AND sender_device_id IS NULL
    AND client_message_id IS NULL
    AND content IS NULL
  )
  """

  def up do
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_valid")
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_shape")

    create constraint(:messages, :messages_kind_valid,
             check: "kind IN ('plain', 'application', 'commit', 'system', 'tombstone')"
           )

    execute("ALTER TABLE messages ALTER COLUMN sender_id DROP NOT NULL")
    client_message_id_index([:conversation_id, :client_message_id])
    create constraint(:messages, :messages_kind_shape, check: @shape)

    execute("""
    CREATE FUNCTION messages_only_erase() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      actor text := nullif(current_setting('famichat.actor', true), '');
      closed timestamptz;
    BEGIN
      IF OLD.kind = 'tombstone' THEN
        RAISE EXCEPTION 'a tombstone never changes'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'messages_only_erase';
      END IF;

      IF NEW.kind <> 'tombstone'
         OR (NEW.id, NEW.conversation_id, NEW.message_seq, NEW.inserted_at)
            IS DISTINCT FROM
            (OLD.id, OLD.conversation_id, OLD.message_seq, OLD.inserted_at) THEN
        RAISE EXCEPTION 'a log entry changes only to a tombstone'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'messages_only_erase';
      END IF;

      SELECT closed_at INTO closed
        FROM conversations WHERE id = OLD.conversation_id;

      IF closed IS NULL
         AND NOT (
           OLD.kind IN ('plain', 'application')
           AND actor IS NOT DISTINCT FROM OLD.sender_id::text
         ) THEN
        RAISE EXCEPTION 'only the sender erases a message of an open conversation'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'messages_only_erase';
      END IF;

      RETURN NEW;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER messages_only_erase
      BEFORE UPDATE ON messages
      FOR EACH ROW EXECUTE FUNCTION messages_only_erase();
    """)

    # The one erase statement: the entries of `conversation` with seq from
    # `first` to `last`. Every reason to erase calls it.
    execute("""
    CREATE FUNCTION messages_erase(conversation uuid, first bigint, last bigint)
    RETURNS integer
    LANGUAGE sql AS $$
      WITH erased AS (
        UPDATE messages
          SET kind = 'tombstone', content = NULL, ciphertext = NULL,
              epoch = NULL, sender_id = NULL, sender_device_id = NULL,
              event = NULL, subject_id = NULL,
              welcome = NULL, welcome_device_ids = ARRAY[]::varchar[],
              removed_device_ids = ARRAY[]::varchar[], updated_at = inserted_at
          WHERE conversation_id = conversation
            AND message_seq BETWEEN first AND last
            AND kind <> 'tombstone'
          RETURNING 1
      )
      SELECT count(*)::integer FROM erased;
    $$;
    """)

    # The close erases every entry before the closed row.
    execute("""
    CREATE FUNCTION conversations_erase_on_close() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM messages_erase(
        NEW.id,
        1,
        (SELECT message_seq FROM messages
           WHERE conversation_id = NEW.id AND event = 'closed') - 1
      );
      RETURN NULL;
    END;
    $$;
    """)

    # Named to sort after conversations_write_event, which writes the closed
    # row: PostgreSQL runs AFTER triggers of one event in name order.
    execute("""
    CREATE TRIGGER conversations_zz_erase_on_close
      AFTER UPDATE ON conversations
      FOR EACH ROW
      WHEN (OLD.closed_at IS NULL AND NEW.closed_at IS NOT NULL)
      EXECUTE FUNCTION conversations_erase_on_close();
    """)
  end

  def down do
    execute("DROP TRIGGER conversations_zz_erase_on_close ON conversations")
    execute("DROP FUNCTION conversations_erase_on_close()")
    execute("DROP FUNCTION messages_erase(uuid, bigint, bigint)")
    execute("DROP TRIGGER messages_only_erase ON messages")
    execute("DROP FUNCTION messages_only_erase()")
    execute("DELETE FROM messages WHERE kind = 'tombstone'")
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_shape")
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_valid")
    execute("ALTER TABLE messages ALTER COLUMN sender_id SET NOT NULL")
    client_message_id_index([:conversation_id, :sender_id, :client_message_id])

    create constraint(:messages, :messages_kind_valid,
             check: "kind IN ('plain', 'application', 'commit', 'system')"
           )

    create constraint(:messages, :messages_kind_shape, check: @old_shape)
  end

  defp client_message_id_index(columns) do
    drop index(:messages, [:conversation_id, :sender_id, :client_message_id],
           name: :messages_client_message_id_index
         )

    create unique_index(:messages, columns,
             name: :messages_client_message_id_index,
             where: "client_message_id IS NOT NULL"
           )
  end
end
