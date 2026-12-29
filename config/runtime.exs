import Config

config :local_ledger,
  classifier_url: System.get_env("CLASSIFIER_URL", "http://localhost:8001"),
  ledger_bin: System.get_env("LEDGER_BIN", "ledger")
