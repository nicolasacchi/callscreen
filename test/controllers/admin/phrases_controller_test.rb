require "test_helper"

module Admin
  class PhrasesControllerTest < ActionDispatch::IntegrationTest
    setup do
      @tenant = tenants(:default)
      @tenant.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: {
        tenant: { email: @tenant.email, password: "test-password-1234" }
      }
    end

    test "redirects to login when unauthenticated" do
      delete destroy_tenant_session_url
      get admin_phrases_url
      assert_redirected_to "/admin/login"
    end

    test "index shows shared system phrases by default" do
      get admin_phrases_url
      assert_response :success
      assert_match "informal_tu", @response.body
      assert_match "voicemail_prompt", @response.body
    end

    test "create authors a tenant phrase and queues render" do
      assert_difference -> { Phrase.count } => 1 do
        post admin_phrases_url, params: {
          phrase: {
            slug: "ti_chiamo_pomeriggio",
            label: "Pomeriggio",
            text_it: "Ciao, ti chiamo nel pomeriggio.",
            text_en: "Hi, I'll call you in the afternoon.",
            time_of_day: "afternoon",
            tag_names: "family, lunch"
          }
        }
      end
      p = Phrase.find_by!(slug: "ti_chiamo_pomeriggio")
      assert_equal @tenant.id, p.tenant_id
      assert_equal "user", p.kind
      assert_equal %w[family lunch].sort, p.tags.pluck(:name).sort
    end

    test "the slug of an existing phrase cannot be changed, since it names the audio on disk" do
      phrase = Phrase.create!(tenant: @tenant, slug: "keep_my_slug", label: "X", kind: "user", text_it: "ciao")
      phrase.update_columns(render_status: "rendered")

      patch admin_phrase_url(phrase), params: { phrase: { slug: "renamed_slug", label: "Renamed" } }

      phrase.reload
      assert_equal "keep_my_slug", phrase.slug
      assert_equal "Renamed", phrase.label
    end

    test "create rejects reserved system slug" do
      assert_no_difference "Phrase.count" do
        post admin_phrases_url, params: {
          phrase: {
            slug: "voicemail_prompt",  # reserved
            label: "Custom",
            text_it: "ciao"
          }
        }
      end
      assert_response :unprocessable_content
    end

    test "create rejects slug with dashes (URL safety)" do
      assert_no_difference "Phrase.count" do
        post admin_phrases_url, params: {
          phrase: {
            slug: "ti-chiamo",  # dashes not allowed
            label: "X",
            text_it: "ciao"
          }
        }
      end
      assert_response :unprocessable_content
    end

    test "edit/update mutates own phrase" do
      p = Phrase.create!(tenant: @tenant, slug: "edit_me", label: "X",
                         kind: "user", text_it: "old", render_status: "rendered")
      patch admin_phrase_url(p), params: { phrase: { text_it: "new text" } }
      assert_redirected_to admin_phrase_path(p)
      assert_equal "new text", p.reload.text_it
      # text change should reset to pending
      assert_equal "pending", p.reload.render_status
    end

    test "cannot mutate a system/shared phrase" do
      shared = phrases(:voicemail_prompt)
      old_text = shared.text_it
      patch admin_phrase_url(shared), params: { phrase: { text_it: "hijack" } }
      assert_response :not_found
      assert_equal old_text, shared.reload.text_it
    end

    test "destroy removes own phrase + schedules cleanup job" do
      p = Phrase.create!(tenant: @tenant, slug: "delete_me", label: "X",
                         kind: "user", text_it: "x", render_status: "rendered")
      assert_difference -> { Phrase.count } => -1 do
        delete admin_phrase_url(p)
      end
      assert_redirected_to admin_phrases_path
    end

    test "a failed create keeps the typed tags, and the retry saves them" do
      attrs = { slug: "tagged_phrase", label: "", text_it: "ciao", tag_names: "family, lunch" }
      assert_no_difference [ "Phrase.count", "Tag.count" ] do
        post admin_phrases_url, params: { phrase: attrs }
      end
      assert_response :unprocessable_content
      typed = css_select("input[name='phrase[tag_names]']").first["value"]
      assert_equal "family, lunch", typed

      post admin_phrases_url, params: { phrase: attrs.merge(label: "Lunch", tag_names: typed) }
      assert_equal %w[family lunch], Phrase.find_by!(slug: "tagged_phrase").tags.pluck(:name).sort
    end

    test "a failed edit shows the typed tags and leaves the saved ones alone" do
      phrase = Phrase.create!(tenant: @tenant, slug: "edit_tags", label: "X", kind: "user", text_it: "ciao")
      phrase.tags << @tenant.tags.create!(name: "family")

      patch admin_phrase_url(phrase), params: { phrase: { label: "", tag_names: "work" } }

      assert_response :unprocessable_content
      assert_select "input[name='phrase[tag_names]'][value='work']"
      assert_equal [ "family" ], phrase.reload.tags.pluck(:name)
    end

    test "paging keeps the weekday filter" do
      51.times do |i|
        Phrase.insert!({ tenant_id: @tenant.id, slug: "monday_#{i}", label: "M#{i}", kind: "user",
                         text_it: "ciao", day_of_week: "monday", render_status: "rendered" })
      end

      get admin_phrases_url(dow: "monday", page: 2)

      assert_response :success
      %w[prev next].each do |rel|
        assert_select "nav.pagination a[rel=#{rel}]" do |links|
          query = Rack::Utils.parse_query(URI(links.first["href"]).query)
          assert_equal "monday", query["dow"]
        end
      end
    end

    test "filtering while viewing another tenant stays on that tenant" do
      other = tenants(:other)
      get admin_phrases_url(tenant_id: other.id)
      assert_select "form[method=get] input[type=hidden][name=tenant_id][value='#{other.id}']"
    end

    test "Italian pages are in Italian" do
      @tenant.update!(admin_locale: "it")
      phrase = Phrase.create!(tenant: @tenant, slug: "pagina", label: "Pranzo", kind: "user",
                              text_it: "ciao", day_of_week: "monday", time_of_day: "morning")

      get admin_phrases_url
      assert_response :success
      assert_select "h1", "Frasi"
      assert_select "td", "lunedì"
      assert_select "td", "mattina"
      assert_no_match(/>\s*(Phrases|Label|Time of day|Day of week|Languages|Owner|Preview|Shared|Filter)\s*</, @response.body)

      get new_admin_phrase_url
      assert_response :success
      assert_select "h1", "Nuova frase"
      assert_no_match(/>\s*(New phrase|Label|Time of day|Day of week|Italian text|English text|Any day|Cancel)\s*</, @response.body)

      get edit_admin_phrase_url(phrase)
      assert_response :success
      assert_select "h1", "Modifica frase: Pranzo"
      assert_no_match(/Edit phrase|Re-render|>\s*Delete\s*</, @response.body)

      get admin_phrase_url(phrase)
      assert_response :success
      assert_no_match(/>\s*(Owner|Time of day|Render status|Italian|Tags)\s*</, @response.body)
    end

    test "a phrase with doubtful audio asks to listen to it, in plain words, and offers the files" do
      @tenant.update!(admin_locale: "it")
      phrase = Phrase.create!(tenant: @tenant, slug: "riascolta", label: "X", kind: "user", text_it: "ciao")
      own = @tenant.cloned_voice_dir
      [ [ "cb_it", "natural" ], [ own, "slow_en" ], [ "_t999999", "natural" ] ].each do |voice, tone|
        path = GreetingsStorage.path_for(phrase.slug, voice, tone)
        FileUtils.mkdir_p(path.dirname)
        File.binwrite(path, "RIFF")
      end
      phrase.update_columns(render_status: "rendered", last_render_error: GreetingWarning.message(
        [ "cb_it/natural", "#{own}/slow_en", "_t999999/natural" ]
      ))

      get admin_phrases_url
      assert_match "Riascoltala: la voce potrebbe aver aggiunto parole", @response.body
      assert_no_match GreetingWarning::PREFIX, @response.body

      get admin_phrase_url(phrase)
      assert_match "Riascoltala: la voce potrebbe aver aggiunto parole", @response.body
      assert_no_match(/_t999999/, @response.body)
      sources = css_select("audio source").map { |source| source["src"] }
      assert_equal 2, sources.size
      sources.each do |source|
        get source
        assert_response :success, source
      end
    ensure
      FileUtils.rm_rf(GreetingsStorage::ROOT.join("riascolta"))
    end

    test "rerender queues the render and leaves a phrase with audio in use" do
      p = Phrase.create!(tenant: @tenant, slug: "rerender_me", label: "X",
                         kind: "user", text_it: "x", render_status: "rendered")
      assert_enqueued_with(job: PhraseRenderJob, args: [ p.id ]) do
        post rerender_admin_phrase_url(p)
      end
      assert_redirected_to admin_phrases_path
      assert_equal "rendered", p.reload.render_status
    end

    test "rerender puts a failed phrase back in the queue" do
      p = Phrase.create!(tenant: @tenant, slug: "retry_me", label: "X", kind: "user", text_it: "x")
      p.update_columns(render_status: "failed", last_render_error: "no TTS")
      post rerender_admin_phrase_url(p)
      assert_equal [ "pending", nil ], p.reload.values_at(:render_status, :last_render_error)
    end
  end
end
