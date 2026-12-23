require "test_helper"

class CallPolicyTest < ActiveSupport::TestCase
  setup do
    @tenant  = tenants(:default)
    @tenant.update!(max_calls_per_caller_per_day: 10)
    @contact = @tenant.contacts.create!(phone: "+393331110000")
    @miss    = RailsdavContactsClient::MISS
  end

  def decide(external: @miss, from: @contact.phone, mode: "normal")
    CallPolicy.decide(contact: @contact, tenant: @tenant, external: external, from: from, mode: mode)
  end

  def railsdav(**attrs)
    RailsdavContactsClient::Result.new(
      { matched?: false, name: nil, policy: nil, addressbook: nil,
        spam_global: false, spam_metadata: {} }.merge(attrs)
    )
  end

  def own(policy, source: "addressbook", **attrs)
    railsdav(matched?: true, via: "own", policy: policy, policy_source: source, **attrs)
  end

  def family(policy = "screen", **attrs)
    railsdav(matched?: true, via: "family", policy: policy, **attrs)
  end

  def prefix_rule(action)
    @tenant.rules.create!(rule_type: :prefix, action: action, value: @contact.phone, active: true)
  end

  def reach_rate_limit
    @tenant.max_calls_per_caller_per_day.times do |i|
      @tenant.calls.create!(call_sid: "rl-#{i}", from_number: @contact.phone, contact: @contact, status: :screening)
    end
  end

  def assert_decision(disposition, basis, decision, message = nil)
    assert_equal [ disposition, basis ], [ decision.disposition, decision.basis ], message
  end

  test "default disposition is answer" do
    assert_decision :answer, "default", decide
    assert_decision :answer, "default",
                    CallPolicy.decide(contact: @contact, tenant: @tenant, external: @miss, from: @contact.phone)
  end

  test "blacklist → silent spam with no push" do
    @contact.update!(blacklisted: true)
    d = decide
    assert d.spam?
    assert_equal "blacklist", d.source
    assert_equal false, d.notify
  end

  test "whitelist → allow" do
    @contact.update!(whitelisted: true)
    assert_decision :allow, "whitelist", decide
  end

  test "the address book decides for a saved contact, on the basis it names" do
    %w[contact group addressbook].each do |source|
      assert_decision :allow,     source, decide(external: own("allow", source: source))
      assert_decision :voicemail, source, decide(external: own("voicemail", source: source))
      assert_decision :answer,    source, decide(external: own("screen", source: source))

      blocked = decide(external: own("block", source: source, addressbook: "Bad"))
      assert_decision :spam, nil, blocked
      assert_equal "railsdav", blocked.source
      assert_includes blocked.reason, "Bad"
      assert_equal false, blocked.notify, "a blocked contact must not cause a push at every attempt"
    end
  end

  test "a saved contact overrides a stale local blacklist and the global spam list" do
    @contact.update!(blacklisted: true)

    assert decide(external: own("allow", spam_global: true)).allow?
    assert decide(external: own("voicemail", spam_global: true)).voicemail?
    assert decide(external: own("screen", spam_global: true)).answer?
  end

  test "a saved contact overrides a stale local whitelist" do
    @contact.update!(whitelisted: true)

    assert_equal "railsdav", decide(external: own("block")).source
    assert decide(external: own("voicemail")).voicemail?
    assert_decision :answer, "addressbook", decide(external: own("screen"))
  end

  test "a saved contact with a policy callscreen cannot read is screened" do
    @contact.update!(whitelisted: true)
    assert_decision :answer, "addressbook", decide(external: own(nil))
  end

  test "a block rule stops a screened contact but not one the address book lets through" do
    rule = prefix_rule(:block)

    blocked = decide(external: own("screen", source: "contact"))
    assert_equal "rule", blocked.source
    assert_equal rule, blocked.rule

    assert decide(external: own("allow")).allow?
    assert decide(external: own("voicemail")).voicemail?
  end

  test "an allow rule does not lift the screening the address book asks for" do
    prefix_rule(:allow)
    assert_decision :answer, "contact", decide(external: own("screen", source: "contact"))
  end

  test "an unreviewed capture with its automatic screen goes through local flags and the spam list" do
    captured = own("screen", source: "addressbook", origin: "caller")
    assert_decision :answer, "default", decide(external: captured)
    assert_equal "spam_db_global",
                 decide(external: own("screen", source: "addressbook", origin: "caller", spam_global: true)).source

    @contact.update!(whitelisted: true)
    assert_decision :allow, "whitelist", decide(external: captured)

    @contact.update!(whitelisted: false, blacklisted: true)
    assert_equal "blacklist", decide(external: captured).source
  end

  test "screen chosen for an unreviewed capture holds in open mode too" do
    chosen = own("screen", source: "contact", origin: "caller", spam_global: true)
    assert_decision :answer, "contact", decide(external: chosen, mode: "open")
  end

  test "a choice made on an unreviewed capture or on its group counts, the address book default does not" do
    @contact.update!(blacklisted: true)
    assert_decision :allow, "contact", decide(external: own("allow", source: "contact", origin: "caller", spam_global: true))
    assert_decision :voicemail, "contact", decide(external: own("voicemail", source: "contact", origin: "caller"))

    @contact.update!(blacklisted: false)
    assert_equal "railsdav", decide(external: own("block", source: "contact", origin: "caller")).source
    assert_decision :allow, "group", decide(external: own("allow", source: "group", origin: "caller"))
    assert_decision :answer, "default", decide(external: own("allow", source: "addressbook", origin: "caller"))
  end

  test "a relative's contact copied by railsdav is treated like the relative's own entry until somebody chooses" do
    copy = own("screen", source: "addressbook", origin: "family")
    assert_decision :answer, "default", decide(external: copy)
    assert_decision :allow, "mode", decide(external: copy, mode: "open")
    @contact.update!(blacklisted: true)
    assert_equal "blacklist", decide(external: copy).source

    assert_decision :allow, "contact", decide(external: own("allow", source: "contact", origin: "family"))
  end

  test "a group set to screen counts for an unreviewed contact, also in open mode" do
    captured = own("screen", source: "group", policy_group: "Lavoro", origin: "caller")
    assert_decision :answer, "group", decide(external: captured)
    assert_decision :answer, "group", decide(external: captured, mode: "open")
  end

  test "a family match never lets the caller through by itself" do
    assert_decision :answer, "default", decide(external: family)
    assert_decision :answer, "default", decide(external: family("allow"))
    assert_decision :answer, "default", decide(external: family("allow", policy_source: "contact"))
    assert_equal "spam_db_global", decide(external: family(spam_global: true)).source

    @contact.update!(whitelisted: true)
    assert_decision :allow, "whitelist", decide(external: family)
  end

  test "an older railsdav that names no policy source decides as the address book" do
    stub_request(:get, "http://railsdav.test/api/contact_lookup?phone=#{CGI.escape(@contact.phone)}").to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Mario", policy: "allow", addressbook: "Family", contact_id: 7 }.to_json
    )
    previous = ENV.to_h.slice("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
    ENV.update("RAILSDAV_API_URL" => "http://railsdav.test", "RAILSDAV_API_TOKEN" => "test")
    external = RailsdavContactsClient.lookup(@contact.phone)

    assert_decision :allow, "addressbook", decide(external: external)
    assert_decision :voicemail, "addressbook", decide(external: external, mode: "quiet")
  ensure
    %w[RAILSDAV_API_URL RAILSDAV_API_TOKEN].each { |key| ENV[key] = previous&.fetch(key, nil) }
  end

  test "quiet mode sends only address-book-wide allows to voicemail" do
    assert_decision :voicemail, "addressbook", decide(external: own("allow"), mode: "quiet")
    assert_decision :allow, "contact", decide(external: own("allow", source: "contact"), mode: "quiet")
    assert_decision :allow, "group", decide(external: own("allow", source: "group"), mode: "quiet")
    assert_decision :voicemail, "contact", decide(external: own("voicemail", source: "contact"), mode: "quiet")
    assert_decision :answer, "addressbook", decide(external: own("screen"), mode: "quiet")
    assert_decision :answer, "default", decide(mode: "quiet")
    assert decide(external: own("block"), mode: "quiet").spam?

    rule = prefix_rule(:allow)
    assert_decision :allow, "rule", decide(mode: "quiet")
    rule.destroy!

    @contact.update!(whitelisted: true)
    assert_decision :allow, "whitelist", decide(mode: "quiet")
  end

  test "open mode lets through only the callers nobody has decided about" do
    assert_decision :allow, "mode", decide(mode: "open")
    assert_decision :allow, "mode", decide(external: family, mode: "open")
    assert_decision :allow, "mode",
                    decide(external: own("screen", source: "addressbook", origin: "caller"), mode: "open")

    %w[contact group addressbook].each do |source|
      screened = source == "addressbook" ? [ :allow, "mode" ] : [ :answer, source ]
      assert_decision(*screened, decide(external: own("screen", source: source), mode: "open"))
      assert_decision :allow, source, decide(external: own("allow", source: source), mode: "open")
      assert_decision :voicemail, source, decide(external: own("voicemail", source: source), mode: "open")
      assert decide(external: own("block", source: source), mode: "open").spam?
    end
    assert_equal "spam_db_global", decide(external: railsdav(spam_global: true), mode: "open").source

    rule = prefix_rule(:allow)
    assert_decision :allow, "rule", decide(mode: "open")
    rule.update!(action: :block)
    assert_equal "rule", decide(mode: "open").source
    rule.destroy!

    @contact.update!(whitelisted: true)
    assert_decision :allow, "whitelist", decide(mode: "open")
    @contact.update!(whitelisted: false, blacklisted: true)
    assert_equal "blacklist", decide(mode: "open").source
  end

  test "global spam DB hit → spam, but local whitelist overrides it" do
    spammy = railsdav(spam_global: true, spam_metadata: { "source" => "feed", "report_count" => 9 })
    d = decide(external: spammy)
    assert d.spam?
    assert_equal "spam_db_global", d.source
    assert_includes d.reason, "Global spam DB"

    @contact.update!(whitelisted: true)
    assert decide(external: spammy).allow?, "operator whitelist must win over the global list"
  end

  test "a contact the address book lets through or sends to voicemail is exempt from the rate limit" do
    reach_rate_limit

    assert decide(external: own("allow")).allow?
    assert decide(external: own("voicemail")).voicemail?
    assert decide(external: own("allow", source: "contact", origin: "caller")).allow?
    [ own("screen"), own("allow", origin: "caller"), family("allow") ].each do |external|
      assert_equal "rate_limit", decide(external: external).source
    end
    assert_equal "rate_limit", decide(mode: "open").source
  end

  test "a stale local whitelist does not exempt a contact the address book screens" do
    reach_rate_limit
    @contact.update!(whitelisted: true)

    assert_equal "rate_limit", decide(external: own("screen")).source
  end

  test "a blocked caller causes no push however often they call, and past the limit is never engaged" do
    @contact.update!(blacklisted: true)
    blocks = { "railsdav" => own("block", source: "contact"), "blacklist" => @miss }
    blocks.each do |source, external|
      assert_equal [ source, false, false ], decide(external: external).to_h.values_at(:source, :notify, :force_silent)
    end

    reach_rate_limit
    blocks.each do |source, external|
      assert_equal [ source, false, true ], decide(external: external).to_h.values_at(:source, :notify, :force_silent)
    end
  end

  test "rate limit → force-silent spam; whitelisted caller is exempt" do
    reach_rate_limit
    d = decide
    assert d.spam?
    assert_equal "rate_limit", d.source
    assert d.force_silent

    @contact.update!(whitelisted: true)
    assert decide.allow?
  end

  test "rate-limit boundary is exact: limit prior calls reject, limit-1 do not" do
    (@tenant.max_calls_per_caller_per_day - 1).times do |i|
      @tenant.calls.create!(call_sid: "rl-b-#{i}", from_number: @contact.phone, contact: @contact, status: :screening)
    end
    assert decide.answer?, "limit-1 prior calls → the in-flight call is allowed"

    @tenant.calls.create!(call_sid: "rl-b-last", from_number: @contact.phone, contact: @contact, status: :screening)
    d = decide
    assert d.spam?, "limit prior calls → the in-flight call is rejected"
    assert_equal "rate_limit", d.source
  end

  test "a number without a contact is limited by its own calls, not by other callers' or other tenants'" do
    @tenant.update!(max_calls_per_caller_per_day: 2)
    unknown = @tenant.contacts.build(phone: "+393331110001")
    decide_unknown = -> { CallPolicy.decide(contact: unknown, tenant: @tenant, external: @miss, from: unknown.phone) }

    2.times do |i|
      @tenant.calls.create!(call_sid: "rl-n-#{i}", from_number: "+393331110002", status: :spam)
      tenants(:other).calls.create!(call_sid: "rl-t-#{i}", from_number: unknown.phone, status: :spam)
      @tenant.calls.create!(call_sid: "rl-o-#{i}", from_number: unknown.phone, status: :spam, created_at: 16.minutes.ago)
    end
    assert decide_unknown.call.answer?

    2.times { |i| @tenant.calls.create!(call_sid: "rl-u-#{i}", from_number: unknown.phone, status: :spam) }
    assert_equal "rate_limit", decide_unknown.call.source
  end

  test "withheld callers share one allowance" do
    @tenant.update!(max_calls_per_caller_per_day: 2)
    withheld = @tenant.contacts.create!(phone: "anonymous")
    2.times { |i| @tenant.calls.create!(call_sid: "rl-a-#{i}", from_number: "anonymous", contact: withheld, status: :unknown) }

    d = CallPolicy.decide(contact: withheld, tenant: @tenant, external: @miss, from: "anonymous")
    assert_equal "rate_limit", d.source
  end

  test "tenant block rule → force-silent spam carrying the matched rule" do
    rule = prefix_rule(:block)
    d = decide
    assert d.spam?
    assert_equal "rule", d.source
    assert d.force_silent
    assert_equal rule, d.rule
  end

  test "tenant allow rule → allow carrying the matched rule, unless the number is a known spammer" do
    rule = prefix_rule(:allow)
    d = decide
    assert_decision :allow, "rule", d
    assert_equal rule, d.rule

    assert_equal "spam_db_global", decide(external: railsdav(spam_global: true)).source
  end
end
