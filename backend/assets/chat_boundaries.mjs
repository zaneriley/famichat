// These modules only need their arguments and browser APIs. Keep the
// coordination in the channel hook. A helper import could hide a dependency
// on the outbox or another feature, so check the first edge after resolution.
export const chatBoundaries = {
  name: "chat-boundaries",
  setup(build) {
    build.onEnd(({ metafile, errors }) => {
      if (errors.length) return;
      for (const file of [
        "js/chat_draft.js",
        "js/chat_progress.js",
        "js/dictation.js",
        "js/message_motion.js",
        "js/photo_stack.js",
        "js/message_view.js",
      ]) {
        const input = metafile.inputs[file];
        if (!input) throw new Error(`Missing chat boundary for ${file}`);
        const dependency = input.imports[0];
        if (dependency)
          throw new Error(
            `${file} must stay independent. Move the import of ${dependency.path} to the caller.`,
          );
      }
    });
  },
};
