defmodule Famichat.Repo.Migrations.RefusePlainText do
  @moduledoc """
  The server takes no message text (E2E slice 5). Every new message is an
  MLS application message that the client core encrypted.

  The constraint is NOT VALID: Postgres checks it on each insert and update,
  and not on the rows that are already there. Plain rows written before
  encryption stay readable until they are erased (unsend, close, or the
  retention cap). An erase makes a tombstone, which the constraint allows. No
  update makes a new plain row, because a log entry changes only to a
  tombstone (`messages_only_erase`).
  """
  use Ecto.Migration

  def up do
    execute("""
    ALTER TABLE messages
      ADD CONSTRAINT messages_no_plain_text CHECK (kind <> 'plain') NOT VALID
    """)
  end

  def down do
    execute("ALTER TABLE messages DROP CONSTRAINT messages_no_plain_text")
  end
end
