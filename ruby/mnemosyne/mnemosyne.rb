# frozen_string_literal: true

require 'monitor'
require 'sqlite3'
require 'stringio'
require 'fileutils'
require 'yaml'
require 'set'
require 'json'
require 'tiktoken_ruby'
require 'timeout'
require_relative '../config'
require_relative '../argonaut/argonaut'
require_relative '../instrumentarium/metaprogramming_utils'
using TokenExtensions

# Load sub-modules first — they reopen Mnemosyne to add inner classes
require_relative 'aegis'
require_relative 'hydra'
require_relative 'resonance'
require_relative 'notes'
require_relative 'companion'
require_relative 'metempsychosis_router'
require_relative 'task_ledger'
require_relative 'seal_ledger'
require_relative 'aethernaut_manifest'
require_relative 'chronicle'
require_relative 'fragments'
require_relative 'vectors'
require_relative 'corpus'
require_relative 'import'
require_relative 'ouroboros'
require_relative 'flash_aegis'
require_relative 'red_thread'
require_relative 'atlas'
require_relative 'skills'

class Mnemosyne
  # The migration cascade below stamps `meta.db_version` up to 23; keep the
  # constant in agreement so "is the schema current?" checks stay truthful.
  DB_VERSION = 23

  # Single shared SQLite connection, reentrantly guarded. Concurrent Magnum Opus
  # task runners each drive their own engine thread; the connection is shared, so
  # every statement (and every transaction, which nests statements) must lock the
  # same monitor. Network/oracle time happens *outside* this lock — only the fast
  # db I/O is serialized, so parallel tasks still overlap their oracle turns.
  DB_LOCK = Monitor.new

  # Cross-process contention budget. A sibling AetherOracle process (another
  # shell in the same context, the daemon, a task runner) may hold the write
  # lock briefly; wait, then retry with backoff before declaring the database
  # unwritable. Budget: 5s hold-off + ~13s of retries.
  BUSY_TIMEOUT_MS = 5000
  BUSY_RETRIES    = 12
  BUSY_BACKOFF    = 0.05

  # Hard wall-clock backstop for memory I/O. The busy_timeout + retry ladder
  # bounds *lock contention* (SQLITE_BUSY), but a stuck sibling can still pin the
  # connection for the whole ladder — and WAL recovery on a multi-GB journal, a
  # lost Monitor, or a wedged backoff sleep would stall indefinitely. This Timeout
  # caps a single statement/transaction so an inscription can never hang a context.
  MEMORY_IO_TIMEOUT = 30.0            # one guarded statement
  MEMORY_TRANSACTION_TIMEOUT = 300.0  # one transaction (sound!/rebuild are bulk)
  STOP_WORDS = Set.new %w[
    the a an and of in to with on for is are am be was were it this that
    at by from as if or but so not into out about then
  ]

  PRIORITY_HIGH = 3
  PRIORITY_MEDIUM = 2
  PRIORITY_LOW = 1

  DEFAULT_TRUNCATION_THRESHOLDS = {
    PRIORITY_HIGH   => { request: 2000, result: 4000 },
    PRIORITY_MEDIUM => { request: 1000, result: 1000 },
    PRIORITY_LOW    => { request: 500, result: 0 }
  }.freeze

  DEFAULT_ACTIVE_MEMORY_WINDOW = 5
  DEFAULT_PRIORITY_DECAY_RATE = 1.0

  # -- Recency decay — the one law both memory and interface obey -----------------
  # Presence is an exponential function of distance from the live edge:
  #   presence = RECENCY_DECAY_BASE * e^(-distance / rate)
  # `Chronicle.format_history_tool_calls` already applies this same law
  # (base_priority = exp(-index/1.0) * 3) to progressively truncate token
  # history. `compaction_level` maps that *same* presence onto four interface
  # tiers, so the visible timeline decays with the identical arithmetic as the
  # hidden context — correspondence, not duplication. Memory measures distance
  # in *turns* (rate 1.0); an interface measuring *flow entries* may pass a
  # gentler rate, but the law itself is shared.
  RECENCY_DECAY_BASE = 3.0
  RECENCY_DECAY_RATE = 1.0

  COMPACTION_LEVELS = %i[expanded medium compact micro].freeze
  # Presence thresholds separating the four tiers:
  #   expanded  ≥ [0],  medium ≥ [1],  compact ≥ [2],  else micro.
  COMPACTION_THRESHOLDS = [1.8, 0.6, 0.18].freeze

  DEFAULT_TOKEN_LIMITS = {
    active_memory:       8000,
    step_context:        4000,
    tool_call_expansion: 2000
  }.freeze

  OPERATIONAL_MODES = {
    standard:    {
      active_memory_window:  5,
      priority_decay_rate:   1.0,
      truncation_thresholds: DEFAULT_TRUNCATION_THRESHOLDS,
      token_limits:          DEFAULT_TOKEN_LIMITS
    },
    magnum_opus: {
      active_memory_window:  3,
      priority_decay_rate:   2.0,
      truncation_thresholds: {
        PRIORITY_HIGH   => { request: 1500, result: 3000 },
        PRIORITY_MEDIUM => { request: 800, result: 800 },
        PRIORITY_LOW    => { request: 300, result: 0 }
      },
      token_limits:          {
        active_memory:       6000,
        step_context:        3000,
        tool_call_expansion: 1500
      }
    },
    analysis:    {
      active_memory_window:  8,
      priority_decay_rate:   0.5,
      truncation_thresholds: {
        PRIORITY_HIGH   => { request: 3000, result: 6000 },
        PRIORITY_MEDIUM => { request: 1500, result: 2000 },
        PRIORITY_LOW    => { request: 800, result: 500 }
      },
      token_limits:          {
        active_memory:       12_000,
        step_context:        6000,
        tool_call_expansion: 3000
      }
    }
  }.freeze

  @current_mode = :standard
  @aegis = { tags: [], summary: '', temperature: 1.0, working_dir: nil, thinking: nil }
  @current_session_id = nil

  class << self
    attr_accessor :aegis, :current_session_id

    MAX_NOTE_CONTENT_LENGTH = 500

    # -- Core infrastructure methods --

    def truncate_note_content(content, max_length: MAX_NOTE_CONTENT_LENGTH)
      return content if content.to_s.length <= max_length

      if content.include? '```'
        content.gsub(/```(\w*)\n.*?\n```/m) do |match|
          lang = ::Regexp.last_match 1
          inner_content = match[(lang.length + 4)..-4]
          if inner_content.length > max_length / 2
            "```#{lang}\n#{inner_content[0...(max_length / 2)]}...\n```"
          else
            match
          end
        end
      else
        "#{content[0...max_length]}..."
      end
    end

    # The one decay law, exposed generically: presence as a function of distance
    # from the live edge. `rate` is the half-life scale (memory uses turns; an
    # interface may use flow entries). Never negative: the live edge is the floor.
    def recency_presence(distance, rate: RECENCY_DECAY_RATE, base: RECENCY_DECAY_BASE)
      base * Math.exp(-[distance.to_f, 0.0].max / rate)
    end

    # Map a distance from the live edge onto one of the four interface tiers.
    # Universal across instrumenta: the present is always `:expanded`, deep
    # history collapses to `:micro`. Tunable via COMPACTION_THRESHOLDS.
    def compaction_level(distance, rate: RECENCY_DECAY_RATE)
      presence = recency_presence(distance, rate: rate)
      return COMPACTION_LEVELS[0] if presence >= COMPACTION_THRESHOLDS[0]
      return COMPACTION_LEVELS[1] if presence >= COMPACTION_THRESHOLDS[1]
      return COMPACTION_LEVELS[2] if presence >= COMPACTION_THRESHOLDS[2]

      COMPACTION_LEVELS[3]
    end

    def db_path
      CONFIG.memory_db_path
    end

    def db
      @db ||= begin
        FileUtils.mkdir_p File.dirname(db_path)
        db = SQLite3::Database.new db_path
        db.results_as_hash = true
        # Concurrent AetherOracle workers share this db; wait politely instead
        # of dying on SQLITE_BUSY when a sibling instance writes at the same
        # moment (sync markers, delta fragments, notes).
        db.busy_timeout = BUSY_TIMEOUT_MS
        configure_concurrency db
        migrate_guarded db
        restore_aegis db
        guard_sqlite_connection(db)
      end
    end

    # Cross-process coherence floor. WAL lets sibling reader processes
    # (recall, atlas_map, veil) see the last committed snapshot while another
    # process writes, instead of queueing behind the rollback journal. The
    # setting is persistent in the database file, so a single successful
    # conversion serves every future process; when a sibling happens to hold
    # the file, we shrug and keep working in whatever mode is active.
    def configure_concurrency(db)
      mode = db.get_first_value('PRAGMA journal_mode=WAL').to_s.downcase
      # synchronous=NORMAL is the crash-safe sweet spot under WAL: a commit is
      # durable against process death, only an OS crash may lose the tail.
      if mode == 'wal'
        db.execute('PRAGMA synchronous=NORMAL')
        # Auto-checkpoint DISABLED (0). With wal_autocheckpoint=N>0, once the WAL
        # exceeds N pages EVERY commit fires a synchronous PASSIVE checkpoint that
        # re-copies the (possibly multi-GB) WAL while holding the write lock -- so
        # a pinned read-mark (an orphaned/stuck sibling session) turns every other
        # session's `remember`/BEGIN IMMEDIATE into a busy_timeout queue and the
        # turn appears to hang. We checkpoint explicitly instead, non-blocking
        # PASSIVE, at safe points (reset_connection!, corpus.sound! end).
        db.execute('PRAGMA wal_autocheckpoint=0')
      end
      mode
    rescue SQLite3::Exception
      nil
    end

    # Mutations were historically fire-and-forget against a shared file. A
    # sibling process writing at the same instant now costs a retry instead of
    # a dead tool call: SQLITE_BUSY is transient by definition -- nothing was
    # written, so replaying the statement (or the whole block) is safe.
    def with_busy_retry(attempts: BUSY_RETRIES, base: BUSY_BACKOFF)
      tries = 0
      begin
        yield
      rescue SQLite3::BusyException
        tries += 1
        raise if tries >= attempts
        sleep([base * (2**(tries - 1)), 1.0].min)
        retry
      end
    end

    # Wall-clock backstop for the shared connection's I/O. busy_timeout bounds
    # lock contention at the native layer and the retry ladder bounds it at the
    # Ruby layer, but neither can see a lost Monitor, a stuck backoff sleep, or
    # WAL recovery re-reading a multi-GB journal. Timeout.timeout caps the whole
    # path: Ruby-level waits (monitor, sleeps) are interrupted immediately, and a
    # native sqlite3_step still returns inside busy_timeout so the deferred raise
    # lands at the next safe point — never mid-statement, so the connection is
    # never left half-written.
    def with_memory_io_timeout(budget = MEMORY_IO_TIMEOUT, &blk)
      Timeout.timeout(budget, &blk)
    end

    # Wrap the shared connection's statement methods in DB_LOCK so concurrent
    # task threads never interleave SQLite I/O on the single connection. Uses a
    # Monitor (reentrant) -- a `transaction` block nests `execute` calls and must
    # re-acquire the same lock without deadlocking.
    def guard_sqlite_connection(db)
      lock = DB_LOCK
      %i[execute execute_batch get_first_row get_first_value last_insert_row_id changes].each do |meth|
        next unless db.respond_to?(meth)

        unguarded = :"__mnemosyne_unguarded_#{meth}"
        db.singleton_class.send(:alias_method, unguarded, meth)
        db.singleton_class.send(:define_method, meth) do |*args, &blk|
          Mnemosyne.with_memory_io_timeout do
            lock.synchronize { Mnemosyne.with_busy_retry { send(unguarded, *args, &blk) } }
          end
        end
      end

      # Transactions default to IMMEDIATE. A deferred BEGIN that reads before it
      # writes takes SHARED first and must upgrade; when a sibling process holds
      # RESERVED the upgrade fails instantly with SQLITE_BUSY and busy_timeout is
      # *not* consulted. BEGIN IMMEDIATE takes the write lock up front, where the
      # busy handler does apply -- parallel contexts queue instead of dying.
      # Callers that pass an explicit mode keep it.
      unguarded_tx = :__mnemosyne_unguarded_transaction
      if db.respond_to?(:transaction)
        db.singleton_class.send(:alias_method, unguarded_tx, :transaction)
        db.singleton_class.send(:define_method, :transaction) do |mode = :immediate, &blk|
          Mnemosyne.with_memory_io_timeout(MEMORY_TRANSACTION_TIMEOUT) do
            lock.synchronize { Mnemosyne.with_busy_retry { send(unguarded_tx, mode, &blk) } }
          end
        end
      end
      db
    end

    # Schema work runs in an IMMEDIATE transaction so two processes booting into
    # the same context cannot interleave the DDL cascade (symptoms: "duplicate
    # column name" on ALTER TABLE, or a half-applied db_version).
    def migrate_guarded(db)
      db.transaction(:immediate) { migrate db }
    end

    # Re-open the memory db at the (possibly changed) CONFIG.memory_db_path and
    # clear the in-memory Aegis orientation. The daemon calls this on
    # `activate_context` so a context switch moves persisted memory to the new
    # project's `.aether/mnemosyne.db` without restarting the process.
    def reset_connection!
      begin
        checkpoint!(:passive)
        @db&.close
      rescue StandardError
        nil
      end
      @db = nil
      self.aegis = { tags: [], summary: '', temperature: 1.0, working_dir: nil, thinking: nil }
      true
    end

    # Force a WAL checkpoint. PASSIVE copies frames but never resets the -wal
    # file, so it cannot bound WAL growth on its own — the -wal keeps growing for
    # every commit even after a "complete" PASSIVE checkpoint (observed: a 289 MB
    # journal). TRUNCATE is the mode that actually resets the -wal to zero once
    # frames are copied; with a pinned sibling reader it copies what it can and
    # returns busy=1 after busy_timeout — bounded, never a hang — so it is safe
    # for periodic maintenance.
    def checkpoint!(mode = :passive)
      db = @db
      return nil unless db
      if mode == :truncate
        # TRUNCATE is the only mode that resets the -wal file, but it blocks up
        # to busy_timeout when a sibling connection pins a read-mark — the exact
        # end-of-turn freeze that orphaned `ae` sessions caused (a pinned
        # read-mark stalled every turn for the full busy_timeout). Run it on a
        # short-lived private connection with a tiny busy_timeout: a pinned
        # read-mark costs ~250 ms (never a stalled turn), and it never contends
        # on the shared DB_LOCK monitor.
        ck = SQLite3::Database.new(db_path)
        begin
          ck.busy_timeout = 250
          ck.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        ensure
          ck.close
        end
      else
        db.execute("PRAGMA wal_checkpoint(#{mode})")
      end
    rescue StandardError
      nil
    end

    # Throttle for end-of-turn WAL checkpoints (seconds). With
    # wal_autocheckpoint=0 the WAL only shrinks when someone asks. A PASSIVE
    # checkpoint copies frames but leaves the -wal file at full size, so a
    # long-lived daemon that only ever chats grows the -wal without bound and
    # re-introduces the very commit stalls we disabled. This runs a TRUNCATE
    # checkpoint at most every CHECKPOINT_EVERY seconds: in the healthy case (no
    # pinned reader) it is instantaneous and resets the -wal; when a stale
    # sibling holds a read-mark it copies what it can and returns busy after
    # busy_timeout — bounded, never a hang.
    CHECKPOINT_EVERY = 30.0

    def checkpoint_if_due!
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if now - Thread.current[:mnemosyne_last_checkpoint].to_f < CHECKPOINT_EVERY
      Thread.current[:mnemosyne_last_checkpoint] = now
      checkpoint!(:truncate)
    end

    def migrate(db)
      db.execute <<~SQL
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
      SQL

      db_version = db.execute("SELECT value FROM meta WHERE key = 'db_version'").first&.[]('value').to_i

      if 1 > db_version
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS entries (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            prompt TEXT,
            answer TEXT,
            tags TEXT,
            file TEXT,
            selection TEXT,
            execution_time REAL,
            tool_call_count INTEGER,
            tool_calls_json TEXT,
            timestamp TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL

        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS tasks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT,
            plan TEXT,
            updates TEXT,
            logs TEXT,
            status TEXT,
            current_step INTEGER DEFAULT 0,
            step_results TEXT DEFAULT '{}',
            workflow_type TEXT DEFAULT 'full',
            parent_task_id INTEGER,
            subtask_results TEXT DEFAULT '{}',
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS project_notes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            links TEXT,
            content TEXT,
            tags TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS aegis_state (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            tags TEXT,
            summary TEXT,
            temperature REAL,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL

        existing_columns = db.execute('PRAGMA table_info(entries)').map { |col| col['name'] }
        db.execute 'ALTER TABLE entries ADD COLUMN execution_time REAL' unless existing_columns.include?('execution_time')
        db.execute 'ALTER TABLE entries ADD COLUMN tool_call_count INTEGER' unless existing_columns.include?('tool_call_count')
        db.execute 'ALTER TABLE entries ADD COLUMN timestamp TEXT' unless existing_columns.include?('timestamp')
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '1')"
      end

      if 2 > db_version
        existing_task_columns = db.execute('PRAGMA table_info(tasks)').map { |col| col['name'] }
        unless existing_task_columns.include?('tool_calls_json')
          db.execute "ALTER TABLE tasks ADD COLUMN tool_calls_json TEXT DEFAULT '[]'"
        end
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '2')"
      end

      if 3 > db_version
        existing_entries_columns = db.execute('PRAGMA table_info(entries)').map { |col| col['name'] }
        unless existing_entries_columns.include?('tool_calls_json')
          db.execute 'ALTER TABLE entries ADD COLUMN tool_calls_json TEXT'
        end
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '3')"
      end

      if 4 > db_version
        existing_aegis_columns = db.execute('PRAGMA table_info(aegis_state)').map { |col| col['name'] }
        unless existing_aegis_columns.include?('working_dir')
          db.execute 'ALTER TABLE aegis_state ADD COLUMN working_dir TEXT'
        end
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '4')"
      end

      if 5 > db_version
        existing_aegis_columns = db.execute('PRAGMA table_info(aegis_state)').map { |col| col['name'] }
        db.execute('ALTER TABLE aegis_state ADD COLUMN thinking INTEGER') unless existing_aegis_columns.include?('thinking')
        db.execute('ALTER TABLE aegis_state ADD COLUMN reasoning_effort TEXT') unless existing_aegis_columns.include?('reasoning_effort')
        db.execute('ALTER TABLE aegis_state ADD COLUMN model TEXT') unless existing_aegis_columns.include?('model')
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '5')"
      end

      if 6 > db_version
        existing_aegis_columns = db.execute('PRAGMA table_info(aegis_state)').map { |col| col['name'] }
        unless existing_aegis_columns.include?('thinking_str')
          db.execute 'ALTER TABLE aegis_state ADD COLUMN thinking_str TEXT'
          db.execute "UPDATE aegis_state SET thinking_str = 'normal' WHERE thinking = 1 AND thinking_str IS NULL"
        end
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '6')"
      end

      if 7 > db_version
        existing_note_columns = db.execute('PRAGMA table_info(project_notes)').map { |col| col['name'] }
        db.execute 'ALTER TABLE project_notes ADD COLUMN facet TEXT' unless existing_note_columns.include?('facet')
        db.execute 'ALTER TABLE project_notes ADD COLUMN updated_at DATETIME' unless existing_note_columns.include?('updated_at')

        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS companion_state (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            glyph TEXT,
            summary TEXT,
            tags TEXT,
            score REAL,
            domain_model TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL

        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS companion_skill (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            glyph TEXT,
            trigger TEXT,
            steps TEXT,
            tools TEXT,
            output_type TEXT,
            refine_by TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL

        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '7')"
      end

      if 8 > db_version
        existing_note_columns = db.execute('PRAGMA table_info(project_notes)').map { |col| col['name'] }
        db.execute 'ALTER TABLE project_notes ADD COLUMN context TEXT' unless existing_note_columns.include?('context')
        db.execute 'ALTER TABLE project_notes ADD COLUMN source_note_id INTEGER' unless existing_note_columns.include?('source_note_id')
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '8')"
      end

      # Version 9 — Salomo Rex: das Siegel. A plan ledger above the task engine.
      # `seals` is the goal/brief; `tasks` gain the executive fields (owner =
      # delegated companion, seal_id = membership, depends_on = dependency edges,
      # milestone_order = critical-path sequence).
      if 9 > db_version
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS seals (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            goal TEXT,
            description TEXT,
            status TEXT DEFAULT 'active',
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL

        existing_task_columns = db.execute('PRAGMA table_info(tasks)').map { |col| col['name'] }
        db.execute 'ALTER TABLE tasks ADD COLUMN owner TEXT' unless existing_task_columns.include?('owner')
        db.execute 'ALTER TABLE tasks ADD COLUMN seal_id INTEGER' unless existing_task_columns.include?('seal_id')
        db.execute "ALTER TABLE tasks ADD COLUMN depends_on TEXT DEFAULT '[]'" unless existing_task_columns.include?('depends_on')
        db.execute 'ALTER TABLE tasks ADD COLUMN milestone_order INTEGER' unless existing_task_columns.include?('milestone_order')
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '9')"
      end
      # Version 10 — die Mnemosyne-Kaskade: filesystem-scoped notes. Every note
      # is bound to the context path (folder) it was minted in; recall ranks
      # local > ancestors (distance decay) > tag-resonant peers. The parent
      # context stays observer-only: child scopes whisper nothing upward.
      # The `context_path` column is ensured unconditionally: a DB that reached
      # version 10 through the earlier import-fork (which stamped provenance into
      # `context`/`source_note_id` instead) must still gain the cascade column.
      existing_note_columns = db.execute('PRAGMA table_info(project_notes)').map { |col| col['name'] }
      db.execute 'ALTER TABLE project_notes ADD COLUMN context_path TEXT' unless existing_note_columns.include?('context_path')
      if 10 > db_version
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '10')"
      end
      # Version 11 -- Stufe 2 + 3 der Kaskade: fragments (transient cognition
      # with TTL -- notes as metaformat) and memory_tokens (the polymorphic
      # token substrate where notes and fragments are stored a second time as
      # term vectors; the embryo of the neural Mnemosyne).
      if 11 > db_version
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS fragments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            content TEXT,
            tags TEXT,
            links TEXT,
            context_path TEXT,
            ttl INTEGER DEFAULT 3600,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS memory_tokens (
            unit_type TEXT NOT NULL,
            unit_id INTEGER NOT NULL,
            token TEXT NOT NULL,
            weight REAL NOT NULL
          );
        SQL
        db.execute 'CREATE INDEX IF NOT EXISTS idx_memory_tokens_token ON memory_tokens (token)'
        db.execute 'CREATE INDEX IF NOT EXISTS idx_memory_tokens_unit ON memory_tokens (unit_type, unit_id)'
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '11')"
      end
      # Version 12 -- Kanaele im Substrat. memory_tokens erhaelt kind
      # ('content' | 'tag' | 'path'): tags sind eigene Vektoren (bewusste
      # semantische Betonung, die freie Markdown-Tokens ohne Training nicht
      # liefern), der Pfad eine strukturelle Spur. Suchalgorithmen sind
      # Linsen: dieselbe Einheit, verschiedene Beobachter.
      if 12 > db_version
        existing_token_columns = db.execute('PRAGMA table_info(memory_tokens)').map { |col| col['name'] }
        db.execute "ALTER TABLE memory_tokens ADD COLUMN kind TEXT DEFAULT 'content'" unless existing_token_columns.include?('kind')
        db.execute 'CREATE INDEX IF NOT EXISTS idx_memory_tokens_kind ON memory_tokens (kind)'
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '12')"
      end
      # Version 13 -- companion_recipe → companion_skill (Begriffskorrektur:
      # das prozedurale Fluss-Skelett ist eine Fertigkeit, kein Rezept). Rennt
      # die Tabelle auf Bestands-DBs um, die Schritt 7 bereits passiert haben.
      if 13 > db_version
        tables = db.execute("SELECT name FROM sqlite_master WHERE type='table' AND name IN ('companion_recipe','companion_skill')").map { |r| r['name'] }
        if tables.include?('companion_recipe') && !tables.include?('companion_skill')
          db.execute 'ALTER TABLE companion_recipe RENAME TO companion_skill'
        end
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '13')"
      end
      # Version 14 -- Corpus-Graph (Stufe 0): die projekt-native Basis der
      # Kaskade. corpus_nodes (Datei + Symbol) und corpus_edges (defines /
      # contains / imports). Jeder Knoten wird ins memory_tokens-Substrat
      # indiziert (unit_type 'corpus_node') -- Mnemosyne-Grundabdeckung,
      # bevor die erste Notiz gemuenzt wird.
      if 14 > db_version
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS corpus_nodes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL,
            path TEXT,
            language TEXT,
            name TEXT,
            qualified_name TEXT,
            symbol_type TEXT,
            parent_name TEXT,
            parent_type TEXT,
            line INTEGER,
            end_line INTEGER,
            indent INTEGER,
            content TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS corpus_edges (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source_id INTEGER,
            target_id INTEGER,
            kind TEXT,
            meta TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
        db.execute 'CREATE INDEX IF NOT EXISTS idx_corpus_nodes_kind ON corpus_nodes (kind)'
        db.execute 'CREATE INDEX IF NOT EXISTS idx_corpus_nodes_path ON corpus_nodes (path)'
        db.execute 'CREATE INDEX IF NOT EXISTS idx_corpus_edges_source ON corpus_edges (source_id)'
        db.execute 'CREATE INDEX IF NOT EXISTS idx_corpus_edges_kind ON corpus_edges (kind)'
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '14')"
      end

      # Version 15 — AethernautManifest: Pythia's agenda. The intention queue
      # where companion suggestions land and act polymorphically (suggestion /
      # directive / recovery / ritual / conjuration / insight). One manifest,
      # many shapes. Fresh DBs run this after the v10-14 cascade steps; existing
      # v14 DBs cross into it additively.
      if 15 > db_version
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS aethernaut_manifest (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT DEFAULT 'suggestion',
            aspect TEXT DEFAULT 'aegis',
            glyph TEXT,
            title TEXT,
            body TEXT,
            action TEXT,
            payload TEXT DEFAULT '{}',
            status TEXT DEFAULT 'pending',
            priority INTEGER DEFAULT 0,
            source TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '15')"
      end
      # Version 15 -- Corpus-Sichtungen (Atlas delta memory): per-file
      # fingerprint (mtime + size) recorded at every sounding, so the
      # incremental sync! rite knows exactly which files changed since
      # the last weave.
      if 15 > db_version
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS corpus_sightings (
            path TEXT PRIMARY KEY,
            fingerprint TEXT,
            indexed_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '15')"
      end

      if 16 > db_version
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS corpus_meta (
            key TEXT PRIMARY KEY,
            value TEXT
          );
        SQL
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '16')"
      end

      # Self-healing aether_sessions (Hydra head registry). Added as a v17
      # migration, but DBs stamped 17+ by earlier code never created the table
      # — recreate it idempotently regardless of the stamped db_version so the
      # register() INSERT cannot fail with "no such table".
      db.execute <<~SQL
        CREATE TABLE IF NOT EXISTS aether_sessions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          session_id TEXT UNIQUE NOT NULL,
          label TEXT,
          role TEXT DEFAULT 'oracle',
          project TEXT,
          port INTEGER,
          pid INTEGER,
          aegis_summary TEXT,
          status TEXT DEFAULT 'active',
          started_at DATETIME DEFAULT CURRENT_TIMESTAMP,
          last_seen DATETIME DEFAULT CURRENT_TIMESTAMP
        );
      SQL
      db.execute 'CREATE INDEX IF NOT EXISTS idx_aether_sessions_status ON aether_sessions (status)'
      db.execute 'CREATE INDEX IF NOT EXISTS idx_aether_sessions_project ON aether_sessions (project)'

      # Self-healing corpus_sightings (Atlas delta memory). The table was added
      # to the v15 step, but a DB created by a build that stamped 15+ without it
      # never runs that step again — sync! then dies with "no such table:
      # corpus_sightings". Same failure class as aether_sessions above, same
      # cure: create it unconditionally, whatever the stamped version says.
      db.execute <<~SQL
        CREATE TABLE IF NOT EXISTS corpus_sightings (
          path TEXT PRIMARY KEY,
          fingerprint TEXT,
          indexed_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
      SQL
      sighting_cols = db.execute('PRAGMA table_info(corpus_sightings)').map { |r| r['name'] }
      db.execute 'ALTER TABLE corpus_sightings ADD COLUMN git_hash TEXT' unless sighting_cols.include?('git_hash')

      # Self-healing corpus graph (Stufe 0). corpus_nodes / corpus_edges /
      # corpus_meta are canonically minted by the v14/v16 gates, but the same
      # divergent-fork posture that orphans corpus_sightings above can leave a
      # DB past those gates without them — every sounding then dies with
      # "no such table: corpus_nodes". Recreate all three unconditionally, and
      # rebuild their indexes, so the graph can never fail to exist.
      db.execute <<~SQL
        CREATE TABLE IF NOT EXISTS corpus_nodes (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          kind TEXT NOT NULL,
          path TEXT,
          language TEXT,
          name TEXT,
          qualified_name TEXT,
          symbol_type TEXT,
          parent_name TEXT,
          parent_type TEXT,
          line INTEGER,
          end_line INTEGER,
          indent INTEGER,
          content TEXT,
          created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
      SQL
      db.execute <<~SQL
        CREATE TABLE IF NOT EXISTS corpus_edges (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          source_id INTEGER,
          target_id INTEGER,
          kind TEXT,
          meta TEXT,
          created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
      SQL
      db.execute <<~SQL
        CREATE TABLE IF NOT EXISTS corpus_meta (
          key TEXT PRIMARY KEY,
          value TEXT
        );
      SQL
      db.execute 'CREATE INDEX IF NOT EXISTS idx_corpus_nodes_kind ON corpus_nodes (kind)'
      db.execute 'CREATE INDEX IF NOT EXISTS idx_corpus_nodes_path ON corpus_nodes (path)'
      db.execute 'CREATE INDEX IF NOT EXISTS idx_corpus_edges_source ON corpus_edges (source_id)'
      db.execute 'CREATE INDEX IF NOT EXISTS idx_corpus_edges_kind ON corpus_edges (kind)'

      if 17 > db_version
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '17')"
      end

      if 18 > db_version
        cols = db.execute('PRAGMA table_info(corpus_sightings)').map { |r| r['name'] }
        db.execute 'ALTER TABLE corpus_sightings ADD COLUMN git_hash TEXT' unless cols.include?('git_hash')
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '18')"
      end

      session_cols = db.execute('PRAGMA table_info(aether_sessions)').map { |r| r['name'] }
      db.execute 'ALTER TABLE aether_sessions ADD COLUMN state_json TEXT' unless session_cols.include?('state_json')
      db.execute 'ALTER TABLE aether_sessions ADD COLUMN aegis_tags TEXT' unless session_cols.include?('aegis_tags')

      if 19 > db_version
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '19')"
      end

      if 20 > db_version
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '20')"
      end

      if 21 > db_version
        # Revive the dead entries.session_id column: it existed only in some
        # live DBs (orphaned by a manual ALTER) — never created by a migration,
        # never written by Chronicle.record, never read by fetch_history.
        entry_cols = db.execute('PRAGMA table_info(entries)').map { |r| r['name'] }
        db.execute 'ALTER TABLE entries ADD COLUMN session_id TEXT' unless entry_cols.include?('session_id')
        db.execute 'CREATE INDEX IF NOT EXISTS idx_entries_session ON entries (session_id)'
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '21')"
      end

      if 22 > db_version
        # Durable live-turn + session-event substrate: the native editor reads a
        # *sibling* head's in-flight turn from these two tables. live_turns holds
        # one silhouette row per session (prompt / phase / tool-calls / answer);
        # session_events is the append-only timeline the editor replays by cursor.
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS live_turns (
            session_id TEXT PRIMARY KEY,
            prompt TEXT,
            phase TEXT DEFAULT 'running',
            tool_calls_json TEXT DEFAULT '[]',
            logs_json TEXT DEFAULT '[]',
            answer TEXT,
            revision INTEGER DEFAULT 0,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
          )
        SQL
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS session_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL,
            revision INTEGER NOT NULL,
            kind TEXT NOT NULL,
            payload TEXT NOT NULL DEFAULT '{}',
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          )
        SQL
        db.execute 'CREATE INDEX IF NOT EXISTS idx_session_events ON session_events (session_id, revision)'
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '22')"
      end

      # Version 23 — Emergent skills. A note promoted to AXIOM is marked via
      # `project_notes.status`; several axioms clustering around shared tags or
      # a shared context crystallize into a `skills` row (a reusable,
      # extractable/loadable procedural unit). The skill records its recipe
      # (steps + tools), its constituent axiom ids, and its source provenance.
      if 23 > db_version
        existing_note_columns = db.execute('PRAGMA table_info(project_notes)').map { |col| col['name'] }
        unless existing_note_columns.include?('status')
          db.execute "ALTER TABLE project_notes ADD COLUMN status TEXT DEFAULT 'note'"
        end
        db.execute <<~SQL
          CREATE TABLE IF NOT EXISTS skills (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT,
            description TEXT,
            trigger TEXT,
            steps TEXT,
            tools TEXT,
            axiom_ids TEXT,
            source_project TEXT,
            status TEXT DEFAULT 'draft',
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
        db.execute 'CREATE INDEX IF NOT EXISTS idx_skills_name ON skills (name)'
        db.execute "INSERT OR REPLACE INTO meta (key, value) VALUES ('db_version', '23')"
      end

      # Self-healing aethernaut_manifest. Its canonical creation block sits
      # nested inside `if 14 > db_version` (a historical de-indentation that
      # folded the v15 gate into the v14 gate), so DBs already past v14 never
      # minted the table while the rest of the cascade ran fine. Recreate the
      # table (with the session_id binding column) on every open, independent of
      # the stamped db_version — the same self-healing posture aegis_state gets
      # below.
      manifest_table = db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='aethernaut_manifest'").first
      if manifest_table.nil?
        db.execute <<~SQL
          CREATE TABLE aethernaut_manifest (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT DEFAULT 'suggestion',
            aspect TEXT DEFAULT 'aegis',
            glyph TEXT,
            title TEXT,
            body TEXT,
            action TEXT,
            payload TEXT DEFAULT '{}',
            status TEXT DEFAULT 'pending',
            priority INTEGER DEFAULT 0,
            source TEXT,
            session_id TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
      end
      manifest_cols = db.execute('PRAGMA table_info(aethernaut_manifest)').map { |col| col['name'] }
      db.execute 'ALTER TABLE aethernaut_manifest ADD COLUMN session_id TEXT' unless manifest_cols.include?('session_id')
      db.execute 'CREATE INDEX IF NOT EXISTS idx_aethernaut_manifest_session ON aethernaut_manifest (session_id)'

      # Self-healing aegis_state. The Aegis orientation always reads/writes the
      # canonical append-only shape below, independent of the stamped
      # db_version. A divergent fork — notably the Swift port, which mints a
      # *singleton* table (`id INTEGER PRIMARY KEY CHECK (id = 1)`) with an
      # epoch `updated_at` and no `temperature`/`created_at` — stamps its own
      # meta version at or above every gate, so the guarded steps above never
      # fire. Detect that shape structurally and rebuild the table to the
      # canonical form, carrying any existing state rows over.
      aegis_table = db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='aegis_state'").first
      aegis_sql = aegis_table && aegis_table['sql'].to_s
      aegis_columns = db.execute('PRAGMA table_info(aegis_state)').map { |col| col['name'] }
      canonical_columns = %w[id tags summary temperature created_at working_dir thinking reasoning_effort model thinking_str]
      singleton = aegis_sql.to_s.include?('CHECK (id = 1)') || aegis_sql.to_s.include?('CHECK(id=1)')
      missing = %w[tags summary temperature created_at working_dir thinking_str] - aegis_columns

      if aegis_table.nil?
        db.execute <<~SQL
          CREATE TABLE aegis_state (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            tags TEXT,
            summary TEXT,
            temperature REAL,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            working_dir TEXT,
            thinking INTEGER,
            reasoning_effort TEXT,
            model TEXT,
            thinking_str TEXT
          );
        SQL
      elsif singleton || missing.any?
        db.execute 'ALTER TABLE aegis_state RENAME TO aegis_state_legacy'
        db.execute <<~SQL
          CREATE TABLE aegis_state (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            tags TEXT,
            summary TEXT,
            temperature REAL,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            working_dir TEXT,
            thinking INTEGER,
            reasoning_effort TEXT,
            model TEXT,
            thinking_str TEXT
          );
        SQL
        legacy_columns = db.execute('PRAGMA table_info(aegis_state_legacy)').map { |col| col['name'] }
        temperature_expr = legacy_columns.include?('temperature') ? 'temperature' : '1.0'
        created_at_expr = if legacy_columns.include?('created_at')
                            'created_at'
                          elsif legacy_columns.include?('updated_at')
                            "datetime(updated_at, 'unixepoch')"
                          else
                            'CURRENT_TIMESTAMP'
                          end
        selects = canonical_columns[1..].map do |col|
          case col
          when 'temperature' then temperature_expr
          when 'created_at' then created_at_expr
          else legacy_columns.include?(col) ? col : 'NULL'
          end
        end
        db.execute "INSERT INTO aegis_state (#{canonical_columns[1..].join(', ')}) SELECT #{selects.join(', ')} FROM aegis_state_legacy"
        db.execute 'DROP TABLE aegis_state_legacy'
      end

      # Self-healing token substrate (Stufe 2/3 of the cascade). `fragments`
      # and `memory_tokens` are canonically created inside `if 11 > db_version`;
      # a divergent fork (notably the Swift port, which stamps its own meta
      # version at or above every gate) can leave a DB past v11 with neither
      # table while the rest of the cascade ran fine, so every vector query
      # dies with "no such table: memory_tokens". Recreate both on every open,
      # un-gated -- the same self-healing posture aethernaut_manifest and
      # aegis_state get above. `memory_tokens` carries the v12 `kind` channel
      # column; the indexes are idempotent.
      fragments_table = db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='fragments'").first
      if fragments_table.nil?
        db.execute <<~SQL
          CREATE TABLE fragments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            content TEXT,
            tags TEXT,
            links TEXT,
            context_path TEXT,
            ttl INTEGER DEFAULT 3600,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
          );
        SQL
      end

      tokens_table = db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='memory_tokens'").first
      if tokens_table.nil?
        db.execute <<~SQL
          CREATE TABLE memory_tokens (
            unit_type TEXT NOT NULL,
            unit_id INTEGER NOT NULL,
            token TEXT NOT NULL,
            weight REAL NOT NULL,
            kind TEXT DEFAULT 'content'
          );
        SQL
      end
      token_cols = db.execute('PRAGMA table_info(memory_tokens)').map { |col| col['name'] }
      db.execute "ALTER TABLE memory_tokens ADD COLUMN kind TEXT DEFAULT 'content'" unless token_cols.include?('kind')
      db.execute 'CREATE INDEX IF NOT EXISTS idx_memory_tokens_token ON memory_tokens (token)'
      db.execute 'CREATE INDEX IF NOT EXISTS idx_memory_tokens_unit ON memory_tokens (unit_type, unit_id)'
      db.execute 'CREATE INDEX IF NOT EXISTS idx_memory_tokens_kind ON memory_tokens (kind)'
      # Composite (unit_type, token) serves the cosine_map hot path
      # (WHERE unit_type = ? AND token IN (...)); with only the single-column
      # token/unit indexes SQLite must merge 3.3M-token scans per recall.
      db.execute 'CREATE INDEX IF NOT EXISTS idx_memory_tokens_unit_token ON memory_tokens (unit_type, token)'

      # Self-healing session_id type normalization. The sqlite3 gem binds an
      # ASCII-8BIT (BINARY-encoded) Ruby String as a BLOB; legacy code built
      # session ids from Socket.gethostname (BINARY on Windows) and stored them
      # as BLOB. A BLOB session_id never `=` a TEXT bind under SQLite's UNIQUE /
      # WHERE, so Hydra.register's `ON CONFLICT(session_id)` misses the old row
      # and INSERTS a duplicate (same label, fresh id), while fetch_history /
      # load_state silently return empty. Collapse value-duplicates, then cast
      # every remaining BLOB to TEXT. Runs on every open (ungated) so a still-
      # running legacy process re-introducing BLOB rows is cleaned on next boot.
      begin
        dups = db.execute(<<~SQL)
          SELECT CAST(session_id AS TEXT) AS sid
            FROM aether_sessions
           GROUP BY CAST(session_id AS TEXT)
          HAVING COUNT(*) > 1
        SQL
        dups.each do |d|
          sid = d['sid'].to_s
          rows = db.execute(
            'SELECT id, status, state_json, last_seen FROM aether_sessions WHERE CAST(session_id AS TEXT) = ?',
            [sid]
          )
          next if rows.size <= 1
          keep = rows.max_by do |r|
            [ (r['status'] == 'active' ? 1 : 0),
              (r['state_json'].to_s.empty? ? 0 : 1),
              r['last_seen'].to_s ]
          end
          rows.each do |r|
            next if r['id'] == keep['id']
            db.execute('DELETE FROM aether_sessions WHERE id = ?', [r['id']])
          end
        end
        db.execute "UPDATE aether_sessions SET session_id = CAST(session_id AS TEXT) WHERE typeof(session_id) = 'blob'"
        db.execute "UPDATE entries SET session_id = CAST(session_id AS TEXT) WHERE typeof(session_id) = 'blob'"
      rescue SQLite3::Exception
        nil
      end
    end

    def tokenize(text)
      return Set.new unless text.is_a? String
      tokens = text.downcase.scan(/\w+/)
      Set.new(tokens) - STOP_WORDS
    end

    def safe_parse_json(json_string, default = {})
      return default if json_string.nil? || json_string.empty?
      JSON.parse(json_string)
    rescue JSON::ParserError
      default
    end

    # === Delegations to sub-modules ===

    # -- Aegis --
    def update_aegis_summary(summary) = Aegis.update_aegis_summary(summary)
    def set_aegis_temperature(temperature) = Aegis.set_aegis_temperature(temperature)
    def set_aegis_thinking(thinking) = Aegis.set_aegis_thinking(thinking)
    def fetch_aegis_summaries(before:, max_tokens:) = Aegis.fetch_aegis_summaries(before: before, max_tokens: max_tokens)
    def save_aegis_state(tags: [], summary: nil, temperature: 1.0, working_dir: nil, thinking: nil, **) = Aegis.save_aegis_state(tags: tags, summary: summary, temperature: temperature, working_dir: working_dir, thinking: thinking)
    def load_aegis(db: nil, limit: 3) = Aegis.load_aegis(db: db, limit: limit)
    def restore_aegis(db = nil) = Aegis.restore_aegis(db)
    def unveil_aegis(**aegis) = Aegis.unveil_aegis(**aegis)
    def working_dir = Aegis.working_dir
    def set_working_dir(dir) = Aegis.set_working_dir(dir)
    def recall_aegis_notes(max_tokens: nil, max_content_length: nil, limit: 8) = Aegis.recall_aegis_notes(max_tokens: max_tokens, max_content_length: max_content_length, limit: limit)

    # -- Hydra (session system) --
    def register_session(session_id:, label: nil, role: 'oracle', project: nil, port: nil, pid: nil) = Hydra.register(session_id: session_id, label: label, role: role, project: project, port: port, pid: pid)
    def heartbeat_session(session_id: nil, aegis_summary: nil) = Hydra.heartbeat(session_id: session_id, aegis_summary: aegis_summary)
    def close_session(session_id: nil) = Hydra.close(session_id: session_id)
    def active_sessions(project: nil, within: Hydra::STALE_AFTER, exclude: nil) = Hydra.active_sessions(project: project, within: within, exclude: exclude)
    def all_sessions(project: nil, exclude: nil, hide_empty: false) = Hydra.all_sessions(project: project, exclude: exclude, hide_empty: hide_empty)
    def kick_session(session_id:) = Hydra.kick!(session_id: session_id)
    def kill_session(session_id:) = Hydra.kill!(session_id: session_id)
    def save_session_state(session_id:, state: nil) = Hydra.save_state(session_id: session_id, state: state)
    def load_session_state(session_id:) = Hydra.load_state(session_id: session_id)
    def proceed_session(session_id:) = Hydra.proceed(session_id: session_id)
    def stale_sessions(project: nil, exclude: nil) = Hydra.stale_sessions(project: project, exclude: exclude)
    def proceed_stale_sessions(project: nil, exclude: nil) = Hydra.proceed_stale(project: project, exclude: exclude)
    def purge_empty_sessions(project: nil, exclude: nil) = Hydra.purge_empty!(project: project, exclude: exclude)

    def append_session_event(session_id:, kind:, payload: {}) = Hydra.append_event(session_id: session_id, kind: kind, payload: payload)
    def upsert_live_turn(session_id:, prompt: nil, phase: 'running', tool_calls: [], logs: [], answer: nil) = Hydra.upsert_live_turn(session_id: session_id, prompt: prompt, phase: phase, tool_calls: tool_calls, logs: logs, answer: answer)
    def clear_live_turn(session_id:) = Hydra.clear_live_turn(session_id: session_id)

    # -- Notes --
    def get_note(note_id) = Notes.get_note(note_id)
    def recall_notes(query, limit: 5, max_content_length: nil, context_path: nil, lens: :blend, channel_weights: nil) = Notes.recall_notes(query, limit: limit, max_content_length: max_content_length, context_path: context_path, lens: lens, channel_weights: channel_weights)
    def create_note(content:, links: nil, tags: nil, context_path: nil) = Notes.create_note(content: content, links: links, tags: tags, context_path: context_path)
    def remember(content:, links: nil, tags: nil, context_path: nil) = Notes.remember(content: content, links: links, tags: tags, context_path: context_path)
    def fetch_notes_by_links(links) = Notes.fetch_notes_by_links(links)
    def update_note(id, content: nil, links: nil, tags: nil) = Notes.update_note(id, content: content, links: links, tags: tags)
    def remove_note(id) = Notes.remove_note(id)
    def link_note(source_context:, source_note_id:, content: nil, tags: nil, links: nil) = Notes.link_note(source_context: source_context, source_note_id: source_note_id, content: content, tags: tags, links: links)
    def resolve_linked_note(source_context, source_note_id) = Notes.resolve_linked_note(source_context, source_note_id)
    def notes_for_context(context) = Notes.notes_for_context(context)

    # -- Fragments --
    def fragment(content:, tags: nil, links: nil, context_path: nil, ttl: Fragments::DEFAULT_TTL) = Fragments.fragment(content: content, tags: tags, links: links, context_path: context_path, ttl: ttl)
    def recall_fragments(query, limit: 5, max_content_length: nil, context_path: nil, lens: :blend, channel_weights: nil) = Fragments.recall_fragments(query, limit: limit, max_content_length: max_content_length, context_path: context_path, lens: lens, channel_weights: channel_weights)

    # -- Vectors --
    def recall_by_vector(query, limit: 5, max_content_length: nil, context_path: nil, channel_weights: nil) = Vectors.recall_by_vector(query, limit: limit, max_content_length: max_content_length, context_path: context_path, channel_weights: channel_weights)
    def recall_units(query, unit_type:, limit: 5, max_content_length: nil, context_path: nil, channel_weights: nil) = Vectors.recall_units(query, unit_type: unit_type, limit: limit, max_content_length: max_content_length, context_path: context_path, channel_weights: channel_weights)
    def recall_corpus(query, limit: 5, max_content_length: nil, context_path: nil, channel_weights: nil) = Vectors.recall_corpus(query, limit: limit, max_content_length: max_content_length, context_path: context_path, channel_weights: channel_weights)
    def rebuild_vectors = Vectors.rebuild

    # -- Corpus --
    def corpus_sound!(root = Argonaut.project_root) = Corpus.sound!(root)
    def corpus_source_files = Corpus.source_files
    def corpus_nodes_count = Corpus.count_nodes
    def corpus_edges_count = Corpus.count_edges

    # -- Atlas (cartography: map notes + delta-fragment weaving) --
    def corpus_sync!(root = Argonaut.project_root) = Corpus.sync!(root)
    def corpus_observe!(path, root = Argonaut.project_root) = Corpus.observe!(path, root)
    def atlas_weave!(kind:, report: nil) = Atlas.weave!(kind: kind, report: report)
    def project_map! = Atlas.map!
  def atlas_view
    notes = Notes.recall_notes('map', limit: 24) || []
    overview = notes.find { |n| (n[:tags] || '').to_s.include?('overview') }
    areas = notes.reject { |n| (n[:tags] || '').to_s.include?('overview') }
    { overview: overview && overview[:content],
      areas: areas.map { |n| n[:content] }.compact }
  end
    def remove_notes_by_tag(tag) = Notes.remove_by_tag(tag)

    # -- Ouroboros promotion ladder (fragment -> note rung) --
    def ouroboros_promote!(threshold: nil) = Ouroboros.promote!(threshold: threshold)

    # -- Skills (emergent rung: axioms -> skills) --
    def axiom_promote(note_id, reason: nil) = Skills.promote_axiom(note_id, reason: reason)
    def axiom_demote(note_id) = Skills.demote_axiom(note_id)
    def axiom?(note_id) = Skills.axiom?(note_id)
    def axioms(limit: 500, tags: nil) = Skills.axioms(limit: limit, tags: tags)
    def axiomize! = Skills.axiomize!
    def axiom_candidates(limit: 20) = Skills.axiom_candidates(limit: limit)
    def skill_cluster_axioms(min_cluster: nil) = Skills.cluster_axioms(min_cluster: min_cluster || Skills::DEFAULT_MIN_CLUSTER)
    def skill_emerge!(min_cluster: nil, refine: true) = Skills.emerge!(min_cluster: min_cluster || Skills::DEFAULT_MIN_CLUSTER, refine: refine)
    def skill_mint(name:, axiom_ids:, description: nil, trigger: nil, steps: nil, tools: nil, source_project: nil, status: 'draft') = Skills.mint_skill(name: name, axiom_ids: axiom_ids, description: description, trigger: trigger, steps: steps, tools: tools, source_project: source_project, status: status)
    def list_skills(limit: 100, status: nil) = Skills.list_skills(limit: limit, status: status)
    def skill_load(id) = Skills.load_skill(id)
    def skill_update(id, **fields) = Skills.update_skill(id, **fields)
    def skill_remove(id) = Skills.remove_skill(id)
    def skill_export(id) = Skills.export_skill(id)
    def skills_export(ids: nil) = Skills.export_skills(ids: ids)
    def skill_import(payload, force: false) = Skills.import_skill(payload, force: force)
    def skills_import(payloads) = Skills.import_skills(payloads)
    def skills_audit = Skills.audit

    # -- Flash rites (single runtime gate) --
    # A flash turn is only worth spending when a DISTINCT fast model exists
    # (else `flash` re-invokes the normal model at full cost), the Conduit
    # exposes the one-shot conjuration, and — when a rite is given — that
    # rite's flag in the `flash:` section is on. Per-rite flags (in config):
    # intent (off), sediment (on), synthesize (on), map (on).
    def flash_available?(rite = nil)
      return false unless defined?(CONFIG) && CONFIG.respond_to?(:flash_available?) && CONFIG.flash_available?
      return false unless defined?(Conduit) && Conduit.respond_to?(:flash)
      return true if rite.nil?
      !CONFIG.respond_to?(:flash) || CONFIG.flash[rite] == true
    end

    # -- Ouroboros (flash-digest recall) --
    def ouroboros_recall(query, limit: 8, context_path: nil, synthesize: true) = Ouroboros.recall(query, limit: limit, context_path: context_path, synthesize: synthesize)
    def ouroboros_digest(notes, query) = Ouroboros.digest_notes(notes, query)

    # -- FlashAegis (flash-woven orientation) --
    def flash_aegis_intent(prompt) = FlashAegis.pre_turn_intent(prompt)
    def flash_aegis_sediment(prompt, answer) = FlashAegis.post_turn_sediment(prompt, answer)

    # -- Companion --
    def companion_save_state(glyph:, summary:, tags: [], score: nil, domain_model: nil) = Companion.save_state(glyph: glyph, summary: summary, tags: tags, score: score, domain_model: domain_model)
    def companion_load_state(glyph, limit: 1) = Companion.load_state(glyph, limit: limit)
    def companion_state(glyph) = Companion.state(glyph)
    def companion_save_skill(glyph:, trigger:, steps:, tools:, output_type:, refine_by: nil) = Companion.save_skill(glyph: glyph, trigger: trigger, steps: steps, tools: tools, output_type: output_type, refine_by: refine_by)
    def companion_load_skill(glyph, limit: 1) = Companion.load_skill(glyph, limit: limit)
    def companion_skill(glyph) = Companion.skill(glyph)
    def companion_remember_facet(content:, facet:, links: nil, tags: []) = Companion.remember_facet(content: content, facet: facet, links: links, tags: tags)
    def companion_recall_facet(facet, query: '', limit: 5, max_content_length: nil) = Companion.recall_facet(facet, query: query, limit: limit, max_content_length: max_content_length)
    def companion_veil(glyph, persona = nil) = Companion.veil(glyph, persona)
    def companion_release(previous) = Companion.release(previous)

    # -- MetempsychosisRouter --
    def metempsychosis(query:, from_task: nil, limit: 3, subscribe: false, unsubscribe: false, from_context: nil, to_context: nil, create_task_in: nil, invoke_in: nil) = MetempsychosisRouter.metempsychosis(query: query, from_task: from_task, limit: limit, subscribe: subscribe, unsubscribe: unsubscribe, from_context: from_context, to_context: to_context, create_task_in: create_task_in, invoke_in: invoke_in)

    # -- TaskLedger --
    def create_task(title:, plan:, workflow_type: 'full', parent_task_id: nil) = TaskLedger.create_task(title: title, plan: plan, workflow_type: workflow_type, parent_task_id: parent_task_id)
    def max_steps_for_workflow(workflow_type) = TaskLedger.max_steps_for_workflow(workflow_type)
    def step_name(workflow_type, step_number) = TaskLedger.step_name(workflow_type, step_number)
    def get_subtasks(parent_task_id) = TaskLedger.get_subtasks(parent_task_id)
    def update_subtask_results(parent_task_id, subtask_id, result) = TaskLedger.update_subtask_results(parent_task_id, subtask_id, result)
    def get_task(task_id) = TaskLedger.get_task(task_id)
    def update_task(task_id, **fields) = TaskLedger.update_task(task_id, **fields)
    def remove_task(id) = TaskLedger.remove_task(id)
    def manage_tasks(params) = TaskLedger.manage_tasks(params)

    # -- AethernautManifest (Pythia's agenda) --
    def agenda(status: nil, limit: nil) = AethernautManifest.agenda(status: status, limit: limit)
    def enqueue_intent(kind:, title:, aspect: nil, glyph: nil, body: nil, action: nil, payload: {}, priority: 0, source: nil, session_id: nil) = AethernautManifest.enqueue(kind: kind, title: title, aspect: aspect, glyph: glyph, body: body, action: action, payload: payload, priority: priority, source: source, session_id: session_id)
    def intent_act(intention) = AethernautManifest.act(intention)
    def intent_complete(id) = AethernautManifest.complete(id)
    def intent_dismiss(id, reason: nil) = AethernautManifest.dismiss(id, reason: reason)
    def intent_promote(id, priority) = AethernautManifest.promote(id, priority)

    # -- Chronicle --
    def fetch_history(limit: 7, max_tokens: nil, include_tool_calls: false, session_id: nil, siblings: false) = Chronicle.fetch_history(limit: limit, max_tokens: max_tokens, include_tool_calls: include_tool_calls, session_id: session_id, siblings: siblings)
    def record(prompt: '', attachments: [], tags: nil, file: nil, execution_time: 0, tool_call_count: 0, timestamp: nil, answer: '', tool_calls: [], task_id: nil, step_id: nil, mode: nil, session_id: nil) = Chronicle.record(prompt: prompt, attachments: attachments, tags: tags, file: file, execution_time: execution_time, tool_call_count: tool_call_count, timestamp: timestamp, answer: answer, tool_calls: tool_calls, task_id: task_id, step_id: step_id, mode: mode, session_id: session_id)
    def truncate_tool_calls_by_priority(tool_calls) = Chronicle.truncate_tool_calls_by_priority(tool_calls)
    def truncate_hash_by_priority(hash, base_limit) = Chronicle.truncate_hash_by_priority(hash, base_limit)
    def get_entry(entry_id) = Chronicle.get_entry(entry_id)
    def delete_last_entry = Chronicle.delete_last_entry
    def search(query, limit: 5) = Chronicle.search(query, limit: limit)
    def format_history_tool_calls(tool_calls, index = 0) = Chronicle.format_history_tool_calls(tool_calls, index)

    # -- Inscription --
    # The canonical projection: every oracle turn flows through here. Maps
    # arbitrary oracle-params hashes (symbol OR string keys) onto
    # Chronicle.record kwargs; builds the prompt from params[:prompt] or a
    # system-filtered messages transcript (6000-char cap). Chronicle.record's
    # debug puts are quarantined into a StringIO so CLI pipes stay clean.
    # Fire-and-forget: rescues everything, never breaks a turn.
    def inscribe(params, answer: nil, tool_calls: [], tool_call_count: nil, execution_time: 0)
      # Serialize the whole inscription: concurrent task runners both redirect
      # $stdout to a StringIO here, and a racy save/restore would leave the
      # daemon's real stdout pointing at a throwaway StringIO (silence forever).
      # DB_LOCK is reentrant — Chronicle.record re-acquires it for its db writes.
      DB_LOCK.synchronize do
        args = {}
        params&.each { |key, value| args[key.to_sym] = value unless value.nil? }
        prompt = args[:prompt]
        unless prompt
          messages = args[:messages] || []
          prompt = messages.filter_map do |m|
            role = m[:role] || m['role']
            next if role == 'system'
            m[:content] || m['content']
          end.join("\n")
        end
        prompt = prompt.to_s[0, 6000]
        real_stdout = $stdout
        $stdout = StringIO.new
        begin
          Chronicle.record(prompt: prompt,
                           attachments: args[:attachments] || [],
                           tags: args[:tags],
                           file: args[:file],
                           execution_time: execution_time,
                           tool_call_count: tool_call_count || Array(tool_calls).size,
                           timestamp: args[:timestamp],
                           answer: answer.to_s,
                           tool_calls: tool_calls,
                           task_id: args[:task_id],
                           step_id: args[:step_id],
                           session_id: args[:session_id] || Thread.current[:hydra_session_id],
                           mode: args[:mode])
        ensure
          $stdout = real_stdout if real_stdout
        end
      end
    rescue StandardError
      nil
    end
  end
end