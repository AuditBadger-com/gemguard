class CleanupQuarantinedVersionsJob < ApplicationJob
  queue_as :low

  def perform
    deleted_count = 0

    retention_hours = [Setting.quarantine_hours, *QuarantineRule.enabled.time_based.pluck(:value).map(&:to_i)].max
    ResolverMetadataInvalidator.batch do
      QuarantinedVersion.where("first_seen_at <= ?", retention_hours.hours.ago).find_each do |quarantined_version|
        # Use destroy! so the quarantine callbacks regenerate filtered metadata.
        quarantined_version.destroy!
        deleted_count += 1
      end
    end

    if deleted_count > 0
      Rails.logger.info("CleanupQuarantinedVersionsJob: Deleted #{deleted_count} expired quarantine entries")
    end
  end
end
