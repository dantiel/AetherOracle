#!/usr/bin/env ruby
# frozen_string_literal: true

# Force UTF-8 regardless of the (possibly minimal) launch environment. Without
# LANG/LC_ALL set, Ruby defaults to US-ASCII and the brain's emoji/glyph-laden
# prompts raise Encoding::CompatibilityError when joined.
ENV['LANG'] ||= 'en_US.UTF-8'
ENV['LC_ALL'] ||= 'en_US.UTF-8'
Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = Encoding::UTF_8

# Æther Standalone Daemon — full-brain adapter.
#
# A 1:1 mirror of the TextMate plugin's Ruby intelligence core, exposed over a
# framed JSON protocol on STDIN/STDOUT. This daemon does NOT require limen.rb
# (which redirects stdout) or cli.rb (which auto-runs the TextMate loop).
#
# Wire protocol (newline-delimited JSON frames):
#   inbound:  { "command": String, "arguments": Hash, "request_id": Integer }
#   outbound ready: { "type":"ready", "version":..., "components":[...] }
#   outbound stream: { "type":"stream", "method":"status", "payload":{ "type":KIND, "data":{...}, ... } }
#   outbound result: { "type":"result", "request_id":N, "success":Bool, "result":..., "error":... }

require 'securerandom'
require 'fileutils'
require 'thread'
require 'socket'

# Resolve the project root by DERIVING the context from where the daemon runs:
# walk up from Dir.pwd to the nearest config file (`.aethercodex` or
# `.aether_properties`). AETHER_PROJECT_ROOT is kept as an explicit override for
# the macOS/Swift bridge; on Windows and most hosts the context is simply the
# config file nearest the working directory.
def derive_project_root(start_dir = Dir.pwd)
  current = File.expand_path(start_dir)
  loop do
    return current if %w[.aethercodex .aether_properties].any? { |n| File.exist?(File.join(current, n)) }
    parent = File.dirname(current)
    return File.expand_path(start_dir) if parent == current || parent.empty?
    current = parent
  end
end

$project_root = ENV['AETHER_PROJECT_ROOT'] || derive_project_root(Dir.pwd)

# The per-project ÆtherLimen socket path is `<project_root>/.aether/aether-limen.sock`.
# For a socket-mode daemon that path — not a possibly-stale AETHER_PROJECT_ROOT and
# not a legacy in-place `activate_context` — is the authoritative project identity.
# Deriving the root from the socket guarantees a daemon can never stay bound to one
# project's socket while breathing another project's memory db (which surfaced as a
# wrong session list / cross-project answers).
if (idx = ARGV.index('--listen')) && (sock = ARGV[idx + 1])
  socket_root = File.dirname(File.dirname(File.expand_path(sock)))
  $project_root = socket_root if File.directory?(socket_root)
end

# Point runtime data (memory db, logs, pids) at the active project's `.aether/`
# directory. Kept in a method so context switches re-resolve the paths without
# restarting the daemon. `.aethercodex` remains the pure configuration file.
def aether_data_dir(root = $project_root)
  File.join(root, '.aether')
end

def apply_project_root(root)
  root = File.expand_path(root)
  # A file path (the host passes the active document) cannot be a cwd;
  # resolve it to its containing directory before `Dir.chdir` (Errno::EINVAL).
  root = File.dirname(root) unless File.directory?(root)
  $project_root = root
  Dir.chdir($project_root)
  ENV['AETHER_PROJECT_ROOT'] = $project_root
  ENV['AETHER_TM_AI'] = aether_data_dir + '/'
  ENV['AETHER_MEMORY_DB'] = File.join(aether_data_dir, 'mnemosyne.db')
end

apply_project_root($project_root)

# Reserve the real stdout for the framed wire protocol, and divert the Ruby
# brain's debug `puts` output to stderr so it cannot corrupt the protocol.
# HorologiumAeternum and the brain use `puts` for logging (harmless in TextMate,
# where limen.rb redirects stdout); here we must keep stdout pure.
FRAME_IO = STDOUT
FRAME_IO.sync = true
$stderr.sync = true
$stdout = $stderr

# Serializes every frame written to STDOUT so the worker thread and the main
# thread cannot interleave partial JSON lines. Frames are newline-delimited; a
# torn write would corrupt the protocol for the Swift reader.
FRAME_MUTEX = Mutex.new

# SIGTERM (Swift `Process.terminate`) must reliably end the daemon even while the
# worker thread is mid-computation. Ruby's default disposition already does this,
# but an explicit trap guards against any gem/extension masking it and mirrors
# limen.rb's `trap('TERM') { exit }`. `exit` still runs `at_exit` (socket cleanup).
trap('TERM') { exit }
trap('INT')  { exit }

# Death evidence: log every process exit to stderr (drained by the Swift bridge
# into daemonLog) so a crash or signal death is never silent.
at_exit { warn "[AETHER-DAEMON] exit (pid #{Process.pid})" }
# The Bonjour advertiser (`dns-sd -R`) is a child process; if the daemon dies on
# a signal before `shutdown` runs, the child would orphan and keep advertising a
# dead context. Kill it on every exit path so the æther never promises a ghost.
at_exit do
  begin
    Process.kill('TERM', $aether_bonjour_pid) if $aether_bonjour_pid
  rescue StandardError
    nil
  end
end

# Point bundler at this Ruby tree's Gemfile so the full dependency set resolves
# regardless of the process working directory.
RUBY_DIR = File.expand_path(__dir__)
# Use explicit empty-checks (not `||=`) — an exported-but-empty BUNDLE_* var is
# truthy in Ruby and would otherwise pin bundler to a nonexistent Gemfile/path.
ENV['BUNDLE_GEMFILE'] = File.join(RUBY_DIR, 'Gemfile') if ENV['BUNDLE_GEMFILE'].to_s.strip.empty?
ENV['BUNDLE_PATH'] = File.join(RUBY_DIR, '.vendor_bundle') if ENV['BUNDLE_PATH'].to_s.strip.empty?
# Pin GEM_HOME/GEM_PATH to the vendored bundle (mirrors boot.rb) so git-sourced
# gems (htmldiff) and platform binaries resolve regardless of the shell's gemrc
# or RVM state. Without this, bundler may activate gems from a foreign GEM_HOME
# and miss the git checkout under bundler/gems/.
ENV['GEM_HOME'] = ENV['BUNDLE_PATH']
ENV['GEM_PATH'] = ENV['BUNDLE_PATH']
# Call Bundler.setup explicitly instead of `require 'bundler/setup'`: the latter
# silently no-ops when Bundler::SharedHelpers.in_bundle? is false (no .bundle dir
# in a fresh checkout), which would leave git-sourced gems (htmldiff) unresolvable.
require 'bundler'
Bundler.ui.silence { Bundler.setup }
require 'json'

# Load the full brain. Order matters only for clarity; require_relative dedups.
require_relative 'config'
require_relative 'mnemosyne/mnemosyne'
require_relative 'mnemosyne/seal_ledger'
require_relative 'oracle/oracle'
require_relative 'oracle/coniunctio'
require_relative 'oracle/aetherflux'
require_relative 'oracle/gist_bus'
require_relative 'oracle/git_forge'
require_relative 'instrumentarium/instrumenta'
require_relative 'instrumentarium/prima_materia'
require_relative 'instrumentarium/horologium_aeternum'
require_relative 'magnum_opus/magnum_opus_engine'
require_relative 'shell_session'
require_relative 'textmate_tokenizer'
require_relative 'instrumentarium/vox'

# PipeStream adapts HorologiumAeternum's WebSocket-style sink to STDOUT frames.
# HorologiumAeternum.send builds a JSON string {"method":...,"result":{...}}
# and calls @websocket.send(payload). We re-frame it as a typed stream event.
# The held thread (⏸). A user pause is *not* an interrupt: the Oracle stops at
# its next step boundary and waits — the worker thread, the live messages, the
# stream and the msg_uuid all stay alive, so ▶ continues this very chapter and a
# word woven in during the hold is already in `messages` when the next step
# departs. Distinct from `:paused`, which *unwinds* the turn so a context switch
# can rebase onto another project.
#
# One writer each: the worker waits, the control thread (⏸ / ▶ / ⏹ / weave)
# signals. Frames are never written while the gate lock is held, so the lock
# order (gate → frame) is consistent with every other emitter.
class TurnGate
  # While held the turn whispers into the stream now and then. Swift's watchdog
  # only declares a daemon wedged after a fully *silent* window, so a long hold
  # must keep breathing; the frame is otherwise ignored — it exists to prove life.
  HEARTBEAT_INTERVAL = 15.0

  def initialize(beat: nil)
    @mutex = Mutex.new
    @cv = ConditionVariable.new
    @held = false
    @aborted = false
    @messages = nil
    @pending = []
    @beat = beat
  end

  # The worker hands the gate the live conversation at every boundary. The loop
  # mutates that array in place (`messages.replace …`), so a later weave from the
  # control thread reaches the very next API call. A word woven in *before* the
  # first boundary (the turn was still assembling its context) is flushed here,
  # so a hold is never lost to the gap between ⏸ and the first step.
  def arm(messages)
    @mutex.synchronize do
      @messages = messages
      @pending.each { |text| messages << { role: 'user', content: text } }
      @pending.clear
    end
    self
  end

  def hold
    @mutex.synchronize do
      @held = true
      @aborted = false
    end
    self
  end

  def held?
    @mutex.synchronize { @held }
  end

  # Weave the user's word into the held chapter. Returns the new message count,
  # or nil when nothing is held. Before the first boundary the word waits in
  # `@pending` and lands with the next `arm`.
  def inject(text)
    @mutex.synchronize do
      return nil unless @held
      unless @messages
        @pending << text.to_s
        return 0
      end
      @messages << { role: 'user', content: text.to_s }
      @messages.size
    end
  end

  # ▶ — release the hold; the loop resumes with whatever has been woven in.
  def release
    @mutex.synchronize do
      was = @held
      @held = false
      @aborted = false
      @cv.broadcast
      was
    end
  end

  # ⏹ / context switch — tear the wait so the pending `:paused` unwind is actually
  # reached and the chapter ends.
  def abort!
    @mutex.synchronize do
      was = @held
      @held = false
      @aborted = true
      @cv.broadcast
      was
    end
  end

  # Blocks while held. Called from the Oracle loop at every step boundary; a
  # no-op (one mutex) when nobody held the turn.
  def wait
    @mutex.synchronize do
      return :released unless @held
      while @held
        @cv.wait(@mutex, HEARTBEAT_INTERVAL)
        @beat&.call if @held
      end
      @aborted ? :aborted : :released
    end
  end
end

# Recursively coerce every String to valid UTF-8 (invalid bytes → U+FFFD) so no
# frame can ever raise inside `to_json`. Command output on German/CP850 Windows
# arrives as ASCII-8BIT with high bytes; one such byte used to kill the frame
# and leave the client waiting forever.
def deep_scrub(obj)
  case obj
  when String
    begin
      obj.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    rescue StandardError
      obj.scrub('?')
    end
  when Hash
    obj.each_with_object({}) { |(k, v), h| h[deep_scrub(k)] = deep_scrub(v) }
  when Array
    obj.map { |v| deep_scrub(v) }
  else
    obj
  end
end

class PipeStream
  def initialize(out = FRAME_IO)
    @out = out
  end

  def send(payload)
    event = begin
      JSON.parse(payload)
    rescue StandardError
      {}
    end
    frame = {
      type:       'stream',
      method:     event['method'],
      payload:    event['result'],
      request_id: Thread.current[:aether_request_id]
    }
    # `event['result']` may carry raw command output (CP850 bytes); scrub it so
    # `to_json` cannot raise and kill the status frame mid-flight.
    frame = deep_scrub(frame)
    # Route to the request's own transport: in ÆtherLimen socket mode the
    # worker carries `Thread.current[:aether_sink]` (the connection's socket);
    # only STDIN/STDOUT mode falls back to the daemon's stdout. Writing to
    # STDOUT unconditionally here dropped every status frame (tool_starting /
    # tool_completed / thinking) once the app moved to the socket transport.
    sink = Thread.current[:aether_sink] || @out
    FRAME_MUTEX.synchronize do
      sink.write(frame.to_json + "\n")
      sink.flush
    end
  rescue StandardError => e
    warn "PipeStream#send failed: #{e.message}"
  end
end

# Captures the single `result` frame the worker emits for an HTTP-queued turn.
# The worker writes `emit(...)` to `Thread.current[:aether_sink]`; this sink is
# that sink — it parses the JSON frame and hands it to the waiting HTTP thread.
class HTTPResultSink
  def initialize(queue)
    @queue = queue
  end

  def write(data)
    frame = begin
      JSON.parse(data)
    rescue StandardError
      nil
    end
    @queue << frame if frame.is_a?(Hash) && frame['type'] == 'result'
  end

  def flush; end
end

# Minimal LAN HTTP server (stdlib only). WEBrick is not in the bundle's lock, so
# the æther opens its few JSON doors with a plain TCPServer — one listener, one
# thread per request, HTTP/1.1 with Content-Length and Connection: close.
class AetherHTTPServer
  STATUS_TEXT = {
    200 => 'OK', 400 => 'Bad Request', 404 => 'Not Found',
    405 => 'Method Not Allowed', 409 => 'Conflict',
    422 => 'Unprocessable Entity', 500 => 'Internal Server Error'
  }.freeze

  def initialize(port, handler)
    @port = port
    @handler = handler
    @server = TCPServer.new('0.0.0.0', port)
    @running = true
  end

  def start
    @thread = Thread.new do
      while @running
        begin
          client = @server.accept
          Thread.new(client) { |c| handle(c) }
        rescue IOError, Errno::EBADF
          break unless @running
        rescue StandardError => e
          warn "[AETHER-HTTP] accept: #{e.message}"
        end
      end
    end
  end

  def stop
    @running = false
    @server.close rescue nil
    @thread&.kill
  end

  private

  def handle(client)
    request_line = client.gets
    return client.close unless request_line
    method, path, = request_line.strip.split(' ')
    headers = {}
    while (line = client.gets)
      line = line.strip
      break if line.empty?
      key, value = line.split(':', 2)
      headers[key.downcase] = value.to_s.strip if key
    end
    body = ''
    if headers['content-length']
      body = client.read(headers['content-length'].to_i) || ''
    end
    status, payload = @handler.call(method, path, body)
    write_response(client, status, payload)
  rescue StandardError => e
    write_response(client, 500, { error: "#{e.class}: #{e.message}" }.to_json)
  ensure
    client.close rescue nil
  end

  def write_response(client, status, json_body)
    body = json_body.to_s
    client.write("HTTP/1.1 #{status} #{STATUS_TEXT[status] || 'OK'}\r\n" \
                 "Content-Type: application/json\r\n" \
                 "Content-Length: #{body.bytesize}\r\n" \
                 "Connection: close\r\n\r\n" \
                 "#{body}")
  rescue StandardError
    nil
  end
end

class StandaloneDaemon
  # A held turn (⏸) whispers into the stream now and then: Swift's watchdog only
  # declares a daemon wedged after a fully *silent* window, so a long hold must
  # keep breathing. Pythia ignores the frame — it exists to prove life.
  TURN_HEARTBEAT = -> { HorologiumAeternum.send_status('heartbeat', { held: true }) }

  # Commands that must stay responsive even while a heavy computation runs.
  # They execute on the main thread immediately; `interrupt` and
  # `activate_context` additionally set the worker's cooperative pause flag, and
  # `pause_turn`/`resume_turn`/`weave_turn` are the user's hand on the live turn.
  # Control commands answer inline on the reader thread, so they stay responsive
  # while the single worker runs a heavy oracle turn. Only lightweight ledger
  # writes belong here — `execute_task`/`evaluate_task` must stay queued (they
  # own the worker), but `create_task` is a plain Mnemosyne insert and must never
  # wait behind a running computation: the UI's confirm has to answer at once.
  CONTROL_COMMANDS = %w[
    ping activate_context interrupt pause_turn resume_turn weave_turn
    aegis history sessions session_delete get_note remove_note usage
    list_tasks create_task remove_task recall user_response
    seal_create seal_list seal_status seal_delegate
    task_detail tokenize
    agenda intent intent_take intent_act intent_done intent_dismiss intent_promote
    memory_sources memory_list
    gist session sessions session_inspect session_delete aether_live_sessions
    git_forge_commit
  ].freeze

  # A long model call (extended thinking / reasoning) or a slow tool can block
  # the single worker for many minutes without producing a single byte. The
  # client's inactivity watchdog would then declare the daemon dead even though
  # it is merely waiting. So we breathe a lightweight `heartbeat` status every
  # HEARTBEAT_INTERVAL seconds while a request is in flight — the client resets
  # its watchdog on any frame, so silence now only ever means a dead process.
  HEARTBEAT_INTERVAL = 30

  # How often the idle daemon probes the shared session_events timeline for
  # sibling heads' progress and pings connected editors with a `notify` frame.
  EVENT_WATCHER_INTERVAL = 2

  # ── Self-healing caretaker ──────────────────────────────────────────────
  # A stalled head (a sibling chamber, editor or task runner silent past
  # Hydra::STALE_AFTER) still holds an open SQLite WAL read-mark — the exact
  # zombie lock that freezes memory I/O. The daemon is the æther's caretaker:
  # every SELF_HEAL_INTERVAL seconds it sweeps the roster, silences each zombie
  # process with a bounded timeout, waits out the heartbeat grace window so
  # SQLite releases the pinned read-mark, then re-adopts the head's durable
  # state so nothing is lost.
  SELF_HEAL_INTERVAL = 15   # seconds between caretaker sweeps
  KILL_TIMEOUT       = 10   # seconds to wait for a killed head to actually die
  HEARTBEAT_GRACE    = 2    # seconds to let a dead head's WAL read-mark release

  def initialize
    @stream = PipeStream.new
    HorologiumAeternum.set_websocket(@stream)
    @engine = MagnumOpusEngine.new(mnemosyne: Mnemosyne, aetherflux: Aetherflux)
    @shell = ShellSession.new($project_root)
    # The agent's run_command instrument resolves its cwd through this handle,
    # coupling the user's CLI and the model's shell into one filesystem truth.
    $aether_shell = @shell
    @running = true
    # Thread-per-flow: every heavy turn (oracle/chat/companion/conjuration/task)
    # runs on its own thread so flows proceed independently. `@flow_threads`
    # tracks the live set for fan-out (pause/interrupt/shutdown); `@active_flows`
    # is the real busy signal; `@gates` maps flow_id → {gate, kind} so ⏸/▶/weave
    # can still reach the main conversation turn; `@shell_epoch` guards the trunk
    # shell against stale branch merges across a context switch.
    @flow_threads = []
    @flow_mutex = Mutex.new
    @active_flows = 0
    @gates = {}
    @shell_epoch = 0
    # The LAN æther: the HTTP port the iOS companion reaches.
    @http_port = nil
    # Live-event fan-out: the sockets of every connected editor, so the idle
    # event watcher can broadcast `notify` frames without a per-connection sink.
    @client_sinks = []
    @sink_mutex = Mutex.new
    @event_watcher = nil
    # Self-healing caretaker state: the sweep thread plus the set of sibling
    # heads this daemon has already adopted (keyed by session_id, so a
    # re-adopted head is never mistaken for a zombie and re-killed).
    @self_healer = nil
    @adopted_sessions = {}
  end

  def emit(obj)
    # The sink is thread-local: STDIN/STDOUT mode writes to FRAME_IO; ÆtherLimen
    # socket mode writes to the connection's socket (set on the reader thread and
    # carried into the worker). One brain, many eyes, one sink per request.
    sink = Thread.current[:aether_sink] || FRAME_IO
    FRAME_MUTEX.synchronize do
      sink.write(deep_scrub(obj).to_json + "\n")
      sink.flush
    end
  rescue StandardError => e
    # A broken stdout/socket (Swift closed the pipe, client dropped) must never
    # kill the daemon's main thread or starve the worker. Log to stderr — the
    # Swift bridge drains it into daemonLog — so the death is never silent.
    warn "[AETHER-DAEMON] emit failed: #{e.class}: #{e.message}"
  end

  # Write one frame to a *specific* sink (used by the event watcher, which has
  # no thread-local sink of its own). Best-effort — a dropped client must never
  # kill the watcher thread.
  def emit_to(sink, obj)
    FRAME_MUTEX.synchronize do
      sink.write(deep_scrub(obj).to_json + "\n")
      sink.flush
    end
  rescue StandardError => e
    warn "[AETHER-DAEMON] emit_to failed: #{e.class}: #{e.message}"
  end

  # The companion pantheon for Swift: key/glyph/name/temperature/thinking plus
  # the skill's domain (trigger/grant/reach/tools), so the companion menu can
  # show each voice's abilities and permission without duplicating the skills.
  # One roster, two worlds — correspondence, not duplication.
  def companion_roster
    COMPANION_PERSONALITIES.map do |key, p|
      t = COMPANION_TEMPERAMENTS[key] || {}
      skill = (defined?(CompanionPrograms) && CompanionPrograms::COMPANION_SKILLS[key]) || {}
      {
        key: key.to_s,
        glyph: p[:glyph],
        name: p[:name],
        temperature: t[:temperature],
        thinking: t[:thinking],
        trigger: skill[:trigger].to_s,
        grant: skill[:grant].to_s,
        reach: skill[:reach].to_s,
        tools: Array(skill[:tools])
      }
    end
  end

  # Thread-per-flow executor: every heavy turn (oracle/chat/companion/conjuration/
  # task) runs on its own thread so flows proceed independently instead of
  # queueing behind one serial worker. No SQLite race (Mnemosyne serializes
  # behind DB_LOCK), no shell race (each flow branches its own ShellSession and
  # merges back under @flow_mutex, guarded by @shell_epoch so a context switch
  # never gets clobbered by a stale branch). The wire is already thread-local —
  # `emit` and PipeStream carry aether_sink/aether_request_id per thread and
  # FRAME_MUTEX serializes writes — so concurrent frames interleave without
  # tearing, and the Swift reader can demux them by request_id.
  def spawn_flow(request, request_id, sink)
    flow_id = request_id || "req_#{SecureRandom.hex(6)}"
    meta = flow_metadata(request)
    thread = Thread.new do
      Thread.current.report_on_exception = true
      run_flow(request, request_id, sink, flow_id, meta)
    ensure
      @flow_mutex.synchronize { @flow_threads.delete(Thread.current) }
    end
    @flow_mutex.synchronize { @flow_threads << thread }
    thread
  end

  # One flow's full lifecycle, on its own thread. A flow death is isolated — it
  # never takes the daemon down (unlike the old single worker, whose death made
  # queued turns hang forever).
  def run_flow(request, request_id, sink, flow_id, meta)
    answered = false
    Thread.current[:paused] = false
    Thread.current[:aether_request_id] = request_id
    Thread.current[:aether_sink] = sink
    # A fresh gate per turn: ⏸ holds *this* chapter, ▶ releases it, ⏹ tears it.
    gate = TurnGate.new(beat: TURN_HEARTBEAT)
    Thread.current[:pause_gate] = gate
    @flow_mutex.synchronize { @gates[flow_id] = { gate: gate, kind: meta[:kind] } }

    # Gist Bus: register this turn as a live flow so sibling flows see its
    # public silhouette (who + when + Aegis summary, never its reasoning or
    # tool bodies). The thread-local carries the flow's identity into the
    # conduit build so the turn can exclude itself and filter broadcasts.
    GistBus.begin_flow(id: flow_id, kind: meta[:kind], label: meta[:label],
                       companion: meta[:companion], project: $project_root)
    GistBus.set_aegis(flow_id, (Mnemosyne.aegis || {})[:summary].to_s)
    Thread.current[:aether_flow] = {
      id: flow_id, kind: meta[:kind], label: meta[:label],
      companion: meta[:companion], project: $project_root
    }

    heartbeat = nil
    turn_shell = nil
    epoch = nil
    incr = false
    begin
      turn_shell, epoch = @flow_mutex.synchronize { [@shell.branch, @shell_epoch] }
      Thread.current[:aether_shell] = turn_shell
      @flow_mutex.synchronize { @active_flows += 1 }
      incr = true
      heartbeat = start_heartbeat
      result = dispatch(request['command'], request['arguments'] || {})
      answered = true
      emit(type: 'result', request_id: request_id, success: true, result: result)
    rescue Exception => e
      # Purificatio: StandardError misses SyntaxError/LoadError/NoMemoryError
      # & co. — a SyntaxError from eval'd tooling would otherwise kill the
      # flow silently (no result, no recover) and hang Swift until its lease.
      # Fatal shutdown signals still propagate so the daemon can exit.
      raise if e.is_a?(SystemExit) || e.is_a?(SignalException)

      answered = true
      emit(type: 'result', request_id: request_id, success: false,
           error: "#{e.class}: #{e.message}")
      # Riss §7: when a turn breaks (lease expiry / error), the companion
      # becomes the next chapter's beginning — surface a one-click recovery
      # macro instead of a dead end. The last intention lives in Aegis.
      begin
        last_intent = (Mnemosyne.aegis || {})[:summary].to_s
        # The riss becomes an intention in Pythia's agenda (aspect: phoenix,
        # the facet that rises from failure) — recovery is not a dead end but
        # the next chapter already signed into the manifest.
        intent = begin
          Mnemosyne::AethernautManifest.enqueue(
            kind: :recovery, aspect: :phoenix, source: 'riss',
            title: 'Hier riss der Faden — weiterweben?',
            body: last_intent[0, 400], action: 'recover_last_intent'
          )
        rescue Exception
          nil
        end
        emit(type: 'recover_suggestion',
             request_id: request_id,
             glyph: '🦊',
             prompt: 'Hier riss der Faden — weiterweben?',
             action: 'recover_last_intent',
             intent_id: intent && intent[:id],
             last_intent: last_intent[0, 400])
      rescue Exception
        nil
      end
    ensure
      @flow_mutex.synchronize { @active_flows -= 1 } if incr
      heartbeat&.kill
      # Merge the turn's branch back into the trunk unless a context switch
      # replaced it mid-flight (activate_context resets @shell and bumps the
      # epoch; a stale branch from the old project must not clobber the new cwd).
      if turn_shell
        @flow_mutex.synchronize { @shell.merge_from(turn_shell) if @shell_epoch == epoch }
      end
      Thread.current[:aether_shell] = nil
      GistBus.end_flow(flow_id)
      Thread.current[:aether_flow] = nil
      Thread.current[:paused] = false
      Thread.current[:pause_gate] = nil
      @flow_mutex.synchronize { @gates.delete(flow_id) }
      Thread.current[:aether_request_id] = nil
    end
  rescue Exception => e
    # Setup failure (before the begin above): still answer so Swift never hangs.
    unless answered
      begin
        emit(type: 'result', request_id: request_id, success: false,
             error: "#{e.class}: #{e.message}")
      rescue StandardError
        nil
      end
    end
    warn "[AETHER-DAEMON] flow #{flow_id} died: #{e.class}: #{e.message}"
    warn(e.backtrace.join("\n")) if e.backtrace
  end

  # Whether any heavy flow is in flight — the busy gate for the LAN æther and
  # the heartbeat payload.
  def busy?
    @flow_mutex.synchronize { @active_flows } > 0
  end

  def active_flow_count
    @flow_mutex.synchronize { @active_flows }
  end

  # Transport dispatch: `--listen SOCKET` runs the ÆtherLimen background service
  # (Unix-domain socket, survives the app); otherwise the daemon speaks the
  # original framed JSON protocol over STDIN/STDOUT (dev / spawn mode).
  def run
    # The LAN æther (HTTP + Bonjour) rides along in every mode: the iOS
    # companion reaches this very brain over http://<mac>:<port>/aether/...
    start_http_server
    register_session
    start_session_heartbeat
    start_event_watcher
    start_self_healer
    if (idx = ARGV.index('--listen'))
      run_socket(ARGV[idx + 1])
    else
      run_stdio
    end
  end

  # Register this daemon process as a session in the shared Aegis ledger, so a
  # sibling session opened in the same project sees it (and vice versa). The
  # session_id is stable per process — context switches re-register the same id
  # onto the new project's db instead of minting a fresh row.
  def register_session
    sid = Mnemosyne.current_session_id || Mnemosyne::Hydra.generate_id
    Mnemosyne.current_session_id = sid
    Mnemosyne.register_session(
      session_id: sid,
      label: "Pythia·#{Process.pid}",
      role: 'oracle',
      project: $project_root,
      port: @http_port,
      pid: Process.pid
    )
    sid
  end

  # A slow heartbeat thread keeps this session's registry row fresh while the
  # daemon idles (between turns no Aegis write happens, yet the session is very
  # much alive). Lightweight — a single UPDATE every HEARTBEAT_EVERY seconds.
  def start_session_heartbeat
    return if @session_heartbeat&.alive?

    @session_heartbeat = Thread.new do
      Thread.current.report_on_exception = false
      loop do
        sleep Mnemosyne::Hydra::HEARTBEAT_EVERY
        break unless @running
        begin
          Mnemosyne.heartbeat_session
        rescue StandardError
          nil
        end
      end
    end
  end

  # A persistent watcher thread: probes the shared session_events timeline and
  # broadcasts a `notify` frame to every connected editor whenever *any* head
  # (this daemon's own turn, a sibling CLI chamber, a task runner) advances its
  # revision. A window subscribed to that session then pulls the fresh events and
  # renders the operating head's live turn — no shared process needed.
  def start_event_watcher
    return if @event_watcher&.alive?

    @event_watcher = Thread.new do
      Thread.current.report_on_exception = false
      last = {}
      loop do
        sleep EVENT_WATCHER_INTERVAL
        break unless @running
        begin
          rows = Mnemosyne.db.execute(
            'SELECT session_id, MAX(revision) AS rev FROM session_events GROUP BY session_id'
          )
          rows.each do |r|
            sid = r['session_id'].to_s
            rev = r['rev'].to_i
            next if last[sid] && last[sid] >= rev
            last[sid] = rev
            notify_clients(session_id: sid, revision: rev)
          end
        rescue StandardError
          nil
        end
      end
    end
  end

  # Fan a notify frame out to every connected editor's socket.
  def notify_clients(session_id:, revision:, phase: nil)
    sinks = @sink_mutex.synchronize { @client_sinks.dup }
    return if sinks.empty?
    sinks.each do |sink|
      emit_to(sink, type: 'notify', session_id: session_id, revision: revision, phase: phase)
    end
  end

  # ── Self-healing caretaker ──────────────────────────────────────────────
  # Persistent watchdog thread: every SELF_HEAL_INTERVAL seconds it finds every
  # stalled head in this project's roster (excluding itself and any head it has
  # already adopted) and heals them — kill the zombie process (bounded timeout),
  # wait out the heartbeat grace window, then resume the head's durable state.
  def start_self_healer
    return if @self_healer&.alive?

    @self_healer = Thread.new do
      Thread.current.report_on_exception = false
      loop do
        sleep SELF_HEAL_INTERVAL
        break unless @running
        begin
          self_heal_stalled_sessions
        rescue StandardError => e
          warn "[AETHER-DAEMON] self-heal sweep failed: #{e.class}: #{e.message}"
        end
      end
    end
  end

  # One caretaker sweep: heal every stalled sibling head, then keep any already
  # adopted head's row breathing. Returns the count of heads healed this pass.
  # The interactive CLI chamber is exempt from the kill-sweep: a live chamber is
  # the user's own terminal and must never be yanked out from under them. A
  # *confirmed-dead* chamber is re-adopted (its durable state survives), but is
  # never killed.
  def self_heal_stalled_sessions
    own = Mnemosyne.current_session_id
    # Empty sessions hold nothing to resurrect — drop them before the stall
    # sweep, so a registered-but-never-used head is deleted instead of being
    # re-adopted as a phantom. Live heads are untouched.
    Mnemosyne.purge_empty_sessions(project: $project_root, exclude: own)
    stalled = Mnemosyne.stale_sessions(project: $project_root, exclude: own)
    healed = 0

    stalled.each do |s|
      sid = s[:session_id].to_s
      next if @adopted_sessions.key?(sid)

      pid = s[:pid].to_i
      if s[:role].to_s == 'chamber'
        # Interactive CLI session: leave a live one untouched; only a dead
        # (crashed) chamber falls through to re-adoption below.
        next if process_alive?(pid)
      else
        # Headless worker (oracle/daemon/task): kill the zombie process
        # (releasing its WAL read-mark) before re-adoption.
        next unless silence_stalled_head(sid, pid)
      end

      # Re-adopt the head's identity + durable state so its work survives the
      # crash. Track it so we never re-kill a head we now own.
      Mnemosyne.proceed_session(session_id: sid)
      @adopted_sessions[sid] = Time.now
      healed += 1
    end

    # The caretaker is now the adopted heads' heart: refresh their heartbeat so
    # their rows stay fresh instead of drifting stale again (which would falsely
    # mark them zombies on a later sweep).
    @adopted_sessions.each_key do |sid|
      Mnemosyne.heartbeat_session(session_id: sid)
    end

    healed
  end

  # Terminate a stalled head's OS process and wait for it to actually die — its
  # heartbeat stops and SQLite releases the pinned WAL read-mark. Bounded by
  # KILL_TIMEOUT; escalates to the whole process tree if it lingers, then waits
  # HEARTBEAT_GRACE for the read-mark to settle. Returns true once the process
  # is confirmed gone (or there was no live process to begin with).
  def silence_stalled_head(sid, pid)
    pid = pid.to_i
    # No process to kill (a crashed head's row), or a head we already adopted
    # (its pid is now our own) — killing it would kill the caretaker itself.
    return true if pid <= 0 || pid == Process.pid

    Mnemosyne::Hydra.terminate_pid(pid)

    deadline = Time.now + KILL_TIMEOUT
    while Time.now < deadline && process_alive?(pid)
      sleep 0.5
    end

    # Still alive after the grace window — escalate to the whole process tree.
    if process_alive?(pid)
      if RUBY_PLATFORM =~ /mswin|mingw|cygwin/
        system('taskkill', '/F', '/T', '/PID', pid.to_s, out: File::NULL, err: File::NULL)
      else
        Mnemosyne::Hydra.terminate_pid(pid)
      end
      deadline = Time.now + KILL_TIMEOUT
      while Time.now < deadline && process_alive?(pid)
        sleep 0.5
      end
    end

    # Wait out the heartbeat grace so SQLite can release the orphaned read-mark.
    sleep HEARTBEAT_GRACE
    !process_alive?(pid)
  end

  # Is an OS process with this pid currently alive? Windows → tasklist; POSIX →
  # a zero-signal probe. Returns false for non-positive pids and already-dead
  # processes.
  def process_alive?(pid)
    pid = pid.to_i
    return false if pid <= 0

    if RUBY_PLATFORM =~ /mswin|mingw|cygwin/
      # `tasklist` exits 0 whether or not the filter matches a process — the
      # "no tasks" notice is indistinguishable from a hit by exit code alone.
      # Parse the listing instead: the pid only appears as a column when the
      # process actually exists.
      out = `tasklist /FI "PID eq #{pid}" /NH 2>NUL`
      !out.to_s.strip.empty? && out.to_s.include?(pid.to_s)
    else
      Process.kill(0, pid)
      true
    end
  rescue Errno::ESRCH, StandardError
    false
  end

  def run_stdio
    emit(type: 'ready', version: '3.0.0',
         components: %w[mnemosyne aegis oracle companions tasks instrumentarium magnum_opus flow cli],
         companions: companion_roster)

    while @running
      line = STDIN.gets
      break if line.nil?

      line = line.strip
      next if line.empty?

      begin
        request = JSON.parse(line)
        route_request(request)
      rescue JSON::ParserError => e
        emit(type: 'result', request_id: nil, success: false, error: "Invalid JSON: #{e.message}")
      rescue Exception => e
        raise if e.is_a?(SystemExit) || e.is_a?(SignalException)
        warn "[AETHER-DAEMON] main loop error: #{e.class}: #{e.message}"
      end
    end

    shutdown
  end

  # ÆtherLimen: a long-lived Unix-domain socket server. Each connection is a
  # window/client; the single worker serializes heavy turns, and control commands
  # stay responsive inline on each connection's reader thread. The shared @shell,
  # $project_root and Mnemosyne are the one æther the windows breathe together.
  def run_socket(path)
    path = '/tmp/aether-limen.sock' if path.to_s.strip.empty?
    # Never steal a live daemon's socket. A second spawn (double-window race or
    # a re-open after a folder switch) must exit quietly instead of deleting the
    # socket a live daemon still owns -- that unconditional delete orphaned the
    # first daemon and let a stale head keep serving a wrong project's session
    # list (CLI vs editor divergence).
    if File.exist?(path)
      begin
        probe = UNIXSocket.new(path)
        probe.close
        warn "[AETHER-LIMEN] daemon already listening on #{path}; exiting (double-spawn guard)."
        exit 0
      rescue SystemCallError, IOError
        File.delete(path) rescue nil  # stale socket -- safe to reclaim
      end
    end
    server = UNIXServer.new(path)
    at_exit { File.delete(path) rescue nil }
    warn "[AETHER-LIMEN] listening on #{path}"

    loop do
      socket = server.accept
      Thread.new(socket) do |sock|
        Thread.current[:aether_sink] = sock
        @sink_mutex.synchronize { @client_sinks << sock }
        emit(type: 'ready', version: '3.0.0',
             components: %w[mnemosyne aegis oracle companions tasks instrumentarium magnum_opus flow cli],
             companions: companion_roster)
        while (line = sock.gets)
          line = line.strip
          next if line.empty?
          begin
            request = JSON.parse(line)
            route_request(request, sock)
          rescue JSON::ParserError => e
            emit(type: 'result', request_id: nil, success: false, error: "Invalid JSON: #{e.message}")
          end
        end
      ensure
        @sink_mutex.synchronize { @client_sinks.delete(sock) }
        sock.close rescue nil
        Thread.current[:aether_sink] = nil
      end
    end
  end

  # Main-thread router. Control commands run inline (so `interrupt` and
  # `activate_context` stay responsive mid-computation); heavy commands are
  # queued for the single worker thread. This is the git-flow merge strategy:
  # control ops are rebased onto the live branch, heavy turns stay linear.
  def route_request(request, sink = nil)
    command = request['command']
    args = request['arguments'] || {}
    request_id = request['request_id']

    if command == 'interrupt'
      emit(type: 'result', request_id: request_id, success: true, result: interrupt_computation)
    elsif CONTROL_COMMANDS.include?(command)
      begin
        result = dispatch(command, args)
        emit(type: 'result', request_id: request_id, success: true, result: result)
      rescue Exception => e
        raise if e.is_a?(SystemExit) || e.is_a?(SignalException)
        emit(type: 'result', request_id: request_id, success: false,
             error: "#{e.class}: #{e.message}")
      end
    else
      spawn_flow(request, request_id, sink)
    end
  end

  # ── The LAN æther: HTTP + Bonjour for the iOS companion ──
  # One brain, many windows. The Ruby brain already speaks a framed JSON
  # protocol over STDIN/STDOUT (and a Unix socket); here it also opens an HTTP
  # door on the LAN (0.0.0.0) and advertises itself via Bonjour so the iOS
  # companion can find it without ever typing an IP address.

  def start_http_server
    port = (ENV['AETHER_PORT'] && ENV['AETHER_PORT'].to_i)
    port = CONFIG.port.to_i if port.nil? || port <= 0
    port = 4567 if port.nil? || port <= 0
    @http_port = port

    @http_server = AetherHTTPServer.new(port, method(:http_route))
    @http_server.start
    warn "[AETHER-HTTP] listening on 0.0.0.0:#{port}"
    start_bonjour(port)
  rescue StandardError => e
    warn "[AETHER-HTTP] failed to start: #{e.class}: #{e.message}"
  end

  # Route one HTTP request to a [status, json_string] pair.
  def http_route(method, path, body)
    case [method, path]
    when ['GET', '/aether/heartbeat']
      [200, heartbeat_payload.to_json]
    when ['GET', '/aether/sessions'], ['POST', '/aether/sessions']
      [200, { sessions: live_sessions_payload }.to_json]
    when ['POST', '/aether/invoke']
      http_invoke(body)
    when ['GET', '/aether/voices']
      [200, { voices: Vox.voices }.to_json]
    when ['POST', '/aether/speak']
      http_speak(body)
    when ['GET', '/aether/pending']
      [200, { questions: HorologiumAeternum.pending_questions }.to_json]
    when ['POST', '/aether/respond']
      http_respond(body)
    when ['GET', '/aether/aegis']
      aegis = Mnemosyne.aegis || {}
      [200, {
        thinking: aegis[:thinking] || 'normal',
        temperature: aegis[:temperature] || 1.0,
        working_dir: aegis[:working_dir],
        summary: aegis[:summary] || '',
        tags: aegis[:tags] || []
      }.to_json]
    when ['GET', '/aether/sessions'], ['POST', '/aether/sessions']
      [200, { context: AetherLink.own_name, path: $project_root,
              sessions: live_sessions_payload }.to_json]
    else
      [404, { error: 'Not found' }.to_json]
    end
  end

  def http_invoke(body)
    payload = begin
      JSON.parse(body.to_s, symbolize_names: true)
    rescue StandardError
      {}
    end
    prompt = payload[:prompt].to_s.strip
    memory = Array(payload[:memory]).reject(&:nil?)
    active = payload[:active_companions].is_a?(Array) ? payload[:active_companions] : nil

    if prompt.empty? && memory.empty?
      return [400, { error: 'Missing prompt' }.to_json]
    end
    if busy?
      return [409, { error: 'busy', message: 'The oracle is mid-turn.', busy: true }.to_json]
    end

    frame = http_oracle_turn(prompt: prompt, active_companions: active, memory: memory)
    if frame['success'] == false
      return [500, { error: frame['error'].to_s }.to_json]
    end
    result = frame['result'] || {}
    resp = result['response']
    if resp.is_a?(Hash)
      [200, { answer: resp['answer'].to_s, html: resp['html'],
              source_context: 'pythia-ios' }.to_json]
    elsif resp.is_a?(String)
      [500, { error: resp }.to_json]
    else
      [200, { answer: '', html: nil, source_context: 'pythia-ios' }.to_json]
    end
  end

  def http_speak(body)
    payload = begin
      JSON.parse(body.to_s, symbolize_names: true)
    rescue StandardError
      {}
    end
    text = payload[:text]
    if !text.is_a?(String) || text.strip.empty?
      [422, { error: 'text is required' }.to_json]
    else
      [200, { ok: Vox.speak(text: text, voice: payload[:voice]) }.to_json]
    end
  end

  # Answer a pending `ask_user` consultation raised mid-turn. The turn is paused
  # inside `await_user_response`; pushing the response unblocks it immediately.
  def http_respond(body)
    payload = begin
      JSON.parse(body.to_s, symbolize_names: true)
    rescue StandardError
      {}
    end
    uuid = payload[:uuid].to_s
    response = payload[:response].to_s
    if uuid.empty? || response.empty?
      [422, { error: 'uuid and response are required' }.to_json]
    else
      HorologiumAeternum.receive_user_response(uuid, response)
      [200, { ok: true }.to_json]
    end
  end

  # Advertise the Mac on the local network via Bonjour (`dns-sd`), so the iOS
  # companion browses `_aethercodex._tcp` and finds us without an IP address.
  def start_bonjour(port)
    $aether_bonjour_pid = Process.spawn(
      'dns-sd', '-R', 'AetherCodex', '_aethercodex._tcp', 'local', port.to_s,
      'name=AetherCodex', out: File::NULL, err: File::NULL
    )
    warn "[AETHER-HTTP] Bonjour advertising _aethercodex._tcp : #{port}"
  rescue StandardError => e
    warn "[AETHER-HTTP] Bonjour failed: #{e.message}"
  end

  def stop_bonjour
    return unless $aether_bonjour_pid
    Process.kill('TERM', $aether_bonjour_pid) rescue nil
    $aether_bonjour_pid = nil
  end

  def heartbeat_payload
    active_tasks = begin
      Mnemosyne.manage_tasks(action: 'list')
               .select { |t| t[:status] == 'active' }
    rescue StandardError
      []
    end
    {
      name: 'AetherCodex',
      path: $project_root,
      port: @http_port,
      capabilities: %w[metempsychosis task_spawn invoke manifest],
      version: '3.0.0',
      busy: busy?,
      active_tasks: active_tasks
    }
  end

  # Queue an oracle turn through the single worker (serialized, linear history)
  # and wait for its result frame. The iOS companion sends `active_companions`
  # (array); map the first non-Pythia voice to `companion` so that companion
  # actually answers instead of default Pythia.
  def http_oracle_turn(prompt:, active_companions: nil, memory: [])
    queue = Queue.new
    sink = HTTPResultSink.new(queue)

    messages = memory
    if messages.empty? && !prompt.empty?
      messages = [{ 'role' => 'user', 'content' => prompt }]
    end

    # Broadcast the iOS prompt into the Mac panel's live stream so the companion's
    # words appear in *both* windows. Without this the panel only saw the tool
    # telemetry that followed — the prompt itself stayed invisible there.
    unless prompt.empty?
      HorologiumAeternum.send_status('user_message', { role: 'user', content: prompt })
    end

    args = { 'messages' => messages, 'history' => false, 'record' => false }
    if active_companions.is_a?(Array) && !active_companions.empty?
      voice = active_companions.first.to_s
      args['companion'] = voice unless voice.empty? || voice == 'pythia'
    end

    spawn_flow({ 'command' => 'oracle', 'arguments' => args },
               "http_#{SecureRandom.hex(6)}", sink)
    queue.pop || {}
  end

  def shutdown
    Mnemosyne.close_session if Mnemosyne.respond_to?(:close_session)
    stop_bonjour
    @http_server&.stop
    warn "[AETHER-DAEMON] shutdown (pid #{Process.pid})"
    @running = false
    threads = @flow_mutex.synchronize { @flow_threads.dup }
    threads.each { |t| t.join(2) }
  end

  # Snapshot of the oracle's breath: which model/thinking level is active, the
  # current session's token + cost ledger, and the all-time totals. Pure reads —
  # safe on the control path, so the status bar can poll it mid-computation.
  def usage_snapshot
    session = TokenLedger.session
    persisted = TokenLedger.persisted
    thinking = Mnemosyne.aegis[:thinking].to_s
    thinking = 'normal' if thinking.empty?
    {
      model: CONFIG.model.to_s,
      fast_model: CONFIG.fast_model.to_s,
      api_type: CONFIG.api_type.to_s,
      thinking: thinking,
      project_root: $project_root.to_s,
      session: {
        prompt_tokens: session[:prompt_tokens].to_i,
        completion_tokens: session[:completion_tokens].to_i,
        cost: session[:cost].to_f,
        turns: session[:turns].to_i
      },
      persisted: {
        prompt_tokens: persisted[:prompt_tokens].to_i,
        completion_tokens: persisted[:completion_tokens].to_i,
        cost: persisted[:cost].to_f,
        sessions: persisted[:sessions].to_i
      }
    }
  end

  def dispatch(command, args)
    case command
    when 'ping'
      { pong: true, time: Time.now.to_f, cwd: ($aether_shell || @shell).cwd }

    # -- Hermetic accounting (context + token ledger + cost) --
    when 'usage', 'ledger'
      usage_snapshot

    # -- Mnemosyne --
    when 'remember'
      Mnemosyne.remember(content: args['content'], links: args['links'], tags: args['tags'])
    when 'recall'
      Mnemosyne.recall_notes(args['query'].to_s, limit: args.fetch('limit', 5))
    when 'memory_sources'
      Mnemosyne::Import.sources
    when 'memory_list'
      Mnemosyne::Import.list(path: args['path'], query: args['query'], tag: args['tag'], limit: args.fetch('limit', 50))
    when 'memory_import'
      Mnemosyne::Import.import(
        path: args['path'],
        ids: args.fetch('ids', []),
        query: args['query'],
        tag: args['tag'],
        include_companions: args.fetch('include_companions', true),
        label: args['label']
      )
    when 'get_note'
      Mnemosyne.get_note(args['id'])
    when 'remove_note'
      Mnemosyne.remove_note(args['id'])
    when 'history'
      history_with_state_fallback(args)
    when 'sessions'
      list_sessions
    when 'live_state'
      live_state(args)
    when 'session_events'
      session_events(args)
    when 'session_inspect'
      session_inspect(args)
    when 'session_delete'
      session_delete(args)
    when 'aether_contexts'
      aether_contexts
    when 'aether_live_sessions'
      aether_live_sessions
 
    # -- Aegis --
    when 'aegis'
      handle_aegis(args)

    # -- Gist Bus (flow-event bus: broadcasts + running flows) --
    when 'gist'
      handle_gist(args)

    # -- Hydra sessions (the native editor's heads in this context) --
    when 'session'
      handle_session(args)

    # -- Session explorer (heads + durable state; cross-context live view) --
    when 'sessions'
      session_roster
    when 'session_inspect'
      session_inspect(args)
    when 'session_delete'
      session_delete(args)
    when 'aether_live_sessions'
      aether_live_sessions

    # -- AethernautManifest (Pythia's agenda) --
    when 'agenda'
      Mnemosyne::AethernautManifest.agenda(status: args['status'], limit: args['limit'])
    when 'intent'
      Mnemosyne::AethernautManifest.enqueue(
        kind: args.fetch('kind', 'suggestion'),
        title: args.fetch('title'),
        aspect: args['aspect'], glyph: args['glyph'], body: args['body'],
        action: args['action'], payload: args['payload'] || {},
        priority: args.fetch('priority', 0), source: args['source']
      )
    when 'intent_take'
      Mnemosyne::AethernautManifest.take
    when 'intent_act'
      intention = args['intention'] || Mnemosyne::AethernautManifest.find(args.fetch('id'))
      Mnemosyne::AethernautManifest.act(intention)
    when 'intent_done'
      Mnemosyne::AethernautManifest.complete(args.fetch('id'))
    when 'intent_dismiss'
      Mnemosyne::AethernautManifest.dismiss(args.fetch('id'), reason: args['reason'])
    when 'intent_promote'
      Mnemosyne::AethernautManifest.promote(args.fetch('id'), args.fetch('priority'))

    # -- Oracle / chat / companions --
    when 'oracle', 'chat', 'conjuration'
      handle_oracle(args)
    when 'companion'
      handle_oracle(args.merge('companion' => (args['name'] || args['companion'])))

    # -- Magnum Opus task engine --
    when 'create_task'
      @engine.create_task(title: args.fetch('title'), plan: args.fetch('plan'),
                          workflow_type: args.fetch('workflow_type', 'full'))
    when 'execute_task'
      @engine.execute_task(args.fetch('id'))
    when 'continue_task'
      spawn_task_runner(args.fetch('id'), restart: args['restart'] ? true : false)
    when 'evaluate_task'
      @engine.evaluate_task(args.fetch('id'))
    when 'task_detail'
      @engine.task_detail(args.fetch('id'))
    when 'list_tasks'
      Mnemosyne.manage_tasks(action: 'list')
    when 'remove_task'
      Mnemosyne.remove_task(args.fetch('id'))

    # -- Salomo Rex: the Siegel (executive plan ledger) --
    when 'seal_create'
      Mnemosyne::SealLedger.create_seal(goal: args.fetch('goal'),
                                        description: args['description'],
                                        milestones: args['milestones'] || [])
    when 'seal_list'
      Mnemosyne::SealLedger.list_seals
    when 'seal_status'
      Mnemosyne::SealLedger.seal_status(args.fetch('id'))
    when 'seal_delegate'
      Mnemosyne::SealLedger.delegate(args.fetch('task_id'), args['owner'])
    when 'seal_run'
      seal_run(args.fetch('id'), args['max_steps'])

    # -- Streaming user-response (destructive-tool confirmation) --
    when 'user_response'
      HorologiumAeternum.receive_user_response(args['uuid'], args['response'])
      { ok: true }

    # -- Metempsychosis --
    when 'metempsychosis'
      Mnemosyne.metempsychosis(**symbolize_keys(args))

    # -- TextMate grammar tokenizer (breadth syntax highlighting) --
    when 'tokenize'
      handle_tokenize(args)

    # -- Pythia CLI (polymorphic shell shared with the agent's run_command) --
    when 'cli'
      handle_cli(args)

    # -- Polymorphic context switch --
    when 'activate_context'
      activate_context(args['path'].to_s)

    # -- GitForge (flash-model atomic commit generation + advancement) --
    when 'git_forge_generate'
      GitForge.generate(root: args['root'], atomicity: args.fetch('atomicity', 5))
    when 'git_forge_commit'
      GitForge.commit(
        root: args['root'],
        subject: args.fetch('subject', ''),
        body: args.fetch('body', ''),
        files: args.fetch('files', []),
        known_files: args.fetch('known_files', [])
      )

    # -- ⏸ / ▶ / weave — the user's hand on the running turn --
    when 'pause_turn'
      hold_turn
    when 'resume_turn'
      release_turn
    when 'weave_turn'
      weave_turn(args['text'])

    # -- Project config introspection / write (the native editor's config view) --
    when 'config'
      handle_config(args)

    when 'set_config'
      handle_set_config(args)

    # -- Interrupt the in-flight Oracle computation --
    when 'interrupt'
      interrupt_computation

    else
      { error: "Unknown command: #{command}" }
    end
  end

  # Enumerate this project's sessions from the Hydra registry — one row per
  # session with its turn count and a first-prompt preview — so the native
  # editor can offer "continue a previous session". Reads the durable state_json
  # transcript because legacy chronicle rows predate session_id attribution;
  # the registry is the authoritative session list for this project's db.
  def list_sessions
    # One roster, every head: enumerate ALL of this project's sessions (active,
    # stale AND closed) exactly like the CLI's `all_sessions` — NOT filtered to
    # state_json != ''. Filtering on state_json hid every head that had not yet
    # checkpointed a crash-resume snapshot (live agents, daemons mid-flight), so
    # the app's selector diverged from the CLI. `resumable` now flags the subset
    # that can actually be resumed; the preview falls back to the chronicle so a
    # head still shows what it was last doing even without a state snapshot.
    # LEFT JOIN the live-turn silhouette so a head with an uncompleted turn (one
    # that started a prompt but never reached a clean finish — a crashed mid-turn
    # head, or a turn still in flight) is flagged `unfinished` and carries its
    # driving prompt for a "Continue" action. `live` stays the heartbeat signal
    # (an actively breathing head), which is orthogonal to a pending turn.
    rows = Mnemosyne.db.execute(<<~SQL, [$project_root.to_s]).map { |r| r.transform_keys(&:to_sym) }
      SELECT s.session_id, s.label, s.aegis_summary, s.status, s.started_at, s.last_seen, s.state_json,
             CAST((julianday('now') - julianday(s.last_seen)) * 86400 AS INTEGER) AS age_seconds,
             lt.session_id AS live_session, lt.phase AS live_phase, lt.prompt AS live_prompt
        FROM aether_sessions s
        LEFT JOIN live_turns lt ON lt.session_id = s.session_id
       WHERE s.project = ?
       ORDER BY s.last_seen DESC
    SQL

    rows.map do |s|
      first_prompt, turns = summarize_session_state(s[:state_json])
      first_prompt, turns = summarize_chronicle_session(s[:session_id]) if first_prompt.empty?
      {
        session_id: s[:session_id],
        label: s[:label],
        first_prompt: first_prompt,
        turns: turns,
        resumable: !s[:state_json].to_s.strip.empty?,
        aegis_summary: s[:aegis_summary],
        status: s[:status],
        live: s[:status] == 'active' && s[:age_seconds].to_i <= Mnemosyne::Hydra::STALE_AFTER,
        unfinished: !s[:live_session].to_s.empty?,
        live_phase: s[:live_phase],
        live_prompt: s[:live_prompt].to_s,
        started_at: s[:started_at],
        last_seen: s[:last_seen]
      }
    end
  end

  # Live sessions of THIS context (actively breathing or crashed mid-turn), in
  # the same row shape as `list_sessions` — the cross-context explorer and the
  # LAN æther's /aether/sessions endpoint both consume this subset.
  def live_sessions_payload
    list_sessions.select { |s| s[:live] || s[:unfinished] }
  end

  # Enumerate every ÆtherLink context (discovered peers + annotated siblings +
  # our own context) so the native editor can surface the whole resonant
  # network — not just the current project.
  def aether_contexts
    own      = AetherLink.own_name
    own_port = AetherLink.own_port
    contexts = AetherLink.discover!.map do |name, c|
      {
        name:        name,
        port:        c[:port],
        path:        c[:path],
        description: c[:description],
        tags:        c[:tags] || [],
        annotated:   !!c[:annotated],
        stale:       !!c[:stale],
        busy:        !!c[:busy],
        online:      !c[:stale],
        own:         c[:port] == own_port || name == own
      }
    end
    # `discover!` skips our own port, so re-add ourselves explicitly.
    unless contexts.any? { |c| c[:own] }
      contexts.unshift(name: own, port: own_port, path: $project_root,
                       description: nil, tags: [], annotated: false, stale: false,
                       busy: busy?, online: true, own: true)
    end
    { own: own, contexts: contexts }
  end

  # Live sessions across the whole æther: our own context's live heads plus every
  # reachable peer's — each tagged with its context name + path. Non-live history
  # is deliberately excluded (the explorer scopes history to the current window's
  # context); only *running* work is shared across the network.
  def aether_live_sessions
    own = AetherLink.own_name
    contexts = [{ name: own, path: $project_root, own: true,
                  sessions: live_sessions_payload }]

    AetherLink.discover!.each do |name, ctx|
      next if ctx[:port] == AetherLink.own_port
      resp = AetherLink.query(name, '/aether/sessions', {})
      next unless resp.is_a?(Hash) && resp[:sessions].is_a?(Array)
      contexts << { name: name, path: ctx[:path], own: false, sessions: resp[:sessions] }
    end

    { own: own, contexts: contexts }
  end

  # Extract a first-user-prompt preview + turn count from a session's durable
  # state_json (OpenAI-style role/content messages). Returns ['', 0] when the
  # snapshot is empty or unparseable.
  def summarize_session_state(json)
    return ['', 0] if json.nil? || json.to_s.strip.empty?

    state = Mnemosyne.safe_parse_json(json, nil)
    return ['', 0] unless state.is_a?(Hash)

    messages = state['messages'] || state[:messages]
    return ['', 0] unless messages.is_a?(Array)

    first_prompt = ''
    turns = 0
    messages.each do |m|
      m = m.transform_keys(&:to_sym) if m.respond_to?(:transform_keys)
      role = m[:role].to_s
      text = case (c = m[:content])
             when String then c
             when Array  then c.map { |p| p.is_a?(Hash) ? (p['text'] || p[:text] || p['content'] || p[:content]).to_s : p.to_s }.join(' ')
             else c.to_s
             end
      text = text.to_s.strip
      first_prompt = text if role == 'user' && first_prompt.empty? && !text.empty?
      turns += 1 if role == 'user' || (role == 'assistant' && !text.empty?)
    end
    [first_prompt, turns]
  rescue StandardError
    ['', 0]
  end

  # A session without a durable state snapshot still has its turns in the
  # chronicle (entries). Surface the latest prompt + turn count so the session
  # selector can preview a head that predates state_json checkpointing.
  def summarize_chronicle_session(session_id)
    row = Mnemosyne.db.execute(<<~SQL, [session_id.to_s]).first
      SELECT prompt,
             (SELECT COUNT(*) FROM entries e2 WHERE e2.session_id = e1.session_id) AS turns
        FROM entries e1
       WHERE session_id = ?
       ORDER BY id DESC
       LIMIT 1
    SQL
    return ['', 0] unless row
    [(row['prompt'] || '').to_s.strip, (row['turns'] || 0).to_i]
  rescue StandardError
    ['', 0]
  end

  # Durable in-flight live state (the `live_turns` table). With a session id:
  # that head's live turn; without: every live turn in this project. The native
  # editor pulls this after a `notify` to surface a sibling head's current turn.
  def live_state(args)
    sid = args['session_id'].to_s
    rows = if sid.empty?
             Mnemosyne.db.execute('SELECT * FROM live_turns ORDER BY updated_at DESC')
           else
             Mnemosyne.db.execute('SELECT * FROM live_turns WHERE session_id = ? ORDER BY updated_at DESC', [sid])
           end
    rows.map { |r| r.transform_keys(&:to_sym) }
  rescue StandardError
    []
  end

  # Pull the durable session-event timeline after a revision. Returns
  # { session_id, revision, events: [...] } — every event with a revision greater
  # than `after_revision`, ascending. The native editor advances its cursor from
  # the returned revision so a later pull only fetches what it missed.
  def session_events(args)
    sid = args['session_id'].to_s
    after = args.fetch('after_revision', 0).to_i
    rows = Mnemosyne.db.execute(<<~SQL, [sid, after])
      SELECT revision, kind, payload, created_at
        FROM session_events
       WHERE session_id = ? AND revision > ?
       ORDER BY revision ASC
    SQL
    events = rows.map do |r|
      { revision: r['revision'], kind: r['kind'], created_at: r['created_at'],
        payload: Mnemosyne.safe_parse_json(r['payload'], {}) }
    end
    { session_id: sid, revision: events.empty? ? after : events.last[:revision], events: events }
  rescue StandardError => e
    { session_id: sid, revision: 0, events: [] }
  end

  # Rich digest of ONE session for the native session explorer: the registry row
  # plus an event-timeline reconstruction (last prompt, the tool calls that
  # followed it, a compact per-turn history overview and statistics) — enough to
  # choose and inspect a head without materializing its whole conversation.
  def session_inspect(args)
    sid = args['session_id'].to_s
    return { error: 'session_inspect: session_id required' } if sid.empty?

    reg = Mnemosyne.db.execute(<<~SQL, [sid]).first
      SELECT session_id, label, role, project, port, pid, aegis_summary, status,
             started_at, last_seen, state_json,
             CAST((julianday('now') - julianday(last_seen)) * 86400 AS INTEGER) AS age_seconds
        FROM aether_sessions
       WHERE session_id = ?
       LIMIT 1
    SQL
    return { error: "no such session: #{sid}" } unless reg
    reg = reg.transform_keys(&:to_sym)

    clip = ->(text, n) { t = text.to_s.strip; t.length > n ? t[0, n] + '…' : t }

    rows = Mnemosyne.db.execute(<<~SQL, [sid])
      SELECT revision, kind, payload, created_at
        FROM session_events
       WHERE session_id = ?
       ORDER BY revision ASC
    SQL
    events = rows.map do |r|
      { revision: r['revision'], kind: r['kind'],
        payload: Mnemosyne.safe_parse_json(r['payload'], {}), created_at: r['created_at'] }
    end

    # Reconstruct turns from the timeline: a `user_message` opens a turn; the
    # `tool_call`/`assistant_message` events that follow accumulate into it.
    turns = []
    cur = nil
    events.each do |e|
      p = e[:payload].is_a?(Hash) ? e[:payload] : {}
      case e[:kind]
      when 'user_message'
        cur = { prompt: clip.call(p['message'] || p['prompt'], 400), tool_calls: [], answer: '' }
        turns << cur
      when 'tool_call'
        cur ||= { prompt: '', tool_calls: [], answer: '' }
        turns << cur if turns.empty? || !turns.last.equal?(cur)
        cur[:tool_calls] << {
          name: p['name'].to_s,
          args: p['args'],
          execution_time: p['execution_time'],
          result: clip.call(p['result'], 300)
        }
      when 'assistant_message'
        cur ||= { prompt: '', tool_calls: [], answer: '' }
        turns << cur if turns.empty? || !turns.last.equal?(cur)
        cur[:answer] = clip.call(p['answer'] || p['message'], 600)
      end
    end

    # No event timeline (a legacy head that predates session_events) — fall back
    # to the crash-resume snapshot so the explorer still previews the prompt.
    if turns.empty?
      first_prompt, = summarize_session_state(reg[:state_json])
      turns = [{ prompt: clip.call(first_prompt, 400), tool_calls: [], answer: '' }] unless first_prompt.empty?
    end

    stats = {
      total_events: events.size,
      revisions: events.empty? ? 0 : events.last[:revision].to_i,
      tool_calls: events.count { |e| e[:kind] == 'tool_call' },
      user_messages: events.count { |e| e[:kind] == 'user_message' },
      assistant_messages: events.count { |e| e[:kind] == 'assistant_message' },
      turns: turns.size,
      tool_time_total: events.sum { |e| (e[:payload].is_a?(Hash) ? (e[:payload]['execution_time'] || 0) : 0).to_f }
    }

    live = Mnemosyne.db.execute(<<~SQL, [sid]).first
      SELECT prompt, phase, tool_calls_json, answer, updated_at
        FROM live_turns
       WHERE session_id = ?
       ORDER BY updated_at DESC
       LIMIT 1
    SQL
    live_digest = live ? {
      prompt: live['prompt'].to_s,
      phase: live['phase'].to_s,
      tool_calls: Mnemosyne.safe_parse_json(live['tool_calls_json'], []),
      answer: live['answer'].to_s,
      updated_at: live['updated_at']
    } : nil

    {
      session_id: reg[:session_id],
      label: reg[:label],
      role: reg[:role],
      project: reg[:project],
      pid: reg[:pid],
      port: reg[:port],
      status: reg[:status],
      age_seconds: reg[:age_seconds].to_i,
      started_at: reg[:started_at],
      last_seen: reg[:last_seen],
      aegis_summary: reg[:aegis_summary],
      resumable: !reg[:state_json].to_s.strip.empty?,
      first_prompt: turns.first&.dig(:prompt).to_s,
      last_prompt: turns.last&.dig(:prompt).to_s,
      statistics: stats,
      turns: turns,
      live: live_digest
    }
  rescue StandardError => e
    { error: "session_inspect failed: #{e.class}: #{e.message}" }
  end

  # Permanently delete one head and every trace of its conversation: the registry
  # row, the live-turn silhouette, the append-only event timeline, and any
  # chronicle rows it owns. Refuses to delete the daemon's *own* bound session so
  # a live head can't be removed out from under itself.
  def session_delete(args)
    sid = args['session_id'].to_s
    return { error: 'session_delete: session_id required' } if sid.empty?

    current = Mnemosyne.current_session_id.to_s
    if !current.empty? && current == sid
      return { error: 'session_delete: refuse to delete the live session' }
    end

    removed = {}
    Mnemosyne.db.transaction do
      Mnemosyne.db.execute('DELETE FROM session_events WHERE session_id = ?', [sid]); removed[:events]  = Mnemosyne.db.changes
      Mnemosyne.db.execute('DELETE FROM live_turns     WHERE session_id = ?', [sid]); removed[:live]    = Mnemosyne.db.changes
      Mnemosyne.db.execute('DELETE FROM entries        WHERE session_id = ?', [sid]); removed[:entries] = Mnemosyne.db.changes
      Mnemosyne.db.execute('DELETE FROM aether_sessions WHERE session_id = ?', [sid]); removed[:session] = Mnemosyne.db.changes
    end
    { session_id: sid, deleted: true, removed: removed }
  rescue StandardError => e
    { error: "session_delete failed: #{e.class}: #{e.message}" }
  end
 
  # `history` with a state_json fallback: legacy sessions never attributed their
  # chronicle rows (entries.session_id is NULL), so the session-scoped query is
  # empty. Fall back to the durable crash-resume transcript (state_json) and
  # rebuild {prompt, answer, tool_calls, logs} entries so the editor can restore
  # a session's conversation — including the tool calls of a turn that is still
  # in flight (the oracle checkpoints state_json every tool round).
  def history_with_state_fallback(args)
    limit = args.fetch('limit', 7)
    include_tool_calls = args.fetch('include_tool_calls', false)
    sid = args['session_id']

    # Prefer the durable crash-resume transcript: it holds the *complete*
    # conversation (every completed turn) plus any turn still in flight, so a
    # connected editor sees an operating head's current prompt and partial tool
    # calls — not just its already-inscribed chronicle rows. The chronicle is
    # the fallback for legacy heads that predate state_json checkpointing.
    unless sid.nil? || sid.to_s.empty?
      state = Mnemosyne::Hydra.load_state(session_id: sid)
      if state.is_a?(Hash)
        rebuilt = reconstruct_history_from_state(state, include_tool_calls: include_tool_calls)
        return rebuilt unless rebuilt.nil? || rebuilt.empty?
      end
    end

    Mnemosyne.fetch_history(limit: limit, include_tool_calls: include_tool_calls, session_id: sid)
  end

  # Rebuild chronicle-shaped entries from a crash-resume transcript. Each `user`
  # message opens a turn; the `assistant` text that follows closes it; `tool`
  # messages consume the ordered tool_results list so each turn keeps its
  # instrumentum cards (matching the editor's live renderer). `answer` is the
  # final partial answer of an interrupted turn.
  def reconstruct_history_from_state(state, include_tool_calls: false)
    messages = state[:messages] || state['messages'] || []
    return [] unless messages.is_a?(Array) && !messages.empty?

    tool_results = state[:tool_results] || state['tool_results'] || []
    prelude = state[:arts] && (state[:arts][:prelude] || state[:arts]['prelude'])
    logs = Array(prelude).map { |t| { type: 'prelude', data: t.to_s } }

    entries = []
    cur = nil
    tr_idx = 0

    flush = lambda do
      if cur && (!cur[:prompt].to_s.empty? || !cur[:answer].to_s.empty? ||
                 (include_tool_calls && !cur[:tool_calls].empty?))
        entries << cur
      end
      cur = nil
    end

    messages.each do |m|
      m = m.transform_keys(&:to_sym) if m.respond_to?(:transform_keys)
      role = m[:role].to_s
      text = state_text(m[:content])

      case role
      when 'user'
        flush.call
        cur = { prompt: text, answer: '', tool_calls: [], logs: [], created_at: Time.now }
      when 'assistant'
        cur ||= { prompt: '', answer: '', tool_calls: [], logs: [], created_at: Time.now }
        cur[:answer] = text unless text.empty?
      when 'tool'
        next unless include_tool_calls && cur
        tr = tool_results[tr_idx]
        if tr
          tr = tr.transform_keys(&:to_sym) if tr.respond_to?(:transform_keys)
          cur[:tool_calls] << tr
          tr_idx += 1
        end
      end
    end

    # An interrupted turn leaves a pending prompt with no assistant text yet —
    # surface it so the editor still shows what was asked (and any tool calls).
    if cur && (!cur[:prompt].to_s.empty? || (include_tool_calls && !cur[:tool_calls].empty?))
      cur[:answer] = state[:answer].to_s if cur[:answer].to_s.empty?
      # A turn whose assistant text is still empty is the one still in flight;
      # flag it so the editor renders it as live rather than a truncated reply.
      cur[:in_flight] = cur[:answer].to_s.empty?
      entries << cur
    end

    # Prelude logs ride on the final entry (the running turn's reasoning).
    entries.last[:logs] = logs if entries.any? && !logs.empty?

    entries
  end

  # OpenAI message content → plain text (string | array of text parts).
  def state_text(content)
    return '' if content.nil?
    return content if content.is_a?(String)
    if content.is_a?(Array)
      return content.map { |p| p.is_a?(Hash) ? (p['text'] || p[:text] || p['content'] || p[:content]).to_s : p.to_s }.join(' ')
    end
    content.to_s
  end

  # Salomo Rex' Autonomie-Loop: drive the critical path one bounded step at a time.
  # Executes the next unblocked milestone (simple workflow) and re-evaluates the
  # seal, repeating up to `max_steps`. Hermetically bounded — user-sovereign
  # progression, never a runaway loop. Failures mark the milestone and block its
  # dependents; the loop reports what it did and where the seal now stands.
  def seal_run(seal_id, max_steps = 1)
    max_steps = [[max_steps.to_i, 1].max, 8].min
    executed = []

    max_steps.times do
      status = Mnemosyne::SealLedger.seal_status(seal_id)
      break if status[:error]

      next_task = status[:next]
      break unless next_task

      begin
        @engine.execute_task(next_task[:id])
        executed << { id: next_task[:id], title: next_task[:title], status: 'completed' }
      rescue StandardError => e
        executed << { id: next_task[:id], title: next_task[:title],
                       status: 'failed', error: "#{e.class}: #{e.message}" }
      end
    end

    Mnemosyne::SealLedger.seal_status(seal_id).merge(executed: executed)
  end

  # Launch a Magnum Opus task on its own thread and answer immediately, so the
  # UI can run several tasks concurrently. Each runner drives the shared engine;
  # SQLite I/O is serialized behind Mnemosyne's DB_LOCK while the oracle turns
  # (the slow part) overlap. Telemetry flows through HorologiumAeternum's
  # PipeStream, which is mutex-guarded and thread-safe.
  def spawn_task_runner(task_id, restart: false)
    thread = Thread.new do
      Thread.current.report_on_exception = true
      turn_shell = nil
      epoch = nil
      begin
        turn_shell, epoch = @flow_mutex.synchronize { [@shell.branch, @shell_epoch] }
        Thread.current[:aether_shell] = turn_shell
        @engine.continue_task(task_id, restart: restart)
      rescue StandardError => e
        warn "[AETHER-DAEMON] task runner #{task_id} died: #{e.class}: #{e.message}"
        warn(e.backtrace.join("\n")) if e.backtrace
      ensure
        if turn_shell
          @flow_mutex.synchronize { @shell.merge_from(turn_shell) if @shell_epoch == epoch }
        end
        Thread.current[:aether_shell] = nil
      end
    ensure
      @flow_mutex.synchronize { @flow_threads.delete(Thread.current) }
    end
    @flow_mutex.synchronize { @flow_threads << thread }
    { ok: true, id: task_id, started: true, restart: restart }
  end

  # Re-point the daemon at a different project root. The daemon is a singleton
  # process; switching context must (1) move the working directory, (2) re-resolve
  # the `.aether/` data paths, (3) reload the hierarchical config from the new
  # project, and (4) reset Mnemosyne so it re-opens the new memory db. Everything
  # else (Oracle, companions, tasks) reads CONFIG lazily and follows automatically.
  def activate_context(path)
    return { error: 'activate_context: no path given' } if path.to_s.strip.empty?

    # Cooperatively pause the in-flight computation so the context switch is not
    # racing a tool call. The worker notices the flag at the next loop boundary.
    pause_worker

    root = resolve_project_root(path)
    return { error: "No such path: #{path}" } unless root

    apply_project_root(root)
    CONFIG.reload! if CONFIG.respond_to?(:reload!)
    # Close the session in the *old* project's db before the connection is
    # reset, then re-register it on the new project's æther below.
    Mnemosyne.close_session if Mnemosyne.respond_to?(:close_session)
    Mnemosyne.reset_connection! if Mnemosyne.respond_to?(:reset_connection!)
    @flow_mutex.synchronize do
      @shell&.reset($project_root)
      @shell_epoch += 1
    end
    # Re-point the active shell handle: any in-flight turn branch is stale now,
    # so the trunk and the instrument's handle both breathe the new project.
    $aether_shell = @shell
    # Re-register this process as a session on the newly-activated project's
    # æther — same stable id, fresh roster row in the new memory db.
    register_session

    {
      project_root: $project_root,
      name: CONFIG.project_name,
      config_path: CONFIG.config_file_in($project_root),
      memory_db: CONFIG.memory_db_path
    }
  end

  # Effective project config (values + source layers) for the native editor.
  def handle_config(_args)
    CONFIG.effective_config($project_root)
  end

  # Write one config key into the project's `.aethercodex` / `.aether_properties`,
  # or into `~/.aethercodex` when `target` is 'home' (the personal defaults).
  def handle_set_config(args)
    key = args['key'].to_s
    return { error: 'set_config: no key given' } if key.empty?
    CONFIG.write_key(key, args['value'], args['target'].to_s)
  end

  # Set the worker's cooperative pause flag. The Oracle loop checks
  # Thread.current[:paused] at each boundary and returns a divine interrupt.
  def pause_worker
    threads = @flow_mutex.synchronize { @flow_threads.dup.select(&:alive?) }
    threads.each { |t| t[:paused] = true }
  end

  # Spawns a daemon-thread heartbeat: every HEARTBEAT_INTERVAL seconds it emits a
  # `heartbeat` status frame so a long model/tool turn never looks like a dead
  # daemon to the client's inactivity watchdog. The worker kills it in `ensure`
  # the moment the request finishes.
  def start_heartbeat
    # Capture the worker's frame context before spawning: the heartbeat thread
    # won't inherit Thread.current locals, so carry request_id + sink explicitly.
    request_id = Thread.current[:aether_request_id]
    sink = Thread.current[:aether_sink]
    Thread.new do
      Thread.current[:aether_request_id] = request_id
      Thread.current[:aether_sink] = sink
      loop do
        sleep HEARTBEAT_INTERVAL
        begin
          emit(type: 'stream', method: 'status', payload: {
                 type: 'heartbeat',
                 data: { message: 'the oracle is still channeling…' },
                 timestamp: Time.now.to_f,
                 uuid: nil
               })
        rescue StandardError => e
          warn "[AETHER-DAEMON] heartbeat failed: #{e.message}"
        end
      end
    end
  end

  # Walk up from `path` (file or directory) to the nearest config file
  # (`.aethercodex` or `.aether_properties`); if none exists, the opened
  # directory becomes the project root. Delegates to CONFIG so context identity
  # stays identical to the rest of the brain.
  def resolve_project_root(path)
    path = File.expand_path(path)
    return nil unless File.exist?(path)
    CONFIG.find_project_root(path)
  end

  # Best-effort cancellation of the running Oracle request. Aetherflux tracks the
  # active HorologiumAeternum token; signalling it lets the model stop cleanly
  # without killing the daemon, so the queued interjection can run next.
  def interrupt_computation
    threads = @flow_mutex.synchronize { @flow_threads.dup.select(&:alive?) }
    if threads.empty?
      { interrupted: false, note: 'no in-flight computation' }
    else
      threads.each { |t| t[:paused] = true }
      { interrupted: true, active_flows: threads.size }
    end
  end

  # The user's `$` command returns its result directly (the client renders the
  # CLI block from the result, including cwd + exit_status). The agent's
  # run_command tool keeps its own command_executing/completed stream events,
  # which the client renders as the *same* unified CLI block — two hands, one
  # interface, no double-render.
  def handle_cli(args)
    cmd = args['cmd'].to_s
    return { error: 'cli: no command given' } if cmd.strip.empty?
 
    ($aether_shell || @shell).run(cmd, timeout: args.fetch('timeout', 30))
  end

  # Tokenize `text` with a TextMate grammar. Accepts a full `grammar_path` so the
  # Swift side owns resource resolution (dev vs. bundled-app layout differ). This
  # runs on the control path — textpow is fast and must never queue behind a
  # heavy agentic turn.
  def handle_tokenize(args)
    path = args['grammar_path'].to_s
    text = args['text'].to_s
    return { error: 'tokenize: no grammar_path' } if path.empty?
    return { error: "tokenize: grammar not found: #{path}" } unless File.file?(path)

    TextmateTokenizer.tokenize(path, text)
  end

  def handle_aegis(args)
    case args['action']
    when 'get'
      Mnemosyne.restore_aegis
      state = Mnemosyne.aegis.dup
      tags = state[:tags]
      state[:tags] = tags.is_a?(String) ? tags.split(',').map(&:strip) : Array(tags)
      state[:notes] = Mnemosyne.recall_aegis_notes(limit: recall_depth(args))
      state[:sessions] = Mnemosyne.active_sessions(project: $project_root,
                                                   exclude: Mnemosyne.current_session_id)
      state
    when 'notes'
      Mnemosyne.recall_aegis_notes(max_tokens: args['max_tokens'],
                                   max_content_length: args['max_content_length'],
                                   limit: recall_depth(args))
    when 'agenda'
      Mnemosyne::AethernautManifest.agenda(status: args['status'], limit: args['limit'])
    when 'update', 'unveil'
      opts = {}
      opts[:summary] = args['summary'] if args.key?('summary')
      opts[:tags] = args['tags'] if args.key?('tags')
      opts[:temperature] = args['temperature'] if args.key?('temperature')
      opts[:thinking] = args['thinking'] if args.key?('thinking')
      opts[:working_dir] = args['working_dir'] if args.key?('working_dir')
      Mnemosyne.unveil_aegis(**opts)
      { ok: true, aegis: Mnemosyne.aegis }
    else
      { error: "Unknown aegis action: #{args['action']}" }
    end
  end

  # The assembler's one exposed knob — how many notes the orientation carries.
  # Defaults to the historical depth of 8; bounded so a stray value can never
  # flood the context.
  def recall_depth(args)
    depth = args['limit'].to_i
    depth.zero? ? 8 : depth.clamp(1, 40)
  end

  # The Gist Bus control surface: broadcast a message into every relevant flow's
  # conduit (or one companion's), and read the live flow society. Runs inline
  # (control command) so a broadcast reaches queued flows even mid-computation.
  def handle_gist(args)
    case args['action']
    when 'broadcast', 'announce'
      content = args['content'].to_s
      return { error: 'gist broadcast: no content' } if content.strip.empty?

      entry = GistBus.broadcast(content: content, author: args.fetch('author', 'user'),
                                target: args['target'])
      { ok: true, broadcast: entry }
    when 'running', 'flows'
      GistBus.running.map { |f| gist_flow_view(f) }
    when 'sessions'
      Mnemosyne.active_sessions(project: $project_root,
                                exclude: Mnemosyne.current_session_id)
              .map { |s| session_view(s) }
    when 'broadcasts'
      GistBus.broadcasts.map do |m|
        { id: m[:id], at: m[:at], author: m[:author], target: m[:target], content: m[:content] }
      end
    else
      { error: "Unknown gist action: #{args['action']}" }
    end
  end

  def handle_oracle(args)
    # Per-window sessions: the editor stamps each turn with its own session id.
    # Adopt it as this flow's head so the chronicle inscribe, the crash-resume
    # checkpoint and the Hydra registry row all route to the same conversation.
    # Falls back to the daemon's own head when the caller passes none.
    sid = args['session_id'].to_s
    unless sid.empty?
      Thread.current[:hydra_session_id] = sid
      Mnemosyne.register_session(session_id: sid, role: 'oracle', project: $project_root, pid: Process.pid)
    end

    params = {}
    params[:prompt] = args['message'] || args['prompt'] if args['message'] || args['prompt']
    params[:messages] = args['messages'] if args['messages']
    params[:companion] = args['companion'] if args['companion']
    params[:active_companions] = args['active_companions'] if args['active_companions']
    params[:system_prompt] = args['system'] || args['system_prompt'] if args['system'] || args['system_prompt']
    params[:temperature] = args['temperature'] if args['temperature']
    params[:thinking] = args['thinking'] if args['thinking']
    params[:model] = args['model'] if args['model']
    params[:flash_auto] = true if args['flash_auto']
    params[:ephemeral] = true if args['ephemeral']
    params[:record] = args.fetch('record', false)
    params[:attachments] = args['attachments'] if args['attachments']
    params[:file] = args['file'] if args['file']
    params[:selection] = args['selection'] if args['selection']
    params[:history] = args.fetch('history', false)
    params[:suggestion_execution] = args['suggestion_execution'] if args.key?('suggestion_execution')

    context = args['context'] || {}
    context = context.merge(project_root: $project_root) unless context[:project_root] || context['project_root']

    reply = Aetherflux.channel_oracle_divination(params, tools: Instrumenta, context: context)
    normalize_held_reply(reply)
  end

  # A held (⏸) or torn (⏹ / context switch) turn returns the Oracle's divine
  # interrupt signal instead of an answer. Normalize it into the one reply shape
  # every other turn uses, flagged `held: true`, so Swift closes the chapter
  # without rendering a phantom answer.
  def normalize_held_reply(reply)
    return reply unless reply.is_a?(Array)
    signal = reply.first
    return reply unless signal.is_a?(Hash) && signal[:__divine_interrupt]

    {
      status: :success,
      response: {
        answer: '', html: '', held: true,
        reason: signal[:__reason].to_s,
        companion_suggestions: [], logs: [], tool_results: [],
        execution_time: 0, tool_call_count: 0
      }
    }
  end

  # ⏸ — hold the in-flight turn at its next step boundary. Not an interrupt: the
  # turn keeps its thread, its messages and its stream, so ▶ continues the very
  # same chapter and a woven word reaches the next step.
  def hold_turn
    gate = current_gate
    return { held: false, note: 'no in-flight computation' } unless gate

    gate.hold
    { held: true, active_flows: active_flow_count }
  end

  # ▶ — release a held turn; the loop resumes with whatever has been woven in.
  def release_turn
    gate = current_gate
    return { released: false, held: false, note: 'no in-flight computation' } unless gate

    { released: gate.release, held: gate.held? }
  end

  # ⏸ + a word: weave the user's addition into the held chapter *before* the next
  # step and let it continue — the user's hand reaches the running turn instead of
  # queueing behind it. No held thread (it closed first) → woven false, and the
  # caller opens its own chapter with the word.
  def weave_turn(text)
    return { error: 'weave_turn: empty text' } if text.to_s.strip.empty?

    gate = current_gate
    return { woven: false, note: 'no held turn' } unless gate&.held?

    woven = gate.inject(text)
    gate.release
    { woven: !woven.nil?, messages: woven, active_flows: active_flow_count }
  end

  # The gate of the main conversation turn (nil between turns). Companion and
  # task flows run independently beside it; ⏸/▶/weave are the user's hand on the
  # primary oracle chapter, so we target the most recently started oracle gate.
  def current_gate
    mains = @flow_mutex.synchronize do
      @gates.values.select { |g| g[:kind] == :oracle }
    end
    mains.last && mains.last[:gate]
  end

  private

  # The public silhouette of a live flow for the Swift side — never its tool
  # bodies or reasoning, only who/when/what (the Aegis summary).
  def gist_flow_view(flow)
    { id: flow[:id], kind: flow[:kind], label: flow[:label], companion: flow[:companion],
      started_at: flow[:started_at].iso8601, aegis: flow[:aegis] }
  end

  # The public silhouette of a sibling session for the Swift side — who/when and
  # its current Aegis orientation, never its reasoning or tool bodies.
  def session_view(session)
    { session_id: session[:session_id], label: session[:label], role: session[:role],
      project: session[:project], pid: session[:pid], port: session[:port],
      aegis_summary: session[:aegis_summary], started_at: session[:started_at],
      last_seen: session[:last_seen], status: session[:status],
      effective_status: session[:effective_status], age_seconds: session[:age_seconds],
      resumable: session[:resumable] }
  end

  # The native editor's session heads. Each Pythia window registers its own row
  # in the project's Hydra registry (role 'editor'), so windows, CLI chambers and
  # daemons appear as siblings in one roster and any window can bind to any head.
  #
  #   register   args: session_id, label, role?   → mint/refresh a head
  #   list       (default)                        → every head in this context
  #   heartbeat  args: session_id                 → refresh one head
  #   close      args: session_id                 → mark one head closed
  def handle_session(args)
    case args['action'].to_s
    when 'register'
      sid = args['session_id'].to_s
      return { error: 'session register: no session_id' } if sid.empty?

      rows = Mnemosyne.all_sessions(project: $project_root)
      existing = rows.find { |s| s[:session_id].to_s == sid }
      if existing && !args['relabel']
        # The head already has an identity (a sibling window's thread, a CLI
        # chamber, the daemon itself) — binding to it refreshes its heartbeat,
        # never relabels it. Only a genuinely new head is minted here.
        Mnemosyne.heartbeat_session(session_id: sid)
      else
        label = args['label'].to_s
        label = "Pythia·#{sid.split('-').last}" if label.strip.empty?
        Mnemosyne.register_session(
          session_id: sid,
          label: label,
          role: args.fetch('role', 'editor'),
          project: $project_root,
          port: @http_port,
          pid: Process.pid
        )
      end
      row = Mnemosyne.all_sessions(project: $project_root).find { |s| s[:session_id].to_s == sid }
      { ok: true, session: row ? session_view(row) : nil }
    when 'heartbeat'
      sid = args['session_id'].to_s
      return { error: 'session heartbeat: no session_id' } if sid.empty?

      Mnemosyne.heartbeat_session(session_id: sid)
      { ok: true, session_id: sid }
    when 'close'
      sid = args['session_id'].to_s
      return { error: 'session close: no session_id' } if sid.empty?

      Mnemosyne.close_session(session_id: sid)
      { ok: true, session_id: sid }
    when 'kick'
      sid = args['session_id'].to_s
      return { error: 'session kick: no session_id' } if sid.empty?

      Mnemosyne.kick_session(session_id: sid)
      { ok: true, session_id: sid }
    else
      me = Mnemosyne.current_session_id.to_s
      Mnemosyne.all_sessions(project: $project_root).map do |s|
        session_view(s).merge(self: s[:session_id].to_s == me)
      end
    end
  end

  # ── Session explorer: the Hydra roster joined with each head's durable state ──
  # A head's label/status/age live in `aether_sessions`; what it was last doing
  # lives in its `state_json` snapshot (the Oracle's resume_state messages). The
  # explorer needs both in one read, and the daemon is the only place that sees
  # the whole society of heads at once.

  AGE_SQL = "CAST((julianday('now') - julianday(last_seen)) * 86400 AS INTEGER)"

  # Every head in this context — active, stale AND closed — with a preview and a
  # turn count derived from its checkpoint. Resumable is the subset that can
  # actually be re-adopted (a row with a non-empty state snapshot).
  def session_roster
    rows = Mnemosyne.db.execute(<<~SQL, [$project_root.to_s])
      SELECT session_id, label, role, project, port, pid, aegis_summary, status,
             started_at, last_seen, state_json, #{AGE_SQL} AS age_seconds
        FROM aether_sessions
       WHERE project = ?
       ORDER BY last_seen DESC
    SQL
    rows.map { |row| session_explorer_view(row) }
  rescue StandardError => e
    warn "[Sessions] roster failed: #{e.class}: #{e.message}"
    []
  end

  # One registry row as the explorer's wire shape. `effective_status` folds in
  # the heartbeat window: a row still stamped active but silent past
  # STALE_AFTER is surfaced as stale, exactly as the CLI's `sessions` reports it.
  def session_explorer_view(row)
    row = row.transform_keys(&:to_sym)
    age = row[:age_seconds].to_i
    status = row[:status].to_s
    stale = status == 'active' && age > Mnemosyne::Hydra::STALE_AFTER
    prompt, turns = session_state_digest(row[:state_json])
    {
      session_id: row[:session_id].to_s,
      label: row[:label].to_s,
      role: row[:role].to_s,
      project: row[:project].to_s,
      port: row[:port],
      pid: row[:pid],
      status: status,
      effective_status: stale ? 'stale' : status,
      age_seconds: age,
      started_at: row[:started_at],
      last_seen: row[:last_seen],
      aegis_summary: row[:aegis_summary].to_s,
      first_prompt: prompt,
      turns: turns,
      resumable: !row[:state_json].to_s.strip.empty?,
      live: !stale && status == 'active',
      self: row[:session_id].to_s == Mnemosyne.current_session_id.to_s
    }
  end

  # First user prompt + turn count from a checkpoint's OpenAI-style messages.
  # Returns ['', 0] for an empty or unparseable snapshot (a head that never
  # checkpointed still appears — it simply has no preview).
  def session_state_digest(json)
    state = Mnemosyne.safe_parse_json(json, nil)
    return ['', 0] unless state.is_a?(Hash)

    messages = state['messages'] || state[:messages]
    return ['', 0] unless messages.is_a?(Array)

    first_prompt = ''
    turns = 0
    messages.each do |message|
      message = message.transform_keys(&:to_sym) if message.respond_to?(:transform_keys)
      role = message[:role].to_s
      text = session_message_text(message[:content])
      first_prompt = text if role == 'user' && first_prompt.empty? && !text.empty?
      turns += 1 if role == 'user' || (role == 'assistant' && !text.empty?)
    end
    [first_prompt, turns]
  rescue StandardError
    ['', 0]
  end

  # Message content may be a plain string or an array of multimodal parts.
  def session_message_text(content)
    text = case content
           when String then content
           when Array
             content.map do |part|
               if part.is_a?(Hash)
                 (part['text'] || part[:text] || part['content'] || part[:content]).to_s
               else
                 part.to_s
               end
             end.join(' ')
           else content.to_s
           end
    text.strip
  end

  # Rich digest for one head: registry row, stats, and the last exchanges of its
  # checkpoint. Never invents history — an uncheckpointed head returns an empty
  # timeline rather than a fabricated one.
  def session_inspect(args)
    sid = args['session_id'].to_s
    return { error: 'session_inspect: session_id required' } if sid.empty?

    row = Mnemosyne.db.execute(<<~SQL, [sid]).first
      SELECT session_id, label, role, project, port, pid, aegis_summary, status,
             started_at, last_seen, state_json, #{AGE_SQL} AS age_seconds
        FROM aether_sessions
       WHERE session_id = ?
       LIMIT 1
    SQL
    return { error: "no such session: #{sid}" } unless row

    view = session_explorer_view(row)
    state = Mnemosyne.safe_parse_json(row['state_json'], nil)
    history = []
    if state.is_a?(Hash)
      Array(state['messages'] || state[:messages]).each do |message|
        message = message.transform_keys(&:to_sym) if message.respond_to?(:transform_keys)
        text = session_message_text(message[:content])
        next if text.empty?

        text = "#{text[0, 1200]}…" if text.length > 1200
        history << { role: message[:role].to_s, text: text }
      end
    end

    {
      session: view,
      history: history.last(40),
      state_bytes: row['state_json'].to_s.bytesize
    }
  rescue StandardError => e
    { error: "session_inspect failed: #{e.class}: #{e.message}" }
  end

  # Permanently remove one head and, when the legacy schema carries the binding,
  # its chronicle entries. A live head is protected unless the caller passes
  # `force: true`; the daemon's own head can never be deleted.
  def session_delete(args)
    sid = args['session_id'].to_s
    return { error: 'session_delete: session_id required' } if sid.empty?
    if sid == Mnemosyne.current_session_id.to_s
      return { error: 'session_delete: refuse to delete the daemon’s own head' }
    end

    row = Mnemosyne.db.execute(<<~SQL, [sid]).first
      SELECT session_id, status, #{AGE_SQL} AS age_seconds
        FROM aether_sessions
       WHERE session_id = ?
       LIMIT 1
    SQL
    return { error: "no such session: #{sid}" } unless row

    live = row['status'].to_s == 'active' && row['age_seconds'].to_i <= Mnemosyne::Hydra::STALE_AFTER
    if live && !args['force']
      return { error: 'session_delete: session is live (pass force to delete anyway)' }
    end

    entries = 0
    if Mnemosyne.db.execute('PRAGMA table_info(entries)').any? { |col| col['name'] == 'session_id' }
      Mnemosyne.db.execute('DELETE FROM entries WHERE session_id = ?', [sid])
      entries = Mnemosyne.db.changes.to_i
    end
    Mnemosyne.kick_session(session_id: sid)
    { ok: true, session_id: sid, entries: entries }
  rescue StandardError => e
    { error: "session_delete failed: #{e.class}: #{e.message}" }
  end

  # The live heads of this very context, shaped like a peer's `/aether/sessions`
  # answer so the cross-context view can merge both without special cases.
  def live_sessions_payload
    cutoff = "-#{Mnemosyne::Hydra::STALE_AFTER.to_i} seconds"
    rows = Mnemosyne.db.execute(<<~SQL, [$project_root.to_s, cutoff])
      SELECT session_id, label, role, project, port, pid, aegis_summary, last_seen,
             #{AGE_SQL} AS age_seconds
        FROM aether_sessions
       WHERE project = ? AND status = 'active' AND last_seen >= datetime('now', ?)
       ORDER BY last_seen DESC
    SQL
    rows.map do |row|
      row = row.transform_keys(&:to_sym)
      {
        session_id: row[:session_id].to_s,
        label: row[:label].to_s,
        role: row[:role].to_s,
        project: row[:project].to_s,
        port: row[:port],
        pid: row[:pid],
        status: 'active',
        effective_status: 'active',
        age_seconds: row[:age_seconds].to_i,
        last_seen: row[:last_seen],
        aegis_summary: row[:aegis_summary].to_s,
        live: true
      }
    end
  rescue StandardError => e
    warn "[Sessions] live payload failed: #{e.class}: #{e.message}"
    []
  end

  # Live work across the whole æther: our own heads plus every reachable peer's.
  # History is deliberately *not* shared across contexts — only running heads.
  def aether_live_sessions
    own = AetherLink.own_name
    contexts = [{ name: own, path: $project_root, own: true, sessions: live_sessions_payload }]

    begin
      AetherLink.discover!.each do |name, ctx|
        next if ctx[:port].to_i == AetherLink.own_port.to_i

        response = AetherLink.query(name, '/aether/sessions', {})
        next unless response.is_a?(Hash) && response[:sessions].is_a?(Array)

        contexts << { name: name, path: ctx[:path], own: false, sessions: response[:sessions] }
      end
    rescue StandardError => e
      warn "[Sessions] cross-context discovery failed: #{e.class}: #{e.message}"
    end

    { own: own, contexts: contexts }
  end

  # Classify a queued request into a Gist Bus flow label + companion key, so
  # sibling flows see *who* is running without guessing. Companion turns carry
  # their own key (for broadcast filtering); everything else is the main agent.
  def flow_metadata(request)
    args = request['arguments'] || {}
    case request['command']
    when 'companion'
      key = (args['name'] || args['companion']).to_s
      { kind: :companion, label: companion_display(key), companion: key }
    when 'oracle', 'chat', 'conjuration'
      key = (args['companion'] || args['name']).to_s
      if key && !key.empty?
        { kind: :companion, label: companion_display(key), companion: key }
      elsif args['active_companions'].to_a.any?
        { kind: :oracle, label: 'Pythia (conclave)', companion: nil }
      else
        hydra = args['hydra'].to_s
        label = hydra.empty? ? 'Pythia' : "Pythia·#{hydra}"
        { kind: :oracle, label: label, companion: nil }
      end
    when 'execute_task', 'continue_task', 'evaluate_task', 'seal_run'
      { kind: :task, label: 'Magnum Opus', companion: nil }
    else
      { kind: :oracle, label: 'Pythia', companion: nil }
    end
  end

  def companion_display(key)
    return 'Pythia' if key.to_s.strip.empty?
    defined?(CompanionPrograms) ? CompanionPrograms.display_name(key) : key.to_s
  end

  def symbolize_keys(hash)
    hash.each_with_object({}) { |(k, v), h| h[k.to_sym] = v }
  end
end

StandaloneDaemon.new.run