defmodule Famichat.Repo.Migrations.DropMagicLinkAndOtpTokenKinds do
  use Ecto.Migration

  # Magic-link and OTP sign-in were removed (decision 2026-12-04: drop
  # stored email). Outstanding tokens of those kinds can no longer be
  # redeemed, so delete them and narrow the kind check to the live kinds.

  def up do
    execute("ALTER TABLE user_tokens DROP CONSTRAINT IF EXISTS user_tokens_kind_check")
    execute("DELETE FROM user_tokens WHERE kind IN ('magic_link', 'otp')")

    execute("""
    ALTER TABLE user_tokens ADD CONSTRAINT user_tokens_kind_check
      CHECK (kind IN (
        'invite', 'pair_qr', 'pair_admin_code', 'invite_registration',
        'passkey_registration', 'passkey_assertion', 'recovery', 'access',
        'session_refresh', 'channel_bootstrap', 'family_setup'
      ))
    """)
  end

  def down do
    execute("ALTER TABLE user_tokens DROP CONSTRAINT IF EXISTS user_tokens_kind_check")

    execute("""
    ALTER TABLE user_tokens ADD CONSTRAINT user_tokens_kind_check
      CHECK (kind IN (
        'invite', 'pair_qr', 'pair_admin_code', 'invite_registration',
        'passkey_registration', 'passkey_assertion', 'magic_link',
        'otp', 'recovery', 'access', 'session_refresh', 'channel_bootstrap',
        'family_setup'
      ))
    """)
  end
end
