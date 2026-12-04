defmodule Famichat.Repo.Migrations.ReadCursorStartsAtJoin do
  @moduledoc """
  A member reads only the messages from when they joined (MEM-06), so the
  messages before that are not unread for them. When a member row is
  inserted, the database moves the person's read cursor up to the message
  before `joined_seq`. The cursor never moves back.
  """
  use Ecto.Migration

  def up do
    execute("""
    CREATE FUNCTION conversation_members_start_read_cursor() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO user_read_cursors (user_id, conversation_id, last_acked_seq, updated_at)
        VALUES (NEW.user_id, NEW.conversation_id, NEW.joined_seq - 1, now())
        ON CONFLICT (user_id, conversation_id) DO UPDATE
          SET last_acked_seq = GREATEST(user_read_cursors.last_acked_seq,
                                        EXCLUDED.last_acked_seq),
              updated_at = EXCLUDED.updated_at;
      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER conversation_members_start_read_cursor
      AFTER INSERT ON conversation_members
      FOR EACH ROW EXECUTE FUNCTION conversation_members_start_read_cursor();
    """)
  end

  def down do
    execute("DROP TRIGGER conversation_members_start_read_cursor ON conversation_members")
    execute("DROP FUNCTION conversation_members_start_read_cursor()")
  end
end
