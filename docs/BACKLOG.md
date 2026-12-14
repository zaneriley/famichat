# Finding work in FamiChat

Use the [Linear project](https://linear.app/famichat/project/famichat-messaging-6af8e1915eb3)
for current priorities. Start with [alpha status](NOW.md) for the next
device checks. Use [the register](requirements.yml) to find the permanent
requirement ID before opening a new issue.

## March 2026 backlog

The [original checklist](https://github.com/zaneriley/famichat/blob/ef53b476b37ccde13bf44cab9e3e724f84f5bbb8/docs/BACKLOG.md)
preserves the open questions, investigative notes and priorities from
March. Its priority labels predate [ADR 013](decisions/013-server-is-an-mls-delivery-service.md).
The standalone Svelte client and server-managed group keys were dropped.
The application uses LiveView and a browser encryption client.

When revisiting an old item, check the current implementation and search
Linear by behavior. In particular, check these questions independently.

- **Local storage.** What survives sign-out, browser data loss or a switch
  between people on the same device?
- **Accessibility.** Can a person use a passkey, join a family and send
  a message with a keyboard or screen reader?
- **Operations.** Can an operator restore a backup, rotate secrets and
  roll back a failed upgrade without losing access?

The snapshot preserves unresolved work. Only the [completed work
archive](BACKLOG-ARCHIVE.md) and [decision history](DECISIONS.md)
record which older items were completed, deferred or dropped.
