require "test_helper"

class CurrentCallPolicyTest < ActiveSupport::TestCase
  URL = "http://railsdav.test:3000/api/contact_lookup"
  PHONE = "+393337654321"

  setup do
    @tenant = tenants(:default)
    @prev = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
    ENV["RAILSDAV_API_URL"] = "http://railsdav.test:3000"
    ENV["RAILSDAV_API_TOKEN"] = "tok"
  end

  teardown { ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = @prev }

  test "for a saved contact the address book decides, whatever the local copy says" do
    @tenant.contacts.create!(phone: PHONE, blacklisted: true)
    stub_lookup(own(policy: "allow", policy_source: "addressbook"))
    current = current_policy
    assert_equal %w[allow addressbook], [ current.policy, current.source ]
    assert_equal "Contacts", current.addressbook
    assert_equal %w[allow screen voicemail block inherit], current.choices
  end

  test "a contact railsdav captured by itself counts only once somebody chose for it" do
    @tenant.contacts.create!(phone: PHONE, whitelisted: true)
    stub_lookup(own(origin: "caller", policy: "screen", policy_source: nil))
    assert_equal %w[allow local], [ current_policy.policy, current_policy.source ]

    stub_lookup(own(origin: "caller", policy: "block", policy_source: "contact"))
    assert_equal %w[block contact], [ current_policy.policy, current_policy.source ]

    stub_lookup(own(origin: "caller", policy: "voicemail", policy_source: "group", policy_group: "Lista"))
    assert_equal %w[voicemail group], [ current_policy.policy, current_policy.source ]
  end

  test "a chosen screen on an unreviewed capture counts, the automatic one does not" do
    @tenant.contacts.create!(phone: PHONE, whitelisted: true)
    stub_lookup(own(origin: "caller", policy: "screen", policy_source: "automatic"))
    assert_equal %w[allow local], [ current_policy.policy, current_policy.source ]

    stub_lookup(own(origin: "caller", policy: "screen", policy_source: "contact"))
    assert_equal %w[screen contact], [ current_policy.policy, current_policy.source ]
  end

  test "an unknown number is told apart from an address book that does not answer" do
    stub_lookup(match: false, spam_global: false)
    assert_equal %w[screen default], [ current_policy.policy, current_policy.source ]

    stub_request(:get, URL).with(query: hash_including({})).to_return(status: 503)
    assert_equal %w[screen unreachable_default], [ current_policy.policy, current_policy.source ]
  end

  test "a number on the shared spam list or under a rule shows what will really happen" do
    stub_lookup(match: false, spam_global: true)
    assert_equal %w[block spam_list], [ current_policy.policy, current_policy.source ]

    @tenant.rules.create!(rule_type: :prefix, value: "+39333", action: :block)
    stub_lookup(own(policy: "screen", policy_source: "addressbook"))
    assert_equal %w[block rule], [ current_policy.policy, current_policy.source ]
  end

  test "a relative's contact has nothing to inherit" do
    stub_lookup(match: true, name: "Zia Carla", policy: "screen", via: "family", family_member: "giulia")
    assert_equal "default", current_policy.source
    refute_includes current_policy.choices, "inherit"
  end

  test "without railsdav only the choices that can be kept here are offered" do
    ENV["RAILSDAV_API_URL"] = ""
    assert_equal %w[allow screen block], current_policy.choices
    assert_equal "default", current_policy.source
    assert_not_requested :get, URL
  end

  test "a tenant with no railsdav user is never shown the default user's contact" do
    tenants(:other).update_columns(railsdav_username: nil)
    stub_lookup(own(policy: "allow", policy_source: "contact", spam_global: true))
    current = CurrentCallPolicy.for(tenant: tenants(:other), phone: PHONE)
    assert_nil current.contact_url
    assert_equal %w[block spam_list], [ current.policy, current.source ], "the shared spam list still applies"
  end

  private

  def current_policy = CurrentCallPolicy.for(tenant: @tenant, phone: PHONE)

  def own(**attributes)
    { match: true, name: "Mario Rossi", addressbook: "Contacts", contact_id: 5, via: "own", origin: nil,
      contact_url: "https://dav.example.com/contacts/5" }.merge(attributes)
  end

  def stub_lookup(body)
    stub_request(:get, URL).with(query: hash_including({}))
      .to_return(status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" })
  end
end
