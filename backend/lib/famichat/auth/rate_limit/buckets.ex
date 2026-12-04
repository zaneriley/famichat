defmodule Famichat.Auth.RateLimit.Buckets do
  @moduledoc "Canonical auth rate limit buckets."

  @type t ::
          :"invite.issue"
          | :"invite.accept"
          | :"pairing.redeem"
          | :"pairing.reissue"
          | :"passkey.registration"
          | :"passkey.assertion"
          | :"session.refresh"
          | :"recovery.issue"
          | :"passkey.reissue"
          | :"recovery.redeem"
end
