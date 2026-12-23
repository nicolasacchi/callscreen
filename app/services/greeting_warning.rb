# The note left in Phrase#last_render_error when a phrase is usable but no
# rendering of some of its files passed GreetingCheck. Names the files as
# "<voice>/<tone>", so that the console can offer them for listening.
module GreetingWarning
  PREFIX = "Listen again, the voice may have added or skipped words: ".freeze

  def self.message(files)
    "#{PREFIX}#{files.join(", ")}" if files.any?
  end

  def self.warning?(message)
    message.to_s.start_with?(PREFIX)
  end

  def self.files(message)
    warning?(message) ? message.delete_prefix(PREFIX).split(", ") : []
  end
end
