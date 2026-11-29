defmodule Famichat.Repo.Migrations.EnforceConversationLogRules do
  use Ecto.Migration

  # The rules of the conversation log (ADR 013). The database enforces them,
  # because a check in the application reads at READ COMMITTED and two senders
  # can both pass it.
  #
  #   1. A commit for epoch e is accepted only when the conversation is at
  #      epoch e (a conversation without an MLS group counts as epoch 0).
  #      Accepting it moves the conversation to epoch e + 1 in the same
  #      statement. So a conversation accepts one commit for each epoch.
  #   2. An application message for epoch e is accepted only when the
  #      conversation is at epoch e.
  #   3. An application message is rejected while a removal is open: a device
  #      that the log says is in the group is revoked in `user_devices`. A
  #      device is in the group when it sent the first commit (epoch 0) or an
  #      accepted commit lists it in `welcome_device_ids`, and no commit at or
  #      after that one lists it in `removed_device_ids`. Commits are still
  #      accepted, because a commit is how a member closes the gap.
  #   4. A plain row is rejected once the conversation has a `security_epoch`.
  #      TEMPORARY: this rule goes away with the plain text path (phase 3).
  #
  # Every rejection raises SQLSTATE 'MLS01' with the message
  # 'conversation log entry is stale'. DETAIL names the rule, for logs only:
  # 'commit_epoch_mismatch', 'application_epoch_mismatch', 'removal_open',
  # 'plain_text_in_mls_conversation'. The application maps the SQLSTATE to one
  # error, `stale` (`Famichat.Chat.ConversationLog`).
  #
  # Locks. The function locks the conversation row (FOR NO KEY UPDATE) before
  # it reads `security_epoch`, so that all inserts into one conversation run
  # one after another and each one sees the epoch that the one before it left.
  # FOR NO KEY UPDATE is the lock an UPDATE of `security_epoch` takes anyway,
  # and it does not block the FOR KEY SHARE lock of the foreign key check of
  # another insert.
  #
  # Lock order. `messages_assign_seq` (migration 20260308100001) locks the
  # conversation's row in `conversation_summaries`. PostgreSQL fires the
  # BEFORE INSERT triggers of a table in the order of their names, and
  # `messages_accept_log_entry` sorts before `messages_assign_seq`. So every
  # insert into `messages` locks first the `conversations` row, then the
  # `conversation_summaries` row: parent before child. A transaction that
  # updates a conversation and then inserts a message takes the locks in the
  # same order, so it cannot deadlock with a concurrent insert. Do not rename
  # either trigger without keeping this order.
  def up do
    execute("""
    CREATE OR REPLACE FUNCTION messages_accept_log_entry()
    RETURNS TRIGGER AS $$
    DECLARE
      current_epoch bigint;
      revoked_member text;
    BEGIN
      SELECT security_epoch INTO current_epoch
        FROM conversations
        WHERE id = NEW.conversation_id
        FOR NO KEY UPDATE;

      -- No such conversation: the foreign key rejects the row.
      IF NOT FOUND THEN
        RETURN NEW;
      END IF;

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

        -- Rule 3. `member` is each device the log has added, with the
        -- position of the latest commit that added it.
        SELECT member.device_id INTO revoked_member
          FROM (
            SELECT added.device_id, max(added.message_seq) AS added_seq
              FROM (
                SELECT unnest(c.welcome_device_ids) AS device_id, c.message_seq
                  FROM messages c
                  WHERE c.conversation_id = NEW.conversation_id
                    AND c.kind = 'commit'
                UNION ALL
                SELECT c.sender_device_id, c.message_seq
                  FROM messages c
                  WHERE c.conversation_id = NEW.conversation_id
                    AND c.kind = 'commit'
                    AND c.epoch = 0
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
    """)

    execute("""
    CREATE TRIGGER messages_accept_log_entry
    BEFORE INSERT ON messages
    FOR EACH ROW
    EXECUTE FUNCTION messages_accept_log_entry();
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS messages_accept_log_entry ON messages;")
    execute("DROP FUNCTION IF EXISTS messages_accept_log_entry();")
  end
end
