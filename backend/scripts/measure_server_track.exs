# Measures what the server track says it does (stable device id, and the
# server as an MLS delivery service, ADR 013) against a real running system.
#
#     scripts/measure_server_track.sh .tmp/measure_server_track.json
#
# With the dev stack up, from backend/ on the host:
#
#     ./run cmd scripts/measure_server_track.sh .tmp/measure_server_track.json
#
# Without the wrapper (plain mix; config/test.exs needs SECRET_KEY_BASE):
#
#     MIX_ENV=test mix run --no-start scripts/measure_server_track.exs \
#       .tmp/measure_server_track.json
#
# What it does:
#
#   * It makes its own database `famichat_measure_<time>_<random>` on the
#     configured PostgreSQL server, migrates it, and drops it at the end (also
#     when a measurement fails). It never opens the dev or test database.
#     `--no-start` is required: the script starts the application itself, after
#     it has pointed the repo at the scratch database.
#   * It starts the real application with the real HTTP endpoint on a free
#     local port. The repo uses the normal connection pool (no sandbox), so
#     every row is committed.
#   * Each claim is measured from outside: HTTP requests (with a cookie jar for
#     the sign-in claims) and separate PostgreSQL connections for the races.
#     The output says which layer each number comes from.
#   * Each claim has a control: the same measurement in a state where the claim
#     is false. The control must report a violation. A claim whose control
#     does not detect the broken state is a FAIL.
#
# Output: one table on stdout, the same as JSON in the file named by the first
# argument, exit status 1 when a claim fails or a control does not detect.
# Progress goes to stderr. Token values and message bytes are never printed.
#
# Environment variables (all optional):
#
#   MEASURE_BIND          address the endpoint binds, default 127.0.0.1
#   MEASURE_PORT          port, default: a free port
#   MEASURE_HTTP_ROUNDS   conversation resets for the HTTP commit race
#                         (each gives two rounds: epoch 0 and epoch 1), default 20
#   MEASURE_HTTP_WRITERS  concurrent HTTP writers per round, default 12
#   MEASURE_DB_ROUNDS     conversations for the database commit race (each
#                         gives two rounds), default 200
#   MEASURE_DB_WRITERS    concurrent database writers per round, default 8
#   MEASURE_ROSTER_STEPS  random roster changes for claim 17, default 150
#   MEASURE_ROSTER_READERS, MEASURE_ROSTER_READS
#                         concurrent roster readers and reads each (claim 18),
#                         default 6 and 60
#   MEASURE_RESTART_TRIALS
#                         groups for claim 19 (half orphaned), default 30
#   MEASURE_RESTART_ROUNDS, MEASURE_RESTART_RACERS
#                         orphaned groups and devices racing in each (claim 20),
#                         default 20 and 8
#   MEASURE_KEEP_DB=1     do not drop the scratch database (to look at it)
#   MEASURE_RECORD_PLAIN_SHAPE=1
#                         only print the JSON keys of a plain text send and
#                         read. Run on main, this gives the recorded keys that
#                         claim 4 compares with.
#
# Every device has its own real OpenMLS client (`Famichat.MlsTestClient`, in
# test/support): the server checks each KeyPackage and commit with OpenMLS
# (step S3), so the harness makes real ones. That module is compiled in
# MIX_ENV=test only.
#
# Test only. It needs MIX_ENV=test (for `Famichat.MlsTestClient`).

defmodule Measure.LogFormat do
  @moduledoc false
  # Writes the whole log event, with all metadata: more than any console
  # format prints.
  def format(event, _config) do
    [inspect(event, limit: :infinity, printable_limit: :infinity), ?\n]
  end
end

defmodule Measure.Boot do
  @moduledoc false
  # The scratch database, the configuration and the application.

  @repo Famichat.Repo
  @endpoint FamichatWeb.Endpoint
  @prefix "famichat_measure_"
  @stale_seconds 2 * 60 * 60

  def start do
    if List.keymember?(Application.started_applications(), :famichat, 0) do
      IO.puts(:stderr, """
      The application is already started, on the configured database.
      Run this script with --no-start, so that it can use a scratch database:

          MIX_ENV=test mix run --no-start scripts/measure_server_track.exs <out.json>
      """)

      System.halt(2)
    end

    unless Mix.env() == :test do
      IO.puts(
        :stderr,
        "This script needs MIX_ENV=test (it uses Famichat.MlsTestClient)."
      )

      System.halt(2)
    end

    {:ok, _} = Application.ensure_all_started(:logger)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    base = repo_config()
    sweep_stale(base)

    name =
      @prefix <>
        Integer.to_string(System.os_time(:second)) <>
        "_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    config =
      base
      |> Keyword.merge(
        database: name,
        pool: DBConnection.ConnectionPool,
        pool_size: 40
      )
      |> Keyword.delete(:ownership_timeout)

    case Ecto.Adapters.Postgres.storage_up(config) do
      :ok -> :ok
      other -> raise "cannot create the scratch database: #{inspect(other)}"
    end

    %{database: name, repo_config: config, logs: capture_logs()}
  end

  def start_application(%{repo_config: config} = boot) do
    Application.put_env(:famichat, @repo, config)
    migrate()

    {ip, host} = bind()
    port = port(ip)
    endpoint = Application.get_env(:famichat, @endpoint, [])
    http = Keyword.merge(endpoint[:http] || [], ip: ip, port: port)

    Application.put_env(
      :famichat,
      @endpoint,
      Keyword.merge(endpoint,
        http: http,
        server: true,
        url: [scheme: "http", host: "localhost", port: port]
      )
    )

    {:ok, _} = Application.ensure_all_started(:famichat)

    Map.merge(boot, %{
      base_url: "http://#{host}:#{port}",
      bind: :inet.ntoa(ip) |> to_string(),
      port: port,
      code_reloader: endpoint[:code_reloader] == true
    })
  end

  def stop(%{repo_config: config, database: name} = boot) do
    _ = Application.stop(:famichat)

    for {id, path} <- Map.get(boot, :logs, []) do
      _ = :logger.remove_handler(id)
      _ = File.rm(path)
    end

    if System.get_env("MEASURE_KEEP_DB") == "1" do
      IO.puts(:stderr, "Kept the scratch database #{name}.")
    else
      # The connections of the harness may still be open.
      case Ecto.Adapters.Postgres.storage_down(
             Keyword.put(config, :force_drop, true)
           ) do
        :ok -> IO.puts(:stderr, "Dropped the scratch database #{name}.")
        other -> IO.puts(:stderr, "Could not drop #{name}: #{inspect(other)}")
      end
    end
  end

  def connection_options(config) do
    Keyword.take(config, [
      :hostname,
      :port,
      :username,
      :password,
      :database,
      :ssl,
      :socket,
      :socket_dir,
      :parameters
    ])
  end

  defp repo_config do
    config = Application.get_env(:famichat, @repo, [])
    {url, config} = Keyword.pop(config, :url)

    if url in [nil, ""] do
      config
    else
      Keyword.merge(config, Ecto.Repo.Supervisor.parse_url(url))
    end
  end

  # A run that was killed leaves its database behind. Drop the ones that are
  # old and have no connection.
  defp sweep_stale(config) do
    options =
      config
      |> connection_options()
      |> Keyword.put(
        :database,
        Keyword.get(config, :maintenance_database, "postgres")
      )

    {:ok, conn} = Postgrex.start_link(options)

    %{rows: rows} =
      Postgrex.query!(
        conn,
        """
        SELECT d.datname
          FROM pg_database d
         WHERE left(d.datname, #{String.length(@prefix)}) = $1
           AND NOT EXISTS (
                 SELECT 1 FROM pg_stat_activity a WHERE a.datname = d.datname
               )
        """,
        [@prefix]
      )

    GenServer.stop(conn)
    now = System.os_time(:second)

    for [name] <- rows, stale?(name, now) do
      _ =
        Ecto.Adapters.Postgres.storage_down(
          Keyword.put(config, :database, name)
        )

      IO.puts(:stderr, "Dropped the old scratch database #{name}.")
    end
  end

  defp stale?(name, now) do
    with @prefix <> rest <- name,
         [seconds, _random] <- String.split(rest, "_"),
         {made, ""} <- Integer.parse(seconds) do
      now - made > @stale_seconds
    else
      _ -> false
    end
  end

  # Two files for the whole run. `console` has what the configured console
  # handler prints. `all` has every event with all its metadata. Both at
  # level debug. The console handler itself is removed, so that stdout holds
  # the result table only.
  defp capture_logs do
    Logger.configure(level: :debug)

    formatter =
      case :logger.get_handler_config(:default) do
        {:ok, %{formatter: formatter}} -> formatter
        _ -> {:logger_formatter, %{}}
      end

    _ = :logger.remove_handler(:default)
    tmp = System.tmp_dir!()
    tag = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    for {id, formatter} <- [
          measure_console: formatter,
          measure_all: {Measure.LogFormat, %{}}
        ] do
      path = Path.join(tmp, "#{id}_#{tag}.log")

      :ok =
        :logger.add_handler(id, :logger_std_h, %{
          level: :all,
          formatter: formatter,
          config: %{
            file: String.to_charlist(path),
            # Never drop or flush an event under load.
            sync_mode_qlen: 0,
            drop_mode_qlen: 1_000_000,
            flush_qlen: 2_000_000,
            burst_limit_enable: false
          }
        })

      {id, path}
    end
  end

  # Migrations print with IO.puts. Keep that out of stdout.
  defp migrate do
    {:ok, io} = StringIO.open("")

    task =
      Task.async(fn ->
        Process.group_leader(self(), io)

        Ecto.Migrator.with_repo(
          @repo,
          &Ecto.Migrator.run(&1, :up, all: true, log: false),
          pool_size: 2
        )
      end)

    {:ok, _versions, _apps} = Task.await(task, 300_000)
    :ok
  end

  defp bind do
    address = System.get_env("MEASURE_BIND", "127.0.0.1")
    {:ok, ip} = address |> String.to_charlist() |> :inet.parse_address()

    host =
      case ip do
        {0, 0, 0, 0} -> "127.0.0.1"
        {0, 0, 0, 0, 0, 0, 0, 0} -> "[::1]"
        {_, _, _, _} -> address
        _ -> "[#{address}]"
      end

    {ip, host}
  end

  defp port(ip) do
    case System.get_env("MEASURE_PORT") do
      nil ->
        {:ok, socket} = :gen_tcp.listen(0, ip: ip)
        {:ok, port} = :inet.port(socket)
        :gen_tcp.close(socket)
        port

      value ->
        String.to_integer(value)
    end
  end
end

defmodule Measure.HTTP do
  @moduledoc false
  # A plain HTTP client (Finch, one pool of its own) and a cookie jar.

  @finch Measure.Finch

  def start(base_url) do
    :persistent_term.put({__MODULE__, :base_url}, base_url)

    # The server closes a connection that is idle for 60 seconds. Do not
    # reuse one that has been idle for more than 5.
    {:ok, _} =
      Finch.start_link(
        name: @finch,
        pools: %{default: [size: 300, count: 1, conn_max_idle_time: 5_000]}
      )

    :ok
  end

  def new_jar do
    {:ok, jar} = Agent.start_link(fn -> %{cookies: %{}, attributes: %{}} end)
    jar
  end

  def cookie_attributes(jar, name),
    do: Agent.get(jar, &Map.get(&1.attributes, name, []))

  def cookie_value(jar, name), do: Agent.get(jar, &Map.get(&1.cookies, name))

  @doc "A copy of the jar in which one character of the cookie is changed."
  def changed_copy(jar, name) do
    state = Agent.get(jar, & &1)
    value = Map.fetch!(state.cookies, name)
    middle = div(String.length(value), 2)
    {head, <<char::utf8, tail::binary>>} = String.split_at(value, middle)
    other = if char == ?A, do: "B", else: "A"

    changed = %{
      state
      | cookies: Map.put(state.cookies, name, head <> other <> tail)
    }

    {:ok, copy} = Agent.start_link(fn -> changed end)
    copy
  end

  @doc """
  Options: `:token` (Bearer), `:jar`, `:json` (request body), `:accept`.
  Returns the status, the decoded JSON body (or nil), the headers and the time
  in microseconds.
  """
  def call(method, path, opts \\ []) do
    base_url = :persistent_term.get({__MODULE__, :base_url})
    headers = [{"accept", Keyword.get(opts, :accept, "application/json")}]

    headers =
      case Keyword.get(opts, :token) do
        nil -> headers
        token -> [{"authorization", "Bearer " <> token} | headers]
      end

    headers =
      case Keyword.get(opts, :jar) do
        nil -> headers
        jar -> cookie_header(jar) ++ headers
      end

    {headers, body} =
      case Keyword.get(opts, :json) do
        nil ->
          {headers, nil}

        json ->
          {[{"content-type", "application/json"} | headers],
           Jason.encode!(json)}
      end

    started = System.monotonic_time(:microsecond)

    response =
      method
      |> Finch.build(base_url <> path, headers, body)
      |> Finch.request(@finch, receive_timeout: 120_000, pool_timeout: 120_000)
      |> case do
        {:ok, response} ->
          response

        # The reason names the transport error only, never a token or bytes.
        {:error, %{__exception__: true} = error} ->
          raise "HTTP #{method} #{path}: #{Exception.message(error)}"
      end

    microseconds = System.monotonic_time(:microsecond) - started

    if jar = Keyword.get(opts, :jar), do: store_cookies(jar, response.headers)

    %{
      status: response.status,
      json: decode(response.body),
      headers: response.headers,
      microseconds: microseconds
    }
  end

  def header(response, name) do
    Enum.find_value(response.headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      _ -> nil
    end
  end

  defp cookie_header(jar) do
    case Agent.get(jar, & &1.cookies) do
      cookies when map_size(cookies) == 0 ->
        []

      cookies ->
        [{"cookie", Enum.map_join(cookies, "; ", fn {k, v} -> "#{k}=#{v}" end)}]
    end
  end

  # Like a browser on localhost: the `Secure` attribute does not stop a cookie
  # from going back over http.
  defp store_cookies(jar, headers) do
    for {key, value} <- headers, String.downcase(key) == "set-cookie" do
      [pair | attributes] =
        value |> String.split(";") |> Enum.map(&String.trim/1)

      [name, cookie] = String.split(pair, "=", parts: 2)
      attributes = Enum.map(attributes, &String.downcase/1)

      Agent.update(jar, fn state ->
        cookies =
          if cookie == "" or "max-age=0" in attributes do
            Map.delete(state.cookies, name)
          else
            Map.put(state.cookies, name, cookie)
          end

        %{
          cookies: cookies,
          attributes: Map.put(state.attributes, name, attributes)
        }
      end)
    end
  end
end

defmodule Measure.DB do
  @moduledoc false
  # PostgreSQL connections of the harness. They are not the connections of the
  # application.

  def connect(boot) do
    {:ok, conn} =
      boot.repo_config
      |> Measure.Boot.connection_options()
      |> Postgrex.start_link()

    conn
  end

  def query!(conn, sql, params \\ []),
    do: Postgrex.query!(conn, sql, params, timeout: 120_000)

  def one!(conn, sql, params \\ []) do
    %{rows: [[value]]} = query!(conn, sql, params)
    value
  end

  def uuid(value), do: Ecto.UUID.dump!(value)

  @insert """
  INSERT INTO messages
    (id, sender_id, conversation_id, message_type, kind, ciphertext, epoch,
     sender_device_id, client_message_id, inserted_at, updated_at)
  VALUES
    (gen_random_uuid(), $1, $2, 'text', $3, $4, $5, $6, $7,
     now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc')
  """

  @doc """
  Inserts one application or commit row straight into `messages`. The bytes
  are not MLS: the trigger does not read them. Returns `:accepted`, `:stale`
  (SQLSTATE MLS01) or `{:other, code}`.
  """
  def insert_entry(conn, conversation_id, sender, kind, epoch) do
    params = [
      uuid(sender.user_id),
      uuid(conversation_id),
      kind,
      "harness bytes, not MLS",
      epoch,
      sender.device_id,
      Ecto.UUID.bingenerate()
    ]

    case Postgrex.query(conn, @insert, params, timeout: 120_000) do
      {:ok, _} -> :accepted
      {:error, %Postgrex.Error{postgres: %{pg_code: "MLS01"}}} -> :stale
      {:error, %Postgrex.Error{postgres: %{pg_code: code}}} -> {:other, code}
      {:error, _other} -> {:other, "connection"}
    end
  end

  @trigger "messages_accept_log_entry"

  def trigger_enabled?(conn) do
    one!(
      conn,
      "SELECT tgenabled::text FROM pg_trigger WHERE tgname = $1 AND NOT tgisinternal",
      [@trigger]
    ) == "O"
  end

  @doc """
  Runs `fun` with the trigger `messages_accept_log_entry` disabled in the
  scratch database, then enables it again and checks that it is enabled.
  """
  def without_trigger(conn, fun) do
    query!(conn, "ALTER TABLE messages DISABLE TRIGGER #{@trigger}")
    false = trigger_enabled?(conn)

    try do
      fun.()
    after
      query!(conn, "ALTER TABLE messages ENABLE TRIGGER #{@trigger}")
      true = trigger_enabled?(conn)
    end
  end
end

defmodule Measure.Seed do
  @moduledoc false
  # People, devices and conversations, made the way
  # scripts/mls_delivery_demo.exs makes them.

  alias Famichat.Accounts.{HouseholdMembership, Passkey, User}
  alias Famichat.Auth.Sessions
  alias Famichat.Chat
  alias Famichat.Chat.{Conversation, ConversationParticipant}
  alias Famichat.Repo

  def family(label) do
    {:ok, family} = Chat.create_family(%{name: "#{label} #{unique()}"})
    family
  end

  @doc """
  The passkey this process signs in with for `user`: a P-256 key whose
  public half is stored as the user's passkey on first use.
  """
  def passkey(user) do
    key = {__MODULE__, :passkey, user.id}

    case :persistent_term.get(key, nil) do
      nil ->
        {pub_point, private_key} = :crypto.generate_key(:ecdh, :secp256r1)
        <<4, x::binary-size(32), y::binary-size(32)>> = pub_point
        credential_id = :crypto.strong_rand_bytes(32)

        Repo.insert!(%Passkey{
          user_id: user.id,
          credential_id: credential_id,
          public_key:
            Jason.encode!(%{
              "1" => 2,
              "3" => -7,
              "-1" => 1,
              "-2" => Base.encode64(x),
              "-3" => Base.encode64(y)
            }),
          sign_count: 0
        })

        passkey = %{private_key: private_key, credential_id: credential_id}
        :persistent_term.put(key, passkey)
        passkey

      passkey ->
        passkey
    end
  end

  def user(family, label) do
    name = "#{label}_#{unique()}"

    user =
      %User{}
      |> User.changeset(%{
        community_id: family.community_id,
        username: name,
        email: "#{name}@example.test",
        status: :active,
        confirmed_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    %HouseholdMembership{}
    |> HouseholdMembership.changeset(%{
      user_id: user.id,
      family_id: family.id,
      role: :member
    })
    |> Repo.insert!()

    user
  end

  @doc """
  A signed-in device with its own MLS client (`:mls`). The tokens stay in
  memory and are never printed.
  """
  def device(user) do
    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: Ecto.UUID.generate(), user_agent: "measure", ip: "127.0.0.1"},
        remember_device?: true
      )

    %{
      user_id: user.id,
      device_id: session.device_id,
      token: session.access_token,
      mls: Famichat.MlsTestClient.new!(session.device_id)
    }
  end

  def conversation(family, users, id \\ Ecto.UUID.generate()) do
    conversation =
      %Conversation{id: id}
      |> Conversation.create_changeset(%{
        family_id: family.id,
        conversation_type: :group,
        metadata: %{"name" => "measure #{unique()}"}
      })
      |> Repo.insert!()

    Enum.each(users, &join(conversation.id, &1))
    conversation.id
  end

  def join(conversation_id, user) do
    %ConversationParticipant{}
    |> ConversationParticipant.changeset(%{
      conversation_id: conversation_id,
      user_id: user.id
    })
    |> Repo.insert!()
  end

  defp unique, do: System.unique_integer([:positive])
end

defmodule Measure.Scan do
  @moduledoc false
  # Looks for a plain text marker in every column of every table and in the
  # captured log files.

  alias Measure.DB

  @doc """
  The forms of the marker that are searched for: raw, UTF-16 (both byte
  orders), hex (both cases, of the raw and the UTF-16 bytes), base64 and
  URL-safe base64 at each of the three alignments (of the raw and the UTF-16
  bytes), and the decimal byte list that `inspect/1` prints for a binary.
  """
  def needles(marker) do
    utf16 =
      for order <- [:little, :big],
          do: :unicode.characters_to_binary(marker, :utf8, {:utf16, order})

    sources = [marker | utf16]

    hex =
      for source <- sources,
          kind <- [:lower, :upper],
          do: Base.encode16(source, case: kind)

    base64 =
      for source <- sources,
          offset <- 0..2,
          encoded = aligned_base64(source, offset),
          form <- [
            encoded,
            encoded |> String.replace("+", "-") |> String.replace("/", "_")
          ],
          do: form

    decimal = marker |> :binary.bin_to_list() |> Enum.join(", ")
    text = Enum.uniq([marker, decimal] ++ hex ++ base64)

    %{text: text, bytes: Enum.uniq(text ++ utf16)}
  end

  # The base64 characters that are the same wherever the bytes start in a
  # longer value: encode with `offset` bytes in front, then drop the
  # characters that hold bits of the bytes in front or behind.
  defp aligned_base64(bytes, offset) do
    encoded =
      Base.encode64(:binary.copy(<<0>>, offset) <> bytes, padding: false)

    front = Enum.at([0, 2, 3], offset)
    back = if rem(offset + byte_size(bytes), 3) == 0, do: 0, else: 1
    String.slice(encoded, front, String.length(encoded) - front - back)
  end

  @doc "Searches every column of every table of the schema `public`."
  def database(conn, marker) do
    needles = needles(marker)

    columns =
      DB.query!(conn, """
      SELECT table_name, column_name, data_type
        FROM information_schema.columns
       WHERE table_schema = 'public'
       ORDER BY table_name, ordinal_position
      """).rows

    tables = columns |> Enum.map(&hd/1) |> Enum.uniq()

    rows =
      tables
      |> Enum.map(&DB.one!(conn, "SELECT count(*) FROM \"#{&1}\""))
      |> Enum.sum()

    hits =
      for [table, column, type] <- columns,
          count = count_hits(conn, table, column, type, needles),
          count > 0,
          do: %{table: table, column: column, rows: count}

    %{
      tables: length(tables),
      columns: length(columns),
      bytea_columns:
        Enum.count(columns, fn [_, _, type] -> type == "bytea" end),
      rows: rows,
      hits: hits
    }
  end

  defp count_hits(conn, table, column, "bytea", needles) do
    DB.one!(
      conn,
      """
      SELECT count(*) FROM "#{table}" t
       WHERE EXISTS (
               SELECT 1 FROM unnest($1::bytea[]) AS n
                WHERE position(n IN t."#{column}") > 0
             )
      """,
      [needles.bytes]
    )
  end

  defp count_hits(conn, table, column, _type, needles) do
    DB.one!(
      conn,
      """
      SELECT count(*) FROM "#{table}" t
       WHERE EXISTS (
               SELECT 1 FROM unnest($1::text[]) AS n
                WHERE strpos(t."#{column}"::text, n) > 0
             )
      """,
      [needles.text]
    )
  end

  @doc "Searches the captured log files. Returns bytes read and hits."
  def logs(logs, marker) do
    needles = needles(marker).bytes

    for {id, path} <- logs, into: %{} do
      :ok = :logger_std_h.filesync(id)
      content = File.read!(path)

      {id,
       %{
         bytes: byte_size(content),
         hits: length(:binary.matches(content, needles)),
         levels: levels(id, content, needles)
       }}
    end
  end

  # The log levels of the events that hold the marker. Only the file with all
  # metadata has one event on each line, with its level.
  defp levels(:measure_all, content, needles) do
    content
    |> String.split("\n")
    |> Enum.filter(&(:binary.match(&1, needles) != :nomatch))
    |> Enum.map(fn line ->
      case Regex.run(~r/level: :(\w+)/, line) do
        [_, level] -> level
        _ -> "unknown"
      end
    end)
    |> Enum.frequencies()
  end

  defp levels(_id, _content, _needles), do: %{}
end

defmodule Measure.Claims do
  @moduledoc false
  # One function for each claim. Each returns a map with the numbers, whether
  # the claim holds and whether its control detected the broken state.

  alias Famichat.Chat.{MessageRateLimiter, MlsValidator}
  alias Famichat.MlsTestClient, as: Client
  alias Measure.{DB, HTTP, Scan, Seed}

  @api "/api/v1"

  # The JSON keys of a plain text send and read. Recorded by running this
  # script with MEASURE_RECORD_PLAIN_SHAPE=1 on origin/main (bc95a33), before
  # the delivery service work.
  @plain_send_keys [
    "data",
    "data.event_name",
    "data.payload",
    "data.payload.body",
    "data.payload.client_message_id",
    "data.payload.device_id",
    "data.payload.inserted_at",
    "data.payload.message_id",
    "data.payload.message_seq",
    "data.payload.sender_name",
    "data.payload.user_id",
    "data.topic"
  ]

  @plain_read_keys [
    "data",
    "data[].content",
    "data[].id",
    "data[].inserted_at",
    "data[].message_seq",
    "data[].sender_id",
    "meta",
    "meta.has_more",
    "meta.next_cursor"
  ]

  # -- Helpers ---------------------------------------------------------------

  def env_integer(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.to_integer(value)
    end
  end

  def note(text), do: IO.puts(:stderr, "  " <> text)

  @doc "Runs the functions at the same moment, each in its own process."
  def race(functions), do: functions |> race_measured() |> elem(0)

  @doc """
  Like `race/1`, and also returns how many of the calls were in flight at the
  same moment, as this process saw them (from call to answer).
  """
  def race_measured(functions) do
    now = fn -> System.monotonic_time(:microsecond) end

    tasks =
      for function <- functions do
        Task.async(fn ->
          receive do
            :go ->
              started = now.()
              result = function.()
              {result, started, now.()}
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))
    timed = Task.await_many(tasks, 180_000)

    {_, in_flight} =
      timed
      |> Enum.flat_map(fn {_, started, ended} ->
        [{started, 1}, {ended, -1}]
      end)
      |> Enum.sort()
      |> Enum.reduce({0, 0}, fn {_, change}, {current, most} ->
        {current + change, max(most, current + change)}
      end)

    {Enum.map(timed, &elem(&1, 0)), in_flight}
  end

  # Devices of the pool, in turn, so that no device comes near its send limit
  # (20 sends in 10 seconds).
  def take(ctx, count) do
    Agent.get_and_update(ctx.pool, fn {devices, position} ->
      size = length(devices)

      taken =
        for offset <- 0..(count - 1),
            do: Enum.at(devices, rem(position + offset, size))

      {taken, {devices, rem(position + count, size)}}
    end)
  end

  def take_one(ctx), do: ctx |> take(1) |> hd()

  def client_message_id, do: Ecto.UUID.generate()

  # -- Real MLS clients -------------------------------------------------------
  #
  # Each device has its own OpenMLS client (`device.mls`). A commit is a map
  # with the base64 fields of a send: "ciphertext", and "group_info",
  # "welcome", "welcome_device_ids", "removed_device_ids" when it has them.
  # A commit stays pending in its sender's client until `accepted/4` (the
  # server stored it) or `dropped/2` (it did not).

  def gid(conversation_id), do: Ecto.UUID.dump!(conversation_id)

  def key_package(device), do: Client.key_package!(device.mls)

  # Drops the client's group of the conversation, if it has one.
  def forget(device, conversation_id) do
    Client.forget(device.mls, gid(conversation_id))
    :ok
  end

  @doc "A new group of `creator`; its first commit adds `members`."
  def first_commit(creator, conversation_id, members \\ []) do
    forget(creator, conversation_id)
    group_info = Client.create_group!(creator.mls, conversation_id)

    conversation_id
    |> group_commit(creator, members)
    |> Map.put("group_info", Base.encode64(group_info))
  end

  @doc "A commit that adds `members`, or renews the sender's leaf when empty."
  def group_commit(conversation_id, sender, members \\ [])

  def group_commit(conversation_id, sender, []) do
    %{
      "ciphertext" => Base.encode64(Client.update!(sender.mls, conversation_id))
    }
  end

  def group_commit(conversation_id, sender, members) do
    {commit, welcome} =
      Client.add!(
        sender.mls,
        conversation_id,
        Enum.map(members, &key_package/1)
      )

    %{
      "ciphertext" => Base.encode64(commit),
      "welcome" => Base.encode64(welcome),
      "welcome_device_ids" => Enum.map(members, & &1.device_id)
    }
  end

  @doc "A commit that removes `removed`."
  def removal(conversation_id, sender, removed) do
    keys = Enum.map(removed, &Client.signature_key!(&1.mls))

    %{
      "ciphertext" =>
        Base.encode64(Client.remove!(sender.mls, conversation_id, keys)),
      "removed_device_ids" => Enum.map(removed, & &1.device_id)
    }
  end

  @doc """
  The server stored `commit` of `sender`: the sender merges it, the other
  `members` process it, the devices it adds join from its Welcome.
  """
  def accepted(conversation_id, sender, commit, members) do
    Client.merge!(sender.mls, conversation_id)
    ciphertext = Base.decode64!(commit["ciphertext"])
    added = commit["welcome_device_ids"] || []

    for member <- members,
        member.device_id != sender.device_id,
        member.device_id not in added do
      Client.process(member.mls, gid(conversation_id), ciphertext)
    end

    for member <- members, member.device_id in added do
      forget(member, conversation_id)
      Client.join!(member.mls, Base.decode64!(commit["welcome"]))
    end

    :ok
  end

  def dropped(device, conversation_id) do
    Client.discard(device.mls, gid(conversation_id))
    :ok
  end

  @doc "A real application message (base64) of `sender` at its epoch."
  def message(sender, conversation_id, text \\ "measure harness message"),
    do: Base.encode64(Client.send!(sender.mls, conversation_id, text))

  @doc "Sends a commit map as `sender`."
  def send_commit(device, conversation_id, commit, extra \\ %{}) do
    send_entry(
      device,
      conversation_id,
      "commit",
      commit["ciphertext"],
      commit |> Map.delete("ciphertext") |> Map.merge(extra)
    )
  end

  @doc """
  Empties the conversation and makes a new group: `creator`'s first commit
  adds `members`, and every client follows.
  """
  def start_group(ctx, creator, members \\ [], conversation_id \\ nil) do
    conversation_id = conversation_id || ctx.conversation
    reset(ctx, conversation_id)
    Enum.each(members, &forget(&1, conversation_id))
    commit = first_commit(creator, conversation_id, members)

    creator
    |> send_commit(conversation_id, commit)
    |> expect!(201, "first commit")

    accepted(conversation_id, creator, commit, members)
  end

  @doc "The server's group: members (signature keys) and epoch, from the database."
  def server_group(ctx, conversation_id \\ nil) do
    state =
      DB.one!(
        ctx.admin,
        "SELECT mls_public_group FROM conversations WHERE id = $1",
        [DB.uuid(conversation_id || ctx.conversation)]
      )

    case state && MlsValidator.group_summary(state) do
      {:ok, summary} ->
        %{members: Enum.sort(summary.members), epoch: summary.epoch}

      _ ->
        nil
    end
  end

  def send_entry(device, conversation_id, kind, ciphertext, extra \\ %{}) do
    json =
      Map.merge(
        %{
          "kind" => kind,
          "client_message_id" => client_message_id(),
          "ciphertext" => ciphertext
        },
        extra
      )

    HTTP.call(:post, "#{@api}/conversations/#{conversation_id}/messages",
      token: device.token,
      json: json
    )
  end

  def send_plain(device, conversation_id, body) do
    HTTP.call(:post, "#{@api}/conversations/#{conversation_id}/messages",
      token: device.token,
      json: %{"body" => body}
    )
  end

  # Stops the run when a step that only prepares a measurement fails. It
  # names the status and the error code, never the body.
  def expect!(response, status, step) do
    if response.status == status do
      response
    else
      raise "#{step}: expected HTTP #{status}, got #{response.status} " <>
              "#{error_code(response)}"
    end
  end

  def error_code(%{json: %{"error" => %{"code" => code}}}), do: code
  def error_code(_response), do: nil

  def stale?(response),
    do: response.status == 409 and error_code(response) == "stale"

  def enrol(device, json) do
    :post
    |> HTTP.call("#{@api}/me/key_packages", token: device.token, json: json)
    |> expect!(201, "KeyPackage upload")

    device
  end

  # A new person with one device in the conversation, enrolled with one
  # single-use and one last-resort KeyPackage of its own client. The
  # last-resort KeyPackage (base64) is in `:last_resort`.
  def new_member(ctx, label \\ "bob") do
    user = Seed.user(ctx.family, label)
    Seed.join(ctx.conversation, user)
    device = Seed.device(user)
    last_resort = Base.encode64(key_package(device))

    device
    |> enrol(%{
      "key_packages" => [Base.encode64(key_package(device))],
      "last_resort_key_package" => last_resort
    })
    |> Map.put(:last_resort, last_resort)
  end

  def enrol(device),
    do: enrol(device, %{"key_packages" => [Base.encode64(key_package(device))]})

  # Puts the conversation back to "no MLS group, empty log", by SQL in the
  # scratch database: no rows, no epoch, no group state on the server.
  def reset(ctx, conversation_id \\ nil) do
    id = DB.uuid(conversation_id || ctx.conversation)

    DB.query!(ctx.admin, "DELETE FROM messages WHERE conversation_id = $1", [id])

    DB.query!(
      ctx.admin,
      "UPDATE conversations SET security_epoch = NULL, mls_public_group = NULL WHERE id = $1",
      [id]
    )

    :ok
  end

  def count_rows(ctx, where, params) do
    DB.one!(ctx.admin, "SELECT count(*) FROM messages WHERE " <> where, params)
  end

  def security_epoch(ctx, conversation_id \\ nil) do
    DB.one!(
      ctx.admin,
      "SELECT security_epoch FROM conversations WHERE id = $1",
      [
        DB.uuid(conversation_id || ctx.conversation)
      ]
    )
  end

  def statuses(responses), do: Enum.map(responses, & &1.status)

  def key_paths(json), do: json |> paths("") |> Enum.uniq() |> Enum.sort()

  defp paths(map, prefix) when is_map(map) do
    Enum.flat_map(map, fn {key, value} ->
      path = if prefix == "", do: key, else: prefix <> "." <> key
      [path | paths(value, path)]
    end)
  end

  defp paths(list, prefix) when is_list(list),
    do: Enum.flat_map(list, &paths(&1, prefix <> "[]"))

  defp paths(_value, _prefix), do: []

  # -- 1. One commit per epoch -----------------------------------------------

  def one_commit_per_epoch(ctx) do
    resets = env_integer("MEASURE_HTTP_ROUNDS", 20)
    writers = env_integer("MEASURE_HTTP_WRITERS", 12)
    conversations = env_integer("MEASURE_DB_ROUNDS", 200)
    db_writers = length(ctx.connections)

    http = Enum.flat_map(1..resets, fn _ -> http_rounds(ctx, writers) end)

    db_conversations =
      for _ <- 1..conversations, do: Seed.conversation(ctx.family, [])

    db =
      Enum.flat_map(db_conversations, fn id ->
        [db_commit_race(ctx, id, 0), db_commit_race(ctx, id, 1)]
      end)

    # Control: the same two races with the trigger disabled.
    control_conversations =
      for _ <- 1..10, do: Seed.conversation(ctx.family, [])

    {control_db, control_http} =
      DB.without_trigger(ctx.admin, fn ->
        db = Enum.map(control_conversations, &db_commit_race(ctx, &1, 0))

        http = for _ <- 1..3, do: ctx |> http_rounds(writers) |> hd()

        {db, http}
      end)

    # The trigger is enabled again: one more round must have one winner.
    after_control = ctx |> http_rounds(writers) |> hd()

    good? = fn round, count ->
      round.winners == 1 and round.rows == 1 and round.stale == count - 1 and
        round.other == []
    end

    holds =
      Enum.all?(http, &good?.(&1, writers)) and
        Enum.all?(db, &good?.(&1, db_writers)) and
        good?.(after_control, writers)

    broken = fn rounds -> Enum.count(rounds, &(&1.winners > 1)) end

    # Over HTTP the OpenMLS check also refuses a second commit for an epoch
    # (it runs under the conversation's row lock). So with the trigger
    # disabled HTTP still has one winner: that is the second guard, not a
    # broken detector. The detector is shown on the database race.
    control_detects = broken.(control_db) > 0

    %{
      id: 1,
      claim: "One commit per epoch",
      measured:
        "HTTP: #{writers} devices race, each with its own real OpenMLS " <>
          "commit: at epoch 0 each one's first commit of its own group (with " <>
          "its GroupInfo, adding the others), then at epoch 1, in the winner's " <>
          "group, each one's update commit. DB: #{db_writers} connections race " <>
          "a direct INSERT of a commit row (trigger only).",
      numbers:
        "HTTP: #{length(http)} rounds x #{writers} writers, winners per round " <>
          "#{range(http, :winners)}, stale #{sum(http, :stale)} of " <>
          "#{length(http) * (writers - 1)} losers, other answers #{others(http)}, " <>
          "requests in flight at once per round #{range(http, :in_flight)}. " <>
          "DB: #{length(db)} rounds x #{db_writers} writers, winners per round " <>
          "#{range(db, :winners)}, MLS01 #{sum(db, :stale)} of " <>
          "#{length(db) * (db_writers - 1)} losers, other errors #{others(db)}, " <>
          "statements in flight at once per round #{range(db, :in_flight)}.",
      control:
        "Trigger disabled. DB: #{broken.(control_db)} of #{length(control_db)} " <>
          "rounds had more than one winner (winners per round " <>
          "#{range(control_db, :winners)}). HTTP, trigger disabled: " <>
          "#{broken.(control_http)} of #{length(control_http)} rounds had more " <>
          "than one winner (winners #{range(control_http, :winners)}): the " <>
          "OpenMLS check alone also keeps one commit per epoch. Trigger " <>
          "enabled again: #{after_control.winners} winner.",
      holds: holds,
      control_detects: control_detects,
      data: %{
        http: %{
          rounds: length(http),
          writers: writers,
          winners_per_round: Enum.map(http, & &1.winners),
          in_flight_per_round: Enum.map(http, & &1.in_flight),
          stale: sum(http, :stale),
          other: others(http)
        },
        db: %{
          rounds: length(db),
          writers: db_writers,
          winners_min: db |> Enum.map(& &1.winners) |> Enum.min(),
          winners_max: db |> Enum.map(& &1.winners) |> Enum.max(),
          in_flight_min: db |> Enum.map(& &1.in_flight) |> Enum.min(),
          in_flight_max: db |> Enum.map(& &1.in_flight) |> Enum.max(),
          stale: sum(db, :stale),
          other: others(db)
        },
        control: %{
          db_winners_per_round: Enum.map(control_db, & &1.winners),
          http_winners_per_round: Enum.map(control_http, & &1.winners),
          winners_after_trigger_enabled: after_control.winners
        }
      }
    }
  end

  # Two rounds on an empty conversation. Epoch 0: each writer makes its own
  # group, and its first commit adds the other writers. Epoch 1: every
  # writer is in the winner's group and sends an update commit.
  defp http_rounds(ctx, writers) do
    reset(ctx)
    devices = take(ctx, writers)

    zero =
      http_commit_race(ctx, devices, 0, fn device ->
        others = Enum.reject(devices, &(&1.device_id == device.device_id))
        first_commit(device, ctx.conversation, others)
      end)

    one =
      http_commit_race(ctx, devices, 1, fn device ->
        group_commit(ctx.conversation, device)
      end)

    [zero, one]
  end

  # Every device makes its commit, then all send at the same moment. The
  # clients then follow the winner.
  defp http_commit_race(ctx, devices, epoch, make_commit) do
    commits = Enum.map(devices, make_commit)

    {responses, in_flight} =
      devices
      |> Enum.zip(commits)
      |> Enum.map(fn {device, commit} ->
        fn -> send_commit(device, ctx.conversation, commit) end
      end)
      |> race_measured()

    results = Enum.zip([devices, commits, responses])

    case Enum.find(results, fn {_, _, response} -> response.status == 201 end) do
      {winner, commit, _} ->
        for {device, _, _} <- results,
            device.device_id != winner.device_id,
            do: dropped(device, ctx.conversation)

        accepted(ctx.conversation, winner, commit, devices)

      nil ->
        :ok
    end

    %{
      in_flight: in_flight,
      winners: Enum.count(responses, &(&1.status == 201)),
      stale: Enum.count(responses, &stale?/1),
      other:
        responses
        |> Enum.reject(&(&1.status == 201 or stale?(&1)))
        |> Enum.map(& &1.status),
      rows:
        count_rows(
          ctx,
          "conversation_id = $1 AND kind = 'commit' AND epoch = $2",
          [DB.uuid(ctx.conversation), epoch]
        )
    }
  end

  defp db_commit_race(ctx, conversation_id, epoch) do
    senders = take(ctx, length(ctx.connections))

    {results, in_flight} =
      ctx.connections
      |> Enum.zip(senders)
      |> Enum.map(fn {conn, sender} ->
        fn ->
          DB.insert_entry(conn, conversation_id, sender, "commit", epoch)
        end
      end)
      |> race_measured()

    %{
      in_flight: in_flight,
      winners: Enum.count(results, &(&1 == :accepted)),
      stale: Enum.count(results, &(&1 == :stale)),
      other: for({:other, code} <- results, do: code),
      rows:
        count_rows(
          ctx,
          "conversation_id = $1 AND kind = 'commit' AND epoch = $2",
          [DB.uuid(conversation_id), epoch]
        ),
      conversation_id: conversation_id
    }
  end

  defp range(rounds, key) do
    values = Enum.map(rounds, &Map.fetch!(&1, key))
    {low, high} = Enum.min_max(values)
    if low == high, do: "#{low}", else: "#{low}..#{high}"
  end

  defp sum(rounds, key),
    do: rounds |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()

  defp others(rounds), do: rounds |> Enum.flat_map(& &1.other) |> length()

  # -- 2. Old epoch rejected, current epoch accepted --------------------------

  def old_epoch_rejected(ctx) do
    reset(ctx)
    alice = take_one(ctx)
    conversation = ctx.conversation
    id = DB.uuid(conversation)

    first = first_commit(alice, conversation)
    commit_0 = send_commit(alice, conversation, first)
    accepted(conversation, alice, first, [])

    message_1 = message(alice, conversation)
    current_1 = send_entry(alice, conversation, "application", message_1)

    # Alice's client goes to epoch 2 before the server has the commit, and
    # sends a message of epoch 2.
    next = group_commit(conversation, alice)
    Client.merge!(alice.mls, conversation)

    future =
      send_entry(
        alice,
        conversation,
        "application",
        message(alice, conversation)
      )

    commit_1 = send_commit(alice, conversation, next)
    rows_before = count_rows(ctx, "conversation_id = $1", [id])

    # The message of epoch 1 again, as a new send.
    old = send_entry(alice, conversation, "application", message_1)
    rows_after = count_rows(ctx, "conversation_id = $1", [id])

    current_2 =
      send_entry(
        alice,
        conversation,
        "application",
        message(alice, conversation)
      )

    # Control: the same old-epoch message with the trigger disabled.
    {control, control_rows} =
      DB.without_trigger(ctx.admin, fn ->
        response = send_entry(alice, conversation, "application", message_1)

        {response,
         count_rows(
           ctx,
           "conversation_id = $1 AND kind = 'application' AND epoch = 1",
           [id]
         )}
      end)

    # DB layer: every conversation of the commit race is at epoch 2.
    sweep =
      for conversation_id <- ctx.raced_conversations, epoch <- [0, 1, 2, 3] do
        conn = hd(ctx.connections)
        sender = take_one(ctx)

        {epoch,
         DB.insert_entry(conn, conversation_id, sender, "application", epoch)}
      end

    count = fn epochs, result ->
      Enum.count(sweep, fn {epoch, got} -> epoch in epochs and got == result end)
    end

    total = fn epochs ->
      Enum.count(sweep, fn {epoch, _} -> epoch in epochs end)
    end

    holds =
      statuses([commit_0, current_1, commit_1, current_2]) == [
        201,
        201,
        201,
        201
      ] and
        stale?(old) and stale?(future) and rows_before == rows_after and
        count.([0, 1], :stale) == total.([0, 1]) and
        count.([3], :stale) == total.([3]) and
        count.([2], :accepted) == total.([2])

    %{
      id: 2,
      claim:
        "A message for an old epoch is rejected; one for the current epoch is accepted",
      measured:
        "HTTP: one device's real OpenMLS commits and messages: first commit, " <>
          "message of epoch 1, message of epoch 2 before its commit, the " <>
          "commit, the epoch 1 message again, a message of epoch 2. DB: " <>
          "direct INSERT of an application row for epochs 0..3 into each " <>
          "conversation at epoch 2.",
      numbers:
        "HTTP: current epoch 1 -> #{current_1.status}, epoch 2 while at 1 -> " <>
          "#{future.status}, after the next commit: old epoch 1 -> #{old.status} " <>
          "#{error_code(old)} (rows #{rows_before} -> #{rows_after}), current " <>
          "epoch 2 -> #{current_2.status}. DB: old epoch rejected " <>
          "#{count.([0, 1], :stale)} of #{total.([0, 1])}, future epoch rejected " <>
          "#{count.([3], :stale)} of #{total.([3])}, current epoch accepted " <>
          "#{count.([2], :accepted)} of #{total.([2])}.",
      control:
        "Trigger disabled, same old-epoch message over HTTP: #{control.status}, " <>
          "rows of epoch 1 now #{control_rows} (it was stored).",
      holds: holds,
      control_detects: control.status == 201 and control_rows == 2,
      data: %{
        http: %{
          current_epoch_1: current_1.status,
          future_epoch: future.status,
          old_epoch: old.status,
          current_epoch_2: current_2.status,
          rows_before_old: rows_before,
          rows_after_old: rows_after
        },
        db: %{
          old_rejected: count.([0, 1], :stale),
          old_total: total.([0, 1]),
          future_rejected: count.([3], :stale),
          future_total: total.([3]),
          current_accepted: count.([2], :accepted),
          current_total: total.([2])
        },
        control: %{status: control.status, rows_of_old_epoch: control_rows}
      }
    }
  end

  # -- 3. No message while a removed device is in the group -------------------

  def removal_closes_the_conversation(ctx) do
    scenarios = 5

    results =
      for index <- 1..scenarios do
        reset(ctx)
        alice = take_one(ctx)
        bob = new_member(ctx)
        conversation = ctx.conversation

        first = first_commit(alice, conversation, [bob])
        commit_0 = send_commit(alice, conversation, first)
        accepted(conversation, alice, first, [bob])
        message_1 = message(alice, conversation)
        before = send_entry(alice, conversation, "application", message_1)

        revoke =
          HTTP.call(:delete, "#{@api}/auth/devices/#{bob.device_id}",
            token: bob.token
          )

        blocked =
          send_entry(
            alice,
            conversation,
            "application",
            message(alice, conversation)
          )

        # Control, in the first scenario: the same message in the same state
        # with the trigger disabled.
        control =
          if index == 1 do
            DB.without_trigger(ctx.admin, fn ->
              send_entry(
                alice,
                conversation,
                "application",
                message(alice, conversation)
              )
            end)
          end

        remove = removal(conversation, alice, [bob])
        commit_1 = send_commit(alice, conversation, remove)
        accepted(conversation, alice, remove, [])

        reopened =
          send_entry(
            alice,
            conversation,
            "application",
            message(alice, conversation)
          )

        %{
          setup: statuses([commit_0, before, revoke]),
          blocked: blocked,
          control: control,
          commit_1: commit_1.status,
          reopened: reopened.status
        }
      end

    closed = Enum.count(results, &stale?(&1.blocked))
    reopened = Enum.count(results, &(&1.commit_1 == 201 and &1.reopened == 201))
    setup_ok = Enum.all?(results, &(&1.setup == [201, 201, 204]))
    control = hd(results).control

    %{
      id: 3,
      claim:
        "No message while a removed device is still in the group; the commit that removes it reopens the conversation",
      measured:
        "HTTP: a real first commit adds a device, the device is revoked " <>
          "through DELETE /auth/devices/:id, then a message, the real commit " <>
          "that removes it, and a message again.",
      numbers:
        "#{scenarios} scenarios. Message before the revocation: 201 in " <>
          "#{Enum.count(results, &(Enum.at(&1.setup, 1) == 201))}. Message while " <>
          "the revoked device is in the group: 409 stale in #{closed}. Removing " <>
          "commit accepted and next message 201: #{reopened}.",
      control:
        "Trigger disabled, same message while the revoked device is in the " <>
          "group: #{control.status} (it was stored).",
      holds: setup_ok and closed == scenarios and reopened == scenarios,
      control_detects: control.status == 201,
      data: %{
        scenarios: scenarios,
        closed: closed,
        reopened: reopened,
        control_status: control.status
      }
    }
  end

  # -- 4. No plain text in an MLS conversation; plain conversations unchanged --

  def plain_text(ctx) do
    reset(ctx)
    alice = take_one(ctx)
    other = take_one(ctx)
    id = DB.uuid(ctx.conversation)

    before_group = send_plain(alice, ctx.conversation, "hello before the group")
    first = first_commit(alice, ctx.conversation)

    alice
    |> send_commit(ctx.conversation, first)
    |> expect!(201, "first commit")

    accepted(ctx.conversation, alice, first, [])

    plain_rows = fn ->
      count_rows(ctx, "conversation_id = $1 AND kind = 'plain'", [id])
    end

    rows_before = plain_rows.()
    refused = send_plain(alice, ctx.conversation, "hello into the group")
    rows_after = plain_rows.()

    {control, control_rows} =
      DB.without_trigger(ctx.admin, fn ->
        response = send_plain(alice, ctx.conversation, "hello into the group")
        {response, plain_rows.()}
      end)

    # A conversation without a group: created, written and read over HTTP.
    created =
      HTTP.call(:post, "#{@api}/conversations",
        token: alice.token,
        json: %{"participant_id" => other.user_id}
      )

    plain_id = created.json["conversation_id"]
    sent = send_plain(alice, plain_id, "hello in a plain conversation")

    read =
      HTTP.call(:get, "#{@api}/conversations/#{plain_id}/messages",
        token: alice.token
      )

    send_keys = key_paths(sent.json)
    read_keys = key_paths(read.json)

    # Detector control for the shape check: the read of an MLS conversation
    # must not match the plain shape.
    mls_read =
      HTTP.call(
        :get,
        "#{@api}/conversations/#{ctx.conversation}/messages?after=1",
        token: alice.token
      )

    mls_keys = key_paths(mls_read.json)

    shape_ok =
      sent.status == 201 and read.status == 200 and
        send_keys == @plain_send_keys and read_keys == @plain_read_keys

    %{
      id: 4,
      claim:
        "Plain text cannot enter an MLS conversation; plain conversations work as before",
      measured:
        "HTTP: plain send into a conversation before and after its " <>
          "first commit; then a plain conversation: create, send, read, and " <>
          "the JSON keys against the keys recorded on main.",
      numbers:
        "Before the group: #{before_group.status}. With a group: " <>
          "#{refused.status} #{error_code(refused)} (plain rows #{rows_before} " <>
          "-> #{rows_after}). Plain conversation: send #{sent.status}, read " <>
          "#{read.status}; send keys #{length(send_keys)} of " <>
          "#{length(@plain_send_keys)} equal: #{send_keys == @plain_send_keys}; " <>
          "read keys #{length(read_keys)} of #{length(@plain_read_keys)} equal: " <>
          "#{read_keys == @plain_read_keys}.",
      control:
        "Trigger disabled, same plain send into the group: #{control.status}, " <>
          "plain rows #{rows_after} -> #{control_rows} (it was stored). Shape " <>
          "check on the read of an MLS conversation: equal " <>
          "#{mls_keys == @plain_read_keys} (must be false).",
      holds:
        before_group.status == 201 and stale?(refused) and
          rows_before == rows_after and shape_ok,
      control_detects:
        control.status == 201 and control_rows == rows_after + 1 and
          mls_read.status == 200 and mls_keys != @plain_read_keys,
      data: %{
        before_group: before_group.status,
        with_group: refused.status,
        plain_send_keys: send_keys,
        plain_read_keys: read_keys,
        plain_send_keys_equal: send_keys == @plain_send_keys,
        plain_read_keys_equal: read_keys == @plain_read_keys,
        control: %{status: control.status, mls_read_keys: mls_keys}
      }
    }
  end

  # -- 5. No readable text for MLS rows ---------------------------------------

  def no_readable_text(ctx) do
    marker = ctx.marker
    alice = take_one(ctx)
    other = take_one(ctx)
    bob = new_member(ctx)
    reset(ctx)
    conversation = ctx.conversation

    # Every kind of MLS bytes is stored: a first commit with its GroupInfo
    # and a Welcome, application messages from both members, a commit that
    # removes a device. The application messages hold the marker, encrypted
    # by OpenMLS; Bob reads one back, so the marker was really in them.
    first = first_commit(alice, conversation, [bob])
    commit_0 = send_commit(alice, conversation, first)
    accepted(conversation, alice, first, [bob])
    from_alice = message(alice, conversation, marker)
    from_bob = message(bob, conversation, marker)
    sent_1 = send_entry(alice, conversation, "application", from_alice)
    sent_2 = send_entry(bob, conversation, "application", from_bob)

    bob_reads =
      Client.process!(bob.mls, conversation, Base.decode64!(from_alice)) ==
        {:application, marker}

    remove = removal(conversation, alice, [bob])
    commit_1 = send_commit(alice, conversation, remove)
    accepted(conversation, alice, remove, [])

    sent_3 =
      send_entry(
        alice,
        conversation,
        "application",
        message(alice, conversation, marker)
      )

    sequence = [commit_0, sent_1, sent_2, commit_1, sent_3]

    read =
      HTTP.call(:get, "#{@api}/conversations/#{ctx.conversation}/messages",
        token: bob.token
      )

    welcomes =
      HTTP.call(:get, "#{@api}/conversations/#{ctx.conversation}/welcomes",
        token: bob.token
      )

    mls_rows = count_rows(ctx, "kind <> 'plain'", [])
    with_text = count_rows(ctx, "kind <> 'plain' AND content IS NOT NULL", [])
    database = Scan.database(ctx.admin, marker)
    logs = Scan.logs(ctx.boot.logs, marker)
    log_hits = logs |> Map.values() |> Enum.map(& &1.hits) |> Enum.sum()

    # Positive control: the same marker through the plain text path.
    created =
      HTTP.call(:post, "#{@api}/conversations",
        token: alice.token,
        json: %{"participant_id" => other.user_id}
      )

    plain = send_plain(alice, created.json["conversation_id"], marker)
    control_database = Scan.database(ctx.admin, marker)
    control_logs = Scan.logs(ctx.boot.logs, marker)

    # The log search has to find a marker that is in the log. This line goes
    # through the same Logger and the same two files.
    require Logger
    Logger.info("measure harness control line: " <> marker)
    detector_logs = Scan.logs(ctx.boot.logs, marker)

    hits = fn scan ->
      scan |> Map.values() |> Enum.map(& &1.hits) |> Enum.sum()
    end

    forms = Scan.needles(marker)

    # Detector control for the other forms: each form of the marker is put
    # into a bytea column (key_packages.bytes) and each text form into a
    # column that is not bytea (conversations.metadata), by SQL. The same
    # search has to find every row.
    form_device = Seed.device(Seed.user(ctx.family, "forms"))

    for form <- forms.bytes do
      DB.query!(
        ctx.admin,
        """
        INSERT INTO key_packages
          (id, device_id, bytes, last_resort, expires_at, inserted_at, updated_at)
        VALUES
          (gen_random_uuid(), $1, $2, false, now() AT TIME ZONE 'utc',
           now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc')
        """,
        [form_device.device_id, "front " <> form <> " back"]
      )
    end

    for {form, conversation_id} <- Enum.zip(forms.text, ctx.raced_conversations) do
      DB.query!(
        ctx.admin,
        "UPDATE conversations SET metadata = jsonb_build_object('m', $2::text) WHERE id = $1",
        [DB.uuid(conversation_id), "front " <> form <> " back"]
      )
    end

    form_hits = Scan.database(ctx.admin, marker).hits

    rows_found = fn table, column ->
      Enum.find_value(form_hits, 0, fn hit ->
        if hit.table == table and hit.column == column, do: hit.rows
      end)
    end

    bytea_found = rows_found.("key_packages", "bytes")
    text_found = rows_found.("conversations", "metadata")

    %{
      id: 5,
      claim: "The server holds no readable text for MLS rows",
      measured:
        "HTTP: real OpenMLS commits (with GroupInfo and Welcome) and " <>
          "application messages that hold a known marker, encrypted; a " <>
          "member decrypts one to show the marker is in it. Then DB (harness " <>
          "connection): every column of every table, and the server log of " <>
          "the whole run at level debug (console format, and all metadata), " <>
          "are searched for the marker as raw, UTF-16, hex, base64 and " <>
          "decimal bytes (#{length(forms.bytes)} forms).",
      numbers:
        "Sequence #{inspect(statuses(sequence))}, read #{read.status}, " <>
          "welcomes #{welcomes.status}, the member decrypts the marker: " <>
          "#{bob_reads}. MLS rows #{mls_rows}, with text in " <>
          "content #{with_text}. Database: #{database.tables} tables, " <>
          "#{database.columns} columns (#{database.bytea_columns} bytea), " <>
          "#{database.rows} rows, hits #{length(database.hits)}. Log: " <>
          "#{logs.measure_console.bytes + logs.measure_all.bytes} bytes, hits " <>
          "#{log_hits}.",
      control:
        "Same marker sent as plain text (#{plain.status}): database hits in " <>
          "#{hit_columns(control_database)}; log hits #{hits.(control_logs)} " <>
          "(console format #{control_logs.measure_console.hits}, all metadata " <>
          "#{control_logs.measure_all.hits}, at log level " <>
          "#{inspect(control_logs.measure_all.levels)}). Log detector only: one harness " <>
          "log line with the marker -> console format " <>
          "#{detector_logs.measure_console.hits - control_logs.measure_console.hits} " <>
          "new hit, all metadata " <>
          "#{detector_logs.measure_all.hits - control_logs.measure_all.hits}. " <>
          "Database detector only: each form put into a column by SQL -> " <>
          "bytea column #{bytea_found} of #{length(forms.bytes)} found, other " <>
          "column #{text_found} of #{length(forms.text)} found.",
      holds:
        statuses(sequence) == [201, 201, 201, 201, 201] and read.status == 200 and
          welcomes.status == 200 and bob_reads and mls_rows > 0 and
          with_text == 0 and
          database.hits == [] and log_hits == 0,
      control_detects:
        plain.status == 201 and control_database.hits != [] and
          detector_logs.measure_console.hits > control_logs.measure_console.hits and
          detector_logs.measure_all.hits > control_logs.measure_all.hits and
          bytea_found == length(forms.bytes) and
          text_found == length(forms.text) and
          length(ctx.raced_conversations) >= length(forms.text),
      data: %{
        forms: length(forms.bytes),
        mls_rows: mls_rows,
        database: database,
        log: logs,
        control: %{
          database_hits: control_database.hits,
          log_after_plain_send: control_logs,
          log_after_harness_line: detector_logs,
          forms_found_in_bytea_column: bytea_found,
          forms_found_in_other_column: text_found
        }
      }
    }
  end

  defp hit_columns(%{hits: []}), do: "no column"

  defp hit_columns(%{hits: hits}),
    do: Enum.map_join(hits, ", ", &"#{&1.table}.#{&1.column} (#{&1.rows} row)")

  # -- 6. A KeyPackage is given once ------------------------------------------

  def key_package_given_once(ctx) do
    single_use = 50
    claims = 200
    target = new_member(ctx, "target")
    last_resort = target.last_resort

    # The device uploaded one real single-use KeyPackage. The other 49 are
    # rows of random bytes put in by SQL: a claim does not read the bytes.
    insert_key_packages(ctx, target.device_id, single_use - 1)

    responses =
      ctx
      |> take(claims)
      |> Enum.map(fn device -> fn -> claim(ctx, device, target) end end)
      |> race()

    result = detect_double_hand_out(Enum.map(responses, &claimed/1))

    claimed_rows =
      DB.one!(
        ctx.admin,
        "SELECT count(*) FROM key_packages WHERE device_id = $1 AND claimed_at IS NOT NULL",
        [target.device_id]
      )

    last_resort_ok =
      Enum.all?(responses, fn response ->
        case claimed(response) do
          {:last_resort, hash} -> hash == hash(Base.decode64!(last_resort))
          _ -> true
        end
      end)

    # Control 1: a real race in the scratch database with a claim that has no
    # lock: SELECT the first unclaimed row, wait, UPDATE it. This is SQL of the
    # harness, not code of the server. It shows the detector on a real double
    # hand-out.
    naive_device = Seed.device(Seed.user(ctx.family, "naive"))
    insert_key_packages(ctx, naive_device.device_id, 5)

    naive =
      ctx.connections
      |> Enum.map(fn conn ->
        fn -> naive_claim(conn, naive_device.device_id) end
      end)
      |> race()
      |> detect_double_hand_out()

    # Control 2: a recorded result with one KeyPackage twice.
    recorded =
      detect_double_hand_out([
        {:single_use, "a"},
        {:single_use, "b"},
        {:single_use, "a"},
        {:last_resort, "z"}
      ])

    %{
      id: 6,
      claim: "A KeyPackage is given once",
      measured:
        "HTTP: #{claims} concurrent claims for one device that has " <>
          "#{single_use} single-use KeyPackages (1 real upload, " <>
          "#{single_use - 1} rows of random bytes put in by SQL) and one real " <>
          "last-resort one.",
      numbers:
        "Answers 200: #{Enum.count(responses, &(&1.status == 200))} of " <>
          "#{claims}. Distinct single-use KeyPackages given: #{result.distinct} " <>
          "(must be #{single_use}), given twice: #{result.twice}. Last-resort " <>
          "given: #{result.last_resort} (must be #{claims - single_use}). " <>
          "Claimed rows in the database: #{claimed_rows}.",
      control:
        "Detector only (the server's claim cannot be made unsafe without a " <>
          "code change). Real race of a harness claim without a lock, " <>
          "#{length(ctx.connections)} connections: #{naive.twice} KeyPackage " <>
          "given more than once. Recorded result with one duplicate: " <>
          "#{recorded.twice} found.",
      holds:
        Enum.all?(responses, &(&1.status == 200)) and
          result.distinct == single_use and result.twice == 0 and
          result.last_resort == claims - single_use and result.none == 0 and
          claimed_rows == single_use and last_resort_ok,
      control_detects: naive.twice > 0 and recorded.twice == 1,
      data: %{
        single_use: single_use,
        claims: claims,
        distinct_given: result.distinct,
        given_twice: result.twice,
        last_resort_given: result.last_resort,
        claimed_rows: claimed_rows,
        control: %{
          naive_given_twice: naive.twice,
          recorded_given_twice: recorded.twice
        }
      }
    }
  end

  def claim(ctx, device, target) do
    HTTP.call(
      :post,
      "#{@api}/conversations/#{ctx.conversation}/key_packages/claim",
      token: device.token,
      json: %{"device_ids" => [target.device_id]}
    )
  end

  # What one claim gave, with the bytes reduced to a hash.
  defp claimed(%{
         status: 200,
         json: %{"data" => [%{"key_package" => bytes} = one]}
       })
       when is_binary(bytes) do
    kind = if one["last_resort"], do: :last_resort, else: :single_use
    {kind, hash(Base.decode64!(bytes))}
  end

  defp claimed(_response), do: :none

  defp hash(bytes), do: :crypto.hash(:sha256, bytes)

  @doc "The detector: how many single-use KeyPackages were given, and twice."
  def detect_double_hand_out(claimed) do
    single_use = for {:single_use, hash} <- claimed, do: hash

    %{
      distinct: single_use |> Enum.uniq() |> length(),
      twice:
        single_use
        |> Enum.frequencies()
        |> Enum.count(fn {_hash, count} -> count > 1 end),
      last_resort: Enum.count(claimed, &match?({:last_resort, _}, &1)),
      none: Enum.count(claimed, &(&1 == :none))
    }
  end

  def insert_key_packages(ctx, device_id, count) do
    for _ <- 1..count do
      DB.query!(
        ctx.admin,
        """
        INSERT INTO key_packages
          (id, device_id, bytes, last_resort, expires_at, inserted_at, updated_at)
        VALUES
          (gen_random_uuid(), $1, $2, false,
           (now() + interval '30 days') AT TIME ZONE 'utc',
           clock_timestamp() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc')
        """,
        [device_id, "harness key package " <> :crypto.strong_rand_bytes(32)]
      )
    end
  end

  defp naive_claim(conn, device_id) do
    {:ok, claimed} =
      Postgrex.transaction(conn, fn conn ->
        %{rows: [[id, bytes]]} =
          Postgrex.query!(
            conn,
            """
            SELECT id, bytes FROM key_packages
             WHERE device_id = $1 AND claimed_at IS NULL AND NOT last_resort
             ORDER BY inserted_at, id LIMIT 1
            """,
            [device_id]
          )

        Postgrex.query!(conn, "SELECT pg_sleep(0.2)", [])

        Postgrex.query!(
          conn,
          "UPDATE key_packages SET claimed_at = now() AT TIME ZONE 'utc' WHERE id = $1",
          [id]
        )

        {:single_use, hash(bytes)}
      end)

    claimed
  end

  # -- 7. A repeated send makes no second row ---------------------------------

  def repeated_send(ctx) do
    [alice, second_device] = take(ctx, 2)
    start_group(ctx, alice, [second_device])
    id = DB.uuid(ctx.conversation)
    alice_message = message(alice, ctx.conversation)

    rows = fn ->
      count_rows(
        ctx,
        "conversation_id = $1 AND kind = 'application' AND sender_device_id = $2",
        [id, alice.device_id]
      )
    end

    same = %{"client_message_id" => client_message_id()}

    send_same = fn ->
      send_entry(alice, ctx.conversation, "application", alice_message, same)
    end

    first = send_same.()
    second = send_same.()
    rows_two_sends = rows.()
    burst = race(for _ <- 1..8, do: send_same)
    rows_after_burst = rows.()

    same_row =
      [first, second | burst]
      |> Enum.map(&get_in(&1.json, ["data", "payload", "message_id"]))
      |> Enum.uniq()
      |> length()

    # Control: one more send with another client message id.
    other =
      send_entry(
        alice,
        ctx.conversation,
        "application",
        message(alice, ctx.conversation)
      )

    rows_control = rows.()

    # A second race: 8 sends of one new id at once, from another device.
    fresh = %{"client_message_id" => client_message_id()}
    second_message = message(second_device, ctx.conversation)

    fresh_burst =
      race(
        for _ <- 1..8 do
          fn ->
            send_entry(
              second_device,
              ctx.conversation,
              "application",
              second_message,
              fresh
            )
          end
        end
      )

    fresh_rows =
      count_rows(ctx, "conversation_id = $1 AND client_message_id = $2", [
        id,
        Ecto.UUID.dump!(fresh["client_message_id"])
      ])

    %{
      id: 7,
      claim:
        "A repeated send with the same client message id makes no second row",
      measured:
        "HTTP: one real application message with one client message id: " <>
          "twice in a row, 8 more at once, then 8 at once with a new id from " <>
          "another member device. " <>
          "Rows counted in the database.",
      numbers:
        "First #{first.status}, second #{second.status}, rows " <>
          "#{rows_two_sends}. 8 more at once: #{inspect(Enum.frequencies(statuses(burst)))}, " <>
          "rows #{rows_after_burst}, distinct message ids in all 10 answers " <>
          "#{same_row}. 8 at once with a new id: " <>
          "#{inspect(Enum.frequencies(statuses(fresh_burst)))}, rows #{fresh_rows}.",
      control:
        "One send with another client message id: #{other.status}, rows " <>
          "#{rows_after_burst} -> #{rows_control}.",
      holds:
        first.status == 201 and second.status == 200 and rows_two_sends == 1 and
          Enum.all?(burst, &(&1.status == 200)) and rows_after_burst == 1 and
          same_row == 1 and fresh_rows == 1 and
          Enum.count(fresh_burst, &(&1.status == 201)) == 1 and
          Enum.all?(fresh_burst, &(&1.status in [200, 201])),
      control_detects:
        other.status == 201 and rows_control == rows_after_burst + 1,
      data: %{
        first: first.status,
        second: second.status,
        rows_after_two_sends: rows_two_sends,
        burst_statuses: Enum.frequencies(statuses(burst)),
        rows_after_burst: rows_after_burst,
        new_id_burst_statuses: Enum.frequencies(statuses(fresh_burst)),
        new_id_rows: fresh_rows,
        control: %{status: other.status, rows: rows_control}
      }
    }
  end

  # -- 8 and 9. Stable device id; sign-out ends the session -------------------

  # Sign-in over HTTP with a passkey: POST /auth/passkeys/assert/challenge,
  # then POST /auth/passkeys/assert with an assertion signed by a key this
  # process holds. The first sign-in of a person stores that key as their
  # passkey (directly in the database, no session). The challenge bytes are
  # read in this process, as a browser would read them from the
  # authenticator API; the server checks the signature, origin and rp id.
  def sign_in(user, jar, extra \\ %{}) do
    passkey = Measure.Seed.passkey(user)

    challenge =
      HTTP.call(:post, "#{@api}/auth/passkeys/assert/challenge",
        jar: jar,
        json: %{"username" => user.username}
      )

    handle = challenge.json["challenge_handle"]
    {:ok, record} = Famichat.Auth.Passkeys.fetch_assertion_challenge(handle)
    webauthn = Application.fetch_env!(:famichat, :webauthn)

    # rp id hash, flags UP=1 UV=1, sign count 0 (no counter).
    auth_data =
      :crypto.hash(:sha256, Keyword.fetch!(webauthn, :rp_id)) <>
        <<0x05, 0::unsigned-big-integer-32>>

    client_data =
      Jason.encode!(%{
        "type" => "webauthn.get",
        "challenge" => Base.url_encode64(record.challenge, padding: false),
        "origin" => Keyword.fetch!(webauthn, :origin),
        "crossOrigin" => false
      })

    signature =
      :crypto.sign(
        :ecdsa,
        :sha256,
        auth_data <> :crypto.hash(:sha256, client_data),
        [passkey.private_key, :secp256r1]
      )

    response =
      HTTP.call(:post, "#{@api}/auth/passkeys/assert",
        jar: jar,
        json:
          Map.merge(
            %{
              "challenge_handle" => handle,
              "challenge" =>
                Base.url_encode64(record.challenge, padding: false),
              "credential_id" =>
                Base.encode64(passkey.credential_id, padding: false),
              "authenticator_data" => Base.encode64(auth_data, padding: false),
              "client_data_json" => Base.encode64(client_data, padding: false),
              "signature" => Base.encode64(signature, padding: false)
            },
            extra
          )
      )

    %{
      status: response.status,
      device_id: response.json["device_id"],
      access: response.json["access_token"],
      refresh: response.json["refresh_token"]
    }
  end

  def sign_out(jar),
    do: HTTP.call(:get, "/en/logout", jar: jar, accept: "text/html")

  def access_status(session),
    do: HTTP.call(:get, "#{@api}/me", token: session.access).status

  def refresh_status(session) do
    HTTP.call(:post, "#{@api}/auth/sessions/refresh",
      json: %{
        "device_id" => session.device_id,
        "refresh_token" => session.refresh
      }
    ).status
  end

  def sign_in_claims(ctx) do
    [a, b, c, d] =
      for label <- ~w(ann ben cat dan), do: Seed.user(ctx.family, label)

    jar = HTTP.new_jar()

    # Person A, one browser: sign in, sign out, sign in.
    a1 = sign_in(a, jar)
    cookie = HTTP.cookie_attributes(jar, "_famichat_devices")
    cookie_value = HTTP.cookie_value(jar, "_famichat_devices") || ""
    access_before = access_status(a1)
    out_1 = sign_out(jar)
    access_after = access_status(a1)
    refresh_after = refresh_status(a1)
    a2 = sign_in(a, jar)
    access_new = access_status(a2)
    access_old_again = access_status(a1)

    # Person B in the same browser, then A again.
    out_2 = sign_out(jar)
    b1 = sign_in(b, jar)
    out_3 = sign_out(jar)
    a3 = sign_in(a, jar)
    sign_out(jar)

    # Person B again, from a copy of the browser in which one character of the
    # device cookie is changed.
    b2 = sign_in(b, HTTP.changed_copy(jar, "_famichat_devices"))

    # Person D: asks for a device id in the request, then revokes the device.
    wanted = Ecto.UUID.generate()
    d1 = sign_in(d, jar, %{"device_id" => wanted})

    revoke =
      HTTP.call(:delete, "#{@api}/auth/devices/#{d1.device_id}",
        token: d1.access
      )

    d2 = sign_in(d, jar)

    # Control: the same sign-in without the cookie jar (a new browser each
    # time), and a session that is not signed out.
    c1 = sign_in(c, HTTP.new_jar())
    c2 = sign_in(c, HTTP.new_jar())
    control_access = access_status(c1)
    control_refresh = refresh_status(c1)

    all = [a1, a2, b1, a3, b2, d1, d2, c1, c2]
    signed_in = Enum.all?(all, &(&1.status == 201 and is_binary(&1.device_id)))
    signed_out = Enum.all?([out_1, out_2, out_3], &(&1.status == 302))

    stable = %{
      id: 8,
      claim: "Stable device id: one per browser and person",
      measured:
        "HTTP with a cookie jar: sign-in by POST /auth/passkeys/assert, " <>
          "sign-out by GET /en/logout, revocation by " <>
          "DELETE /auth/devices/:id.",
      numbers:
        "Sign in, sign out, sign in: same id #{a2.device_id == a1.device_id}. " <>
          "Second person, same jar: different id " <>
          "#{b1.device_id != a1.device_id}; first person after that: same id " <>
          "#{a3.device_id == a1.device_id}. After revocation " <>
          "(#{revoke.status}): new id #{d2.device_id != d1.device_id}. Device " <>
          "id asked for in the request was used: #{d1.device_id == wanted}. " <>
          "Device cookie with one character changed: remembered id used " <>
          "#{b2.device_id == b1.device_id}. " <>
          "Cookie: HttpOnly #{"httponly" in cookie}, SameSite=Lax " <>
          "#{"samesite=lax" in cookie}, Secure #{"secure" in cookie}, holds " <>
          "the bare device id #{String.contains?(cookie_value, a1.device_id || "?")}.",
      control:
        "Same sign-in twice without the cookie jar: same id " <>
          "#{c2.device_id == c1.device_id} (must be false).",
      holds:
        signed_in and signed_out and a2.device_id == a1.device_id and
          b1.device_id != a1.device_id and a3.device_id == a1.device_id and
          revoke.status == 204 and d2.device_id != d1.device_id and
          d1.device_id != wanted and b2.device_id != b1.device_id and
          "httponly" in cookie and
          not String.contains?(cookie_value, a1.device_id || "?"),
      control_detects: signed_in and c2.device_id != c1.device_id,
      data: %{
        sign_in_route: "POST /api/v1/auth/passkeys/assert",
        same_id_after_sign_out: a2.device_id == a1.device_id,
        second_person_different_id: b1.device_id != a1.device_id,
        first_person_keeps_id: a3.device_id == a1.device_id,
        new_id_after_revocation: d2.device_id != d1.device_id,
        requested_device_id_used: d1.device_id == wanted,
        changed_cookie_used: b2.device_id == b1.device_id,
        cookie_attributes: cookie,
        control: %{same_id_without_jar: c2.device_id == c1.device_id}
      }
    }

    ended = %{
      id: 9,
      claim: "Sign-out ends the session: the old tokens are refused",
      measured:
        "HTTP: the access token on GET /me and the refresh token on POST " <>
          "/auth/sessions/refresh, both from before the sign-out.",
      numbers:
        "Access token: #{access_before} before sign-out, #{access_after} " <>
          "after. Refresh token after sign-out: #{refresh_after}. After the " <>
          "next sign-in: new access token #{access_new}, old access token " <>
          "#{access_old_again}.",
      control:
        "A session that is not signed out: access token #{control_access}, " <>
          "refresh token #{control_refresh}.",
      holds:
        signed_out and access_before == 200 and access_after == 401 and
          refresh_after == 401 and access_new == 200 and access_old_again == 401,
      control_detects: control_access == 200 and control_refresh == 200,
      data: %{
        access_before_sign_out: access_before,
        access_after_sign_out: access_after,
        refresh_after_sign_out: refresh_after,
        new_access_after_next_sign_in: access_new,
        old_access_after_next_sign_in: access_old_again,
        control: %{access: control_access, refresh: control_refresh}
      }
    }

    [stable, ended]
  end

  # -- 14. A reused refresh token ends the session, the device stays ----------

  defp refresh(device_id, refresh_token) do
    HTTP.call(:post, "#{@api}/auth/sessions/refresh",
      json: %{"device_id" => device_id, "refresh_token" => refresh_token}
    )
  end

  defp revoked?(ctx, device_id) do
    case DB.query!(
           ctx.admin,
           "SELECT revoked_at IS NOT NULL FROM user_devices WHERE device_id = $1",
           [device_id || ""]
         ) do
      %{rows: [[value]]} -> value
      _ -> :no_such_device
    end
  end

  def refresh_reuse(ctx) do
    [e, f] = for label <- ~w(eve fay), do: Seed.user(ctx.family, label)
    jar = HTTP.new_jar()

    # Claims 8 and 9 used up the sign-in rate limit of this address. The
    # counters are reset here (in this process), so that the sign-ins below
    # are answered.
    Famichat.Cache.clear()

    # One rotation, then a value that is no token of this session.
    s1 = sign_in(e, jar)
    rotated = refresh(s1.device_id, s1.refresh)
    new_access = rotated.json["access_token"]
    new_refresh = rotated.json["refresh_token"]
    garbage = refresh(s1.device_id, "not-a-token-of-this-session")
    access_after_garbage = access_status(%{access: new_access})
    revoked_after_garbage = revoked?(ctx, s1.device_id)

    # The reuse: the token from before the rotation is sent again.
    reuse = refresh(s1.device_id, s1.refresh)
    access_after_reuse = access_status(%{access: new_access})
    refresh_after_reuse = refresh(s1.device_id, new_refresh)
    revoked_after_reuse = revoked?(ctx, s1.device_id)
    s2 = sign_in(e, jar)

    # Control: the same steps without the reuse, then a real revocation, to
    # show that the checks see a live session and a revoked device.
    c1 = sign_in(f, HTTP.new_jar())
    c_rotated = refresh(c1.device_id, c1.refresh)
    c_access = access_status(%{access: c_rotated.json["access_token"]})
    c_again = refresh(c1.device_id, c_rotated.json["refresh_token"])

    c_revoke =
      HTTP.call(:delete, "#{@api}/auth/devices/#{c1.device_id}",
        token: c_again.json["access_token"]
      )

    c_revoked = revoked?(ctx, c1.device_id)

    %{
      id: 14,
      claim:
        "A reused refresh token ends the session and keeps the device; a " <>
          "value that is no token changes nothing",
      measured:
        "HTTP: sign-in, one refresh, a refresh with a made-up value, then " <>
          "a refresh with the token from before the rotation. DB: " <>
          "user_devices.revoked_at of the device. (The sign-in rate limit " <>
          "counters are reset before this claim.)",
      numbers:
        "Refresh #{rotated.status}. Made-up value: #{garbage.status}, access " <>
          "token after it #{access_after_garbage}, device revoked " <>
          "#{revoked_after_garbage}. Reused token: #{reuse.status}; after " <>
          "it access token #{access_after_reuse}, newest refresh token " <>
          "#{refresh_after_reuse.status}, device revoked " <>
          "#{revoked_after_reuse}. Next sign-in in the same browser: same " <>
          "device id #{s2.device_id == s1.device_id}.",
      control:
        "No reuse: sign-in #{c1.status}, second refresh #{c_again.status}, access token " <>
          "#{c_access}. Real revocation (#{c_revoke.status}): device revoked " <>
          "#{c_revoked} (must be true).",
      holds:
        s1.status == 201 and rotated.status == 200 and garbage.status == 401 and
          access_after_garbage == 200 and revoked_after_garbage == false and
          reuse.status == 401 and access_after_reuse == 401 and
          refresh_after_reuse.status == 401 and revoked_after_reuse == false and
          s2.status == 201 and s2.device_id == s1.device_id,
      control_detects:
        c_rotated.status == 200 and c_again.status == 200 and c_access == 200 and
          c_revoke.status == 204 and c_revoked == true,
      data: %{
        refresh: rotated.status,
        made_up_value: garbage.status,
        access_after_made_up_value: access_after_garbage,
        revoked_after_made_up_value: revoked_after_garbage,
        reuse: reuse.status,
        access_after_reuse: access_after_reuse,
        newest_refresh_after_reuse: refresh_after_reuse.status,
        revoked_after_reuse: revoked_after_reuse,
        same_device_id_at_next_sign_in: s2.device_id == s1.device_id,
        control: %{
          second_refresh: c_again.status,
          access: c_access,
          revocation: c_revoke.status,
          revoked: c_revoked
        }
      }
    }
  end

  # -- 10. The header check reads the bytes -----------------------------------

  def header_check(ctx) do
    reset(ctx)
    alice = take_one(ctx)
    conversation = ctx.conversation
    id = DB.uuid(conversation)
    first = first_commit(alice, conversation)

    # A real application message of this conversation's group id, from a
    # client of its own (Alice's client has a pending commit).
    outside = Client.new!("measure header check")
    Client.create_group!(outside, conversation)

    a_message =
      Base.encode64(Client.send!(outside, conversation, "header check"))

    as_message =
      send_entry(alice, conversation, "application", first["ciphertext"])

    other_group = send_commit(alice, ctx.other_conversation, first)

    message_as_commit = send_entry(alice, conversation, "commit", a_message)

    rows_refused =
      count_rows(ctx, "conversation_id IN ($1, $2)", [
        id,
        DB.uuid(ctx.other_conversation)
      ])

    # Control: the same commit, not changed.
    control = send_commit(alice, conversation, first)
    accepted(conversation, alice, first, [])

    # A stated epoch beside the bytes changes nothing.
    message_1 = message(alice, conversation)
    next = group_commit(conversation, alice)
    stated = send_commit(alice, conversation, next, %{"epoch" => 0})
    accepted(conversation, alice, next, [])
    stored_epoch = get_in(stated.json, ["data", "payload", "epoch"])

    # Now at epoch 2: a message of epoch 1 that states epoch 2 is still stale.
    lying =
      send_entry(alice, conversation, "application", message_1, %{
        "epoch" => 2
      })

    detail = fn response ->
      get_in(response.json, ["error", "details", "ciphertext"])
    end

    %{
      id: 10,
      claim:
        "The header check reads kind, group and epoch from the bytes, not from the request",
      measured:
        "HTTP: a real first commit sent as a message, sent into another " <>
          "conversation of the sender, a real message sent as a commit, " <>
          "and an `epoch` field beside the bytes.",
      numbers:
        "Commit sent as a message: #{as_message.status} #{detail.(as_message)}. " <>
          "Commit into another conversation: #{other_group.status} " <>
          "#{detail.(other_group)}. Message sent as a commit: " <>
          "#{message_as_commit.status} #{detail.(message_as_commit)}. Rows " <>
          "stored by the three: #{rows_refused}. Commit of epoch 1 that states " <>
          "epoch 0: #{stated.status}, stored epoch #{stored_epoch}. Message " <>
          "of epoch 1 that states epoch 2, at epoch 2: #{lying.status} " <>
          "#{error_code(lying)}.",
      control: "The same commit, not changed: #{control.status}.",
      holds:
        as_message.status == 422 and detail.(as_message) == "wrong_kind" and
          other_group.status == 422 and detail.(other_group) == "wrong_group" and
          message_as_commit.status == 422 and rows_refused == 0 and
          stated.status == 201 and stored_epoch == 1 and stale?(lying),
      control_detects: control.status == 201,
      data: %{
        commit_as_message: as_message.status,
        commit_into_other_conversation: other_group.status,
        message_as_commit: message_as_commit.status,
        rows_stored_by_refused: rows_refused,
        stated_epoch_ignored: stored_epoch == 1,
        control: %{status: control.status}
      }
    }
  end

  # -- 11. The MLS identity of a device is fixed -------------------------------

  def fixed_identity(ctx) do
    device = new_member(ctx, "eve")

    upload = fn json ->
      HTTP.call(:post, "#{@api}/me/key_packages",
        token: device.token,
        json: json
      )
    end

    stored = fn ->
      DB.one!(
        ctx.admin,
        "SELECT count(*) FROM key_packages WHERE device_id = $1",
        [
          device.device_id
        ]
      )
    end

    rows_before = stored.()

    # The device is enrolled with its own client. A KeyPackage of another
    # client has another signature key.
    another = Client.new!("measure another client")

    refused =
      upload.(%{
        "key_packages" => [Base.encode64(Client.key_package!(another))]
      })

    rows_after = stored.()

    control =
      upload.(%{
        "last_resort_key_package" => Base.encode64(key_package(device))
      })

    %{
      id: 11,
      claim:
        "The MLS signature key of a device does not change after its first upload",
      measured:
        "HTTP: a device enrolled with its own OpenMLS client uploads a " <>
          "valid KeyPackage of another client.",
      numbers:
        "Upload with another signature key: #{refused.status} " <>
          "#{error_code(refused)}, KeyPackage rows #{rows_before} -> #{rows_after}.",
      control:
        "Upload of a KeyPackage with the same signature key: #{control.status}.",
      holds:
        refused.status == 409 and
          error_code(refused) == "signature_key_mismatch" and
          rows_before == rows_after,
      control_detects: control.status == 201,
      data: %{refused: refused.status, control: %{status: control.status}}
    }
  end

  # -- 12. A Welcome goes to the device it names -------------------------------

  def welcome_delivery(ctx) do
    reset(ctx)
    alice = take_one(ctx)
    carol = take_one(ctx)
    bob = new_member(ctx)
    first = first_commit(alice, ctx.conversation, [bob])

    alice
    |> send_commit(ctx.conversation, first)
    |> expect!(201, "first commit with a Welcome")

    accepted(ctx.conversation, alice, first, [])

    welcomes = fn device ->
      HTTP.call(:get, "#{@api}/conversations/#{ctx.conversation}/welcomes",
        token: device.token
      )
    end

    for_bob = welcomes.(bob)
    for_carol = welcomes.(carol)
    for_alice = welcomes.(alice)

    same_bytes =
      Enum.map(for_bob.json["data"] || [], & &1["welcome"]) == [
        first["welcome"]
      ]

    # Bob joins from the Welcome he was given.
    joined =
      case for_bob.json["data"] do
        [%{"welcome" => welcome}] ->
          Client.join(bob.mls, Base.decode64!(welcome)) ==
            {:ok, DB.uuid(ctx.conversation)}

        _ ->
          false
      end

    count = fn response -> length(response.json["data"] || []) end

    %{
      id: 12,
      claim: "A Welcome is given to the device it names, and to no other",
      measured:
        "HTTP: GET /conversations/:id/welcomes by the named device, by the " <>
          "sender and by a third device of the conversation.",
      numbers:
        "Third device: #{for_carol.status}, #{count.(for_carol)} Welcomes. " <>
          "Sender: #{for_alice.status}, #{count.(for_alice)} Welcomes.",
      control:
        "The named device: #{for_bob.status}, #{count.(for_bob)} Welcome, the " <>
          "bytes are the Welcome that was sent: #{same_bytes}, and the device " <>
          "joins the group from it: #{joined}.",
      holds:
        for_carol.status == 200 and count.(for_carol) == 0 and
          for_alice.status == 200 and count.(for_alice) == 0,
      control_detects:
        for_bob.status == 200 and count.(for_bob) == 1 and same_bytes and joined,
      data: %{
        third_device: count.(for_carol),
        sender: count.(for_alice),
        control: %{named_device: count.(for_bob), same_bytes: same_bytes}
      }
    }
  end

  # -- 13. Only a member reaches the delivery service ---------------------------

  def members_only(ctx) do
    reset(ctx)
    alice = take_one(ctx)
    conversation = ctx.conversation

    stranger =
      ctx.other_family
      |> Seed.user("stranger")
      |> Seed.device()
      |> enrol()

    requests = fn device ->
      [
        HTTP.call(:get, "#{@api}/conversations/#{conversation}/roster",
          token: device.token
        ),
        HTTP.call(:get, "#{@api}/conversations/#{conversation}/welcomes",
          token: device.token
        ),
        HTTP.call(:get, "#{@api}/conversations/#{conversation}/messages",
          token: device.token
        ),
        claim(ctx, device, alice),
        send_commit(device, conversation, first_commit(device, conversation))
      ]
    end

    outside = statuses(requests.(stranger))
    rows = count_rows(ctx, "conversation_id = $1", [DB.uuid(conversation)])
    inside = statuses(requests.(alice))

    no_token =
      HTTP.call(:get, "#{@api}/conversations/#{conversation}/roster").status

    %{
      id: 13,
      claim:
        "Only a member of the conversation reaches its roster, Welcomes, log, claims and appends",
      measured:
        "HTTP: roster, welcomes, messages, claim and append by a signed-in, " <>
          "enrolled device of another family, and the roster without a token.",
      numbers:
        "Not a member: #{inspect(outside)}, rows stored #{rows}. Without a " <>
          "token: #{no_token}.",
      control: "The same five requests by a member: #{inspect(inside)}.",
      holds:
        outside == [404, 404, 404, 404, 404] and rows == 0 and no_token == 401,
      control_detects: inside == [200, 200, 200, 200, 201],
      data: %{
        not_a_member: outside,
        without_token: no_token,
        control: %{member: inside}
      }
    }
  end

  # -- 15. The server accepts only what OpenMLS accepts -------------------------

  def openmls_check(ctx) do
    [alice, bob] = take(ctx, 2)
    carol = new_member(ctx, "carol")

    stranger =
      ctx.other_family
      |> Seed.user("outsider")
      |> Seed.device()
      |> enrol()

    # KeyPackages: a real one of a new device, with each byte changed.
    uploader = ctx.family |> Seed.user("uploader") |> Seed.device()
    real_key_package = key_package(uploader)

    key_package_answers =
      for position <- 0..(byte_size(real_key_package) - 1) do
        changed = flip(real_key_package, position)

        HTTP.call(:post, "#{@api}/me/key_packages",
          token: uploader.token,
          json: %{"key_packages" => [Base.encode64(changed)]}
        ).status
      end

    key_package_rows =
      DB.one!(
        ctx.admin,
        "SELECT count(*) FROM key_packages WHERE device_id = $1",
        [
          uploader.device_id
        ]
      )

    key_package_control =
      HTTP.call(:post, "#{@api}/me/key_packages",
        token: uploader.token,
        json: %{"key_packages" => [Base.encode64(real_key_package)]}
      ).status

    # Commits: Alice's real update commit at epoch 1, with each byte changed,
    # except the two MACs at its end (see "Not measured").
    start_group(ctx, alice, [bob])
    commit = group_commit(ctx.conversation, alice)
    bytes = Base.decode64!(commit["ciphertext"])
    checked = byte_size(bytes) - 66

    commit_answers =
      for position <- 0..(checked - 1) do
        if rem(position, 15) == 0, do: MessageRateLimiter.reset_for_test()
        changed = Base.encode64(flip(bytes, position))

        send_commit(alice, ctx.conversation, %{commit | "ciphertext" => changed}).status
      end

    MessageRateLimiter.reset_for_test()
    epoch_after_changes = security_epoch(ctx)

    # The same valid commit, sent from Bob's device.
    wrong_sender = send_commit(bob, ctx.conversation, commit)

    # Control: the commit, not changed, from Alice.
    commit_control = send_commit(alice, ctx.conversation, commit)
    accepted(ctx.conversation, alice, commit, [bob])

    # A commit that adds Carol, stating Bob as the added device.
    adds_carol = group_commit(ctx.conversation, alice, [carol])

    misstated =
      send_commit(alice, ctx.conversation, adds_carol, %{
        "welcome_device_ids" => [bob.device_id]
      })

    stated_control = send_commit(alice, ctx.conversation, adds_carol)
    accepted(ctx.conversation, alice, adds_carol, [bob, carol])

    # A commit that adds a device of another family (not in the roster).
    adds_stranger = group_commit(ctx.conversation, alice, [stranger])
    not_in_roster = send_commit(alice, ctx.conversation, adds_stranger)
    dropped(alice, ctx.conversation)

    # First commits of another conversation: without the GroupInfo, and with
    # the GroupInfo of a group of another conversation id.
    other = ctx.other_conversation
    reset(ctx, other)
    first = first_commit(alice, other)
    no_group_info = send_commit(alice, other, Map.delete(first, "group_info"))

    foreign_info =
      Base.encode64(
        Client.create_group!(Client.new!("measure"), Ecto.UUID.generate())
      )

    wrong_group =
      send_commit(alice, other, %{first | "group_info" => foreign_info})

    first_control = send_commit(alice, other, first)
    accepted(other, alice, first, [])

    detail = fn response, field ->
      "#{response.status} #{get_in(response.json, ["error", "details", field])}"
    end

    key_package_accepted = Enum.count(key_package_answers, &(&1 == 201))
    commit_accepted = Enum.count(commit_answers, &(&1 == 201))
    refused_4xx = fn answers -> Enum.all?(answers, &(&1 in 400..499)) end

    %{
      id: 15,
      claim:
        "The server accepts a KeyPackage or a commit only when OpenMLS accepts it",
      measured:
        "HTTP: a real KeyPackage uploaded with each of its " <>
          "#{byte_size(real_key_package)} bytes changed (one at a time); a " <>
          "real commit sent with each of its first #{checked} of " <>
          "#{byte_size(bytes)} bytes changed; the valid commit from another " <>
          "member's device; a commit whose stated devices are not its own; " <>
          "a commit that adds a device outside the roster; first commits " <>
          "without a GroupInfo and with the GroupInfo of another group.",
      numbers:
        "KeyPackage with a changed byte: accepted #{key_package_accepted} of " <>
          "#{length(key_package_answers)}, answers " <>
          "#{inspect(Enum.frequencies(key_package_answers))}, rows stored " <>
          "#{key_package_rows}. Commit with a changed byte: accepted " <>
          "#{commit_accepted} of #{length(commit_answers)}, answers " <>
          "#{inspect(Enum.frequencies(commit_answers))}, epoch stays " <>
          "#{epoch_after_changes}. From another member's device: " <>
          "#{detail.(wrong_sender, "ciphertext")}. Stated devices not the " <>
          "commit's: #{detail.(misstated, "welcome_device_ids")}. Adds a " <>
          "device outside the roster: #{detail.(not_in_roster, "ciphertext")}. " <>
          "First commit without GroupInfo: #{detail.(no_group_info, "group_info")}; " <>
          "with another group's GroupInfo: #{detail.(wrong_group, "group_info")}.",
      control:
        "The same KeyPackage not changed: #{key_package_control}. The same " <>
          "commit not changed, from its sender: #{commit_control.status}. The " <>
          "commit that adds Carol, stating Carol: #{stated_control.status}. " <>
          "The first commit with its own GroupInfo: #{first_control.status}.",
      holds:
        key_package_accepted == 0 and refused_4xx.(key_package_answers) and
          key_package_rows == 0 and commit_accepted == 0 and
          refused_4xx.(commit_answers) and epoch_after_changes == 1 and
          wrong_sender.status == 422 and misstated.status == 422 and
          not_in_roster.status == 422 and no_group_info.status == 422 and
          wrong_group.status == 422,
      control_detects:
        key_package_control == 201 and commit_control.status == 201 and
          stated_control.status == 201 and first_control.status == 201,
      data: %{
        key_package_bytes: byte_size(real_key_package),
        key_package_answers: Enum.frequencies(key_package_answers),
        commit_bytes: byte_size(bytes),
        commit_bytes_changed: checked,
        commit_answers: Enum.frequencies(commit_answers),
        wrong_sender: wrong_sender.status,
        misstated_devices: misstated.status,
        not_in_roster: not_in_roster.status,
        no_group_info: no_group_info.status,
        wrong_group_info: wrong_group.status,
        control: %{
          key_package: key_package_control,
          commit: commit_control.status,
          stated: stated_control.status,
          first_commit: first_control.status
        }
      }
    }
  end

  defp flip(bytes, position) do
    tail = binary_part(bytes, position + 1, byte_size(bytes) - position - 1)

    binary_part(bytes, 0, position) <>
      <<Bitwise.bxor(:binary.at(bytes, position), 1)>> <> tail
  end

  # -- 16. The server's group is the clients' group ----------------------------

  def server_group_follows(ctx) do
    steps = 40
    devices = take(ctx, 6)
    [first | rest] = devices
    {start_with, outside} = Enum.split(rest, 2)
    start_group(ctx, first, start_with)
    :rand.seed(:exsss, {16, 16, 16})

    {members, _, checks} =
      Enum.reduce(1..steps, {[first | start_with], outside, []}, fn step,
                                                                    {members,
                                                                     outside,
                                                                     checks} ->
        if rem(step, 10) == 0, do: MessageRateLimiter.reset_for_test()
        sender = Enum.random(members)
        others = members -- [sender]

        {commit, members, outside} =
          case {:rand.uniform(3), outside, others} do
            {1, [_ | _], _} ->
              added = Enum.take_random(outside, 1)

              {group_commit(ctx.conversation, sender, added), members ++ added,
               outside -- added}

            {2, _, [_ | _]} ->
              removed = Enum.take_random(others, 1)

              {removal(ctx.conversation, sender, removed), members -- removed,
               outside ++ removed}

            _ ->
              {group_commit(ctx.conversation, sender), members, outside}
          end

        response = send_commit(sender, ctx.conversation, commit)
        everyone = members ++ outside
        accepted(ctx.conversation, sender, commit, everyone)

        # A removed device forgets the group, so that it can join again.
        for device <- outside, do: forget(device, ctx.conversation)

        check = %{
          status: response.status,
          same:
            same_group?(
              ctx,
              members,
              Client.epoch!(sender.mls, ctx.conversation)
            )
        }

        {members, outside, [check | checks]}
      end)

    checks = Enum.reverse(checks)
    matches = Enum.count(checks, & &1.same)

    # Control: a member's client moves on with a commit the server never
    # gets. The same comparison must now find a difference.
    member = hd(members)
    _unsent = group_commit(ctx.conversation, member)
    local_epoch = Client.merge!(member.mls, ctx.conversation)
    detected = not same_group?(ctx, nil, local_epoch)

    %{
      id: 16,
      claim:
        "The server's copy of each group has the same members and epoch as the clients' group",
      measured:
        "HTTP: #{steps} real commits by random members of a group of up to " <>
          "#{length(devices)} devices (renew, add, remove). After each, the " <>
          "server's group state (conversations.mls_public_group, read with " <>
          "the server's own OpenMLS code) is compared with the devices the " <>
          "harness put in the group and with the sender client's epoch.",
      numbers:
        "Commits accepted #{Enum.count(checks, &(&1.status == 201))} of " <>
          "#{steps}. Same members and epoch after #{matches} of #{steps}.",
      control:
        "A client merges a commit the server never got: difference found " <>
          "#{detected}.",
      holds: matches == steps and Enum.all?(checks, &(&1.status == 201)),
      control_detects: detected,
      data: %{steps: steps, same: matches, control_detected: detected}
    }
  end

  # The server's members are the signature keys of `members` (when given),
  # and its epoch is `epoch`.
  defp same_group?(ctx, members, epoch) do
    case server_group(ctx) do
      %{members: keys, epoch: ^epoch} ->
        members == nil or
          keys ==
            members |> Enum.map(&Client.signature_key!(&1.mls)) |> Enum.sort()

      _ ->
        false
    end
  end

  # -- 17. The roster version follows the roster -----------------------------

  @roster_triggers [
    {"user_devices", "user_devices_roster_bump"},
    {"conversation_users", "conversation_users_roster_bump"},
    {"family_memberships", "family_memberships_roster_bump"}
  ]

  def roster_version_follows(ctx) do
    steps = env_integer("MEASURE_ROSTER_STEPS", 150)
    world = roster_world(ctx, "r17")
    :rand.seed(:exsss, {17, 17, 17})

    {world, checks} =
      Enum.reduce(1..steps, {world, []}, fn _step, {world, checks} ->
        {world, check} = roster_step(ctx, world)
        {world, [check | checks]}
      end)

    checks = Enum.reverse(checks)
    reads = Enum.flat_map(checks, & &1.reads)
    changed = Enum.filter(reads, & &1.roster_changed)
    missed = Enum.count(changed, &(not &1.version_up))
    down = Enum.count(reads, & &1.version_down)
    extra = Enum.count(reads, &(&1.version_up and not &1.roster_changed))

    lowered = lower_version(ctx, world.group)

    # Control 1: the same random steps with the roster triggers off. A roster
    # change without a new version must now be found.
    {control_world, control_checks} =
      without_roster_triggers(ctx, fn ->
        world = roster_world(ctx, "r17c")

        Enum.reduce(1..40, {world, []}, fn _step, {world, checks} ->
          {world, check} = roster_step(ctx, world)
          {world, [check | checks]}
        end)
      end)

    _ = control_world

    control_missed =
      control_checks
      |> Enum.flat_map(& &1.reads)
      |> Enum.count(&(&1.roster_changed and not &1.version_up))

    # Control 2: with the "only up" trigger off, lowering is accepted.
    control_lowered =
      without_triggers(
        ctx,
        [{"conversations", "conversations_roster_version_only_up"}],
        fn ->
          lower_version(ctx, world.group)
        end
      )

    %{
      id: 17,
      claim:
        "The roster version goes up with every change to the roster, and never goes down",
      measured:
        "HTTP: #{steps} random steps on a group conversation and a family " <>
          "conversation (enrol a device, revoke a device over " <>
          "DELETE /auth/devices, sign in without enrolling, a person joins or " <>
          "leaves the group or the family). After each step both rosters are " <>
          "read with GET /roster and compared with the read before. Then a " <>
          "direct SQL UPDATE tries to lower the version.",
      numbers:
        "Roster reads #{length(reads)}. Roster changed #{length(changed)}, " <>
          "version went up for #{length(changed) - missed}, missed #{missed}. " <>
          "Version went down #{down}. Version up with the same roster " <>
          "#{extra} (allowed: a member without enrolled devices joins or " <>
          "leaves). Lowering by SQL: #{lowered}.",
      control:
        "Roster triggers off for 40 steps: roster changes without a new " <>
          "version found #{control_missed}. Only-up trigger off: lowering " <>
          "#{control_lowered}.",
      holds:
        missed == 0 and down == 0 and changed != [] and lowered == :refused,
      control_detects: control_missed > 0 and control_lowered == :accepted,
      data: %{
        steps: steps,
        reads: length(reads),
        changed: length(changed),
        missed: missed,
        down: down,
        extra: extra,
        lowered: lowered,
        control_missed: control_missed,
        control_lowered: control_lowered
      }
    }
  end

  # A family with its family conversation and a group conversation. The
  # observer is a member of both, with one device that is never changed: it
  # reads the rosters.
  defp roster_world(ctx, label) do
    family = Seed.family(label)
    observer = Seed.user(family, "observer")
    observer_device = enrol(Seed.device(observer))
    members = for i <- 1..3, do: Seed.user(family, "member#{i}")
    group = Seed.conversation(family, [observer | members])

    family_chat =
      Seed.conversation(family, [], Ecto.UUID.generate())
      |> tap(
        &DB.query!(
          ctx.admin,
          "UPDATE conversations SET conversation_type = 'family' WHERE id = $1",
          [DB.uuid(&1)]
        )
      )

    world = %{
      family: family,
      observer: observer_device,
      group: group,
      family_chat: family_chat,
      in_group: members,
      out_of_group: [],
      devices: []
    }

    Map.put(world, :last, read_rosters(world))
  end

  defp read_rosters(world) do
    for id <- [world.group, world.family_chat], into: %{} do
      response =
        :get
        |> HTTP.call("#{@api}/conversations/#{id}/roster",
          token: world.observer.token
        )
        |> expect!(200, "roster read")

      data = response.json["data"]

      {id,
       %{
         version: data["roster_version"],
         roster: data["roster"] |> Enum.map(& &1["device_id"]) |> Enum.sort()
       }}
    end
  end

  defp roster_step(ctx, world) do
    MessageRateLimiter.reset_for_test()
    people = world.in_group ++ world.out_of_group
    active = Enum.filter(world.devices, & &1.active)

    world =
      case {:rand.uniform(6), active, world.out_of_group} do
        {1, _, _} ->
          device = enrol(Seed.device(Enum.random(people)))
          %{world | devices: [Map.put(device, :active, true) | world.devices]}

        {2, [_ | _], _} ->
          device = Enum.random(active)

          :delete
          |> HTTP.call("/api/v1/auth/devices/#{device.device_id}",
            token: device.token
          )
          |> expect!(204, "revoke")

          devices =
            Enum.map(world.devices, fn d ->
              if d.device_id == device.device_id,
                do: %{d | active: false},
                else: d
            end)

          %{world | devices: devices}

        {3, _, _} ->
          _signed_in_only = Seed.device(Enum.random(people))
          world

        {4, _, _} when length(world.in_group) > 1 ->
          person = Enum.random(world.in_group)

          DB.query!(
            ctx.admin,
            "DELETE FROM conversation_users WHERE conversation_id = $1 AND user_id = $2",
            [DB.uuid(world.group), DB.uuid(person.id)]
          )

          %{
            world
            | in_group: world.in_group -- [person],
              out_of_group: [person | world.out_of_group]
          }

        {5, _, [_ | _]} ->
          person = Enum.random(world.out_of_group)
          Seed.join(world.group, person)

          %{
            world
            | in_group: [person | world.in_group],
              out_of_group: world.out_of_group -- [person]
          }

        _ ->
          # A new person joins the family (and so the family conversation).
          person = Seed.user(world.family, "joiner")
          %{world | out_of_group: [person | world.out_of_group]}
      end

    now = read_rosters(world)

    reads =
      for {id, after_step} <- now do
        before = Map.fetch!(world.last, id)

        %{
          roster_changed: after_step.roster != before.roster,
          version_up: after_step.version > before.version,
          version_down: after_step.version < before.version
        }
      end

    {%{world | last: now}, %{reads: reads}}
  end

  defp lower_version(ctx, conversation_id) do
    case Postgrex.query(
           ctx.admin,
           "UPDATE conversations SET roster_version = roster_version - 1 WHERE id = $1",
           [DB.uuid(conversation_id)]
         ) do
      {:ok, _} -> :accepted
      {:error, %Postgrex.Error{postgres: %{pg_code: "23514"}}} -> :refused
      {:error, _other} -> :other_error
    end
  end

  defp without_roster_triggers(ctx, fun),
    do: without_triggers(ctx, @roster_triggers, fun)

  defp without_triggers(ctx, triggers, fun) do
    Enum.each(triggers, fn {table, name} ->
      DB.query!(ctx.admin, "ALTER TABLE #{table} DISABLE TRIGGER #{name}")
    end)

    try do
      fun.()
    after
      Enum.each(triggers, fn {table, name} ->
        DB.query!(ctx.admin, "ALTER TABLE #{table} ENABLE TRIGGER #{name}")
      end)
    end
  end

  # -- 18. A roster answer's version names that roster ------------------------

  def roster_answer_consistent(ctx) do
    readers = env_integer("MEASURE_ROSTER_READERS", 6)
    reads_each = env_integer("MEASURE_ROSTER_READS", 60)
    world = roster_world(ctx, "r18")
    member = hd(world.in_group)
    stop = :atomics.new(1, [])

    writer =
      Task.async(fn -> churn(world, member, stop, 0) end)

    answers =
      1..readers
      |> Enum.map(fn _ ->
        Task.async(fn ->
          for _ <- 1..reads_each do
            world |> read_rosters() |> Map.fetch!(world.group)
          end
        end)
      end)
      |> Task.await_many(300_000)

    :atomics.put(stop, 1, 1)
    churned = Task.await(writer, 300_000)

    all = List.flatten(answers)
    split = versions_with_two_rosters(all)
    down = Enum.count(answers, &went_down?/1)

    # Control: a reader that reads the version, waits a little, then reads
    # the roster without checking the version again, while the same churn
    # runs. The same check must find a version with two rosters.
    stop = :atomics.new(1, [])
    writer = Task.async(fn -> churn(world, member, stop, 0) end)

    control =
      for _ <- 1..(readers * reads_each) do
        version =
          DB.one!(
            ctx.admin,
            "SELECT roster_version FROM conversations WHERE id = $1",
            [
              DB.uuid(world.group)
            ]
          )

        Process.sleep(2)

        roster =
          world
          |> read_rosters()
          |> Map.fetch!(world.group)
          |> Map.fetch!(:roster)

        %{version: version, roster: roster}
      end

    :atomics.put(stop, 1, 1)
    _ = Task.await(writer, 300_000)
    control_split = versions_with_two_rosters(control)

    %{
      id: 18,
      claim:
        "The roster and the version in one answer belong together: one version never comes with two rosters",
      measured:
        "HTTP: #{readers} readers each read GET /roster #{reads_each} times " <>
          "while a writer enrols and revokes devices of a member without a " <>
          "pause. All answers are grouped by version.",
      numbers:
        "Answers #{length(all)}, versions seen #{all |> Enum.map(& &1.version) |> Enum.uniq() |> length()}, " <>
          "roster changes by the writer #{churned}. Versions with two rosters: " <>
          "#{split}. Readers that saw the version go down: #{down}.",
      control:
        "A reader that reads the version and the roster without the second " <>
          "version read: versions with two rosters #{control_split}.",
      holds: split == 0 and down == 0 and churned > 0,
      control_detects: control_split > 0,
      data: %{
        answers: length(all),
        churned: churned,
        split: split,
        down: down,
        control_split: control_split
      }
    }
  end

  defp churn(world, member, stop, count) do
    if :atomics.get(stop, 1) == 1 do
      count
    else
      device = enrol(Seed.device(member))

      :delete
      |> HTTP.call("/api/v1/auth/devices/#{device.device_id}",
        token: device.token
      )
      |> expect!(204, "revoke")

      churn(world, member, stop, count + 2)
    end
  end

  defp versions_with_two_rosters(answers) do
    answers
    |> Enum.group_by(& &1.version, & &1.roster)
    |> Enum.count(fn {_version, rosters} ->
      rosters |> Enum.uniq() |> length() > 1
    end)
  end

  defp went_down?(answers) do
    answers
    |> Enum.map(& &1.version)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [a, b] -> b < a end)
  end

  # -- 19. An orphaned group can start again; another group cannot -----------

  def orphaned_group_restart(ctx) do
    trials = env_integer("MEASURE_RESTART_TRIALS", 30)
    :rand.seed(:exsss, {19, 19, 19})
    # Odd trials take every device of the group out of the roster, even
    # trials keep at least one in it.
    results =
      for trial <- 1..trials,
          do: restart_trial(ctx, orphan_all: rem(trial, 2) == 1)

    orphaned = Enum.filter(results, & &1.orphaned)
    alive = Enum.reject(results, & &1.orphaned)
    flag_right = Enum.count(results, & &1.flag_right)
    restarted = Enum.count(orphaned, &(&1.status == 201))
    refused = Enum.count(alive, &(&1.status == 409 and &1.unchanged))
    readable = Enum.count(orphaned, & &1.message_read)

    # Control: rule 3 of the trigger as it was before (the whole log is one
    # group). An orphaned group that starts again must then take no message.
    control =
      with_old_rule_three(ctx, fn -> restart_trial(ctx, orphan_all: true) end)

    control_detects = control.status == 201 and control.message_status == 409

    %{
      id: 19,
      claim:
        "A group with no device in the roster can start again with a new first commit; a group with one cannot",
      measured:
        "HTTP: #{trials} groups of 3 devices (a first commit, an add, a " <>
          "renew). In half of them every device leaves the roster, in the " <>
          "other half 0 to 2 random devices do (revoked, or its person " <>
          "leaves the conversation). " <>
          "Then a new device of a member sends a new first commit with the " <>
          "GroupInfo of a new group that adds another new device. GET /roster " <>
          "says group_orphaned before the send.",
      numbers:
        "Orphaned #{length(orphaned)}, started again #{restarted}; after it a " <>
          "message is accepted at epoch 1 and the added device reads it " <>
          "#{readable}. Not orphaned #{length(alive)}, refused with 409 stale " <>
          "and the group unchanged #{refused}. group_orphaned right " <>
          "#{flag_right} of #{trials}.",
      control:
        "Rule 3 over the whole log (as before): first commit #{control.status}, " <>
          "next message #{control.message_status}.",
      holds:
        orphaned != [] and alive != [] and restarted == length(orphaned) and
          readable == length(orphaned) and refused == length(alive) and
          flag_right == trials,
      control_detects: control_detects,
      data: %{
        trials: trials,
        orphaned: length(orphaned),
        restarted: restarted,
        readable: readable,
        alive: length(alive),
        refused: refused,
        flag_right: flag_right,
        control: control
      }
    }
  end

  defp restart_trial(ctx, opts \\ []) do
    MessageRateLimiter.reset_for_test()
    family = ctx.family
    people = for i <- 1..3, do: Seed.user(family, "g#{i}")
    conversation = Seed.conversation(family, people)
    [a, b, c] = Enum.map(people, &enrol(Seed.device(&1)))

    start_group(ctx, a, [b], conversation)
    commit = group_commit(conversation, a, [c])
    a |> send_commit(conversation, commit) |> expect!(201, "add")
    accepted(conversation, a, commit, [a, b, c])
    renew = group_commit(conversation, b)
    b |> send_commit(conversation, renew) |> expect!(201, "renew")
    accepted(conversation, b, renew, [a, b, c])

    group = [a, b, c]

    # Out of the roster: revoked, or its person left.
    gone =
      if Keyword.get(opts, :orphan_all, false),
        do: group,
        else: Enum.take_random(group, :rand.uniform(3) - 1)

    {left, revoked} =
      if gone != [] and :rand.uniform(4) == 1,
        do: Enum.split(gone, 1),
        else: {[], gone}

    for device <- revoked do
      :delete
      |> HTTP.call("/api/v1/auth/devices/#{device.device_id}",
        token: device.token
      )
      |> expect!(204, "revoke")
    end

    for device <- left do
      DB.query!(
        ctx.admin,
        "DELETE FROM conversation_users WHERE conversation_id = $1 AND user_id = $2",
        [DB.uuid(conversation), DB.uuid(device.user_id)]
      )
    end

    orphaned = length(gone) == 3

    staying =
      Enum.find(people, &(&1.id not in Enum.map(left, fn d -> d.user_id end)))

    newcomer = enrol(Seed.device(staying))
    reader = enrol(Seed.device(staying))

    flag =
      :get
      |> HTTP.call("#{@api}/conversations/#{conversation}/roster",
        token: newcomer.token
      )
      |> expect!(200, "roster")
      |> Map.fetch!(:json)
      |> get_in(["data", "group_orphaned"])

    before = server_state(ctx, conversation)
    first = first_commit(newcomer, conversation, [reader])
    response = send_commit(newcomer, conversation, first)

    {message_status, message_read} =
      if response.status == 201 do
        accepted(conversation, newcomer, first, [newcomer, reader])
        text = "after the new start #{System.unique_integer([:positive])}"
        bytes = message(newcomer, conversation, text)
        sent = send_entry(newcomer, conversation, "application", bytes)

        read =
          sent.status == 201 and
            Client.process!(reader.mls, conversation, Base.decode64!(bytes)) ==
              {:application, text}

        {sent.status, read}
      else
        dropped(newcomer, conversation)
        {nil, false}
      end

    %{
      orphaned: orphaned,
      flag_right: flag == orphaned,
      status: response.status,
      unchanged: server_state(ctx, conversation) == before,
      message_status: message_status,
      message_read: message_read
    }
  end

  defp server_state(ctx, conversation) do
    %{rows: [row]} =
      DB.query!(
        ctx.admin,
        "SELECT security_epoch, mls_public_group FROM conversations WHERE id = $1",
        [DB.uuid(conversation)]
      )

    row
  end

  @rule_three_migration "priv/repo/migrations/20261202100001_scope_removal_rule_to_current_group.exs"

  # Puts back the trigger function of migration 20261130100001 (rule 3 over
  # the whole log) for `fun`, then the current one. Both statements are read
  # from the migration that changed it: the first is its `up`, the second
  # its `down`.
  defp with_old_rule_three(ctx, fun) do
    [new, old] =
      Regex.scan(
        ~r/CREATE OR REPLACE FUNCTION messages_accept_log_entry\(\).*?\$\$ LANGUAGE plpgsql;/s,
        File.read!(@rule_three_migration)
      )
      |> Enum.map(&hd/1)

    DB.query!(ctx.admin, old)

    try do
      fun.()
    after
      DB.query!(ctx.admin, new)
    end
  end

  # -- 20. Two devices start an orphaned group at once: one wins --------------

  def orphaned_restart_race(ctx) do
    rounds = env_integer("MEASURE_RESTART_ROUNDS", 20)
    racers = env_integer("MEASURE_RESTART_RACERS", 8)
    results = for _ <- 1..rounds, do: restart_race(ctx, racers)

    one_winner = Enum.count(results, &(&1.winners == 1))
    losers_stale = Enum.count(results, & &1.losers_stale)
    server_is_winner = Enum.count(results, & &1.server_is_winner)
    in_flight = results |> Enum.map(& &1.in_flight) |> Enum.max()
    control = Enum.count(results, & &1.loser_valid_alone)

    %{
      id: 20,
      claim:
        "When devices start an orphaned group at the same moment, exactly one wins",
      measured:
        "HTTP: #{rounds} orphaned groups. In each, #{racers} new devices of " <>
          "members send their own new first commit at once. Then the server's " <>
          "group is read.",
      numbers:
        "Rounds with exactly one winner #{one_winner} of #{rounds}; all others " <>
          "409 stale in #{losers_stale}; the server's group is the winner's " <>
          "#{server_is_winner}. Most requests in flight at once: #{in_flight}.",
      control:
        "The losers' commits were valid: after the winner's device is revoked, " <>
          "one loser's commit sent alone is accepted in #{control} of #{rounds} rounds.",
      holds:
        one_winner == rounds and losers_stale == rounds and
          server_is_winner == rounds,
      control_detects: control == rounds,
      data: %{
        rounds: rounds,
        racers: racers,
        one_winner: one_winner,
        losers_stale: losers_stale,
        server_is_winner: server_is_winner,
        in_flight: in_flight,
        loser_valid_alone: control
      }
    }
  end

  defp restart_race(ctx, racers) do
    MessageRateLimiter.reset_for_test()
    family = ctx.family
    people = for i <- 1..2, do: Seed.user(family, "race#{i}")
    conversation = Seed.conversation(family, people)
    [a, b] = Enum.map(people, &enrol(Seed.device(&1)))
    start_group(ctx, a, [b], conversation)

    for device <- [a, b] do
      :delete
      |> HTTP.call("/api/v1/auth/devices/#{device.device_id}",
        token: device.token
      )
      |> expect!(204, "revoke")
    end

    devices =
      for i <- 1..racers, do: enrol(Seed.device(Enum.at(people, rem(i, 2))))

    commits = Enum.map(devices, &first_commit(&1, conversation))

    {responses, in_flight} =
      devices
      |> Enum.zip(commits)
      |> Enum.map(fn {device, commit} ->
        fn -> send_commit(device, conversation, commit) end
      end)
      |> race_measured()

    outcomes = Enum.zip([devices, commits, responses])
    winners = Enum.filter(outcomes, fn {_, _, r} -> r.status == 201 end)
    losers = outcomes -- winners

    server_is_winner =
      case winners do
        [{winner, _, _}] ->
          server_group(ctx, conversation).members == [
            Client.signature_key!(winner.mls)
          ]

        _ ->
          false
      end

    # Control: revoke the winner; one loser's commit, unchanged, is accepted.
    loser_valid_alone =
      case {winners, losers} do
        {[{winner, _, _}], [{loser, commit, _} | _]} ->
          :delete
          |> HTTP.call("/api/v1/auth/devices/#{winner.device_id}",
            token: winner.token
          )
          |> expect!(204, "revoke")

          MessageRateLimiter.reset_for_test()
          send_commit(loser, conversation, commit).status == 201

        _ ->
          false
      end

    %{
      winners: length(winners),
      losers_stale: Enum.all?(losers, fn {_, _, r} -> stale?(r) end),
      server_is_winner: server_is_winner,
      in_flight: in_flight,
      loser_valid_alone: loser_valid_alone
    }
  end

  # -- Timings -----------------------------------------------------------------

  def timings(ctx) do
    samples = 100
    alice = take_one(ctx)
    start_group(ctx, alice)

    # The server cannot read an application message, so one real message
    # sent by many devices stands for many messages.
    a_message = message(alice, ctx.conversation)

    appends =
      for _ <- 1..samples do
        response =
          send_entry(take_one(ctx), ctx.conversation, "application", a_message)

        expect!(response, 201, "timed append")
        response.microseconds
      end

    # An accepted commit: the OpenMLS check, then the row and the new state.
    # One device sends them all: the send limit is reset between them.
    commits =
      for _ <- 1..samples do
        MessageRateLimiter.reset_for_test()
        commit = group_commit(ctx.conversation, alice)
        response = send_commit(alice, ctx.conversation, commit)
        expect!(response, 201, "timed commit")
        accepted(ctx.conversation, alice, commit, [])
        response.microseconds
      end

    target = new_member(ctx, "timed")
    insert_key_packages(ctx, target.device_id, samples)

    claims =
      for _ <- 1..samples do
        response = claim(ctx, take_one(ctx), target)

        expect!(response, 200, "timed claim")
        response.microseconds
      end

    %{
      note:
        "Measured on this machine, one request at a time over HTTP on " <>
          "loopback, with debug logging to a file. For context only.",
      accepted_append: summary(appends),
      accepted_commit: summary(commits),
      claim: summary(claims)
    }
  end

  defp summary(microseconds) do
    sorted = Enum.sort(microseconds)
    count = length(sorted)

    at = fn fraction ->
      Enum.at(sorted, min(count - 1, ceil(fraction * count) - 1))
    end

    %{
      samples: count,
      median_ms: Float.round(at.(0.5) / 1000, 2),
      p95_ms: Float.round(at.(0.95) / 1000, 2)
    }
  end

  # -- Recording the plain shape (run on main) ---------------------------------

  def record_plain_shape(ctx) do
    [alice, other] = take(ctx, 2)

    created =
      HTTP.call(:post, "#{@api}/conversations",
        token: alice.token,
        json: %{"participant_id" => other.user_id}
      )

    plain_id = created.json["conversation_id"]
    sent = send_plain(alice, plain_id, "hello in a plain conversation")

    read =
      HTTP.call(:get, "#{@api}/conversations/#{plain_id}/messages",
        token: alice.token
      )

    %{
      send_status: sent.status,
      read_status: read.status,
      plain_send_keys: key_paths(sent.json),
      plain_read_keys: key_paths(read.json)
    }
  end
end

defmodule Measure.Report do
  @moduledoc false

  @widths [3, 26, 34, 46, 40, 7]
  @headers ["#", "Claim", "What was measured", "Numbers", "Control", "Result"]

  def verdict(%{holds: true, control_detects: true}), do: "PASS"
  def verdict(_claim), do: "FAIL"

  def reason(%{holds: false, control_detects: false}),
    do: "the claim does not hold and the control did not detect"

  def reason(%{holds: false}), do: "the claim does not hold"

  def reason(%{control_detects: false}),
    do: "the control did not detect the broken state"

  def reason(_claim), do: nil

  def table(claims) do
    line = Enum.map_join(@widths, "+", &String.duplicate("-", &1 + 2))

    rows =
      for claim <- claims do
        row([
          Integer.to_string(claim.id),
          claim.claim,
          claim.measured,
          claim.numbers,
          claim.control,
          verdict(claim)
        ])
      end

    Enum.join(
      [line, row(@headers), line] ++ Enum.intersperse(rows, line) ++ [line],
      "\n"
    )
  end

  defp row(cells) do
    wrapped =
      cells
      |> Enum.zip(@widths)
      |> Enum.map(fn {cell, width} -> wrap(cell, width) end)

    height = wrapped |> Enum.map(&length/1) |> Enum.max()

    Enum.map_join(0..(height - 1), "\n", fn index ->
      wrapped
      |> Enum.zip(@widths)
      |> Enum.map_join("|", fn {lines, width} ->
        " " <> String.pad_trailing(Enum.at(lines, index, ""), width) <> " "
      end)
    end)
  end

  defp wrap(text, width) do
    text
    |> String.split(" ", trim: true)
    |> Enum.flat_map(&chunk(&1, width))
    |> Enum.reduce([], fn
      word, [] ->
        [word]

      word, [current | rest] ->
        if String.length(current) + 1 + String.length(word) <= width do
          [current <> " " <> word | rest]
        else
          [word, current | rest]
        end
    end)
    |> Enum.reverse()
  end

  defp chunk(word, width) do
    if String.length(word) <= width do
      [word]
    else
      word
      |> String.graphemes()
      |> Enum.chunk_every(width)
      |> Enum.map(&Enum.join/1)
    end
  end
end

defmodule Measure.Main do
  @moduledoc false

  alias Measure.{Boot, Claims, DB, HTTP, Report, Seed}

  @pool 80

  def run(argv) do
    started = System.monotonic_time(:millisecond)
    boot = Boot.start()

    outcome =
      try do
        boot = Boot.start_application(boot)
        result = measure(boot)
        Boot.stop(boot)
        result
      rescue
        error ->
          stopped(error, __STACKTRACE__)
          Boot.stop(boot)
          :crashed
      catch
        kind, _reason ->
          stopped(kind, __STACKTRACE__)
          Boot.stop(boot)
          :crashed
      end

    seconds =
      Float.round((System.monotonic_time(:millisecond) - started) / 1000, 1)

    case outcome do
      :crashed ->
        IO.puts(
          "NOT COMPLETED: the run stopped before all claims were measured."
        )

        System.halt(3)

      {:recorded, shape} ->
        IO.puts(Jason.encode!(shape, pretty: true))
        System.halt(0)

      {:measured, report} ->
        finish(report, seconds, argv)
    end
  end

  defp measure(boot) do
    HTTP.start(boot.base_url)
    record? = System.get_env("MEASURE_RECORD_PLAIN_SHAPE") == "1"

    step("Seeding #{@pool} people with one signed-in device each")
    family = Seed.family("measure family")
    other_family = Seed.family("other family")
    users = for index <- 1..@pool, do: Seed.user(family, "member#{index}")
    devices = Enum.map(users, &Seed.device/1)

    # Recording runs on main, which has no MLS routes.
    unless record? do
      Enum.each(devices, &Claims.enrol/1)
    end

    {:ok, pool} = Agent.start_link(fn -> {devices, 0} end)
    admin = DB.connect(boot)
    writers = Claims.env_integer("MEASURE_DB_WRITERS", 8)

    ctx = %{
      boot: boot,
      # Put into the application messages, encrypted (claim 5).
      marker:
        "famichat measure marker " <>
          Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      family: family,
      other_family: other_family,
      pool: pool,
      admin: admin,
      connections: for(_ <- 1..writers, do: DB.connect(boot)),
      conversation: Seed.conversation(family, users),
      other_conversation: Seed.conversation(family, users),
      raced_conversations: []
    }

    if record? do
      {:recorded, Claims.record_plain_shape(ctx)}
    else
      {:measured, claims(ctx)}
    end
  end

  defp claims(ctx) do
    step("1. One commit per epoch")
    one = Claims.one_commit_per_epoch(ctx)

    raced =
      DB.query!(
        ctx.admin,
        "SELECT id FROM conversations WHERE security_epoch = 2 AND id <> $1",
        [DB.uuid(ctx.conversation)]
      ).rows
      |> Enum.map(fn [id] -> Ecto.UUID.load!(id) end)

    ctx = %{ctx | raced_conversations: raced}

    step("2. Old epoch rejected")
    two = Claims.old_epoch_rejected(ctx)
    step("3. Removed device")
    three = Claims.removal_closes_the_conversation(ctx)
    step("4. Plain text")
    four = Claims.plain_text(ctx)
    step("6. KeyPackage given once")
    six = Claims.key_package_given_once(ctx)
    step("7. Repeated send")
    seven = Claims.repeated_send(ctx)
    step("8 and 9. Stable device id, sign-out")
    [eight, nine] = Claims.sign_in_claims(ctx)
    step("10. Header check")
    ten = Claims.header_check(ctx)
    step("11. Fixed MLS identity")
    eleven = Claims.fixed_identity(ctx)
    step("12. Welcome delivery")
    twelve = Claims.welcome_delivery(ctx)
    step("13. Members only")
    thirteen = Claims.members_only(ctx)
    step("14. Refresh token reuse")
    fourteen = Claims.refresh_reuse(ctx)
    step("15. OpenMLS check")
    fifteen = Claims.openmls_check(ctx)
    step("16. The server's group is the clients' group")
    sixteen = Claims.server_group_follows(ctx)
    step("17. Roster version follows the roster")
    seventeen = Claims.roster_version_follows(ctx)
    step("18. Roster answer is consistent")
    eighteen = Claims.roster_answer_consistent(ctx)
    step("19. Orphaned group starts again")
    nineteen = Claims.orphaned_group_restart(ctx)
    step("20. Orphaned group restart race")
    twenty = Claims.orphaned_restart_race(ctx)
    step("Timings")
    timings = Claims.timings(ctx)
    # Last: it searches everything the run stored and logged, and its control
    # then puts the marker into the database in plain text.
    step("5. No readable text")
    five = Claims.no_readable_text(ctx)

    %{
      claims: [
        one,
        two,
        three,
        four,
        five,
        six,
        seven,
        eight,
        nine,
        ten,
        eleven,
        twelve,
        thirteen,
        fourteen,
        fifteen,
        sixteen,
        seventeen,
        eighteen,
        nineteen,
        twenty
      ],
      timings: timings,
      trigger_enabled_at_end: DB.trigger_enabled?(ctx.admin),
      environment: environment(ctx)
    }
  end

  defp environment(ctx) do
    %{
      mix_env: Mix.env(),
      elixir: System.version(),
      otp: System.otp_release(),
      postgres: DB.one!(ctx.admin, "SHOW server_version"),
      schedulers: System.schedulers_online(),
      commit: commit(),
      scratch_database: ctx.boot.database,
      endpoint: "#{ctx.boot.bind}:#{ctx.boot.port}",
      repo_pool: "DBConnection.ConnectionPool, not the sandbox",
      code_reloader: ctx.boot.code_reloader,
      date:
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> DateTime.to_iso8601()
    }
  end

  # The web container mounts only backend/, so git finds no repository
  # there. MEASURE_COMMIT gives the commit in that case.
  defp commit do
    case System.get_env("MEASURE_COMMIT") do
      value when value in [nil, ""] -> commit_from_git()
      value -> String.slice(value, 0, 12)
    end
  end

  defp commit_from_git do
    case System.cmd("git", ["rev-parse", "--short", "HEAD"],
           stderr_to_stdout: true
         ) do
      {hash, 0} -> String.trim(hash)
      _ -> "unknown (no git repository here; set MEASURE_COMMIT)"
    end
  rescue
    _ -> "unknown (no git here; set MEASURE_COMMIT)"
  end

  defp finish(report, seconds, argv) do
    claims = report.claims
    passed = Enum.count(claims, &(Report.verdict(&1) == "PASS"))
    failed = length(claims) - passed
    environment = report.environment
    timings = report.timings

    IO.puts("""
    Server track measurements
    #{environment.date}  commit #{environment.commit}  MIX_ENV=#{environment.mix_env}  \
    Elixir #{environment.elixir} / OTP #{environment.otp}  PostgreSQL #{environment.postgres}  \
    #{environment.schedulers} schedulers
    Scratch database #{environment.scratch_database} (dropped at the end), \
    endpoint #{environment.endpoint}, repo pool: #{environment.repo_pool}
    Layers: "HTTP" is a request to the running endpoint. "DB" is a statement \
    on a PostgreSQL connection of the harness.
    A row is PASS only when the claim holds and its control detected the broken state.
    """)

    IO.puts(Report.table(claims))

    for claim <- claims, reason = Report.reason(claim) do
      IO.puts("FAIL #{claim.id}: #{reason}.")
    end

    IO.puts("""

    Timings (#{timings.note})
      accepted append (POST /conversations/:id/messages, 201): \
    median #{timings.accepted_append.median_ms} ms, p95 #{timings.accepted_append.p95_ms} ms, \
    n=#{timings.accepted_append.samples}
      accepted commit (OpenMLS check, row, new group state; 201): \
    median #{timings.accepted_commit.median_ms} ms, p95 #{timings.accepted_commit.p95_ms} ms, \
    n=#{timings.accepted_commit.samples}
      KeyPackage claim (POST /conversations/:id/key_packages/claim, 200): \
    median #{timings.claim.median_ms} ms, p95 #{timings.claim.p95_ms} ms, \
    n=#{timings.claim.samples}

    Trigger messages_accept_log_entry enabled at the end: #{report.trigger_enabled_at_end}
    Not measured:
    #{Enum.map_join(not_measured(), "\n", &("  - " <> &1))}
    Summary: #{passed} of #{length(claims)} claims PASS, #{failed} FAIL, run time #{seconds} s.
    """)

    json = %{
      environment: environment,
      run_seconds: seconds,
      claims:
        for claim <- claims do
          %{
            id: claim.id,
            claim: claim.claim,
            measured: claim.measured,
            numbers: claim.numbers,
            control: claim.control,
            claim_holds: claim.holds,
            control_detects: claim.control_detects,
            result: Report.verdict(claim),
            data: claim.data
          }
        end,
      timings: timings,
      trigger_enabled_at_end: report.trigger_enabled_at_end,
      not_measured: not_measured(),
      summary: %{claims: length(claims), pass: passed, fail: failed}
    }

    case argv do
      [path | _] ->
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, Jason.encode!(json, pretty: true))
        IO.puts("JSON written to #{path}")

      [] ->
        IO.puts("No output path given: JSON not written.")
    end

    System.halt(
      if failed == 0 and report.trigger_enabled_at_end, do: 0, else: 1
    )
  end

  # The value of a failed match can hold a token or message bytes: it is not
  # printed.
  defp stopped(error, stacktrace) do
    message =
      case error do
        %MatchError{} -> "a value did not match (the value is not printed)"
        %{__exception__: true} -> Exception.message(error)
        kind -> "#{kind}"
      end

    IO.puts(
      :stderr,
      "The run stopped: #{message}\n" <> Exception.format_stacktrace(stacktrace)
    )
  end

  defp not_measured do
    [
      "Stable device id through the passkey routes (register, assert): they " <>
        "need a WebAuthn authenticator. Only the one-time-code route is " <>
        "driven. The controller test covers the passkey routes.",
      "Claim 6 has no control that makes the server itself give a " <>
        "KeyPackage twice: that needs a code change. Its control checks " <>
        "the detector, on a real race of harness SQL and on a recorded result.",
      "The two MACs at the end of a commit (confirmation tag and " <>
        "membership tag, 64 bytes) and what a commit encrypts for the " <>
        "members: they need the group's secrets, which the server does not " <>
        "have. Claim 15 changes every other byte. The Rust tests of " <>
        "infra/mls_validator show that these 64 bytes are the only unchecked ones.",
      "The content of an application message: the server cannot read it. " <>
        "Claims that time or repeat messages send one real message many times."
    ]
  end

  defp step(text), do: IO.puts(:stderr, "[measure] " <> text)
end

Measure.Main.run(System.argv())
