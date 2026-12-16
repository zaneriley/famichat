import { afterEach, expect, it, vi } from "vitest";
import { chatDraft, clearChatDrafts } from "../../js/chat_draft.js";

const open = (conversationId, userId = "one", login = "initial") => {
  const root = document.createElement("div");
  Object.assign(root.dataset, {
    login,
    userId,
    deviceId: "phone",
    conversationId,
  });
  root.innerHTML =
    '<textarea id="message-input"></textarea><button phx-click="sign-out"></button>';
  const draft = chatDraft(root);
  return {
    input: root.querySelector("textarea"),
    signOut: () => root.querySelector("button").click(),
    leave() {
      window.dispatchEvent(new Event("pagehide"));
      draft.destroy();
    },
  };
};

afterEach(() => {
  vi.unstubAllGlobals();
  sessionStorage.clear();
});

it("keeps each draft in its own tab, user and thread until consumed", () => {
  const direct = open("direct");
  direct.input.value = "First\nsecond";
  direct.leave();
  const other = open("direct", "two");
  expect(other.input.value).toBe("");
  other.leave();
  const family = open("family");
  expect(family.input.value).toBe("");
  family.leave();
  const back = open("direct");
  expect(back.input.value).toBe("First\nsecond");
  back.input.value = "";
  back.leave();
  expect(sessionStorage.length).toBe(0);
});

it("clears drafts for the signed-out device and does not resave on pagehide", () => {
  const direct = open("direct");
  direct.input.value = "First";
  direct.leave();
  const family = open("family");
  family.input.value = "Second";
  family.signOut();
  family.leave();
  expect(sessionStorage.length).toBe(0);
});

it("does not break typing when tab storage is blocked", () => {
  vi.stubGlobal("sessionStorage", undefined);
  const chat = open("family");
  chat.input.value = "still here";
  chat.leave();
  expect(chat.input.value).toBe("still here");
});

it("does not restore a prior login on the same enrolled device", () => {
  const first = open("direct");
  first.input.value = "private";
  first.leave();
  const next = open("direct", "one", "next");
  expect(next.input.value).toBe("");
  next.leave();
});

it("removes drafts across logins on return to sign-in without clearing unrelated state", () => {
  for (const user of ["one", "two"]) {
    const chat = open("direct", user);
    chat.input.value = "private";
    chat.leave();
  }
  sessionStorage.setItem("unrelated", "keep");
  clearChatDrafts();
  expect(Object.keys(sessionStorage)).toEqual(["unrelated"]);
});
