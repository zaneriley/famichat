defmodule Famichat.Repo.Migrations.FamilyDisplayNames do
  use Ecto.Migration

  def up do
    alter table(:family_memberships) do
      add :display_name, :text
    end

    execute """
    UPDATE family_memberships AS m SET display_name = u.username
    FROM users AS u WHERE u.id = m.user_id
    """

    # The unique index still protects legacy login handles. Passkey-only
    # accounts have no handle, so a family name never reserves one.
    execute "ALTER TABLE users ALTER COLUMN username_fingerprint DROP NOT NULL"
    drop unique_index(:families, [:name])
  end

  def down do
    # Refuse a lossy rollback once a new account or a repeated name exists.
    execute "ALTER TABLE users ALTER COLUMN username_fingerprint SET NOT NULL"
    create unique_index(:families, [:name])

    alter table(:family_memberships) do
      remove :display_name
    end
  end
end
