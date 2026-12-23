module Admin
  class ContactsController < BaseController
    include SetsCallPolicy

    def index
      scope = viewing_tenant.contacts.order(last_called_at: :desc)
      scope = scope.whitelisted if params[:list] == "trusted"
      scope = scope.blacklisted if params[:list] == "blocked"
      if params[:q].present?
        like = ActiveRecord::Base.sanitize_sql_like(params[:q].to_s, "!")
        scope = scope.where("phone LIKE ? ESCAPE '!' OR name LIKE ? ESCAPE '!'", "%#{like}%", "%#{like}%")
      end
      @contacts = paginate(scope)
    end

    def show
      @contact = viewing_tenant.contacts.find(params[:id])
      @calls   = @contact.calls.recent.limit(20)
      @call_policy = CurrentCallPolicy.for(tenant: viewing_tenant, phone: @contact.phone)
    end

    def call_policy
      contact = viewing_tenant.contacts.find(params[:id])
      redirect_to admin_contact_path(contact), **call_policy_flash(set_call_policy(contact.phone))
    end

    def new
      @contact = viewing_tenant.contacts.new
    end

    def create
      @contact = viewing_tenant.contacts.new(contact_params)
      if @contact.save
        redirect_to admin_contact_path(@contact), notice: t("admin.contacts.flash.created")
      else
        render :new, status: :unprocessable_content
      end
    end

    def edit
      @contact = viewing_tenant.contacts.find(params[:id])
    end

    def update
      @contact = viewing_tenant.contacts.find(params[:id])
      # One transaction: phrases and tags are written before the contact
      # itself, and must not stay changed when the contact fails validation.
      saved = Contact.transaction do
        assign_phrase_ids(@contact)
        assign_tag_names(@contact)
        @contact.update(contact_params) || raise(ActiveRecord::Rollback)
      end
      if saved
        redirect_to admin_contact_path(@contact), notice: t("admin.contacts.flash.updated")
      else
        render :edit, status: :unprocessable_content
      end
    end

    def destroy
      contact = viewing_tenant.contacts.find(params[:id])
      contact.destroy
      redirect_to admin_contacts_path, notice: t("admin.contacts.flash.destroyed")
    end

    private

    def contact_params
      params.require(:contact).permit(:phone, :name, :notes, :language)
    end

    def assign_phrase_ids(contact)
      return unless params.dig(:contact, :phrase_ids)
      ids = Array(params[:contact][:phrase_ids]).map(&:to_i).reject(&:zero?)
      visible = Phrase.visible_to(viewing_tenant).where(id: ids).pluck(:id)
      existing = contact.persisted? ? contact.phrase_ids.sort : []
      contact.phrase_ids = visible
      # Reset cursor only when the pool actually changes so rotation
      # restarts cleanly; an unchanged submit leaves the cursor alone.
      if contact.persisted? && existing != visible.sort
        contact.update_columns(phrase_rotation_index: 0)
      end
    end

    def assign_tag_names(contact)
      return unless params.dig(:contact, :tag_names)
      Tag.assign_csv(contact, params[:contact][:tag_names], tenant: viewing_tenant)
    end
  end
end
