require "strscan"

# Reads pushes back the way the ntfy server does.
module NtfyPushHelper
  Button = Struct.new(:action, :label, :url, :options)

  # The list fills up as pushes are sent.
  def capture_pushes(url = ENV["NTFY_URL"], status: 200)
    [].tap do |pushes|
      stub_request(:post, url).to_return do |request|
        pushes << request
        { status: status, body: "" }
      end
    end
  end

  def push_title(push)
    push.headers["Title"].dup.force_encoding("UTF-8")
  end

  # Any Unicode line break counts, as on the phone's screen.
  def push_lines(push)
    push.body.to_s.dup.force_encoding("UTF-8").split(/\R/)
  end

  # ntfy's "simple" actions format; raises where ntfy would refuse the push.
  def push_buttons(push)
    header = push.headers["Actions"].to_s.dup.force_encoding("UTF-8")
    return [] if header.empty?
    raise ArgumentError, "line break in header" if header.match?(/[\r\n]/)

    scanner = StringScanner.new(header)
    buttons = [ [] ]
    until scanner.eos?
      scanner.skip(/ +/)
      buttons.last << (scanner.scan(/"[^"]*"/)&.delete('"') || scanner.scan(/[^,;"]*/).strip)
      scanner.skip(/ +/)
      case separator = scanner.getch
      when ";" then buttons << []
      when ",", nil then next
      else raise ArgumentError, "unexpected #{separator.inspect} in #{header}"
      end
    end
    raise ArgumentError, "more than 3 buttons" if buttons.size > 3
    buttons.map { |action, label, url, *options| Button.new(action, label, url, options) }
  end

  def button_labels(push)
    push_buttons(push).map(&:label)
  end
end
