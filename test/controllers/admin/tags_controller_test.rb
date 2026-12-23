require "test_helper"

module Admin
  class TagsControllerTest < ActionDispatch::IntegrationTest
    setup do
      @admin = tenants(:default)
      @admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      @other = tenants(:other)
      @other.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      sign_in @admin
    end

    test "index lists the current tenant's tags" do
      @admin.tags.create!(name: "family")
      get admin_tags_url
      assert_response :success
      assert_match "family", @response.body
    end

    test "index includes shared (tenant_id nil) tags" do
      Tag.create!(name: "shared-tag", tenant: nil)
      get admin_tags_url
      assert_response :success
      assert_match "shared-tag", @response.body
    end

    test "index renders a delete button only for tags the viewer owns" do
      own = @admin.tags.create!(name: "family")
      shared = Tag.create!(name: "shared-tag", tenant: nil)
      get admin_tags_url
      assert_response :success
      assert_match %(action="#{admin_tag_path(own)}"), @response.body
      assert_no_match %(action="#{admin_tag_path(shared)}"), @response.body
    end

    test "super-admin browsing another tenant sees no delete buttons (read-only impersonation)" do
      foreign = @other.tags.create!(name: "other-tag")
      get admin_tags_url(tenant_id: @other.id)
      assert_response :success
      assert_match "other-tag", @response.body
      assert_no_match %(action="#{admin_tag_path(foreign)}"), @response.body
    end

    test "index excludes other tenants' tags for non-super-admin" do
      @admin.tags.create!(name: "admin-only-tag")
      @other.tags.create!(name: "other-tag")
      sign_out
      sign_in @other
      get admin_tags_url
      assert_response :success
      assert_match "other-tag", @response.body
      assert_no_match "admin-only-tag", @response.body
    end

    test "non-super-admin passing ?tenant_id= still sees only their own tags" do
      @admin.tags.create!(name: "admin-only-tag")
      sign_out
      sign_in @other
      get admin_tags_url(tenant_id: @admin.id)
      assert_response :success
      assert_no_match "admin-only-tag", @response.body
    end

    test "super-admin can view another tenant's tags via ?tenant_id=" do
      @other.tags.create!(name: "other-tag")
      get admin_tags_url(tenant_id: @other.id)
      assert_response :success
      assert_match "other-tag", @response.body
    end

    test "destroy removes the tag and redirects with notice" do
      tag = @admin.tags.create!(name: "doomed")
      assert_difference -> { Tag.count }, -1 do
        delete admin_tag_url(tag)
      end
      assert_redirected_to admin_tags_path
      assert_match(/Tag 'doomed' removed/, flash[:notice])
    end

    test "destroy untags contacts and phrases without deleting them" do
      tag = @admin.tags.create!(name: "family")
      contact = contacts(:regular)
      contact.tags << tag
      phrase = phrases(:informal_tu)
      phrase.tags << tag
      delete admin_tag_url(tag)
      assert_redirected_to admin_tags_path
      assert Contact.exists?(contact.id), "contact must survive tag deletion"
      assert Phrase.exists?(phrase.id), "phrase must survive tag deletion"
      assert_empty contact.reload.tags
      assert_empty phrase.reload.tags
    end

    test "destroy of another tenant's tag is not found for non-super-admin" do
      foreign = @admin.tags.create!(name: "foreign-tag")
      sign_out
      sign_in @other
      assert_no_difference -> { Tag.count } do
        delete admin_tag_url(foreign)
      end
      assert_response :not_found
    end

    test "destroy of another tenant's tag is not found even with ?tenant_id= for non-super-admin" do
      foreign = @admin.tags.create!(name: "foreign-tag")
      sign_out
      sign_in @other
      assert_no_difference -> { Tag.count } do
        delete admin_tag_url(foreign, tenant_id: @admin.id)
      end
      assert_response :not_found
    end

    test "super-admin can destroy another tenant's tag via ?tenant_id=" do
      foreign = @other.tags.create!(name: "other-doomed")
      assert_difference -> { Tag.count }, -1 do
        delete admin_tag_url(foreign, tenant_id: @other.id)
      end
      assert_redirected_to admin_tags_path(tenant_id: @other.id)
    end

    test "destroy of a shared (tenant_id nil) tag is not found" do
      shared = Tag.create!(name: "shared-tag", tenant: nil)
      assert_no_difference -> { Tag.count } do
        delete admin_tag_url(shared)
      end
      assert_response :not_found
    end

    test "Italian page is in Italian, with and without tags" do
      @admin.update!(admin_locale: "it")
      get admin_tags_url
      assert_response :success
      assert_select ".empty-state", /Ancora nessuna etichetta/

      tag = @admin.tags.create!(name: "famiglia")
      get admin_tags_url
      assert_response :success
      assert_select "h1", "Etichette"
      assert_no_match(/>\s*(Tags|Name|Phrases|Contacts|Delete)\s*</, @response.body)

      delete admin_tag_url(tag)
      assert_equal "Etichetta «famiglia» eliminata.", flash[:notice]
    end

    test "unauthenticated requests redirect to login" do
      sign_out
      get admin_tags_url
      assert_redirected_to new_tenant_session_path
      tag = @admin.tags.create!(name: "family")
      delete admin_tag_url(tag)
      assert_redirected_to new_tenant_session_path
      assert Tag.exists?(tag.id)
    end

    private

    def sign_in(tenant)
      post tenant_session_url, params: {
        tenant: { email: tenant.email, password: "test-password-1234" }
      }
    end

    def sign_out
      delete destroy_tenant_session_url
    end
  end
end
