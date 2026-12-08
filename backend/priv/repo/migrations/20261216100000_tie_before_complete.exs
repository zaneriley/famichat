defmodule Famichat.Repo.Migrations.TieBeforeComplete do
  @moduledoc """
  Video loop V3 (play while uploading, Z decision DV2): a blob may be tied
  to its message before every segment is there, and its device writes the
  segments that are still missing after the tie. So the receiver downloads
  segment n as soon as it is written, while the sender still uploads.

  What stays: a segment is written once, by the blob's device, with the
  number and length that the sealed size gives (BLB01, BLB02); a blob is
  tied once, to an application message of its own conversation and device
  (BLB03), and a message names at most two blobs. The receiver checks each segment (AES-GCM) and the whole file
  (SHA-256 in the message) as before. A tied blob that is still not complete
  after 24 hours is deleted by the sweep (`Blobs.sweep/1`).
  """
  use Ecto.Migration

  @segment 1_048_592

  def up do
    execute(segments_write(false))
    execute(tie(false))
  end

  # As migration 20261214100000 (with 20261215100000): no segment after
  # the tie, and a tie only when complete.
  def down do
    execute(segments_write(true))
    execute(tie(true))
  end

  defp tied_check do
    """
    IF b.message_id IS NOT NULL THEN
        RAISE EXCEPTION 'blob % is tied: no more segments', b.id USING ERRCODE = 'BLB01';
      END IF;
    """
  end

  defp complete_check do
    """
    IF (SELECT count(*) FROM blob_segments WHERE blob_id = OLD.id)
         <> blob_segment_count(OLD.size) THEN
        RAISE EXCEPTION 'blob % is not complete', OLD.id USING ERRCODE = 'BLB03';
      END IF;
    """
  end

  defp segments_write(tied_closed) do
    """
    CREATE OR REPLACE FUNCTION blob_segments_write() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      b blobs%ROWTYPE;
      want bigint;
    BEGIN
      IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'a blob segment never changes' USING ERRCODE = 'BLB01';
      END IF;
      SELECT * INTO b FROM blobs WHERE id = NEW.blob_id FOR SHARE;
      #{if tied_closed, do: tied_check(), else: ""}
      IF NEW.n < 0 OR NEW.n >= blob_segment_count(b.size) THEN
        RAISE EXCEPTION 'blob % has no segment %', b.id, NEW.n USING ERRCODE = 'BLB02';
      END IF;
      want := LEAST(#{@segment}, b.size - NEW.n::bigint * #{@segment});
      IF octet_length(NEW.bytes) <> want THEN
        RAISE EXCEPTION 'segment % of blob % must have % bytes', NEW.n, b.id, want
          USING ERRCODE = 'BLB02';
      END IF;
      RETURN NEW;
    END
    $$
    """
  end

  defp tie(complete_first) do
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
      #{if complete_first, do: complete_check(), else: ""}
      IF (SELECT count(*) FROM blobs WHERE message_id = NEW.message_id) >= 2 THEN
        RAISE EXCEPTION 'message % names too many blobs', NEW.message_id USING ERRCODE = 'BLB03';
      END IF;
      RETURN NEW;
    END
    $$
    """
  end
end
