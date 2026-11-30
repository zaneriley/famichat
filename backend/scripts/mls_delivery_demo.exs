# Seed for a hand demonstration of the MLS delivery service (ADR 013).
#
#     mix run scripts/mls_delivery_demo.exs > /tmp/mls_demo.env
#     . /tmp/mls_demo.env
#
# It makes one family with two people (Alice, Bob), one signed-in device for
# each, and one conversation whose id is the conversation id of the golden
# fixture `test/support/fixtures/mls/golden_messages.json`. So the real OpenMLS
# bytes of that fixture have the right MLS group id and can be sent with curl.
#
# It prints shell variables: the access token and device id of each device,
# the conversation id, and the base64 bytes of the fixture. The curl walk is
# in scripts/mls_delivery_demo.sh.
#
# Development only. Run it again to get fresh people and tokens; the
# conversation is deleted and made again each time.

import Ecto.Query

alias Famichat.Accounts.{HouseholdMembership, User}
alias Famichat.Auth.Sessions
alias Famichat.Chat
alias Famichat.Chat.{Conversation, ConversationParticipant}
alias Famichat.Repo

golden =
  "test/support/fixtures/mls/golden_messages.json"
  |> File.read!()
  |> Jason.decode!()

conversation_id = golden["conversation_id"]
suffix = System.unique_integer([:positive])

{:ok, family} = Chat.create_family(%{name: "MLS demo family #{suffix}"})

person = fn name ->
  user =
    %User{}
    |> User.changeset(%{
      community_id: family.community_id,
      username: "#{name}_#{suffix}",
      email: "#{name}_#{suffix}@example.test",
      status: :active,
      confirmed_at: DateTime.utc_now()
    })
    |> Repo.insert!()

  %HouseholdMembership{}
  |> HouseholdMembership.changeset(%{
    user_id: user.id,
    family_id: family.id,
    role: :member
  })
  |> Repo.insert!()

  device_id = Ecto.UUID.generate()

  {:ok, session} =
    Sessions.start_session(
      user,
      %{id: device_id, user_agent: "mls-demo", ip: "127.0.0.1"},
      remember_device?: true
    )

  %{user: user, device_id: device_id, token: session.access_token}
end

alice = person.("alice")
bob = person.("bob")

Repo.delete_all(from c in Conversation, where: c.id == ^conversation_id)

conversation =
  %Conversation{id: conversation_id}
  |> Conversation.create_changeset(%{
    family_id: family.id,
    conversation_type: :group,
    metadata: %{"name" => "MLS demo"}
  })
  |> Repo.insert!()

for %{user: user} <- [alice, bob] do
  %ConversationParticipant{}
  |> ConversationParticipant.changeset(%{
    conversation_id: conversation.id,
    user_id: user.id
  })
  |> Repo.insert!()
end

message = fn name ->
  golden["messages"]
  |> Enum.find(&(&1["name"] == name))
  |> Map.fetch!("bytes")
end

variables = [
  CONVERSATION: conversation.id,
  ALICE_TOKEN: alice.token,
  ALICE_DEVICE: alice.device_id,
  BOB_TOKEN: bob.token,
  BOB_USER: bob.user.id,
  BOB_DEVICE: bob.device_id,
  ALICE_KEY_PACKAGE: golden["sender_key_package"]["bytes"],
  BOB_KEY_PACKAGE: golden["key_package"]["bytes"],
  BOB_LAST_RESORT: golden["last_resort_key_package"]["bytes"],
  GROUP_INFO: golden["group_info"]["bytes"],
  COMMIT_0: message.("commit that adds a device"),
  WELCOME: golden["welcome"]["bytes"],
  APPLICATION_1: message.("application message"),
  COMMIT_1:
    message.("commit that removes a device, with long authenticated data"),
  APPLICATION_2: message.("application message after a removal")
]

for {name, value} <- variables do
  IO.puts("export #{name}='#{value}'")
end
