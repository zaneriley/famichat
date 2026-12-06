defmodule Famichat.Repo.Migrations.PiecesPerMessage do
  @moduledoc """
  Video loop V7: the display copy of a movie leaves the sender in pieces
  while its encoder runs, each piece in a blob of its own, tied to the
  movie's message by a follow. So a message may hold its file, its display
  copy and up to 16 more pieces: at most 18 blobs (it was 2). One post still
  names at most two blobs (`Blobs.tie/3`). The other rules of the tie stay
  (BLB03): once, to an application message of the blob's own conversation
  and device.
  """
  use Ecto.Migration

  def up, do: execute(tie(18))
  def down, do: execute(tie(2))

  defp tie(most) do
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
      IF (SELECT count(*) FROM blobs WHERE message_id = NEW.message_id) >= #{most} THEN
        RAISE EXCEPTION 'message % names too many blobs', NEW.message_id USING ERRCODE = 'BLB03';
      END IF;
      RETURN NEW;
    END
    $$
    """
  end
end
