require "test_helper"

class RailsdavContactsClientTest < ActiveSupport::TestCase
  BASE = "http://railsdav.test:3000"
  TOKEN = "test-railsdav-token"

  setup do
    @prev_url = ENV["RAILSDAV_API_URL"]
    @prev_token = ENV["RAILSDAV_API_TOKEN"]
    ENV["RAILSDAV_API_URL"] = BASE
    ENV["RAILSDAV_API_TOKEN"] = TOKEN
  end

  teardown do
    ENV["RAILSDAV_API_URL"] = @prev_url
    ENV["RAILSDAV_API_TOKEN"] = @prev_token
  end

  test "returns MISS when phone is blank" do
    assert_equal RailsdavContactsClient::MISS, RailsdavContactsClient.lookup(nil)
    assert_equal RailsdavContactsClient::MISS, RailsdavContactsClient.lookup("")
  end

  test "returns MISS when env vars unset" do
    ENV["RAILSDAV_API_URL"] = ""
    assert_equal RailsdavContactsClient::MISS, RailsdavContactsClient.lookup("+393331234567")

    ENV["RAILSDAV_API_URL"] = BASE
    ENV["RAILSDAV_API_TOKEN"] = ""
    assert_equal RailsdavContactsClient::MISS, RailsdavContactsClient.lookup("+393331234567")
  end

  test "returns Result on a 200 match response" do
    stub_request(:get, "#{BASE}/api/contact_lookup")
      .with(query: { phone: "+393331234567" }, headers: { "Authorization" => "Bearer #{TOKEN}" })
      .to_return(
        status: 200,
        body: { match: true, name: "Mario", policy: "allow", addressbook: "Family", contact_id: 7 }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.matched?
    assert_equal "Mario", result.name
    assert_equal "allow", result.policy
    assert_equal "Family", result.addressbook
    assert_equal 7, result.contact_id
  end

  test "match: false with no spam fields → Result(matched?: false, spam_global: false)" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup})
      .to_return(status: 200, body: { match: false }.to_json, headers: { "Content-Type" => "application/json" })

    result = RailsdavContactsClient.lookup("+393331234567")
    refute result.matched?
    refute result.spam_global?
  end

  test "match: false with spam_global: true returns Result with spam_global populated" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200,
      body: {
        match: false,
        spam_global: true,
        spam_metadata: { source: "ntfy_report", report_count: 4, first_reported_at: "2026-04-01T12:00:00Z" }
      }.to_json,
      headers: { "Content-Type" => "application/json" }
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    refute result.matched?, "no contact in address book → matched? stays false"
    assert result.spam_global?, "but spam_global must be true so the TelnyxController gate fires"
    assert_equal "ntfy_report", result.spam_metadata["source"]
    assert_equal 4, result.spam_metadata["report_count"]
  end

  test "returns MISS on 4xx and 5xx" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(status: 401, body: "")
    refute RailsdavContactsClient.lookup("+393331234567").matched?

    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(status: 500, body: "boom")
    refute RailsdavContactsClient.lookup("+393331234567").matched?
  end

  test "returns MISS on connection refused" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_raise(Errno::ECONNREFUSED)
    refute RailsdavContactsClient.lookup("+393331234567").matched?
  end

  test "returns MISS on timeout" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_timeout
    refute RailsdavContactsClient.lookup("+393331234567").matched?
  end

  test "captures last_seen_at and notes from spam_metadata (the WHY + recency flow down)" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200,
      body: { match: false, spam_global: true,
              spam_metadata: { source: "ntfy_report", report_count: 9,
                               last_seen_at: "2026-06-14T00:00:00Z", notes: "AI: telemarketing" } }.to_json,
      headers: { "Content-Type" => "application/json" }
    )
    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.spam_global?
    assert_equal "AI: telemarketing", result.spam_metadata["notes"]
    assert_equal "2026-06-14T00:00:00Z", result.spam_metadata["last_seen_at"]
  end

  test "returns MISS for a non-E.164 phone without calling railsdav" do
    assert_equal RailsdavContactsClient::MISS, RailsdavContactsClient.lookup("anonymous")
    assert_not_requested :get, %r{railsdav\.test:3000/api/contact_lookup}
  end

  test "captures kind and (sanitized, bounded) groups for a matched contact" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Bob", policy: "screen", contact_id: 5,
              kind: "individual", groups: [ "Family", "Doctors\r\nX" ] }.to_json
    )
    r = RailsdavContactsClient.lookup("+393331234567")
    assert_equal "individual", r.kind
    assert_equal [ "Family", "DoctorsX" ], r.groups # control chars stripped
  end

  test "strips control chars and caps name/addressbook length (defense against injection)" do
    payload_name = "Mario\r\n<script>alert(1)</script>" + ("x" * 1000)
    payload_ab = "Family\nReason: PWNED\r\n"
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200,
      body: { match: true, name: payload_name, policy: "screen", addressbook: payload_ab, contact_id: 1 }.to_json,
      headers: { "Content-Type" => "application/json" }
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.matched?
    refute_includes result.name.to_s, "\n"
    refute_includes result.name.to_s, "\r"
    assert_operator result.name.to_s.length, :<=, RailsdavContactsClient::MAX_STRING_LEN
    refute_includes result.addressbook.to_s, "\n"
  end

  test "a family match is flagged via_family? with a single-line member name" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Zia Pina", policy: "screen", addressbook: nil, contact_id: nil,
              groups: [], via: "family", origin: nil, family_member: "anna\r\nX" }.to_json
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.matched?
    assert result.via_family?
    refute result.auto_caller?
    assert_equal "annaX", result.family_member
    assert_nil result.contact_id, "another user's contact id is never exposed for a family match"
  end

  test "a reply with fields of the wrong type degrades instead of raising while a caller waits" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Mario", policy: "screen", contact_id: { "id" => 1 }, spam_global: true,
              spam_metadata: { report_count: [ 3 ], source: "ntfy_report" } }.to_json
    )

    result = RailsdavContactsClient.lookup("+393331234567")

    assert result.matched?
    assert_nil result.contact_id
    assert_nil result.spam_metadata["report_count"]
    assert_equal "ntfy_report", result.spam_metadata["source"]
  end

  test "a connection reset or TLS failure is a miss" do
    [ Errno::ECONNRESET, OpenSSL::SSL::SSLError, EOFError ].each do |error|
      stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_raise(error)
      assert_equal RailsdavContactsClient::MISS, RailsdavContactsClient.lookup("+393331234567"), error.name
    end
  end

  test "an error nobody listed is a miss too, never an unanswered call" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_raise(NoMethodError.new("unexpected"))

    assert_equal RailsdavContactsClient::MISS, RailsdavContactsClient.lookup("+393331234567")
  end

  test "a captured caller who gave no name is not reported under their own number" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "+393331234567", policy: "screen", addressbook: "default",
              contact_id: 9, via: "own", origin: "caller" }.to_json
    )

    result = RailsdavContactsClient.lookup("+393331234567")

    assert result.auto_caller?
    assert_nil result.name
  end

  test "an auto-captured contact is flagged auto_caller?" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Sedicente Mario", policy: "screen", addressbook: "default",
              contact_id: 9, via: "own", origin: "caller" }.to_json
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.auto_caller?
    refute result.via_family?
    assert_equal "own", result.via
    assert_nil result.family_member
  end

  test "unknown via/origin values are dropped, so they can never read as family or auto-captured" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Mario", policy: "screen", contact_id: 1, via: "bogus", origin: 7 }.to_json
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.matched?
    assert_nil result.via
    assert_nil result.origin
    refute result.via_family?
    refute result.auto_caller?
  end

  test "an older railsdav that omits via/origin/family_member yields an ordinary match" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Mario", policy: "allow", addressbook: "Family", contact_id: 7,
              kind: "individual", groups: [ "Amici" ] }.to_json
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert_equal(
      RailsdavContactsClient::Result.new(
        matched?: true, name: "Mario", policy: "allow", addressbook: "Family", contact_id: 7,
        kind: "individual", groups: [ "Amici" ], spam_global: false, spam_metadata: {},
        policy_source: "addressbook"
      ),
      result
    )
    refute result.via_family?
    refute result.auto_caller?
    assert result.own?
    assert result.saved?
  end

  test "reports where the policy comes from and links the contact page" do
    result = lookup_with(policy: "voicemail", via: "own", policy_source: "group", policy_group: "Lavoro\r\nX",
                         contact_url: "https://contacts.example.com/contacts/7")

    assert_equal "voicemail", result.policy
    assert_equal "group", result.policy_source
    assert_equal "LavoroX", result.policy_group
    assert_equal "https://contacts.example.com/contacts/7", result.contact_url
  end

  test "an unknown policy_source counts as the address book's" do
    assert_equal "addressbook", lookup_with(policy: "screen", policy_source: "automatic").policy_source
    assert_equal "addressbook", lookup_with(policy: "allow", policy_source: [ "contact" ]).policy_source
  end

  test "a policy_group is capped like every other string" do
    result = lookup_with(policy_source: "group", policy_group: "x" * 1000)

    assert_equal RailsdavContactsClient::MAX_STRING_LEN, result.policy_group.length
  end

  test "a contact_url that is not a plain http(s) address of at most 500 characters is dropped" do
    longest = "https://contacts.example.com/".ljust(500, "a")
    assert_equal longest, lookup_with(contact_url: longest).contact_url

    [ "#{longest}a", "javascript:alert(1)", "ftp://contacts.example.com/7", "/contacts/7", "https://",
      "https://contacts.example.com/7\r\nX-Evil: 1", "https://exa mple.com/", "", 7, { "a" => 1 }, nil ].each do |bad|
      result = lookup_with(contact_url: bad)
      assert result.matched?, bad.inspect
      assert_nil result.contact_url, bad.inspect
    end
  end

  test "own? and saved? tell the operator's entries from family matches and captured callers" do
    saved = lookup_with(via: "own", origin: nil)
    assert saved.own?
    assert saved.saved?

    captured = lookup_with(via: "own", origin: "caller")
    assert captured.own?
    refute captured.saved?

    family = lookup_with(via: "family", policy_source: nil)
    refute family.own?
    refute family.saved?
    assert_nil family.policy_source

    refute RailsdavContactsClient::MISS.own?
    refute RailsdavContactsClient::MISS.saved?
  end

  test "coerces invalid policy values to nil" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200,
      body: { match: true, name: "Mario", policy: "evil", addressbook: "Family", contact_id: 1 }.to_json,
      headers: { "Content-Type" => "application/json" }
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.matched?
    assert_nil result.policy
  end

  test "tolerates trailing slash on RAILSDAV_API_URL" do
    ENV["RAILSDAV_API_URL"] = "#{BASE}/"
    stub_request(:get, "#{BASE}/api/contact_lookup")
      .with(query: { phone: "+393331234567" })
      .to_return(
        status: 200,
        body: { match: true, name: "Mario", policy: "allow", addressbook: "Family", contact_id: 1 }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.matched?
    assert_equal "allow", result.policy
  end

  test "legacy response without spam fields defaults spam_global to false" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200,
      body: { match: true, name: "Mario", policy: "screen", addressbook: "Family", contact_id: 1 }.to_json,
      headers: { "Content-Type" => "application/json" }
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.matched?
    refute result.spam_global?
    assert_equal({}, result.spam_metadata)
  end

  test "parses spam_global and spam_metadata when present" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200,
      body: {
        match: true, name: "Mario", policy: "screen", addressbook: "Public",
        spam_global: true,
        spam_metadata: { first_reported_at: "2026-04-01T12:00:00Z", source: "feed:tellows", report_count: 7 }
      }.to_json,
      headers: { "Content-Type" => "application/json" }
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.spam_global?
    assert_equal "2026-04-01T12:00:00Z", result.spam_metadata["first_reported_at"]
    assert_equal "feed:tellows", result.spam_metadata["source"]
    assert_equal 7, result.spam_metadata["report_count"]
  end

  test "drops unknown spam_metadata keys (defense in depth)" do
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200,
      body: {
        match: true, name: "Mario", policy: "screen", addressbook: "Public",
        spam_global: true,
        spam_metadata: { source: "ntfy_report", report_count: 1, secret_token: "leak", admin: true }
      }.to_json,
      headers: { "Content-Type" => "application/json" }
    )

    result = RailsdavContactsClient.lookup("+393331234567")
    assert result.spam_global?
    refute result.spam_metadata.key?("secret_token")
    refute result.spam_metadata.key?("admin")
  end

  test "coerces malformed spam_metadata (string, array) to empty hash" do
    [ "weird-string", [ "a", "b" ] ].each do |bad_payload|
      stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
        status: 200,
        body: {
          match: true, name: "Mario", policy: "screen", addressbook: "Public",
          spam_global: true,
          spam_metadata: bad_payload
        }.to_json,
        headers: { "Content-Type" => "application/json" }
      )

      result = RailsdavContactsClient.lookup("+393331234567")
      assert result.spam_global?
      assert_equal({}, result.spam_metadata)
    end
  end

  test "lookup_for gives a tenant without its own address book only the global spam verdict" do
    other = tenants(:other)
    other.update_columns(railsdav_username: nil)
    stub_match(spam_global: true, spam_metadata: { source: "feed", report_count: 9 })

    result = RailsdavContactsClient.lookup_for(other, "+393331234567")

    assert_not result.matched?
    assert_not result.saved?
    assert_equal [ nil, nil, nil, nil ], [ result.name, result.policy, result.contact_id, result.addressbook ]
    assert result.spam_global?
    assert_equal 9, result.spam_metadata["report_count"]
  end

  test "lookup_for keeps the match for a linked tenant, and for the default one even when not linked" do
    tenants(:default).update_columns(railsdav_username: nil)
    stub_match

    [ tenants(:other), tenants(:default) ].each do |tenant|
      result = RailsdavContactsClient.lookup_for(tenant, "+393331234567")
      assert result.saved?, tenant.slug
      assert_equal "Mario", result.name
    end
  end

  private

  def lookup_with(**fields)
    stub_match(**fields)
    RailsdavContactsClient.lookup("+393331234567")
  end

  def stub_match(**fields)
    stub_request(:get, %r{railsdav\.test:3000/api/contact_lookup}).to_return(
      status: 200, headers: { "Content-Type" => "application/json" },
      body: { match: true, name: "Mario", policy: "screen", contact_id: 7 }.merge(fields).to_json
    )
  end
end
