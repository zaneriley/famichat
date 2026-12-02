defmodule Famichat.Repo.Migrations.ScopeRemovalRuleToCurrentGroup do
  use Ecto.Migration

  # A conversation's MLS group can start again (ADR 013, "Starting the group
  # again"): when no device of the group is in the roster any more, a roster
  # device sends a new first commit, for epoch 0, with the GroupInfo of the
  # new group. `Famichat.Chat.ConversationLog` decides that under the
  # conversation row lock and clears `security_epoch`, so rule 1 of
  # `messages_accept_log_entry` (migration 20261130100001) accepts the commit
  # for epoch 0.
  #
  # Rule 3 (no message while a revoked device is in the group) read the whole
  # log as one group. Now it reads only the current group: the commits from
  # the latest commit for epoch 0 on. Without this, the revoked devices of
  # the old group would block every message of the new one. Rules 1, 2 and 4
  # do not change.
  def up do
    execute("""
    CREATE OR REPLACE FUNCTION messages_accept_log_entry()
    RETURNS TRIGGER AS $$
    DECLARE
      current_epoch bigint;
      revoked_member text;
      group_start bigint;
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
    """)
  end

  def down do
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
  end
end
