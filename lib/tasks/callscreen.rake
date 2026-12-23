namespace :callscreen do
  desc "Generate a new WEBHOOK_TOKEN; print it. Update env+Telnyx dashboard, then restart."
  task rotate_webhook_token: :environment do
    new_token = SecureRandom.alphanumeric(32)
    puts "New WEBHOOK_TOKEN: #{new_token}"
    puts "Set this in your env (e.g. compose-host/.env) and restart the container."
  end

  desc "Re-run SpamClassifier on a Call's stored screening transcript. Usage: rake callscreen:reclassify[CALL_ID]"
  task :reclassify, [ :call_id ] => :environment do |_t, args|
    call = Call.find(args[:call_id])
    abort "Call ##{call.id} has no screening_transcript" if call.screening_transcript.blank?

    result = SpamClassifier.new(call.screening_transcript, from_number: call.from_number,
                                summary_locale: call.tenant.admin_locale).classify
    call.update!(ai_classification: result)
    puts "Reclassified Call ##{call.id}: #{result.inspect}"
  end

  desc "Purge failed Solid Queue jobs"
  task purge_failed_jobs: :environment do
    n = SolidQueue::FailedExecution.delete_all
    puts "Purged #{n} failed jobs"
  end

  desc "Rewrite numbers saved in an old format (tenants, contacts, prefix rules) as E.164. Dry run; APPLY=1 writes"
  task normalize_numbers: :environment do
    apply = ENV["APPLY"] == "1"
    changes = collisions = 0

    # Rows ending up with the same value inside `scope_column` (false: the value
    # need not be unique) are listed and left alone; which one to keep is a
    # human decision.
    normalize = lambda do |relation, column, scope_column, target|
      model = relation.klass
      rows = relation.where.not(column => [ nil, "" ]).order(:id).pluck(:id, scope_column || :id, column)
      rows = rows.map { |id, scope, value| [ id, scope, value, target.call(value) || value ] }
      rows.group_by { |_id, scope, _value, new_value| [ scope, new_value ] }.each_value do |group|
        stale = group.select { |_id, _scope, value, new_value| value != new_value }
        next if stale.empty?

        if group.many?
          collisions += 1
          members = group.map { |id, _scope, value, _new_value| "#{id} (#{value})" }.join(", ")
          puts "COLLISION #{model.name} #{column} #{group.first.last}: #{members}, left alone"
          next
        end

        id, _scope, value, new_value = stale.first
        changes += 1
        puts "#{model.name} #{id} #{column}: #{value} #{apply ? 'changed to' : 'becomes'} #{new_value}"
        # No validations or callbacks: another outdated field must not get in the way.
        model.where(id: id).update_all(column => new_value, updated_at: Time.current) if apply
      end
    end

    # Would be read as Italian if saved again, but may be foreign.
    list_ambiguous = lambda do |relation, column|
      relation.where.not(column => [ nil, "" ]).pluck(:id, column).each do |id, value|
        next if value.match?(Tenant::SIP_SCHEME)
        next if Tenant.normalize_number(value) || !PhoneNumberNormalizer.e164(value)
        puts "#{relation.klass.name} #{id} #{column}: #{value} may lack its country code, correct it by hand"
      end
    end

    unless apply
      # Meant to run before the migrations too: the validations read these.
      { call_mode: [ :string, "normal" ], quiet_from_hour: [ :integer, nil ], quiet_to_hour: [ :integer, nil ] }
        .each do |name, (type, default)|
        Tenant.attribute(name, type, default: default) unless Tenant.column_names.include?(name.to_s)
      end
      Tenant.find_each do |tenant|
        puts "Tenant #{tenant.id} will not save: #{tenant.errors.full_messages.to_sentence}" unless tenant.valid?
      end
      Rule.keyword.action_allow.find_each { |rule| puts "Rule #{rule.id} keyword+allow has no effect: #{rule.value}" }
      puts "tenant_phrases: #{TenantPhrase.count}"
      # Only the default pool advances this cursor, and emptying the pool in the
      # console resets it.
      Tenant.where(phrase_rotation_index: 1..).where.missing(:tenant_phrases).find_each do |tenant|
        puts "WARNING Tenant #{tenant.id} has an empty default phrase pool that was in use: " \
             "restore it from a backup or with callscreen:restore_default_pool SLUG=#{tenant.slug}"
      end
    end

    to_e164 = Tenant.method(:normalize_number)
    ActiveRecord::Base.transaction do
      # A constant scope: the number is unique across all tenants.
      normalize.call(Tenant.all, :mobile_number, Arel.sql("1"), to_e164)
      normalize.call(Tenant.all, :dedicated_number, Arel.sql("1"), to_e164)
      normalize.call(Tenant.all, :forward_back_number, false, to_e164)
      normalize.call(Contact.all, :phone, :tenant_id, to_e164)
      normalize.call(Rule.prefix, :value, :tenant_id, Rule.method(:tidy_prefix))
    end
    Tenant::NUMBER_COLUMNS.each { |column| list_ambiguous.call(Tenant.all, column) }
    list_ambiguous.call(Contact.all, :phone)

    puts "#{changes} #{apply ? 'changed' : 'to change'}, #{collisions} collisions"
    puts "Dry run, nothing written. Run again with APPLY=1 to write." unless apply
  end

  # Blocking or trusting a number used to be kept only here, while the address
  # book now decides for everybody saved in it. To run once railsdav has
  # /api/contacts/set_policy and before this version takes calls: at a contact's
  # next call the local flags become a copy of the address book's choice.
  desc "Send the numbers blocked or let through here to the address book. Dry run; APPLY=1 writes"
  task publish_local_choices: :environment do
    apply = ENV["APPLY"] == "1"
    choices = []

    # Every lookup comes before the first write, so that an address book that
    # stops answering leaves nothing half done.
    Tenant.find_each do |tenant|
      next unless RailsdavPolicyClient.available_for?(tenant)

      tenant.contacts.whitelisted.or(tenant.contacts.blacklisted).find_each do |contact|
        next unless (e164 = PhoneNumberNormalizer.e164(contact.phone))
        if e164 != contact.phone
          puts "Contact #{contact.id} phone: #{contact.phone} skipped, run callscreen:normalize_numbers first"
          next
        end

        external = RailsdavContactsClient.lookup_for(tenant, contact.phone)
        if external.equal?(RailsdavContactsClient::MISS)
          # The address book answers 60 lookups a minute and refuses the rest.
          sleep 61
          external = RailsdavContactsClient.lookup_for(tenant, contact.phone)
        end
        if external.equal?(RailsdavContactsClient::MISS)
          abort "The address book did not answer for Contact #{contact.id}. Nothing was changed, run again when it is back."
        end
        next if !external.own? || external.policy_source == "contact"
        choices << [ contact, contact.blacklisted? ? "block" : "allow", external ]
      end
    end

    choices.each do |contact, policy, external|
      line = "Contact #{contact.id} #{contact.phone}: #{policy} (address book: #{external.policy}, from the #{external.policy_source})"
      if apply
        result = ContactPolicySetter.call(tenant: contact.tenant, phone: contact.phone, policy: policy, source: "upgrade")
        line += ", not taken yet, will be retried" if result.pending?
      end
      puts line
    end

    puts "#{choices.size} #{apply ? 'sent' : 'to send'}"
    puts "Dry run, nothing written. Run again with APPLY=1 to write." unless apply
  end

  desc "Rebuild a tenant's lost default phrase pool from its call history. SLUG=<tenant slug>. Dry run; APPLY=1 writes"
  task restore_default_pool: :environment do
    min_uses = 3
    apply = ENV["APPLY"] == "1"
    slug = ENV["SLUG"].presence || abort("Usage: rake callscreen:restore_default_pool SLUG=<tenant slug> [APPLY=1]")
    tenant = Tenant.find_by(slug: slug) || abort("No tenant with slug #{slug}")

    tenant.with_lock do
      if tenant.tenant_phrases.exists?
        puts "The default pool of #{slug} is not empty, left alone."
        next
      end

      # Contacts with phrases of their own, or through a tag, say nothing about
      # the default pool.
      own_pool = tenant.contacts.where(id: ContactPhrase.select(:contact_id))
                       .or(tenant.contacts.where(id: ContactTag.where(tag_id: PhraseTag.select(:tag_id)).select(:contact_id)))
      calls = tenant.calls.where.not(selected_phrase_slug: [ nil, "" ])
      history = calls.where(contact_id: nil).or(calls.where.not(contact_id: own_pool.select(:id)))
                     .order(:created_at, :id).pluck(:selected_phrase_slug, :created_at)

      # Without a pool every caller hears the tenant's one fallback greeting.
      # Those calls, at the end of the history and before the pool was first
      # filled, are not evidence that the greeting belonged to it.
      in_use = ->((played, _at)) { played != tenant.greeting_variant }
      first = history.index(&in_use)
      history = first ? history[first..history.rindex(&in_use)] : []

      phrases = Phrase.visible_to(tenant).order(Arel.sql("tenant_id IS NOT NULL")).index_by(&:slug)
      # In order of first use: the rotation goes through the pool by position.
      kept = history.map(&:first).tally.filter_map do |played, uses|
        reason = if uses < min_uses then "used fewer than #{min_uses} times"
        elsif !phrases.key?(played) then "no longer exists"
        end
        puts "#{played}: #{uses} calls, #{reason ? "skipped, #{reason}" : 'in the pool'}"
        phrases[played] unless reason
      end

      if kept.empty?
        puts "The call history of #{slug} shows no pool. Tick the phrases under Profile."
        next
      end
      puts "Period considered: #{history.first.last.to_date} to #{history.last.last.to_date}"
      if apply
        kept.each_with_index { |phrase, position| tenant.tenant_phrases.create!(phrase: phrase, position: position) }
        puts "#{kept.size} phrases restored."
      else
        puts "Dry run, #{kept.size} phrases to restore, nothing written. Run again with APPLY=1 to write."
      end
    end
  end
end
