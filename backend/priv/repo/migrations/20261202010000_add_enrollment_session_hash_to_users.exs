defmodule Famichat.Repo.Migrations.AddEnrollmentSessionHashToUsers do
  use Ecto.Migration

  # The hash of a random value kept in the session cookie of the browser that
  # started a sign-up (first-run /setup or a family setup link). Only that
  # browser may resume the passkey step or the first-invite step. A browser
  # that does not have the value is treated as a stranger.
  def change do
    alter table(:users) do
      add :enrollment_session_hash, :binary, null: true
    end
  end
end
