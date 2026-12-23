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

    test "update keeps a contact on one list at most" do
      patch admin_contact_url(@contact), params: {
        contact: { whitelisted: "1", blacklisted: "0" }
      }
      assert_redirected_to admin_contact_path(@contact)
      assert @contact.reload.whitelisted
      refute @contact.blacklisted

      # The form posts both checkboxes; the one just ticked wins.
      patch admin_contact_url(@contact), params: {
        contact: { whitelisted: "1", blacklisted: "1" }
      }
      refute @contact.reload.whitelisted
      assert @contact.blacklisted

      patch admin_contact_url(@contact), params: {
        contact: { whitelisted: "0", blacklisted: "0" }
      }
      refute @contact.reload.whitelisted
      refute @contact.blacklisted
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
  end
end
