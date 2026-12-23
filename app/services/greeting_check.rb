require "did_you_mean"

# Listens to a rendered greeting and compares it with the text it should say.
# Chatterbox sometimes adds invented words, usually at the start or the end.
#
# Tolerant on purpose, because Whisper mishears single words: a wrong word in the
# middle is not a problem, words around the text or a part that is gone are.
class GreetingCheck
  # `status` is :ok, :failed or :unchecked (Whisper did not answer). `mistakes`
  # ranks failed renderings of the same text.
  Result = Struct.new(:status, :heard, :reason, :mistakes, keyword_init: true) do
    def ok?
      status != :failed
    end

    def unchecked?
      status == :unchecked
    end
  end

  # The slowest voice speaks about 9 letters a second, pauses included.
  LETTERS_PER_SECOND = 7.0
  SPARE_SECONDS = 2.5
  LETTERS_PER_DIGIT = 6

  # Words that tell the two languages apart; two of them make a text bilingual.
  LANGUAGE_MARKERS = {
    "it" => %w[il lo la le gli di che un una sono non mi ti della con questo questa grazie],
    "en" => %w[the this is are you your my please and of to with leave will have]
  }.freeze

  NUMBER = /\A(?:\d+|(?:
    zero|uno|due|tre|quattro|cinque|sei|sette|otto|nove|dieci|undici|dodici|tredici|
    quattordici|quindici|sedici|diciassette|diciotto|diciannove|venti?|trenta?|
    quaranta?|cinquanta?|sessanta?|settanta?|ottanta?|novanta?|cento?|mille|mila|
    one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|
    fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|
    seventy|eighty|ninety|hundred|thousand)+)\z/x
  NUMBER_WORD = "#".freeze
  NUMBER_RUN = /#(?: (?:(?:e|and|punto|point|virgola) )?#)+/

  def self.call(path, text, language:)
    new(path, text, language: language).call
  end

  # Lowercase words without accents or punctuation. Every number, in digits or in
  # words, becomes the same token: "15:30" is also "quindici e trenta".
  def self.words(text)
    plain = text.downcase.unicode_normalize(:nfd).gsub(/\p{Mn}/, "")
                .gsub(/\s*['’]\s*/, "").gsub("€", " euro ").gsub(/%|\bper ?cento?\b/, " ")
    plain.scan(/\d+|[a-z]+/).map { |word| word.match?(NUMBER) ? NUMBER_WORD : word }
         .join(" ").gsub(NUMBER_RUN, NUMBER_WORD).split
  end

  def initialize(path, text, language:)
    @path = path
    @text = text.to_s
    @language = language.to_s
    @words = self.class.words(@text)
  end

  def call
    heard = transcribe(@language)
    readings = [ Reading.new(@words, self.class.words(heard)) ]
    result = verdict(readings, heard)
    return result if result.ok? || !bilingual?

    # Told to expect one language, Whisper may translate the other half.
    readings << Reading.new(@words, self.class.words(transcribe(other_language)))
    verdict(readings, heard)
  rescue WhisperClient::TransportError
    Result.new(status: :unchecked, reason: :whisper_unavailable, mistakes: 0)
  end

  private

  def transcribe(language)
    WhisperClient.new(@path.to_s, language: language).transcribe
  end

  def other_language
    @language == "en" ? "it" : "en"
  end

  def bilingual?
    (LANGUAGE_MARKERS.fetch(other_language) & @words).size >= 2
  end

  def verdict(readings, heard)
    # Each end is judged by the reading that understood the words there.
    extra_start = readings.min_by(&:unrecognised_start).extra_start
    extra_end = readings.min_by(&:unrecognised_end).extra_end
    lost = @words.each_index.reject { |i| readings.any? { |reading| reading.recognised.include?(i) } }
    seconds_over = [ (duration || 0) - seconds_allowed, 0 ].max

    reason = if extra_end.any? { |word| significant?(word) } then :extra_end
    elsif extra_start.any? { |word| significant?(word) } then :extra_start
    elsif part_lost?(lost, readings) then :missing
    elsif seconds_over.positive? then :too_long
    end

    Result.new(status: reason ? :failed : :ok, heard: heard, reason: reason,
               mistakes: extra_start.size + extra_end.size + lost.size + seconds_over.ceil)
  end

  # Whisper adds or drops "e", "a", "oh" by itself.
  def significant?(word)
    word == NUMBER_WORD || word.size > 2
  end

  # One word lost in the middle is a mishearing. More of them in a row, or one
  # that is gone at either end, mean that the voice skipped something.
  def part_lost?(lost, readings)
    lost.slice_when { |a, b| b != a + 1 }.any? do |run|
      weight = run.sum do |i|
        next 0 unless significant?(@words[i])
        readings.all? { |reading| reading.missing.include?(i) } ? 2 : 1
      end
      next false if weight.zero?
      weight += 1 if run.first.zero?
      weight += 1 if run.last == @words.size - 1
      weight >= 3
    end
  end

  def seconds_allowed
    letters = @text.scan(/[[:alpha:]]/).size + @text.scan(/\d/).size * LETTERS_PER_DIGIT
    SPARE_SECONDS + letters / LETTERS_PER_SECOND
  end

  # Seconds of audio, or nil when the file is not a readable WAV.
  def duration
    File.open(@path, "rb") do |file|
      riff = file.read(12).to_s
      return unless riff.start_with?("RIFF") && riff.end_with?("WAVE")

      bytes_per_second = nil
      while (header = file.read(8)) && header.bytesize == 8
        id, size = header.unpack("a4V")
        case id
        when "fmt "
          bytes_per_second = file.read(size).to_s.byteslice(8, 4)&.unpack1("V")
        when "data"
          return unless bytes_per_second&.positive?
          return [ size, file.size - file.pos ].min / bytes_per_second.to_f
        else
          file.seek(size + (size % 2), IO::SEEK_CUR)
        end
      end
    end
    nil
  end

  # The cheapest way to line up the heard words with the expected ones.
  class Reading
    # Costs are integers, 100 for a word too many, too few or not understood.
    WRONG = 100
    SIMILAR = 40

    # Indexes of expected words: those understood, and those with nothing heard
    # in their place.
    attr_reader :recognised, :missing
    # Words heard after the last expected one.
    attr_reader :extra_end

    def initialize(expected, heard)
      @expected = expected
      @heard = heard
      @distances = {}
      @recognised = Set.new
      @missing = Set.new
      @extra_end = []
      trace(steps)
    end

    # Of two equal ways to line words up ("ciao ciao sono…"), the trace leaves the
    # extra word last. Read backwards, it leaves it first.
    def extra_start
      @extra_start ||= self.class.new(backwards(@expected), backwards(@heard)).extra_end.map(&:reverse).reverse
    end

    def unrecognised_start
      recognised.min || @expected.size
    end

    def unrecognised_end
      @expected.size - 1 - (recognised.max || -1)
    end

    private

    def backwards(words)
      words.map(&:reverse).reverse
    end

    # steps[i][j] says how the first i expected and j heard words end: how many
    # of each the last step takes, and whether they are the same word.
    def steps
      costs = Array.new(@expected.size + 1) { Array.new(@heard.size + 1, 0) }
      steps = Array.new(@expected.size + 1) { Array.new(@heard.size + 1) }
      costs.each_index do |i|
        costs[i].each_index do |j|
          next if i.zero? && j.zero?
          best = nil
          candidates(i, j) do |taken, given, cost|
            total = costs[i - taken][j - given] + cost
            next if best && total >= best
            best = total
            steps[i][j] = [ taken, given, cost < WRONG ]
          end
          costs[i][j] = best
        end
      end
      steps
    end

    def candidates(i, j)
      yield 0, 1, WRONG if j.positive?
      yield 1, 0, WRONG if i.positive?
      return if i.zero? || j.zero?

      expected = @expected[i - 1]
      heard = @heard[j - 1]
      single = distance(expected, heard)
      yield 1, 1, single

      # "voice mail" and "voicemail" are the same, but only when joining helps:
      # otherwise a long word would swallow a short extra one.
      if j > 1
        joined = distance(expected, @heard[j - 2] + heard)
        yield 1, 2, joined if joined < [ single, distance(expected, @heard[j - 2]) ].min
      end
      if i > 1
        joined = distance(@expected[i - 2] + expected, heard)
        yield 2, 1, joined if joined < [ single, distance(@expected[i - 2], heard) ].min
      end
    end

    def distance(a, b)
      return 0 if a == b
      @distances[[ a, b ]] ||= begin
        longest = [ a.size, b.size ].max
        if (a.size - b.size).abs * 100 > longest * SIMILAR
          WRONG
        else
          percent = DidYouMean::Levenshtein.distance(a, b) * 100 / longest
          percent <= SIMILAR ? percent : WRONG
        end
      end
    end

    def trace(steps)
      i = @expected.size
      j = @heard.size
      until i.zero? && j.zero?
        taken, given, same = steps[i][j]
        @extra_end.unshift(@heard[j - 1]) if taken.zero? && i == @expected.size
        @missing << i - 1 if given.zero?
        taken.times { |offset| @recognised << i - 1 - offset } if same
        i -= taken
        j -= given
      end
    end
  end
  private_constant :Reading
end
