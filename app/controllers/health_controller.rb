# Liveness + readiness probe for the Docker/Traefik healthcheck at /up.
#
# Inherits ActionController::Base directly (NOT ApplicationController) so it
# skips `allow_browser versions: :modern` — otherwise curl's healthcheck
# request would be rejected with 406. Unlike rails/health#show (which only
# proves the process renders), this verifies the primary AND queue SQLite
# databases are reachable, so a wedged DB (busy-timeout exhaustion, WAL on a
# full disk) surfaces as an unhealthy container instead of a green 200
# (OPS-8). Kept cheap to stay under the 5 s healthcheck timeout.
class HealthController < ActionController::Base
  # No live Worker heartbeat within this window ⇒ the job fleet is stalled. Set
  # generous (≈5 missed 60 s heartbeats) so a busy moment can't flap the probe;
  # a real stall (SQLite lock storm, 2026-07-16) leaves heartbeats stale for
  # minutes-to-days.
  WORKER_STALE_AFTER = 5.minutes

  def show
    checks = { primary: db_ok?(ActiveRecord::Base) }
    checks[:queue]   = db_ok?(SolidQueue::Record) if defined?(SolidQueue::Record)
    checks[:workers] = workers_live?              if defined?(SolidQueue::Process)

    if checks.values.all?
      render plain: "OK", status: :ok
    else
      render plain: "FAIL #{checks.inspect}", status: :service_unavailable
    end
  end

  private

  def db_ok?(klass)
    klass.connection.select_value("SELECT 1").to_i == 1
  rescue StandardError => e
    Rails.logger.error("HealthController: #{klass} DB check failed: #{e.class}: #{e.message}")
    false
  end

  # A stalled job worker (SQLite lock storm, 2026-07-16) leaves Puma serving
  # HTTP while the default queue never drains — /up stayed a green 200 for
  # ~1.5 days and nothing recycled the container. Folding worker heartbeats into
  # the probe makes that state unhealthy so restart automation can recycle it.
  # Traefik routes on "container running", not Docker health, so a stale *job*
  # worker won't pull the *web* out of rotation and reject call webhooks.
  #
  # Per-queue coverage (2026-07-26): requiring *any* live Worker missed a hung
  # rendering worker that stopped heartbeating while the default worker stayed
  # healthy. RequeueStuckRendersJob piled up for days and the hourly watchdog
  # screamed, but /up stayed green. Now every queue named in config/queue.yml
  # must have at least one Worker with a fresh heartbeat (or a Worker on "*").
  #
  # Fail OPEN: an empty process table means a fresh boot before the supervisor
  # registered (the healthcheck start_period covers it), and any unexpected
  # error must not take down an otherwise-healthy web — a genuinely unreachable
  # queue DB is already caught by the :queue check above. We only fail CLOSED on
  # a positive "processes exist but required queues lack a live Worker".
  def workers_live?
    processes = SolidQueue::Process.all.to_a
    return true if processes.empty?

    live = processes.select { |process| worker_fresh?(process) }
    return false if live.empty?

    required = required_worker_queues
    return true if required.empty?

    covered = live.flat_map { |process| process_queues(process) }.to_set
    return true if covered.include?("*")

    # Array#- does not accept a Set (TypeError on Ruby 3.4); reject keeps the
    # check pure and avoids the outer rescue failing open on a real gap.
    missing = required.reject { |queue| covered.include?(queue) }
    if missing.any?
      Rails.logger.warn("HealthController: no live worker for queues: #{missing.sort.join(', ')}")
      return false
    end

    true
  rescue StandardError => e
    Rails.logger.error("HealthController: worker liveness check failed: #{e.class}: #{e.message}")
    true
  end

  def worker_fresh?(process)
    process.kind == "Worker" &&
      process.last_heartbeat_at.present? &&
      process.last_heartbeat_at > WORKER_STALE_AFTER.ago
  end

  # Queues a Solid Queue worker process claims, from its registered metadata
  # (Worker#metadata stores `queues: "default,rendering"` / `"*"`).
  def process_queues(process)
    meta = process.respond_to?(:metadata) ? process.metadata : nil
    return [] unless meta.is_a?(Hash)

    raw = meta["queues"] || meta[:queues]
    return [] if raw.blank?

    raw.to_s.split(",").map(&:strip).reject(&:blank?)
  end

  # Queues that config/queue.yml tells Solid Queue to run a worker for. Read at
  # request time so a config change without reboot is observed; rescued to []
  # so a parse quirk fails open (any live Worker still satisfies the probe).
  def required_worker_queues
    config = Rails.application.config_for(:queue)
    workers = config[:workers] || config["workers"] || []
    workers.flat_map { |worker|
      raw = worker[:queues] || worker["queues"]
      Array(raw).flat_map { |entry| entry.to_s.split(",") }
    }.map(&:strip).reject { |q| q.blank? || q == "*" }.uniq
  rescue StandardError => e
    Rails.logger.error("HealthController: required queues lookup failed: #{e.class}: #{e.message}")
    []
  end
end
