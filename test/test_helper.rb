# Opt-in line/branch coverage: `COVERAGE=1 bin/rails test`. Must load before any
# application code. Gated so normal/CI runs aren't slowed; a COVERAGE=1 CI job
# enforces the floor below (TEST-7).
if ENV["COVERAGE"]
  require "simplecov"
  SimpleCov.start "rails" do
    enable_coverage :branch
    add_filter "/test/"
    add_filter "/config/"
    add_filter "/db/"
    # Floor a few points below the measured baseline (line ~86%, branch ~72% as
    # of 2026-06) so coverage can't silently regress, with headroom for churn.
    minimum_coverage line: 80, branch: 65
  end
end

ENV["RAILS_ENV"] ||= "test"
ENV["WEBHOOK_TOKEN"] ||= "test-webhook-token"
# Keep token-fallback enabled in tests so existing webhook tests using ?token=
# continue to work without fabricating Ed25519 signatures everywhere.
# Tests that exercise signature verification override this explicitly.
ENV["WEBHOOK_TOKEN_FALLBACK"] ||= "1"
ENV["APP_DOMAIN"] ||= "https://callscreen.test"
ENV["OPENROUTER_API_KEY"] ||= "test-openrouter-key"
ENV["OPENROUTER_MODEL"] ||= "nvidia/nemotron-3-ultra-550b-a55b:free"
ENV["TELNYX_API_KEY"] ||= "test-telnyx-key"
ENV["WHISPER_API_URL"] ||= "http://faster-whisper.test:8000"
ENV["NTFY_URL"] ||= "http://ntfy.test/callscreen"
# Default to OFF so existing tests don't accidentally trigger external lookups.
# Tests that exercise the lookup explicitly set these via stubs.
ENV["RAILSDAV_API_URL"] ||= ""
ENV["RAILSDAV_API_TOKEN"] ||= ""

require_relative "../config/environment"
require "rails/test_help"
require "webmock/minitest"

WebMock.disable_net_connect!(allow_localhost: true)

# No real DNS in tests: a name resolves to a public documentation address.
# Anything written as an address ("127.0.0.1", "2130706433", "::1") still goes
# through the system resolver, which needs no network for those.
SsrfGuard.resolver = lambda do |host|
  host.match?(/\A[\d.]+\z|:/) ? SsrfGuard::SYSTEM_RESOLVER.call(host) : [ "203.0.113.10" ]
end

# Recordings and voice samples resolve under tmp/ in this env (StoragePaths);
# several tests write there directly, so the directories must exist.
[ StoragePaths::RECORDINGS, StoragePaths::VOICE_SAMPLES ].each { |dir| FileUtils.mkdir_p(dir) }

module ActiveSupport
  class TestCase
    fixtures :all
  end
end
