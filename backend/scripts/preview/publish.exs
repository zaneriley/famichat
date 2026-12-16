# Run after building the assets inside the private preview's web container.
# Only the compact component IDs are exposed. The full record stays local.
unless Mix.env() in [:dev, :test],
  do: Mix.raise("Private previews require dev or test")

[label] = System.argv()

unless Regex.match?(~r/\A[A-Za-z0-9 .#_+-]{1,52}\z/, label),
  do: Mix.raise("Use a short public build label")

root = ".tmp/preview"
id = Base.encode32(:crypto.strong_rand_bytes(5))
dir = Path.join([root, "assets", id])
File.mkdir_p!(Path.dirname(dir))
File.mkdir!(dir)

hash = fn bytes -> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) end
js = File.read!("priv/static/js/app.js")
css = File.read!("priv/static/css/app.css")
core = File.read!("priv/static/js/core/famichat_mls_core_bg.wasm")
server = FamichatWeb.Preview.server_id()

build = %{
  id: id,
  label: label,
  server: server,
  js: binary_part(hash.(js), 0, 12),
  css: binary_part(hash.(css), 0, 12),
  core: binary_part(hash.(core), 0, 12)
}

script = [
  js,
  "\n;((build) => {\n",
  File.read!("scripts/preview/panel.js"),
  "\n})(",
  Jason.encode!(build),
  ");\n"
]

styles = [
  css,
  "\n:root{--preview-id:",
  id,
  "}\n",
  File.read!("scripts/preview/panel.css")
]

File.write!(Path.join(dir, "app.js"), script)
File.write!(Path.join(dir, "app.css"), styles)

files = Path.wildcard("priv/static/js/**/*") |> Enum.filter(&File.regular?/1)
digests = Map.new(files, fn file -> {file, hash.(File.read!(file))} end)

record = %{
  build: build,
  files: Map.put(digests, "priv/static/css/app.css", hash.(css)),
  published: %{js: hash.(script), css: hash.(styles)}
}

File.write!(Path.join(root, id <> ".json"), Jason.encode!(record))
temp = Path.join(root, id <> ".tmp")
File.write!(temp, Jason.encode!(build))
File.rename!(temp, Path.join(root, "current.json"))
IO.puts("Preview #{id} · #{label} · /#build=#{id}")
