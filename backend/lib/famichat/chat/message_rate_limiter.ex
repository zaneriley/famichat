defmodule Famichat.Chat.MessageRateLimiter do
  @moduledoc false

  use GenServer

  @table :chat_send_rate_limiter
  @cleanup_interval_ms :timer.seconds(30)

  @default_windows [
    %{bucket: :msg_device_burst, key: [:device_id], limit: 20, interval: 10},
    %{
      bucket: :msg_device_sustained,
      key: [:device_id],
      limit: 120,
      interval: 60
    },
    %{
      bucket: :msg_user_sustained,
      key: [:sender_id],
      limit: 180,
      interval: 60
    }
  ]

  # The parts of a file that come after its message (video loop V11): a new
  # blob, and a follow post that ties blobs to an earlier message. A movie's
  # display copy comes in up to 16 pieces, each a blob and a follow, so
  # these have their own, larger limits; a message ties at most 18 blobs
  # (migration 20261217100000), which bounds the follows per message.
  @media_windows [
    %{bucket: :media_device_burst, key: [:device_id], limit: 60, interval: 10},
    %{
      bucket: :media_device_sustained,
      key: [:device_id],
      limit: 300,
      interval: 60
    }
  ]

  @type window :: %{
          bucket: atom(),
          key: [atom()],
          limit: pos_integer(),
          interval: pos_integer()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @typedoc "What is sent: a message, or a blob or follow of a file (`:media`)."
  @type kind :: :message | :media

  @spec check(map(), Ecto.UUID.t(), kind()) ::
          :ok | {:error, {:rate_limited, pos_integer()}}
  def check(message_params, device_id, kind \\ :message),
    do:
      check_at(
        message_params,
        device_id,
        System.system_time(:millisecond),
        kind
      )

  @doc false
  # `check/2` at a given time in milliseconds, so tests can place sends on
  # both sides of a window edge.
  @spec check_at(term(), term(), integer(), kind()) ::
          :ok | {:error, {:rate_limited, pos_integer()}}
  def check_at(message_params, device_id, now_ms, kind \\ :message)

  def check_at(message_params, device_id, now_ms, kind)
      when is_map(message_params) and is_binary(device_id) do
    sender_id =
      Map.get(message_params, :sender_id) ||
        Map.get(message_params, "sender_id")

    conversation_id =
      Map.get(message_params, :conversation_id) ||
        Map.get(message_params, "conversation_id")

    subject = %{
      sender_id: sender_id,
      conversation_id: conversation_id,
      device_id: device_id
    }

    if valid_subject?(subject) do
      ensure_table!()
      do_check(subject, now_ms, windows_for(kind))
    else
      deny_invalid_subject(subject)
    end
  end

  def check_at(_message_params, _device_id, _now_ms, _kind),
    do: deny_invalid_subject(%{})

  @doc false
  @spec window_limit(atom()) :: pos_integer() | nil
  def window_limit(bucket) when is_atom(bucket) do
    (configured_windows() ++ @media_windows)
    |> Enum.find_value(fn %{bucket: configured_bucket, limit: limit} ->
      if configured_bucket == bucket, do: limit
    end)
  end

  @doc false
  @spec reset_for_test() :: :ok
  def reset_for_test do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ ->
        :ets.delete_all_objects(@table)
        :ok
    end
  end

  @impl true
  def init(_opts) do
    ensure_table!()
    schedule_cleanup()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:cleanup, state) do
    cleanup_expired_windows()
    schedule_cleanup()
    {:noreply, state}
  end

  defp windows_for(:media), do: @media_windows
  defp windows_for(_message), do: configured_windows()

  defp do_check(subject, now_ms, windows) do
    Enum.reduce_while(windows, :ok, fn window, :ok ->
      case check_window(window, subject, now_ms) do
        :ok ->
          {:cont, :ok}

        {:error, {:rate_limited, _retry_in}} = error ->
          {:halt, error}
      end
    end)
  end

  @spec check_window(window(), map(), integer()) ::
          :ok | {:error, {:rate_limited, pos_integer()}}
  defp check_window(window, subject, now_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        ensure_table!()

        case :ets.whereis(@table) do
          :undefined -> :ok
          _ -> do_check_window(window, subject, now_ms)
        end

      _ ->
        do_check_window(window, subject, now_ms)
    end
  end

  # A sliding window: the count of the current fixed window plus the share of
  # the previous window that still lies inside the last `interval`. A plain
  # fixed window starts again from zero at each edge, so a burst that crosses
  # an edge could send up to twice the limit.
  defp do_check_window(window, subject, now_ms) do
    interval_ms = window.interval * 1000
    window_start = now_ms - rem(now_ms, interval_ms)
    subject_key = build_subject_key(window.key, subject)
    counter_key = {window.bucket, subject_key, window_start}
    previous_key = {window.bucket, subject_key, window_start - interval_ms}

    count =
      :ets.update_counter(
        @table,
        counter_key,
        {2, 1},
        # Kept one more interval: the next window reads it as its previous.
        {counter_key, 0, window_start + 2 * interval_ms}
      )

    previous_share =
      previous_count(previous_key) * (interval_ms - (now_ms - window_start)) /
        interval_ms

    if count + previous_share <= window.limit do
      :ok
    else
      retry_in = max(1, div(window_start + interval_ms - now_ms + 999, 1000))

      :telemetry.execute(
        [:famichat, :rate_limiter, :throttled],
        %{count: 1},
        %{bucket: window.bucket}
      )

      {:error, {:rate_limited, retry_in}}
    end
  end

  defp previous_count(key) do
    case :ets.lookup(@table, key) do
      [{^key, count, _expires_at}] -> count
      [] -> 0
    end
  end

  defp deny_invalid_subject(subject) do
    :telemetry.execute(
      [:famichat, :rate_limiter, :invalid_subject],
      %{count: 1},
      %{missing_fields: missing_subject_fields(subject)}
    )

    {:error, {:rate_limited, 1}}
  end

  defp missing_subject_fields(subject) do
    [:sender_id, :conversation_id, :device_id]
    |> Enum.reject(fn field ->
      case Map.get(subject, field) do
        value when is_binary(value) and value != "" -> true
        _ -> false
      end
    end)
  end

  @spec build_subject_key([atom()], map()) :: term()
  defp build_subject_key(key_fields, subject) do
    values =
      Enum.map(key_fields, fn key_field ->
        Map.fetch!(subject, key_field)
      end)

    case values do
      [single] -> single
      _ -> List.to_tuple(values)
    end
  end

  defp valid_subject?(%{
         sender_id: sender_id,
         device_id: device_id,
         conversation_id: conversation_id
       }) do
    present_identifier?(sender_id) and present_identifier?(device_id) and
      present_identifier?(conversation_id)
  end

  defp present_identifier?(value), do: is_binary(value) and value != ""

  @spec configured_windows() :: [window()]
  defp configured_windows do
    case Application.get_env(:famichat, __MODULE__) do
      nil ->
        @default_windows

      config when is_list(config) ->
        config
        |> Keyword.get(:windows, @default_windows)
        |> normalize_windows()

      config when is_map(config) ->
        config
        |> Map.get(:windows, Map.get(config, "windows", @default_windows))
        |> normalize_windows()

      _ ->
        @default_windows
    end
  end

  @spec normalize_windows(term()) :: [window()]
  defp normalize_windows(windows) when is_list(windows) do
    windows
    |> Enum.map(&normalize_window/1)
    |> Enum.filter(& &1)
  end

  defp normalize_windows(_), do: @default_windows

  @spec normalize_window(term()) :: window() | nil
  defp normalize_window(window) when is_map(window) do
    candidate =
      Map.new([:bucket, :key, :limit, :interval], fn field ->
        {field, window_field(window, field)}
      end)

    if valid_window?(candidate), do: candidate, else: nil
  end

  defp normalize_window(_), do: nil

  # Accepts atom or string keys.
  defp window_field(window, field) do
    Map.get(window, field) || Map.get(window, Atom.to_string(field))
  end

  defp valid_window?(%{
         bucket: bucket,
         key: [_ | _],
         limit: limit,
         interval: interval
       })
       when is_atom(bucket) and is_integer(limit) and limit > 0 and
              is_integer(interval) and interval > 0,
       do: true

  defp valid_window?(_candidate), do: false

  defp ensure_table! do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [
          :named_table,
          :set,
          :public,
          read_concurrency: true,
          write_concurrency: true
        ])

      _ ->
        :ok
    end
  end

  defp cleanup_expired_windows do
    now = System.system_time(:millisecond)

    :ets.select_delete(@table, [
      {{:_, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}
    ])

    :ok
  end

  defp schedule_cleanup do
    Process.send_after(self(), :cleanup, @cleanup_interval_ms)
  end
end
