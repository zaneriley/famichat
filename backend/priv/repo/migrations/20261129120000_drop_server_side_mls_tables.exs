defmodule Famichat.Repo.Migrations.DropServerSideMlsTables do
  use Ecto.Migration

  # The server-side MLS path was removed. These tables held only its state:
  # group snapshots, key-package inventories and the recovery journal.
  # conversation_security_revocations stays; session revocation still uses it.
  def up do
    drop table(:conversation_security_recoveries)
    drop table(:conversation_security_client_inventories)
    drop table(:conversation_security_states)
  end

  def down do
    raise Ecto.MigrationError,
      message:
        "irreversible: the server-side MLS tables were dropped together with the code that used them"
  end
end
