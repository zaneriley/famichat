defmodule Famichat.Chat.MessageRateLimiterTest do
  use ExUnit.Case, async: false

  alias Famichat.Chat.MessageRateLimiter

  setup do
    original_config = Application.get_env(:famichat, MessageRateLimiter)
    MessageRateLimiter.reset_for_test()

    on_exit(fn ->
      MessageRateLimiter.reset_for_test()

      if is_nil(original_config) do
        Application.delete_env(:famichat, MessageRateLimiter)
      else
        Application.put_env(:famichat, MessageRateLimiter, original_config)
      end
    end)

    :ok
  end

  # req: ATT-12
  test "the parts of a file have their own, larger limit than messages" do
    params = %{sender_id: "u1", conversation_id: "c1"}
    now = 1_000_000_000

    for i <- 0..19 do
      assert :ok = MessageRateLimiter.check_at(params, "device-1", now + i)
    end

    assert {:error, {:rate_limited, _}} =
             MessageRateLimiter.check_at(params, "device-1", now + 20)

    # The 20 messages took nothing from the limit for the parts of files:
    # a movie's copy in 16 pieces (a blob and a follow each) still goes.
    for i <- 0..59 do
      assert :ok =
               MessageRateLimiter.check_at(params, "device-1", now + i, :media)
    end

    assert {:error, {:rate_limited, _}} =
             MessageRateLimiter.check_at(params, "device-1", now + 60, :media)

    assert MessageRateLimiter.window_limit(:media_device_burst) == 60
  end

  test "exposes configured user sustained window" do
    assert MessageRateLimiter.window_limit(:msg_user_sustained) == 180
  end

  test "fails closed when limiter subject is invalid" do
    assert {:error, {:rate_limited, retry_in}} =
             MessageRateLimiter.check(%{}, "device-1")

    assert retry_in > 0

    assert {:error, {:rate_limited, retry_in}} =
             MessageRateLimiter.check(
               %{"sender_id" => "", "conversation_id" => "c1"},
               "device-1"
             )

    assert retry_in > 0

    assert {:error, {:rate_limited, _retry_in}} =
             MessageRateLimiter.check(:not_a_map, "device-1")
  end

  test "applies sustained limits across devices for the same sender" do
    Application.put_env(:famichat, MessageRateLimiter,
      windows: [
        %{
          bucket: :msg_device_burst,
          key: [:device_id],
          limit: 100,
          interval: 60
        },
        %{
          bucket: :msg_device_sustained,
          key: [:device_id],
          limit: 100,
          interval: 60
        },
        %{
          bucket: :msg_user_sustained,
          key: [:sender_id],
          limit: 3,
          interval: 60
        }
      ]
    )

    params = %{"sender_id" => "user-1", "conversation_id" => "conversation-1"}

    assert :ok = MessageRateLimiter.check(params, "device-a")
    assert :ok = MessageRateLimiter.check(params, "device-b")
    assert :ok = MessageRateLimiter.check(params, "device-c")

    assert {:error, {:rate_limited, retry_in}} =
             MessageRateLimiter.check(params, "device-d")

    assert retry_in > 0
  end

  @tag req: "MSG-05"
  test "a burst that crosses a window edge gets the limit, not twice the limit" do
    Application.put_env(:famichat, MessageRateLimiter,
      windows: [
        %{bucket: :msg_device_burst, key: [:device_id], limit: 20, interval: 10}
      ]
    )

    params = %{"sender_id" => "user-1", "conversation_id" => "conversation-1"}
    edge = 1_800_000_000_000

    for n <- 1..20 do
      assert :ok =
               MessageRateLimiter.check_at(params, "device-a", edge - 50 + n)
    end

    # A fixed window starts again from zero at the edge and lets these
    # through; the share of the previous window still counts.
    for offset <- [1, 100, 1_000] do
      assert {:error, {:rate_limited, retry_in}} =
               MessageRateLimiter.check_at(params, "device-a", edge + offset)

      assert retry_in > 0
    end

    # The previous window's share falls as the interval slides past it.
    assert :ok =
             MessageRateLimiter.check_at(params, "device-a", edge + 9_000)
  end
end
