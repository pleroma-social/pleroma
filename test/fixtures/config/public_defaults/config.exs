import Config

config :pleroma, :instance, name: "public name", limit: 5000
config :pleroma, Pleroma.Emails.Mailer, enabled: false, adapter: Swoosh.Adapters.SMTP

# Synthetic values for GRAFANA_HOST and GRAFANA_TOKEN.
config :pleroma, Pleroma.PromEx,
  metrics_server: [port: 4021, path: "/metrics"],
  grafana: [
    host: "https://grafana:fixture-password@grafana.example",
    auth_token: "SENTINEL-GRAFANA-TOKEN",
    folder_name: "BEAM"
  ]

import_config "prod.exs"
