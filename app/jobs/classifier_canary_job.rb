# Asks the classifier about two invented callers once a day, so a withdrawn
# model or a revoked key is noticed before a real caller meets it. One right
# verdict is enough: a single miss by a free model is not an outage.
class ClassifierCanaryJob < ApplicationJob
  include OperatorAlert

  # Can take over a minute when models time out; on :default it would hold up
  # the screening of a real call.
  queue_as :rendering

  FAILURE_KEY = "classifier_canary_failure"
  FROM_NUMBER = "+390000000000"
  SAMPLES = {
    "Buongiorno, sono il corriere, ho un pacco da consegnarle. Sono qui sotto ma al citofono non risponde nessuno." => "legit",
    "Buongiorno, la chiamo per proporle una nuova offerta luce e gas con il trenta per cento di sconto, solo per oggi." => "spam"
  }.freeze

  # Why the last run failed, or nil when it went well.
  def self.last_failure
    Setting.get(FAILURE_KEY).presence
  end

  def perform
    in_operator_language do
      problems = SAMPLES.filter_map { |sentence, expected| problem_with(sentence, expected) }
      if problems.size < SAMPLES.size
        Setting.set(FAILURE_KEY, "")
        next
      end

      already_known = self.class.last_failure.present?
      reason = problems.uniq.join("; ")
      Setting.set(FAILURE_KEY, reason)
      next if already_known

      delivered = alert_operator(title: I18n.t("operator.canary.title"),
                                 message: I18n.t("operator.canary.message", reason: reason))
      # From here on the watchdog does the reminding.
      OperatorHealthWatchdogJob.mark_reported(:canary) if delivered
    end
  end

  private

  def problem_with(sentence, expected)
    result = SpamClassifier.new(sentence, from_number: FROM_NUMBER).classify
    return result["reason"] if result["error"]
    I18n.t("operator.canary.wrong_verdict") unless result["classification"] == expected
  end
end
