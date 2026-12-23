require "test_helper"

# db:seed runs at every container start, before the server: an exception here
# means no call is answered.
class SeedsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @operator = tenants(:default)
    @email = ENV["ADMIN_EMAIL"]
    ENV["ADMIN_EMAIL"] = @operator.email
    @resolver = SsrfGuard.resolver
    SsrfGuard.resolver = ->(_host) { [ "172.18.0.5" ] }
  end

  teardown do
    ENV["ADMIN_EMAIL"] = @email
    SsrfGuard.resolver = @resolver
  end

  OUTDATED = {
    "an ntfy url on a private network" => ->(_t) { { ntfy_url: "http://push/callscreen" } },
    "a clone in the rotation without consent" => ->(t) { { voice_rotation_voices: t.cloned_voice_dir } },
    "a foreign forward number in the 00 form" => ->(_t) { { forward_back_number: "0041791234567" } }
  }.freeze

  OUTDATED.each do |name, attributes|
    test "an operator with #{name} does not stop the boot" do
      values = attributes.call(@operator)
      @operator.update_columns(values)
      load_seed
      assert_equal values.stringify_keys, @operator.reload.attributes.slice(*values.keys.map(&:to_s))
    end

    test "an operator with #{name} still gets what the seed changes" do
      @operator.update_columns(active: false, **attributes.call(@operator))
      load_seed
      assert_predicate @operator.reload, :active?
    end
  end

  # Whatever makes a row invalid, saving it is pointless when nothing changes.
  test "an operator that is invalid for any other reason does not stop the boot" do
    @operator.update_columns(time_zone: "Nowhere/Land")
    load_seed
    assert_equal "Nowhere/Land", @operator.reload.time_zone
  end

  private

  def load_seed
    load Rails.root.join("db/seeds.rb").to_s
  end
end
