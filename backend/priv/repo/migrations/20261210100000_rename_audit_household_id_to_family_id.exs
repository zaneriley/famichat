defmodule Famichat.Repo.Migrations.RenameAuditHouseholdIdToFamilyId do
  @moduledoc """
  `household` and `family` named one concept (DDD-16). The lexicon keeps
  `family`, so the audit column and its index take that name.
  """
  use Ecto.Migration

  def change do
    rename table(:auth_audit_logs), :household_id, to: :family_id

    execute(
      "ALTER INDEX auth_audit_logs_household_id_inserted_at_index RENAME TO auth_audit_logs_family_id_inserted_at_index",
      "ALTER INDEX auth_audit_logs_family_id_inserted_at_index RENAME TO auth_audit_logs_household_id_inserted_at_index"
    )
  end
end
