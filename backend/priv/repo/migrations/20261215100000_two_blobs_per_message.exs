defmodule Famichat.Repo.Migrations.TwoBlobsPerMessage do
  @moduledoc """
  An attachment can have two blobs: the file and its display copy (media
  spec rule R4, ATT-08). So a message names at most two blobs, each once.
  The unique index on `blobs.message_id` becomes a plain index, and the tie
  trigger refuses a third blob for one message (BLB03), so the rule holds
  in the database too, not only in `Blobs.tie/2`.
  """
  use Ecto.Migration

  def up do
    drop unique_index(:blobs, [:message_id])
    create index(:blobs, [:message_id])
    execute(tie_function(2))
  end

  def down do
    drop index(:blobs, [:message_id])
    create unique_index(:blobs, [:message_id])
    execute(tie_function(1))
  end

  defp tie_function(most) do
    """
    CREATE OR REPLACE FUNCTION blobs_tie() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      m messages%ROWTYPE;
    BEGIN
      IF OLD.message_id IS NOT NULL
         OR NEW.message_id IS NULL
         OR (NEW.id, NEW.conversation_id, NEW.family_id, NEW.device_id, NEW.size, NEW.inserted_at)
            IS DISTINCT FROM
            (OLD.id, OLD.conversation_id, OLD.family_id, OLD.device_id, OLD.size, OLD.inserted_at) THEN
        RAISE EXCEPTION 'a blob is tied once and changes in no other way' USING ERRCODE = 'BLB03';
      END IF;
      SELECT * INTO m FROM messages WHERE id = NEW.message_id;
      IF m.kind IS DISTINCT FROM 'application'
         OR m.conversation_id <> OLD.conversation_id
         OR m.sender_device_id IS DISTINCT FROM OLD.device_id THEN
        RAISE EXCEPTION 'blob % is not for this message', OLD.id USING ERRCODE = 'BLB03';
      END IF;
      IF (SELECT count(*) FROM blob_segments WHERE blob_id = OLD.id)
         <> blob_segment_count(OLD.size) THEN
        RAISE EXCEPTION 'blob % is not complete', OLD.id USING ERRCODE = 'BLB03';
      END IF;
      IF (SELECT count(*) FROM blobs WHERE message_id = NEW.message_id) >= #{most} THEN
        RAISE EXCEPTION 'message % names too many blobs', NEW.message_id USING ERRCODE = 'BLB03';
      END IF;
      RETURN NEW;
    END
    $$
    """
  end
end
