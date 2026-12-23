module Admin
  # CRUD over user-authored Phrase rows. System phrases (tenant_id: nil)
  # are visible-only here — never editable or deletable from the tenant
  # UI. Operator-only edits live in v1.5.
  class PhrasesController < BaseController
    before_action :load_phrase, only: [ :edit, :update, :destroy, :show, :rerender ]

    def index
      # Shared (tenant_id: nil) + own rows, as one indexed predicate — reuses
      # the existing scope instead of plucking ids into an IN list (PERF-4).
      scope  = Phrase.visible_to(viewing_tenant)
      scope  = scope.where(time_of_day: params[:tod])      if params[:tod].present?
      scope  = scope.where(day_of_week: params[:dow])      if params[:dow].present?
      scope  = scope.where(render_status: params[:status]) if params[:status].present?
      scope  = scope.joins(:phrase_tags).where(phrase_tags: { tag_id: params[:tag_id] }).distinct if params[:tag_id].present?
      @phrases = paginate(scope.order(:tenant_id, :slug))
      @tags    = Tag.for_tenant(viewing_tenant).order(:name)
    end

    def show; end

    def new
      @phrase = viewing_tenant.phrases.new(time_of_day: "any", kind: "user")
    end

    def edit; end

    def create
      @phrase = viewing_tenant.phrases.new(phrase_params.merge(kind: "user"))
      if save_with_tags
        audit("phrase_create", @phrase, slug: @phrase.slug)
        redirect_to admin_phrase_path(@phrase), notice: t(".done")
      else
        render :new, status: :unprocessable_content
      end
    end

    def update
      @phrase.assign_attributes(phrase_params)
      if save_with_tags
        audit("phrase_update", @phrase, slug: @phrase.slug)
        redirect_to admin_phrase_path(@phrase), notice: t(".done")
      else
        render :edit, status: :unprocessable_content
      end
    end

    def destroy
      @phrase.destroy
      audit("phrase_destroy", @phrase, slug: @phrase.slug)
      redirect_to admin_phrases_path, notice: t(".done")
    end

    def rerender
      # A phrase with audio stays in use while the job renders it again.
      @phrase.update!(render_status: "pending", last_render_error: nil) unless @phrase.render_status == "rendered"
      PhraseRenderJob.perform_later(@phrase.id)
      redirect_to admin_phrases_path, notice: t(".done")
    end

    private

    def load_phrase
      # Tenants can read any phrase visible to them, but only mutate
      # their own (kind: "user", tenant_id: tenant.id).
      action = action_name.to_s
      writeable = %w[edit update destroy rerender].include?(action)
      scope = writeable ? viewing_tenant.phrases.where(kind: "user")
                        : Phrase.visible_to(viewing_tenant)
      @phrase = scope.find(params[:id])
    end

    def phrase_params
      permitted = %i[label text_it text_en time_of_day day_of_week]
      # The slug names the audio files on disk: fixed once the phrase exists.
      permitted << :slug if action_name == "create"
      params.require(:phrase).permit(*permitted)
    end

    # Tags are written only once the phrase is valid; until then the form shows
    # the typed text from @tag_names.
    def save_with_tags
      @tag_names = params[:phrase][:tag_names]
      Phrase.transaction do
        saved = @phrase.save
        Tag.assign_csv(@phrase, @tag_names, tenant: viewing_tenant) if saved && @tag_names
        saved
      end
    end

    def audit(action_name, subject, metadata = {})
      AuditLog.record(action: action_name, subject: subject,
                      tenant: viewing_tenant, actor: current_tenant, **metadata)
    end
  end
end
