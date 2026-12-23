require "test_helper"

module Admin
  class ContactsControllerTest < ActionDispatch::IntegrationTest
    setup do
      @tenant = tenants(:default)
      @tenant.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      post tenant_session_url, params: {
        tenant: { email: @tenant.email, password: "test-password-1234" }
      }
      @contact = contacts(:regular)
      @phrase  = phrases(:informal_tu)
    end

    test "update resets the phrase cursor when the pool changes" do
      @contact.update_columns(phrase_rotation_index: 5)
      patch admin_contact_url(@contact), params: {
        contact: { phrase_ids: [ @phrase.id ] }
      }
      assert_redirected_to admin_contact_path(@contact)
      assert_equal [ @phrase.id ], @contact.reload.phrase_ids
      assert_equal 0, @contact.phrase_rotation_index
    end

    test "update leaves the phrase cursor alone when the pool is unchanged" do
      @contact.phrase_ids = [ @phrase.id ]
      @contact.update_columns(phrase_rotation_index: 5)
      patch admin_contact_url(@contact), params: {
        contact: { phrase_ids: [ @phrase.id ] }
      }
      assert_redirected_to admin_contact_path(@contact)
      assert_equal 5, @contact.reload.phrase_rotation_index
    end

    test "index lists the current tenant's contacts" do
      get admin_contacts_url
      assert_response :success
      assert_match @contact.phone, @response.body
    end

    test "index search filters by name or phone" do
      get admin_contacts_url, params: { q: "Mario" }
      assert_response :success
      assert_match @contact.phone, @response.body
      assert_no_match contacts(:spammer).phone, @response.body

      get admin_contacts_url, params: { q: "+393334444444" }
      assert_response :success
      assert_match contacts(:spammer).phone, @response.body
      assert_no_match @contact.phone, @response.body
    end

    test "index search treats LIKE wildcards as literal characters" do
      get admin_contacts_url, params: { q: "100%" }
      assert_response :success
      assert_no_match @contact.phone, @response.body
    end

    test "show renders an own contact" do
      get admin_contact_url(@contact)
      assert_response :success
      assert_match "Mario Rossi", @response.body
    end

    test "show of another tenant's contact is not found" do
      get admin_contact_url(contacts(:other_unknown))
      assert_response :not_found
    end

    test "new renders the form" do
      get new_admin_contact_url
      assert_response :success
      assert_match(/<form/, @response.body)
    end

    test "create normalizes the phone number and redirects to show" do
      assert_difference -> { Contact.count }, 1 do
        post admin_contacts_url, params: {
          contact: { phone: "3339876543", name: "New Caller", language: "it" }
        }
      end
      contact = @tenant.contacts.order(:created_at).last
      assert_equal "+393339876543", contact.phone
      assert_equal "New Caller", contact.name
      assert_equal "it", contact.language
      assert_redirected_to admin_contact_path(contact)
    end

    test "the form's Auto language option saves instead of failing validation" do
      assert_difference -> { @tenant.contacts.count }, 1 do
        post admin_contacts_url, params: { contact: { phone: "3339876500", name: "Auto Lang", language: "" } }
      end
      assert_nil @tenant.contacts.order(:id).last.language

      @contact.update_columns(language: "en")
      patch admin_contact_url(@contact), params: { contact: { language: "" } }
      assert_redirected_to admin_contact_path(@contact)
      assert_nil @contact.reload.language
    end

    test "create with a blank phone renders 422 and persists nothing" do
      assert_no_difference -> { Contact.count } do
        post admin_contacts_url, params: { contact: { phone: "" } }
      end
      assert_response :unprocessable_content
    end

    test "create with a duplicate phone for the same tenant renders 422" do
      assert_no_difference -> { Contact.count } do
        post admin_contacts_url, params: { contact: { phone: @contact.phone } }
      end
      assert_response :unprocessable_content
    end

    test "edit renders the form for an own contact" do
      get edit_admin_contact_url(@contact)
      assert_response :success
      assert_match(/<form/, @response.body)
    end

    test "edit of another tenant's contact is not found" do
      get edit_admin_contact_url(contacts(:other_unknown))
      assert_response :not_found
    end

    test "update mutates name and notes" do
      patch admin_contact_url(@contact), params: {
        contact: { name: "Luigi Verdi", notes: "Met at conference" }
      }
      assert_redirected_to admin_contact_path(@contact)
      @contact.reload
      assert_equal "Luigi Verdi", @contact.name
      assert_equal "Met at conference", @contact.notes
    end

    test "editing a contact leaves the choice about its calls alone" do
      patch admin_contact_url(contacts(:vip)), params: { contact: { name: "Doctor", whitelisted: "0", blacklisted: "1" } }
      assert contacts(:vip).reload.whitelisted
      refute contacts(:vip).blacklisted
    end

    test "each choice replaces the one before" do
      { "allow" => [ true, false ], "block" => [ false, true ], "screen" => [ false, false ] }.each do |policy, flags|
        post call_policy_admin_contact_url(@contact), params: { policy: policy }
        assert_redirected_to admin_contact_path(@contact)
        assert_equal flags, [ @contact.reload.whitelisted, @contact.blacklisted ]
      end
    end

    test "the choice of another tenant's contact cannot be changed" do
      foreign = contacts(:other_unknown)
      post call_policy_admin_contact_url(foreign), params: { policy: "block" }
      assert_response :not_found
      refute foreign.reload.blacklisted
    end

    test "a choice the address book did not take says so and is retried" do
      with_railsdav do
        stub_request(:post, "http://railsdav.test:3000/api/contacts/set_policy").to_timeout
        assert_enqueued_jobs 1, only: RailsdavPolicyJob do
          post call_policy_admin_contact_url(@contact), params: { policy: "voicemail" }
        end
      end
      assert_match(/Voicemail.*not answering/, flash[:notice])
    end

    test "a saved contact offers all five choices, the present one marked" do
      with_railsdav do
        stub_lookup(match: true, name: "Mario Rossi", policy: "voicemail", policy_source: "contact", policy_group: nil,
                    addressbook: "Contacts", contact_id: 5, via: "own", origin: nil,
                    contact_url: "https://dav.example.com/contacts/5")
        get admin_contact_url(@contact)
      end
      assert_response :success
      assert_select "form[action=?] button", call_policy_admin_contact_path(@contact), count: 5
      assert_select "button[aria-pressed=true]", count: 1
      assert_select "button[aria-pressed=true] strong", "Voicemail"
      assert_select "a[href=?]", "https://dav.example.com/contacts/5"
    end

    test "a number the address book does not know has nothing to inherit" do
      with_railsdav do
        stub_lookup(match: false, spam_global: false)
        get admin_contact_url(@contact)
      end
      assert_select ".policy-choices button", count: 4
      assert_select "input[name=policy][value=inherit]", count: 0
      assert_select "button[aria-pressed=true] strong", "Screen"
    end

    test "the page works when the address book does not answer" do
      with_railsdav do
        stub_request(:get, "http://railsdav.test:3000/api/contact_lookup").with(query: hash_including({})).to_timeout
        get admin_contact_url(contacts(:vip))
      end
      assert_response :success
      assert_select "button[aria-pressed=true] strong", "Let through"
      assert_select ".policy-source", /not answering/
    end

    test "the shared contact of withheld callers offers no choices" do
      get admin_contact_url(@tenant.contacts.create!(phone: "anonymous"))
      assert_response :success
      assert_select ".policy-choices", count: 0
      assert_select ".policy-source", /withheld/
    end

    test "an old block on withheld callers can be removed from the page" do
      contact = @tenant.contacts.create!(phone: "anonymous", blacklisted: true)
      get admin_contact_url(contact)
      assert_select ".policy-choices", count: 0
      assert_select "form[action=?]", call_policy_admin_contact_path(contact), count: 1 do
        assert_select "button", "Remove the block"
        assert_select "input[name=policy][value=screen]"
      end

      post call_policy_admin_contact_url(contact), params: { policy: "screen" }
      refute contact.reload.blacklisted
      get admin_contact_url(contact)
      assert_select "form[action=?]", call_policy_admin_contact_path(contact), count: 0
    end

    test "the choices stay folded behind a line with the present one" do
      get admin_contact_url(contacts(:spammer))
      assert_select "details.policy:not([open]) > summary" do
        assert_select "h3", "When they call"
        assert_select "strong", "Block"
        assert_select ".policy-source", "Chosen for this number, saved only here."
      end
      assert_select "details.policy .policy-choices button"
    end

    test "the list shows each contact's choice" do
      get admin_contacts_url(list: "trusted")
      assert_select "tbody .badge", "Let through"
      get admin_contacts_url(list: "blocked")
      assert_select "tbody .badge", "Block"
    end

    test "update rejects an unsupported language" do
      patch admin_contact_url(@contact), params: { contact: { language: "de" } }
      assert_response :unprocessable_content
      assert_nil @contact.reload.language
    end

    test "update of another tenant's contact is not found and mutates nothing" do
      foreign = contacts(:other_unknown)
      patch admin_contact_url(foreign), params: { contact: { name: "Hijacked" } }
      assert_response :not_found
      assert_not_equal "Hijacked", foreign.reload.name
    end

    test "update with tag_names assigns tags, creating them as needed" do
      assert_difference -> { Tag.count }, 2 do
        patch admin_contact_url(@contact), params: {
          contact: { tag_names: "family, work" }
        }
      end
      assert_redirected_to admin_contact_path(@contact)
      assert_equal %w[family work], @contact.reload.tags.order(:name).pluck(:name)
      assert_equal @tenant.id, Tag.find_by(name: "family").tenant_id
    end

    test "update with tag_names reuses existing tags case-insensitively" do
      existing = @tenant.tags.create!(name: "family")
      assert_no_difference -> { Tag.count } do
        patch admin_contact_url(@contact), params: {
          contact: { tag_names: "Family, family, ," }
        }
      end
      assert_equal [ existing.id ], @contact.reload.tag_ids
    end

    test "update with tag_names does not leak tags onto another tenant" do
      other_tag = tenants(:other).tags.create!(name: "family")
      patch admin_contact_url(@contact), params: {
        contact: { tag_names: "family" }
      }
      assert_redirected_to admin_contact_path(@contact)
      tag_ids = @contact.reload.tag_ids
      assert_includes tag_ids, Tag.find_by!(name: "family", tenant: @tenant).id
      assert_not_includes tag_ids, other_tag.id
    end

    test "destroy removes the contact and redirects" do
      assert_difference -> { Contact.count }, -1 do
        delete admin_contact_url(@contact)
      end
      assert_redirected_to admin_contacts_path
      assert_match(/Contact unlinked/, flash[:notice])
    end

    test "destroy of another tenant's contact is not found" do
      foreign = contacts(:other_unknown)
      assert_no_difference -> { Contact.count } do
        delete admin_contact_url(foreign)
      end
      assert_response :not_found
    end

    test "unauthenticated requests redirect to login" do
      delete destroy_tenant_session_url
      get admin_contacts_url
      assert_redirected_to new_tenant_session_path
      post admin_contacts_url, params: { contact: { phone: "+393335555555" } }
      assert_redirected_to new_tenant_session_path
      delete admin_contact_url(@contact)
      assert_redirected_to new_tenant_session_path
      assert Contact.exists?(@contact.id)
    end

    test "list filter shows only trusted or only blocked contacts and combines with the search" do
      { "trusted" => :vip, "blocked" => :spammer }.each do |list, fixture|
        get admin_contacts_url(list: list)
        assert_select "tbody tr", count: 1
        assert_select "tbody a[href=?]", admin_contact_path(contacts(fixture))
      end

      get admin_contacts_url(list: "trusted", q: "Doctor")
      assert_select "tbody tr", count: 1
      # A match on the phone must not escape the list condition.
      get admin_contacts_url(list: "trusted", q: contacts(:spammer).phone)
      assert_select "tbody tr", count: 0
    end

    test "an empty list says so" do
      @tenant.contacts.whitelisted.destroy_all
      get admin_contacts_url(list: "trusted")
      assert_select ".empty-state", text: "No contacts on this list."
    end

    test "the contact page links to all of the contact's calls" do
      get admin_contact_url(@contact)
      assert_select "a", text: "All calls" do |links|
        get links.first["href"]
      end
      assert_select "tbody a[href=?]", admin_call_path(calls(:legit_completed))
    end

    test "the Italian console has Italian contacts pages, errors and flashes" do
      @tenant.update!(admin_locale: "it")
      old = /New Contact|Edit Contact|Last Called|Total Calls|Recent Calls|Whitelist|Blacklist|Notes<|>Phone<|>Name<|Phrases for this caller|Cancel|>Back</
      [ admin_contacts_url, admin_contact_url(@contact), new_admin_contact_url, edit_admin_contact_url(@contact) ].each do |url|
        get url
        assert_response :success
        assert_no_match old, @response.body
      end

      post admin_contacts_url, params: { contact: { phone: "" } }
      assert_select ".flash.alert", text: /Telefono non può essere vuoto/
      patch admin_contact_url(@contact), params: { contact: { notes: "x" } }
      assert_equal "Contatto aggiornato.", flash[:notice]
    end

    private

    def with_railsdav
      previous = ENV.values_at("RAILSDAV_API_URL", "RAILSDAV_API_TOKEN")
      ENV["RAILSDAV_API_URL"] = "http://railsdav.test:3000"
      ENV["RAILSDAV_API_TOKEN"] = "tok"
      yield
    ensure
      ENV["RAILSDAV_API_URL"], ENV["RAILSDAV_API_TOKEN"] = previous
    end

    def stub_lookup(body)
      stub_request(:get, "http://railsdav.test:3000/api/contact_lookup").with(query: hash_including({}))
        .to_return(status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" })
    end
  end
end
