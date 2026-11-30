defmodule Famichat.Repo.Migrations.AddMlsPublicGroup do
  use Ecto.Migration

  # Step S3 (ADR 013): the server checks each commit with OpenMLS.
  #
  #   1. `conversations.mls_public_group` keeps the public state of the MLS
  #      group after the last accepted commit (`Famichat.Chat.MlsValidator`).
  #      A conversation that already has an epoch has no state here, and its
  #      next commit is refused. No conversation has one yet: the MLS path
  #      has not been used outside tests.
  #   2. One signature key names one device. The server maps the members of
  #      a group to devices by their keys, so two devices must not share one.
  #      Before the index: when devices share a key, the earliest keeps it;
  #      the others lose it, their credential and their unclaimed KeyPackages,
  #      and enrol again on their next upload.
  def up do
    alter table(:conversations) do
      add :mls_public_group, :binary
    end

    execute("""
    WITH ranked AS (
      SELECT device_id,
             row_number() OVER (
               PARTITION BY mls_signature_key
               ORDER BY inserted_at, device_id
             ) AS rank
        FROM user_devices
        WHERE mls_signature_key IS NOT NULL
    ), losers AS (
      SELECT device_id FROM ranked WHERE rank > 1
    ), dropped AS (
      DELETE FROM key_packages
        WHERE device_id IN (SELECT device_id FROM losers)
    )
    UPDATE user_devices
      SET mls_signature_key = NULL, mls_credential = NULL
      WHERE device_id IN (SELECT device_id FROM losers);
    """)

    create unique_index(:user_devices, [:mls_signature_key],
             where: "mls_signature_key IS NOT NULL",
             name: :user_devices_mls_signature_key_index
           )
  end

  def down do
    drop index(:user_devices, [:mls_signature_key], name: :user_devices_mls_signature_key_index)

    alter table(:conversations) do
      remove :mls_public_group
    end
  end
end
