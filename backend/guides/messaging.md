# Messaging Implementation Guide

This guide documents the implementation details of Famichat's messaging system, providing developers with a comprehensive reference for working with messages and conversations.

## Current Implementation Status

The following messaging features are currently implemented:

- **Basic Message Sending**: Core functionality for sending text messages
- **Self-Messaging**: Users can message themselves as a personal notepad
- **Family-Based Messaging**: Messaging between users is allowed only when they share a common family

## Core Messaging Concepts

### Message Types and Structure

Messages in Famichat follow a consistent structure:

```elixir
defmodule Famichat.Chat.Message do
  # Message structure
  schema "messages" do
    field :content, :string
    field :message_type, Ecto.Enum, values: [:text], default: :text
    field :status, Ecto.Enum, values: [:sent, :delivered, :read], default: :sent
    
    belongs_to :conversation, Famichat.Chat.Conversation
    belongs_to :sender, Famichat.Chat.User
    
    timestamps()
  end
end
```

### Conversation Types

Famichat supports multiple conversation types:

- `:direct` - Conversations between exactly two users
- `:self` - Personal conversations for a single user (like a notepad)
- `:group` - Multi-user conversations (future implementation)
- `:family` - Family-wide conversations (future implementation)

## Using the Message Service

### Sending Messages

To send a message:

```elixir
# Send a message in a conversation
{:ok, message} = MessageService.send_message(sender_id, conversation_id, "Hello world!")

# The function returns:
# - {:ok, message} on success with the created message
# - {:error, changeset} on validation failure
```

### Message Retrieval

To retrieve messages in a conversation:

```elixir
# Get all messages for a conversation
{:ok, messages} = MessageService.get_conversation_messages(conversation_id)

# The function returns:
# - {:ok, messages} with messages ordered by insertion time
# - {:ok, []} for a conversation with no messages
# - {:error, :not_found} if the conversation doesn't exist
```

## Working with Conversations

### Creating Conversations

#### Self Conversations

Users can create conversations with themselves for note-taking:

```elixir
# Create a self-conversation
{:ok, conversation} = ConversationService.create_self_conversation(user_id)
```

#### Direct Conversations

Direct conversations between users require they share a family:

```elixir
# Create a direct conversation (succeeds only if users share a family)
{:ok, conversation} = ConversationService.create_direct_conversation(user1_id, user2_id)

# If a conversation already exists between these users, the existing one is returned
```

### Listing Conversations

To list a user's conversations:

```elixir
# List all direct conversations for a user
{:ok, direct_conversations} = ConversationService.list_user_conversations(user_id)

# List self-conversations for a user
{:ok, self_conversations} = ConversationService.list_user_self_conversations(user_id)
```

## Business Rules

### Family-Based Authorization

Users can only create conversations with other users if they share at least one common family. This rule is enforced at the service level:

```elixir
# This will return {:error, :no_shared_family} if users don't share a family
{:error, :no_shared_family} = ConversationService.create_direct_conversation(user1_id, user3_id)
```

### Message Status Tracking

All messages are created with a default status of `:sent`. Future implementations will support `:delivered` and `:read` statuses.

## Telemetry Integration

All message service operations are instrumented with telemetry for performance monitoring:

```elixir
# Example of how telemetry spans wrap key functions
:telemetry.span([:famichat, :message_service, :get_conversation_messages], %{conversation_id: id}, fn ->
  # Message retrieval logic
  {{:ok, messages}, %{count: length(messages)}}
end)
```

For more details on telemetry, see the [Telemetry & Performance](telemetry.html) guide.

## Real-Time MessageChannel

Phoenix Channels deliver real-time updates once a message has been accepted by the backend.
The `FamichatWeb.MessageChannel` exposes conversation-type-aware topics using the format
`message:<type>:<conversation_id>` where `type` is one of `self`, `direct`, `group`, or `family`.

### Authentication and Subscription

1. Create an access token via the Auth session API:
   ```elixir
   {:ok, session} =
     Famichat.Auth.Sessions.start_session(user, %{
       id: "browser-session-uuid",
       user_agent: "Famichat Web",
       ip: "127.0.0.1"
     })

   token = session.access_token
   ```
2. Connect the socket with the bearer token and join a channel:
   ```javascript
   const socket = new Socket("/socket", {params: {token}});
   socket.connect();

   const channel = socket.channel(`message:direct:${conversationId}`);
   channel.join()
     .receive("ok", () => console.log("joined"))
     .receive("error", (err) => console.error("join failed", err));
   ```

Tokens are verified on connect via `Famichat.Auth.Sessions.verify_access_token/1`; if verification fails the
socket connection is rejected.

### Broadcast Payloads and Telemetry

The server takes no message text. A device's client core encrypts each
message and posts it to the log (`POST /api/v1/conversations/:id/messages`,
kind `application` or `commit`). The server then pushes `new_msg` with the
log entry and no text:

```json
{
  "message_id": "<uuid>",
  "kind": "application",
  "user_id": "<sender-id>",
  "device_id": "<sender-device-id>",
  "message_seq": 42,
  "epoch": 3,
  "ciphertext": "<base64 MLS message>",
  "client_message_id": "<uuid>"
}
```

A `new_msg` that a client pushes on the channel gets `plain_text_refused`.
Telemetry accompanies each acknowledgment:

| Event                                         | Metadata highlights                                                  |
|-----------------------------------------------|----------------------------------------------------------------------|
| `[:famichat, :message_channel, :ack]`         | `:user_id`, `:conversation_type`, `:conversation_id`, `:message_seq` |

### Manual Smoke Tests

In tests, `Famichat.MlsFixtures.send_encrypted/3` writes an encrypted
message the way a device does; `test/famichat_web/channels/message_channel_test.exs`
shows the pushes and the refusal of text for self, direct, group, and family
conversations.

> Note: Mobile platforms aggressively limit background WebSocket activity. Expect iOS to suspend
> connections after roughly 30 seconds and Android Doze mode to delay background delivery. Clients
> should reconnect when returning to the foreground.
