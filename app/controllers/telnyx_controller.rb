class TelnyxController < ApplicationController
  # Telnyx Voice API delivers JSON webhooks describing call events.
  # We persist a per-Call FSM (`flow_state`) and dispatch on
  # `data.event_type`. Outbound state changes are issued through the
  # CallControlClient. All commands are best-effort — we always return
  # 200 to Telnyx to acknowledge the webhook; recovery uses subsequent
  # events (call.hangup will fire when a leg drops, etc).
  #
  # Routes (config/routes.rb):
  #   POST /telnyx/voice    — single endpoint for ALL Voice API events
  #
  # Tenant resolution order, applied on `call.initiated`:
  #   1. Tenant.find_by(dedicated_number: payload[:to])
  #   2. Tenant.find_by(mobile_number: SipHeadersParser.original_called_number(...))
  #   3. Tenant.default (fallback; call is flagged unattributed)
  #
  # CallPolicy then decides between rejecting the call and one of three flows.
  #
  # Screening (Voice API does NOT support transcription on
  # gather_using_audio — only DTMF — so we capture caller speech via
  # record_start and transcribe with Whisper post-hoc):
  #
  #   call.initiated → answer
  #   call.answered → playback_start(greeting)         state=screening_prompt_playing
  #   call.playback.ended → record_start(max_length)   state=screening_recording
  #   call.recording.saved → goodbye + ScreeningJob    state=hanging_up_after_speak
  #   ScreeningJob → Whisper → SpamClassifier → finalize
  #   call.hangup → mark done
  #
  # Ring (the caller's leg stays unanswered while the operator's phone rings):
  #
  #   call.initiated → transfer                        state=transfer_dialing
  #   call.answered of the DIALLED leg, or call.bridged
  #     → they are talking                             state=bridged
  #   call.hangup of the DIALLED leg while still transfer_dialing
  #     → nobody answered → voicemail
  #
  # Voicemail (nothing can be played before the caller's leg is answered):
  #
  #   answer                                           state=voicemail_answering
  #   call.answered → playback_start(prompt)           state=voicemail_prompt_playing
  #   call.playback.ended → record_start with a beep   state=recording
  #   call.recording.saved → hangup + TranscribeRecordingJob   state=done

  CALL_CONTROL_ID_FORMAT = /\A[A-Za-z0-9_:=\-]{1,256}\z/
  SCREENING_RECORDING_MAX_SECS = 30
  RECORDING_FORMAT = "wav"
  # Stop recording after this many seconds of silence. Lets a caller who
  # said "Sono Mario, chiamo per la cena" finish + pause + get hung up
  # in ~8s instead of waiting the full max_length=30s timeout. Default when
  # the tenant's screening_speech_timeout is "auto"/blank.
  SCREENING_SILENCE_TIMEOUT_SECS = 3
  # Longer than for screening: people pause while leaving a message.
  VOICEMAIL_SILENCE_TIMEOUT_SECS = 6
  VOICEMAIL_MAX_SECS = 120

  # Must stay below the operator's carrier no-answer time (20-25 s in Italy).
  RING_TIMEOUT_SECS = 15
  # How long after it started a ringing call can still come back to us diverted.
  RING_LOOP_WINDOW = 60.seconds
  # Tags the leg a transfer dials, which has no Call row of its own.
  RING_CLIENT_STATE = /\Aring:(\d+)\z/

  skip_before_action :verify_authenticity_token
  before_action :verify_telnyx_request

  # Single dispatcher route — accepts every Voice API event. Legacy
  # TeXML routes (/telnyx/voice, /telnyx/screen, /telnyx/clarify,
  # /telnyx/recording, /telnyx/status) all alias to here so a deploy that
  # half-rolls-back to TeXML doesn't 404.
  def voice
    payload = request_payload
    event   = payload.dig("data", "event_type")
    case event
    when "call.initiated"          then handle_initiated(payload)
    when "call.answered"           then handle_answered(payload)
    when "call.recording.saved"    then handle_recording_saved(payload)
    when "call.recording.error"    then handle_recording_error(payload)
    when "call.playback.ended", "call.speak.ended"
                                   then handle_playback_or_speak_ended(payload)
    when "call.bridged"            then handle_bridged(payload)
    when "call.hangup"             then handle_hangup(payload)
    else
      Rails.logger.info("TelnyxController: ignoring event_type=#{event.inspect}")
    end
    head :ok
  rescue StandardError => e
    Rails.logger.error("TelnyxController error: #{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}")
    Sentry.capture_exception(e) if defined?(Sentry)
    head :ok
  end

  # Aliases — all five legacy routes funnel into the same dispatcher.
  alias_method :screen,    :voice
  alias_method :clarify,   :voice
  alias_method :recording, :voice
  alias_method :status,    :voice

  private

  # === Event handlers ===

  def handle_initiated(payload)
    p   = payload.dig("data", "payload") || {}
    ccid = p["call_control_id"].to_s
    return unless ccid.match?(CALL_CONTROL_ID_FORMAT)

    # Telnyx also sends call.initiated for the leg a Transfer dials out to the
    # operator. That leg is ours, not a caller: screening it would greet the
    # operator, record them and hang up their side of a forwarded call.
    return if p["direction"].to_s == "outgoing"

    # Idempotent: a redelivered call.initiated (Telnyx retry) finds the Call
    # row the first delivery created and stops here. Re-running the rest would
    # re-apply the CallPolicy decision — regressing flow_state (e.g. done →
    # answered), re-issuing answer/reject commands, and double-counting the
    # matched rule's hit_count. Two CONCURRENT first deliveries are
    # backstopped by the unique index on call_control_id: the loser raises at
    # create! below, before any Telnyx command is issued.
    if (existing = Call.find_by(call_control_id: ccid))
      Rails.logger.info("TelnyxController: duplicate call.initiated ccid=#{ccid} flow_state=#{existing.flow_state}; ignoring")
      return
    end

    from = PhoneNumberNormalizer.normalize(p["from"])
    to   = p["to"].to_s
    sip_headers = p["sip_headers"]

    tenant = resolve_tenant(to: to, sip_headers: sip_headers)
    return if synthetic_tenant_slug && tenant&.slug != synthetic_tenant_slug

    if ringing_call_came_back?(from: from, to: to, sip_headers: sip_headers)
      # Rejecting it ends the leg we dialled, which sends the original caller
      # to voicemail (handle_hangup).
      Rails.logger.info("TelnyxController: ringing phone diverted the call back to us ccid=#{ccid}; rejecting")
      cc_client.reject(ccid)
      return
    end

    plan = ForwardPlan.for(tenant: tenant, sip_headers: sip_headers, from: from)
    external = RailsdavContactsClient.lookup_for(tenant, from)

    contact = tenant.contacts.find_or_initialize_by(phone: from)
    contact.last_called_at = Time.current
    # railsdav's cached_display_name is the canonical book entry (recomputed from
    # the vCard on every CardDAV sync). Re-sync it even over a stale local name so
    # an address-book rename propagates to the screener; a manual callscreen
    # rename is intentionally re-synced. Diff-guarded to avoid no-op writes.
    # An auto-captured caller's name is the caller's own unverified claim (or an
    # online lookup), not an operator-saved entry — never adopted.
    if external.matched? && !external.auto_caller? && external.name.present? && external.name != contact.name
      contact.name = external.name
    end
    # The address book decides for a contact its owner saved. The local flags are
    # a copy of that decision, used when railsdav cannot be reached. An "allow"
    # that is only the book's default is not copied: it says nothing about this
    # person and must not outlive the contact or bypass the quiet hours.
    if external.decides? && external.policy.present?
      contact.whitelisted = external.policy == "allow" && external.policy_source != "addressbook"
      contact.blacklisted = external.policy == "block"
    end

    # Decide accept/block via the CallPolicy ladder BEFORE persisting the Call
    # row, so the count of recent calls excludes the in-flight one and the
    # rate limit's >= boundary is exact. (Two concurrent initiates can still
    # both pass the limiter — SQLite offers no cheap per-tenant advisory lock;
    # accepted: the limiter is a burst damper, not a hard quota.) Keeping the
    # decision pure (no side effects) makes the "who gets through" rules
    # independently testable; the controller owns the side effects below.
    mode = tenant.current_call_mode(at: e2e_injected_time || Time.current)
    decision = CallPolicy.decide(contact: contact, tenant: tenant, external: external, from: from, mode: mode)

    # A rejected call from an unknown number does not earn a Contact row:
    # blacklist hits already have their operator-curated Contact, and rule /
    # spam-DB / railsdav matching keys off the phone number, so the row would
    # be pure growth (one per spoofed robodialer number). The admin
    # call-detail buttons and the ntfy actions re-create the Contact on
    # demand (find_or_create_by!). Persisted contacts still get the
    # last_called_at bump and the name re-sync above.
    if contact.persisted? || !decision.spam?
      contact.save!
    else
      contact = nil
    end

    call = Call.create!(
      tenant: tenant,
      call_sid: ccid,
      call_control_id: ccid,
      from_number: from,
      to_number: to,
      status: :initiated,
      flow_state: "initiated",
      contact: contact,
      attestation: extract_attestation(p),
      spam_global: external.spam_global?,
      external_lookup_meta: external_lookup_snapshot(external),
      redirect_cause: SipHeadersParser.redirect_cause(sip_headers),
      routing: routing_for(decision, plan, external: external, mode: mode),
      unattributed: tenant_unattributed?(tenant, to: to, sip_headers: sip_headers)
    )

    decision.rule&.increment!(:hit_count)
    apply_decision(call, tenant, decision, plan, ccid: ccid)
  end

  # Our own transfer returning: a phone we are ringing diverts to our number.
  # Screening or ringing it again would loop. Looks at every tenant's calls: the
  # returning one may resolve to a different tenant than the one it rings for.
  #
  # Telnyx shows the number that was called as the caller of a leg it transfers.
  # Nobody calls a number from itself, so that is enough even when the ring is
  # over by now (a late or repeated event). Any other number of ours can also be
  # somebody's real caller ID, so it counts only while a phone rings. A network
  # may pass on the original caller instead, or nobody; then the call must also
  # be diverted from a phone that is ringing. A different person calling that
  # phone while it rings is diverted from it too, and is a caller like any other.
  def ringing_call_came_back?(from:, to:, sip_headers:)
    return true if from.present? && from == PhoneNumberNormalizer.normalize(to)

    ringing = reachable_calls.where(flow_state: "transfer_dialing", created_at: RING_LOOP_WINDOW.ago..)
                             .includes(:tenant).to_a
    return false if ringing.empty?
    return true if our_numbers(ringing).include?(from)

    diverting = SipHeadersParser.original_called_number(sip_headers)
    return false if diverting.blank?

    withheld = PhoneNumberNormalizer.e164(from).nil?
    ringing.any? do |call|
      target = ForwardPlan.for(tenant: call.tenant, sip_headers: nil, from: call.from_number).target
      PhoneNumberNormalizer.normalize(target) == diverting && (withheld || from == call.from_number)
    end
  end

  # The numbers people call us on: those of the ringing calls, plus the configured ones.
  def our_numbers(ringing)
    [ *ringing.map(&:to_number), *Tenant.where.not(dedicated_number: nil).pluck(:dedicated_number),
      Setting.get("telnyx_phone_number") ].compact_blank.map { |number| PhoneNumberNormalizer.normalize(number) }
  end

  # What was decided and why, kept on the Call for the console and the pushes.
  def routing_for(decision, plan, external:, mode:)
    rings = decision.allow? && plan.ring?
    disposition =
      if rings then "ring"
      elsif decision.allow? || decision.voicemail? then "voicemail"
      elsif decision.answer? then "screen"
      else "spam"
      end
    {
      "disposition" => disposition,
      "basis" => decision.basis,
      "group" => (external.policy_group if decision.basis == "group"),
      "mode" => (mode unless mode == "normal"),
      "ring_skip" => (plan.skip if decision.allow?),
      "ring" => ("ringing" if rings)
    }.compact
  end

  # Applies a CallPolicy::Decision: issue the configured spam response, ring the
  # operator, take a message, or answer-and-screen by default.
  def apply_decision(call, tenant, decision, plan, ccid:)
    case decision.disposition
    when :spam
      apply_spam_response(call, tenant, ccid: ccid,
                          reason: decision.reason, source: decision.source,
                          force_silent: decision.force_silent, notify: decision.notify)
    when :allow
      plan.ring? ? ring_operator(call, plan.target) : send_to_voicemail(call)
    when :voicemail
      send_to_voicemail(call)
    when :answer
      call.update!(status: :screening, flow_state: "answered")
      cc_client.answer(ccid)
    end
  end

  # Moves the call to `to` only if it is still in one of the `from` states, in
  # one statement, so of several deliveries racing for the same step exactly one
  # gets true. Skips Call's callbacks: a status change that railsdav must hear
  # about is reported by the caller.
  def claim(call, from:, to:, only: {}, **changes)
    won = Call.where(id: call.id, flow_state: from, **only)
              .update_all(changes.merge(flow_state: to, updated_at: Time.current)).positive?
    call.reload if won
    won
  end

  # The caller's leg was answered, or the leg a transfer dialled: that one has
  # its own call_control_id, which matches no Call, and means the operator picked
  # up.
  def handle_answered(payload)
    p   = payload.dig("data", "payload") || {}
    ccid = p["call_control_id"]
    call = reachable_calls.find_by(call_control_id: ccid)
    unless call
      picked_up = call_behind_dialled_leg(p)
      mark_picked_up(picked_up) if picked_up
      return
    end

    call.update!(answered_at: Time.current) if call.answered_at.nil?

    case call.flow_state
    when "answered"
      # Play the greeting. Caller speech will be captured by the
      # follow-up record_start that fires on call.playback.ended.
      play_greeting(call) if claim(call, from: "answered", to: "screening_prompt_playing")
    when "voicemail_answering"
      if claim(call, from: "voicemail_answering", to: "voicemail_prompt_playing")
        # With no prompt playing, no *.ended event will come to start the recording.
        record_message(call) unless play_voicemail_prompt(call)[:ok]
      end
    when "spam_disclose_playing"
      play_spam_response_audio(call, "spam_disclose")
    when "troll_playing"
      play_troll_segment(call)
    end
  end

  def handle_playback_or_speak_ended(payload)
    p    = payload.dig("data", "payload") || {}
    ccid = p["call_control_id"]
    call = reachable_calls.find_by(call_control_id: ccid)
    return unless call

    # Telnyx reports playback/speak failure as this same event with a non-
    # "completed" status (there is no separate failure event). Surface it for
    # observability; the FSM transitions below are safe either way (a failed
    # greeting still proceeds to record; a failed goodbye still hangs up).
    status = p["status"].to_s
    if status.present? && status != "completed"
      Rails.logger.warn("playback/speak ended status=#{status.inspect} call=#{call.id} flow_state=#{call.flow_state}")
    end

    case call.flow_state
    when "screening_prompt_playing"
      # The caller hung up on the greeting: there is nobody left to record.
      # The state stays put, so call.hangup reports the call as abandoned.
      return if status == "call_hangup"

      # Greeting finished — start recording the caller's speech.
      # timeout_secs cuts the recording short on a few seconds of
      # silence; max_length is the hard cap for very talkative callers.
      return unless claim(call, from: "screening_prompt_playing", to: "screening_recording")
      cc_client.record_start(call.call_control_id,
        format: RECORDING_FORMAT,
        channels: "single",
        max_length: SCREENING_RECORDING_MAX_SECS,
        timeout_secs: screening_silence_timeout(call.tenant),
        play_beep: false,
        trim: "trim-silence")
    when "voicemail_prompt_playing"
      # As above: call.hangup reports the caller who left during the prompt.
      record_message(call) unless status == "call_hangup"
    when "hanging_up_after_speak"
      call.update!(flow_state: "done")
      cc_client.hangup(ccid)
    when "spam_disclose_playing"
      # Single-segment polite disclose finished → hangup.
      call.update!(flow_state: "done")
      cc_client.hangup(ccid)
    when "troll_playing"
      advance_troll_or_hangup(call)
    end
  end

  def handle_recording_saved(payload)
    p    = payload.dig("data", "payload") || {}
    ccid = p["call_control_id"]
    url  = p["recording_urls"]&.values&.first || p["recording_url"]
    call = reachable_calls.find_by(call_control_id: ccid)
    return unless call
    # A delivery with no URL carries nothing to process; ignore it so a later
    # delivery that DOES carry the URL still wins the flow_state claim below
    # (rather than a nil-URL delivery winning and stranding ScreeningJob with
    # no recording to fetch).
    return if url.blank?
    return if whole_call_recording?(p)

    attrs = { recording_url: url, duration_seconds: recording_duration(p) }

    # Idempotent + race-safe. Telnyx fires recording.saved twice (the action
    # callback and the recordingStatusCallback). We claim the work with an
    # atomic flow_state transition, so only the first delivery proceeds — even
    # if two arrive concurrently, or the first carries no recording_url.
    # (Keying the dedupe on flow_state instead of recording_url avoids the
    # double-goodbye / double-ScreeningJob a nil first URL previously risked.)
    if Call.where(id: call.id, flow_state: "screening_recording")
           .update_all(attrs.merge(flow_state: "hanging_up_after_speak")).positive?
      # Caller is still on the line — close their leg promptly so they don't
      # hear ~30 s of silence while Whisper + the LLM run. Play a short
      # goodbye and hang up on speak.ended (hanging_up_after_speak branch).
      # Classification continues async in ScreeningJob.
      call.reload
      # Enqueue classification FIRST — it is the load-bearing work. The goodbye
      # is cosmetic, but it can raise (e.g. a SQLite busy error in
      # VoiceSelector's update_columns under contention). If it raised
      # before the enqueue, a real caller would be screened, hung up on, and
      # NEVER classified or notified — the worst silent failure in the product.
      # So enqueue, then play the goodbye inside a guard that can't block it.
      ScreeningJob.perform_later(call.id)
      # Capture the audio while the short-lived pre-signed URL is still valid,
      # independent of Whisper/classification health (see PersistRecordingJob).
      PersistRecordingJob.perform_later(call.id)
      begin
        played = play_goodbye(call, phrase: "goodbye_spam")
        hang_up_now(call) unless played[:ok]
      rescue StandardError => e
        Rails.logger.error("play_goodbye failed for call #{call.id}: #{e.class}: #{e.message}")
        Sentry.capture_exception(e) if defined?(Sentry)
        hang_up_now(call)
      end
    elsif Call.where(id: call.id, flow_state: "recording")
              .update_all(attrs.merge(**status_unless_spam(call, :completed), flow_state: "done")).positive?
      # Voicemail: a message without screening, so nothing to classify.
      TranscribeRecordingJob.perform_later(call.id)
      PersistRecordingJob.perform_later(call.id)
      cc_client.hangup(ccid)
      # update_all skipped Call's after_commit status report.
      RailsdavCallEventJob.maybe_enqueue(call.reload)
    elsif Call.where(id: call.id, flow_state: "done", status: Call.statuses[:screening], recording_url: nil)
              .update_all(attrs).positive?
      # The caller spoke and hung up before the silence cut-off, so call.hangup
      # arrived first and closed the flow. Their recording is still a message:
      # classify it instead of reporting "hung up without a message" later.
      # Nothing to play or hang up — the leg is already gone. recording_url: nil
      # in the claim keeps the duplicate delivery a no-op.
      ScreeningJob.perform_later(call.id)
      PersistRecordingJob.perform_later(call.id)
    elsif Call.where(id: call.id, flow_state: "done", status: Call.statuses[:recording], recording_url: nil)
              .update_all(attrs.merge(status: Call.statuses[:completed])).positive?
      # Same race on the voicemail path.
      TranscribeRecordingJob.perform_later(call.id)
      PersistRecordingJob.perform_later(call.id)
      RailsdavCallEventJob.maybe_enqueue(call.reload)
    else
      # Already advanced past the recording states — a duplicate or stale
      # delivery. Don't re-hang up; the original leg is already being handled.
      Rails.logger.info("recording.saved in non-recording flow_state=#{call.flow_state}; ignoring")
    end
  end

  # Our recording failed, so recording.saved will never come and nothing else
  # would end the call.
  def handle_recording_error(payload)
    call = reachable_calls.find_by(call_control_id: payload.dig("data", "payload", "call_control_id"))
    return unless call && RECORDING_STATES.include?(call.flow_state)

    finish_without_message(call, from: RECORDING_STATES)
    hang_up_now(call)
  end

  # A transfer connected. Move out of the transient transfer_dialing state into
  # "bridged" so the live operator conversation is never touched by the
  # stuck-call sweep — and, conversely, so a transfer that NEVER bridges (stays
  # transfer_dialing past the sweep cutoff) becomes sweepable instead of
  # stranding the caller in dead air.
  #
  # Both legs report the bridge.
  def handle_bridged(payload)
    p    = payload.dig("data", "payload") || {}
    call = reachable_calls.find_by(call_control_id: p["call_control_id"]) || call_behind_dialled_leg(p)
    mark_picked_up(call) if call
  end

  # The operator and the caller are talking. Wins over a voicemail under way too:
  # the transfer command can time out on our side and still connect, and events
  # can arrive out of order.
  def mark_picked_up(call)
    # Ringing never answers the caller's leg itself, so this is when billing
    # starts; without it a forwarded call was priced at $0.
    changes = { to: "bridged", answered_at: call.answered_at || Time.current,
                routing: call.routing_with_ring("answered"), **status_unless_spam(call, :legit) }
    # In the order a call moves through these states, so none slips between.
    unless claim(call, from: %w[transfer_dialing voicemail_answering voicemail_prompt_playing], **changes)
      return unless claim(call, from: "recording", **changes)
      # Not a message any more but a private conversation.
      cc_client.record_stop(call.call_control_id)
    end
    RailsdavCallEventJob.maybe_enqueue(call)
  end

  # The owner can mark a call as spam while it is still going on; how it ends
  # does not undo that.
  def status_unless_spam(call, status)
    call.spam? ? {} : { status: Call.statuses[status] }
  end

  # The Call whose transfer dialled the leg this event is about, or nil.
  def call_behind_dialled_leg(payload)
    call_id = Base64.strict_decode64(payload["client_state"].to_s)[RING_CLIENT_STATE, 1]
    reachable_calls.find_by(id: call_id) if call_id
  rescue ArgumentError
    nil # not Base64, so not ours
  end

  def handle_hangup(payload)
    p    = payload.dig("data", "payload") || {}
    ccid = p["call_control_id"]
    call = reachable_calls.find_by(call_control_id: ccid)
    unless call
      # The operator's phone did not answer (or was busy, or refused): the
      # caller is still on the line, unanswered. After a conversation, or once
      # the caller has gone, send_to_voicemail finds nothing to claim.
      ringing = call_behind_dialled_leg(p)
      send_to_voicemail(ringing, routing: ringing.routing_with_ring("no_answer")) if ringing
      return
    end

    finalize_billing(call)
    finalize_abandoned_call(call)

    call.update!(flow_state: "done") unless call.flow_state == "done"
    if call.contact.present?
      call.contact.update!(last_called_at: Time.current)
    end
  end

  # Flow states reached BEFORE record_start fires. A hangup here means the
  # caller dropped during/before the prompt, so no recording will ever arrive
  # (vs "screening_recording" and "recording", where a recording.saved may still
  # be in flight — those are left to ReconcileStuckScreeningsJob after a grace
  # period so a real recording wins the race).
  ABANDONED_BEFORE_RECORDING = %w[
    answered screening_prompt_playing voicemail_answering voicemail_prompt_playing
  ].freeze
  RECORDING_STATES = %w[screening_recording recording].freeze

  def finalize_abandoned_call(call)
    # Gone while the operator's phone was ringing: that phone shows the missed
    # call, and the push for it went out when it started ringing, unless that
    # failed. Tried first because a call only ever moves from ringing to
    # voicemail, not back.
    if claim(call, from: "transfer_dialing", to: "done",
                   routing: call.routing_with_ring("no_answer"), **status_unless_spam(call, :unknown))
      NotifyJob.perform_later(call.id) if call.ring_push_failed? && !call.spam?
      RailsdavCallEventJob.maybe_enqueue(call)
    else
      finish_without_message(call, from: ABANDONED_BEFORE_RECORDING)
    end
  end

  # The call leaves nothing to listen to — finalize to :unknown and notify so
  # the operator still sees the missed inbound call, instead of stranding it at
  # status :screening or :recording forever with no push.
  def finish_without_message(call, from:)
    return unless claim(call, from: from, to: "done",
                              only: { status: %w[screening recording], notified_at: nil, recording_url: nil },
                              status: Call.statuses[:unknown])
    NotifyJob.perform_later(call.id)
    RailsdavCallEventJob.maybe_enqueue(call)
  end

  # Captures hung_up_at and derives billable_seconds + telnyx_cost_usd
  # from the answered_at..hung_up_at window. Calls rejected before answer
  # have answered_at = nil and are billed at $0 (already set on the
  # reject paths).
  def finalize_billing(call)
    return if call.hung_up_at.present?  # idempotent; Telnyx may retry

    now = Time.current
    attrs = { hung_up_at: now }
    if call.answered_at.present?
      seconds = (now - call.answered_at).to_i.clamp(0, 7200)
      attrs[:billable_seconds] = seconds
      attrs[:telnyx_cost_usd]  = Pricing.telnyx_voice_usd(seconds)
    elsif call.telnyx_cost_usd.nil?
      attrs[:telnyx_cost_usd] = 0.0
    end
    call.update!(attrs)
  end

  # === Tenant resolution ===

  def resolve_tenant(to:, sip_headers:)
    by_dedicated = Tenant.find_by(dedicated_number: to.to_s)
    return by_dedicated if by_dedicated

    if (orig = SipHeadersParser.original_called_number(sip_headers))
      by_mobile = Tenant.find_by(mobile_number: orig)
      return by_mobile if by_mobile
    end

    Tenant.default
  end

  # Best-effort STIR/SHAKEN attestation capture from the call.initiated payload.
  # Telnyx's exact field placement varies by configuration, so probe the likely
  # locations defensively; absent → nil (the common carrier-forwarded case).
  # Used only as a soft classifier hint, never a hard block.
  def extract_attestation(payload)
    ss = payload["stir_shaken"]
    if ss.is_a?(Hash)
      return (ss["attestation_level"] || ss["attestation"] || ss["verstat"]).to_s.presence
    end
    return ss.to_s.presence if ss.is_a?(String)
    payload["verstat"].to_s.presence
  end

  def tenant_unattributed?(tenant, to:, sip_headers:)
    # If we matched by dedicated_number or by History-Info that's an
    # attributed call. Only the fallback to default counts as unattributed.
    !(tenant.dedicated_number.present? && tenant.dedicated_number == to.to_s) &&
      SipHeadersParser.original_called_number(sip_headers) != tenant.mobile_number
  end

  # === Outbound command shortcuts ===

  # Play a pre-rendered WAV if we have one, else fall back to Telnyx TTS
  # (alice) with the given text. Single home for the four play_* helpers'
  # identical playback-or-speak tail (CQ-8).
  # No audio or recording started means no event will ever arrive to hang up on:
  # close the leg now instead of leaving the caller in silence until the sweep.
  def hang_up_now(call)
    cc_client.hangup(call.call_control_id)
    call.update_columns(flow_state: "done", updated_at: Time.current)
  rescue StandardError => e
    Rails.logger.error("hangup after failed audio failed for call #{call.id}: #{e.class}: #{e.message}")
  end

  # Telnyx can record every call by itself, from answer to hangup (a setting of
  # the number or connection), and announces that file with the same event as
  # ours. It contains our greeting, which would be transcribed as the caller's
  # words. The format tells them apart: Telnyx saves its own as mp3.
  def whole_call_recording?(payload)
    payload["format"].present? && payload["format"] != RECORDING_FORMAT
  end

  # Telnyx sends the recording's start and end, not its length; only the
  # synthetic caller sends duration_seconds.
  def recording_duration(payload)
    return payload["duration_seconds"].to_i if payload["duration_seconds"].present?
    started = payload["recording_started_at"]
    ended   = payload["recording_ended_at"]
    return 0 if started.blank? || ended.blank?
    [ (Time.iso8601(ended) - Time.iso8601(started)).round, 0 ].max
  rescue ArgumentError
    0
  end

  def play_audio_or_speak(call, audio_url:, fallback_text:, lang:)
    if audio_url
      cc_client.playback_start(call.call_control_id, audio_url: audio_url)
    else
      cc_client.speak(call.call_control_id,
        payload: fallback_text,
        voice: "alice",
        language: language_locale(lang))
    end
  end

  # Short "thanks, goodbye" before hangup. Pre-rendered audio if available;
  # falls back to TTS via speak. The follow-up call.speak.ended OR
  # call.playback.ended (state=hanging_up_after_speak) issues the hangup.
  def play_goodbye(call, phrase:)
    lang  = caller_language(call)
    voice = VoiceSelector.for_call!(call)
    audio = GreetingAudioResolver.url(tenant: call.tenant, slug: phrase, voice: voice, language: lang)
    play_audio_or_speak(call, audio_url: audio,
                        fallback_text: phrase_text(phrase, lang, call.tenant) || "Arrivederci.", lang: lang)
  end

  def play_greeting(call)
    tenant = call.tenant
    lang   = caller_language(call)
    now    = e2e_injected_time || Time.current
    phrase = PhrasePoolResolver.new(call: call, now: now).resolve!
    voice  = VoiceSelector.for_call!(call)
    if phrase
      call.update_columns(selected_phrase_slug: phrase.slug)
      Rails.logger.info("phrase_resolver: call_control_id=#{call.call_control_id} slug=#{phrase.slug} voice=#{voice}")
    end
    slug  = phrase&.slug || tenant.greeting_variant
    audio = GreetingAudioResolver.url(tenant: tenant, slug: slug, voice: voice, language: lang)
    play_audio_or_speak(call, audio_url: audio,
                        fallback_text: phrase_text(slug, lang, tenant) || tenant.greeting_text || Setting.get("greeting_text"),
                        lang: lang)
  end

  # === Spam-response audio ===

  # Sequence of phrase slugs played in time-waster mode. The cap on
  # tenant.spam_troll_max_seconds covers the "what if a caller stays for
  # 4 minutes" worst case; sequence length covers the normal happy path.
  TROLL_SEGMENTS = %w[troll_intro troll_hold_loop troll_voice_menu troll_apology troll_disclose].freeze

  # Plays a system phrase via Kokoro voice ONLY — never the rotation list
  # nor the cloned voice. A known-bad caller hearing the operator's
  # cloned voice for 90s is a clean voice-sample handoff for fraud /
  # impersonation. Falls back to Telnyx alice if no rendered WAV exists
  # (typically for the first call after a new tenant deploys before
  # PhraseRenderJob completes).
  def play_spam_response_audio(call, slug)
    tenant = call.tenant
    lang   = caller_language(call)
    voice  = tenant.greeting_voice  # forced Kokoro, bypasses VoiceSelector
    audio  = GreetingAudioResolver.url_for_voice(slug: slug, voice: voice,
                                                 tone: tenant.greeting_tone, language: lang)
    play_audio_or_speak(call, audio_url: audio, fallback_text: phrase_text(slug, lang, tenant) || "", lang: lang)
  end

  def play_troll_segment(call)
    idx  = call.troll_segment_index || 0
    slug = TROLL_SEGMENTS[idx]
    if slug.nil?
      cc_client.hangup(call.call_control_id)
      call.update!(flow_state: "done")
      return
    end
    play_spam_response_audio(call, slug)
  end

  # Advances troll_segment_index and either plays the next segment or
  # hangs up — when the sequence is exhausted OR when we've spent more
  # than tenant.spam_troll_max_seconds on the answered leg.
  def advance_troll_or_hangup(call)
    tenant = call.tenant
    elapsed = call.answered_at ? (Time.current - call.answered_at) : 0.0
    cap = (tenant.spam_troll_max_seconds || 90).to_i
    next_idx = (call.troll_segment_index || 0) + 1

    if next_idx >= TROLL_SEGMENTS.size || elapsed >= cap
      call.update!(flow_state: "done")
      cc_client.hangup(call.call_control_id)
      return
    end

    call.update!(troll_segment_index: next_idx)
    play_troll_segment(call)
  end

  # === Spam policy helpers ===

  # Single entrypoint for "this caller is spam — apply the configured
  # response." Replaces four scattered `cc_client.reject` blocks. Modes:
  #
  #   silent          → reject (no audio, $0)
  #   polite_disclose → answer + play `spam_disclose` + hangup
  #   time_waster     → answer + chain TROLL_SEGMENTS up to spam_troll_max_seconds
  #
  # `force_silent: true` overrides the tenant mode for hard-block sources
  # (rate-limit, rule action_block) where engagement is a self-DoS risk.
  # `notify: false` preserves the historic silent-no-push behavior of
  # local blacklist hits.
  def apply_spam_response(call, tenant, ccid:, reason:, source:,
                          force_silent: false, notify: true)
    mode = force_silent ? "silent" : tenant.spam_response_mode
    flow_state =
      case mode
      when "silent"          then "done"
      when "polite_disclose" then "spam_disclose_playing"
      when "time_waster"     then "troll_playing"
      else "done"
      end

    call.update!(
      status: :spam,
      flow_state: flow_state,
      ai_classification: {
        "classification" => "spam",
        "confidence" => spam_confidence_for(source, call),
        "reason" => reason
      },
      ai_classification_source: source,
      moonshot_cost_usd: 0.0,
      telnyx_cost_usd: (mode == "silent" ? 0.0 : nil)
    )
    NotifyJob.perform_later(call.id) if notify

    case mode
    when "silent"
      cc_client.reject(ccid)
    when "polite_disclose", "time_waster"
      cc_client.answer(ccid)
    else
      cc_client.reject(ccid)
    end
  end

  # Confidence derivation. LLM-classified spam stores a real value;
  # static-source rejects historically used 1.0. For spam_db_global,
  # scale from the railsdav report_count so feed-imported single-source
  # entries don't claim 100% confidence.
  def spam_confidence_for(source, call)
    return 1.0 unless source == "spam_db_global"
    # report_count now lives in the persisted railsdav snapshot (it was never
    # written to ai_classification, so this previously always scored the 0.5
    # floor). external_lookup_meta is set in handle_initiated before this runs.
    count = call.external_lookup_meta&.dig("spam_metadata", "report_count").to_i
    count = 1 if count <= 0
    (count.to_f / 5).clamp(0.5, 1.0)
  end

  # Snapshot the railsdav lookup for persistence on the Call — the admin view,
  # the ntfy global-spam line, and spam_confidence_for read it later, but the
  # live Result is otherwise discarded after CallPolicy. nil when there's
  # nothing worth storing (unknown caller, no global-spam hit).
  def external_lookup_snapshot(external)
    return nil unless external.matched? || external.spam_global?
    {
      "policy" => external.policy,
      "addressbook" => external.addressbook,
      "contact_id" => external.contact_id,
      "kind" => external.kind,
      "groups" => external.groups.presence,
      "spam_metadata" => external.spam_metadata.presence,
      "via" => external.via,
      "origin" => external.origin,
      "family_member" => external.family_member,
      "name" => external.name,
      "policy_source" => external.policy_source,
      "policy_group" => external.policy_group,
      "contact_url" => external.contact_url
    }.compact
  end

  # Returns the text for a phrase by slug, preferring the system row
  # (`tenant_id IS NULL`) over any tenant-authored row that happens to
  # share the slug. Reserved-slug validation prevents new collisions on
  # creation, but pre-existing tenant rows could otherwise win the
  # lookup and bypass the seeded system text.
  # Phrase text comes from the DB exclusively (ARCH-4): db:seed re-creates every
  # system Phrase row idempotently on each boot, so a miss here is a seed/render
  # bug worth surfacing — not a normal case to silently paper over with the
  # GreetingCatalog constant (which is now seed-data + structural metadata only).
  # Returning nil is safe: callers fall back to tenant.greeting_text / TTS.
  # Scoped to the system rows plus this tenant's own: a slug another tenant
  # also uses must never put that tenant's wording in this caller's ear.
  def phrase_text(slug, lang, tenant)
    return nil if slug.blank?
    p = Phrase.visible_to(tenant).where(slug: slug.to_s).order(Arel.sql("tenant_id IS NULL DESC")).first
    return p.text(lang) if p && p.text(lang).present?
    Rails.logger.warn("phrase_text: no Phrase row for slug=#{slug.inspect} lang=#{lang.inspect} — check db:seed")
    nil
  end

  # Language to use for greeting + Whisper. Delegates to LanguageResolver
  # which centralizes contact override + auto-detect + pinned-language
  # precedence. Kept here as a thin wrapper for backwards compat with
  # any in-flight callers within this controller.
  def caller_language(call)
    LanguageResolver.for(call)
  end

  # Map two-letter language code to full Telnyx-accepted locale.
  def language_locale(lang)
    lang.to_s == "it" ? "it-IT" : "en-US"
  end

  # Per-tenant silence cutoff for the screening recording. The tenant's
  # screening_speech_timeout column was previously inert (the call flow
  # hardcoded the constant); now it's honoured. Value is "auto"/blank (→
  # default) or an integer 1..60 (validated on the Tenant model).
  def screening_silence_timeout(tenant)
    raw = tenant.screening_speech_timeout.to_s.strip
    return SCREENING_SILENCE_TIMEOUT_SECS if raw.blank? || raw == "auto"
    (Integer(raw, exception: false) || SCREENING_SILENCE_TIMEOUT_SECS).clamp(1, 60)
  end

  # === Ring, no answer, voicemail ===

  def ring_operator(call, target)
    # Before the command, not after: the dialled leg can hang up, or be diverted
    # back to us, before Telnyx has even answered this request. Not reported to
    # railsdav yet: whether anybody answers decides what there is to report.
    claim(call, from: "initiated", to: "transfer_dialing", status: Call.statuses[:legit])
    transfer = cc_client.transfer(call.call_control_id, to: target, timeout_secs: RING_TIMEOUT_SECS,
                                                        target_leg_client_state: "ring:#{call.id}")
    if transfer[:ok]
      note_failed_ring_push(call) unless RingNotifier.push(call)
    else
      Rails.logger.warn("transfer failed for call #{call.id}; falling back to voicemail")
      Sentry.capture_message("Call transfer command failed; fell back to voicemail (call #{call.id})") if defined?(Sentry)
      voicemail = call.routing.except("ring").merge("disposition" => "voicemail")
      send_to_voicemail(call, routing: voicemail) || report_unannounced(call, routing: voicemail)
    end
  end

  # Nobody was told who is calling. If the caller gives up while it rings, the
  # missed-call push makes up for it: later (finalize_abandoned_call), or here
  # when they were gone before the push had failed.
  def note_failed_ring_push(call)
    return if claim(call, from: "transfer_dialing", to: "transfer_dialing",
                          routing: call.routing.merge("ring_push" => "failed"))

    report_unannounced(call)
  end

  # The caller had already gone when the phone could not be rung, or when the
  # push for the ring failed: handle_hangup took it for a ring the owner saw.
  def report_unannounced(call, routing: nil)
    call.reload
    return unless call.unknown? && call.notified_at.nil?
    call.update!(routing: routing) if routing
    NotifyJob.perform_later(call.id)
  end

  # Status :recording from here on: if the call is lost before a message exists,
  # ReconcileStuckScreeningsJob finds it by that status and reports it.
  def send_to_voicemail(call, routing: call.routing)
    # Marked as spam while it rang: no message from this caller either.
    if call.spam?
      hang_up_now(call) if claim(call, from: "transfer_dialing", to: "done", routing: routing)
      return
    end
    return unless claim(call, from: %w[initiated transfer_dialing], to: "voicemail_answering",
                              status: Call.statuses[:recording], routing: routing)
    cc_client.answer(call.call_control_id)
  end

  def play_voicemail_prompt(call)
    lang  = caller_language(call)
    voice = VoiceSelector.for_call!(call)
    audio = GreetingAudioResolver.url(tenant: call.tenant, slug: "voicemail_prompt", voice: voice, language: lang)
    play_audio_or_speak(call, audio_url: audio,
                        fallback_text: phrase_text("voicemail_prompt", lang, call.tenant), lang: lang)
  rescue StandardError => e
    # Typically a locked database while picking the voice. The message matters
    # more than the prompt.
    Rails.logger.error("voicemail prompt failed for call #{call.id}: #{e.class}: #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
    { ok: false }
  end

  def record_message(call)
    return unless claim(call, from: "voicemail_prompt_playing", to: "recording")
    recording = cc_client.record_start(call.call_control_id,
      format: RECORDING_FORMAT,
      max_length: call.tenant.max_recording_seconds || VOICEMAIL_MAX_SECS,
      timeout_secs: VOICEMAIL_SILENCE_TIMEOUT_SECS,
      play_beep: true)
    hang_up_now(call) unless recording[:ok]
  end

  def cc_client
    @cc_client ||= CallControlClient.new
  end

  # === Webhook authentication ===

  def request_payload
    request.body.rewind
    raw = request.body.read
    return {} if raw.empty?
    JSON.parse(raw)
  rescue JSON::ParserError
    {}
  end

  def verify_telnyx_request
    return if signature_valid?
    return if fallback_token_valid?
    return head :unauthorized unless synthetic_token_valid?

    # The synthetic token stands in for Telnyx's signature, so it is confined
    # to the e2e tenant: a leaked token must not be able to forge calls for a
    # real one. In production an unconfined token is refused outright, as the
    # e2e inspector does.
    @synthetic_only = true
    head :forbidden if Rails.env.production? && ENV["E2E_TENANT_SLUG"].blank?
  end

  # Slug of the only tenant this request may act on; nil when unrestricted.
  def synthetic_tenant_slug
    ENV["E2E_TENANT_SLUG"].presence if @synthetic_only
  end

  # Calls this request may look up by call_control_id.
  def reachable_calls
    return Call.all unless synthetic_tenant_slug
    Call.where(tenant_id: Tenant.where(slug: synthetic_tenant_slug).select(:id))
  end

  def signature_valid?
    sig = request.headers["Telnyx-Signature-Ed25519"]
    ts  = request.headers["Telnyx-Timestamp"]
    return false if sig.blank? || ts.blank?

    request.body.rewind
    payload = request.body.read

    TelnyxSignatureVerifier.new.verify(payload: payload, signature: sig, timestamp: ts)
  end

  def fallback_token_valid?
    return false unless fallback_enabled?
    expected = ENV.fetch("WEBHOOK_TOKEN", "")
    expected.present? && ActiveSupport::SecurityUtils.secure_compare(params[:token].to_s, expected)
  end

  # Opt-in: a static secret in the query string replaces the signature only
  # where the operator asked for it, not wherever WEBHOOK_TOKEN happens to be set.
  def fallback_enabled?
    ENV["WEBHOOK_TOKEN"].present? && ENV["WEBHOOK_TOKEN_FALLBACK"] == "1"
  end

  # Separate auth path for `bin/synthetic_call`. Requires a distinct env
  # var (SYNTHETIC_WEBHOOK_TOKEN) which is unset by default, so this is
  # opt-in per-deployment and never accidentally exposes the live
  # webhook surface to anonymous requests. The synthetic script signs
  # its events with this token in the `?synthetic_token=…` param.
  def synthetic_token_valid?
    expected = ENV["SYNTHETIC_WEBHOOK_TOKEN"].to_s
    return false if expected.empty?
    ActiveSupport::SecurityUtils.secure_compare(params[:synthetic_token].to_s, expected)
  end

  # Optional time injection for e2e tests, gated on synthetic auth so
  # production Telnyx requests can never inject. Strict ISO8601 with
  # explicit timezone offset; on parse failure we log and fall back to
  # Time.current rather than silently masking the bug.
  def e2e_injected_time
    return nil unless synthetic_token_valid?
    raw = request.headers["X-E2E-Now"]
    return nil if raw.blank?
    Time.zone.iso8601(raw)
  rescue ArgumentError
    Rails.logger.warn("X-E2E-Now: parse failed for #{raw.inspect}; ignoring")
    nil
  end
end
