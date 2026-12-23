require "test_helper"

class PushesLocaleTest < ActiveSupport::TestCase
  %w[pushes countries follow_up digest].each do |file|
    test "#{file}: both languages have the same keys and placeholders" do
      italian, english = %w[it en].map do |locale|
        flatten(YAML.load_file(Rails.root.join("config/locales/#{file}.#{locale}.yml")).fetch(locale))
      end

      assert_equal italian.keys.sort, english.keys.sort
      italian.each do |key, text|
        assert_equal placeholders(text), placeholders(english[key]), key
      end
    end
  end

  private

  def flatten(node, prefix = nil)
    return { prefix => node } unless node.is_a?(Hash)
    node.reduce({}) { |all, (key, value)| all.merge(flatten(value, [ prefix, key ].compact.join("/"))) }
  end

  def placeholders(text) = text.scan(/%\{\w+\}/).sort
end
