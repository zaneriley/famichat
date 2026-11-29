defmodule Famichat.Repo.Migrations.AddClientMessageIdToMessages do
  use Ecto.Migration

  # The client message id is chosen by the sending client, once per message.
  # A client that does not get a reply sends the same id again. The unique
  # index makes the second insert a no-op, so a retry cannot make a duplicate.
  def change do
    alter table(:messages) do
      add :client_message_id, :uuid, null: true
    end

    create unique_index(
             :messages,
             [:conversation_id, :sender_id, :client_message_id],
             name: :messages_client_message_id_index,
             where: "client_message_id IS NOT NULL"
           )
  end
end
