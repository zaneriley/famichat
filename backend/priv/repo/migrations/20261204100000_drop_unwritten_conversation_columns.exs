defmodule Famichat.Repo.Migrations.DropUnwrittenConversationColumns do
  @moduledoc """
  Drops three columns that hold facts nothing reads or keeps true.

    * `conversations.hidden_by_users`: no live route writes it, so it is
      always `[]`. "Archive" comes back as a per-member setting (CNV-08).
    * `conversation_summaries.member_count`: written once at creation, never
      updated or read.
    * `conversation_summaries.conversation_type`: a copy of
      `conversations.conversation_type` that the seq trigger could set to
      `'direct_message'`, a value outside the type list.

  `assign_message_seq` is rewritten without the two summary columns.
  """
  use Ecto.Migration

  def up do
    execute(seq_function(:without_copies))

    alter table(:conversation_summaries) do
      remove :member_count
      remove :conversation_type
    end

    alter table(:conversations) do
      remove :hidden_by_users
    end
  end

  def down do
    alter table(:conversations) do
      add :hidden_by_users, {:array, :binary_id}, null: false, default: []
    end

    execute(
      "CREATE INDEX conversations_hidden_by_users_index ON conversations USING GIN (hidden_by_users)"
    )

    alter table(:conversation_summaries) do
      add :conversation_type, :string, null: false, default: "direct"
      add :member_count, :integer, null: false, default: 0
    end

    execute(seq_function(:with_copies))
  end

  defp seq_function(shape) do
    {columns, values} =
      case shape do
        :without_copies ->
          {"conversation_id, latest_message_seq, last_message_at, inserted_at, updated_at",
           "NEW.conversation_id, 1, NEW.inserted_at, NOW(), NOW()"}

        :with_copies ->
          {"conversation_id, conversation_type, member_count, latest_message_seq, last_message_at, inserted_at, updated_at",
           "NEW.conversation_id, 'direct_message', 1, 1, NEW.inserted_at, NOW(), NOW()"}
      end

    """
    CREATE OR REPLACE FUNCTION assign_message_seq() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      next_seq bigint;
    BEGIN
      SELECT latest_message_seq + 1 INTO next_seq
        FROM conversation_summaries
        WHERE conversation_id = NEW.conversation_id
        FOR UPDATE;

      IF NOT FOUND THEN
        INSERT INTO conversation_summaries (#{columns})
        VALUES (#{values})
        ON CONFLICT (conversation_id) DO UPDATE
          SET latest_message_seq = conversation_summaries.latest_message_seq + 1,
              last_message_at = EXCLUDED.last_message_at,
              updated_at = NOW()
        RETURNING latest_message_seq INTO next_seq;
      ELSE
        UPDATE conversation_summaries
          SET latest_message_seq = next_seq,
              last_message_at = NEW.inserted_at,
              updated_at = NOW()
          WHERE conversation_id = NEW.conversation_id;
      END IF;

      NEW.message_seq := next_seq;
      RETURN NEW;
    END;
    $$;
    """
  end
end
