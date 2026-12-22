[
  import_deps: [:ecto, :ecto_sql, :phoenix],
  subdirectories: ["priv/*/migrations"],
  plugins: [Phoenix.LiveView.HTMLFormatter],
  inputs: [
    "*.{heex,ex,exs}",
    "{config,lib,test}/**/*.{heex,ex,exs}",
    ".plumbline.exs",
    "scripts/plumbline*.exs",
    "priv/runtime.exs",
    "docs/site/*.exs",
    "priv/*/seeds.exs"
  ]
]
