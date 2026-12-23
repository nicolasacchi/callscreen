# Lets the retry of a render job keep the files that passed GreetingCheck before
# the failure: rendered again, they might not pass. The list travels with the job,
# so a new job ("render again") starts from nothing.
module KeepsAcceptedAudio
  extend ActiveSupport::Concern

  def serialize
    super.merge("accepted_audio" => accepted_audio)
  end

  def deserialize(job_data)
    super
    @accepted_audio = job_data["accepted_audio"]
  end

  private

  def accepted_audio
    @accepted_audio ||= {}
  end

  # `says` is what the file was accepted for.
  def remember_accepted(path, says)
    accepted_audio[audio_key(path)] = fingerprint(path, says)
  end

  # False when the text has changed, or another job has replaced the file.
  def accepted_before?(path, says)
    known = accepted_audio[audio_key(path)]
    known.present? && path.exist? && known == fingerprint(path, says)
  end

  def audio_key(path)
    path.relative_path_from(GreetingsStorage::ROOT).to_s
  end

  def fingerprint(path, says)
    Digest::SHA256.new.update(says).file(path).hexdigest
  end
end
