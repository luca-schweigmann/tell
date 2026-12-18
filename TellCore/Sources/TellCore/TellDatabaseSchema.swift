// Generiert von contract/tools/embed-schema.sh aus contract/schema.sql und contract/schema-protected.sql.
// Nicht von Hand ändern: Schema im contract/ ändern und das Skript ausführen.
enum TellDatabaseSchema {
    static let standard = #"""
-- tell.db (D-017 · S4): ein Datenmodell für alle sync-fähigen Daten (Profil `Standard`).
-- Gemeinsamer Vertrag für TellCore (Swift) und tell-core-rs (Rust). Wörtlich eingebettet in
-- TellCore/Sources/TellCore/TellDatabase.swift (Test vergleicht Byte für Byte).
-- Lokal-Profile (Firma, Kunde) liegen nie hier, sondern in tell-protected.db (schema-protected.sql).
-- Audio/Video bleiben Dateien (Content-Hash in items.meta); Markdown ist nur 1-Weg-Export.
-- Verbindungs-Pragmas (nicht persistent, je Verbindung): journal_mode=WAL, foreign_keys=ON, busy_timeout=5000.

PRAGMA application_id = 1413827660; -- 0x54454C4C 'TELL'
PRAGMA user_version = 1;

CREATE TABLE IF NOT EXISTS items (
    seq          INTEGER PRIMARY KEY,
    id           TEXT    NOT NULL UNIQUE,
    kind         TEXT    NOT NULL CHECK (kind IN ('dictation', 'meeting', 'note', 'clip', 'document')),
    created      REAL    NOT NULL,
    updated      REAL    NOT NULL,
    privacy      TEXT    NOT NULL DEFAULT 'standard' CHECK (privacy = 'standard'),
    profile      TEXT    CHECK (profile IS NULL OR profile NOT IN ('point', 'kunde')),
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

CREATE TABLE IF NOT EXISTS glossary (
    id      TEXT PRIMARY KEY,
    kind    TEXT NOT NULL CHECK (kind IN ('term', 'alias')),
    term    TEXT NOT NULL,
    fixed   TEXT,
    updated REAL NOT NULL
);

CREATE TABLE IF NOT EXISTS snippets (
    id      TEXT PRIMARY KEY,
    trigger TEXT NOT NULL,
    text    TEXT NOT NULL,
    updated REAL NOT NULL
);

-- Transaktionale Outbox: jede Änderung schreibt in DERSELBEN Transaktion eine Zeile (Trigger unten).
-- Eingespielte Fremd-Änderungen (sync_state.applying = 1) erzeugen keine Echo-Zeilen.
CREATE TABLE IF NOT EXISTS changes (
    seq       INTEGER PRIMARY KEY AUTOINCREMENT,
    entity    TEXT    NOT NULL CHECK (entity IN ('item', 'note', 'glossary', 'snippet')),
    entity_id TEXT    NOT NULL,
    op        TEXT    NOT NULL CHECK (op IN ('upsert', 'delete')),
    at        REAL    NOT NULL DEFAULT ((julianday('now') - 2440587.5) * 86400.0)
);

CREATE TABLE IF NOT EXISTS sync_state (
    key   TEXT PRIMARY KEY,
    value TEXT
);
INSERT OR IGNORE INTO sync_state (key, value) VALUES ('applying', '0');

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

-- Outbox-Trigger
CREATE TRIGGER IF NOT EXISTS items_out_ai AFTER INSERT ON items
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('item', new.id, 'upsert');
END;
CREATE TRIGGER IF NOT EXISTS items_out_au AFTER UPDATE ON items
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('item', new.id, 'upsert');
END;
CREATE TRIGGER IF NOT EXISTS items_out_ad AFTER DELETE ON items
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('item', old.id, 'delete');
END;
CREATE TRIGGER IF NOT EXISTS notes_out_ai AFTER INSERT ON item_notes
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('note', new.id, 'upsert');
END;
CREATE TRIGGER IF NOT EXISTS notes_out_au AFTER UPDATE ON item_notes
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('note', new.id, 'upsert');
END;
CREATE TRIGGER IF NOT EXISTS notes_out_ad AFTER DELETE ON item_notes
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('note', old.id, 'delete');
END;
CREATE TRIGGER IF NOT EXISTS glossary_out_ai AFTER INSERT ON glossary
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('glossary', new.id, 'upsert');
END;
CREATE TRIGGER IF NOT EXISTS glossary_out_au AFTER UPDATE ON glossary
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('glossary', new.id, 'upsert');
END;
CREATE TRIGGER IF NOT EXISTS glossary_out_ad AFTER DELETE ON glossary
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('glossary', old.id, 'delete');
END;
CREATE TRIGGER IF NOT EXISTS snippets_out_ai AFTER INSERT ON snippets
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('snippet', new.id, 'upsert');
END;
CREATE TRIGGER IF NOT EXISTS snippets_out_au AFTER UPDATE ON snippets
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('snippet', new.id, 'upsert');
END;
CREATE TRIGGER IF NOT EXISTS snippets_out_ad AFTER DELETE ON snippets
WHEN (SELECT value FROM sync_state WHERE key = 'applying') = '0' BEGIN
    INSERT INTO changes (entity, entity_id, op) VALUES ('snippet', old.id, 'delete');
END;
"""#

    static let protected = #"""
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
"""#

    /// Zusätzliche Indizes, die beim Öffnen (neu und für bestehende Datenbanken) idempotent angelegt werden.
    /// `standard` und `protected` bleiben wörtlich identisch zu `contract/schema*.sql`.
    static let extraIndexes = "CREATE INDEX IF NOT EXISTS item_notes_item ON item_notes (item_id);"
}
