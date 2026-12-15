defmodule Famichat.Repo.Migrations.CreateDeviceDeliveries do
  use Ecto.Migration

  def change do
    create table(:device_deliveries, primary_key: false) do
      add :conversation_id, :uuid, primary_key: true

      add :device_id,
          references(:user_devices, column: :device_id, type: :string, on_delete: :delete_all),
          primary_key: true

      add :user_id, :uuid, null: false
      add :delivered_seq, :bigint, null: false
    end

    execute(
      """
      ALTER TABLE device_deliveries
        ADD CONSTRAINT device_deliveries_member_fkey
        FOREIGN KEY (conversation_id, user_id)
        REFERENCES conversation_members (conversation_id, user_id) ON DELETE CASCADE,
        ADD CHECK (delivered_seq > 0)
      """,
      "ALTER TABLE device_deliveries DROP CONSTRAINT device_deliveries_member_fkey"
    )
  end
end
