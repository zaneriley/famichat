defmodule Famichat.Repo.Migrations.Blobs do
  @moduledoc """
  Blobs (ATT-01, ATT-02, ATT-04, RET-03): the encrypted bytes of attachments.
  The server never has a key. The design model is
  verification/blobs/tla/Blobs.tla; each rule below is one of its constants.

    * A device makes a blob in a conversation and uploads its segments. A
      segment is written once, while no log entry names the blob
      (`blob_segments_write`). Its number and length follow from the sealed
      size: every segment has `@segment` bytes but the last.
    * The device's next application message names the blob: the server sets
      `message_id`. That is the one change a blob row takes, and only to an
      application message of the same conversation and device, with every
      segment there (`blobs_tie`, rule TieOwn).
    * When the entry is erased (unsend, close, the cap), the blob and its
      segments are deleted in the same transaction (`messages_erase_blobs`,
      rule EraseBlob, RET-03). A deleted entry deletes them too (foreign
      key).
    * A blob that no entry names is deleted after 24 hours by
      `Famichat.Chat.BlobSweeper` (rule SweepLoose, ATT-04).
  """
  use Ecto.Migration

  # One sealed segment: 1 MiB of the padded file and its 16-byte tag
  # (famichat_mls_core/src/blob.rs).
  @segment 1_048_592
  @tag_bytes 16

  def up do
    create table(:blobs, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :conversation_id,
          references(:conversations, type: :binary_id, on_delete: :delete_all),
          null: false

      add :family_id,
          references(:families, type: :binary_id, on_delete: :delete_all),
          null: false

      # The device that made the blob (user_devices.device_id).
      add :device_id, :text, null: false
      # The sealed size: every segment with its tag.
      add :size, :bigint, null: false

      add :message_id,
          references(:messages, type: :binary_id, on_delete: :delete_all)

      add :inserted_at, :utc_datetime_usec, null: false, default: fragment("now()")
    end

    create constraint(:blobs, :blobs_size, check: "size >= #{@tag_bytes}")
    create unique_index(:blobs, [:message_id])
    create index(:blobs, [:family_id])
    create index(:blobs, [:inserted_at], where: "message_id IS NULL")

    create table(:blob_segments, primary_key: false) do
      add :blob_id, references(:blobs, type: :binary_id, on_delete: :delete_all),
        null: false,
        primary_key: true

      add :n, :integer, null: false, primary_key: true
      add :bytes, :binary, null: false
    end

    execute("""
    CREATE FUNCTION blob_segment_count(size bigint) RETURNS integer
    LANGUAGE sql IMMUTABLE AS $$
      SELECT ((size + #{@segment} - 1) / #{@segment})::integer
    $$
    """)

    # A segment is written once, before the blob is tied, with its number and
    # length as the sealed size says.
    execute("""
    CREATE FUNCTION blob_segments_write() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      b blobs%ROWTYPE;
      want bigint;
    BEGIN
      IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'a blob segment never changes' USING ERRCODE = 'BLB01';
      END IF;
      SELECT * INTO b FROM blobs WHERE id = NEW.blob_id FOR SHARE;
      IF b.message_id IS NOT NULL THEN
        RAISE EXCEPTION 'blob % is tied: no more segments', b.id USING ERRCODE = 'BLB01';
      END IF;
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
    """)

    execute("""
    CREATE TRIGGER blob_segments_write
    BEFORE INSERT OR UPDATE ON blob_segments
    FOR EACH ROW EXECUTE FUNCTION blob_segments_write()
    """)

    # The one change of a blob row: its tie to an application message of the
    # same conversation and device, once every segment is there.
    execute("""
    CREATE FUNCTION blobs_tie() RETURNS trigger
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
      RETURN NEW;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER blobs_tie
    BEFORE UPDATE ON blobs
    FOR EACH ROW EXECUTE FUNCTION blobs_tie()
    """)

    # RET-03: a blob is erased with its log entry, in the same transaction.
    execute("""
    CREATE FUNCTION messages_erase_blobs() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      DELETE FROM blobs WHERE message_id = NEW.id;
      RETURN NULL;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER messages_erase_blobs
    AFTER UPDATE OF kind ON messages
    FOR EACH ROW WHEN (NEW.kind = 'tombstone')
    EXECUTE FUNCTION messages_erase_blobs()
    """)
  end

  def down do
    execute("DROP TRIGGER messages_erase_blobs ON messages")
    execute("DROP FUNCTION messages_erase_blobs()")
    drop table(:blob_segments)
    drop table(:blobs)
    execute("DROP FUNCTION blobs_tie()")
    execute("DROP FUNCTION blob_segments_write()")
    execute("DROP FUNCTION blob_segment_count(bigint)")
  end
end
