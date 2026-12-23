require "test_helper"

class ModelConfigLogTest < ActiveSupport::TestCase
  KEYS = %w[TELNYX_PUBLIC_KEY WEBHOOK_TOKEN WEBHOOK_TOKEN_FALLBACK OPENROUTER_API_KEY].freeze

  setup { @env = ENV.to_h.slice(*KEYS) }
  teardown { KEYS.each { |key| ENV[key] = @env[key] } }

  test "one error line each for missing webhook authentication and a missing LLM key" do
    lines = boot_errors("WEBHOOK_TOKEN" => "secret", "OPENROUTER_API_KEY" => "")
    assert_equal 2, lines.size, lines.inspect
    assert_match(/TELNYX_PUBLIC_KEY/, lines.first)
    assert_match(/OPENROUTER_API_KEY/, lines.last)
  end

  test "silent when either kind of webhook authentication and the LLM key are set" do
    assert_empty boot_errors("TELNYX_PUBLIC_KEY" => "key", "OPENROUTER_API_KEY" => "key")
    assert_empty boot_errors("WEBHOOK_TOKEN" => "secret", "WEBHOOK_TOKEN_FALLBACK" => "1", "OPENROUTER_API_KEY" => "key")
  end

  private

  # The app has booted, so the initializer's after_initialize block runs at once.
  def boot_errors(env)
    KEYS.each { |key| ENV[key] = env[key] }
    io = StringIO.new
    logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(io, level: :error)
    Rails.env = "production"
    load Rails.root.join("config/initializers/model_config_log.rb").to_s
    io.string.lines
  ensure
    Rails.env = "test"
    Rails.logger = logger
  end
end
