# Run only from restart-app.sh, against the dedicated browser test database.
# WebKit requires real HTTPS for the secure session and static assets.
:test = Mix.env()
endpoint = FamichatWeb.Endpoint
port = String.to_integer(System.fetch_env!("PORT"))
dir = System.fetch_env!("BROWSER_TLS_DIR")

config =
  :famichat
  |> Application.fetch_env!(endpoint)
  |> Keyword.delete(:http)
  |> Keyword.put(:server, true)
  |> Keyword.put(:https,
    port: port,
    ip: {127, 0, 0, 1},
    keyfile: Path.join(dir, "local.key"),
    certfile: Path.join(dir, "local.crt")
  )
  |> Keyword.put(:url, host: "localhost", scheme: "https", port: port)

Application.put_env(:famichat, endpoint, config, persistent: true)
Mix.Task.run("app.start")
Process.sleep(:infinity)
