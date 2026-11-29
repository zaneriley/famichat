defmodule Famichat.Repo.Migrations.MakeUserDevicesUserIdImmutable do
  use Ecto.Migration

  # A device id belongs to one user forever. The application rejects any
  # attempt to re-bind a device (see Famichat.Auth.Sessions.DeviceStore);
  # this trigger is defence in depth so that no code path, present or future,
  # can move a `user_devices` row to another user.
  def up do
    execute("""
    CREATE OR REPLACE FUNCTION user_devices_reject_user_id_change()
    RETURNS TRIGGER AS $$
    BEGIN
      IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
        RAISE EXCEPTION 'user_devices.user_id is immutable'
          USING ERRCODE = 'check_violation',
                CONSTRAINT = 'user_devices_user_id_immutable';
      END IF;

      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER user_devices_user_id_immutable
    BEFORE UPDATE OF user_id ON user_devices
    FOR EACH ROW
    EXECUTE FUNCTION user_devices_reject_user_id_change();
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS user_devices_user_id_immutable ON user_devices;")

    execute("DROP FUNCTION IF EXISTS user_devices_reject_user_id_change();")
  end
end
