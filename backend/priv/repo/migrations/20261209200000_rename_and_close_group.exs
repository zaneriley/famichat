defmodule Famichat.Repo.Migrations.RenameAndCloseGroup do
  @moduledoc """
  An admin renames a group (CNV-07) or closes it (CNV-11). Each is one
  system row of the log (MEM-05), written by the database, so no path that
  changes the name or closes the group can skip it.

    * A change to `metadata->>'name'` of a group writes one `renamed` row.
    * Setting `closed_at` writes one `closed` row. A group closes one time:
      `closed_at` never changes again.
    * The row's sender is the person in the transaction setting
      `famichat.actor` (`Famichat.Chat.Membership.acting/2`). A rename or
      close without one is refused: it would have no sender.
    * Neither row has a subject: it is about the group, not a person.

  After the `closed` row, the log of the conversation takes only `left` rows
  (a person leaves, or leaves the family). `messages_accept_log_entry` checks
  this under the conversation row lock that every log entry takes, so an
  entry that races the close is either before the `closed` row or refused.
  A refusal raises SQLSTATE `CLS01`.

  The name of a group is 1 to 100 characters and not only spaces.
  """
  use Ecto.Migration

  @member_events "('added', 'removed', 'left')"
  @events "('added', 'removed', 'left', 'renamed', 'closed')"

  def up do
    alter table(:conversations) do
      add :closed_at, :utc_datetime_usec
    end

    create constraint(:conversations, :conversations_only_groups_close,
             check: "closed_at IS NULL OR conversation_type = 'group'"
           )

    # NOT VALID: a group named before this rule keeps its name until it is
    # renamed.
    execute("""
    ALTER TABLE conversations ADD CONSTRAINT conversations_group_name
      CHECK (
        conversation_type <> 'group'
        OR (
          char_length(metadata->>'name') BETWEEN 1 AND 100
          AND btrim(metadata->>'name') <> ''
        )
      ) NOT VALID
    """)

    drop constraint(:messages, :messages_system_fields)

    # A member event is about a person; a rename or close is about the group.
    create constraint(:messages, :messages_system_fields,
             check: """
             (kind = 'system') = (event IS NOT NULL)
             AND (event IS NULL OR event IN #{@events})
             AND coalesce(event IN #{@member_events}, false) = (subject_id IS NOT NULL)
             """
           )

    create unique_index(:messages, [:conversation_id],
             where: "event = 'closed'",
             name: :messages_one_close
           )

    execute("""
    CREATE FUNCTION conversations_write_event() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      actor uuid := nullif(current_setting('famichat.actor', true), '')::uuid;
    BEGIN
      IF OLD.closed_at IS NOT NULL
         AND NEW.closed_at IS DISTINCT FROM OLD.closed_at THEN
        RAISE EXCEPTION 'conversation is closed'
          USING ERRCODE = 'CLS01', DETAIL = 'closed_is_final';
      END IF;

      IF NEW.conversation_type <> 'group' THEN
        RETURN NULL;
      END IF;

      IF actor IS NULL THEN
        RAISE EXCEPTION 'a rename or close needs famichat.actor';
      END IF;

      -- message_type is a retired column that is still NOT NULL.
      IF OLD.metadata->>'name' IS DISTINCT FROM NEW.metadata->>'name' THEN
        INSERT INTO messages
            (id, conversation_id, sender_id, kind, event, message_type,
             inserted_at, updated_at)
          VALUES
            (gen_random_uuid(), NEW.id, actor, 'system', 'renamed', 'text',
             now(), now());
      END IF;

      IF OLD.closed_at IS NULL AND NEW.closed_at IS NOT NULL THEN
        INSERT INTO messages
            (id, conversation_id, sender_id, kind, event, message_type,
             inserted_at, updated_at)
          VALUES
            (gen_random_uuid(), NEW.id, actor, 'system', 'closed', 'text',
             now(), now());
      END IF;

      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER conversations_write_event
      AFTER UPDATE ON conversations
      FOR EACH ROW
      WHEN (
        OLD.metadata->>'name' IS DISTINCT FROM NEW.metadata->>'name'
        OR OLD.closed_at IS DISTINCT FROM NEW.closed_at
      )
      EXECUTE FUNCTION conversations_write_event();
    """)

    execute(accept_log_entry(closed_rule: true))
  end

  def down do
    execute(accept_log_entry(closed_rule: false))
    execute("DROP TRIGGER conversations_write_event ON conversations")
    execute("DROP FUNCTION conversations_write_event()")
    execute("DELETE FROM messages WHERE event IN ('renamed', 'closed')")
    drop index(:messages, [:conversation_id], name: :messages_one_close)
    drop constraint(:messages, :messages_system_fields)

    create constraint(:messages, :messages_system_fields,
             check: """
             (kind = 'system') = (event IS NOT NULL)
             AND (kind = 'system') = (subject_id IS NOT NULL)
             AND (event IS NULL OR event IN #{@member_events})
             """
           )

    execute("ALTER TABLE conversations DROP CONSTRAINT conversations_group_name")
    drop constraint(:conversations, :conversations_only_groups_close)

    alter table(:conversations) do
      remove :closed_at
    end
  end

  # As in 20261202100001, plus rule 5 when `closed_rule` is true.
  defp accept_log_entry(closed_rule: closed_rule) do
    {declare_closed, select_closed, rule_5} =
      if closed_rule do
        {"closed timestamp;", ", closed_at",
         """
              -- Rule 5. A closed conversation takes no new entry but a
              -- person leaving (and its own `closed` row).
              IF closed IS NOT NULL
                 AND NOT (NEW.kind = 'system' AND NEW.event IN ('left', 'closed')) THEN
                RAISE EXCEPTION 'conversation is closed'
                  USING ERRCODE = 'CLS01', DETAIL = 'closed';
              END IF;
         """}
      else
        {"", "", ""}
      end

    """
    CREATE OR REPLACE FUNCTION messages_accept_log_entry()
    RETURNS TRIGGER AS $$
    DECLARE
      current_epoch bigint;
      revoked_member text;
      group_start bigint;
      #{declare_closed}
    BEGIN
      SELECT security_epoch#{select_closed} INTO current_epoch#{if closed_rule, do: ", closed", else: ""}
        FROM conversations
        WHERE id = NEW.conversation_id
        FOR NO KEY UPDATE;

      -- No such conversation: the foreign key rejects the row.
      IF NOT FOUND THEN
        RETURN NEW;
      END IF;
    #{rule_5}
      IF NEW.kind = 'plain' THEN
        -- Rule 4.
        IF current_epoch IS NOT NULL THEN
          RAISE EXCEPTION 'conversation log entry is stale'
            USING ERRCODE = 'MLS01', DETAIL = 'plain_text_in_mls_conversation';
        END IF;

      ELSIF NEW.kind = 'commit' THEN
        -- Rule 1.
        IF NEW.epoch IS DISTINCT FROM COALESCE(current_epoch, 0) THEN
          RAISE EXCEPTION 'conversation log entry is stale'
            USING ERRCODE = 'MLS01', DETAIL = 'commit_epoch_mismatch';
        END IF;

        UPDATE conversations
          SET security_epoch = NEW.epoch + 1
          WHERE id = NEW.conversation_id;

      ELSIF NEW.kind = 'application' THEN
        -- Rule 2.
        IF current_epoch IS NULL OR NEW.epoch IS DISTINCT FROM current_epoch THEN
          RAISE EXCEPTION 'conversation log entry is stale'
            USING ERRCODE = 'MLS01', DETAIL = 'application_epoch_mismatch';
        END IF;

        -- Rule 3. Only the current MLS group counts: the commits from the
        -- latest commit for epoch 0 on (a group can start again, see
        -- `Famichat.Chat.ConversationLog`). `member` is each device that
        -- group has added, with the position of the latest commit that
        -- added it.
        SELECT max(c.message_seq) INTO group_start
          FROM messages c
          WHERE c.conversation_id = NEW.conversation_id
            AND c.kind = 'commit'
            AND c.epoch = 0;

        SELECT member.device_id INTO revoked_member
          FROM (
            SELECT added.device_id, max(added.message_seq) AS added_seq
              FROM (
                SELECT unnest(c.welcome_device_ids) AS device_id, c.message_seq
                  FROM messages c
                  WHERE c.conversation_id = NEW.conversation_id
                    AND c.kind = 'commit'
                    AND c.message_seq >= group_start
                UNION ALL
                SELECT c.sender_device_id, c.message_seq
                  FROM messages c
                  WHERE c.conversation_id = NEW.conversation_id
                    AND c.kind = 'commit'
                    AND c.epoch = 0
                    AND c.message_seq = group_start
              ) added
              GROUP BY added.device_id
          ) member
          JOIN user_devices d ON d.device_id = member.device_id
          WHERE d.revoked_at IS NOT NULL
            AND NOT EXISTS (
              SELECT 1
                FROM messages r
                WHERE r.conversation_id = NEW.conversation_id
                  AND r.kind = 'commit'
                  AND r.message_seq >= member.added_seq
                  AND member.device_id = ANY (r.removed_device_ids)
            )
          LIMIT 1;

        IF FOUND THEN
          RAISE EXCEPTION 'conversation log entry is stale'
            USING ERRCODE = 'MLS01', DETAIL = 'removal_open';
        END IF;
      END IF;

      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """
  end
end
