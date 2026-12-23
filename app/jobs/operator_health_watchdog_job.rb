# Aggregate health watchdog. Per-event Sentry capture exists throughout, but
# nothing tells the operator when failures ACCUMULATE — a systemic
# Telnyx/Whisper/TTS problem or a growing Solid Queue dead set otherwise
# produces only log lines no one watches. This runs hourly, tallies failures
# over the trailing window, and pushes a single digest to the OPERATOR ntfy
# (the ENV default, never a tenant url — so it bypasses the per-tenant
# "disabled" opt-out the e2e tenant uses).
class OperatorHealthWatchdogJob < ApplicationJob
  include OperatorAlert

  queue_as :default

  WINDOW = 1.hour

  # A ready execution older than this means its queue has no live consumer
  # (worker died, or — the incident that motivated the check — a recurring
  # task enqueued into a queue no worker in config/queue.yml listens to).
  STALE_READY_AFTER = 15.minutes

  # A run that executes this long after it was enqueued is a backlog-drain run:
  # the worker was stalled and just came back, so every hourly execution that
  # piled up unprocessed now runs back-to-back. Firing one ntfy digest per
  # backlogged hour flooded the operator with ~40 near-identical pushes in 17 s
  # when a 2026-07-16 SQLite lock storm wedged the worker for ~1.5 days. A
  # healthy run executes within seconds of enqueue, so this threshold is far
  # above any legitimate scheduling delay.
  STALE_DISPATCH_AFTER = 10.minutes

  # Problems that last for days until somebody acts: reported once, then again
  # only after this long, not in every hourly run.
  REMIND_AFTER = { classifier: 1.day, canary: 1.day, credit: 7.days }.freeze

  # This many screened calls in a row without a verdict is an outage.
  CLASSIFIER_FAILURES = 3
  CLASSIFIER_WINDOW = 7.days

  MIN_CREDIT_USD = 0.50

  # Settings, not Rails.cache: the cache is lost with every new container.
  def self.reported_key(problem) = "watchdog_reported_#{problem}"

  def self.mark_reported(problem)
    Setting.set(reported_key(problem), Time.current.iso8601)
  end

  def perform(window: WINDOW)
    # Drop backlog-drain executions: the freshly-scheduled run reports the real
    # current state, so skipping the stale pile loses no signal — it only spares
    # the operator the flood. (nil enqueued_at ⇒ run inline, e.g. tests ⇒ keep.)
    if backlog_drain_run?
      Rails.logger.info("OperatorHealthWatchdogJob: skipping backlog-drain run (enqueued_at=#{enqueued_at.inspect})")
      return
    end

    since = window.ago

    dead_set      = solid_queue_dead_count(since)
    stale_ready   = solid_queue_stale_ready_count
    failed_calls  = Call.where(status: :failed).where(updated_at: since..).count
    # A phrase that already had audio stays "rendered" when rendering it again
    # fails; only last_render_error tells. It also holds the note about a
    # greeting worth another listen, which did render.
    failed_again   = Phrase.where.not(last_render_error: nil)
                           .where.not("last_render_error LIKE ?", "#{GreetingWarning::PREFIX}%")
    failed_renders = Phrase.where(render_status: "failed").or(failed_again).where(updated_at: since..).count
    stuck_calls   = Call.where(flow_state: SweepStuckCallsJob::SWEEPABLE_STATES, hung_up_at: nil)
                        .where(created_at: ..SweepStuckCallsJob::STUCK_AFTER.ago).count
    # railsdav lookups degrade silently to MISS on any error, so an outage
    # quietly stops honoring central allow/block + global-spam with no symptom.
    # A reachability probe makes it a monitored dependency.
    railsdav_down = railsdav_configured? && !railsdav_reachable?

    in_operator_language do
      lasting = lasting_problems

      # railsdav_down and the lasting problems contribute no count, so fold them
      # into the total or the zero-guard below would suppress their alert.
      total = dead_set + stale_ready + failed_calls + failed_renders + stuck_calls +
              (railsdav_down ? 1 : 0) + lasting.size
      next if total.zero?

      lines = []
      lines << text(:railsdav_down)                          if railsdav_down
      lines << text(:dead_jobs, count: dead_set)             if dead_set.positive?
      lines << text(:stale_jobs, count: stale_ready)         if stale_ready.positive?
      lines << text(:failed_calls, count: failed_calls)      if failed_calls.positive?
      lines << text(:failed_renders, count: failed_renders)  if failed_renders.positive?
      lines << text(:stuck_calls, count: stuck_calls)        if stuck_calls.positive?
      lines.concat(lasting.values)

      Rails.logger.warn("OperatorHealthWatchdogJob: #{lines.join('; ')}")
      delivered = alert_operator(title: text(:title, count: total), message: lines.join("\n"))
      lasting.each_key { |problem| self.class.mark_reported(problem) } if delivered
    end
  end

  private

  def text(key, **)
    I18n.t("operator.health.#{key}", **)
  end

  # Lines for the problems whose reminder is due, by REMIND_AFTER key.
  def lasting_problems
    lines = {}
    { classifier: classifier_failure, canary: ClassifierCanaryJob.last_failure }.each do |problem, reason|
      if reason.nil?
        # Over: the next outage is reported at once.
        Setting.where(key: self.class.reported_key(problem)).delete_all
      elsif reminder_due?(problem)
        lines[problem] = text(problem, reason: reason, count: CLASSIFIER_FAILURES)
      end
    end

    if reminder_due?(:credit)
      credit = OpenRouterCredit.remaining
      if credit && credit < MIN_CREDIT_USD
        lines[:credit] = text(:credit, amount: ActiveSupport::NumberHelper.number_to_currency(credit, unit: "$", precision: 2))
      end
    end
    lines
  end

  def reminder_due?(problem)
    reported_at = Setting.get(self.class.reported_key(problem))
    reported_at.nil? || Time.zone.iso8601(reported_at) <= REMIND_AFTER.fetch(problem).ago
  end

  # Why the latest screened calls got no verdict, or nil when one of them did.
  def classifier_failure
    latest = Call.where(ai_classification_source: "llm", created_at: CLASSIFIER_WINDOW.ago..)
                 .where.not(ai_classification: nil)
                 .recent.limit(CLASSIFIER_FAILURES).pluck(:ai_classification)
    return if latest.size < CLASSIFIER_FAILURES || !latest.all? { |verdict| verdict["error"] }
    latest.first["reason"]
  end

  # True when this execution was enqueued long enough ago to be a drain of a
  # stalled queue rather than its scheduled hourly run. Fail open (treat as a
  # normal run) on a missing/unparseable timestamp so a quirk here can never
  # silence a real alert.
  def backlog_drain_run?
    return false if enqueued_at.blank?

    Time.current - enqueued_at.to_time > STALE_DISPATCH_AFTER
  rescue StandardError => e
    Rails.logger.warn("OperatorHealthWatchdogJob: dispatch-staleness check failed: #{e.class}: #{e.message}")
    false
  end

  # Count only failures within the trailing window — consistent with the other
  # metrics. The dead set ACCUMULATES (Solid Queue never auto-clears it), so
  # reporting the cumulative total made the digest cry the same stale number
  # every hour long after the operator had addressed (or cleared) it. Recent
  # failures are the actionable signal. Guard the constant so a future Solid
  # Queue rename can't crash the watchdog (it would just report 0).
  def solid_queue_dead_count(since)
    return 0 unless defined?(SolidQueue::FailedExecution)
    SolidQueue::FailedExecution.where(created_at: since..).count
  rescue StandardError => e
    Rails.logger.error("OperatorHealthWatchdogJob: dead-set count failed: #{e.class}: #{e.message}")
    0
  end

  # Ready executions that have sat unclaimed past STALE_READY_AFTER. Unlike the
  # dead set this needs no time window: processed executions vanish, so a
  # non-zero count means the problem is live RIGHT NOW (dead worker, or a job
  # routed to a queue nothing consumes). Guarded like the dead-set count so a
  # Solid Queue rename degrades to 0 instead of crashing the watchdog.
  def solid_queue_stale_ready_count
    return 0 unless defined?(SolidQueue::ReadyExecution)
    SolidQueue::ReadyExecution.where(created_at: ..STALE_READY_AFTER.ago).count
  rescue StandardError => e
    Rails.logger.error("OperatorHealthWatchdogJob: stale-ready count failed: #{e.class}: #{e.message}")
    0
  end

  # Only alert on unreachability when railsdav is actually configured — a
  # deployment with no RAILSDAV_API_URL intentionally runs without it.
  def railsdav_configured?
    ENV["RAILSDAV_API_URL"].to_s.strip.present? && ENV["RAILSDAV_API_TOKEN"].to_s.present?
  end

  # Off the call hot path (hourly :default job), so a generous timeout is fine —
  # too tight would produce false "non raggiungibile" alerts under load. Probes
  # the Bearer-gated /api/health endpoint.
  def railsdav_reachable?
    base = ENV["RAILSDAV_API_URL"].to_s.strip.chomp("/")
    response = HTTParty.get(
      "#{base}/api/health",
      headers: { "Authorization" => "Bearer #{ENV['RAILSDAV_API_TOKEN']}", "Accept" => "application/json" },
      timeout: 4
    )
    response.success?
  rescue StandardError => e
    Rails.logger.warn("OperatorHealthWatchdogJob: railsdav health probe failed: #{e.class}: #{e.message}")
    false
  end
end
