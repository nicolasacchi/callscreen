require "test_helper"

module Admin
  class RulesControllerTest < ActionDispatch::IntegrationTest
    setup do
      @admin = tenants(:default)
      @admin.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      @other = tenants(:other)
      @other.update!(password: "test-password-1234", password_confirmation: "test-password-1234")
      sign_in @admin
    end

    test "index lists rules ordered by priority descending" do
      low  = @admin.rules.create!(rule_type: :prefix, action: :block, value: "+1111", priority: 1,   description: "low-priority")
      high = @admin.rules.create!(rule_type: :prefix, action: :block, value: "+2222", priority: 500, description: "high-priority")
      get admin_rules_url
      assert_response :success
      assert_operator @response.body.index("high-priority"), :<, @response.body.index("low-priority")
      assert_operator @response.body.index("Block Italian premium-rate numbers"), :<, @response.body.index("low-priority")
    end

    test "new renders the form" do
      get new_admin_rule_url
      assert_response :success
      assert_match(/<form/, @response.body)
    end

    test "create with a bogus rule_type renders 422 instead of raising ArgumentError" do
      assert_no_difference -> { Rule.count } do
        post admin_rules_url, params: {
          rule: { rule_type: "bogus", action: "block", value: "+39899" }
        }
      end
      assert_response :unprocessable_content
      assert_match(/is not a valid rule_type/, @response.body)
    end

    test "create with a bogus action renders 422 instead of raising ArgumentError" do
      assert_no_difference -> { Rule.count } do
        post admin_rules_url, params: {
          rule: { rule_type: "prefix", action: "bogus", value: "+39899" }
        }
      end
      assert_response :unprocessable_content
      assert_match(/is not a valid action/, @response.body)
    end

    test "update with a bogus rule_type renders 422 and keeps the old values" do
      rule = rules(:block_premium)
      patch admin_rule_url(rule), params: {
        rule: { rule_type: "bogus", action: "allow", priority: "1" }
      }
      assert_response :unprocessable_content
      rule.reload
      assert rule.prefix?
      assert rule.action_block?
      assert_equal 100, rule.priority
    end

    test "update with a bogus action renders 422 and keeps the old values" do
      rule = rules(:block_premium)
      patch admin_rule_url(rule), params: {
        rule: { action: "bogus" }
      }
      assert_response :unprocessable_content
      assert rule.reload.action_block?
    end

    test "create persists a prefix rule" do
      assert_difference -> { @admin.rules.count }, 1 do
        post admin_rules_url, params: {
          rule: { rule_type: "prefix", action: "block", value: "+39899", priority: "10", description: "premium" }
        }
      end
      assert_redirected_to admin_rules_path
      rule = @admin.rules.order(:created_at).last
      assert_equal "prefix", rule.rule_type
      assert rule.action_block?
      assert_equal "+39899", rule.value
      assert rule.active
    end

    test "create persists a keyword rule" do
      assert_difference -> { @admin.rules.count }, 1 do
        post admin_rules_url, params: {
          rule: { rule_type: "keyword", action: "block", value: "warranty" }
        }
      end
      assert_redirected_to admin_rules_path
      assert @admin.rules.order(:created_at).last.keyword?
    end

    test "create persists a valid regex rule" do
      assert_difference -> { @admin.rules.count }, 1 do
        post admin_rules_url, params: {
          rule: { rule_type: "regex", action: "allow", value: "\\A\\+39800", active: "1" }
        }
      end
      assert_redirected_to admin_rules_path
      rule = @admin.rules.order(:created_at).last
      assert rule.regex?
      assert rule.action_allow?
    end

    test "create with a blank value renders 422 and persists nothing" do
      assert_no_difference -> { Rule.count } do
        post admin_rules_url, params: {
          rule: { rule_type: "prefix", action: "block", value: "" }
        }
      end
      assert_response :unprocessable_content
    end

    test "create with a malformed regex renders 422 and persists nothing" do
      assert_no_difference -> { Rule.count } do
        post admin_rules_url, params: {
          rule: { rule_type: "regex", action: "block", value: "(unclosed[" }
        }
      end
      assert_response :unprocessable_content
      assert_match(/not a valid regex/, @response.body)
    end

    test "create as super-admin with ?tenant_id= writes the rule onto that tenant" do
      assert_difference -> { @other.rules.count }, 1 do
        post admin_rules_url(tenant_id: @other.id), params: {
          rule: { rule_type: "prefix", action: "block", value: "+7777" }
        }
      end
      assert_no_difference -> { @admin.rules.count } do
        post admin_rules_url(tenant_id: @other.id), params: {
          rule: { rule_type: "prefix", action: "block", value: "+8888" }
        }
      end
    end

    test "non-super-admin with ?tenant_id= cannot write onto another tenant" do
      sign_out
      sign_in @other
      assert_no_difference -> { @admin.rules.count } do
        post admin_rules_url(tenant_id: @admin.id), params: {
          rule: { rule_type: "prefix", action: "block", value: "+6666" }
        }
      end
      assert_difference -> { @other.rules.count }, 1 do
        post admin_rules_url(tenant_id: @admin.id), params: {
          rule: { rule_type: "prefix", action: "block", value: "+5555" }
        }
      end
    end

    test "edit renders for an own rule" do
      get edit_admin_rule_url(rules(:block_premium))
      assert_response :success
    end

    test "update mutates priority, action and active flag" do
      rule = rules(:block_premium)
      patch admin_rule_url(rule), params: {
        rule: { rule_type: "prefix", action: "allow", value: "+39899", priority: "999", active: "0" }
      }
      assert_redirected_to admin_rules_path
      rule.reload
      assert rule.action_allow?
      assert_equal 999, rule.priority
      assert_not rule.active
    end

    test "update with a malformed regex renders 422 and keeps the old value" do
      rule = @admin.rules.create!(rule_type: :prefix, action: :block, value: "+1234")
      patch admin_rule_url(rule), params: {
        rule: { rule_type: "regex", action: "block", value: "*+?" }
      }
      assert_response :unprocessable_content
      assert_equal "+1234", rule.reload.value
      assert rule.prefix?
    end

    test "update of another tenant's rule is not found for non-super-admin" do
      sign_out
      sign_in @other
      foreign = rules(:block_premium)
      patch admin_rule_url(foreign), params: { rule: { value: "+0000" } }
      assert_response :not_found
      assert_not_equal "+0000", foreign.reload.value
    end

    test "edit of another tenant's rule is not found for non-super-admin" do
      sign_out
      sign_in @other
      get edit_admin_rule_url(rules(:block_premium))
      assert_response :not_found
    end

    test "destroy removes the rule and redirects" do
      rule = rules(:block_premium)
      assert_difference -> { Rule.count }, -1 do
        delete admin_rule_url(rule)
      end
      assert_redirected_to admin_rules_path
      assert_match(/Rule deleted/, flash[:notice])
    end

    test "destroy of another tenant's rule is not found for non-super-admin" do
      sign_out
      sign_in @other
      assert_no_difference -> { Rule.count } do
        delete admin_rule_url(rules(:block_premium))
      end
      assert_response :not_found
    end

    test "Italian pages are in Italian" do
      @admin.update!(admin_locale: "it")

      get admin_rules_url
      assert_response :success
      assert_select "h1", "Regole"
      assert_select "td", "prefisso"
      assert_no_match(/>\s*(Rules|New Rule|Type|Value|Action|Active|Priority|Hits|Description|Edit|Delete)\s*</, @response.body)

      get new_admin_rule_url
      assert_response :success
      assert_select "h1", "Nuova regola"
      assert_select "input[type=submit][value='Crea regola']"
      assert_no_match(/>\s*(New Rule|Type|Action|Description|Active|Prefix|Allow|Block|Cancel)\s*</, @response.body)

      get edit_admin_rule_url(rules(:block_premium))
      assert_response :success
      assert_select "h1", "Modifica regola"
      assert_select "input[type=submit][value='Aggiorna regola']"

      @admin.rules.destroy_all
      get admin_rules_url
      assert_response :success
      assert_select ".empty-state", /Ancora nessuna regola/
    end

    test "unauthenticated requests redirect to login" do
      sign_out
      get admin_rules_url
      assert_redirected_to new_tenant_session_path
      post admin_rules_url, params: { rule: { rule_type: "prefix", action: "block", value: "+1" } }
      assert_redirected_to new_tenant_session_path
      delete admin_rule_url(rules(:block_premium))
      assert_redirected_to new_tenant_session_path
      assert Rule.exists?(rules(:block_premium).id)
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
