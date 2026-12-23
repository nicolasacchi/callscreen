# Durable throttle counters in production: the default Rails.cache is a
# per-process memory store, so login-throttle state would reset on every
# deploy and not coordinate across workers. A FileStore on the storage volume
# survives restarts. Test/dev keep the default memory store so throttle tests
# stay deterministic (SEC-3).
if Rails.env.production?
  Rack::Attack.cache.store = ActiveSupport::Cache::FileStore.new(
    Rails.root.join("storage", "rack_attack_cache").to_s
  )
end

# Rack reads a "Forwarded" header before X-Forwarded-For. The proxy in front
# of the app writes only the latter, so the former is whatever the client sent:
# a new value per request would escape every limit counted by address.
Rack::Request.forwarded_priority = [ :x_forwarded ]

Rack::Attack.throttle("telnyx/ip", limit: 60, period: 1.minute) do |req|
  req.ip if req.path.start_with?("/telnyx/")
end

# ntfy action endpoints are authed only by a signed token (no session). Throttle
# by IP so a leaked/forwarded token can't be replayed in a tight loop (SEC-1).
Rack::Attack.throttle("ntfy/ip", limit: 30, period: 1.minute) do |req|
  req.ip if req.path.start_with?("/ntfy/")
end

# The /e2e/* inspector endpoints are gated only by the shared
# SYNTHETIC_WEBHOOK_TOKEN (no session, no signature). Throttle by IP so the
# token can't be brute-forced at line rate. Legit e2e runs are scripted and
# low-rate — a handful of reads per fired call, see e2e/e2e_helper.rb.
Rack::Attack.throttle("e2e/ip", limit: 30, period: 1.minute) do |req|
  req.ip if req.path.start_with?("/e2e/")
end

# "/admin/login/", "//admin/login" and "/admin/login.json" all reach the same
# action; compare the path the router will see, without a format suffix.
admin_path = lambda do |req|
  ActionDispatch::Journey::Router::Utils.normalize_path(req.path).sub(%r{\.[^/.]+\z}, "")
end

# Throttle admin login by IP
Rack::Attack.throttle("admin/login/ip", limit: 10, period: 5.minutes) do |req|
  req.ip if req.post? && admin_path.call(req) == "/admin/login"
end

# A clone render holds the rendering worker for up to 15 minutes.
Rack::Attack.throttle("admin/voice_clone/ip", limit: 3, period: 1.hour) do |req|
  req.ip if req.post? && admin_path.call(req) == "/admin/voice_sample/clone"
end

# An upload with consent queues a render too, but refused files count as well:
# a few wrong ones must not use up the renders.
Rack::Attack.throttle("admin/voice_sample/ip", limit: 10, period: 1.hour) do |req|
  req.ip if req.post? && admin_path.call(req) == "/admin/voice_sample"
end

# Throttle admin login by submitted email (slows credential stuffing across IPs)
Rack::Attack.throttle("admin/login/email", limit: 5, period: 20.minutes) do |req|
  if req.post? && admin_path.call(req) == "/admin/login"
    email = req.params.dig("tenant", "email").to_s.downcase.strip.presence
    email
  end
end

# A person reads the console's refusals: say what happened and for how long, in
# the signed-in tenant's language. Everything else keeps the plain reply.
default_responder = Rack::Attack.throttled_responder
Rack::Attack.throttled_responder = lambda do |req|
  next default_responder.call(req) unless req.env["rack.attack.matched"].start_with?("admin/")

  data = req.env["rack.attack.match_data"]
  retry_after = data[:period] - data[:epoch_time] % data[:period]
  tenant = req.env["warden"]&.user(scope: :tenant, run_callbacks: false)
  locale = tenant&.admin_locale.presence_in(%w[it en]) || I18n.default_locale
  text = ->(key, **values) { ERB::Util.html_escape(I18n.t("admin.throttled.#{key}", locale: locale, **values)) }
  body = <<~HTML
    <!DOCTYPE html>
    <html lang="#{locale}">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>#{text.call(:title)}</title>
    </head>
    <body>
      <h1>#{text.call(:title)}</h1>
      <p>#{text.call(:retry_in, count: (retry_after / 60.0).ceil)}</p>
      <p><a href="/admin">#{text.call(:back)}</a></p>
    </body>
    </html>
  HTML
  [ 429, { "content-type" => "text/html; charset=utf-8", "retry-after" => retry_after.to_s }, [ body ] ]
end
