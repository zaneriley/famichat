defmodule FamichatWeb.API.BlobController do
  @moduledoc """
  Blobs: the encrypted bytes of attachments (ATT-01, ATT-02). The rules are
  in `Famichat.Chat.Blobs`. A segment travels as raw bytes
  (`application/octet-stream`), not JSON.
  """
  use FamichatWeb, :controller

  alias Famichat.Chat.{Blobs, MessageRateLimiter}

  @doc """
  POST /api/v1/conversations/:id/blobs with `{"size": <sealed bytes>}`.

  Answers 201 with the blob id, the number of segments and the bytes of
  each segment but the last. 404 when the person is not a member, 413 over
  the file limit or the family limit, 429 at the send rate limit.
  """
  def create(
        %{assigns: %{current_user_id: user_id, current_device_id: device_id}} =
          conn,
        %{"id" => conversation_id} = params
      ) do
    with :ok <- check_rate(conversation_id, user_id, device_id),
         {:ok, blob} <-
           Blobs.create(user_id, device_id, conversation_id, params["size"]) do
      segment = Blobs.segment_bytes()

      conn
      |> put_status(:created)
      |> json(%{
        data: %{
          id: blob.id,
          size: blob.size,
          segments: div(blob.size + segment - 1, segment),
          segment_bytes: segment
        }
      })
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc """
  PUT /api/v1/blobs/:id/segments/:n with the segment's bytes.

  204 when stored, or when the same bytes are already there. 404 for a blob
  that is not this device's, 409 for other bytes, 422 for a segment number or length that the size does not
  allow, 413 for a body longer than a segment.
  """
  def put_segment(
        %{assigns: %{current_user_id: user_id, current_device_id: device_id}} =
          conn,
        %{"id" => blob_id, "n" => n}
      ) do
    with {:ok, bytes, conn} <- read_segment(conn),
         :ok <- Blobs.put_segment(user_id, device_id, blob_id, n, bytes) do
      send_resp(conn, :no_content, "")
    else
      {:error, reason, conn} -> refuse(conn, reason)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc """
  GET /api/v1/blobs/:id/segments/:n: the segment's bytes, for a person who
  may read the message that names the blob. Every other request is 404,
  the same as a blob that does not exist.
  """
  def show_segment(%{assigns: %{current_user_id: user_id}} = conn, %{
        "id" => blob_id,
        "n" => n
      }) do
    case Blobs.segment(user_id, blob_id, n) do
      {:ok, bytes} ->
        conn
        |> put_resp_content_type("application/octet-stream", nil)
        |> put_resp_header("cache-control", "private, no-store")
        |> send_resp(:ok, bytes)

      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  # The body, at most one segment long.
  defp read_segment(conn) do
    case Plug.Conn.read_body(conn,
           length: Blobs.segment_bytes(),
           read_length: 65_536
         ) do
      {:ok, bytes, conn} -> {:ok, bytes, conn}
      {:more, _partial, conn} -> {:error, :segment_too_large, conn}
      {:error, _reason} -> {:error, :unreadable, conn}
    end
  end

  # A new blob counts against the limits for the parts of files
  # (`MessageRateLimiter`, kind `:media`).
  defp check_rate(conversation_id, user_id, device_id) do
    MessageRateLimiter.check(
      %{sender_id: user_id, conversation_id: conversation_id},
      device_id,
      :media
    )
  end

  defp refuse(conn, {:rate_limited, retry_in}) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_in))
    |> refuse(:too_many_requests, "rate_limited", %{retry_in: retry_in})
  end

  defp refuse(conn, :not_found), do: refuse(conn, :not_found, "not_found")

  defp refuse(conn, {:invalid, :size}),
    do:
      refuse(conn, :unprocessable_entity, "invalid_request", %{size: "invalid"})

  defp refuse(conn, {:too_large, max}),
    do: refuse(conn, 413, "blob_too_large", %{max_bytes: max})

  defp refuse(conn, {:over_limit, limit}),
    do: refuse(conn, 413, "family_limit", %{limit_bytes: limit})

  defp refuse(conn, :conflict), do: refuse(conn, :conflict, "segment_conflict")

  defp refuse(conn, :invalid),
    do: refuse(conn, :unprocessable_entity, "invalid_segment")

  defp refuse(conn, :segment_too_large),
    do:
      refuse(conn, 413, "segment_too_large", %{max_bytes: Blobs.segment_bytes()})

  defp refuse(conn, :unreadable),
    do: refuse(conn, :bad_request, "invalid_request")

  defp refuse(conn, status, code, details \\ nil) do
    error = if details, do: %{code: code, details: details}, else: %{code: code}

    conn
    |> put_status(status)
    |> json(%{error: error})
  end
end
