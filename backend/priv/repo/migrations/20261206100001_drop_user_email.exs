defmodule Famichat.Repo.Migrations.DropUserEmail do
  use Ecto.Migration

  # Decision 2026-12-04 (Z): drop stored email. The server sends no mail and
  # no screen asks for an address, so the Vault ciphertext in users.email and
  # its unsalted SHA-256 fingerprint are removed. `down` brings back empty
  # columns and the index; the addresses themselves are gone.

  def up do
    drop_if_exists index(:users, [:email_fingerprint], name: :users_email_fingerprint_index)

    alter table(:users) do
      remove :email
      remove :email_fingerprint
    end
  end

  def down do
    alter table(:users) do
      add :email, :binary
      add :email_fingerprint, :binary
    end

    create unique_index(:users, [:email_fingerprint],
             name: :users_email_fingerprint_index,
             where: "email_fingerprint IS NOT NULL"
           )
  end
end
