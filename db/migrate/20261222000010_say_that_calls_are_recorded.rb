class SayThatCallsAreRecorded < ActiveRecord::Migration[8.1]
  # The default greetings asked for a message without saying that the call is
  # recorded. db/seeds.rb skips phrases that exist, so installed databases need
  # this. Each text is [old default, new default], frozen here on purpose: only a
  # row that still holds the old default changes, never one the operator edited.
  TEXTS = {
    "formal_lei" => {
      text_it: [
        "Buongiorno. In questo momento sono impegnato. La prego di lasciare un messaggio dicendo di cosa ha bisogno: se necessario la richiamerò.",
        "Buongiorno. In questo momento sono impegnato. La chiamata viene registrata. La prego di lasciare un messaggio dicendo di cosa ha bisogno: se necessario la richiamerò."
      ],
      text_en: [
        "Good day. I'm currently busy. Please leave a message stating what you need; I will call you back if necessary.",
        "Good day. I'm currently busy. This call is recorded. Please leave a message stating what you need; I will call you back if necessary."
      ]
    },
    "informal_tu" => {
      text_it: [
        "Ciao, sono impegnato. Dimmi di cosa hai bisogno e ti richiamerò se serve.",
        "Ciao, sono impegnato. La chiamata viene registrata. Dimmi di cosa hai bisogno e ti richiamerò se serve."
      ],
      text_en: [
        "Hi, I'm busy right now. Tell me what you need and I'll call you back if it matters.",
        "Hi, I'm busy right now. This call is recorded. Tell me what you need and I'll call you back if it matters."
      ]
    },
    "business_meeting" => {
      text_it: [
        "Buongiorno, al momento sono in riunione. La prego di lasciare un messaggio con il motivo della chiamata: la richiamerò appena libero.",
        "Buongiorno, al momento sono in riunione. La chiamata viene registrata. La prego di lasciare un messaggio con il motivo: la richiamerò appena libero."
      ],
      text_en: [
        "Hello, I'm in a meeting right now. Please leave a message with the reason for your call; I'll call you back as soon as I'm free.",
        "Hello, I'm in a meeting right now. This call is recorded. Please leave a message with the reason for your call; I'll call you back as soon as I'm free."
      ]
    },
    "brief_lei" => {
      text_it: [
        "Salve, sono impegnato. Mi dica di cosa ha bisogno e la richiamo.",
        "Salve, sono impegnato. La chiamata viene registrata. Mi dica di cosa ha bisogno e la richiamo."
      ],
      text_en: [
        "Hello, I'm busy. Tell me what you need and I'll call you back.",
        "Hello, I'm busy. This call is recorded. Tell me what you need and I'll call you back."
      ]
    },
    "brief_tu" => {
      text_it: [
        "Ciao, sono impegnato. Dimmi di cosa hai bisogno e ti richiamo.",
        "Ciao, sono impegnato. La chiamata viene registrata. Dimmi di cosa hai bisogno e ti richiamo."
      ],
      text_en: [
        "Hi, I'm busy. Tell me what you need and I'll call you back.",
        "Hi, I'm busy. This call is recorded. Tell me what you need and I'll call you back."
      ]
    },
    "apologetic" => {
      text_it: [
        "Mi scusi, in questo momento non posso rispondere. Mi spieghi brevemente cosa le serve e la richiamerò io.",
        "Mi scusi, in questo momento non posso rispondere. La chiamata viene registrata. Mi spieghi brevemente cosa le serve e la richiamerò io."
      ],
      text_en: [
        "Sorry, I can't pick up right now. Briefly tell me what you need and I'll call you back.",
        "Sorry, I can't pick up right now. This call is recorded. Briefly tell me what you need and I'll call you back."
      ]
    },
    "direct" => {
      text_it: [
        "Pronto, sono impegnato. Dica chi è e di cosa ha bisogno. Se è urgente la richiamo io.",
        "Pronto, sono impegnato. La chiamata viene registrata. Dica chi è e di cosa ha bisogno. Se è urgente la richiamo io."
      ],
      text_en: [
        "Hello, I'm busy. State your name and what you need. If it's urgent I'll call you back.",
        "Hello, I'm busy. This call is recorded. State your name and what you need. If it's urgent I'll call you back."
      ]
    },
    "warm" => {
      text_it: [
        "Ciao! Grazie per aver chiamato. Adesso non posso rispondere, ma se mi dici di cosa hai bisogno ti richiamo volentieri.",
        "Ciao! Grazie per aver chiamato. Adesso non posso rispondere. La chiamata viene registrata. Se mi dici di cosa hai bisogno ti richiamo volentieri."
      ],
      text_en: [
        "Hi there! Thanks for calling. I can't answer right now, but if you tell me what you need I'll be glad to call you back.",
        "Hi there! Thanks for calling. I can't answer right now. This call is recorded. If you tell me what you need I'll be glad to call you back."
      ]
    },
    "delegate_voicemail" => {
      text_it: [
        "Salve, sono impegnato. La invito a lasciare un breve messaggio specificando di cosa ha bisogno: la richiamerò quanto prima.",
        "Salve, sono impegnato. La chiamata viene registrata. La invito a lasciare un breve messaggio specificando di cosa ha bisogno: la richiamerò quanto prima."
      ],
      text_en: [
        "Hello, I'm busy. Please leave a brief message stating what you need; I'll call you back as soon as possible.",
        "Hello, I'm busy. This call is recorded. Please leave a brief message stating what you need; I'll call you back as soon as possible."
      ]
    },
    "bilingual_short" => {
      text_it: [
        "Sono impegnato, lasciate un messaggio. Hi, I'm busy, please leave a message.",
        "Sono impegnato, lasciate un messaggio. La chiamata viene registrata. Hi, I'm busy, please leave a message. This call is recorded."
      ],
      text_en: [
        "I'm busy, please leave a message. Sono impegnato, lasciate un messaggio.",
        "I'm busy, please leave a message. This call is recorded. Sono impegnato, lasciate un messaggio. La chiamata viene registrata."
      ]
    },
    "voicemail_prompt" => {
      text_it: [
        "Va bene, dimmi pure quello che ti serve. Ti richiamo io.",
        "Va bene, dimmi pure quello che ti serve. La chiamata viene registrata. Ti richiamo io."
      ],
      text_en: [
        "OK, tell me what you need. I'll call you back.",
        "OK, tell me what you need. This call is recorded. I'll call you back."
      ]
    }
  }.freeze

  def up
    replace_texts(from: 0, to: 1)
  end

  def down
    replace_texts(from: 1, to: 0)
  end

  private

  def replace_texts(from:, to:)
    slugs = TEXTS.select do |slug, texts|
      texts.map do |column, versions|
        Phrase.where(tenant_id: nil, slug: slug, column => versions[from])
              .update_all(column => versions[to], render_status: "pending", updated_at: Time.current)
      end.sum.positive?
    end.keys
    return if slugs.empty?

    # update_all skips the after_commit hook. Until these jobs finish, callers
    # hear the audio of the old text.
    Phrase.where(tenant_id: nil, slug: slugs).ids.each { |id| PhraseRenderJob.perform_later(id) }
    Tenant.where.not(voice_clone_rendered_at: nil).ids.each { |id| VoiceCloneRenderJob.perform_later(id) }
  end
end
