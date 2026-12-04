defmodule Famichat.Repo.Migrations.MyConversationSettings do
  @moduledoc """
  Per person settings on a conversation (CNV-06): archive (CNV-08), mute
  with an end time (CNV-09) and pin (CNV-10). They live on the person's
  member row, so they go when the person leaves.

    * Only the person changes their own settings: the change needs
      `famichat.actor` equal to the row's `user_id`
      (`Famichat.Chat.Membership.acting/2`). One change is open to any
      writer: archived to not archived. The log does it.
    * A new message (kind `plain` or `application`) unarchives the
      conversation for every member who has not muted it. A mute is in
      effect while `muted_until` is later than now.
    * A conversation is not archived and pinned at the same time.

  The shape rule of `conversation_members` reads only roles and rows, so it
  now runs on a role change, not on every update. A settings change then
  does not lock the conversation row.
  """
  use Ecto.Migration

  def up do
    alter table(:conversation_members) do
      add :archived, :boolean, null: false, default: false
      add :pinned, :boolean, null: false, default: false
      add :muted_until, :utc_datetime_usec
    end

    create constraint(:conversation_members, :conversation_members_archived_or_pinned,
             check: "NOT (archived AND pinned)"
           )

    execute("""
    CREATE FUNCTION conversation_members_own_settings() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF (NEW.pinned, NEW.muted_until) IS DISTINCT FROM
           (OLD.pinned, OLD.muted_until)
         OR (NEW.archived AND NOT OLD.archived) THEN
        IF current_setting('famichat.actor', true) IS DISTINCT FROM
             OLD.user_id::text THEN
          RAISE EXCEPTION 'only the person changes their own settings'
            USING ERRCODE = 'check_violation',
                  CONSTRAINT = 'conversation_members_own_settings';
        END IF;
      END IF;

      RETURN NEW;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER conversation_members_own_settings
      BEFORE UPDATE OF archived, pinned, muted_until ON conversation_members
      FOR EACH ROW EXECUTE FUNCTION conversation_members_own_settings();
    """)

    execute("""
    CREATE FUNCTION messages_unarchive() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE conversation_members
        SET archived = false
        WHERE conversation_id = NEW.conversation_id
          AND archived
          AND (muted_until IS NULL OR muted_until <= now());

      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER messages_unarchive
      AFTER INSERT ON messages
      FOR EACH ROW
      WHEN (NEW.kind IN ('plain', 'application'))
      EXECUTE FUNCTION messages_unarchive();
    """)

    shape_trigger("AFTER INSERT OR DELETE OR UPDATE OF role")
  end

  def down do
    shape_trigger("AFTER INSERT OR UPDATE OR DELETE")
    execute("DROP TRIGGER messages_unarchive ON messages")
    execute("DROP FUNCTION messages_unarchive()")

    execute("DROP TRIGGER conversation_members_own_settings ON conversation_members")

    execute("DROP FUNCTION conversation_members_own_settings()")

    drop constraint(:conversation_members, :conversation_members_archived_or_pinned)

    alter table(:conversation_members) do
      remove :archived
      remove :pinned
      remove :muted_until
    end
  end

  defp shape_trigger(events) do
    execute("DROP TRIGGER conversation_members_shape ON conversation_members")

    execute("""
    CREATE CONSTRAINT TRIGGER conversation_members_shape
      #{events} ON conversation_members
      DEFERRABLE INITIALLY DEFERRED
      FOR EACH ROW EXECUTE FUNCTION conversation_members_shape();
    """)
  end
end
