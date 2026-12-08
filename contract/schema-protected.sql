-- tell-protected.db (D-017 · S4): physisch getrennte, versiegelte Datei für Lokal-Profile (Firma, Kunde, frei benannte
-- Etiketten). Die Sync-Engine öffnet diese Datei NIE (TellDatabase verweigert das im Sync-Kontext, Test erzwingt es).
-- Keine Outbox, kein sync_state: nichts hieraus verlässt das Gerät. Datei 0600, aus Backups ausgeschlossen,
-- iOS: NSFileProtectionComplete. Wörtlich eingebettet in TellCore/Sources/TellCore/TellDatabase.swift.
-- Audio/Video bleiben Dateien (Content-Hash in items.meta); Markdown ist nur 1-Weg-Export.
-- Verbindungs-Pragmas (nicht persistent, je Verbindung): journal_mode=WAL, foreign_keys=ON, busy_timeout=5000.

PRAGMA application_id = 1413827664; -- 0x54454C50 'TELP'
PRAGMA user_version = 1;

CREATE TABLE IF NOT EXISTS items (
    seq          INTEGER PRIMARY KEY,
    id           TEXT    NOT NULL UNIQUE,
    kind         TEXT    NOT NULL CHECK (kind IN ('dictation', 'meeting', 'note', 'clip', 'document')),
    created      REAL    NOT NULL,
    updated      REAL    NOT NULL,
    privacy      TEXT    NOT NULL DEFAULT 'lokal' CHECK (privacy = 'lokal'),
    profile      TEXT    NOT NULL,
    title        TEXT    NOT NULL DEFAULT '',
    body         TEXT    NOT NULL DEFAULT '',
    meta         TEXT,
    version      TEXT,
    base_version TEXT
);
CREATE INDEX IF NOT EXISTS items_kind_updated ON items (kind, updated DESC);

CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5 (
    title, body, content = 'items', content_rowid = 'seq', tokenize = 'unicode61 remove_diacritics 2'
);

CREATE TABLE IF NOT EXISTS item_segments (
    item_id TEXT    NOT NULL REFERENCES items (id) ON DELETE CASCADE,
    idx     INTEGER NOT NULL,
    t_start REAL    NOT NULL,
    t_end   REAL    NOT NULL,
    speaker TEXT,
    text    TEXT    NOT NULL,
    PRIMARY KEY (item_id, idx)
);

CREATE TABLE IF NOT EXISTS item_notes (
    id           TEXT PRIMARY KEY,
    item_id      TEXT NOT NULL REFERENCES items (id) ON DELETE CASCADE,
    text         TEXT NOT NULL,
    updated      REAL NOT NULL,
    version      TEXT,
    base_version TEXT
);

-- Volltext synchron halten
CREATE TRIGGER IF NOT EXISTS items_fts_ai AFTER INSERT ON items BEGIN
    INSERT INTO items_fts (rowid, title, body) VALUES (new.seq, new.title, new.body);
END;
CREATE TRIGGER IF NOT EXISTS items_fts_ad AFTER DELETE ON items BEGIN
    INSERT INTO items_fts (items_fts, rowid, title, body) VALUES ('delete', old.seq, old.title, old.body);
END;
CREATE TRIGGER IF NOT EXISTS items_fts_au AFTER UPDATE OF title, body ON items BEGIN
    INSERT INTO items_fts (items_fts, rowid, title, body) VALUES ('delete', old.seq, old.title, old.body);
    INSERT INTO items_fts (rowid, title, body) VALUES (new.seq, new.title, new.body);
END;
