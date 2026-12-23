require "test_helper"

# Rack::Attack throttles are abuse protection; a path typo or limit regression
# silently disables them. In the test env the default Rack::Attack store is the
# NullStore (counters never persist → throttles are no-ops), so we swap in a
# real MemoryStore for the duration of each test and restore it after.
class RackAttackTest < ActionDispatch::IntegrationTest
  setup do
    @original_store = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
  end

  teardown do
    Rack::Attack.cache.store.clear
    Rack::Attack.cache.store = @original_store
  end

  test "admin login is throttled by submitted email after 5 attempts" do
    response_codes = Array.new(6) do
      post tenant_session_url, params: { tenant: { email: "throttle@example.test", password: "wrong" } }
      @response.response_code
    end
    assert_includes response_codes, 429, "the 6th same-email login attempt must be throttled"
    assert_response :too_many_requests
  end

  test "the login throttle cannot be dodged with a trailing slash or a format suffix" do
    response_codes = %w[/admin/login /admin/login/ /admin/login.json /admin/login /admin/login/ /admin/login.json].map do |path|
      post path, params: { tenant: { email: "dodge@example.test", password: "wrong" } }
      @response.response_code
    end
    assert_equal 429, response_codes.last, "six attempts on one email are one too many, however the path is spelled"
  end

  test "a Forwarded header neither dodges the address limit nor charges someone else's" do
    attempt = lambda do |i, forwarded_for|
      post tenant_session_url, params: { tenant: { email: "f#{i}@example.test", password: "wrong" } },
           headers: { "X-Forwarded-For" => "198.51.100.7", "Forwarded" => "for=#{forwarded_for}" }
      @response.response_code
    end
    codes = Array.new(11) { |i| attempt.call(i, "203.0.113.#{i + 1}") }
    assert_equal 429, codes.last
    refute_includes codes.first(10), 429

    post tenant_session_url, params: { tenant: { email: "victim@example.test", password: "wrong" } },
         headers: { "X-Forwarded-For" => "203.0.113.1" }
    assert_not_equal 429, @response.response_code
  end

  test "voice clone renders are throttled by IP" do
    response_codes = Array.new(4) do
      post "/admin/voice_sample/clone"
      @response.response_code
    end
    assert_equal 429, response_codes.last
    refute_includes response_codes.first(3), 429
  end

  test "voice sample uploads have their own limit, which leaves renders and removal alone" do
    response_codes = Array.new(11) do |i|
      post i.even? ? "/admin/voice_sample" : "/admin/voice_sample/"
      @response.response_code
    end
    assert_equal 429, response_codes.last
    refute_includes response_codes.first(10), 429

    post "/admin/voice_sample/clone"
    assert_not_equal 429, @response.response_code
    post "/admin/voice_sample", params: { _method: "delete" }
    assert_not_equal 429, @response.response_code
  end

  test "a throttled console request says so in the tenant's language" do
    tenant = tenants(:other)
    tenant.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
    post tenant_session_url, params: { tenant: { email: tenant.email, password: "test-password-1234" } }

    { "it" => "Troppe richieste", "en" => "Too many requests" }.each do |locale, title|
      tenant.update_columns(admin_locale: locale)
      4.times { post "/admin/voice_sample/clone" }
      assert_response :too_many_requests
      assert_select "html[lang=#{locale}] h1", title
      assert_select "p", /\d+ minut/
      assert_includes 1..3600, @response.headers["retry-after"].to_i
    end
  end

  test "a throttled login is explained in Italian, a webhook gets the plain reply" do
    11.times { post tenant_session_url, params: { tenant: { email: "x@example.test", password: "wrong" } } }
    assert_response :too_many_requests
    assert_select "h1", "Troppe richieste"

    61.times { post telnyx_voice_url, params: "{}", headers: { "Content-Type" => "application/json" } }
    assert_response :too_many_requests
    assert_equal "Retry later\n", @response.body
  end

  test "the telnyx webhook is throttled by IP past 60 req/min" do
    last = nil
    61.times do
      post telnyx_voice_url, params: "{}", headers: { "Content-Type" => "application/json" }
      last = @response.response_code
    end
    assert_equal 429, last
  end

  test "the e2e inspector is throttled by IP past 30 req/min" do
    last = nil
    31.times do
      get e2e_tenant_url(slug: "default", synthetic_token: "probe")
      last = @response.response_code
    end
    assert_equal 429, last
  end

  test "a single webhook request is not throttled (rejected by auth instead)" do
    post telnyx_voice_url, params: "{}", headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
  end
end
