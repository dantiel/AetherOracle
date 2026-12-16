#!/usr/bin/env ruby
# frozen_string_literal: true

# = ÆtherCodex CLI — Console-first Hermetic Programming Oracle
#
# Subcommands:
#   chamber           Enter the Dialog-Kammer (polymorphic, interactive REPL)
#   ask "prompt"      Direct AI query (stdin pipe supported, markdown output)
#   server            Start web server (TextMate UI)
#   config            Show configuration info
#   task <action>     Task management (list, show, create, execute)
#   (no args)         Enter the Dialog-Kammer

require 'json'
require 'optparse'
require_relative '../lib/aetheroracle/version' unless defined?(AetherOracle::VERSION)
require_relative 'config'
require_relative 'oracle/oracle'
require_relative 'oracle/terminal_stream'
require_relative 'oracle/terminal_markdown'
require_relative 'oracle/chamber'
require_relative 'oracle/toolbelt'
require_relative 'oracle/coniunctio'
require_relative 'oracle/aetherflux'
require_relative 'instrumentarium/instrumenta'
require_relative 'instrumentarium/prima_materia'
require_relative 'mnemosyne/mnemosyne'
require_relative 'magnum_opus/magnum_opus_engine'
require_relative 'oracle/git_forge'
require_relative 'aether_link'

class ÆtherCodexCLI
  def initialize
    @options = {}
    @tools = Instrumenta
    @history = []
  end

  def run
    command = ARGV.shift

    case command
    when 'ask'                         then ask_mode
    when 'chamber', 'dialog', 'talk'   then chamber_mode
    when 'server'                      then server_mode
    when 'atlas', '--atlas', 'map'     then atlas_mode
    when 'config'                      then config_mode
    when 'context'                     then context_mode
    when 'task'                        then task_mode
    when 'agenda'                      then agenda_mode
    when 'intent'                      then intent_mode
    when 'logs'                        then logs_mode
    when 'repl'                        then chamber_mode
    when 'veil'                        then veil_mode
    when 'hydra'                       then hydra_mode
    when 'forge', 'git-forge', 'gitforge' then forge_mode
    when 'cloud'                       then cloud_mode
    when 'read', 'cat', 'inspect', 'ov', 'write', 'new', 'mv', 'rename',
         'files', 'ast', 'grep', 'notes', 'mem', 'note', 'history', 'hist',
         'search', 'find', 'aegis', 'sessions', 'seal', 'seals',
         'git-forge', 'forge'
      toolbelt_mode(command)
    when 'help', '-h', '--help'        then print_help
    when 'version', '-v', '--version'  then print_version
    when nil                           then chamber_mode
    else
      ARGV.unshift(command) if command
      chamber_mode
    end
  end

  private

  # The developer toolbelt mirrors the agent's own instruments (read_file,
  # file_overview, create_file, recall_notes, the SealLedger, AST search …) as
  # first-class CLI commands, so the terminal becomes the agent's twin.
  def toolbelt_mode(command)
    Toolbelt.run(command, ARGV)
  end

  def ask_mode
    prompt = ARGV.join(' ').strip
    prompt = STDIN.read.strip if prompt.empty? && !STDIN.tty?

    if prompt.empty?
      puts "Usage: ÆtherCodex ask \"your question\""
      puts "   or: echo \"question\" | ÆtherCodex ask"
      exit 1
    end

    # Parse --file options
    files = []
    args = prompt.split
    while (idx = args.index('--file') || args.index('-f'))
      args.delete_at(idx)
      files << args.delete_at(idx)
    end
    prompt = args.join(' ')

    interactive = $stdin.tty? && $stdout.tty?
    terminal_stream = interactive ? TerminalStream.new : nil
    tools = interactive ? @tools : @tools.reject(:ask_user)
    context = Coniunctio.build(files: files)
    previous_stream = Thread.current[:aether_terminal_stream]
    Thread.current[:aether_terminal_stream] = terminal_stream
    begin
      started = Time.now
      answer, arts, tool_results = Oracle.divination(prompt, context, tools:, stream: terminal_stream) do |name, args, tool_ctx|
        tools.handle(tool: name, args:, context: tool_ctx)
      end
      if interactive
        puts ÆtherTerminalMarkdown.render(answer, theme: theme_from_env)
      else
        puts answer
      end
      # Every oracle usage is inscribed into Mnemosyne's persistent Chronicle --
      # the CLI is its own frontend, so there is no record flag to wait for.
      Mnemosyne.inscribe({ prompt: prompt, attachments: files.map { |f| { file: f } } },
                         answer: answer, tool_calls: tool_results,
                         tool_call_count: Array(tool_results).size,
                         execution_time: (Time.now - started).round(3))
    ensure
      Thread.current[:aether_terminal_stream] = previous_stream
    end
  end

  def server_mode
    puts "Starting server..."
    require_relative 'limen'
    Limen.start
  end

  def config_mode
    puts "=== ÆtherCodex Configuration ==="
    puts "Model: #{CONFIG.model}"
    puts "API type: #{CONFIG.api_type}"
    puts "Flash model: #{CONFIG.fast_model}"
    puts "API Key: #{CONFIG.api_key.to_s[0..8]}..." if CONFIG.api_key
    puts "Memory DB: #{CONFIG.memory_db_path}"
    puts "Project Root: #{CONFIG.project_root}"
    puts "Config Sources: #{CONFIG.debug_info[:config_sources]}"
  end

  # Atlas, the cartographer's landing strip. Four rites, one command:
  #   atlas            incremental sync — delta-compare against the previous
  #                    sighting (fingerprint + git), re-sound only what
  #                    changed, weave delta fragments, re-mint the map and
  #                    promote sync-hotspots (Ouroboros). First run on an
  #                    empty DB falls back to a full sounding.
  #   atlas view       pure read of the cached map notes (fastest, no writes)
  #   atlas full       full re-sounding: wipe the corpus graph + tokens and
  #                    re-walk the whole repo (also `sound` / `rescan`)
  #   atlas promote    force the Ouroboros promotion ladder (fragment -> note)
  def atlas_mode
    sub = ARGV.shift
    case sub
    when 'view', 'print'
      print_atlas(Mnemosyne.atlas_view)
    when 'full', 'sound', 'rescan'
      run_full_sound
    when 'promote'
      run_promote
    else
      ARGV.unshift(sub) if sub
      run_atlas_sync
    end
  end

  # Incremental rite: compare the living tree against the last sighting,
  # re-index only touched files, weave the change into the cascade
  # (fragments + map + promotion), then print the living map.
  def run_atlas_sync
    report = Mnemosyne.corpus_sync!
    if report.key?(:added)
      added = report[:added] || []
      changed = report[:changed] || []
      removed = report[:removed] || []
      puts "⬡ Atlas sync — #{report[:files]} files: +#{added.size} added, ~#{changed.size} changed, " \
           "-#{removed.size} removed, #{report[:unchanged]} unchanged"
      puts "   (git-assisted: #{report[:git]} path(s) — last sync #{report[:synced_at]})"
      print_delta('added', added)
      print_delta('changed', changed)
      print_delta('removed', removed.map { |i| i.is_a?(Hash) ? i[:rel] : i })
      print_woven(report[:fragments])
    else
      puts "⬡ Atlas (first run) — full sounding: #{report[:files]} files, " \
           "#{report[:nodes]} nodes, #{report[:edges]} edges"
      print_woven(report[:maps])
    end
    print_atlas(Mnemosyne.atlas_view)
  end

  def run_full_sound
    puts '⬡ Full re-sounding — wiping the corpus graph and re-walking the repo…'
    report = Mnemosyne.corpus_sound!
    puts "⬡ Corpus: #{report[:files]} files, #{report[:nodes]} nodes, #{report[:edges]} edges"
    print_woven(report[:maps])
    print_atlas(Mnemosyne.atlas_view)
  end

  def run_promote
    n = Mnemosyne.ouroboros_promote!
    puts n.positive? ? "⬡ Promoted #{n} sync-hotspot path(s) into durable notes." \
                     : '⬡ Nothing to promote — no path glowed past the threshold.'
  end

  def print_delta(label, entries)
    entries.each do |e|
      rel = e.is_a?(Hash) ? e[:rel] : e.to_s
      symbols = e.is_a?(Hash) && e[:symbols] ? " (#{e[:symbols]} symbols)" : ''
      puts "   #{label == 'removed' ? '-' : '+'} #{rel}#{symbols}"
    end
  end

  # The woven report from Atlas.weave! nests map! counts under :notes, so
  # unpack both shapes (a bare Integer for a no-op map, or the map! hash).
  def print_woven(woven)
    return unless woven.is_a?(Hash)

    frags = woven[:fragments].to_i
    notes_h = woven[:notes]
    map_notes = notes_h.is_a?(Hash) ? notes_h[:notes].to_i : notes_h.to_i
    removed_maps = notes_h.is_a?(Hash) ? notes_h[:removed_maps].to_i : 0
    flash_used = notes_h.is_a?(Hash) && notes_h[:flash]
    promoted = woven[:promoted].to_i
    bits = []
    bits << "#{frags} delta fragment(s)" if frags.positive?
    bits << "#{map_notes} map note(s) re-minted" if map_notes.positive?
    bits << "#{removed_maps} stale map note(s) excised" if removed_maps.positive?
    bits << 'kopist (flash) wrote the one-liners' if flash_used
    bits << "#{promoted} promoted" if promoted.positive?
    puts "   ⬡ woven: #{bits.join(', ')}" if bits.any?
  end

  def print_atlas(view)
    overview = view[:overview]
    areas = view[:areas] || []
    if overview.nil? && areas.empty?
      puts '⬡ No source files found to map.'
      return
    end
    puts overview
    areas.each { |area| puts "⬡ #{area}" }
  end

  def context_mode
    action = ARGV.shift || 'show'

    case action
    when 'show', 'info', 'status' then context_show
    when 'init', 'create'          then context_create
    when 'list', 'ls'              then context_list
    else
      puts "Unknown context action: #{action}"
      puts 'Available: show | init [name] [--path DIR] | list'
      exit 1
    end
  end

  # AetherCloud — premium hosted contexts. `link` registers a remote HTTPS
  # daemon (any AetherDaemon behind a gateway) as an annotated peer; `invoke`
  # routes a turn to it over the WAN; `list` shows the remote roster.
  def cloud_mode
    action = ARGV.shift || 'list'

    case action
    when 'link', 'add'          then cloud_link
    when 'list', 'status', 'ls' then cloud_list
    when 'invoke', 'ask'        then cloud_invoke
    when 'unlink', 'rm', 'del'  then cloud_unlink
    else
      puts "Unknown cloud action: #{action}"
      puts 'Available: link <name> <url> [token] | list | invoke <name> "prompt" | unlink <name>'
      exit 1
    end
  end

  def cloud_link
    name  = ARGV.shift
    url   = ARGV.shift
    token = ARGV.shift

    if name.to_s.strip.empty? || url.to_s.strip.empty?
      puts 'Usage: aether cloud link <name> <https-url> [token]'
      puts '  url must point at the daemon root (e.g. https://proj.aethercloud.example).'
      exit 1
    end

    url = url.strip.sub(%r{/+$}, '')
    unless url.start_with?('https://', 'http://')
      puts "Invalid url (must be https:// or http://): #{url}"
      exit 1
    end

    entry = (CONFIG.contexts[name] || {}).merge(url: url, description: 'AetherCloud (remote)')
    entry.delete(:port)
    entry[:token] = token.strip unless token.to_s.strip.empty?

    result = CONFIG.write_contexts(CONFIG.contexts.merge(name => entry))
    puts "Linked cloud context '#{name}' → #{url}"
    puts "  written to #{result[:path]}"
    puts "  test: aether cloud invoke #{name} \"ping\""
  end

  def cloud_list
    contexts = CONFIG.contexts.select { |_n, c| c[:url] && !c[:url].to_s.empty? }

    if contexts.empty?
      puts 'No cloud (remote) contexts linked.'
      puts '  link one: aether cloud link <name> <https-url> [token]'
      return
    end

    puts format('%-20s %-12s %s', 'NAME', 'AUTH', 'URL')
    puts '-' * 72
    contexts.each do |name, c|
      auth = c[:token] || (c[:token_env] ? "$#{c[:token_env]}" : '-')
      puts format('%-20s %-12s %s', name, auth, c[:url])
    end
  end

  def cloud_unlink
    name = ARGV.shift
    contexts = CONFIG.contexts.dup

    if contexts.delete(name)
      CONFIG.write_contexts(contexts)
      puts "Unlinked cloud context '#{name}'."
    else
      puts "No cloud context named '#{name}'."
      exit 1
    end
  end

  def cloud_invoke
    name = ARGV.shift
    prompt = ARGV.join(' ').strip
    prompt = $stdin.read.strip if prompt.empty? && !$stdin.tty?

    if name.to_s.strip.empty? || prompt.empty?
      puts 'Usage: aether cloud invoke <name> "prompt"'
      exit 1
    end

    result = AetherLink.invoke(name, prompt: prompt)
    if result[:ok]
      puts result[:answer] || result[:html] || '(no answer)'
    else
      warn "Invoke failed: #{result[:error] || 'unreachable'}"
      exit 1
    end
  end

  def context_show
    root = CONFIG.project_root
    cfg = CONFIG.config_file_in(root) || File.join(root, '.aethercodex')
    mem = CONFIG.memory_db_path

    puts '=== Æther Context ==='
    puts "Name:      #{CONFIG.project_name}"
    puts "Root:      #{root}  #{File.exist?(root) ? '' : '(MISSING)'}"
    puts "Config:    #{File.exist?(cfg) ? cfg : "#{cfg} (none — init with: aether context init)"}"
    puts "Data dir:  #{CONFIG.tm_ai_dir}"
    puts "Memory DB: #{mem}  #{File.exist?(mem) ? '' : '(empty)'}"
    puts "Source:    #{config_source_label}"
  end

  # A context IS the presence of a `.aethercodex` config file. `init` only
  # materializes that file; from then on every `aether` invocation in this
  # directory (or any subdirectory) derives the context automatically.
  def context_create
    name, target = parse_context_create_args

    FileUtils.mkdir_p(target)
    cfg_path = File.join(target, '.aethercodex')

    existing = {}
    if File.exist?(cfg_path)
      begin
        existing = YAML.load_file(cfg_path) || {}
      rescue StandardError
        existing = {}
      end
    end
    existing = {} unless existing.is_a?(Hash)

    resolved_name = name.to_s.strip
    resolved_name = File.basename(File.expand_path(target)) if resolved_name.empty?
    existing['name'] = resolved_name

    File.write(cfg_path, existing.to_yaml)
    CONFIG.reload! if CONFIG.respond_to?(:reload!)

    puts 'Context materialized:'
    puts "  name:   #{resolved_name}"
    puts "  root:   #{File.expand_path(target)}"
    puts "  config: #{cfg_path}"
    puts
    puts 'This directory (and any subdirectory) now resolves as a context.'
    puts '  aether context   # show it'
  end

  def context_list
    found = discover_contexts

    if found.empty?
      puts 'No .aethercodex contexts found.'
      puts 'Init one with: aether context init [name]'
      return
    end

    found.each do |cfg|
      root = File.dirname(cfg)
      name = read_context_name(cfg) || File.basename(root)
      marker = File.expand_path(root) == File.expand_path(CONFIG.project_root) ? ' *' : ''
      puts "  #{name}  →  #{root}#{marker}"
    end
    puts '  (* = current)'
  end

  # Walk up from the working directory collecting the context chain, then add
  # the home context and any config in immediate home subdirectories.
  def discover_contexts
    found = {}

    current = Pathname.new(File.expand_path(Dir.pwd))
    while current != current.parent
      cfg = CONFIG.config_file_in(current.to_s)
      found[cfg] = true if cfg
      current = current.parent
    end

    home = File.expand_path(Dir.home)
    home_cfg = CONFIG.config_file_in(home)
    found[home_cfg] = true if home_cfg
    Dir[File.join(home, '*')].each do |entry|
      next unless File.directory?(entry)
      next if File.basename(entry).start_with?('.')
      cfg = CONFIG.config_file_in(entry)
      found[cfg] = true if cfg
    end

    found.keys
  end

  def read_context_name(cfg)
    CONFIG.load_config_file(cfg)[:name]
  rescue StandardError
    nil
  end

  def config_source_label
    if CONFIG.loaded_from_project?
      'project (.aethercodex)'
    elsif CONFIG.loaded_from_home?
      'home (~/.aethercodex)'
    elsif CONFIG.loaded_from_bundle?
      'bundle'
    else
      'defaults'
    end
  end

  def parse_context_create_args
    name = nil
    target = Dir.pwd
    args = ARGV.dup

    %w[--path -p].each do |flag|
      i = args.index(flag)
      next unless i
      val = args[i + 1]
      target = val if val && !val.start_with?('-')
      args.delete_at(i + 1) if val
      args.delete_at(i)
    end

    name = args.first unless args.empty?
    [name, File.expand_path(target)]
  end

  def veil_mode
    require_relative 'aether_veil'
    exit AetherVeil.run(ARGV)
  end

  def task_mode
    action = ARGV.shift || 'list'

    case action
    when 'list'
      tasks = Mnemosyne.manage_tasks(action: :list)
      if tasks.empty?
        puts "No tasks found."
      else
        tasks.each do |t|
          status = t[:status] || 'unknown'
          puts "[#{status}] ##{t[:id]}: #{t[:title]}"
        end
      end
    when 'show'
      id = ARGV.shift
      task = Mnemosyne.get_task(id.to_i)
      if task
        puts "Task ##{task[:id]}: #{task[:title]}"
        puts "Status: #{task[:status]}"
        puts "Plan: #{task[:plan]}"
        if task[:step_results]
          puts "Steps:"
          JSON.parse(task[:step_results]).each { |k, v| puts "  #{k}: #{v.to_s[0..100]}" }
        end
      else
        puts "Task ##{id} not found."
      end
    when 'create'
      title = ARGV.shift || 'Untitled Task'
      plan = ARGV.join(' ')
      result = Mnemosyne.create_task(title: title, plan: plan)
      puts "Created task ##{result[:id]}"
    when 'execute'
      id = ARGV.shift
      if id
        Mnemosyne.manage_tasks(action: :activate, id: id.to_i)
        puts "Activated task ##{id}. Use MagnumOpusEngine.execute_task(#{id}) for full execution."
      else
        puts "Usage: ÆtherCodex task execute <id>"
      end
    else
      puts "Unknown task action: #{action}"
      puts "Available: list, show <id>, create <title> [plan], execute <id>"
    end
  end

  def agenda_mode
    items = Mnemosyne.agenda
    if items.empty?
      puts "The Aethernaut's Manifest is empty — the course is clear."
      return
    end

    puts "Pythia's Agenda — the Aethernaut's Manifest"
    puts "────────────────────────────────────────────"
    items.each do |i|
      status = i[:status] == 'active' ? '▶' : '•'
      puts "#{status} #{i[:glyph]} ##{i[:id]} [#{i[:kind]}] #{i[:title]}  (aspect: #{i[:aspect]}, prio: #{i[:priority]})"
    end
  end

  def intent_mode
    action = ARGV.shift || 'list'

    case action
    when 'list'
      agenda_mode
    when 'add', 'suggest'
      kind = ARGV.shift || 'suggestion'
      title = ARGV.join(' ').strip
      if title.empty?
        puts "Usage: aetheroracle intent add [kind] \"intention\""
        puts "  kinds: suggestion, directive, recovery, ritual, conjuration, insight"
        return
      end
      intent = Mnemosyne.enqueue_intent(kind: kind, title: title, source: 'cli')
      puts "Signed into the manifest as ##{intent[:id]} [#{intent[:kind]}] #{intent[:glyph]}"
    when 'take'
      intent = Mnemosyne::AethernautManifest.take
      if intent
        act = Mnemosyne::AethernautManifest.act(intent)
        puts "Taking ##{intent[:id]} #{intent[:glyph]} #{intent[:title]}"
        puts "Resolves to: #{act[:type]} → #{act[:action]}"
      else
        puts "The manifest is empty."
      end
    when 'done'
      id = ARGV.shift
      Mnemosyne.intent_complete(id.to_i)
      puts "Intention ##{id} completed."
    when 'dismiss'
      id = ARGV.shift
      Mnemosyne.intent_dismiss(id.to_i)
      puts "Intention ##{id} dismissed."
    else
      puts "Unknown intent action: #{action}"
      puts "Available: list, add [kind] \"title\", take, done <id>, dismiss <id>"
    end
  end

  def logs_mode
    action = ARGV.shift
    require_relative 'oracle/log_viewer'

    # The tag configurator is a first-class citizen of the log command.
    if action == 'tags' || action == 'config'
      AetherLog::Configurator.new(AetherLog::Registry.new).run(ARGV)
      return
    end

    follow = !%w[dump cat --no-follow].include?(action)
    AetherLog::Viewer.new(
      registry: AetherLog::Registry.new,
      path: find_log_path(follow),
      follow: follow
    ).run
  end

  # Search for the log file in multiple locations, mirroring the old tail.
  # Order: CONFIG log path, project root, home dir. In follow mode the viewer
  # waits for the primary candidate to appear, so the daemon can be started
  # after the viewer.
  def find_log_path(follow)
    candidates = [
      CONFIG.log_file_path,
      File.join(CONFIG.project_root, '.aether', 'limen.log'),
      File.join(Dir.home, '.aether', 'limen.log')
    ].compact.uniq

    found = candidates.find { |p| File.exist?(p) }
    return found if found
    return CONFIG.log_file_path if follow

    puts "No log file found. Searched:"
    candidates.each { |p| puts "  #{p}" }
    puts "Start the server first with: aethercodex server"
    exit 1
  end

  def print_help
    puts "ÆtherCodex v#{oracle_version} — Console-first Hermetic Programming Oracle"
    puts "  (installed as `aetheroracle` — no command enters the Dialog-Kammer)"
    puts
    puts "Usage: aetheroracle [command] [options]"
    puts
    puts "Commands:"
    puts "  (no command)     Enter the Dialog-Kammer (the hermetic default)"
    puts "  chamber          Enter the Dialog-Kammer (polymorphic REPL)"
    puts "  ask \"prompt\"     Ask the oracle a question (one-shot)"
    puts "  server           Start web server (TextMate UI)"
    puts "  atlas            Sync + print the project map (incremental delta)"
    puts "  atlas view       Read the cached map only (fastest, no writes)"
    puts "  atlas full       Full re-sounding of the corpus graph (rescan)"
    puts "  atlas promote    Force the Ouroboros promotion ladder"
    puts "  logs             Tail the tagged log stream (colored, toggleable)"
    puts "  logs tags        Configure tags: colors + enable/disable"
    puts "  veil             Check, configure, and repair Aether setup"
    puts "  hydra            Multi-headed parallel-worker terminal (tmux-style)"
    puts "  forge            Generate atomic-commit queue via the flash model"
    puts "  forge commit     Commit one suggestion (--subject/--body/--files)"
    puts "  config           Show configuration"
    puts "  context          Show the derived context (root, config, memory DB)"
    puts "  context init     Materialize a .aethercodex config here"
    puts "  context list     List known contexts"
    puts "  task list        List tasks"
    puts "  task show <id>   Show task details"
    puts "  task create      Create a new task"
    puts "  task execute <id> Execute a task"
    puts "  agenda           Show Pythia's agenda (the Aethernaut's Manifest)"
    puts "  intent add       Sign an intention into the manifest"
    puts "  help             Show this help"
    puts "  version          Show the version number"
    puts
    puts "Developer toolbelt (mirrors the oracle's own instruments):"
    puts "  read <path> [a:b] [--numbers]   Read a file (line range, numbered)"
    puts "  inspect <path>                 Symbolic structural overview"
    puts "  write <path> [--body \"…\"]      Create/overwrite a file (or pipe)"
    puts "  mv <from> <to>                 Rename/move a file"
    puts "  files [glob]                   List project files"
    puts "  ast <pattern> [glob]           AST-GREP search"
    puts "  notes [query]                  Recall Mnemosyne notes"
    puts "  note add <content> | note rm <id>"
    puts "  seal list | status <id> | delegate <task_id> <owner>"
    puts "  sessions list | monitor | stale | resume <id> | resume-all | kill <id> | prune"
    puts
    puts "Chamber slash-commands:"
    puts "  /morph /unmorph /personae /file /clear /config /context /aegis"
    puts "  /tools /markdown /highlight /theme"
    puts "  /session-list /resume-session <id>"
    puts
    puts "Examples:"
    puts "  ÆtherCodex chamber"
    puts "  ÆtherCodex chamber --theme github"
    puts "  ÆtherCodex ask \"What is the meaning of life?\""
    puts "  echo \"explain this code\" | ÆtherCodex ask"
    puts "  ÆtherCodex ask --file app.rb \"Refactor this\""
  end

  def print_version
    puts "ÆtherCodex v#{oracle_version}"
  end

  def oracle_version
    defined?(AetherOracle::VERSION) ? AetherOracle::VERSION : 'dev'
  end

  def hydra_mode
    require_relative 'oracle/hydra_terminal'
    HydraTerminal.start
  end

  # The flash-model atomic-commit smith, shared with the macOS shell. `forge`
  # alone conjures the commit queue; `forge commit` commits a single suggestion.
  #
  # Flags are extracted *before* the action is read: `forge --root . --atomicity 7`
  # used to consume `--atomicity` as the action and report "Unknown forge action".
  def forge_mode
    root = option_value('--root') || Dir.pwd
    atomicity = (option_value('--atomicity') || '5').to_i
    subject = option_value('--subject') || ''
    body = option_value('--body') || ''
    files = (option_value('--files') || '').split(',').map(&:strip).reject(&:empty?)
    known = (option_value('--known') || '').split(',').map(&:strip).reject(&:empty?)

    action = ARGV.first&.start_with?('-') ? 'generate' : (ARGV.shift || 'generate')

    case action
    when 'generate'
      result = GitForge.generate(root: root, atomicity: atomicity)
      if result[:error]
        warn "forge: #{result[:error]}"
        exit 1
      end
      puts JSON.pretty_generate(result[:suggestions])
    when 'commit'
      if subject.empty? || files.empty?
        warn 'Usage: aetheroracle forge commit --subject S [--body B] --files a,b [--known a,b] [--root PATH]'
        exit 1
      end
      puts JSON.pretty_generate(
        GitForge.commit(root: root, subject: subject, body: body, files: files, known_files: known)
      )
    else
      warn "Unknown forge action: #{action}"
      warn 'Available: generate, commit'
      exit 1
    end
  end

  # Pull a `--flag value` pair out of ARGV (the value is consumed).
  def option_value(name)
    idx = ARGV.index(name)
    return nil unless idx

    ARGV.delete_at(idx)
    ARGV.delete_at(idx) || nil
  end

  def chamber_mode
    theme = nil
    while (idx = ARGV.index('--theme'))
      ARGV.delete_at(idx)
      theme = ARGV.delete_at(idx) || nil
    end
    ÆtherChamber.new(theme: theme || theme_from_env).run
  end

  def theme_from_env
    ENV['AETHER_THEME'] || 'monokai'
  end
end

ÆtherCodexCLI.new.run if __FILE__ == $PROGRAM_NAME