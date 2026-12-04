# frozen_string_literal: true

require 'json'
require 'open3'

# GitForge — the flash-model atomic-commit smith.
#
# Shared by the macOS shell (through the standalone daemon) and the CLI, so the
# "generate → advance" rite behaves identically everywhere the æther reaches:
# one flash conjuration partitions pending changes into an ordered queue of
# atomic commits, and a bounded "advance" commits them one at a time.
#
# Side-effect-free generation: never touches the index or the working tree.
# `commit` is the only mutating rite, and it is strictly bounded to the file set
# a suggestion names.
#
# ── Why the planner gathers instead of swallowing ───────────────────────────
# The old conjuration pasted both diffs (up to 32k chars) into a single blind
# prompt and demanded a JSON array. That is the worst of both worlds: enough
# bytes to bury the model's judgement, and not the *one* line it would have
# needed (a rename's old path, a symbol's definition, a file's neighbours). A
# diff that large also tends to come back empty — which surfaced as
# "flash model returned no plan" with no way to know what went wrong.
#
# So the planner behaves like a reader, not a funnel:
#
#   1. The first turn carries an *inventory* — path, status, added/deleted
#      counts, and the hunk headers (`@@ … @@ context`) of every touched file.
#      Nothing more: a few hundred bytes tell the model most of the story.
#   2. The model may reply `{"gather":[...]}` — up to eight bounded read ops
#      (`diff`, `read`, `log`, `list`, `status`). The forge executes them and
#      asks again with the observations appended. Three rounds at most.
#   3. Then it replies `{"commits":[...]}`, and the queue is minted.
#
# Budgets are hard: 8 ops per round, 48k observation characters overall, 8k per
# diff, 6k per file slice. A model that still says nothing falls back to a
# deterministic local partition instead of handing the caller an empty error.
module GitForge
  GIT = '/usr/bin/git'

  MAX_ROUNDS = 3

  # Repair turns. A model that answers in prose is shown its own reply and told
  # the exact shape it owes; a model that exhausted the reading budget is asked
  # one last time with nothing but the queue as an acceptable answer. Both exist
  # so "no plan" becomes either a plan or a stated reason instead of silence.
  REPAIR_TURN = 'That was not usable JSON. Reply with exactly one JSON object and nothing else: ' \
                '{"commits": [...]} or {"gather": [...]}.'
  FINAL_TURN = 'No more reading. Answer now with one JSON object: ' \
               '{"commits": [...]} covering every pending file.'
  MAX_OPS_PER_ROUND = 8
  MAX_OBSERVATION_CHARS = 48_000
  MAX_DIFF_CHARS = 8_000
  MAX_READ_CHARS = 6_000
  MAX_READ_LINES = 240
  FLASH_TIMEOUT = 60

  module_function

  # ── Git plumbing ──────────────────────────────────────────────────────────

  # Run git rooted at `root`, merging stdout+stderr. Raises on a non-zero exit
  # with the trimmed output as the message — mirrors the Swift shell's
  # `GitCommand.run` contract.
  def git(root, *args)
    out, status = Open3.capture2e(
      { 'GIT_TERMINAL_PROMPT' => '0', 'GIT_PAGER' => 'cat' },
      GIT, '--no-optional-locks', '--literal-pathspecs', '-C', root.to_s, *args
    )
    return out if status.success?

    raise "git #{Array(args).first}: #{out.to_s.strip}"
  end

  # Tolerant variant: returns nil instead of raising (a repo with no commits, a
  # detached HEAD, etc. must not fail the conjuration).
  def git_try(root, *args)
    git(root, *args)
  rescue StandardError
    nil
  end

  # ── Inventory ─────────────────────────────────────────────────────────────

  # Everything the first turn needs, and nothing it does not: the touched paths
  # with their change counts and hunk contexts, plus a little history. The diffs
  # themselves are *not* inlined — they are a tool the planner can call.
  def collect_inventory(root)
    {
      branch: git_try(root, 'rev-parse', '--abbrev-ref', 'HEAD').to_s.strip,
      # `-uall` unnests untracked directories: `?? docs/` is not a path a commit
      # can name, so a collapsed entry would enter the inventory as an
      # uncommittable ghost and cost the planner a slot.
      status: git_try(root, 'status', '--porcelain=v1', '-uall').to_s,
      staged_stat: numstat(root, staged: true),
      worktree_stat: numstat(root, staged: false),
      staged_hunks: hunk_headers(root, staged: true),
      worktree_hunks: hunk_headers(root, staged: false),
      # New files have no hunks and no numstat row: left out, the planner is
      # told to never invent paths while the only paths carrying a new module's
      # intent are invisible to it.
      untracked: untracked_files(root),
      history: git_try(root, 'log', '-12', '--format=%s', '--no-show-signature').to_s
    }
  end

  # New files are what a planner most needs to name and what `git diff` can
  # never report: a path absent from the index has no hunks. `ls-files --others`
  # already honours .gitignore, so build products never reach the inventory.
  def untracked_files(root)
    git_try(root, 'ls-files', '--others', '--exclude-standard', '-z').to_s
      .split("\0").reject(&:empty?).first(200)
  end

  def numstat(root, staged:)
    args = ['diff', '--numstat', '-z', '--no-color', '--no-ext-diff', '--no-textconv']
    args << '--cached' if staged
    tokens = git_try(root, *args).to_s.split("\0").reject(&:empty?)
    rows = []
    until tokens.empty?
      added, deleted, path = tokens.shift.to_s.split("\t", 3)
      next if added.nil? || deleted.nil?

      # A rename arrives as an empty path field followed by the old and the new
      # path. The human spelling — `src/{moved.rb => renamed.rb}` — is not a
      # path any index knows: a planner that echoed it back would be silently
      # dropped as inventing a path it was never shown.
      path = tokens.shift(2).last if path.to_s.empty?
      next if path.to_s.empty?

      rows << { path: path, added: added, deleted: deleted }
    end
    rows
  end

  # `path → ["@@ -12,7 +12,9 @@ def generate", …]` — the shape of every change
  # in one line each, which is usually enough to name a commit.
  def hunk_headers(root, staged:)
    args = ['diff', '-U0', '--no-color', '--no-ext-diff', '--no-textconv']
    args << '--cached' if staged
    out = git_try(root, *args).to_s

    headers = Hash.new { |h, k| h[k] = [] }
    current = nil
    out.each_line do |line|
      if line.start_with?('+++ b/')
        current = line[6..].to_s.strip
      elsif line.start_with?('+++ ') || line.start_with?('--- ')
        current = nil if line.start_with?('+++ /dev/null')
      elsif current && line.start_with?('@@')
        context = line.strip.sub(/\A@@[^@]*@@\s*/, '')
        headers[current] << (context.empty? ? '@@' : context[0, 96])
      end
    end
    headers
  end

  # ── Generation ────────────────────────────────────────────────────────────

  # Partition staged + unstaged changes into an ordered queue of atomic commit
  # suggestions. Returns `{ suggestions:, error:, warning: }` — never raises.
  def generate(root:, atomicity: 5)
    unless defined?(Conduit) && Conduit.respond_to?(:flash)
      return { suggestions: [], error: 'flash model unavailable' }
    end

    inventory = collect_inventory(root)
    plan, note = conjure(root, inventory, atomicity.to_i)

    if plan.empty?
      fallback = fallback_plan(inventory)
      return { suggestions: [], error: 'nothing to commit' } if fallback.empty?

      return { suggestions: fallback,
               error: nil,
               warning: "the flash model returned no plan (#{note || 'no reply'}); " \
                        'partitioned locally by directory' }
    end

    { suggestions: plan, error: nil, warning: note }
  rescue StandardError => e
    { suggestions: [], error: "#{e.class}: #{e.message}" }
  end

  # The agentic loop: inventory → optional gathering rounds → commit queue.
  def conjure(root, inventory, atomicity)
    messages = [
      { role: 'system', content: system_prompt },
      { role: 'user', content: brief(inventory, atomicity) }
    ]
    observations = []
    spent = 0
    known = inventory_paths(inventory)
    note = nil

    MAX_ROUNDS.times do |round|
      reply = ask(messages)
      if reply.nil?
        note = 'the flash model returned nothing'
        break
      end

      payload = parse_reply(reply)
      if payload.nil?
        note = "an unreadable reply: #{excerpt(reply)}"
        # Prose instead of JSON is the commonest failure and the cheapest to
        # repair: show the model its own answer and the shape it owes.
        messages << { role: 'assistant', content: reply }
        messages << { role: 'user', content: REPAIR_TURN }
        next
      end

      commits = payload.is_a?(Array) ? payload : (payload['commits'] || payload[:commits])
      unless commits.nil?
        queue, dropped = normalize_commits(commits, known)
        return [queue, dropped]
      end

      requests = payload['gather'] || payload[:gather]
      unless requests.is_a?(Array) && !requests.empty?
        note = "a reply with neither a queue nor a read request: #{excerpt(reply)}"
        break
      end
      # The last turn is for the answer, not for another question.
      break if round == MAX_ROUNDS - 1

      blocks = requests.first(MAX_OPS_PER_ROUND).filter_map do |op|
        text = execute_op(op, root)
        next nil if text.nil?

        spent += text.length
        text
      end
      if blocks.empty?
        note = 'the model asked for no readable op'
        break
      end

      observations << blocks.join("\n\n")
      messages << { role: 'assistant', content: reply }
      messages << { role: 'user',
                    content: observation_turn(observations, atomicity,
                                              exhausted: spent >= MAX_OBSERVATION_CHARS) }
    end

    # The reading budget is spent; only the queue can answer now. This last
    # tools-less turn is what turns "no plan" into a plan or a stated reason.
    final = ask(messages + [{ role: 'user', content: FINAL_TURN }])
    if final
      payload = parse_reply(final)
      commits = if payload.is_a?(Array)
                  payload
                elsif payload.is_a?(Hash)
                  payload['commits'] || payload[:commits]
                end
      unless commits.nil?
        queue, dropped = normalize_commits(commits, known)
        return [queue, dropped]
      end
      note = "a final reply without a usable queue: #{excerpt(final)}"
    end

    [[], note]
  end

  # The planner's answer is a JSON queue: a 20-file partition needs more room
  # than a chat reply. Truncating it mid-object parses as nothing and used to
  # read as "the model had no plan".
  def ask(messages)
    raw = Conduit.flash(messages, max_tokens: 4096, temperature: 0.2, timeout: FLASH_TIMEOUT)
    raw = raw.to_s.strip
    raw.empty? ? nil : raw
  rescue StandardError => e
    HorologiumAeternum.system_error("GitForge flash failed: #{e.message.truncate(120)}") if defined?(HorologiumAeternum)
    nil
  end

  # ── Tools the planner may call ────────────────────────────────────────────

  # Execute one bounded read op. Returns the observation text, or nil when the
  # request is malformed — an unusable request must not poison the round.
  def execute_op(op, root)
    return nil unless op.is_a?(Hash)
    return nil if root.to_s.empty?

    name = (op['op'] || op[:op]).to_s
    path = (op['path'] || op[:path]).to_s
    staged = op.key?('staged') ? truthy(op['staged']) : false

    case name
    when 'status'
      "STATUS\n#{git_try(root, 'status', '--porcelain=v1', '-uall').to_s[0, 4_000]}"
    when 'log'
      limit = op['limit'].to_i
      limit = 12 unless limit.between?(1, 40)
      "LOG\n#{git_try(root, 'log', "-#{limit}", '--format=%s', '--no-show-signature').to_s[0, 4_000]}"
    when 'list'
      dir = safe_path(path.empty? ? '.' : path)
      return nil if dir.nil?

      entries = Dir.children(File.join(root, dir)).first(120).sort
      "LIST #{dir}\n#{entries.join("\n")}"
    when 'diff'
      return nil unless valid_repo_path?(path, root)

      args = ['diff', '--no-color', '--no-ext-diff', '--no-textconv']
      args << '--cached' if staged
      args += ['--', path]
      text = git_try(root, *args).to_s
      text = "(no #{staged ? 'staged' : 'worktree'} diff for #{path})" if text.strip.empty?
      "DIFF #{path}#{staged ? ' (staged)' : ''}\n#{truncate(text, MAX_DIFF_CHARS)}"
    when 'read'
      return nil unless valid_repo_path?(path, root)

      full = File.join(root, path)
      return "READ #{path}\n(unreadable)" unless File.file?(full)

      from = [[op['from'].to_i, 1].max, 1].max
      to = op['to'].to_i
      to = from + MAX_READ_LINES - 1 if to < from
      to = [to, from + MAX_READ_LINES - 1].min
      lines = File.foreach(full).with_index(1).select { |_, i| i.between?(from, to) }.map(&:first)
      "READ #{path}:#{from}-#{to}\n#{truncate(lines.join, MAX_READ_CHARS)}"
    when 'stat'
      args = ['diff', '--numstat', '--no-color']
      args << '--cached' if staged
      "STAT\n#{git_try(root, *args).to_s[0, 4_000]}"
    end
  rescue StandardError => e
    "ERROR #{name} #{path}: #{e.message}"[0, 400]
  end

  def safe_path(path)
    clean = path.to_s.sub(%r{\A\./}, '').sub(%r{\A/}, '')
    return nil if clean.split('/').include?('..')

    clean.empty? ? '.' : clean
  end

  def valid_repo_path?(path, root)
    clean = safe_path(path)
    return false if clean.nil? || clean == '.' || clean.start_with?('-')
    return false if root.to_s.empty?

    base = File.expand_path(root.to_s)
    File.expand_path(File.join(base, clean)).start_with?(base + File::SEPARATOR)
  end

  def truthy(value)
    [true, 'true', 'yes', 1, '1'].include?(value)
  end

  # ── Prompts ───────────────────────────────────────────────────────────────

  def system_prompt
    <<~TEXT
      You are the commit planner of a native macOS code editor. You partition
      pending Git changes into an ordered queue of atomic commits.

      You work in two kinds of turns. Reply with exactly ONE JSON object, no
      prose and no markdown fences:

        {"gather": [{"op": "diff", "path": "Sources/a.swift", "staged": false},
                    {"op": "read", "path": "Sources/a.swift", "from": 1, "to": 80}]}

        {"commits": [{"subject": "…", "body": "…", "files": ["relative/path"]}]}

      Available ops (read-only, bounded): "diff" (path, staged), "read" (path,
      from, to), "log" (limit), "list" (path), "status", "stat" (staged).
      Gather only what you cannot infer from the inventory — a rename's old
      path, a symbol's definition, the neighbours of a new file. Then answer
      with the commits. Never invent paths: every file must come from the
      inventory.
    TEXT
  end

  def brief(inventory, atomicity)
    staged = inventory[:staged_stat]
    worktree = inventory[:worktree_stat]

    <<~TEXT
      REPOSITORY: #{inventory[:branch].empty? ? '(detached)' : inventory[:branch]}

      #{section('STAGED — the next commit must cover these', staged, inventory[:staged_hunks])}
      #{section('UNSTAGED — remaining work, ordered after the staged set', worktree, inventory[:worktree_hunks])}
      #{untracked_section(inventory[:untracked] || [])}

      RECENT COMMIT SUBJECTS:
      #{inventory[:history].strip.empty? ? '(none)' : inventory[:history]}

      Atomicity: #{atomicity} / 10 — #{atomicity_description(atomicity)}.

      Partition ALL pending changes into an ordered list of atomic commits,
      smallest coherent unit first. Element 0 is the commit to make right now
      (it covers the staged set when there is one). Group by intent, not by
      directory. A file may appear in only one commit unless a rename forces it
      apart.

      Reply with {"gather": […]} if you need to see a diff or a file first, or
      with {"commits": […]} when the partition is clear.
    TEXT
  end

  def untracked_section(paths)
    return "UNTRACKED — new files:\n(none)\n" if paths.empty?

    "UNTRACKED — new files, absent from the index (read one when its intent is unclear):\n" +
      paths.map { |path| "  #{path}" }.join("\n") + "\n"
  end

  def section(title, stats, hunks)
    return "#{title}:\n(none)\n" if stats.empty?

    lines = stats.map do |entry|
      contexts = hunks[entry[:path]] || []
      detail = contexts.empty? ? '' : "\n    " + contexts.first(4).join("\n    ")
      "  #{entry[:path]}  +#{entry[:added]} -#{entry[:deleted]}#{detail}"
    end
    "#{title}:\n#{lines.join("\n")}\n"
  end

  # `exhausted` closes the reading loop: once the observation budget is spent,
  # the model is told to answer instead of asking again — otherwise a probing
  # model could spend every round gathering and never commit to a partition.
  def observation_turn(observations, atomicity, exhausted: false)
    tail = if exhausted
             'The observation budget is spent. Answer with {"commits": […]} now.'
           else
             'Answer now with {"commits": […]} — or {"gather": […]} if a specific file is still unclear.'
           end

    <<~TEXT
      OBSERVATIONS:
      #{truncate(observations.join("\n\n"), MAX_OBSERVATION_CHARS)}

      Atomicity: #{atomicity} / 10. #{tail}
    TEXT
  end

  # ── Local fallback ────────────────────────────────────────────────────────

  # Deterministic partition used when the planner says nothing: staged first,
  # then unstaged, grouped by their leading directories. Better than an empty
  # queue and an error the user cannot act on.
  def fallback_plan(inventory)
    groups = {}

    [[inventory[:staged_stat], 'staged'], [inventory[:worktree_stat], 'worktree']].each do |stats, _|
      stats.each do |entry|
        dir = File.dirname(entry[:path])
        key = dir == '.' ? '(root)' : dir.split('/').first(2).join('/')
        (groups[key] ||= []) << entry[:path]
      end
    end

    Array(inventory[:untracked]).each do |path|
      dir = File.dirname(path)
      key = dir == '.' ? '(root)' : dir.split('/').first(2).join('/')
      list = (groups[key] ||= [])
      list << path unless list.include?(path)
    end

    groups.map do |key, files|
      scope = key == '(root)' ? 'project' : key
      {
        subject: "chore(#{scope}): update #{files.size == 1 ? File.basename(files.first) : "#{files.size} files"}",
        body: '',
        files: files
      }
    end
  end

  # ── Advancement ───────────────────────────────────────────────────────────

  # Commit one suggestion atomically: commit exactly the paths it names and
  # nothing else. `--only` is what makes that true — `git add` followed by a
  # bare `git commit` also carries whatever else was already staged, so
  # advancing a queue would silently absorb the next element's index.
  #
  # A rename is committed as one unit: its old path is resolved from `status`
  # and travels with the new one, otherwise the rename lands as an addition and
  # leaves its deletion behind. Only genuinely new files need the index first —
  # a pathspec commit cannot see an untracked path.
  def commit(root:, subject:, body:, files:, known_files: [])
    known = Array(known_files)
    filtered = Array(files).select { |f| known.include?(f) }
    raise 'queue head names no file the index still knows — regenerate the queue' if filtered.empty?

    paths = with_rename_sources(root, filtered)
    untracked = git_try(root, 'ls-files', '--others', '--exclude-standard', '-z').to_s.split("\0")
    fresh = paths.select { |p| untracked.include?(p) }
    git(root, 'add', '--', *fresh) unless fresh.empty?

    message = [subject.to_s, body.to_s].reject(&:empty?).join("\n\n")
    git(root, 'commit', '--only', '-m', message, '--', *paths)
    { ok: true, committed: true, files: filtered }
  end

  # `status` names both sides of a rename; a queue names only the new path.
  def with_rename_sources(root, paths)
    sources = {}
    git_try(root, 'status', '--porcelain=v1').to_s.each_line do |line|
      rest = line.chomp[3..].to_s
      next unless rest.include?(' -> ')

      old, new = rest.split(' -> ', 2).map { |p| p.delete('"') }
      sources[new] = old
    end
    paths + paths.filter_map { |p| sources[p] }
  end

  # ── Parsing ───────────────────────────────────────────────────────────────

  # Parse a raw flash reply into `{"gather" => …}` / `{"commits" => …}`, or an
  # array (a model that skips the envelope). Tolerates fences and prose.
  def parse_reply(raw)
    s = raw.to_s.strip
    s = s.gsub('```json', '').gsub('```', '').strip

    object = first_json_object(s)
    if object
      parsed = JSON.parse(object) rescue nil
      return parsed if parsed.is_a?(Hash)
    end

    array = first_json_array(s)
    return nil unless array

    parsed = JSON.parse(array) rescue nil
    parsed.is_a?(Array) ? parsed : nil
  rescue StandardError
    nil
  end

  # Mint the queue and say what had to be dropped. Paths the index does not
  # know are filtered here rather than later: a queue built from invented paths
  # would be refused by `commit` with "no file survives", which hides the real
  # mistake (a model guessing at a path it was never shown).
  def normalize_commits(commits, known = nil)
    return [[], nil] unless commits.is_a?(Array)

    dropped = 0
    queue = commits.filter_map do |item|
      next unless item.is_a?(Hash)

      subject = item['subject'].to_s.strip
      files = Array(item['files']).map(&:to_s).reject(&:empty?).uniq
      if known && !known.empty?
        kept = files.select { |f| known.include?(f) }
        dropped += files.size - kept.size
        files = kept
      end
      next if subject.empty? || files.empty?

      { subject: subject, body: item['body'].to_s, files: files }
    end

    note = dropped.positive? ? "the plan named #{dropped} path(s) the inventory does not know" : nil
    [queue, note]
  end

  def first_json_object(s)
    start = s.index('{')
    return nil unless start

    depth = 0
    in_string = false
    escape = false
    s[start..].each_char.with_index do |char, i|
      if in_string
        if escape then escape = false
        elsif char == '\\' then escape = true
        elsif char == '"' then in_string = false
        end
      elsif char == '"'
        in_string = true
      elsif char == '{'
        depth += 1
      elsif char == '}'
        depth -= 1
        return s[start, i + 1] if depth.zero?
      end
    end
    nil
  end

  def first_json_array(s)
    start = s.index('[')
    return nil unless start

    finish = s.rindex(']')
    return nil unless finish && finish > start

    s[start..finish]
  end

  def truncate(text, limit)
    text = text.to_s
    return text if text.length <= limit

    "#{text[0, limit]}\n[truncated]"
  end

  def excerpt(text)
    text.to_s.strip.gsub(/\s+/, ' ')[0, 140].inspect
  end

  # Every path the working tree reports, in the spelling the caller's index
  # knows. `status` — not `numstat` — is the source: it names both sides of a
  # rename instead of a `old => new` expression the model cannot reuse.
  def inventory_paths(inventory)
    paths = inventory[:status].to_s.each_line.filter_map do |line|
      rest = line.chomp[3..].to_s
      next nil if rest.empty?

      rest = rest.split(' -> ').last if rest.include?(' -> ')
      rest = rest[1..-2] if rest.start_with?('"') && rest.end_with?('"')
      rest
    end
    (paths + Array(inventory[:untracked])).map(&:strip).reject(&:empty?).uniq
  end

  def atomicity_description(level)
    case level
    when 1..2 then 'minimal granularity — collapse related changes into one or few large commits'
    when 3..4 then 'coarse — a handful of commits grouping related concerns'
    when 5..6 then 'balanced — logical feature / bugfix / chore units'
    when 7..8 then 'fine — small, focused, single-purpose commits'
    else 'maximal granularity — split aggressively, one concern per commit'
    end
  end
end