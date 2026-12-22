import Config

# The same defaults are explicitly imported by applications composing Ixway.
# Dependencies do not load their own configuration automatically.
import_config "defaults.exs"

# Keep the writer and report tasks on the same path in dev and test. CI gives
# each job its own directory and cache lineage; local worktrees own their history.
if config_env() in [:dev, :test] do
  config :temper,
    history_path:
      Path.join(
        System.get_env("TEMPER_HISTORY_DIR", ".temper/local"),
        "history-{partition}.jsonl"
      )
end

if config_env() == :test do
  config :ex_unit, formatters: [ExUnit.CLIFormatter, Temper.Formatter]
end

import_config "#{config_env()}.exs"
