/**
 * A browser that blocks site data throws as soon as a page reads
 * `window.localStorage`. LiveView reads it while it starts, so one blocked
 * read stopped the whole page. This gives the storage when the browser
 * allows it, and a storage that lives only in this page when it does not.
 */
export function memoryStorage() {
  const values = new Map();
  return {
    get length() {
      return values.size;
    },
    key: (index) => [...values.keys()][index] ?? null,
    getItem: (key) => (values.has(key) ? values.get(key) : null),
    setItem: (key, value) => values.set(key, String(value)),
    removeItem: (key) => values.delete(key),
    clear: () => values.clear(),
  };
}

export function readStorage(name) {
  try {
    const storage = window[name];
    if (storage) return storage;
  } catch (_error) {
    // Blocked. Fall through to a storage in memory.
  }
  return memoryStorage();
}
