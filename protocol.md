# AetherOracle — protocol (limen.rb v1)

The wire contract every window speaks to reach the oracle. This is the boundary
that makes "one oracle, many voices" true across platforms.

## Transport

- HTTP/1.1 over LAN. The daemon (`ruby/standalone_daemon.rb`) binds `0.0.0.0`.
- Default port **4567** (`AETHER_PORT` override, `config.rb DEFAULT_CONFIG[:port]`).
- Discovery scan range **4550…4610** (mirrors `aether_link.rb AetherLink.SCAN_RANGE`).

## Endpoints

| Endpoint | Method | Purpose | Payload → Response |
|----------|--------|---------|--------------------|
| `/aether/heartbeat` | GET | discovery | → `{ name, port, path, version, capabilities, busy, agenda_count }` |
| `/aether/invoke` | POST | a turn | `{ prompt, type:"chat", from_context, active_companions? }` → `{ answer, html?, source_context? }` |
| `/aether/manifest` | GET | hoist agenda | → `{ name, count, pending, manifest:[…], updated_at }` |
| `/aether/manifest` | POST | sign intention | `{ kind, title, aspect?, body?, action?, payload?, priority?, from_context? }` → `{ ok, intention }` |
| `/aether/aegis` | GET | reasoning state | → `{ thinking, temperature, summary, tags, working_dir? }` |
| `/aether/voices` | GET | vox roster | → `{ voices: [{ name, locale, language }] }` |
| `/aether/speak` | POST | speak | `{ text, voice? }` → `{ ok }` |

## The Aethernaut's Manifest (framed JSON)

Companion suggestions are intentions. The manifest is **Pythia's agenda**: the
intention queue Aegis holds while companion aspects act polymorphically.

Over the æther the same manifest sails as HTTP: `GET /aether/manifest` hoists a
peer's freshly-updated agenda (any Aether OS pulls the shared course), and
`POST /aether/manifest` signs a new intention into that peer's manifest — one
queue, everywhere. The `aether_link.rb` client mirrors this as `AetherLink.manifest`
/ `AetherLink.sign_manifest`; the stdlib link tier exposes it as
`aetheroracle manifest <peer>` / `aetheroracle sign <peer> <kind> "title"`.

Locally the same manifest is also reached as daemon commands over the framed
protocol (STDIN/STDOUT or `--listen` socket):

| Command | Purpose |
|---|---|
| `agenda` | read the ordered pending + active intentions |
| `intent` | sign an intention: `{ kind, title, aspect?, glyph?, body?, action?, payload?, priority?, source? }` |
| `intent_take` | consume the next intention (mark active) |
| `intent_act` | resolve an intention into its polymorphic action descriptor |
| `intent_done` | complete it (`id`) |
| `intent_dismiss` | release it (`id`, `reason?`) |
| `intent_promote` | raise its priority (`id`, `priority`) |

Kinds: `suggestion` ✨ · `directive` 🎯 · `recovery` 🪡 · `ritual` 🔮 ·
`conjuration` 🌀 · `insight` 💠. The companion **riss** path also signs a
`recovery` intention (aspect `phoenix`) before emitting `recover_suggestion`, so
a torn thread is already the next chapter in the agenda.

## Invariants

1. Every turn resolves to `POST /aether/invoke` — never a hardcoded model call.
2. The companion roster is mirrored, not duplicated: `CompanionVoice` (intents) ↔
   `pythiaCompanions` (runtime) ↔ daemon `ready` frame ↔ `chamber.html`.
3. A turn never forces an app launch (snippets are non-modal).
4. `OracleConnectionStore` is the single persistence point for the last-reached peer.

## Versioning

This is the informal **v1**. It becomes a frozen, versioned contract (semver +
capability negotiation in `/aether/heartbeat.capabilities`) when the first
non-Apple shell (WinUI3/GTK) is wired, so all four shells converge on one truth.

## Mnemosyne-Kaskade (design)

The memory cascade. Mnemosyne is configured (`.aether`, `.aethercodex`), the
system behaves declaratively — yet every imperative command may change the
aether. Filesystem folders are the root edges of the cascade; contexts can be
wired otherwise (explicit edges, tag wavelengths, companion facets, task/seal
DAGs).

### Stufe 1 — context_path (implemented)

Every note is bound to the folder it was minted in. Recall ranks local (+6) >
ancestors (distance-decayed +4/d, min +1) > tag-resonant foreign branches. The
parent context is **observer-only**: child scopes whisper nothing upward — the
parent harvests, it does not hear.

### Stufe 2 — fragments (implemented)

Fragments are **notes as metaformat**: same shape (content/tags/links/
context_path), same cascade resonance, but transient — every fragment carries
a TTL (default 3600 s) and decays; expired ones are purged lazily on recall.
Freshness is a voice in the score, and fragments share the polymorphic token
substrate with notes.

The promotion ladder is now partially automated:

1. **Fragment** — a transient working thought. Decays unless promoted.
   (`fragment` / `recall_fragments`; Ouroboros `promote!` lifts sync-markers
   into durable notes.)
2. **Note** — a durable inscription (`remember`/`create_note`).
3. **Axiom** — *gesichertes Wissen*: a note that has *settled* — an invariant
   of the project cosmos. Promoted explicitly (`axiom_promote`) or by tag
   (`axiomize!` promotes notes tagged `axiom`/`invariant`); `axiom_candidates`
   surfaces corroborated notes for review without mutating anything.
4. **Skill** — EMERGENT: not a rung *below* axiom but a *composition of*
   several axioms. Axioms that share a non-generic tag (or a specific
   subfolder context) crystallize into one reusable procedural unit
   (`skill_emerge!`) recording its recipe (steps + tools), its constituent
   axiom ids, and its provenance. Skills are **portable**: `skill_export`
   yields a self-contained payload (axiom contents embedded) that
   `skill_import` loads into another cosmos (deduped by content and name).

### Stufe 3 -- token substrate (implemented) and the neural horizon

Every note and fragment is stored a second time as a term vector
(`memory_tokens`: unit_type/unit_id/token/weight/**kind**, polymorphic).
The substrate is **channeled** -- one network, many observers:

* **content** -- free-text tf weights. Raw markdown alone cannot deliver
  semantic emphasis without special training, so it is only one channel.
* **tag** -- the deliberate semantic emphasis: human-annotated anchors as
  their own vectors. Compound tags (`quantum_gravity`) split into word
  parts so free-text queries resonate with every component. Channel
  weights make tags count double by default.
* **path** -- the structural trace of the cascade (context_path).

A query is a content-channel vector projected onto each channel of every
unit; the channel similarities blend with configurable weights
(`channel_weights:`, default content 1x / tag 2x / path 1x). Search
algorithms are **lenses** over the same substrate:

* `lens: :blend` (default) -- token resonance + cascade + channel-blended
  cosine + freshness, all voices on one score.
* `lens: :vector` -- the pure vector path (`recall_by_vector`): cosine
  only, no literal LIKE filter. The search style the neural Mnemosyne
  speaks.
* `lens: :resonance` -- the pre-vector voice: tokens + cascade, cosine
  silent.

Horizon: embeddings replace tf weights, learned matrices replace cosine --
a small neural Mnemosyne where notes themselves are the tokens, and each
search algorithm collapses the quantum-gravity sink differently.

### Stufe 4 -- emergent skills (implemented)

The cascade's *emergent* rung. Where Ouroboros lifts a transient fragment into
a durable note, Skills compose durable notes into a procedural unit. One axiom
is a fact; several axioms that resonate (a shared domain tag, or a shared
subfolder) compose a *capability*.

* **Axiom status** — `project_notes.status` flips `note -> axiom` via
  `Mnemosyne.axiom_promote` (explicit) or `axiomize!` (promotes notes tagged
  `axiom`/`invariant`/`settled`). `axiom_candidates` is the non-mutating gaze:
  it reports what *looks* axiomatic (tagged-but-unpromoted, or corroborated by
  duplicated content) so the oracle surfaces before it acts.
* **Emergence** — `skill_emerge!` clusters axioms by shared non-generic tags
  (or a shared *specific* context — the bare project root is not a domain) and
  crystallizes each cluster of >= `min_cluster` (default 2) axioms into a
  `skills` row: `name`, `description`, `trigger`, `steps`, `tools`,
  `axiom_ids`, `source_project`. Idempotent by name; optional flash
  refinement (`flash.skill`) when a distinct fast model is configured.
* **Extraction & loading** — `skill_export` produces a self-contained payload
  (the skill plus its embedded axiom contents, `version: 1`); `skill_import`
  loads it into another cosmos, re-minting axioms (deduped by content) and
  promoting them. `skills_export`/`skills_import` move whole skill sets.
* **Health** — `skills_audit` knows when the cascade is wrong: dangling axiom
  references, skills with no steps, duplicate names. `aether veil --check`
  reports skill health and fails non-zero on a broken skill set.

The emergent rung closes the loop the documented ladder always implied: the
cascade does not merely *store* settled knowledge — it *recombines* it into
portable capability that one project cosmos can hand to another.