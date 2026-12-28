import Config

config :local_ledger,
  laya_base_url: System.get_env("LAYA_BASE_URL", "http://localhost:8000"),
  # "ledger" is the model scripts/train_laya.py makes. Use "typed-decisions"
  # for stock laya, which is much less accurate.
  laya_model: System.get_env("LAYA_MODEL", "ledger"),
  ledger_bin: System.get_env("LEDGER_BIN", "ledger")
