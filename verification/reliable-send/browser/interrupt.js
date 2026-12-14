// Installed in the receiving page. Require receiveAborted before reloading.
module.exports = function interruptReceive() {
  const put = IDBObjectStore.prototype.put;
  IDBObjectStore.prototype.put = function (value, key) {
    const request = put.apply(this, arguments);
    if (this.name === "texts" && typeof value === "string" && String(key).includes(":seq:")) {
      IDBObjectStore.prototype.put = put;
      this.transaction.addEventListener("abort", () => { window.receiveAborted = true; });
      this.transaction.abort();
    }
    return request;
  };
};
