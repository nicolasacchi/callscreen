module Admin
  class RulesController < BaseController
    def index
      @rules = viewing_tenant.rules.order(priority: :desc, created_at: :desc)
    end

    def new
      @rule = viewing_tenant.rules.new
    end

    def create
      @rule = viewing_tenant.rules.new
      if assign_rule_params && @rule.save
        redirect_to admin_rules_path, notice: t(".done")
      else
        render :new, status: :unprocessable_content
      end
    end

    def edit
      @rule = viewing_tenant.rules.find(params[:id])
    end

    def update
      @rule = viewing_tenant.rules.find(params[:id])
      if assign_rule_params && @rule.save
        redirect_to admin_rules_path, notice: t(".done")
      else
        render :edit, status: :unprocessable_content
      end
    end

    def destroy
      viewing_tenant.rules.find(params[:id]).destroy
      redirect_to admin_rules_path, notice: t(".done")
    end

    private

    # Returns false when an enum attribute (rule_type/action) got an unknown
    # value: Rails enums raise ArgumentError at assignment time rather than
    # failing validation, which would otherwise surface as a 500.
    def assign_rule_params
      @rule.assign_attributes(rule_params)
      true
    rescue ArgumentError => e
      @rule.errors.add(:base, e.message)
      false
    end

    def rule_params
      params.require(:rule).permit(:rule_type, :value, :action, :active, :priority, :description)
    end
  end
end
