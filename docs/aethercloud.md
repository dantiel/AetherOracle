# AetherCloud — gehostete Projekt-Daemons (Premium)

## Problem (Wurzel)

[AetherLink](../ruby/aether_link.rb) kennt **nur `localhost`** (`SCAN_RANGE 4550..4610`,
`http://127.0.0.1:port`). Der Daemon [standalone_daemon.rb](../ruby/standalone_daemon.rb)
muss also auf dem Gerät des Nutzers laufen. Alle Ausführungs-Pfade — `run_command`,
`create_task`, `invoke_in`, CLI — laufen über den Daemon. **Kein Daemon → der Agent ist stumm.**

AetherCloud schließt die Lücke: ein gehosteter, **always-on AetherDaemon pro Projekt**,
erreichbar über ein **WAN-fähiges AetherLink** mit Token-Auth. Premium: Speicher + Runtime
kosten Geld; ohne Cloud (oder eigenem VPS mit AetherLink) kann der Agent keine CLI-Kommandos
ausführen.

## Schichten

| Schicht | Baustein | Status | Aufgabe |
|---|---|---|---|
| L1 Control Plane | neuer SaaS-Backend-Service | TODO | Accounts, Billing/Metering, Projekt-Registry, Daemon-Orchestrierung |
| L2 Gateway | Edge / TLS / Auth | TODO | Bearer/mTLS, Routen `proj.aethercloud` → Daemon, Quotas, Live-Stream |
| L3 AetherDaemon | `standalone_daemon.rb` containerisiert | DONE (Auth) | 1:1 je Projekt, eigener `$project_root` + `.aether/`, identischer Wire-Contract |
| L4 AetherLink WAN | `ruby/aether_link.rb` + `lib/aetheroracle/wire.rb` + `lib/aetheroracle/link.rb` | DONE | gemeinsame `AetherWire`-Remote-Logik (`base_uri`/`auth_header`/`http_get`/`http_post`); `query/invoke/manifest` sprechen `https://` |
| L5 CLI | `aether cloud …` | DONE | link / list / invoke / unlink |

## Umgesetzt (dieser Stand)

- **`lib/aetheroracle/wire.rb`** — NEU: `AetherWire` als einzige Remote-Implementierung (stdlib-only,
  `base_uri`/`auth_header`/`http_get`/`http_post`), geteilt von `ruby/aether_link.rb` und `lib/aetheroracle/link.rb`.
- **`ruby/aether_link.rb`** — delegiert `base_uri`/`auth_header`/HTTP an `AetherWire`; `query`/`busy?`/`manifest`
  sprechen `https://`. `apply_annotations!` persistiert `url`/`token`/`token_env`.
- **`lib/aetheroracle/link.rb`** — stdlib-LINK-Tier ist WAN-fähig: `resolve_target` akzeptiert eine `https://`-URL
  (Token via `AETHER_TOKEN`); `invoke`/`manifest`/`sign` sprechen `AetherWire`.
- **`ruby/config.rb`** — `contexts_from` + `contexts_to_yaml` tragen `url`/`token`/`token_env`.
- **`ruby/standalone_daemon.rb`** — Cloud-Modus: `AETHER_AUTH_TOKEN` setzen ⇒ jede Route außer
  `/aether/heartbeat` verlangt `Authorization: Bearer <token>` (`AetherHTTPServer#authorized?`).
  Heartbeat bleibt offen (Health-Check durch Gateway).
- **`ruby/cli.rb`** — `aether cloud link <name> <https-url> [token]` · `cloud list` · `cloud invoke`
  · `cloud unlink`. Remote-Contexts landen als annotierte Peers in `.aethercodex` (`contexts:`).

## Offen (TODO)

- **Control Plane + Gateway** (separater Service): Accounts, Billing (Stripe/Credits), Storage-Metering
  (GB·h), Runtime-Metering (Daemon-Minuten), Container-Orchestrierung. Verträge siehe unten.
- **`aether cloud login/create/push/sync/usage`**: Provisionierungs- + Push-Befehle gegen die Control Plane.
- **metempsychosis über Cloud**: funktioniert bereits unverändert (`from_context: "mycloud"` etc.),
  da [metempsychosis_router.rb](../ruby/mnemosyne/metempsychosis_router.rb) nur `AetherLink.query/invoke` ruft.

## Verträge (Contracts)

### W1 — Daemon-Wire-Contract (existiert, Gateway proxied 1:1)

Alle Routen antworten JSON. Auth: `Authorization: Bearer <token>` auf **jeder** Route außer
`heartbeat` (Gate in `AetherHTTPServer#authorized?`). TLS endet am Gateway — der Daemon selbst
bleibt reines HTTP hinter dem Gateway.

| Route | Body → | Antwort |
|---|---|---|
| `GET /aether/heartbeat` | — | `heartbeat_payload` (offen, Health-Check) |
| `GET\|POST /aether/sessions` | — | `{ sessions: [...] }` |
| `POST /aether/invoke` | `{ prompt, memory?, active_companions? }` | `200 { answer, html, source_context }` · `400` leer · `409 { busy:true }` · `500 { error }` |
| `GET /aether/voices` | — | `{ voices: [...] }` |
| `POST /aether/speak` | `{ text, voice? }` | `200 { ok }` · `422` |
| `GET /aether/pending` | — | `{ questions: [...] }` |
| `POST /aether/respond` | `{ uuid, response }` | `200 { ok }` · `422` |
| `GET /aether/aegis` | — | `{ thinking, temperature, working_dir, summary, tags }` |

`invoke` ist **langlaufend** (Reasoning in Minuten): `AetherWire::READ_TIMEOUT = 180`,
Heartbeat-Breather alle 30 s. Das Gateway muss den Stream daher **durchhalten** (kein
Generikum-Timeout, kein Buffering-Kill), siehe G4.

### W2 — Control-Plane-API (L1, neu zu bauen)

Auth: **OAuth2** (Nutzer) + **Service-Token** (Daemon/Gateway). Alle Body-Payloads JSON.

| Methode & Pfad | Aufgabe | Antwort |
|---|---|---|
| `POST /v1/accounts` | Account anlegen | `{ account_id, plan }` |
| `GET /v1/account` | Plan + Quota | `{ plan, quota_gb_h, quota_daemon_min, credits }` |
| `POST /v1/projects` | Projekt provisionieren (Daemon + Volume + DB) | `{ project_id, url, token, status }` |
| `GET /v1/projects` | Liste | `{ projects: [{ project_id, name, url, status }] }` |
| `GET /v1/projects/:id` | Detail | `{ project_id, name, url, token?, storage_bytes, status }` |
| `DELETE /v1/projects/:id` | Projekt + Daemon zerstören | `204` |
| `POST /v1/projects/:id/token` | Token rotieren | `{ token }` |
| `POST /v1/projects/:id/push` | Snapshot hochladen (Storage) | `{ storage_bytes, revision }` |
| `GET /v1/projects/:id/usage` | Metering-Abrechnung lesen | `{ gb_h, daemon_min, cost }` |
| `GET /v1/billing/invoices` | Rechnungen/Credits | `{ invoices: [...] }` |

**Orchestrierung:** `POST /v1/projects` startet pro Projekt **1 Container** (`standalone_daemon.rb`
mit `AETHER_AUTH_TOKEN`) + **1 Volume** (`$project_root`/`.aether/` + Mnemosyne-DB). Statusübergang
`provisioning → running → paused → destroyed`; `paused` fährt den Daemon runter (spart Daemon-Minuten),
Storage bleibt gebührenpflichtig.

### W3 — Gateway-Contract (L2, neu zu bauen)

| # | Regel |
|---|---|
| G1 | TLS-Terminierung, `proj-<id>.aethercloud` → Daemon-Container (Reverse-Proxy) |
| G2 | Bearer-Validierung gegen die Control Plane (Token gehört zu diesem Projekt?); `heartbeat` bleibt offen |
| G3 | Quota-Enforcement: `429` + `Retry-After` bei erschöpfter GB·h-/Daemon-Minuten-Quota |
| G4 | `invoke`-Stream durchhalten (kein Idle-Timeout < READ_TIMEOUT; Proxy buffering aus) |
| G5 | Jede Anfrage emittiert **Metering-Events** an die Control Plane (asynchron, fire-and-forget) |

### W4 — Metering-Event (Gateway → Control Plane)

```json
{
  "project_id": "…",
  "kind": "gb_h" | "daemon_min" | "invoke",
  "amount": 0.0,
  "ts": "…"
}
```

Abrechnung: **GB·h** (Storage) + **Daemon-Minuten** (Runtime) + optionale Credits. `invoke`-Events
sind Beobachtung (kein Preismeter), dienen dem Fair-Use-Limit.

## Invarianten

1. Jede Cloud-`/aether/*`-Route verlangt Token-Auth; TLS endet am Gateway.
2. Pro Projekt: 1 Container + 1 Volume + 1 Mnemosyne-DB (kein geteilter Zustand).
3. Der Daemon ist der **einzige** Executor — kein roher CLI-Zugriff auf die Control Plane.
4. LAN-Discovery bleibt unverändert (Rückwärtskompatibel: ohne `AETHER_AUTH_TOKEN` kein Gate).