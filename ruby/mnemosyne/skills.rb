# frozen_string_literal: true

require 'json'
require 'set'

class Mnemosyne
  # Skills — the emergent rung of the cascade. Where Ouroboros lifts a
  # *transient* fragment into a *durable* note (Stufe 2 -> Stufe 1), Skills
  # compose *durable* notes into a *procedural* unit. The distinction is the
  # alchemy:
  #
  #   fragment  — a working thought, decays unless promoted.
  #   note      — a durable inscription (`remember`).
  #   axiom     — a note that has *settled*: gesichertes Wissen, an invariant
  #               of the project cosmos (explicitly tagged or corroborated).
  #   skill     — EMERGENT: several axioms that resonate (shared tags or a
  #               shared context) crystallize into ONE reusable recipe.
  #
  # A skill records its constituent axioms, a recipe (steps + tools) and its
  # provenance, and — crucially — it is *portable*: `export_skill` produces a
  # self-contained payload (axiom contents embedded) that `import_skill` can
  # load into another project's Mnemosyne. One cosmos's settled capability
  # becomes another cosmos's standing knowledge.
  class Skills
    # Tags that mark a note as intending to be an axiom, even before the
    # status column is flipped. `axiomize!` honors these deterministically.
    AXIOM_TAGS = %w[axiom invariant gesichertes-wissen settled].freeze

    # Tags that should never name a skill (they describe the cascade, not a
    # domain).
    GENERIC_TAGS = %w[axiom invariant note structure code map skill].freeze

    DEFAULT_MIN_CLUSTER = 2

    class << self
      # -- Axiom lifecycle -------------------------------------------------

      # Elevate a durable note to AXIOM status. Preserves content/links/tags
      # (nothing is lost — only `status` flips and the `axiom` tag is added)
      # so the axiom remains recallable through every existing lens.
      def promote_axiom(note_id, reason: nil)
        note = Mnemosyne.db.execute(
          'SELECT id, tags FROM project_notes WHERE id = ?', [note_id]
        ).first
        return { error: "note ##{note_id} not found" } unless note

        tags = (note['tags'] || '').split(',').map(&:strip).reject(&:empty?)
        tags = (tags + ['axiom']).uniq
        Mnemosyne.db.execute(
          'UPDATE project_notes SET status = ?, tags = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?',
          ['axiom', tags.join(','), note_id]
        )
        { ok: true, note_id: note_id, reason: reason }
      end

      def demote_axiom(note_id)
        note = Mnemosyne.db.execute(
          'SELECT id, tags FROM project_notes WHERE id = ?', [note_id]
        ).first
        return { error: "note ##{note_id} not found" } unless note

        tags = (note['tags'] || '').split(',').map(&:strip).reject { |t| t == 'axiom' }
        Mnemosyne.db.execute(
          "UPDATE project_notes SET status = 'note', tags = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?",
          [tags.join(','), note_id]
        )
        { ok: true, note_id: note_id }
      end

      def axiom?(note_id)
        row = Mnemosyne.db.execute(
          'SELECT status FROM project_notes WHERE id = ?', [note_id]
        ).first
        row && row['status'] == 'axiom'
      end

      # List axioms, optionally filtered by a tag substring.
      def axioms(limit: 500, tags: nil)
        sql = "SELECT id, content, tags, links, context_path, status, updated_at " \
              "FROM project_notes WHERE status = 'axiom'"
        binds = []
        Array(tags).compact.each do |t|
          sql += ' AND tags LIKE ?'
          binds << "%#{t}%"
        end
        sql += ' ORDER BY updated_at DESC LIMIT ?'
        binds << limit
        Mnemosyne.db.execute(sql, binds).map { |r| r.transform_keys(&:to_sym) }
      end

      # Deterministic promotion: flip every note explicitly tagged with an
      # axiom tag. Idempotent; never mutates anything not already marked as
      # settled. Returns the number promoted.
      def axiomize!
        promoted = 0
        AXIOM_TAGS.each do |tag|
          rows = Mnemosyne.db.execute(
            "SELECT id FROM project_notes WHERE tags LIKE ? AND (status IS NULL OR status != 'axiom')",
            ["%#{tag}%"]
          )
          rows.each do |r|
            promote_axiom(r['id'], reason: "tagged #{tag}")
            promoted += 1
          end
        end
        promoted
      end

      # Surface notes that *look* axiomatic without mutating anything — the
      # oracle's "I sense something here" gaze. Signals:
      #   * tagged with an axiom tag but not yet promoted (explicit intent)
      #   * corroborated: identical content minted more than once (the note
      #     survived being re-derived independently)
      def axiom_candidates(limit: 20)
        candidates = []
        AXIOM_TAGS.each do |tag|
          Mnemosyne.db.execute(
            "SELECT id, content FROM project_notes WHERE tags LIKE ? AND (status IS NULL OR status != 'axiom') LIMIT ?",
            ["%#{tag}%", limit]
          ).each { |r| candidates << { note_id: r['id'], content: r['content'], signal: "tagged #{tag}" } }
        end

        Mnemosyne.db.execute(
          "SELECT content, COUNT(*) AS c FROM project_notes WHERE content IS NOT NULL " \
          'AND length(content) > 20 GROUP BY content HAVING c > 1 LIMIT ?',
          [limit]
        ).each do |r|
          Mnemosyne.db.execute(
            "SELECT id FROM project_notes WHERE content = ? AND (status IS NULL OR status != 'axiom')",
            [r['content']]
          ).each { |row| candidates << { note_id: row['id'], content: r['content'], signal: "corroborated (#{r['c']} copies)" } }
        end

        candidates.uniq { |c| c[:note_id] }.take(limit)
      end

      # -- Emergence -------------------------------------------------------

      # Cluster axioms into groups that resonate: two axioms belong to the
      # same cluster when they share a non-generic tag, or when they were
      # minted in the same *specific* context (a subfolder — the bare project
      # root is not a domain, it is "everything"). Connected components over
      # that edge relation, pruned to clusters of at least `min_cluster`
      # axioms.
      def cluster_axioms(min_cluster: DEFAULT_MIN_CLUSTER)
        ax = axioms(limit: 100_000)
        return [] if ax.empty?

        root = if defined?(CONFIG) && CONFIG.respond_to?(:project_root)
                 CONFIG.project_root.to_s.tr('\\', '/').sub(%r{/+$}, '')
               end

        parent = {}
        find = lambda do |x|
          parent[x] = x unless parent.key?(x)
          parent[x] == x ? x : (parent[x] = find.call(parent[x]))
        end
        unite = lambda do |a, b|
          ra = find.call(a)
          rb = find.call(b)
          parent[ra] = rb if ra != rb
        end

        ax.each { |a| unite.call(a[:id], a[:id]) }
        ax.combination(2) do |a, b|
          tags_a = (a[:tags] || '').split(',').map(&:strip)
          tags_b = (b[:tags] || '').split(',').map(&:strip)
          shared = (tags_a & tags_b) - GENERIC_TAGS
          ctx = a[:context_path].to_s.tr('\\', '/').sub(%r{/+$}, '')
          same_specific_ctx = !ctx.empty? && ctx == b[:context_path].to_s.tr('\\', '/').sub(%r{/+$}, '') && ctx != root
          unite.call(a[:id], b[:id]) if shared.any? || same_specific_ctx
        end

        ax.group_by { |a| find.call(a[:id]) }.values.select { |g| g.size >= min_cluster }
      end

      # The emergence rite: crystallize axiom clusters into skills. Idempotent
      # (a skill already minted under the cluster's name is skipped). When a
      # distinct fast model is configured for `flash.skill`, the name and
      # description are flash-refined; otherwise a deterministic heuristic
      # names the skill from its dominant tag. Returns the minted skill hashes.
      def emerge!(min_cluster: DEFAULT_MIN_CLUSTER, refine: true)
        clusters = cluster_axioms(min_cluster: min_cluster)
        minted = []
        clusters.each do |cluster|
          name = skill_name_for(cluster)
          next if skill_exists?(name)

          skill = mint_skill(
            name: name,
            description: "Emergent skill weaving #{cluster.size} axioms",
            axiom_ids: cluster.map { |a| a[:id] },
            steps: cluster.map { |a| a[:content] },
            source_project: source_project_name
          )
          next unless skill[:id]

          if refine && Mnemosyne.flash_available?(:skill)
            refined = flash_refine(skill, cluster)
            update_skill(skill[:id], **refined) if refined
            skill.merge!(refined)
          end
          minted << skill
        end
        minted
      end

      # -- Skill CRUD ------------------------------------------------------

      def mint_skill(name:, axiom_ids:, description: nil, trigger: nil,
                     steps: nil, tools: nil, source_project: nil, status: 'draft')
        name = name.to_s.strip
        return { error: 'skill name required' } if name.empty?

        ids = Array(axiom_ids).map(&:to_i).uniq.reject(&:zero?)
        return { error: 'at least one axiom id required' } if ids.empty?

        source_project = source_project.to_s.strip.empty? ? source_project_name : source_project
        binds = [name, description, trigger, JSON.generate(Array(steps)),
                 JSON.generate(Array(tools)), JSON.generate(ids), source_project, status]
        Mnemosyne.db.execute <<~SQL, binds
          INSERT INTO skills (name, description, trigger, steps, tools, axiom_ids, source_project, status, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
        SQL
        { id: Mnemosyne.db.last_insert_row_id, name: name, axiom_ids: ids }
      end

      def list_skills(limit: 100, status: nil)
        sql = 'SELECT id, name, description, trigger, steps, tools, axiom_ids, source_project, status, created_at, updated_at FROM skills'
        binds = []
        if status && !status.to_s.strip.empty?
          sql += ' WHERE status = ?'
          binds << status.to_s
        end
        sql += ' ORDER BY updated_at DESC, id DESC LIMIT ?'
        binds << limit
        Mnemosyne.db.execute(sql, binds).map { |r| decode_skill(r.transform_keys(&:to_sym)) }
      end

      def load_skill(id)
        row = Mnemosyne.db.execute('SELECT * FROM skills WHERE id = ?', [id]).first
        row && decode_skill(row.transform_keys(&:to_sym))
      end

      def update_skill(id, name: nil, description: nil, trigger: nil, steps: nil, tools: nil, status: nil)
        fields = []
        binds = []
        { name: name, description: description, trigger: trigger, status: status }.each do |col, val|
          next if val.nil?

          fields << "#{col} = ?"
          binds << val
        end
        { steps: steps, tools: tools }.each do |col, val|
          next if val.nil?

          fields << "#{col} = ?"
          binds << JSON.generate(Array(val))
        end
        return { error: 'nothing to update' } if fields.empty?

        fields << 'updated_at = CURRENT_TIMESTAMP'
        binds << id
        Mnemosyne.db.execute("UPDATE skills SET #{fields.join(', ')} WHERE id = ?", binds)
        { ok: true, id: id }
      end

      def remove_skill(id)
        Mnemosyne.db.execute('DELETE FROM skills WHERE id = ?', [id])
        { ok: true }
      end

      # -- Extraction & loading (cross-project) ----------------------------

      # Extract a skill as a self-contained, portable payload. The axiom
      # contents are embedded so the skill can be loaded into a cosmos that
      # has never seen its source notes.
      def export_skill(id)
        skill = load_skill(id)
        return { error: "skill ##{id} not found" } unless skill

        axiom_notes = skill[:axiom_ids].map { |nid| Mnemosyne.get_note(nid) }.compact
        {
          skill: skill.reject { |k, _| k == :id }.merge(axioms: axiom_notes),
          version: 1,
          exported_at: Time.now.utc.iso8601
        }
      end

      def export_skills(ids: nil)
        selected = Array(ids).reject(&:nil?)
        skills = selected.empty? ? list_skills(limit: 10_000) : selected.map { |i| load_skill(i) }.compact
        { skills: skills.map { |s| export_skill(s[:id])[:skill] }, version: 1, exported_at: Time.now.utc.iso8601 }
      end

      # Load an exported payload (the full envelope from `export_skill`, or a
      # bare `skill` hash) into the current context. Embedded axioms are
      # re-minted (deduped by content) and promoted; the skill is registered
      # under its name. Idempotent by name unless `force` is set.
      def import_skill(payload, force: false)
        payload = payload.transform_keys(&:to_sym) if payload.respond_to?(:transform_keys)
        skill = (payload[:skill] || payload).transform_keys(&:to_sym)
        name = skill[:name].to_s.strip
        return { error: 'skill name required' } if name.empty?

        if !force && skill_exists?(name)
          existing = Mnemosyne.db.execute('SELECT id FROM skills WHERE name = ?', [name]).first
          return { error: "skill '#{name}' already exists (##{existing['id']})" }
        end

        axiom_ids = import_axioms(skill[:axioms] || [], skill[:source_project])
        result = mint_skill(
          name: name,
          axiom_ids: axiom_ids,
          description: skill[:description],
          trigger: skill[:trigger],
          steps: skill[:steps],
          tools: skill[:tools],
          source_project: skill[:source_project],
          status: skill[:status] || 'draft'
        )
        return result if result[:error]

        result[:imported_axioms] = axiom_ids.size
        result
      end

      def import_skills(payloads)
        payloads = payloads[:skills] if payloads.is_a?(Hash) && payloads.key?(:skills)
        imported = []
        Array(payloads).each do |p|
          r = import_skill(p)
          imported << r
        end
        { imported: imported }
      end

      # -- Health (knows when something is wrong) --------------------------

      def audit
        problems = []
        all = list_skills(limit: 10_000)
        all.each do |s|
          problems << "skill ##{s[:id]} '#{s[:name]}' has no steps" if Array(s[:steps]).empty?
          missing = Array(s[:axiom_ids]).reject { |nid| Mnemosyne.get_note(nid) }
          problems << "skill ##{s[:id]} '#{s[:name]}' references missing axioms #{missing.inspect}" if missing.any?
        end
        all.group_by { |s| s[:name] }.each do |name, group|
          problems << "duplicate skill name '#{name}' (ids #{group.map { |s| s[:id] }.join(',')})" if group.size > 1
        end
        { skills: all.size, axioms: axioms(limit: 10_000).size, healthy: problems.empty?, problems: problems }
      end

      private

      def decode_skill(row)
        row[:steps] = Mnemosyne.safe_parse_json(row[:steps], [])
        row[:tools] = Mnemosyne.safe_parse_json(row[:tools], [])
        row[:axiom_ids] = Mnemosyne.safe_parse_json(row[:axiom_ids], []).map(&:to_i)
        row
      end

      def skill_exists?(name)
        Mnemosyne.db.execute('SELECT id FROM skills WHERE name = ? LIMIT 1', [name]).any?
      end

      def skill_name_for(cluster)
        counts = Hash.new(0)
        cluster.each do |a|
          (a[:tags] || '').split(',').map(&:strip).reject(&:empty?).each do |t|
            base = t.sub(/^facet:/, '')
            counts[base] += 1 unless GENERIC_TAGS.include?(base) || base.start_with?('map:', 'facet:')
          end
        end
        best = counts.max_by { |_, c| c }
        base = best ? best.first : 'emergent'
        base.tr('_-', ' ').split.map(&:capitalize).join(' ')
      end

      def import_axioms(axiom_payloads, source_project)
        Array(axiom_payloads).filter_map do |a|
          a = a.transform_keys(&:to_sym)
          content = a[:content].to_s.strip
          next if content.empty?

          # get_note returns comma-joined strings; create_note expects arrays.
          links = a[:links].is_a?(String) ? a[:links].split(',').map(&:strip).reject(&:empty?) : a[:links]
          tags  = a[:tags].is_a?(String)  ? a[:tags].split(',').map(&:strip).reject(&:empty?) : a[:tags]

          existing = Mnemosyne.db.execute(
            'SELECT id FROM project_notes WHERE content = ? LIMIT 1', [content]
          ).first
          if existing
            promote_axiom(existing['id'], reason: "imported skill axiom (#{source_project})")
            existing['id']
          else
            id = Mnemosyne.create_note(content: content, links: links, tags: tags, context_path: a[:context_path])
            promote_axiom(id, reason: "imported skill axiom (#{source_project})")
            id
          end
        end
      end

      # Best-effort flash refinement of a skill's name/description. Returns
      # nil on any failure — emergence must never depend on the fast model.
      def flash_refine(skill, cluster)
        return nil unless defined?(Conduit) && Conduit.respond_to?(:flash)

        ingredients = cluster.map { |a| "- #{a[:content]}" }.join("\n")
        out = Conduit.flash(
          [
            { role: 'system', content: 'You distill emergent skills from settled memories. ' \
                                       'Return a JSON object with exactly two keys: "name" (a short ' \
                                       'PascalCase skill name) and "description" (one line). No markdown.' },
            { role: 'user', content: "Axioms:\n#{ingredients}" }
          ],
          max_tokens: 200, temperature: 0.2
        )
        return nil if out.nil? || out.strip.empty?

        parsed = Mnemosyne.safe_parse_json(out[/\{.*\}/m] || out, nil)
        return nil unless parsed.is_a?(Hash)

        result = {}
        result[:name] = parsed['name'].to_s.strip if parsed['name'].to_s.strip != ''
        result[:description] = parsed['description'].to_s.strip if parsed['description'].to_s.strip != ''
        result.empty? ? nil : result
      rescue StandardError
        nil
      end

      def source_project_name
        if defined?(CONFIG) && CONFIG.respond_to?(:project_name) && CONFIG.project_name
          CONFIG.project_name.to_s
        elsif defined?(CONFIG) && CONFIG.respond_to?(:project_root)
          File.basename(CONFIG.project_root.to_s)
        else
          'unknown'
        end
      rescue StandardError
        'unknown'
      end
    end
  end
end