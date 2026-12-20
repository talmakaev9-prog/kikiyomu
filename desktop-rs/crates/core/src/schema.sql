CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS books(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    hash TEXT NOT NULL UNIQUE,
    title TEXT NOT NULL,
    author TEXT,
    language TEXT,
    format TEXT NOT NULL,
    kind TEXT NOT NULL DEFAULT 'ebook',
    path TEXT NOT NULL,
    cover TEXT,
    series TEXT,
    series_index REAL,
    description TEXT,
    added_at INTEGER,
    opened_at INTEGER,
    finished INTEGER DEFAULT 0,
    size INTEGER,
    source_id INTEGER,
    voice_profile_id INTEGER,
    has_new_chapters INTEGER DEFAULT 0,
    word_count INTEGER,
    extra TEXT);
CREATE TABLE IF NOT EXISTS progress(
    book_id INTEGER PRIMARY KEY,
    locator TEXT,
    total REAL DEFAULT 0,
    updated_at INTEGER);
CREATE TABLE IF NOT EXISTS annotations(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    uid TEXT NOT NULL UNIQUE,
    book_id INTEGER NOT NULL,
    kind TEXT NOT NULL,
    locator TEXT NOT NULL,
    color TEXT,
    note TEXT,
    text TEXT,
    created_at INTEGER,
    updated_at INTEGER);
CREATE INDEX IF NOT EXISTS ann_book ON annotations(book_id);
CREATE TABLE IF NOT EXISTS audiobooks(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    book_id INTEGER UNIQUE,
    path TEXT NOT NULL,
    title TEXT,
    duration_ms INTEGER,
    chapters TEXT,
    generated INTEGER DEFAULT 0,
    timing_path TEXT,
    cover TEXT,
    updated_at INTEGER);
CREATE TABLE IF NOT EXISTS audio_progress(
    audiobook_id INTEGER PRIMARY KEY,
    chapter_index INTEGER,
    position_ms INTEGER,
    updated_at INTEGER);
CREATE TABLE IF NOT EXISTS voice_profiles(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    engine TEXT NOT NULL,
    voice TEXT NOT NULL,
    lang TEXT NOT NULL,
    speed REAL DEFAULT 1.0,
    sentence_ms INTEGER,
    paragraph_ms INTEGER,
    chapter_ms INTEGER);
CREATE TABLE IF NOT EXISTS tts_jobs(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    book_id INTEGER NOT NULL,
    status TEXT NOT NULL,
    mode TEXT NOT NULL DEFAULT 'full',
    title TEXT,
    profiles TEXT,
    total_chunks INTEGER DEFAULT 0,
    done_chunks INTEGER DEFAULT 0,
    failed_chunks INTEGER DEFAULT 0,
    audio_ms_done INTEGER DEFAULT 0,
    work_ms INTEGER DEFAULT 0,
    error TEXT,
    created_at INTEGER,
    updated_at INTEGER);
CREATE TABLE IF NOT EXISTS tts_chapters(
    job_id INTEGER NOT NULL,
    chapter_index INTEGER NOT NULL,
    title TEXT,
    status TEXT NOT NULL DEFAULT 'pending',
    frames INTEGER,
    duration_ms INTEGER,
    PRIMARY KEY(job_id, chapter_index));
CREATE TABLE IF NOT EXISTS tts_chunks(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id INTEGER NOT NULL,
    chapter_index INTEGER NOT NULL,
    seq INTEGER NOT NULL,
    kind TEXT NOT NULL DEFAULT 'text',
    text TEXT NOT NULL,
    lang TEXT,
    engine TEXT,
    voice TEXT,
    speed REAL,
    hash TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    error TEXT,
    attempts INTEGER DEFAULT 0,
    samples INTEGER,
    para_end INTEGER DEFAULT 0,
    locator TEXT,
    words TEXT);
CREATE INDEX IF NOT EXISTS chunk_job ON tts_chunks(job_id, status, chapter_index, seq);
CREATE TABLE IF NOT EXISTS web_sources(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    book_id INTEGER,
    site TEXT NOT NULL,
    url TEXT NOT NULL UNIQUE,
    remote_id TEXT,
    followed INTEGER DEFAULT 0,
    last_check INTEGER,
    last_remote_update TEXT,
    chapter_hash TEXT,
    chapter_count INTEGER DEFAULT 0,
    auto_audio INTEGER DEFAULT 0,
    include_notes INTEGER DEFAULT 0,
    status TEXT,
    meta TEXT);
CREATE TABLE IF NOT EXISTS download_jobs(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    kind TEXT NOT NULL,
    url TEXT NOT NULL,
    site TEXT,
    title TEXT,
    status TEXT NOT NULL,
    progress INTEGER DEFAULT 0,
    total INTEGER DEFAULT 0,
    message TEXT,
    error TEXT,
    book_id INTEGER,
    source_id INTEGER,
    options TEXT,
    created_at INTEGER,
    updated_at INTEGER);
CREATE TABLE IF NOT EXISTS dictionaries(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    lang TEXT NOT NULL,
    format TEXT NOT NULL,
    path TEXT,
    license TEXT,
    entries INTEGER DEFAULT 0,
    enabled INTEGER DEFAULT 1,
    created_at INTEGER);
CREATE TABLE IF NOT EXISTS dict_entries(
    dict_id INTEGER NOT NULL,
    term TEXT NOT NULL,
    reading TEXT,
    definition TEXT NOT NULL,
    fmt TEXT DEFAULT 'text');
CREATE INDEX IF NOT EXISTS de_term ON dict_entries(term);
CREATE INDEX IF NOT EXISTS de_reading ON dict_entries(reading);
CREATE TABLE IF NOT EXISTS dict_forms(
    dict_id INTEGER NOT NULL,
    form TEXT NOT NULL,
    lemma TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS df_form ON dict_forms(form);
CREATE TABLE IF NOT EXISTS vocab(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    term TEXT NOT NULL,
    reading TEXT,
    definition TEXT,
    sentence TEXT,
    book_id INTEGER,
    locator TEXT,
    lang TEXT,
    created_at INTEGER);
