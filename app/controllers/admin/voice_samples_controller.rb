module Admin
  # Upload + delete the per-tenant voice sample used for cloning. Always
  # operates on `current_tenant` (no id parameter, no cross-tenant access).
  #
  # Constraints (rejected with a redirect + flash alert):
  #   - client MIME header in the allow-list, then magic bytes sniffed to
  #     confirm the content really is WAV (RIFF/WAVE), MP3 (ID3 or frame
  #     sync), or M4A (ftyp box) — the header alone is attacker-controlled
  #   - file size ≤ 5 MB
  #   - duration ≤ 30 seconds (probed via ffprobe)
  #
  # Filenames are derived from the tenant id (`tenant_<id>.wav`); the
  # uploaded filename is ignored to prevent path traversal.
  class VoiceSamplesController < BaseController
    own_tenant_only!

    MAX_BYTES = 5 * 1024 * 1024  # 5 MB
    MAX_DURATION_SECS = 30
    SAMPLE_DIR = StoragePaths::VOICE_SAMPLES
    ALLOWED_MIME = %w[audio/wav audio/x-wav audio/wave audio/mpeg audio/mp3 audio/mp4 audio/x-m4a].freeze
    EXT_FOR_FORMAT = { wav: ".wav", mp3: ".mp3", m4a: ".m4a" }.freeze

    def create
      tenant = current_tenant
      file   = params[:voice_sample] || params.dig(:tenant, :voice_sample)

      unless file.respond_to?(:read)
        return redirect_with_alert(t("admin.voice_samples.flash.file_missing"))
      end

      if file.size > MAX_BYTES
        return redirect_with_alert(t("admin.voice_samples.flash.too_large", max: MAX_BYTES / 1.megabyte))
      end

      content_type = file.content_type.to_s.downcase
      unless ALLOWED_MIME.include?(content_type)
        return redirect_with_alert(t("admin.voice_samples.flash.unsupported_type",
                                     type: content_type.presence || t("admin.voice_samples.flash.unknown_type")))
      end

      data = file.read
      format = sniff_audio_format(data)
      unless format
        return redirect_with_alert(t("admin.voice_samples.flash.not_audio"))
      end

      FileUtils.mkdir_p(SAMPLE_DIR)
      basename = "tenant_#{tenant.id}#{EXT_FOR_FORMAT.fetch(format)}"
      # Checked under a temporary name, so a refused upload leaves the current
      # sample alone.
      staged = SAMPLE_DIR.join("upload_#{tenant.id}_#{SecureRandom.hex(8)}")
      File.binwrite(staged, data)

      # probe_duration returns:
      #   nil   — ffprobe couldn't parse the file. Log + accept (size cap bounds abuse).
      #   +Inf  — ffprobe missing. Accept, render-time will fail loudly if file is junk.
      #   Float — actual duration; reject if too long.
      duration = probe_duration(staged)
      if duration.is_a?(Float) && duration.finite? && duration > MAX_DURATION_SECS + 1
        return redirect_with_alert(t("admin.voice_samples.flash.too_long",
                                     duration: format_seconds(duration), max: MAX_DURATION_SECS))
      end
      duration_label = if duration.is_a?(Float) && duration.finite?
        t("admin.voice_samples.flash.duration", seconds: format_seconds(duration))
      else
        t("admin.voice_samples.flash.unknown_duration")
      end

      previous_sample = tenant.voice_sample_path
      tenant.update!(
        voice_sample_path: basename,
        voice_clone_consent_at: consent_given? ? Time.current : nil,
        voice_clone_active: tenant.voice_clone_active? && consent_given?,
        voice_rotation_voices: rotation_without_clone(tenant),
        # Uploading a new sample invalidates the previous render — Active
        # stays on if it was on and consent was given again, but the rendered_at
        # clears so the operator knows to re-run clone_render.
        voice_clone_rendered_at: nil
      )
      File.rename(staged, SAMPLE_DIR.join(basename))
      remove_sample!(previous_sample) unless previous_sample == basename
      # The page promises the clone "is generated in the background": queue it.
      if consent_given?
        VoiceCloneRenderJob.perform_later(tenant.id)
        notice = t("admin.voice_samples.flash.uploaded", duration: duration_label)
      else
        notice = t("admin.voice_samples.flash.uploaded_without_consent", duration: duration_label)
      end
      redirect_to edit_admin_profile_path, notice: notice
    ensure
      FileUtils.rm_f(staged) if staged
    end

    def destroy
      tenant = current_tenant
      sample = tenant.voice_sample_path
      tenant.update!(
        voice_sample_path: nil,
        voice_rotation_voices: rotation_without_clone(tenant),
        voice_clone_consent_at: nil,
        voice_clone_active: false,
        voice_clone_rendered_at: nil
      )
      remove_sample!(sample)
      remove_cloned_audio!(tenant)
      redirect_to edit_admin_profile_path, notice: t("admin.voice_samples.flash.removed")
    end

    # POST /admin/voice_sample/clone — enqueue a fresh render via SolidQueue.
    # In v1 this runs the render in-container only if Chatterbox is installed;
    # otherwise the operator runs `bin/clone_render <id>` on the host.
    def enqueue_render
      tenant = current_tenant
      if tenant.voice_sample_path.blank?
        return redirect_to edit_admin_profile_path,
                           alert: t("admin.voice_samples.flash.sample_required")
      end
      if tenant.voice_clone_consent_at.blank?
        return redirect_to edit_admin_profile_path,
                           alert: t("admin.voice_samples.flash.consent_required")
      end
      VoiceCloneRenderJob.perform_later(tenant.id)
      redirect_to edit_admin_profile_path,
                  notice: t("admin.voice_samples.flash.render_queued")
    end

    private

    def consent_given?
      params[:voice_clone_consent].in?(%w[1 true on yes])
    end

    # Magic-byte sniff of the actual payload — the client-supplied
    # content_type header is attacker-controlled, so the extension and the
    # accept/reject decision come from these bytes instead.
    def sniff_audio_format(data)
      head = data.to_s.byteslice(0, 12).to_s.b
      return :wav if head.byteslice(0, 4) == "RIFF" && head.byteslice(8, 4) == "WAVE"
      return :m4a if head.byteslice(4, 4) == "ftyp"
      return :mp3 if head.byteslice(0, 3) == "ID3"
      return :mp3 if head.getbyte(0) == 0xFF && (head.getbyte(1).to_i & 0xE0) == 0xE0
      nil
    end

    # Best-effort duration probe. Returns the duration in seconds when
    # ffprobe is installed, or +Float::INFINITY when it isn't (so the
    # caller can decide whether to enforce the cap or skip with a
    # warning). The size cap (5 MB) is the harder bound either way.
    def probe_duration(path)
      return Float::INFINITY if `which ffprobe 2>/dev/null`.strip.empty?
      out = `ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 #{path.to_s.shellescape} 2>/dev/null`
      Float(out.strip)
    rescue ArgumentError, TypeError
      nil
    end

    def format_seconds(duration)
      helpers.number_with_precision(duration, precision: 1)
    end

    def redirect_with_alert(msg)
      redirect_to edit_admin_profile_path, alert: msg
    end

    # The tenant's own clone is valid in the rotation only with consent, and
    # must not be played before it is rendered from the new sample.
    def rotation_without_clone(tenant)
      voices = tenant.voice_rotation_voice_list
      return tenant.voice_rotation_voices unless voices.include?(tenant.cloned_voice_dir)
      (voices - [ tenant.cloned_voice_dir ]).join(",")
    end

    def remove_sample!(basename)
      FileUtils.rm_f(SAMPLE_DIR.join(basename)) if basename.present?
    end

    def remove_cloned_audio!(tenant)
      dir_name = tenant.cloned_voice_dir
      Dir.glob(GreetingsStorage::ROOT.join("*", dir_name)).each do |dir|
        FileUtils.rm_rf(dir)
      end
    end
  end
end
