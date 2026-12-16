# Set the issuance clock in this disposable test VM only. Verification,
# signing keys, deadlines and the subsequent server are unchanged.
:test = Mix.env()
"browser" = System.fetch_env!("POSTGRES_DB")
Application.put_env(:famichat, :test_access_age, 888, persistent: true)
Application.put_env(:phoenix, :serve_endpoints, true, persistent: true)
Mix.Task.run("app.start")
Process.sleep(:infinity)
