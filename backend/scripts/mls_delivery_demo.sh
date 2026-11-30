#!/bin/bash
# Hand demonstration of the MLS delivery service (ADR 013) with curl.
#
#     mix run scripts/mls_delivery_demo.exs | grep '^export' > /tmp/mls_demo.env
#     API=http://localhost:8001/api/v1 scripts/mls_delivery_demo.sh /tmp/mls_demo.env
#
# The first command makes two people, two signed-in devices and one
# conversation, and prints their tokens with the real OpenMLS bytes of
# test/support/fixtures/mls/golden_messages.json. The server checks each
# KeyPackage and commit with OpenMLS (step S3), so the fixture's own clients
# enrol the two devices. This script then walks through every route. Each step prints the request, the answer and the HTTP
# status. Access tokens are short-lived: run both commands one after the other.
#
# Development only.
# shellcheck source=/dev/null
. "$1"
API=${API:-http://localhost:8001/api/v1}
C=$API/conversations/$CONVERSATION
call() { # call <token> <method> <url> [json]
  echo; echo "### $2 ${3#"$API"} ${4:+$(echo "$4" | cut -c1-110)}"
  if [ -n "$4" ]; then
    curl -s -w '\n-> HTTP %{http_code}\n' -X "$2" "$3" -H "authorization: Bearer $1" -H 'content-type: application/json' -d "$4"
  else
    curl -s -w '\n-> HTTP %{http_code}\n' -X "$2" "$3" -H "authorization: Bearer $1"
  fi
}

echo "== 1. Both devices upload a KeyPackage (this enrols them)"
call "$ALICE_TOKEN" POST "$API/me/key_packages" "{\"key_packages\":[\"$ALICE_KEY_PACKAGE\"]}"
call "$BOB_TOKEN" POST "$API/me/key_packages" "{\"key_packages\":[\"$BOB_KEY_PACKAGE\"],\"last_resort_key_package\":\"$BOB_LAST_RESORT\"}"
call "$BOB_TOKEN" GET "$API/me/key_packages"
echo; echo "== 1b. A KeyPackage of another client (another signature key) is refused"
call "$BOB_TOKEN" POST "$API/me/key_packages" "{\"key_packages\":[\"$ALICE_KEY_PACKAGE\"]}"

echo; echo "== 2. The roster: two devices, no group yet"
call "$ALICE_TOKEN" GET "$C/roster"

echo; echo "== 3. Alice claims Bob's KeyPackage: once, then the last-resort one"
call "$ALICE_TOKEN" POST "$C/key_packages/claim" "{\"device_ids\":[\"$BOB_DEVICE\"]}"
call "$ALICE_TOKEN" POST "$C/key_packages/claim" "{\"device_ids\":[\"$BOB_DEVICE\"]}"

echo; echo "== 4. A message before the first commit is stale"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"application\",\"client_message_id\":\"663dfeb5-4c9a-54b6-966b-ff5e3197817d\",\"ciphertext\":\"$APPLICATION_1\"}"

echo; echo "== 5a. The first commit without the GroupInfo of epoch 0 is refused (422)"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"commit\",\"client_message_id\":\"0b0a7d1c-6a8e-4d8e-9a55-3f3b1d1c2e01\",\"ciphertext\":\"$COMMIT_0\",\"welcome\":\"$WELCOME\",\"welcome_device_ids\":[\"$BOB_DEVICE\"]}"

echo; echo "== 5b. ... and with a device list that is not the commit's (422)"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"commit\",\"client_message_id\":\"0b0a7d1c-6a8e-4d8e-9a55-3f3b1d1c2e02\",\"ciphertext\":\"$COMMIT_0\",\"group_info\":\"$GROUP_INFO\",\"welcome\":\"$WELCOME\",\"welcome_device_ids\":[\"$ALICE_DEVICE\"]}"

echo; echo "== 5. The commit of epoch 0, with the GroupInfo and a Welcome for Bob's device"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"commit\",\"client_message_id\":\"7df624c9-2f30-5c26-afb4-9cddcf0b6e83\",\"ciphertext\":\"$COMMIT_0\",\"group_info\":\"$GROUP_INFO\",\"welcome\":\"$WELCOME\",\"welcome_device_ids\":[\"$BOB_DEVICE\"]}"

echo; echo "== 6. The same send again: 200, same row, nothing inserted"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"commit\",\"client_message_id\":\"7df624c9-2f30-5c26-afb4-9cddcf0b6e83\",\"ciphertext\":\"$COMMIT_0\",\"group_info\":\"$GROUP_INFO\",\"welcome\":\"$WELCOME\",\"welcome_device_ids\":[\"$BOB_DEVICE\"]}"

echo; echo "== 7. A second commit for epoch 0 (new client_message_id): stale"
call "$BOB_TOKEN" POST "$C/messages" "{\"kind\":\"commit\",\"client_message_id\":\"bc2faf83-0dbe-51b4-bd9e-0ae77ad49852\",\"ciphertext\":\"$COMMIT_0\"}"

echo; echo "== 8. Bob fetches his Welcome"
call "$BOB_TOKEN" GET "$C/welcomes"

echo; echo "== 9. A message of epoch 1"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"application\",\"client_message_id\":\"55596544-4ac1-5840-9b16-0405c38f96a0\",\"ciphertext\":\"$APPLICATION_1\"}"

echo; echo "== 10. Plain text into a conversation that has a group: stale"
call "$ALICE_TOKEN" POST "$C/messages" "{\"body\":\"hello in plain text\"}"

echo; echo "== 11. The epoch is read from the bytes: a commit sent as a message is refused"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"application\",\"client_message_id\":\"4dd95388-a13c-539d-8a91-4a0d1637c02c\",\"ciphertext\":\"$COMMIT_1\"}"

echo; echo "== 12. Bob's device is revoked; Alice's next message is stale (removal open)"
call "$BOB_TOKEN" DELETE "$API/auth/devices/$BOB_DEVICE"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"application\",\"client_message_id\":\"143668cf-2075-50f4-ab8d-6b29cfbd383c\",\"ciphertext\":\"$APPLICATION_1\"}"

echo; echo "== 13. Alice closes the gap: the commit of epoch 1 removes Bob's device"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"commit\",\"client_message_id\":\"b1bd5603-53c0-5bfd-805d-aa1838961fa1\",\"ciphertext\":\"$COMMIT_1\",\"removed_device_ids\":[\"$BOB_DEVICE\"]}"

echo; echo "== 14. The conversation is open again, in epoch 2"
call "$ALICE_TOKEN" POST "$C/messages" "{\"kind\":\"application\",\"client_message_id\":\"68fb65ab-ab25-5724-aa57-28f178252062\",\"ciphertext\":\"$APPLICATION_2\"}"

echo; echo "== 15. The log from position 1"
call "$ALICE_TOKEN" GET "$C/messages?after=1"

echo; echo "== 16. Plain text messaging is unchanged in a conversation without a group"
PLAIN=$(curl -s -X POST "$API/conversations" -H "authorization: Bearer $ALICE_TOKEN" -H 'content-type: application/json' -d "{\"participant_id\":\"$BOB_USER\"}" | sed -E 's/.*"conversation_id":"([^"]+)".*/\1/')
call "$ALICE_TOKEN" POST "$API/conversations/$PLAIN/messages" "{\"body\":\"hello in plain text\"}"
call "$ALICE_TOKEN" GET "$API/conversations/$PLAIN/messages"
call "$ALICE_TOKEN" GET "$API/conversations/$PLAIN/roster"
