// One conversation's opened messages. The client core decides whose changes
// count. This view consumes complete results, never raw edit/reaction events.
// seq locates the original row. revision is the log position of the last
// change included in that result, independent of callback arrival order.
// A tab opened before the upgrade can still lead downloads. Its unversioned
// media updates may only add parts, never take an existing part away.
function addsParts(before, after) {
  if (!before || !after) return false;
  const was = before.pieces?.length ?? 0;
  const now = after.pieces?.length ?? 0;
  if (
    now < was ||
    (before.blob && !after.blob) ||
    (before.display && !after.display)
  )
    return false;
  return (
    now > was ||
    (!before.blob && after.blob) ||
    (!before.display && after.display)
  );
}

export class MessageView {
  #rows = new Map();
  #positions = new Map();

  get(seq) {
    return this.#rows.get(seq);
  }

  // Resolve by client ID at read time. A reply never copies its target's
  // words, so a later edit or erasure cannot leave an old quote behind.
  byId(id) {
    const message = this.get(this.#positions.get(id));
    return message?.hidden ? undefined : message;
  }

  apply(seq, id, value) {
    if (!Number.isSafeInteger(seq) || seq < 1 || value == null) return;
    const previous = this.get(seq);
    if (previous === null || previous?.hidden) return;
    if (previous && previous.id !== id) return;
    if (id && this.#positions.has(id) && this.#positions.get(id) !== seq)
      return;

    // Existing on-device history uses strings for text and records for
    // media and hidden continuations. Keep reading both without migration.
    const opened = typeof value === "string" ? { text: value } : value;
    const revision = opened.revision ?? seq;
    if (!Number.isSafeInteger(revision) || revision < seq) return;
    if (previous && revision <= previous.revision) {
      if (
        opened.revision != null ||
        previous.revision !== seq ||
        !addsParts(previous.attachment, opened.attachment)
      )
        return;
    }
    if (!opened.hidden && !opened.attachment && typeof opened.text !== "string")
      return;
    const message = opened.hidden
      ? { seq, id, revision, hidden: true }
      : {
          seq,
          id,
          revision,
          text: opened.text ?? opened.attachment.caption ?? "",
          attachment: opened.attachment,
          edited: opened.edited ?? false,
          reply: opened.reply,
          mentions: opened.mentions ?? [],
          reactions: opened.reactions ?? {},
        };
    this.#rows.set(seq, message);
    if (id) this.#positions.set(id, seq);
    return message;
  }

  // Keep a tombstone until this conversation closes. A read launched
  // before the erase may finish even after LiveView replaces the row.
  erase(seq) {
    this.forget(seq);
    this.#rows.set(seq, null);
  }

  forget(seq) {
    const row = this.get(seq);
    if (!row) return;
    if (row.id) this.#positions.delete(row.id);
    this.#rows.delete(seq);
  }
}
