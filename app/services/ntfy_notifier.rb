class NtfyNotifier
  WARN_THRESHOLD = 3

  # Raised by `notify` callers (NotifyJob) that want a failed push to be retried
  # rather than silently lost. `notify` itself never raises — it returns a
  # boolean — so callers opt into retry by inspecting the return value.
  class DeliveryError < StandardError; end

  # Connects to an address SsrfGuard has vetted, while Host, SNI and the
  # certificate check keep using the name in the URL.
  class PinnedConnection < HTTParty::ConnectionAdapter
    def connection
      super.tap { |http| http.ipaddr = options.dig(:connection_adapter_options, :ipaddr) }
    end
  end

  @consecutive_failures = 0
  @mutex = Mutex.new

  class << self
    attr_accessor :consecutive_failures

    def reset_failure_count!
      @mutex.synchronize { @consecutive_failures = 0 }
    end

    # Per-tenant push: caller can pass `url:` and `tenant_priority:` to override
    # the global ENV defaults. Both fall back to ENV when blank so single-tenant
    # installs keep working unchanged.
    #
    # With `call:`, a tap on the push opens the call page and the buttons that
    # suit the call are added (NtfyCallButtons). `click:` and `buttons:` replace
    # them; `buttons: []` means none.
    #
    # Returns true when the push was delivered (HTTP 2xx) OR intentionally
    # suppressed (blank destination / "disabled" sentinel) — i.e. "nothing more
    # to do". Returns false when a send was attempted but FAILED (non-2xx
    # response or a raised transport error), so callers can release a notified_at
    # claim and retry instead of treating a dropped push as success.
    #
    # `tenant_priority` (the operator's configured per-tenant priority) WINS over
    # the per-call `priority` when it is an explicit NON-default choice (max/high/
    # low/min) — an operator who picks one expects it to take effect. The column
    # defaults to "default", which means "no override, keep the per-call urgency"
    # (spam=low, legit=high) rather than flattening every push to priority 3.
    #
    # No tags: ntfy puts the emoji of a tag ("warning", "phone") before the title,
    # which brings its own, and shows other tags as bare words.
    def notify(title:, message:, priority: nil, url: nil, tenant_priority: nil,
               call: nil, click: nil, buttons: nil, timeout: 10)
      # Explicit per-tenant opt-out: a tenant whose ntfy_url is "disabled" never
      # sends, even though the ENV fallback would otherwise kick in. Used by the
      # e2e tenant so test runs don't push to the operator's real phone.
      return true if url.to_s.strip == "disabled"
      destination = (url.presence || ENV["NTFY_URL"]).to_s.strip
      return true unless destination.present?

      # A tenant's URL was vetted when it was saved, but the name can resolve
      # elsewhere by now. The operator's own NTFY_URL is trusted as configured,
      # and so are the hosts SsrfGuard.trusted? knows.
      connection = {}
      host = URI.parse(destination).hostname
      if url.present? && !SsrfGuard.trusted?(host)
        address = SsrfGuard.public_address(host)
        if address.nil?
          record_failure!("ntfy destination does not resolve to a public address")
          return false
        end
        connection = { connection_adapter: PinnedConnection, connection_adapter_options: { ipaddr: address } }
      end

      headers = {
        # Title rides in an HTTP header; strip CR/LF/control chars so a caller
        # name containing a newline can't truncate the request or inject headers
        # (Net::HTTP raises on bare CR/LF, which `notify` would otherwise swallow
        # as a lost push). Emoji/UTF-8 are intentionally preserved.
        "Title" => sanitize_header(title).truncate(100),
        "Priority" => effective_priority(tenant_priority, priority),
        "X-Request-ID" => Current.request_id.to_s
      }
      click ||= "#{app_url}/admin/calls/#{call.id}" if call
      headers["Click"] = sanitize_header(click) if click.present?
      buttons ||= NtfyCallButtons.for(call) if call
      headers["Actions"] = actions_header(buttons) if buttons.present?

      # follow_redirects: false — HTTParty follows redirects by default, so a
      # tenant ntfy_url 302 to link-local would be an SSRF path.
      response = HTTParty.post(destination, headers: headers, body: message.to_s, timeout: timeout,
                               follow_redirects: false, **connection)

      # HTTParty/Net::HTTP do NOT raise on 4xx/5xx — they return a response. A
      # rejecting-but-reachable ntfy server (wrong topic 404, auth 401/403,
      # rate-limit 429, transient 503) must count as a failure, not a silent
      # success that resets the counter. Mirrors RailsdavSpamReporter.
      if response.success?
        @mutex.synchronize { @consecutive_failures = 0 }
        true
      else
        record_failure!("ntfy HTTP #{response.code}: #{response.body.to_s.first(300)}")
        false
      end
    rescue => e
      record_failure!("#{e.class}: #{e.message}", exception: e)
      false
    end

    def app_url
      ENV.fetch("APP_DOMAIN", "https://example.com").chomp("/")
    end

    private

    # Replace CR/LF/NUL and other control chars with a space; UTF-8 (emoji,
    # accented letters) is preserved.
    def sanitize_header(value)
      value.to_s.gsub(/[[:cntrl:]]/, " ")
    end

    # The per-tenant ntfy_priority column defaults to "default"; treat that (and
    # blank) as "no override" so the per-call urgency stands. Only an explicit
    # non-default operator choice overrides it.
    def effective_priority(tenant_priority, per_call)
      override = tenant_priority.to_s.strip
      override = nil if override.empty? || override == "default"
      override || per_call.presence || ENV.fetch("NTFY_PRIORITY", "default")
    end

    def record_failure!(detail, exception: nil)
      Rails.logger.error("NtfyNotifier error: #{detail}")
      failures = @mutex.synchronize { @consecutive_failures += 1 }
      if failures >= WARN_THRESHOLD
        Rails.logger.warn("NtfyNotifier has failed #{failures} consecutive times")
      end
      # Surface to Sentry like every sibling in the notification path — otherwise
      # an ntfy outage/misconfig is invisible until the operator notices missing
      # pushes. Guarded: Sentry is a no-op when uninitialised (no DSN).
      if defined?(Sentry)
        exception ? Sentry.capture_exception(exception) : Sentry.capture_message("NtfyNotifier delivery failed: #{detail}")
      end
    end

    # ntfy's "simple" format: "," separates the fields and ";" the buttons,
    # except inside double quotes. A malformed header makes ntfy refuse the
    # whole push.
    def actions_header(buttons)
      buttons.map do |button|
        fields = [ button.fetch(:action), quoted(button.fetch(:label)), quoted(button.fetch(:url)) ]
        fields.push("method=POST", "clear=true") if button[:action] == "http"
        fields.join(", ")
      end.join("; ")
    end

    def quoted(value)
      %("#{sanitize_header(value).delete('"\\\\')}")
    end
  end
end
