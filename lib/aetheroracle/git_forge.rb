# frozen_string_literal: true

require 'open3'

# ── GitForge — the commit smithy. ─────────────────────────────────────────
# Turns the working tree's uncommitted changes into a *plan* of proposed
# commits ("ingots") at a chosen granularity, then commits them.
#
#   granularity 0  → monolithic: one ingot holds every change
#   granularity 1  → group by top-level directory (ruby/, docs/, …)
#   granularity 2  → group by 2nd-level directory (ruby/mnemosyne/, …)
#   granularity 8  → maximally atomic: near one file per ingot
#
# Pure stdlib (LINK tier): only shells out to `git`. No gems, no bundle.
module GitForge
  # One working-tree change. `status` is the two-char porcelain code
  # (" M", "??", "R ", …); `path` is the (post-rename) location; `orig_path`
  # is only set for renames/copies (the pre-rename source).
  Change = Struct.new(:status, :path, :orig_path, keyword_init: true) do
    def staged?   = status[0] != ' ' && status[0] != '?'
    def untracked? = status == '??'
    def renamed?  = status.include?('R') || status.include?('C')
    def deleted?  = status.include?('D')
    def added?    = status.include?('A')
  end

  # A proposed commit: a scope (conventional-commit scope), a human summary,
  # a commit kind (feat/chore/docs/test/…), and the changes it will carry.
  Ingot = Struct.new(:scope, :kind, :summary, :changes, keyword_init: true) do
    def files         = changes.map(&:path)
    def staging_paths = changes.flat_map { |c| [c.path, c.orig_path].compact }
    def size          = changes.size

    def message
      return "#{kind}: #{summary}" if scope.to_s.empty? || scope.to_s == kind.to_s

      "#{kind}(#{scope}): #{summary}"
    end

    # one line: "chore(ruby/mnemosyne): aethernaut_manifest, hydra (+2 weitere)"
    def label
      "#{message}  ·  #{size} Datei#{size == 1 ? '' : 'en'}"
    end
  end

  module_function

  # Absolute path of the enclosing git work-tree (falls back to Dir.pwd).
  def repo_root(dir = Dir.pwd)
    out, _err, ok = git(dir, 'rev-parse', '--show-toplevel')
    ok && !out.strip.empty? ? out.strip : dir
  end

  def git(dir, *args)
    Open3.capture3('git', '-C', dir, *args)
  end

  # Enumerate uncommitted changes (staged + unstaged + untracked + renamed).
  def changes(root = repo_root)
    out, _err, ok = git(root, 'status', '--porcelain=v1', '-z')
    return [] unless ok

    fields = out.split("\0").reject(&:empty?)
    result = []
    i = 0
    while i < fields.size
      field = fields[i]
      next i += 1 if field.length < 4

      status = field[0, 2]
      path   = field[3..]
      orig   = nil
      # rename/copy entries carry a second NUL-terminated field: the source.
      if status.include?('R') || status.include?('C')
        orig = fields[i + 1]
        i += 2
      else
        i += 1
      end
      result << Change.new(status: status, path: path, orig_path: orig)
    end
    result
  end

  # Group changes into ingots at the given granularity (0..8).
  def forge(changes, granularity: 0, root: repo_root)
    changes = Array(changes)
    return [] if changes.empty?

    level = [[granularity.to_i, 0].max, 8].min
    return [build_ingot(changes, scope: '')] if level.zero?

    changes
      .group_by { |c| path_prefix(c.path, level) }
      .map { |prefix, files| build_ingot(files, scope: scope_from(prefix)) }
      .sort_by { |g| g.scope.to_s }
  end

  def path_prefix(path, depth)
    path.to_s.split('/')[0, depth].join('/')
  end

  # "ruby/oracle/chamber.rb" → "ruby/oracle"; "docs/companions.html" → "docs".
  def scope_from(prefix)
    prefix.to_s.sub(%r{/[^/]*\.[^/]*\z}, '')
  end

  def build_ingot(changes, scope:)
    Ingot.new(
      scope:   scope,
      kind:    infer_kind(changes),
      summary: summarize(changes, scope),
      changes: changes
    )
  end

  def infer_kind(changes)
    paths = changes.map(&:path)
    return 'docs' if paths.all? { |p| p.start_with?('docs/', 'doc/') || p.match?(/\.(md|markdown)\z/) }
    return 'test' if paths.all? { |p| p.start_with?('test/', 'spec/', 'tests/') || p.match?(/(_spec|_test)\.rb\z/) }
    return 'feat' if changes.any?(&:untracked?) || changes.any?(&:added?)

    'chore'
  end

  def summarize(changes, scope)
    if scope.to_s.empty?
      areas = changes.map { |c| top_dir(c.path) }.uniq
      return "consolidate #{areas.join(', ')}"
    end

    names = changes.map { |c| rel_name(c.path, scope) }
    return names.join(', ') if names.size <= 4

    "#{names.first(3).join(', ')} (+#{names.size - 3} weitere)"
  end

  def top_dir(path)
    path.to_s.split('/').first.to_s
  end

  def rel_name(path, scope)
    prefix = scope.to_s
    return File.basename(path) if prefix.empty?
    return path[(prefix.length + 1)..] if path.start_with?("#{prefix}/")

    File.basename(path)
  end

  # Stage + commit one ingot. Returns [stdout+stderr, success].
  def commit!(ingot, root: repo_root, message: nil, dry_run: false)
    msg   = message || ingot.message
    paths = ingot.staging_paths
    return ["  (dry-run) git add -A -- #{paths.join(' ')}\n  (dry-run) git commit -m #{msg.inspect}", true] if dry_run

    _out, err, ok = git(root, 'add', '-A', '--', *paths)
    return [err, false] unless ok

    out2, err2, ok2 = git(root, 'commit', '-m', msg)
    [(out2 + err2), ok2]
  end

  # Forge + commit every ingot at once. Returns an array of [ingot, ok].
  def commit_all!(changes, granularity: 0, root: repo_root, dry_run: false)
    forge(changes, granularity: granularity, root: root).map do |ingot|
      _out, ok = commit!(ingot, root: root, dry_run: dry_run)
      [ingot, ok]
    end
  end
end