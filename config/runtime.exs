import Config

# Explicitly reusable by a composed release; one runtime policy for every build.
for {app, options} <-
      Config.Reader.read!(Application.app_dir(:ixway, "priv/runtime.exs"),
        env: config_env(),
        target: config_target()
      ) do
  config app, options
end
