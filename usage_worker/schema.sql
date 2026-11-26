CREATE TABLE IF NOT EXISTS counters (
  name  TEXT PRIMARY KEY,
  count INTEGER NOT NULL DEFAULT 0
);
INSERT OR IGNORE INTO counters (name, count) VALUES ('ask', 0);
