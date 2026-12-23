class RecordingsController < ApplicationController
  RECORDINGS_ROOT = StoragePaths::RECORDINGS
  # Same character set as TelnyxController::CALL_SID_FORMAT; admin can only serve
  # files whose name matches a Telnyx-shaped call_sid + literal .wav.
  FILENAME_FORMAT = /\A[A-Za-z0-9_:=\-]{1,256}\z/

  before_action :authenticate_tenant!

  def show
    # Tenants can only access recordings of their own calls. Super-admins
    # bypass the scope (they may impersonate any tenant for triage).
    scope = current_tenant&.super_admin? ? Call.all : current_tenant.calls
    call = scope.find(params[:id])
    return head :not_found unless call.call_sid.to_s.match?(FILENAME_FORMAT)

    path = RECORDINGS_ROOT.join("#{call.call_sid}.wav")
    if !path.exist? && call.recording_url.present?
      begin
        absolute = RecordingDownloader.fetch(call)
        call.update!(recording_local_path: absolute)
      rescue StandardError => e
        Rails.logger.warn("RecordingsController: Telnyx fallback failed for call #{call.id}: #{e.class}: #{e.message}")
        return head :not_found
      end
    end
    return head :not_found unless path.exist?

    return send_file(path, type: "audio/wav", disposition: :inline) unless params[:download] == "1"
    send_file path, type: "audio/wav", disposition: "attachment", filename: download_name(call)
  end

  private

  # Tells the calls apart by their time. No number: the file is made to be passed on.
  def download_name(call)
    locale = current_tenant.admin_locale.presence || I18n.default_locale
    time = call.created_at.in_time_zone(call.tenant.time_zone.presence || "Europe/Rome")
    "#{I18n.t("admin.calls.show.file_name", locale: locale)}-#{time.strftime("%Y-%m-%d-%H%M")}.wav"
  end

  def current_tenant
    @current_tenant ||= warden.user(:tenant)
  end
end
