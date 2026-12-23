# Callscreen

AI phone call screener that answers forwarded calls via Telnyx Voice API (Call Control), screens callers with an LLM, transcribes voicemails with Whisper, and pushes notifications via ntfy. Italian-first, but works with any locale.

Stack: Rails 8.1, Ruby 3.4, SQLite, Solid Queue (no Redis/Sidekiq), Devise admin, Thruster, Dockerized.

---

## How it works

```
Inbound call → Telnyx Voice API → POST /telnyx/voice
                          ↓
                  tenant + contact + CallPolicy
                          ↓
        ┌─────────────────┼─────────────────┐
        ↓                 ↓                 ↓
   Hangup          Transfer           Screen
   (blacklist)     (whitelist)        play greeting
                                            ↓
                                     record speech
                                            ↓
                                  recording.saved
                                            ↓
                                  ScreeningJob
                                Whisper + LLM
                                            ↓
                          ┌─────────────────┼─────────────────┐
                          ↓                 ↓                 ↓
                       Hangup        Voicemail          Uncertain
                       (spam)        (legit)            voicemail
                                            ↓
                                     ntfy push
```

---

## Required environment variables

| Variable | Purpose |
|---|---|
| `RAILS_MASTER_KEY` | Decrypts `config/credentials.yml.enc` |
| `APP_DOMAIN` | Public-facing host (e.g. `https://phone.example.com`); used to build greeting/recording URLs and for `config.hosts` |
| `WEBHOOK_TOKEN` | Legacy webhook auth token. **Optional once Telnyx Ed25519 signing is enabled.** |
| `TELNYX_PUBLIC_KEY` | Base64-encoded raw 32-byte Ed25519 public key from your Telnyx account. Required for signed-webhook verification. |
| `TELNYX_API_KEY` | Used to download recordings from `*.telnyx.com` |
| `OPENROUTER_API_KEY` | Authentication for the OpenRouter LLM classifier |
| `OPENROUTER_MODEL` | Model id, default `nvidia/nemotron-3-ultra-550b-a55b:free` (free, 2-4 s). OpenRouter withdraws free models without notice: every screened call then comes out "uncertain" with the reason `HTTP 404`, and this needs another id |
| `WHISPER_API_URL` | Faster-whisper service base URL, default `http://faster-whisper:8000` |
| `NTFY_URL` | Full ntfy topic URL for push notifications |
| `NTFY_TRUSTED_HOSTS` | Optional, comma-separated host names without scheme or port. A tenant's own ntfy URL must resolve to public addresses only, unless its host is the one in `NTFY_URL` or is listed here. Needed for a push server on a private network. Tenants can then reach any port on these hosts, so list only push servers. |
| `NTFY_PRIORITY` | Optional, default `default` |
| `FORWARD_NUMBER` | Optional E.164 number of last resort for trusted callers. They are transferred to the tenant's forward number, or to the tenant's own mobile number when that is empty, and only then to this one. |
| `RAILSDAV_API_URL` | Optional. Base URL of the railsdav-app contacts service (e.g. `http://railsdav:3000`). When set together with `RAILSDAV_API_TOKEN`, inbound calls from contacts found there are auto-allowed/blocked according to the per-contact / per-addressbook policy in railsdav. Lookup fails open: if railsdav is unreachable, calls proceed through the normal screening pipeline. With the same two variables set (no extra configuration), every finished non-spam call from a valid E.164 number is also reported to railsdav's `POST /api/call_events` in the background (best-effort, retried on transient failures); railsdav may then auto-create an unverified contact for an unknown caller or copy a family member's contact. Later lookups return `origin` / `via` for such contacts, and callscreen treats `origin: caller` as unverified — it is never auto-allowed or presented as a contact the operator saved. On the railsdav side you must also set `CALLSCREEN_API_TOKEN` (same value) **and** `CALLSCREEN_API_USERNAME` (the railsdav username/email whose addressbooks should be consulted). |
| `RAILSDAV_API_TOKEN` | Optional. Bearer token for `RAILSDAV_API_URL`. Must match `CALLSCREEN_API_TOKEN` set on the railsdav side. |
| `RAILSDAV_LOOKUP_TIMEOUT`, `RAILSDAV_LOOKUP_OPEN_TIMEOUT` | Optional, defaults `1.5` and `0.5` seconds. How long an incoming call waits for the contacts lookup before it goes through normal screening. |
| `PHONE_DEFAULT_COUNTRY` | Optional, default `IT`. Country used to read numbers written without a prefix. Must be the same value on the railsdav side, or the two services key one number differently. |
| `ADMIN_EMAIL` | Seed admin email |
| `ADMIN_PASSWORD` | Seed admin password (REQUIRED in production) |
| `SOLID_QUEUE_IN_PUMA` | Set to `1` to run the Solid Queue supervisor inside Puma; default off in dev, on in our Docker image |
| `WEBHOOK_TOKEN_FALLBACK` | Set to `1` to accept the legacy `?token=` auth path (matching `WEBHOOK_TOKEN`) during cutover. Off unless set to `1`; remove it once Telnyx-side signing is confirmed working. |
| `FORWARD_NUMBER_PREFIXES` | Optional, default `+39`. Comma-separated prefixes a tenant's forward-back number must start with. |
| `E2E_TENANT_SLUG` | Slug of the tenant that `SYNTHETIC_WEBHOOK_TOKEN` may act on. Required in production for the synthetic token to work at all; synthetic events for any other tenant are ignored. |
| `SENTRY_DSN` | Optional. When set, errors are reported to Sentry with PII filtered. |
| `SENTRY_TRACES_SAMPLE_RATE` | Optional, default `0.0` |
| `CALLSCREEN_TELNYX_USD_PER_MIN` | Optional, default `0.0070`. Price per minute used by the Costs page. |
| `CALLSCREEN_MOONSHOT_INPUT_USD_PER_1M`, `CALLSCREEN_MOONSHOT_OUTPUT_USD_PER_1M` | Optional, default `0` (free model). LLM price per million tokens used by the Costs page. |
| `BACKUP_KEEP_DAYS` | Optional, default `14`. Age in days after which `bin/rails db:backup` deletes old copies. |
| `TTS_VENV_PYTHON` | Optional. Python interpreter used to render phrases and cloned voices; set in the Docker image. |
| `RAILS_LOG_LEVEL` | Optional, default `info` |
| `RAILS_MAX_THREADS` | Optional, default `3` |
| `TZ` | Set to `Europe/Rome` in the Dockerfile so cron schedules + log timestamps use Rome time |

---

## First-run setup

### Local dev

```bash
bundle config set --local path 'vendor/bundle'
bundle install
bin/rails db:prepare
bin/rails db:seed     # creates admin user; ADMIN_PASSWORD must be set
bin/rails server      # http://localhost:3000
```

Run the test suite:

```bash
bin/rails db:test:prepare
bin/rails test
```

Local checks before opening a PR:

```bash
bin/rubocop
bin/brakeman --no-pager --exit-on-warn --exit-on-error
bin/bundler-audit
```

### Docker / production

The Dockerfile is multi-stage, runs as non-root, has a `HEALTHCHECK` against `/up`, and sets `TZ=Europe/Rome` plus `SOLID_QUEUE_IN_PUMA=1` so jobs run in the same container as the web server.

```bash
docker build -t callscreen .
docker run -d -p 80:80 \
  --env-file .env \
  -v $PWD/storage:/rails/storage \
  callscreen
```

Deployment is via an out-of-repo compose file. Persistent storage is mounted at `/rails/storage` so SQLite databases and voicemail recordings survive container restarts.

---

## Telnyx setup

1. **Create a Call Control (Voice API) application** in the Telnyx portal with this webhook URL:
   `https://<APP_DOMAIN>/telnyx/voice` (POST).
2. **Enable webhook signing** on the application. Copy the public key (Base64-encoded raw 32 bytes) and set it as `TELNYX_PUBLIC_KEY`.
3. **(Optional, during cutover)** Set both `WEBHOOK_TOKEN` and `WEBHOOK_TOKEN_FALLBACK=1` to also accept `?token=...` query-string authentication while signing is being set up. `WEBHOOK_TOKEN` alone does nothing. Remove `WEBHOOK_TOKEN_FALLBACK` once signing is verified. With neither `TELNYX_PUBLIC_KEY` nor the fallback, every webhook is refused and no call is answered; the boot log says so.
4. **Provision a phone number** and assign it to the Call Control application.
5. **Set the number trusted callers are transferred to**: the forward number in the tenant's profile (`/admin/profile/edit`). When it is empty the tenant's own mobile number is used, and `FORWARD_NUMBER` only when that is missing too.

### Rotating `WEBHOOK_TOKEN`

```bash
bin/rails callscreen:rotate_webhook_token   # prints a fresh token
```

Update env, restart, then update the Telnyx-side webhook URL in the dashboard (or, if signing is on, just remove the token).

---

## Upgrading

Before starting a new version on an existing installation, check these settings:

- `OPENROUTER_API_KEY` replaces `MOONSHOT_API_KEY`, and `OPENROUTER_MODEL` replaces `MOONSHOT_MODEL`. The old names are ignored, and without the new key calls are not classified. Transcripts are sent to OpenRouter.
- `TELNYX_PUBLIC_KEY` must be set. An installation that still relies on `?token=...` needs `WEBHOOK_TOKEN_FALLBACK=1`; the fallback used to be on by default.
- `E2E_TENANT_SLUG` is required if `SYNTHETIC_WEBHOOK_TOKEN` is set in production.
- `NTFY_TRUSTED_HOSTS` is needed if a tenant's own ntfy URL points at a private address on a host other than the one in `NTFY_URL`.
- `FORWARD_NUMBER_PREFIXES` is needed if a tenant forwards outside `+39`.
- `CALLSCREEN_MOONSHOT_INPUT_USD_PER_1M` and `CALLSCREEN_MOONSHOT_OUTPUT_USD_PER_1M` now default to `0`; set them for a paid model.

Save `storage/backups/` elsewhere first: every start deletes copies older than `BACKUP_KEEP_DAYS`, and an earlier version emptied the tenants' default phrase pools, which only an older copy still holds.

If you use railsdav, deploy it first: finished calls reported to an older version are lost.

Run `bin/rails callscreen:normalize_numbers` with the new image before starting it. It writes nothing, and lists tenants that will not save, rules without effect and numbers in an old format, and default phrase pools that were lost. The full procedure, including the steps after the deploy, is in [the ops runbook](docs/ops/security-and-backup-runbook.md#7-upgrading-an-existing-installation).

---

## Greeting catalog & voices

The greeting played at the start of every screened call is **selectable per tenant from the admin UI** (`/admin/profile/edit`). Two fields drive it:

- `greeting_variant` — one of 10 slugs in `app/models/greeting_catalog.rb` (`informal_tu`, `formal_lei`, `business_meeting`, `brief_lei`, `brief_tu`, `apologetic`, `direct`, `warm`, `email_first`, `bilingual_short`). Default: `informal_tu`. All variants share the same core message ("sono impegnato, ditemi di cosa avete bisogno…") and say that the call is recorded. A greeting you write yourself has to say it too. Greetings do not include an email address.
- `greeting_voice` — one of `if_sara`, `im_nicola` (Kokoro Italian voices) or `alice`/`man`/`woman` (Telnyx built-in fallback).

### Two-tier playback

1. **Pre-rendered Kokoro audio** (preferred). When `storage/greetings/<slug>/<voice>.wav` exists, the app issues a Call Control playback command pointing at `https://APP_DOMAIN/greetings/<slug>/<voice>.wav` and Telnyx fetches the file. Studio-quality voices, no per-call cost.
2. **Telnyx speak fallback**. When the audio file is missing, the app falls back to Telnyx's built-in TTS using the variant's text. The system never hangs even if the operator hasn't pre-rendered yet.

### One-time setup: install Kokoro and render audio

Kokoro is a free, local TTS engine (no API key, ~2 GB for model + torch). Install once on the host, then run the render script after every catalog edit:

```bash
# inside the callscreen project
python3 -m venv .venv
source .venv/bin/activate
pip install 'kokoro>=0.9.4' soundfile torch numpy

bin/render_greetings                               # all 10 variants × default voices
bin/render_greetings --voices if_sara              # only one voice
bin/render_greetings --variants informal_tu --force  # re-render one variant
```

Output goes into `storage/greetings/<slug>/<voice>.wav` (24 kHz mono WAV). The mounted `storage/` volume in the deployed container picks the files up immediately — no restart needed.

To add a new voice (e.g., `if_carlotta` if Kokoro adds it), append it to `Setting::ALLOWED_VOICES` in `app/models/setting.rb`, run `bin/render_greetings --voices if_carlotta`, restart.

## Data retention

Two retention windows, both configured via the admin Settings page:

| Setting | Default | What it deletes |
|---|---|---|
| `auto_delete_days` | 30 | The voicemail audio file (`storage/recordings/<sid>.wav`) and the row's `recording_local_path` |
| `auto_delete_transcripts_days` | 30 | `voicemail_transcript`, `screening_transcript`, and `ai_classification` columns on Call rows past this age |

Phone numbers on curated Contacts (named, whitelisted, or blacklisted) are retained indefinitely so blacklist/whitelist decisions continue to work across cleanup runs. The same window that scrubs transcripts also prunes (a) Call rows for calls rejected at `call.initiated` (rate limit, blacklist, rule, railsdav block, global spam DB — sources that never produce a recording) and (b) auto-created Contacts with no remaining calls and no operator data. Screened and legit Call rows keep `from_number` and the billing columns indefinitely. Calls rejected by `CallPolicy` never create a Contact row in the first place; the admin call-detail buttons (Block/Whitelist Number) and the ntfy actions re-create one on demand. To remove a contact from the address book without erasing its historical call records, delete it from **Contacts**; this is an unlink operation, not a privacy erasure. For verified erasure, use the retention/DSAR procedure and remove associated call audio and PII according to policy.
`CleanupRecordingsJob` runs daily at 03:00 Europe/Rome via Solid Queue's recurring scheduler (`config/recurring.yml`).

---

## Admin UI

Behind `/admin/login`. Devise with `:lockable` (5 failed attempts → 1-hour lock), `:timeoutable` (30-minute idle session), `:trackable` (records sign-in count, IP, last login). Rack::Attack rate-limits the login endpoint at 10 requests/5 minutes per IP and 5 requests/20 minutes per submitted email.

Pages:
- **Dashboard** — call counts (today + 30-day chart), contact stats, 15 most recent calls, 10 most recent admin audit-log entries
- **Calls** — paginated, filterable by status; search by phone number; per-call detail view with screening transcript, voicemail transcript, AI classification, recording playback. Per-call buttons: Mark Spam / Mark Legit / Block Number (each writes an `AuditLog` entry).
- **Contacts** — CRUD for caller records; `whitelisted` / `blacklisted` flags; auto-created on inbound calls that are answered or forwarded (rejected calls skip Contact creation; the row is re-created on demand by the call-detail / ntfy actions).
- **Rules** — prefix / regex / keyword rules with allow / block actions, priority ordering, hit-count tracking. Regex rules are validated for ReDoS at save time and bounded to 1s match time globally.
- **Settings** — operator-tunable values (greeting voice/language/text, voicemail prompt, spam sensitivity, max recording length, retention windows). All writes go through per-key validators; bad values surface as flash alerts.

---

## Operations runbook

| Symptom | Where to look |
|---|---|
| Webhook returning 401 | `Telnyx-Signature-Ed25519` header missing or `TELNYX_PUBLIC_KEY` wrong; OR (fallback path) `?token=` mismatch with `WEBHOOK_TOKEN`. Check `bin/rails log:tail` for the request_id. |
| Voicemails not being transcribed | Check `SOLID_QUEUE_IN_PUMA=1` is set in the deployed container, then `bin/rails callscreen:purge_failed_jobs` after fixing whatever raised. |
| ntfy not firing | Check the consecutive-failure warning in logs; verify `NTFY_URL` is reachable from the container. |
| OpenRouter rate-limited | Falls back gracefully to "uncertain" classification → caller is sent to voicemail. No action needed unless this is sustained. |
| Stuck call stuck in `screening` status | Likely the `/telnyx/screen` callback never arrived. Check Telnyx dashboard logs for the call SID. |
| Disk filling up | `auto_delete_days` cleanup not running; check Solid Queue dashboard or run `CleanupRecordingsJob.new.perform` manually. |

---

## Useful rake tasks

```bash
bin/rails callscreen:rotate_webhook_token             # generate a fresh token
bin/rails callscreen:reclassify[CALL_ID]              # re-run SpamClassifier on stored transcript
bin/rails callscreen:purge_failed_jobs                # clear failed Solid Queue jobs
bin/rails callscreen:normalize_numbers                # list numbers saved in an old format and other outdated rows; APPLY=1 rewrites the numbers
bin/rails callscreen:restore_default_pool SLUG=<slug> # show the default phrase pool a tenant lost, rebuilt from its calls; APPLY=1 restores it
```

---

## Architecture notes

- **No Redis, no Sidekiq.** Solid Queue runs in the same Puma process via the `solid_queue` plugin (gated by `SOLID_QUEUE_IN_PUMA=1`). The queue lives in a separate SQLite database (`storage/production_queue.sqlite3`).
- **Rate limits.** Rack::Attack throttles `/telnyx/*` at 60 req/min/IP and `/admin/login` at 10 req/5min by IP and 5 req/20min by email.
- **Webhook auth.** Ed25519 signatures with 5-minute timestamp drift; legacy `?token=` query string is a cutover fallback gated by `WEBHOOK_TOKEN_FALLBACK`.
- **PII filter.** `config/initializers/filter_parameter_logging.rb` masks `From`, `To`, `CallSid`, `SpeechResult`, `RecordingUrl`, `phone`, `transcript`, `screening_transcript`, `voicemail_transcript`, `name` in Rails logs; the Sentry initializer applies the same set to event payloads.
- **Call Control commands.** Playback, record, transfer, and hangup are issued via `CallControlClient` (JSON over HTTPS), not TeXML. Greeting WAVs are served from `/greetings/...` for Telnyx to fetch.
- **Recordings on disk.** Stored at `Rails.root/storage/recordings/<call_sid>.wav`. The `call_sid` is regex-validated at webhook entry (`/\A[A-Za-z0-9_-]{1,64}\z/`); `RecordingsController` only serves files whose name matches the same pattern, regardless of what's in `recording_local_path`.

---

## Testing

```bash
bin/rails db:test:prepare
bin/rails test                                # unit suite (does not load e2e/)
bin/rails test test/services/                 # only service tests
bin/rails test test/controllers/telnyx_controller_test.rb -n test_rejects_voice_webhook_with_malformed_CallSid
```

`bin/rails test` is the unit suite. It does **not** load `e2e/` (those files `ENV.fetch` at class load and would crash the unit run).

Live production e2e is **operator-only**: set `E2E_AGAINST` and `SYNTHETIC_WEBHOOK_TOKEN`, then `bundle exec rake e2e:run`. Mutation goes through `docker exec` against a deployed container. On a production target, `E2E_TENANT_SLUG=e2e` must also be set — the inspector fails closed (403) in production when the token is set without a scope slug.

CI runs the same e2e files against localhost with `E2E_RUNNER=local` (no Telnyx, Whisper, or Moonshot).

WebMock disables real network calls in the unit suite. Fixtures live in `test/fixtures/`. Admin users are created in test setup blocks rather than fixtures because Devise password hashing is awkward in YAML.

---

## License

[MIT](LICENSE). Copyright (c) 2026 nicolasacchi.
