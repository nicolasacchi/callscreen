# Ops runbook — P0 security & durability actions

These are the deploy-side P0 items from a code review
of the app. They touch the
compose host and secrets, so they are performed by the operator, not in the app
repo. Do them together — several are interdependent.

## 1. Rotate the synthetic webhook token; remove committed compose defaults (MT-1 / SEC-6 / OPS-4)

A compose file (out of repo) must not ship real secret values as `:-`
defaults: a missing env var would silently go live with a committed credential:

```yaml
# BEFORE (callscreen service env block) — committed defaults are live if unset:
- SYNTHETIC_WEBHOOK_TOKEN=${CALLSCREEN_SYNTHETIC_WEBHOOK_TOKEN:-<token>}
- ADMIN_PASSWORD=${CALLSCREEN_ADMIN_PASSWORD:-<password>}
```

The synthetic token bypasses Telnyx Ed25519 verification and (when set) unlocks
`/e2e/*` inspector reads + `X-E2E-Now` clock injection.

Steps:
1. Generate a fresh token: `openssl rand -hex 32`.
2. Store it (and a real admin password) in the operator secret store, then set in the compose-host `.env`:
   ```
   CALLSCREEN_SYNTHETIC_WEBHOOK_TOKEN=<new token>   # OR leave unset in prod (see step 4)
   CALLSCREEN_ADMIN_PASSWORD=<strong password>
   ```
3. Change the compose lines to **fail-closed** (no `:-` default):
   ```yaml
   - SYNTHETIC_WEBHOOK_TOKEN=${CALLSCREEN_SYNTHETIC_WEBHOOK_TOKEN}
   - ADMIN_PASSWORD=${CALLSCREEN_ADMIN_PASSWORD}
   ```
4. **Preferred:** do not run e2e against prod at all — leave
   `CALLSCREEN_SYNTHETIC_WEBHOOK_TOKEN` unset in prod (the `/e2e/*` surface and
   synthetic webhook then return 401 and are invisible) and point the e2e suite
   at a staging target. If you must keep it enabled on prod, also set
   `CALLSCREEN_E2E_TENANT_SLUG=e2e` (see step 5).
5. Recreate the container: `docker compose -f compose.yml up -d callscreen`.
6. Verify: `curl -s -o /dev/null -w '%{http_code}' 'https://phone.example.com/e2e/tenant?slug=default'` returns **401** in prod.

## 2. Confine the e2e inspector to the fixture tenant (defense-in-depth, MT-1)

The app scopes `/e2e/*` reads to a single tenant when `E2E_TENANT_SLUG` is
set, and as of the fail-closed hardening **refuses (403) all inspector
requests in production when the token is set but the slug is not** — unscoped
full-table reads behind a single shared token are no longer served. If you
keep the synthetic token enabled on prod, setting the slug is now mandatory.
Set in the compose-host `.env`:

```
CALLSCREEN_E2E_TENANT_SLUG=e2e
```

and add `- E2E_TENANT_SLUG=${CALLSCREEN_E2E_TENANT_SLUG}` to the callscreen env
block. A leaked token then cannot enumerate other tenants' calls/contacts.

## 3. Enable Sentry (OPS-2)

Without `SENTRY_DSN`, all `Sentry.capture_exception` calls are no-ops and the
operator is blind to screening failures. Set in the compose-host `.env`:

```
CALLSCREEN_SENTRY_DSN=<dsn from sentry.io>
```

and add `- SENTRY_DSN=${CALLSCREEN_SENTRY_DSN}` to the callscreen env block.
(Independently, `ScreeningJob`/`TranscribeRecordingJob` now push an ntfy alert
to the tenant on terminal failure, so failures surface even without Sentry.)

## 4. Nightly SQLite backups (OPS-1)

All business state lives in `storage/*.sqlite3` on one bind mount, which needs a
backup. The app now ships a WAL-safe `db:backup` rake task (`lib/tasks/backup.rake`,
`VACUUM INTO` → `storage/backups/`, keeps 14 days). Add a host cron entry:

```cron
0 3 * * *  docker exec callscreen ./bin/rails db:backup >> /var/log/callscreen-backup.log 2>&1
# Also copy storage/backups to another machine.
```

Restore: stop the container, copy a snapshot over `storage/production.sqlite3`
(and `production_queue.sqlite3`), start the container.

Run a pre-deploy backup before any migration: `docker exec callscreen ./bin/rails db:backup`.

## 5. Rebuild after the .dockerignore change (OPS-3)

`.dockerignore` now excludes `/.venv` and `/.hf_cache` (the 8.5 GB host venv was
being baked into the image via `COPY . .`). Rebuild and confirm the image shrank:

```
docker compose -f compose.yml build callscreen
docker run --rm --entrypoint sh <image> -c 'ls /rails/.venv 2>/dev/null && echo PRESENT || echo absent'  # → absent
```

## 6. faster-whisper healthcheck + dependency ordering (OPS-10)

The faster-whisper sidecar has no healthcheck and callscreen has no `depends_on`
it, so a down/loading Whisper silently downgrades screened calls to "unknown".
(The app side is now hardened — WhisperClient raises TransportError and
ScreeningJob retries + alerts on terminal failure — but the container should
still be observable.) Add to the faster-whisper service in
`compose.yml` (out of repo):

```yaml
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:8000/health"]   # or /v1/models
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 60s   # the medium model takes time to load
```

and on the callscreen service:

```yaml
    depends_on:
      faster-whisper:
        condition: service_healthy
```

Keep the model in memory. By default the sidecar unloads it after five idle
minutes, and the next call waits for the reload: 25 seconds on a quiet host,
almost two minutes on a busy one, which is long enough to time out the
transcription and delay the notification by several minutes. On a CPU, `int8`
also transcribes faster and needs about 1.4 GB instead of 6.5:

```yaml
    environment:
      - WHISPER__TTL=-1
      - WHISPER__COMPUTE_TYPE=int8
```

The model still loads on the first transcription after a restart, so send one
yourself. `PRELOAD_MODELS` does not help: this version registers the model
without loading it.

```
docker exec callscreen ./bin/rails runner \
  'puts WhisperClient.new(Dir["storage/greetings/*/*/*.wav"].first).transcribe'
```

Also pin the sidecar image by digest (not `:latest-cpu`) so a breaking upstream
image change can't roll in silently:

```yaml
    image: fedirz/faster-whisper-server@sha256:<digest>
```

## 7. Upgrading an existing installation

Before, with the old version still running:

1. Save the backups. Every `db:backup`, including the one at container start,
   deletes copies older than 14 days, and step 9 may need an older one:
   ```
   docker exec callscreen cp -a storage/backups storage/backups-saved
   ```
   Keep a second copy off the host.
2. Note whether migration `20260911000000` has already run. The way back
   depends on it:
   ```
   docker exec callscreen ./bin/rails db:migrate:status:primary | grep 20260911000000
   ```
   `up` means it has. `down`, or no output, means it has not.
3. Go through the settings listed under "Upgrading" in the README. The boot log
   has a `config:` error line when no webhook authentication is configured and
   when `OPENROUTER_API_KEY` is blank.
4. Deploy railsdav first. callscreen posts finished calls to
   `/api/call_events` and choices about a number to
   `/api/contacts/set_policy`; an older railsdav answers 404 and neither is
   sent again.
5. With the new image and the current database, before starting the server:
   ```
   docker compose -f compose.yml run --rm --no-deps callscreen ./bin/rails callscreen:normalize_numbers
   docker compose -f compose.yml run --rm --no-deps callscreen ./bin/rails callscreen:publish_local_choices
   ```
   These are dry runs. The first lists tenants that will not save (their profile
   form is stuck until corrected), keyword rules with action "allow" (they have
   no effect and the upgrade deactivates them), numbers in an old format,
   collisions, and tenants whose default phrase pool was lost. Resolve the
   collisions by hand and note the `tenant_phrases` count for step 8. The
   second lists the numbers blocked or let through here that are saved in
   railsdav without a choice of their own; it needs railsdav to answer.
6. Add a fresh `db:backup` to the saved copies. The first cleanup at 03:00
   applies the retention rules to the whole history: it permanently deletes
   rejected calls older than the transcript retention, and contacts with no
   calls and no operator data.

The switch, when nobody is on the line. Run these one at a time and go on only
when the one before succeeded. No call is answered until the last:

```
docker compose -f compose.yml stop callscreen
docker compose -f compose.yml run --rm --no-deps -e APPLY=1 callscreen ./bin/rails callscreen:normalize_numbers
docker compose -f compose.yml run --rm --no-deps -e APPLY=1 callscreen ./bin/rails callscreen:publish_local_choices
docker compose -f compose.yml up -d callscreen
```

- The old version has to be stopped first: it could not run the retries that
  `publish_local_choices` may queue.
- `publish_local_choices` skips numbers in an old format, so they are rewritten
  before it.
- Do not start the new version before the choices are sent. From then on
  railsdav decides for the numbers saved there, and at a contact's next call
  its answer replaces the local block or permission. If railsdav does not
  answer, the command stops without changing anything: run it again. Without
  railsdav it has nothing to send.
- The migrations run at the start, `20261223000001` among them (call modes,
  quiet hours, routing, two new call states).

After:

7. `/up` answers 503 until the `notifications` worker has registered. A
   separately configured worker container must consume that queue too, or no
   push is sent. It is one more process: check the container's memory limit.
8. Run the first dry run again: the `tenant_phrases` count must be unchanged,
   and only numbers left for you to correct by hand may still be listed:
   ```
   docker exec callscreen ./bin/rails callscreen:normalize_numbers
   ```
9. If the dry run warned about an empty default phrase pool, restore it. An
   earlier version of migration `20260911000000` emptied the table, and callers
   without phrases of their own have heard one single greeting since. Find the
   last saved copy that still has rows:
   ```
   docker exec -i callscreen ./bin/rails runner - <<'RUBY'
   Dir["storage/backups-saved/*-primary-*.sqlite3"].sort.each do |file|
     db = SQLite3::Database.new(file, readonly: true)
     puts "#{file}: #{db.get_first_value('SELECT COUNT(*) FROM tenant_phrases')}"
     db.close
   end
   RUBY
   ```
   Then put its path in the first line below. Pools that are not empty are left
   alone:
   ```
   docker exec -i callscreen ./bin/rails runner - <<'RUBY'
   backup = "storage/backups-saved/<file>.sqlite3"
   abort "#{backup} not found" unless File.exist?(backup)
   db = ActiveRecord::Base.connection
   db.execute("ATTACH #{db.quote(backup)} AS b")
   db.execute(<<~SQL)
     INSERT INTO tenant_phrases (tenant_id, phrase_id, position, created_at, updated_at)
     SELECT o.tenant_id, o.phrase_id, o.position, o.created_at, o.updated_at FROM b.tenant_phrases o
     WHERE o.tenant_id IN (SELECT id FROM main.tenants)
       AND o.phrase_id IN (SELECT id FROM main.phrases)
       AND o.tenant_id NOT IN (SELECT tenant_id FROM main.tenant_phrases)
   SQL
   puts "tenant_phrases: #{TenantPhrase.count}"
   RUBY
   ```
   If no copy has rows, rebuild the pool from the call history. The first
   command only shows the result; compare it with what you remember:
   ```
   docker exec -e SLUG=<tenant slug> callscreen ./bin/rails callscreen:restore_default_pool
   docker exec -e SLUG=<tenant slug> -e APPLY=1 callscreen ./bin/rails callscreen:restore_default_pool
   ```
   If that shows no pool either, tick the phrases again under Profile.
10. At a quiet time, render the tenants' own phrases again, so they also exist in
    the voice for the other language:
    ```
    docker exec callscreen ./bin/rails runner 'Phrase.where.not(tenant_id: nil).find_each { |p| PhraseRenderJob.perform_later(p.id) }'
    ```
11. The upgrade changed the text of the shared greetings and queued their audio.
    Until it is ready callers hear the old recording. Check that this prints
    only `rendered`; queue anything `failed` again as in step 10, with
    `where(tenant_id: nil, render_status: "failed")`:
    ```
    docker exec callscreen ./bin/rails runner 'p Phrase.where(tenant_id: nil).group(:render_status).count'
    ```
12. Place two real calls. From an unknown number: check that the greeting says
    the call is recorded, then the push, the recording and its playback. From a
    contact who is let through: the phone rings with a push, and when you do not
    answer the caller reaches the voicemail. If the mobile diverted the call
    itself, it goes straight to voicemail.
13. Pushes sent by the old version still show its buttons. "Whitelist" no longer
    exists and ntfy shows an error; make the choice on the call page instead.
    The other two work until they expire, 48 hours after the push.

To go back, stop the new version when nobody is on the line, then revert with
the new image only the migrations this upgrade applied, before starting the old
one:

- `20260911000000` was `up` in step 2:
  `./bin/rails db:rollback:primary STEP=4`. Never revert that migration here:
  the old image would run its own version again, which empties the default
  phrase pools.
- It was not: `./bin/rails db:rollback:primary STEP=5`. The two dropped
  `phrase_rotation_*` columns come back empty.

In both cases:

- The deactivated rules stay inactive, and the greetings go back to the text
  that does not say the call is recorded.
- Calls in the states `voicemail_answering` and `voicemail_prompt_playing`,
  which the old version does not know, are set to `done`. Nothing hangs them
  up, records them or sends a push about them, and they keep the status
  `recording`: that is why nobody should be on the line.
- Call modes, quiet hours and the reasons shown on the call page are deleted.
- The old version knows no "voicemail" choice and screens those contacts. It
  does not save a profile whose forward number is a SIP address: enter a phone
  number first.

## Pin the Python TTS supply chain (SUP-1 / SUP-2 / P2-10)

The Dockerfile's `tts_build` stage installs `uv` via `curl | sh` and then
`torch` / `chatterbox-tts` / `kokoro` / `soundfile` / `numpy` unpinned — builds
are not reproducible and a compromised/yanked release flows straight in. This
needs a build host (the resolve must run somewhere with the wheels available),
so it's operator-side. Procedure:

1. In a throwaway build of the `tts_build` stage, freeze the resolved set with
   hashes:
   ```bash
   /opt/tts_venv/bin/python -m pip install uv
   uv pip compile --generate-hashes --output-file scripts/requirements-tts.lock \
     - <<'EOF'
   torch
   chatterbox-tts
   kokoro>=0.9.4
   soundfile
   numpy
   EOF
   ```
   (Use `--index-url https://download.pytorch.org/whl/cpu` for the torch wheel.)
2. Commit `scripts/requirements-tts.lock`; change the Dockerfile install to
   `uv pip sync --require-hashes scripts/requirements-tts.lock`.
3. Pin `uv` itself (`UV_VERSION=<ver>` in the install invocation) and the
   `ruby:3.4.13-slim` base by digest.
4. Once the manifest exists, add a `pip` ecosystem entry to
   `.github/dependabot.yml` and a `pip-audit` step to CI.
```
