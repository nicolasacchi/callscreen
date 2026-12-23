# Chooses which of several renderings of one greeting callers will hear. One that
# passes GreetingCheck goes into use at once; the best of the others is kept aside
# until `settle`.
class GreetingSelection
  MAX_TAKES = 3

  def self.new_seed
    rand(2**31)
  end

  def initialize(out_path, text:, language:)
    @out_path = out_path
    @text = text
    @language = language
    @aside = out_path.sub_ext(".best.wav")
    @fewest_mistakes = nil
    @accepted = false
  end

  # Takes the file away from `path`. True when it passed and is now in use.
  def offer(path)
    result = GreetingCheck.call(path, @text, language: @language)
    FileUtils.mkdir_p(@out_path.dirname)
    if result.ok?
      File.rename(path, @out_path)
      return @accepted = true
    end

    Rails.logger.warn("GreetingCheck: #{@out_path} #{result.reason}, heard #{result.heard.inspect}")
    if @fewest_mistakes.nil? || result.mistakes < @fewest_mistakes
      File.rename(path, @aside)
      @fewest_mistakes = result.mistakes
    else
      FileUtils.rm_f(path)
    end
    false
  end

  # Ends a selection in which no rendering passed.
  def settle(keep_previous:)
    return unless doubtful?
    return discard if keep_previous && @out_path.exist?
    File.rename(@aside, @out_path)
  end

  def discard
    FileUtils.rm_f(@aside)
  end

  def accepted?
    @accepted
  end

  def doubtful?
    !@accepted && !@fewest_mistakes.nil?
  end
end
