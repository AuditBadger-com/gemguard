module Admin
  class SettingsController < BaseController
    def show
      @settings = {
        quarantine_hours: Setting.quarantine_hours,
        cache_gems: Setting.cache_gems?,
        upstream_source: Setting.upstream_source
      }
    end

    def update
      Setting.transaction do
        if params[:quarantine_hours].present?
          Setting.set(:quarantine_hours, params[:quarantine_hours], value_type: "integer")
        end

        if params.key?(:cache_gems)
          Setting.set(:cache_gems, params[:cache_gems] == "1")
        end

        if params[:upstream_source].present?
          Setting.set(:upstream_source, params[:upstream_source].delete_suffix("/"))
        end
      end
      AuditLog.log_admin(action: "settings_update", gem_name: "settings", request: request)

      redirect_to admin_settings_path, notice: "Settings updated successfully."
    rescue ActiveRecord::RecordInvalid => e
      redirect_to admin_settings_path, alert: e.record.errors.full_messages.to_sentence
    end

    def import_baseline
      if params[:source].present? && params[:source] != "specs"
        redirect_to admin_settings_path, alert: "Only specs baseline imports are supported."
        return
      end
      if Setting.baseline_imported?
        redirect_to admin_settings_path, alert: "Baseline already imported."
        return
      end

      include_prerelease = params[:include_prerelease] == "1"
      ImportSpecsBaselineJob.perform_later(include_prerelease: include_prerelease)
      AuditLog.log_admin(action: "baseline_import", gem_name: "baseline", request: request)
      redirect_to admin_settings_path, notice: "Baseline import started. This may take 2-5 minutes."
    end

    def import_lockfile
      unless params[:lockfile].present?
        redirect_to admin_settings_path, alert: "Please select a Gemfile.lock file."
        return
      end

      content = params[:lockfile].read
      result = LockfileImporter.import(content)
      AuditLog.log_admin(action: "lockfile_import", gem_name: "lockfile", version: result.imported.to_s, request: request)

      message = "Imported #{result.imported} gems (#{result.existing} already existed). "
      message += "Refreshing #{result.queued} gems in background to detect newer versions."

      redirect_to admin_settings_path, notice: message
    end
  end
end
