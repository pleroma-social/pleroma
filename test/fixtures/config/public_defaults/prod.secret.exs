import Config

# Sentinels only: nothing here is a real credential.
config :pleroma, :instance, name: "SENTINEL-INSTANCE-NAME"

config :pleroma, Pleroma.Emails.Mailer,
  password: "SENTINEL-MAILER-PASSWORD",
  api_key: "SENTINEL-MAILER-API-KEY"

config :pleroma, :sentinel_undescribed, token: "SENTINEL-UNDESCRIBED-TOKEN"
