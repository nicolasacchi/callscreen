# Callscreen

AI-screened call routing for an Italian-primary multi-tenant operator.
Telnyx Voice API webhooks in → AI screening (Whisper transcription +
OpenRouter LLM classification) → ntfy push out. One Telnyx number
serves multiple tenants, routed by `dedicated_number` or SIP
`History-Info` header at `phone.example.com`.

## Stack

- Rails 8.1.4 / Ruby 3.4.13
- SQLite + Solid Queue (no Postgres / Redis / Sidekiq)
- Devise multi-tenant on the `Tenant` model (renamed from `AdminUser`
  to free up the `Admin::` controller namespace)
- Telnyx Voice API (Call Control); Ed25519-signed webhooks
- Kokoro + Chatterbox (multilingual + clone) for TTS
- faster-whisper (whisper-medium) for transcription, sidecar service
- Deployed via traefik docker-compose at `compose.yml` (out of repo)

## Run / test commands

```
bundle exec bin/rails test                # unit suite (run from repo root)
bundle exec brakeman -q                   # security scan, must stay clean
bin/synthetic_call --watch                # one synthetic call against prod
bundle exec rake e2e:run                  # live e2e (needs E2E_AGAINST + SYNTHETIC_WEBHOOK_TOKEN)
docker compose -f compose.yml build callscreen
docker compose -f compose.yml up -d callscreen
```

Migrations run automatically on container start via `bin/docker-entrypoint`.

## Where things live

| Concern | Path |
|---|---|
| Telnyx webhook dispatcher | `app/controllers/telnyx_controller.rb` |
| Per-call ring/voicemail/screen/reject decision | `app/services/call_policy.rb` |
| Which phone to ring, and whether it can | `app/services/forward_plan.rb`, `app/services/sip_headers_parser.rb` |
| Changing what happens when a number calls | `app/services/contact_policy_setter.rb`, `app/controllers/concerns/sets_call_policy.rb` |
| What the console shows as the current choice | `app/services/current_call_policy.rb`, `app/views/admin/shared/_call_policy.html.erb` |
| Call modes and quiet hours | `Tenant#current_call_mode`, `app/controllers/admin/call_modes_controller.rb` |
| Auto-blacklist after N spam calls | `app/services/auto_blacklist_policy.rb` |
| Classifier thumbs-up/down feedback | `app/services/classifier_feedback.rb` |
| Phrase / greeting selection | `app/services/phrase_pool_resolver.rb` |
| Time-of-day slot resolver | `app/services/time_of_day_slot.rb` |
| Day-of-week slot resolver | `app/services/day_of_week_slot.rb` |
| Caller language resolution | `app/services/language_resolver.rb` |
| Whisper client | `app/services/whisper_client.rb` |
| Transcription after a Whisper outage | `app/jobs/late_transcription_job.rb` |
| LLM classifier, daily test, credit | `app/services/spam_classifier.rb`, `app/jobs/classifier_canary_job.rb`, `app/services/open_router_credit.rb` |
| Push while the phone rings / after the call | `app/services/ring_notifier.rb` / `app/jobs/notify_job.rb` |
| Push texts, caller number description, buttons | `app/services/call_push_text.rb`, `caller_number_info.rb`, `ntfy_call_buttons.rb`, `config/locales/pushes.{it,en}.yml` |
| Weekly digest | `app/jobs/weekly_digest_job.rb`, `app/jobs/owner_digest_job.rb` |
| ntfy notifier + action token | `app/services/ntfy_notifier.rb`, `app/services/ntfy_action_token.rb` |
| ntfy action endpoints | `app/controllers/ntfy_actions_controller.rb` |
| railsdav integration (contacts lookup, choices per number, spam reports, call events) | `app/services/railsdav_*.rb`, `app/jobs/railsdav_policy_job.rb`, `app/jobs/railsdav_call_event_job.rb`, `app/jobs/report_spam_globally_job.rb` |
| Signed greeting URLs (clone voices) | `app/services/greeting_signature.rb` |
| Voice clone | `app/jobs/voice_clone_render_job.rb`, `scripts/clone_render.py` |
| Phrase render | `app/jobs/phrase_render_job.rb`, `scripts/render_phrase.py` |
| Voice per call | `app/services/voice_selector.rb`, `Tenant#next_rotated_voice!` |
| Listening check of rendered greetings | `app/services/greeting_check.rb`, `greeting_selection.rb`, `greeting_warning.rb` |
| Synthetic call (CLI + lib) | `bin/synthetic_call`, `scripts/synthetic_call.rb`, `lib/synthetic_call.rb` |
| Live e2e suite | `e2e/` (NOT under `test/`) |
| E2E inspector JSON endpoints | `app/controllers/e2e_inspector_controller.rb` |
| Recording playback | `app/controllers/recordings_controller.rb`, `app/services/recording_downloader.rb` |
| Greeting WAV serving | `app/controllers/greetings_controller.rb`, `app/lib/greetings_storage.rb` |
| Admin views | `app/views/admin/`, layout in `app/views/layouts/admin.html.erb` |
| Watchdog / reconciliation layer | `app/jobs/sweep_stuck_calls_job.rb`, `reconcile_stuck_screenings_job.rb`, `requeue_stuck_renders_job.rb`, `cleanup_recordings_job.rb`, `operator_health_watchdog_job.rb` (schedules in `config/recurring.yml`) |

## Tenant resolution

`TelnyxController#resolve_tenant` matches in this order — **not** by
`mobile_number`:

1. `Tenant.find_by(dedicated_number: to)` — Telnyx-side number that
   identifies the tenant
2. `Tenant.find_by(mobile_number: SIP History-Info origin)` — for
   carrier-forwarded calls (Italian Telecom Italia uses RFC 7044
   History-Info, NOT RFC 5806 Diversion)
3. `Tenant.default`

Setting up a new tenant for a Telnyx number → set `dedicated_number`,
not just `mobile_number`. The e2e fixture rediscovered this the hard
way.

## Call decision

railsdav holds the choice (`allow`, `screen`, `voicemail`, `block`) for every
number its owner saved: contact, else group, else address book.
`contacts.whitelisted/blacklisted` are a local copy for when railsdav does not
know the number or does not answer. `ContactPolicySetter` is the only way to
change a choice: it writes the local copy and the audit row, then tells
railsdav at once; if that fails, `RailsdavPolicyJob` retries.

`CallPolicy.decide` (pure), first match wins:

1. Blocked by the owner (railsdav, else the local copy) → reject, no push
2. Rate limit → silent reject; exempt when let through or sent to voicemail
3. railsdav decides (`Result#decides?`) → its choice; on `screen` a block
   rule still rejects. Local flags and the global spam list are not consulted
4. Otherwise: local whitelist → ring; global spam list → reject; first
   matching number rule → reject or ring; else screen

Then the call mode applies: `quiet` sends callers let through only by the
address book's default to voicemail (contact, group and whitelist still ring);
`open` lets through everybody who would be screened by default. A mode chosen
by hand (dashboard) lasts until `call_mode_until`; otherwise `quiet_from_hour`
to `quiet_to_hour` in the tenant's zone means `quiet`. `normal` with an end
lifts the quiet hours for one night.

A contact railsdav created by itself carries an automatic `screen`, which is
nobody's choice: such a number goes through step 4.

## Ring and voicemail

`ForwardPlan.for` picks the target (`forward_back_number` → `mobile_number` →
`ENV["FORWARD_NUMBER"]`, a number or a SIP address) and says why it should not
be rung: `no_target`, `own_number`, `diverts_everything`, `already_rang`.
Without a ring the caller goes to voicemail, without questions.

- Ring: `transfer_dialing` (caller's leg unanswered, 15 s) → `bridged`. The
  hangup of the dialled leg while still `transfer_dialing` means nobody
  answered → voicemail. That leg has no Call row; it is recognised by
  `client_state` `ring:<call id>`.
- Voicemail: `voicemail_answering` → `voicemail_prompt_playing` →
  `recording` → `done` + `TranscribeRecordingJob`.
- Loop guard: a ringing phone that diverts the call back to us is recognised
  in `ringing_call_came_back?` and rejected without a Call row, which sends
  the original caller to voicemail.

Steps between states go through `claim` (one UPDATE), because Telnyx repeats
events and delivers them out of order. `Call#routing` keeps what was decided
and why (`disposition`, `basis`, `group`, `mode`, `ring_skip`, `ring`,
`ring_push`).

## Phrase / greeting selection

`PhrasePoolResolver#resolve!` runs a 7-tier fallback. Every tier
filters through `Phrase.rendered.with_text(lang).matching_day(day)`:

1. Direct contact pool, time-of-day matched
2. Tag-matched pool, time-of-day matched
3. Tenant default pool, time-of-day matched
4. Direct contact pool, time-of-day = `any`
5. Tag-matched pool, time-of-day = `any`
6. Tenant default pool, time-of-day = `any`
7. Static fallback: `Phrase.find_by(slug: tenant.greeting_variant)` →
   any rendered shared phrase

Cursor advance: only the *owning* tier increments its cursor. Empty
tiers don't bump anything. Per-contact cursor lives on
`Contact#phrase_rotation_index`; tenant cursor on
`Tenant#phrase_rotation_index`.

The TOD slot boundaries (`tod_morning/afternoon/evening/night_hour`)
and `time_zone` are tenant-configurable from the admin profile form
("Schedule" section); `TimeOfDaySlot` falls back to Europe/Rome and
6/12/18/22 when unset.

## Voice rotation

Picked once per call via `VoiceSelector.for_call!`, cached on
`Call#selected_voice`. `play_greeting`, `play_goodbye`, and
`play_voicemail_prompt` all call this, so the rotation moves on once per
call regardless of how many audio segments fire.

Order: `voice_rotation_voices` → `cloned_voice_dir` (`_t<id>`) →
`tenant.greeting_voice`. A caller with spam calls in the last 30 days
always gets `greeting_voice`, never the clone.

The rotation uses only the listed voices native to the caller's language
(all of them if none is). The turn goes to the voice that callers of that
language heard longest ago; `voice_rotation_index` only decides among
voices they have not heard.

## Render pipeline

WAV layout:
- `storage/greetings/<slug>/<voice>/<tone>.wav` — Kokoro / Chatterbox
- `storage/greetings/<slug>/_t<tenant_id>/<tone>.wav` — Italian clone
- `storage/greetings/<slug>/_t<tenant_id>/<tone>_en.wav` — English
  clone (language encoded in tone-suffix; handled by
  `GreetingAudioResolver.for_voice`)

`PhraseRenderJob` (queue: `:rendering`) shells out to
`scripts/render_phrase.py`. The `:rendering` queue is intentionally
separate from `:default` (see `config/queue.yml`) so a render storm
on user-authored phrases never blocks `ScreeningJob`. `NotifyJob` has its
own `:notifications` queue so a long screening (Whisper+LLM, up to ~2 min
on the single :default thread) never delays another call's push. `:default`
and `:notifications` poll every 5 s, `:rendering` every 30 s.

Chatterbox sometimes adds or skips words, so `GreetingCheck` has Whisper
listen to its files (clones included) before they go into use, for up to
`GreetingSelection::MAX_TAKES` takes. If none passes, the phrase stays usable
and `last_render_error` holds a `GreetingWarning`, shown in the console. When
Whisper does not answer, the file is accepted unchecked.

`Phrase` has `after_commit :enqueue_render_if_text_changed` — in
tests use `update_columns` to bypass.

## Webhook auth

Three paths in `TelnyxController#verify_telnyx_request`:

1. **Telnyx Ed25519 signature** (production) — verified via
   `TelnyxSignatureVerifier` against `ENV["TELNYX_PUBLIC_KEY"]`
2. **Fallback token** (`?token=…` matching `ENV["WEBHOOK_TOKEN"]`) —
   accepted only when `WEBHOOK_TOKEN_FALLBACK=1`; off in production
3. **Synthetic token** (`?synthetic_token=…` matching
   `ENV["SYNTHETIC_WEBHOOK_TOKEN"]`) — opt-in per-deployment, used by
   `bin/synthetic_call` and `e2e/`. Also gates `X-E2E-Now` time
   injection and `/e2e/*` JSON inspector endpoints. A request that
   authenticates only this way can act only on the tenant named by
   `E2E_TENANT_SLUG` (events for other tenants are ignored); in
   production without that variable it gets 403.

## Spam response modes

`tenant.spam_response_mode` (`Tenant::SPAM_RESPONSE_MODES`) controls
what a caller hears once `CallPolicy` decides spam:

- `silent` — hangup, no audio
- `polite_disclose` — short AI-disclosure phrase, then hangup
- `time_waster` — troll sequence of phrases capped by
  `tenant.spam_troll_max_seconds` (see "Spam-response audio" in
  `TelnyxController`)

The cloned voice (`_t<id>`) is never played to spammers — a spammer
must not walk away with a sample of the operator's voice.

## Transcription

`WhisperClient.transcribe_call` tells Whisper the language (`LanguageResolver`),
except for foreign numbers: there it listens, and what it heard goes to
`Call#detected_language` (nil when told, or not credible). Greetings stay in
Italian or English. Without a language the sidecar fails on silence, so an error
answer is followed by a second request that names the language. Both share one
time budget (`TIME_BUDGET`, 120 s).

`LateTranscriptionJob` (every 15 min, `:rendering`) takes calls of the last
3 days whose transcripts are NULL ("" means nobody spoke): 5 per run, 3 tries per
call, counted in `routing["late_transcription_tries"]`. Within 6 hours of the call
it clears `notified_at`, so `NotifyJob` pushes once more. The words of callers who
were not screened are never sent to OpenRouter.

## Classifier

`SpamClassifier` tries `OPENROUTER_MODEL`, then `OPENROUTER_FALLBACK_MODELS`
(at most 4 models, 20 s each, 45 s in total). Without a verdict the call is
`uncertain` with `ai_classification["error"]`.

`ClassifierCanaryJob` asks about two invented callers every day at 09:20 and
alerts the operator when neither verdict is right. `OperatorHealthWatchdogJob`
(hourly) also reports three screened calls in a row without a verdict, a canary
that still fails, and OpenRouter credit below $0.50; these are repeated after
a day (credit: a week), not every hour. Alerts go to `ENV["NTFY_URL"]` only.

## ntfy notifications

`NtfyNotifier.notify` posts to `tenant.ntfy_url` with fallback to
`ENV["NTFY_URL"]`, in the tenant's `admin_locale`.

- `RingNotifier` says who is calling while the phone rings: synchronous, 3 s,
  never raises, does not touch `notified_at`.
- `NotifyJob` sends every push after a call, once (`notified_at` claim). None
  goes out for blocked numbers, answered calls, or a caller who gave up while
  it rang, unless the ring push had failed.
- `RepeatedCalls`: unanswered calls from one number within 10 min are `high` at
  the 2nd, 4th and 8th, else `low` (a first message keeps its priority). Not for
  withheld numbers or sure spam (rule, block, confidence from 0.8, 3 reports on
  the shared list); an unsure verdict can still be `high` by day. The burst limit
  (`rate_limit`) is no spam verdict.
- In `quiet` mode other pushes go out as `low` (no sound), unless the contact,
  their group or the whitelist lets the caller through, or they keep calling
  (`RepeatedCalls`). Always `low` then: a spam verdict, however unsure, or a
  report on the shared list about a stranger; the push about a late transcript;
  the evening reminder and the digest. `ntfy_priority` wins.
- `WeeklyDigestJob` (Sunday 18:30) queues one `OwnerDigestJob` per tenant. Only
  the default tenant gets it through `ENV["NTFY_URL"]`.

`NtfyCallButtons` picks at most three buttons by how the call went. "Call back"
and "WhatsApp" are plain links; the others are signed by `NtfyActionToken`
(Rails `MessageVerifier`, 48-hour expiry) and post to
`/ntfy/calls/:id/{policy/<value>,not_spam,spam,report_spam_globally}?t=…`.

Per-tenant suppression: `tenant.ntfy_url == "disabled"` short-circuits
BEFORE the ENV fallback. The e2e tenant uses this so test runs don't
push real notifications to the operator's phone.

`NotifyJob` has `discard_on ActiveRecord::RecordNotFound` so a Call
destroyed mid-flight (e.g., during e2e teardown) doesn't pollute the
SolidQueue dead set.

## E2E test suite

Lives in `e2e/`, NOT `test/e2e/`. `bin/rails test` autoloads every
`*_test.rb` under `test/`, which would crash if it tried to load
files that hit `ENV.fetch("E2E_AGAINST")` at class-load time.

```
e2e/
  e2e_helper.rb                 # base + fire_call + read_call helpers
  01_greeting_language_swap_test.rb
  02_per_contact_pool_test.rb
  03_voice_rotation_test.rb
  04_ntfy_action_test.rb
  05_time_of_day_test.rb
  06_day_of_week_test.rb
  07_rate_limit_test.rb
```

The suite drives `bin/synthetic_call` against a deployed target,
then reads state via the `/e2e/call`, `/e2e/tenant`, `/e2e/contact`
JSON endpoints (token-gated). State mutation (tenant fixture setup,
Phrase creation with render-bypass + fake WAV write) goes via
`docker exec callscreen bin/rails runner`.

## Storage volumes

`storage/recordings/`, `storage/greetings/`, `storage/voice_samples/`
are Docker volumes mounted from the host. `storage/development.sqlite3`,
`storage/test.sqlite3`, `storage/production.sqlite3` are the per-env
DBs. Don't `rm -rf storage` during dev work without checking.

## Secrets

Secrets live in the operator secret store. **Never** read
`.env` files directly. Production env vars are loaded from
the compose-host `.env` into the docker-compose `callscreen` service block.

## Common gotchas

- `auto_blacklist_threshold` must be `nil` to disable, NOT `0` —
  validator rejects `0`.
- System phrases use `tenant_id: nil`; reserved slugs in
  `Phrase::RESERVED_SYSTEM_SLUGS` block user collisions.
- Routes don't pass colons cleanly in path segments — call_control_id
  values like `v3:synthetic-…` go in query params, not path segments
  (see `/e2e/call?call_control_id=…`).
- `Phrase.rendered` only matches `render_status: "rendered"`. New
  user phrases stay `pending` until `PhraseRenderJob` finishes; the
  resolver skips them, so seed/setup paths must `update_columns` to
  bypass the after_commit render-enqueue when faking rendered state.
- `tenant.default_tenant: true` is partial-unique; only one tenant
  can hold it. Use a different mobile_number/dedicated_number for
  test tenants.
- `ScreeningJob`/`TranscribeRecordingJob` run in `:default` (1 thread —
  SQLite write contention, 0736bea), `NotifyJob` and `PersistRecordingJob`
  in `:notifications`, `PhraseRenderJob` and `VoiceCloneRenderJob` in
  `:rendering`. Don't merge the queues.
- A call diverted from the very phone we would ring is not sent back to it:
  `diverts_everything` (History-Info cause 302) or `already_rang` (any failure
  cause: no answer, busy, unreachable). With conditional forwarding, contacts
  who are let through therefore go straight to voicemail; they ring only when
  they dial the Telnyx number, or when `forward_back_number` is another phone
  or a SIP address. An unknown cause rings.
- `set_call_policy` rows in `AuditLog` are not only a trail: the latest one per
  contact tells `RailsdavPolicyJob` whether a retry is outdated, and while it
  is marked `undelivered` (at most 6 h) that choice replaces railsdav's answer
  (`RailsdavPolicyJob.outstanding_choice`, used by
  `RailsdavContactsClient.lookup_for`).
  Don't delete or rename them.
- Blocking a caller while the phone rings or a message is being taken ends the
  call: `app/services/end_unscreened_call.rb`.
- During voicemail `status` is `recording` from `voicemail_answering` on, while
  `flow_state` `recording` starts only at the beep. A voicemail that ends
  without a recording becomes `unknown`.
- Finished non-spam calls are reported to railsdav's `/api/call_events`
  (`RailsdavCallEventJob`), which may auto-create an unverified contact
  or copy a family member's contact; lookups then return `origin`/`via`,
  and callscreen treats `origin: caller` as unverified (never as
  "saved by the operator") and `origin: family` like a family-book match.
  A tenant other than the default one is reported only when it has a
  `railsdav_username` (otherwise its callers would land in the pinned
  railsdav user's book). A reported call later marked spam is reported
  once more with `spam`, so railsdav removes the unreviewed capture.
- Telnyx can record whole calls by itself (a number/connection setting) and
  announces that mp3 with the same `call.recording.saved` event as our wav.
  It contains our greeting; `handle_recording_saved` drops it by format.
- `Time.zone.parse(raw) rescue nil` silently swallows errors.
  `Time.zone.iso8601(raw)` raises on malformed input — use the
  strict form when you want a parse failure to surface.

## Sentry / observability

`config/initializers/sentry.rb` propagates request_id to outbound
HTTP. Audit trail in `AuditLog` (system actions use `actor: nil`,
`metadata.source: "ntfy"` etc.).

## When in doubt

The maintainer's plan files (not in this repository) keep historical context for
each major refactor (per-contact phrases, e2e suite, voice rotation
fix). They reference exact file paths and line numbers as of the
ship date.
