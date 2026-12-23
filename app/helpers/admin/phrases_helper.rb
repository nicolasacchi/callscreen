module Admin
  module PhrasesHelper
    # Files ("<voice>/<tone>") the voice check had doubts about. A shared phrase
    # also lists other people's cloned voices, which are not for this page.
    def doubtful_audio(phrase)
      GreetingWarning.files(phrase.last_render_error).select do |file|
        voice, tone = file.split("/")
        next false if voice.start_with?("_t") && voice != viewing_tenant.cloned_voice_dir
        GreetingsStorage.path_for(phrase.slug, voice, tone).exist?
      end
    end

    def audio_file_label(file)
      voice, tone = file.split("/")
      tone_label = t("admin.tenants.greeting_tones.#{tone.delete_suffix("_en")}")
      return "#{t("admin.tenants.greeting_voices.#{voice}")} · #{tone_label}" unless voice.start_with?("_t")

      language = t("admin.phrases.show.#{tone.end_with?("_en") ? "english" : "italian"}")
      "#{t("admin.voice_samples.options.clone_voice")} · #{language} · #{tone_label}"
    end

    def audio_file_url(phrase, file)
      voice, tone = file.split("/")
      url = "/greetings/#{phrase.slug}/#{voice}/#{tone}.wav"
      return url unless voice.start_with?("_t")
      "#{url}?#{{ sig: GreetingSignature.encode(slug: phrase.slug, voice: voice, tone: tone) }.to_query}"
    end
  end
end
