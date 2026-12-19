// Local form in the settings workbench. Mixed is a property of a native
// checkbox, derived from its children, never a third value on a switch.
export default {
  mounted() {
    const form = this.el;
    const {
      wifi,
      mobile,
      roaming,
      media,
      all,
      photos,
      videos,
      files,
      quality,
    } = form.elements;
    const items = [photos, videos, files];
    const sync = (state = "checked") => {
      roaming.disabled = !mobile[state];
      media.disabled = !wifi[state] && !mobile[state];
      quality.disabled = media.disabled || !photos[state];
      const count = items.filter((item) => item[state]).length;
      all.checked = count === items.length;
      all.indeterminate = count > 0 && count < items.length;
    };
    const events = new AbortController();
    this.events = events;
    form.addEventListener(
      "change",
      ({ target }) => {
        if (!media.contains(target) && target !== wifi && target !== mobile)
          return;
        if (target === all) {
          for (const item of items) item.checked = all.checked;
        }
        sync();
      },
      { signal: events.signal },
    );
    // The reset event fires before the browser restores the input values.
    form.addEventListener("reset", () => sync("defaultChecked"), {
      signal: events.signal,
    });
    sync();
  },
  destroyed() {
    this.events.abort();
  },
};
