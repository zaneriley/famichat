defmodule Famichat.Repo.Migrations.AddMlsDeliveryServiceStorage do
  use Ecto.Migration

  # Storage for the MLS delivery service (ADR 013, phase 2). The server stores
  # and orders bytes it cannot read.
  #
  # Device ids. Every device reference added here holds `user_devices.device_id`:
  # the id that the access token carries and that the rest of the API already
  # uses. It is unique and never changes. No column added here holds the
  # internal primary key `user_devices.id`.
  #
  # TEMPORARY: `messages.content` and `kind = 'plain'` are the plain text path.
  # They are removed when the browser client lands (ADR 013, phase 3).
  def up do
    # -- user_devices: the MLS client on a device ----------------------------
    # Null until the device uploads its first KeyPackage.
    alter table(:user_devices) do
      add :mls_credential, :binary
      add :mls_signature_key, :binary
    end

    # -- key_packages ---------------------------------------------------------
    create table(:key_packages, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :device_id,
          references(:user_devices,
            column: :device_id,
            type: :string,
            on_delete: :delete_all
          ),
          null: false

      add :bytes, :binary, null: false
      add :last_resort, :boolean, null: false, default: false
      add :expires_at, :utc_datetime_usec, null: false
      add :claimed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    # "Unclaimed, unexpired, by device": the claim query and the count.
    create index(:key_packages, [:device_id, :expires_at, :inserted_at],
             name: :key_packages_unclaimed_by_device_index,
             where: "claimed_at IS NULL AND NOT last_resort"
           )

    # A device has at most one last-resort KeyPackage.
    create unique_index(:key_packages, [:device_id],
             name: :key_packages_one_last_resort_per_device_index,
             where: "last_resort"
           )

    # The same KeyPackage is stored once, so it cannot be given twice.
    execute("""
    CREATE UNIQUE INDEX key_packages_device_id_bytes_index
      ON key_packages (device_id, sha256(bytes))
    """)

    # -- conversations --------------------------------------------------------
    # Null: the conversation has no MLS group yet and is a plain text
    # conversation. Otherwise: the epoch the next commit must name. Only the
    # `messages_accept_log_entry` trigger writes this column.
    alter table(:conversations) do
      add :security_epoch, :bigint
    end

    create constraint(:conversations, :conversations_security_epoch_positive,
             check: "security_epoch IS NULL OR security_epoch >= 1"
           )

    # -- messages: the conversation log --------------------------------------
    alter table(:messages) do
      # TEMPORARY: 'plain' is removed with `content` in phase 3.
      add :kind, :string, null: false, default: "plain"
      add :ciphertext, :binary
      add :epoch, :bigint

      add :sender_device_id,
          references(:user_devices,
            column: :device_id,
            type: :string,
            on_delete: :nothing
          )

      add :client_message_id, :string
      add :welcome, :binary
      add :welcome_device_ids, {:array, :string}, null: false, default: []
      add :removed_device_ids, {:array, :string}, null: false, default: []
    end

    create constraint(:messages, :messages_kind_valid,
             check: "kind IN ('plain', 'application', 'commit')"
           )

    # A plain row carries no MLS field. An application or commit row carries
    # bytes, an epoch, its sender device and a client message id, and no plain
    # text. (A plain row is not required to have `content`: today's plain path
    # also stores rows that have only `media_url`, or neither.)
    create constraint(:messages, :messages_kind_shape,
             check: """
             (
               kind = 'plain'
               AND ciphertext IS NULL
               AND epoch IS NULL
               AND client_message_id IS NULL
             )
             OR
             (
               kind IN ('application', 'commit')
               AND ciphertext IS NOT NULL
               AND epoch IS NOT NULL
               AND epoch >= 0
               AND sender_device_id IS NOT NULL
               AND client_message_id IS NOT NULL
               AND content IS NULL
               AND media_url IS NULL
             )
             """
           )

    # Only a commit carries a Welcome and device lists. A Welcome is present
    # exactly when it is for at least one device.
    create constraint(:messages, :messages_commit_fields,
             check: """
             (
               kind = 'commit'
               OR (
                 welcome IS NULL
                 AND cardinality(welcome_device_ids) = 0
                 AND cardinality(removed_device_ids) = 0
               )
             )
             AND ((welcome IS NULL) = (cardinality(welcome_device_ids) = 0))
             """
           )

    create constraint(:messages, :messages_client_message_id_length,
             check: "char_length(client_message_id) BETWEEN 1 AND 64"
           )

    # A repeated send from one device makes no second row.
    create unique_index(
             :messages,
             [:conversation_id, :sender_device_id, :client_message_id],
             name: :messages_client_message_id_index,
             where: "client_message_id IS NOT NULL"
           )

    # The commits of one conversation in log order: the trigger reads them to
    # know which devices are in the group, and a device reads them to find its
    # Welcomes.
    create index(:messages, [:conversation_id, :message_seq],
             name: :messages_commits_index,
             where: "kind = 'commit'"
           )
  end

  def down do
    drop index(:messages, [:conversation_id, :message_seq], name: :messages_commits_index)

    drop index(
           :messages,
           [:conversation_id, :sender_device_id, :client_message_id],
           name: :messages_client_message_id_index
         )

    drop constraint(:messages, :messages_client_message_id_length)
    drop constraint(:messages, :messages_commit_fields)
    drop constraint(:messages, :messages_kind_shape)
    drop constraint(:messages, :messages_kind_valid)

    # Application and commit rows cannot exist without these columns.
    execute("DELETE FROM messages WHERE kind <> 'plain'")

    alter table(:messages) do
      remove :removed_device_ids
      remove :welcome_device_ids
      remove :welcome
      remove :client_message_id
      remove :sender_device_id
      remove :epoch
      remove :ciphertext
      remove :kind
    end

    drop constraint(:conversations, :conversations_security_epoch_positive)

    alter table(:conversations) do
      remove :security_epoch
    end

    drop table(:key_packages)

    alter table(:user_devices) do
      remove :mls_signature_key
      remove :mls_credential
    end
  end
end
