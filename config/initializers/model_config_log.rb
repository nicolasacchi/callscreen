# Log the resolved LLM model + Whisper endpoint once at boot so config drift is
# observable (CFG-1 / P1-9). The screening hot path is latency-sensitive; if the
# compose default ever silently selects the slow reasoning model, this line in
# the boot log makes it visible instead of only showing up as mysterious
# per-call latency.
unless Rails.env.test?
  Rails.application.config.after_initialize do
    Rails.logger.info(
      "config: OPENROUTER_MODEL=#{ENV.fetch('OPENROUTER_MODEL', SpamClassifier::DEFAULT_MODEL)} " \
      "WHISPER_API_URL=#{ENV['WHISPER_API_URL'].presence || '(unset)'}"
    )

    # Neither stops the boot, and both look like a quiet day from the outside.
    token_fallback = ENV["WEBHOOK_TOKEN"].present? && ENV["WEBHOOK_TOKEN_FALLBACK"] == "1"
    if ENV["TELNYX_PUBLIC_KEY"].blank? && !token_fallback
      Rails.logger.error(
        "config: no webhook authentication is configured, every Telnyx webhook will be refused and no call " \
        "answered. Set TELNYX_PUBLIC_KEY (or WEBHOOK_TOKEN with WEBHOOK_TOKEN_FALLBACK=1)."
      )
    end
    if ENV["OPENROUTER_API_KEY"].blank?
      Rails.logger.error(
        "config: OPENROUTER_API_KEY is blank, calls will not be classified and only rules will catch spam."
      )
    end
  end
end
