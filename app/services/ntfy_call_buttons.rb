# The buttons under a push about a call. ntfy shows at most three.
class NtfyCallButtons
  MAX = 3
  # Who refused the call, when it was a list or a rule of numbers: they would
  # refuse the next one too, unless the number is let through.
  NUMBER_LIST_SOURCES = %w[spam_db_global rule].freeze

  # After the call, by how it went.
  def self.for(call) = new(call).after_call

  # While the phone rings the only useful tap is refusing a stranger.
  def self.while_ringing(call) = new(call).while_ringing

  def initialize(call)
    @call = call
    @text = CallPushText.new(call)
  end

  def after_call
    return [] if @call.from_number.blank?
    # Rejected only for calling too often: nobody said it was spam.
    return spam_buttons if @call.spam? && !@text.only_too_frequent?
    buttons = caller_buttons
    # The list to call back has it too, so it gives way to all the others.
    buttons << post(:handled, "handled", "handled") if buttons.size < MAX && @call.to_follow_up?
    buttons
  end

  def while_ringing
    return [] if @text.known_caller? || !@call.listable_number?
    [ policy("block") ]
  end

  private

  def caller_buttons
    # All withheld callers share one contact: there is nobody to call back, and
    # letting one through would let them all through.
    return [ mark_spam ] unless @call.listable_number?
    @text.known_caller? ? known_caller_buttons : [ call_back, policy("allow"), mark_spam ]
  end

  def spam_buttons
    buttons = [ post(:not_spam, "not_spam", "not_spam") ]
    return buttons unless @call.listable_number?
    # Nobody means to put a person they know on everybody's list.
    buttons << post(:report, "report_spam_globally", "report_spam_globally") unless @text.known_caller?
    if NUMBER_LIST_SOURCES.include?(@call.ai_classification_source)
      buttons << policy("allow")
    elsif !@call.contact&.blacklisted?
      buttons << policy("block")
    end
    buttons
  end

  def known_caller_buttons
    whatsapp = view(:whatsapp, "https://wa.me/#{PhoneNumberNormalizer.e164(@call.from_number).delete_prefix("+")}")
    [ call_back, whatsapp, @text.screened? ? policy("allow", label: :always_allow) : policy("screen") ]
  end

  def call_back = view(:call_back, "tel:#{PhoneNumberNormalizer.e164(@call.from_number)}")
  def mark_spam = post(:spam, "spam", "mark_spam")
  def policy(value, label: value) = post(label, "policy/#{value}", "policy_#{value}")

  def view(label, url)
    { action: "view", label: label(label), url: url }
  end

  def post(label, path, token_action)
    token = NtfyActionToken.encode(call_id: @call.id, action: token_action)
    { action: "http", label: label(label),
      url: "#{NtfyNotifier.app_url}/ntfy/calls/#{@call.id}/#{path}?t=#{CGI.escape(token)}" }
  end

  def label(key) = @text.t("buttons.#{key}")
end
