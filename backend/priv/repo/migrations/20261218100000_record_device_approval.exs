defmodule Famichat.Repo.Migrations.RecordDeviceApproval do
  use Ecto.Migration

  def change do
    alter table(:user_devices) do
      add :mls_approval, :map
    end
  end
end
