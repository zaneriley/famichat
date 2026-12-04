defmodule Famichat.Repo.Migrations.DropRetiredMessageColumns do
  @moduledoc """
  Drops the five retired `messages` columns: `message_type`, `media_url`,
  `status`, `timestamp` and `metadata`. They came from the first chat model.
  What a message holds is now a message event inside the encrypted bytes
  (`docs/ia-lexicon.md`), so the server never reads or writes them.

  Two database objects named a retired column and are replaced:

    * `messages_kind_shape` checked `media_url IS NULL`.
    * `conversation_members_write_event()` set `message_type` because the
      column was NOT NULL.

  `down` brings back empty columns with their old defaults; the values are
  gone.
  """
  use Ecto.Migration

  def up do
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_shape")
    execute("ALTER TABLE messages DROP CONSTRAINT IF EXISTS messages_media_url_length")

    alter table(:messages) do
      remove :message_type
      remove :media_url
      remove :status
      remove :timestamp
      remove :metadata
    end

    create constraint(:messages, :messages_kind_shape, check: kind_shape(false))

    execute(write_event_function(false))
  end

  def down do
    execute("ALTER TABLE messages DROP CONSTRAINT messages_kind_shape")

    alter table(:messages) do
      add :message_type, :string, null: false, default: "text"
      add :media_url, :text
      add :status, :string, null: false, default: "sent"
      add :timestamp, :utc_datetime_usec
      add :metadata, :map, default: %{}
    end

    execute("ALTER TABLE messages ALTER COLUMN message_type DROP DEFAULT")

    execute(
      "ALTER TABLE messages ADD CONSTRAINT messages_media_url_length CHECK (char_length(media_url) <= 2048)"
    )

    create constraint(:messages, :messages_kind_shape, check: kind_shape(true))

    execute(write_event_function(true))
  end

  defp kind_shape(media_url?) do
    media_url = if media_url?, do: "\n      AND media_url IS NULL", else: ""

    """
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
      AND content IS NULL#{media_url}
    )
    OR
    (
      kind = 'system'
      AND ciphertext IS NULL
      AND epoch IS NULL
      AND sender_device_id IS NULL
      AND client_message_id IS NULL
      AND content IS NULL#{media_url}
    )
    """
  end

  # Same body as in 20261208100000, without `message_type` in the INSERT
  # (`down` puts it back).
  defp write_event_function(message_type?) do
    {column, value} =
      if message_type?, do: {",\n       message_type", ", 'text'"}, else: {"", ""}

    """
    CREATE OR REPLACE FUNCTION conversation_members_write_event() RETURNS trigger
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

      INSERT INTO messages
          (id, conversation_id, sender_id, kind, event, subject_id#{column},
           inserted_at, updated_at)
        VALUES
          (gen_random_uuid(), member.conversation_id, actor, 'system', event,
           member.user_id#{value}, now(), now());

      RETURN NULL;
    END;
    $$;
    """
  end
end
