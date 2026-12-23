module Admin
  class RecordingsController < BaseController
    def index
      # A call whose audio retention already deleted keeps its recording_url;
      # listing it would show a player that can only fail.
      scope = viewing_tenant.calls
                            .where("recording_local_path IS NOT NULL OR (recording_url IS NOT NULL AND created_at > ?)",
                                   Setting.recording_retention.ago)
                            .recent
                            .includes(:contact)
      @calls = paginate(scope)
    end
  end
end
