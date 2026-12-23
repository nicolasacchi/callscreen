require "test_helper"

module Admin
  class CallsToCallBackTest < ActionDispatch::IntegrationTest
    setup do
      Call.delete_all
      @owner = tenants(:other)
      @owner.update!(password: "test-password-1234", password_confirmation: "test-password-1234", admin_locale: "it")
      post tenant_session_url, params: { tenant: { email: @owner.email, password: "test-password-1234" } }
    end

    test "lists who is waiting, once per caller, with what they want and the two buttons" do
      older = left_message(created_at: 2.hours.ago)
      call = left_message(created_at: 1.hour.ago, voicemail_transcript: "Chiamo per la caldaia",
                     ai_classification: { "caller_name" => "<b>Luca</b>" })
      foreign = left_message(owner: tenants(:default), from: "+393337770009")

      get to_call_back_admin_calls_url

      assert_response :success
      assert_select "li.card", count: 1
      assert_select "li.card a[href=?]", admin_call_path(call), text: call.from_number
      assert_select "li.card", text: /2 chiamate/
      assert_select "li.card", text: /Si presenta come: <b>Luca<\/b>/
      assert_select "li.card", text: /Chiamo per la caldaia/
      assert_select "a[href=?]", "tel:#{call.from_number}", text: "Richiama"
      assert_select "form[action=?] button", handled_admin_call_path(call), text: "Fatto"
      assert_select "form[action=?]", handled_admin_call_path(older), count: 0
      assert_no_match foreign.from_number, response.body
    end

    test "done takes the caller off the list and can be undone there" do
      calls = [ left_message(created_at: 2.hours.ago), left_message(created_at: 1.hour.ago) ]

      post handled_admin_call_url(calls.last), params: { list: 1 }
      follow_redirect!
      assert_select "li.card", count: 0
      assert_select ".empty-state", text: /Nessuno aspetta di essere richiamato/
      assert calls.all? { |call| call.reload.handled_at }

      undo = css_select(".flash form").sole
      post undo["action"], params: undo.css("input[type=hidden]").to_h { |input| [ input["name"], input["value"] ] }
      follow_redirect!
      assert_select "li.card", count: 1
      assert_select ".flash", count: 0
      assert calls.none? { |call| call.reload.handled_at }
    end

    test "from the call page it returns to the call page" do
      call = left_message
      post handled_admin_call_url(call)
      assert_redirected_to admin_call_path(call)
      assert_equal "Fatto: non è più in «Da richiamare».", flash[:notice]
      post handled_admin_call_url(call), params: { undo: 1 }
      assert_redirected_to admin_call_path(call)
      assert call.reload.to_follow_up?
    end

    test "a withheld caller cannot be called back, only settled" do
      call = left_message(from: "anonymous")
      get to_call_back_admin_calls_url
      assert_select "a[href^='tel:']", count: 0
      assert_select "li.card", text: /non si può richiamare/
      assert_select "form[action=?]", handled_admin_call_path(call)
    end

    test "another owner's call can neither be settled nor shown" do
      foreign = left_message(owner: tenants(:default))
      post handled_admin_call_url(foreign)
      assert_response :not_found
      assert_nil foreign.reload.handled_at

      foreign.handle!
      get to_call_back_admin_calls_url(done: foreign.id)
      assert_response :success
      assert_select "form[action=?]", handled_admin_call_path(foreign), count: 0
    end

    test "the navigation and the dashboard say how many people are waiting" do
      2.times { left_message }
      left_message(from: "+393337770002")
      left_message(owner: tenants(:default), from: "+393337770003")

      get admin_root_url
      assert_select "nav a[href=?] .badge", to_call_back_admin_calls_path, text: "2"
      assert_select "#to_call_back", text: /2 persone aspettano/
      assert_select "#to_call_back a[href=?]", to_call_back_admin_calls_path

      Call.find_each(&:handle!)
      get admin_root_url
      assert_select "nav a[href=?]", to_call_back_admin_calls_path, text: "Da richiamare"
      assert_select "#to_call_back", text: /Nessuno aspetta/
    end

    test "only the list is marked as the current page" do
      get to_call_back_admin_calls_url
      assert_select "nav a[aria-current=page]", count: 1, text: "Da richiamare"
      get admin_calls_url
      assert_select "nav a[aria-current=page]", count: 1, text: "Chiamate"
    end

    test "the reminder hour is chosen in the profile, or switched off" do
      get edit_admin_profile_url
      assert_select "select[name='tenant[follow_up_hour]'] option[selected]", text: "19:00"
      assert_select "select[name='tenant[follow_up_hour]'] option[value='']", text: "Nessun promemoria"

      patch admin_profile_url, params: { tenant: { follow_up_hour: "0" } }
      assert_equal 0, @owner.reload.follow_up_hour
      patch admin_profile_url, params: { tenant: { follow_up_hour: "" } }
      assert_nil @owner.reload.follow_up_hour
      patch admin_profile_url, params: { tenant: { follow_up_hour: "24" } }
      assert_response :unprocessable_content
    end

    private

    def left_message(owner: @owner, from: "+393337770001", **attributes)
      id = "call-back-#{SecureRandom.hex(6)}"
      owner.calls.create!({ call_sid: id, call_control_id: id, from_number: from, status: :completed, flow_state: "done",
                            recording_url: "https://example.com/1.wav" }.merge(attributes))
    end
  end
end
