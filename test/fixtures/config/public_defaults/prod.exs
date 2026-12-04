import Config

config :pleroma, :instance, registrations_open: false

# The same guard idiom as config/prod.exs: the secret file is read for the running node and
# skipped while the admin API's public defaults are built.
if File.exists?(Path.join(__DIR__, "prod.secret.exs")) and
     !Process.get(:public_default_config_read) do
  import_config "prod.secret.exs"
end
