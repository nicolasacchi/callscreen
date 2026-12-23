require "test_helper"

class TenantTest < ActiveSupport::TestCase
  setup do
    @default = tenants(:default)
    @other   = tenants(:other)
  end

  # The locale fallback hides a missing Italian text behind the English one.
  test "every validation message exists in Italian" do
    %w[errors.messages activerecord.errors].each do |scope|
      keys = leaf_keys(I18n.t(scope, locale: :en), scope)
      assert_operator keys.size, :>, 10
      missing = keys.reject { |key| I18n.exists?(key, :it, fallback: false) }
      assert_empty missing
    end
  end

  test "default scope finds the default tenant" do
    assert_equal @default, Tenant.default
  end

  test "default tenant is unique (DB-level partial unique index)" do
    duplicate = Tenant.new(
      email: "extra@example.test",
      password: "test-password-1234",
      password_confirmation: "test-password-1234",
      slug: "extra",
      mobile_number: "+393881234567",
      default_tenant: true
    )
    assert_not duplicate.valid?
    assert duplicate.errors[:default_tenant].any?
  end

  test "slug must be present and well-formed" do
    t = Tenant.new(slug: nil)
    assert_not t.valid?
    assert t.errors[:slug].any?

    t.slug = "BAD spaces"
    assert_not t.valid?
    assert t.errors[:slug].any?

    t.slug = "ok-slug.123"
    t.email = "x@example.test"
    t.password = "test-password-1234"
    t.password_confirmation = "test-password-1234"
    assert t.valid?, t.errors.full_messages.inspect
  end

  test "mobile_number must be E.164 if present, unique" do
    t = Tenant.new(
      email: "m1@example.test",
      password: "test-password-1234",
      password_confirmation: "test-password-1234",
      slug: "m1",
      mobile_number: "not-a-number"
    )
    assert_not t.valid?
    assert t.errors[:mobile_number].any?

    t.mobile_number = @default.mobile_number
    assert_not t.valid?, "mobile_number must be unique across tenants"
    assert t.errors[:mobile_number].any?

    t.mobile_number = "+393889876543"
    assert t.valid?, t.errors.full_messages.inspect
  end

  test "dedicated_number must be E.164 and unique-when-present" do
    t = Tenant.new(
      email: "d1@example.test",
      password: "test-password-1234",
      password_confirmation: "test-password-1234",
      slug: "d1",
      dedicated_number: "no"
    )
    assert_not t.valid?

    t.dedicated_number = nil
    assert t.valid?, "nil dedicated_number is allowed"

    @other.update!(dedicated_number: "+390999000111")
    t.dedicated_number = "+390999000111"
    assert_not t.valid?, "dedicated_number must be unique-when-present"
  end

  test "default_forward_back_to_mobile fills forward_back_number from mobile_number" do
    t = Tenant.create!(
      email: "fb@example.test",
      password: "test-password-1234",
      password_confirmation: "test-password-1234",
      slug: "fb",
      mobile_number: "+393881111111"
    )
    assert_equal "+393881111111", t.forward_back_number
  end

  test "spam_sensitivity must be 0..1" do
    t = @default
    t.spam_sensitivity = 2.0
    assert_not t.valid?
    t.spam_sensitivity = 0.5
    assert t.valid?
  end

  test "max_calls_per_caller_per_day must be 1..1000" do
    t = @default
    t.max_calls_per_caller_per_day = 0
    assert_not t.valid?
    t.max_calls_per_caller_per_day = 50
    assert t.valid?
  end

  test "screening_speech_timeout accepts integer or 'auto'" do
    t = @default
    t.screening_speech_timeout = "auto"
    assert t.valid?
    t.screening_speech_timeout = "5"
    assert t.valid?
    t.screening_speech_timeout = "garbage"
    assert_not t.valid?
  end

  test "greeting_voice must be in allowed set" do
    t = @default
    t.greeting_voice = "robot"
    assert_not t.valid?
    t.greeting_voice = "im_nicola"
    assert t.valid?
  end

  test "railsdav_username regex matches" do
    t = @default
    t.railsdav_username = "BAD spaces"
    assert_not t.valid?
    t.railsdav_username = "valid.user-1"
    assert t.valid?
  end

  test "super_admin? mirrors admin column" do
    assert_predicate @default, :super_admin?
    assert_not_predicate @other, :super_admin?
  end

  test "display_name falls back through name → slug → email" do
    @other.update!(name: nil)
    assert_equal "other", @other.display_name
    # slug is normally validated as present; update_columns bypasses validation
    # solely to verify the display_name fallback chain.
    @other.update_columns(slug: "")
    assert_equal "other-tenant@example.test", @other.display_name
  end

  test "tenant cannot be destroyed while it owns calls (restrict_with_error)" do
    @default.calls.first  # ensure fixture exists
    @default.destroy
    assert @default.errors[:base].any?, "expected destroy to be blocked"
  end

  test "voice_clone_active requires consent and sample" do
    t = @default
    t.update_columns(voice_sample_path: nil, voice_clone_consent_at: nil, voice_clone_active: false)

    t.voice_clone_active = true
    refute t.valid?
    assert t.errors.of_kind?(:voice_clone_active, :consent_required)
    assert t.errors.of_kind?(:voice_clone_active, :sample_required)

    t.voice_clone_consent_at = Time.current
    refute t.valid?
    refute t.errors.of_kind?(:voice_clone_active, :consent_required)
    assert t.errors.of_kind?(:voice_clone_active, :sample_required)

    t.voice_sample_path = "tenant_1.wav"
    assert t.valid?, t.errors.full_messages.inspect
  end

  test "cloned_voice_dir uses _t<id> prefix that can't collide with Kokoro voice ids" do
    assert_equal "_t#{@default.id}", @default.cloned_voice_dir
    refute @default.cloned_voice_dir.match?(/\A[a-z]{2}_[a-z]/), "_t prefix avoids Kokoro voice patterns"
  end

  test "voice_clone_ready? requires both active and rendered_at" do
    t = @default
    t.update_columns(voice_sample_path: "tenant_1.wav",
                     voice_clone_consent_at: Time.current,
                     voice_clone_active: true,
                     voice_clone_rendered_at: nil)
    refute t.voice_clone_ready?
    t.update!(voice_clone_rendered_at: Time.current)
    assert t.voice_clone_ready?
  end

  test "voice_rotation_voices accepts known voices and, once consent was given, the tenant's own clone dir" do
    @default.voice_clone_consent_at = Time.current
    @default.voice_rotation_voices = "if_sara,im_nicola,#{@default.cloned_voice_dir}"
    assert @default.valid?, @default.errors.full_messages.to_sentence
  end

  test "voice_rotation_voices rejects the tenant's own clone while consent is missing" do
    @default.voice_clone_consent_at = nil
    @default.voice_rotation_voices = "if_sara,#{@default.cloned_voice_dir}"
    refute @default.valid?
    assert_includes @default.errors[:voice_rotation_voices].to_sentence, @default.cloned_voice_dir
  end

  test "a tenant whose stored forward-back number is outside the allowed prefixes can still be saved" do
    @default.update_columns(forward_back_number: "+18095550100")
    assert @default.reload.update(name: "Renamed"), @default.errors.full_messages.to_sentence
  end

  test "greeting text is capped like the global setting" do
    @default.greeting_text = "a" * 501
    refute @default.valid?
    assert @default.errors[:greeting_text].any?

    @default.greeting_text = "a" * 500
    assert @default.valid?, @default.errors.full_messages.to_sentence
  end

  test "voice_rotation_voices rejects an unknown voice (path-traversal guard)" do
    @default.voice_rotation_voices = "im_nicola,../../etc/cron.d/x"
    refute @default.valid?
    assert_includes @default.errors[:voice_rotation_voices].to_sentence, "../../etc/cron.d/x"
  end

  test "voice_rotation_voices rejects another tenant's clone dir" do
    @default.voice_rotation_voices = "im_nicola,_t#{@other.id}"
    refute @default.valid?
    assert_includes @default.errors[:voice_rotation_voices].to_sentence, "_t#{@other.id}"
  end

  test "voice_rotation_voices may be blank" do
    @default.voice_rotation_voices = ""
    assert @default.valid?, @default.errors.full_messages.to_sentence
  end

  test "auto_blacklist_threshold rejects 0 but allows nil (nil is the off switch)" do
    @default.auto_blacklist_threshold = 0
    refute @default.valid?, "0 must be rejected (use nil to disable)"
    @default.auto_blacklist_threshold = nil
    assert @default.valid?, @default.errors.full_messages.to_sentence
  end

  # === SEC-1: deactivated tenants cannot authenticate ===

  test "active_for_authentication? is false when the tenant is deactivated" do
    @other.update_columns(active: false)
    refute @other.active_for_authentication?
    assert_equal :inactive, @other.inactive_message
  end

  test "active_for_authentication? is true for an active tenant" do
    assert @default.active?
    assert @default.active_for_authentication?
  end

  # === SEC-2: ntfy_url SSRF validation ===

  test "a number typed without the country code is stored as E.164, so calls route" do
    @other.update!(mobile_number: "333 987 6543")
    assert_equal "+393339876543", @other.reload.mobile_number
  end

  test "a new number that is not E.164 is refused" do
    @other.dedicated_number = "0299887766554433"
    refute @other.valid?
    assert @other.errors[:dedicated_number].any?
  end

  test "a foreign number typed without its + is refused, not turned into an Italian one" do
    %w[33612345678 34612345678 32470123456 36201234567 38640123456].each do |foreign|
      @other.reload.forward_back_number = foreign
      refute @other.valid?, foreign
      assert_equal foreign, @other.forward_back_number
      assert @other.errors[:forward_back_number].any?
    end
  end

  test "Italian numbers are recognised with 39, 0039 or +39 in front" do
    [ "393339876543", "0039 333 9876543", "+39 333-9876543" ].each do |typed|
      @other.reload.update!(forward_back_number: typed)
      assert_equal "+393339876543", @other.forward_back_number
    end
  end

  test "an empty FORWARD_NUMBER_PREFIXES means the default, not nothing" do
    ENV["FORWARD_NUMBER_PREFIXES"] = ""
    @other.forward_back_number = "+393331230000"
    assert @other.valid?, @other.errors.full_messages.to_sentence
    @other.forward_back_number = "+41791234567"
    refute @other.valid?
  ensure
    ENV.delete("FORWARD_NUMBER_PREFIXES")
  end

  test "a row saved under older rules does not block an unrelated field" do
    resolving_to("172.18.0.5") do
      @other.update_columns(ntfy_url: "http://push/callscreen", voice_rotation_voices: @other.cloned_voice_dir,
                            forward_back_number: "0041791234567")
      assert @other.reload.update(name: "Renamed"), @other.errors.full_messages.to_sentence
      assert_equal "0041791234567", @other.reload.forward_back_number

      refute @other.update(ntfy_url: "http://push/other")
      refute @other.reload.update(voice_rotation_voices: "if_sara,#{@other.cloned_voice_dir}")
    end
  end

  test "only the operator's push hosts may be on a private address" do
    env = ENV.to_h.slice("NTFY_URL", "NTFY_TRUSTED_HOSTS")
    ENV["NTFY_URL"] = "http://ntfy:8080/operator"
    ENV["NTFY_TRUSTED_HOSTS"] = "push.lan, Alerts.lan"
    resolving_to("172.18.0.5") do
      %w[http://ntfy/mine http://NTFY:8080/mine http://push.lan/x http://alerts.lan/x].each do |url|
        @other.ntfy_url = url
        assert @other.valid?, "#{url}: #{@other.errors.full_messages.to_sentence}"
      end
      %w[http://other/x http://ntfy.evil.test/x http://ntfy@other/x http://172.18.0.5/x].each do |url|
        @other.ntfy_url = url
        refute @other.valid?, url
      end
    end
  ensure
    %w[NTFY_URL NTFY_TRUSTED_HOSTS].each { |key| ENV[key] = env[key] }
  end

  test "ntfy_url allows blank and the 'disabled' sentinel" do
    @default.ntfy_url = ""
    assert @default.valid?, @default.errors.full_messages.to_sentence
    @default.ntfy_url = "disabled"
    assert @default.valid?, @default.errors.full_messages.to_sentence
  end

  test "ntfy_url allows a public https URL and a bare public hostname" do
    @default.ntfy_url = "https://ntfy.sh/my-topic"
    assert @default.valid?, @default.errors.full_messages.to_sentence
    @default.ntfy_url = "https://ntfy.example.com/topic"
    assert @default.valid?, @default.errors.full_messages.to_sentence
  end

  test "ntfy_url rejects loopback, private, link-local, and metadata IP literals" do
    %w[
      http://127.0.0.1/x
      http://169.254.169.254/latest/meta-data/
      https://10.0.0.5/topic
      http://192.168.1.10/topic
      https://[::1]/topic
    ].each do |bad|
      @default.ntfy_url = bad
      refute @default.valid?, "#{bad} must be rejected"
      assert @default.errors[:ntfy_url].any?, "#{bad} should add an ntfy_url error"
    end
  end

  test "ntfy_url rejects hosts that only look public: numeric forms, this-host, carrier NAT" do
    %w[
      http://2130706433/x
      http://127.1/x
      http://0.0.0.0/x
      http://100.64.0.1/x
      http://[::ffff:127.0.0.1]/x
      http://[::]/x
    ].each do |bad|
      @default.ntfy_url = bad
      refute @default.valid?, "#{bad} must be rejected"
      assert @default.errors[:ntfy_url].any?, "#{bad} should add an ntfy_url error"
    end
  end

  test "ntfy_url rejects a name that resolves to an internal address" do
    original = SsrfGuard.resolver
    SsrfGuard.resolver = ->(_host) { [ "203.0.113.10", "10.0.0.7" ] }
    @default.ntfy_url = "https://rebind.example.com/topic"
    refute @default.valid?
    assert @default.errors[:ntfy_url].any?
  ensure
    SsrfGuard.resolver = original
  end

  test "ntfy_url rejects a non-http(s) scheme" do
    @default.ntfy_url = "ftp://example.com/x"
    refute @default.valid?
    assert @default.errors[:ntfy_url].any?
  end

  test "ntfy_url surrounding whitespace is stripped on save (else every POST raises)" do
    @default.update!(ntfy_url: "  https://ntfy.sh/topic\n")
    assert_equal "https://ntfy.sh/topic", @default.reload.ntfy_url
  end

  test "a bare-hostname ntfy_url gets https:// prepended and stored normalized" do
    @default.update!(ntfy_url: "ntfy.example.com/topic")
    assert_equal "https://ntfy.example.com/topic", @default.reload.ntfy_url
  end

  test "a mode chosen by hand lasts until its end, or until changed when it has none" do
    now = Time.utc(2030, 1, 9, 12)
    @other.set_call_mode!("open", now + 1.hour)
    assert_equal "open", @other.current_call_mode(at: now)
    assert_equal now + 1.hour, @other.current_call_mode_ends_at(at: now)
    assert_equal "normal", @other.current_call_mode(at: now + 1.hour)

    @other.set_call_mode!("quiet", nil)
    assert_equal "quiet", @other.current_call_mode(at: now + 1.year)
    assert_nil @other.current_call_mode_ends_at(at: now)
  end

  test "an expired mode gives way to the quiet hours, a running one does not" do
    rome = Time.find_zone!("Europe/Rome")
    @other.assign_attributes(quiet_from_hour: 22, quiet_to_hour: 7,
                             call_mode: "open", call_mode_until: rome.local(2030, 1, 9, 23, 0))
    assert_equal "open", @other.current_call_mode(at: rome.local(2030, 1, 9, 22, 30))
    assert_equal "quiet", @other.current_call_mode(at: rome.local(2030, 1, 9, 23, 0))
    assert_equal rome.local(2030, 1, 10, 7, 0), @other.current_call_mode_ends_at(at: rome.local(2030, 1, 9, 23, 0))
  end

  test "an unknown call mode is refused" do
    assert_raises(ArgumentError) { @other.set_call_mode!("loud", nil) }
    assert_equal "normal", @other.reload.call_mode
  end

  test "quiet hours include their first hour and not their last, also across midnight" do
    rome = Time.find_zone!("Europe/Rome")
    {
      [ 22, 7 ]  => { [ 21, 59 ] => "normal", [ 22, 0 ] => "quiet", [ 0, 0 ] => "quiet", [ 6, 59 ] => "quiet", [ 7, 0 ] => "normal" },
      [ 13, 15 ] => { [ 12, 59 ] => "normal", [ 13, 0 ] => "quiet", [ 14, 59 ] => "quiet", [ 15, 0 ] => "normal" },
      [ 22, 0 ]  => { [ 23, 59 ] => "quiet", [ 0, 0 ] => "normal" },
      [ 8, 8 ]   => { [ 8, 0 ] => "normal", [ 20, 0 ] => "normal" },
      [ nil, nil ] => { [ 3, 0 ] => "normal" }
    }.each do |(from, to), expected|
      @other.assign_attributes(quiet_from_hour: from, quiet_to_hour: to)
      expected.each do |(hour, minute), mode|
        assert_equal mode, @other.current_call_mode(at: rome.local(2030, 1, 9, hour, minute)), "#{from}-#{to} at #{hour}:#{minute}"
      end
    end
  end

  test "quiet hours keep to the clock on the nights it changes" do
    rome = Time.find_zone!("Europe/Rome")
    @other.assign_attributes(quiet_from_hour: 22, quiet_to_hour: 7)
    # 02:00 becomes 03:00 on 28 March 2027, 03:00 becomes 02:00 on 31 October.
    { rome.local(2027, 3, 27, 23, 0) => Time.utc(2027, 3, 28, 5), rome.local(2027, 10, 30, 23, 0) => Time.utc(2027, 10, 31, 6) }
      .each do |evening, morning|
      assert_equal morning, @other.current_call_mode_ends_at(at: evening)
      assert_equal "quiet", @other.current_call_mode(at: morning - 1.minute)
      assert_equal "normal", @other.current_call_mode(at: morning)
    end

    # The starting hour does not exist that night.
    @other.quiet_from_hour = 2
    assert_equal "normal", @other.current_call_mode(at: Time.utc(2027, 3, 28, 0, 59))
    assert_equal "quiet", @other.current_call_mode(at: Time.utc(2027, 3, 28, 1, 0))
  end

  test "quiet hours follow the tenant's own time zone" do
    @other.assign_attributes(quiet_from_hour: 22, quiet_to_hour: 7, time_zone: "America/New_York")
    assert_equal "normal", @other.current_call_mode(at: Time.utc(2030, 1, 9, 22, 0)) # 17:00 there
    assert_equal "quiet", @other.current_call_mode(at: Time.utc(2030, 1, 10, 4, 0))  # 23:00 there
  end

  test "quiet hours are 0 to 23, both or none" do
    [ [ 22, nil ], [ nil, 7 ], [ 24, 7 ], [ 22, -1 ], [ "ten", 7 ], [ 22.5, 7 ] ].each do |from, to|
      @other.assign_attributes(quiet_from_hour: from, quiet_to_hour: to)
      refute @other.valid?, [ from, to ].inspect
    end
    [ [ "", "" ], [ "0", "23" ] ].each do |from, to|
      @other.assign_attributes(quiet_from_hour: from, quiet_to_hour: to)
      assert @other.valid?, @other.errors.full_messages.to_sentence
    end
  end

  test "calls can be forwarded to a SIP address, whatever the allowed prefixes" do
    {
      "sip:name@sip.example.com" => "sip:name@sip.example.com",
      "sip:mario@sip.telnyx.com" => "sip:mario@sip.telnyx.com",
      "sip:user3331234567@example.com" => "sip:user3331234567@example.com",
      "sip:1001@pbx.example.com" => "sip:1001@pbx.example.com",
      "sips:name.surname-1@example.com:5061" => "sips:name.surname-1@example.com:5061",
      " Sip:Name@example.com\n" => "sip:Name@example.com"
    }.each do |typed, stored|
      @other.reload.update!(forward_back_number: typed)
      assert_equal stored, @other.reload.forward_back_number
    end
  end

  test "a phone number cannot be hidden in a SIP address" do
    %w[
      sip:+15550100@sip.telnyx.com sip:0039333123456@example.com sip:390612345678@example.com
      sips:+1-555-0100@example.com:5061 SIP:+39.333.123_4567@example.com sip:12345@example.com sip:+-1.2.3.4.5-@example.com
    ].each do |typed|
      @other.reload.forward_back_number = typed
      refute @other.valid?, typed
      assert_equal [ :sip_user_is_number ], @other.errors.details[:forward_back_number].pluck(:error), typed
    end
  end

  test "a malformed SIP address is refused with one clear message" do
    [
      "sip:", "sip:name", "sip:@example.com", "sip:name@", "sip:name@localhost", "sip:na me@example.com",
      "sip:name:secret@example.com", "sip:name@example..com", "sip:name@example.com:port", "sip:name@example.com;transport=tcp",
      "sip:name@example.com\nsip:other@example.com", "name@example.com", "https://example.com",
      "sip:%2B15550100@example.com", "sip:%31%32%33%34%35@example.com", "sip:na%6De@example.com"
    ].each do |typed|
      @other.reload.forward_back_number = typed
      refute @other.valid?, typed.inspect
      assert @other.errors.of_kind?(:forward_back_number, :invalid), typed.inspect
    end

    @other.reload.forward_back_number = "sip:name"
    @other.valid?
    assert_equal 1, @other.errors[:forward_back_number].size
  end

  test "a SIP address is not a mobile number" do
    @other.mobile_number = "sip:3331234567@example.com"
    refute @other.valid?
    assert_equal "sip:3331234567@example.com", @other.mobile_number
  end

  # === DM-2: blank phone numbers nilify; partial unique index allows many blanks ===

  test "blank mobile_number is nilified and multiple tenants may leave it blank" do
    @default.update!(mobile_number: "")
    @other.update!(mobile_number: "")
    assert_nil @default.reload.mobile_number
    assert_nil @other.reload.mobile_number
  end

  test "a duplicate non-nil mobile_number is still rejected" do
    @default.update!(mobile_number: "+393331114444")
    @other.mobile_number = "+393331114444"
    refute @other.valid?
    assert @other.errors[:mobile_number].any?
  end

  private

  def resolving_to(address)
    original = SsrfGuard.resolver
    SsrfGuard.resolver = ->(_host) { [ address ] }
    yield
  ensure
    SsrfGuard.resolver = original
  end

  def leaf_keys(tree, path)
    return [ path ] unless tree.is_a?(Hash)
    tree.flat_map { |key, subtree| leaf_keys(subtree, "#{path}.#{key}") }
  end
end
