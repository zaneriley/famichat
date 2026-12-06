defmodule Famichat.CoreHost do
  @moduledoc """
  A test host that drives real client cores against the real server API.

  Each device runs `famichat_mls_core` through its JSON host interface
  (`Famichat.MlsTestClient.core_step/4`), as the browser will. The host only
  moves JSON: it gives the core the server's answers and sends the core's
  requests to the server's routes. It decides nothing about MLS.

  The server pushes new rows on a channel; this host reads the log of each
  device instead, until no device has anything left to do (`settle/1`).
  """
  import Phoenix.ConnTest
  import Plug.Conn, only: [put_req_header: 3]

  alias Famichat.Auth.Sessions
  alias Famichat.MlsTestClient

  @endpoint FamichatWeb.Endpoint

  defstruct conversation_id: nil,
            restart: false,
            devices: %{},
            order: [],
            queue: [],
            progress: 0

  @type device :: %{
          core: reference(),
          user_id: Ecto.UUID.t(),
          authorization: String.t(),
          read_to: non_neg_integer(),
          welcomes_to: non_neg_integer(),
          shown: [{pos_integer(), Ecto.UUID.t(), String.t()}],
          attachments: [{pos_integer(), Ecto.UUID.t(), map()}],
          sent: [{pos_integer(), Ecto.UUID.t()}],
          stopped: String.t() | nil,
          welcome_refused: non_neg_integer()
        }

  @type t :: %__MODULE__{
          conversation_id: Ecto.UUID.t(),
          restart: boolean(),
          devices: %{Ecto.UUID.t() => device()},
          order: [Ecto.UUID.t()],
          queue: [{Ecto.UUID.t(), map()}],
          progress: non_neg_integer()
        }

  @doc """
  A host for one conversation. With `restart: true`, each device saves
  everything after each step and starts again from what it saved, as a
  browser tab that is closed after every step.
  """
  @spec new(Ecto.UUID.t(), keyword()) :: t()
  def new(conversation_id, opts \\ []),
    do: %__MODULE__{
      conversation_id: conversation_id,
      restart: Keyword.get(opts, :restart, false)
    }

  @doc """
  Signs in a new device of `user`, makes its core, and uploads
  `key_packages` one-time KeyPackages and a last-resort one.
  """
  @spec add_device(t(), map(), keyword()) :: {t(), Ecto.UUID.t()}
  def add_device(host, user, opts \\ []) do
    device_id = Ecto.UUID.generate()

    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: device_id, user_agent: "core-host", ip: "127.0.0.1"},
        remember_device?: true
      )

    core = ok!(MlsTestClient.core_new(device_id, user.id))
    now = now()

    key_packages =
      for _ <- 1..Keyword.get(opts, :key_packages, 2),
          do: ok!(MlsTestClient.core_key_package(core, now, false))

    device = %{
      core: core,
      user_id: user.id,
      authorization: "Bearer #{session.access_token}",
      read_to: 0,
      welcomes_to: 0,
      shown: [],
      attachments: [],
      sent: [],
      stopped: nil,
      welcome_refused: 0
    }

    %{status: 201} =
      request(device, :post, "/api/v1/me/key_packages", %{
        "key_packages" => key_packages,
        "last_resort_key_package" =>
          ok!(MlsTestClient.core_key_package(core, now, true))
      })

    host = %{
      host
      | devices: Map.put(host.devices, device_id, device),
        order: host.order ++ [device_id]
    }

    {host, device_id}
  end

  @doc "Forgets a device whose sessions the server ended (revoked)."
  @spec drop_device(t(), Ecto.UUID.t()) :: t()
  def drop_device(host, device_id) do
    %{
      host
      | devices: Map.delete(host.devices, device_id),
        order: List.delete(host.order, device_id),
        queue: Enum.reject(host.queue, fn {id, _} -> id == device_id end)
    }
  end

  @doc "The person on `device_id` makes the conversation's group."
  @spec new_conversation(t(), Ecto.UUID.t()) :: t()
  def new_conversation(host, device_id),
    do: step(host, device_id, %{"type" => "new_conversation"})

  @doc "The person on `device_id` sends `text`."
  @spec send_text(t(), Ecto.UUID.t(), String.t()) :: {t(), Ecto.UUID.t()}
  def send_text(host, device_id, text),
    do: send_message(host, device_id, %{"text" => text})

  @doc """
  The person on `device_id` sends a file: `attachment` has the fields of
  the core's `send` event (blob id, key, hash, size, type, name, ...).
  """
  @spec send_attachment(t(), Ecto.UUID.t(), map()) :: {t(), Ecto.UUID.t()}
  def send_attachment(host, device_id, attachment),
    do: send_message(host, device_id, %{"attachment" => attachment})

  @doc "Sends the full file of an earlier attachment (named by its display copy's blob)."
  @spec send_original(t(), Ecto.UUID.t(), map()) :: {t(), Ecto.UUID.t()}
  def send_original(host, device_id, original),
    do: send_message(host, device_id, %{"original" => original})

  defp send_message(host, device_id, message) do
    id = Ecto.UUID.generate()

    host =
      step(
        host,
        device_id,
        Map.merge(message, %{"type" => "send", "client_message_id" => id})
      )

    {host, id}
  end

  @doc "Gives `event` (one JSON object as a map) to the core of a device."
  @spec step(t(), Ecto.UUID.t(), map()) :: t()
  def step(host, device_id, event) do
    device = Map.fetch!(host.devices, device_id)

    outputs =
      device.core
      |> MlsTestClient.core_step(
        host.conversation_id,
        now(),
        Jason.encode!(event)
      )
      |> ok!()
      |> Jason.decode!()

    host = %{host | queue: host.queue ++ Enum.map(outputs, &{device_id, &1})}
    if host.restart, do: restart(host, device_id), else: host
  end

  # Saves the device, drops the core, and loads a new core from the save.
  defp restart(host, device_id) do
    update(host, device_id, fn device ->
      saved = ok!(MlsTestClient.core_save(device.core))
      %{device | core: ok!(MlsTestClient.core_load(saved))}
    end)
  end

  @doc """
  Carries out every output, then gives each device a timer tick, until a
  tick brings nothing new: no row, no Welcome, no post and nothing shown.
  Raises after `max` rounds of ticks.
  """
  @spec settle(t(), pos_integer()) :: t()
  def settle(host, max \\ 50)
  def settle(_host, 0), do: raise("core host: no end after many ticks")

  def settle(host, max) do
    host = run(host)
    before = host.progress
    host = host |> tick() |> run()
    if host.progress == before, do: host, else: settle(host, max - 1)
  end

  defp run(%{queue: []} = host), do: host

  defp run(%{queue: [{device_id, output} | rest]} = host) do
    host = %{host | queue: rest}

    if Map.has_key?(host.devices, device_id),
      do: host |> carry_out(device_id, output) |> run(),
      else: run(host)
  end

  # What a browser does on its timer tick: it reads the rows it has not
  # read (the channel pushes them), gets a tick (`retry`: a device outside
  # the group looks for its Welcome), and reads the roster (the server does
  # not push a roster change yet).
  defp tick(host) do
    Enum.reduce(host.order, host, fn device_id, host ->
      if host.devices[device_id].stopped do
        host
      else
        host
        |> read_rows(device_id, host.devices[device_id].read_to)
        |> step(device_id, %{"type" => "retry"})
        |> carry_out(device_id, %{"type" => "fetch_roster"})
      end
    end)
  end

  @doc "The files a device showed, in log order: `{seq, sender device, attachment}`."
  @spec attachments(t(), Ecto.UUID.t()) :: [
          {pos_integer(), Ecto.UUID.t(), map()}
        ]
  def attachments(host, device_id),
    do: Enum.reverse(host.devices[device_id].attachments)

  @doc "What a device showed, in log order: `{seq, sender device, text}`."
  @spec shown(t(), Ecto.UUID.t()) :: [
          {pos_integer(), Ecto.UUID.t(), String.t()}
        ]
  def shown(host, device_id), do: Enum.reverse(host.devices[device_id].shown)

  @doc "The messages of a device that are in the log: `{seq, client message id}`."
  @spec sent(t(), Ecto.UUID.t()) :: [{pos_integer(), Ecto.UUID.t()}]
  def sent(host, device_id), do: Enum.reverse(host.devices[device_id].sent)

  @doc "Why a device stopped, or nil."
  @spec stopped(t(), Ecto.UUID.t()) :: String.t() | nil
  def stopped(host, device_id), do: host.devices[device_id].stopped

  # -- Outputs ----------------------------------------------------------------

  defp carry_out(host, device_id, %{"type" => "post", "body" => body}) do
    device = host.devices[device_id]

    case request(device, :post, base(host) <> "/messages", body) do
      %{status: status} when status in [200, 201] ->
        moved(host)

      %{
        status: 409,
        body: %{"error" => %{"code" => "stale", "details" => state}}
      } ->
        step(host, device_id, %{"type" => "stale", "state" => state})

      # The core reads the close row in the log and stops there.
      %{status: 409, body: %{"error" => %{"code" => "conversation_closed"}}} ->
        host

      other ->
        raise "core host: post refused: #{inspect(other)}"
    end
  end

  defp carry_out(host, device_id, %{
         "type" => "claim_key_packages",
         "body" => body
       }) do
    %{status: 200, body: %{"data" => claimed}} =
      request(
        host.devices[device_id],
        :post,
        base(host) <> "/key_packages/claim",
        body
      )

    step(host, device_id, %{"type" => "key_packages", "claimed" => claimed})
  end

  defp carry_out(host, device_id, %{"type" => "start_wait"}),
    do: step(host, device_id, %{"type" => "wait_elapsed"})

  defp carry_out(host, device_id, %{"type" => "fetch_log", "after" => after_seq}),
       do: read_rows(host, device_id, after_seq)

  defp carry_out(host, device_id, %{"type" => "fetch_roster"}) do
    %{status: 200, body: %{"data" => state}} =
      request(host.devices[device_id], :get, base(host) <> "/roster")

    step(host, device_id, %{"type" => "roster", "state" => state})
  end

  # Only the Welcomes after the last one given: the host keeps the cursor.
  defp carry_out(host, device_id, %{"type" => "fetch_welcome"}) do
    after_seq = host.devices[device_id].welcomes_to

    %{status: 200, body: %{"data" => welcomes}} =
      request(
        host.devices[device_id],
        :get,
        base(host) <> "/welcomes?after=#{after_seq}"
      )

    Enum.reduce(welcomes, host, fn welcome, host ->
      host
      |> moved()
      |> update(device_id, &%{&1 | welcomes_to: welcome["message_seq"]})
      |> step(device_id, %{"type" => "welcome", "welcome" => welcome})
    end)
  end

  defp carry_out(host, device_id, %{"type" => "show"} = shown) do
    host
    |> moved()
    |> update(device_id, fn d ->
      entry = {shown["message_seq"], shown["sender_device_id"], shown["text"]}
      d = %{d | shown: [entry | d.shown]}

      # An attachment, or the `original` (full file) of an earlier one.
      case shown["attachment"] || shown["original"] do
        nil ->
          d

        attachment ->
          file = {shown["message_seq"], shown["sender_device_id"], attachment}
          %{d | attachments: [file | d.attachments]}
      end
    end)
  end

  defp carry_out(host, device_id, %{"type" => "sent"} = sent) do
    host
    |> moved()
    |> update(device_id, fn d ->
      %{d | sent: [{sent["message_seq"], sent["client_message_id"]} | d.sent]}
    end)
  end

  defp carry_out(host, device_id, %{"type" => "welcome_refused"}),
    do:
      host
      |> moved()
      |> update(device_id, &%{&1 | welcome_refused: &1.welcome_refused + 1})

  defp carry_out(host, device_id, %{"type" => "stopped", "report" => report}),
    do: host |> moved() |> update(device_id, &%{&1 | stopped: report})

  # -- Reading the log --------------------------------------------------------

  defp read_rows(host, device_id, after_seq) do
    %{status: 200, body: %{"data" => rows}} =
      request(
        host.devices[device_id],
        :get,
        base(host) <> "/messages?" <> page(after_seq)
      )

    host =
      Enum.reduce(rows, host, fn row, host ->
        host
        |> moved()
        |> update(
          device_id,
          &%{&1 | read_to: max(&1.read_to, row["message_seq"])}
        )
        |> step(device_id, %{"type" => "row", "row" => row})
      end)

    if length(rows) == 100,
      do: read_rows(host, device_id, List.last(rows)["message_seq"]),
      else: host
  end

  # -- Helpers ----------------------------------------------------------------

  # `after` must be 1 or more; without it the log starts at its first row.
  defp page(0), do: "limit=100"
  defp page(after_seq), do: "after=#{after_seq}&limit=100"

  defp moved(host), do: %{host | progress: host.progress + 1}

  defp update(host, device_id, fun),
    do: %{host | devices: Map.update!(host.devices, device_id, fun)}

  defp base(host), do: "/api/v1/conversations/#{host.conversation_id}"

  defp request(device, method, path, body \\ nil) do
    conn =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", device.authorization)

    conn =
      case method do
        :get -> get(conn, path)
        :post -> post(conn, path, body)
      end

    %{status: conn.status, body: Jason.decode!(conn.resp_body)}
  end

  defp now, do: System.os_time(:second)

  defp ok!({:ok, value}), do: value
  defp ok!({:error, reason}), do: raise("core host: #{reason}")
end
