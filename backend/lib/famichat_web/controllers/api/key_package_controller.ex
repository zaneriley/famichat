defmodule FamichatWeb.API.KeyPackageController do
  @moduledoc """
  KeyPackages of the MLS delivery service (ADR 013). All bytes are base64.
  """
  use FamichatWeb, :controller

  alias Famichat.Chat.KeyPackages

  @doc """
  Uploads KeyPackages of the authenticated device.

  POST /api/v1/me/key_packages

      {"key_packages": ["<base64>", ...], "last_resort_key_package": "<base64>"}

  The first upload sets the MLS credential and the signature key of the
  device, read from the KeyPackage. Another active device requires an
  `approval` object containing `by` (device id) and `signature` (base64).
  A missing or invalid proof returns 409. A later upload with another signature key
  is refused with 409.
  """
  def create(conn, params) do
    with {:ok, key_packages} <- decode_list(params["key_packages"] || []),
         {:ok, last_resort} <-
           decode_optional(params["last_resort_key_package"]),
         {:ok, supply} <-
           KeyPackages.publish(
             sender(conn),
             key_packages,
             last_resort,
             params["approval"]
           ) do
      conn
      |> put_status(:created)
      |> json(%{data: supply})
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  @doc """
  Says how many KeyPackages the authenticated device has left.

  GET /api/v1/me/key_packages
  """
  def show(conn, _params) do
    case KeyPackages.supply(sender(conn)) do
      {:ok, %{signature_key: key} = supply} ->
        json(conn, %{data: %{supply | signature_key: key && Base.encode64(key)}})

      {:error, reason} ->
        error(conn, reason)
    end
  end

  @doc """
  Claims one KeyPackage for each device the caller wants to add to a
  conversation.

  POST /api/v1/conversations/:id/key_packages/claim

      {"device_ids": ["<device id>", ...]}
  """
  def claim(conn, %{"id" => conversation_id} = params) do
    case KeyPackages.claim(conversation_id, sender(conn), params["device_ids"]) do
      {:ok, claimed} ->
        json(conn, %{data: Enum.map(claimed, &present_claimed/1)})

      {:error, reason} ->
        error(conn, reason)
    end
  end

  defp sender(%{
         assigns: %{current_user_id: user_id, current_device_id: device_id}
       }),
       do: %{user_id: user_id, device_id: device_id}

  defp present_claimed(claimed) do
    %{
      device_id: claimed.device_id,
      key_package: claimed.key_package && Base.encode64(claimed.key_package),
      last_resort: claimed.last_resort
    }
  end

  defp decode_list(values) when is_list(values) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, decoded} ->
      case decode(value) do
        {:ok, bytes} -> {:cont, {:ok, [bytes | decoded]}}
        :error -> {:halt, {:error, {:invalid, :key_packages, :base64}}}
      end
    end)
    |> case do
      {:ok, decoded} -> {:ok, Enum.reverse(decoded)}
      error -> error
    end
  end

  defp decode_list(_values), do: {:error, {:invalid, :key_packages, :format}}

  defp decode_optional(nil), do: {:ok, nil}

  defp decode_optional(value) do
    case decode(value) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, {:invalid, :last_resort_key_package, :base64}}
    end
  end

  defp decode(value) when is_binary(value) and value != "",
    do: Base.decode64(value)

  defp decode(_value), do: :error

  defp error(conn, {:invalid, field, reason}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      error: %{
        code: "invalid_request",
        details: %{Atom.to_string(field) => Atom.to_string(reason)}
      }
    })
  end

  defp error(conn, {:too_large, field, max_bytes}) do
    conn
    |> put_status(413)
    |> json(%{
      error: %{
        code: "key_package_too_large",
        details: %{field: field, max_bytes: max_bytes}
      }
    })
  end

  defp error(conn, {:not_in_roster, device_ids}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      error: %{code: "not_in_roster", details: %{device_ids: device_ids}}
    })
  end

  defp error(conn, reason)
       when reason in [
              :signature_key_mismatch,
              :signature_key_in_use,
              :approval_required,
              :invalid_approval
            ] do
    conn
    |> put_status(:conflict)
    |> json(%{error: %{code: Atom.to_string(reason)}})
  end

  defp error(conn, :device_not_active) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: %{code: "device_not_active"}})
  end

  defp error(conn, :not_found) do
    conn
    |> put_status(:not_found)
    |> json(%{error: %{code: "not_found"}})
  end
end
