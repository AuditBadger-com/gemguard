class AvailabilityPolicy
  def initialize
    @now = Time.current
    @quarantine_hours = Setting.quarantine_hours
    @rules = QuarantineRule.enabled.includes(:gem_package).to_a
    @versions = GemVersion.includes(:gem_package).to_a.index_by { |v| [v.gem_name, v.version, v.platform] }
    @discoveries = QuarantinedVersion.pluck(:name, :version, :platform, :first_seen_at)
      .to_h { |name, version, platform, seen| [[name, version, platform], seen] }
  end

  def excluded?(name, version, platform = "ruby", record: nil)
    key = [name, version.to_s, platform.to_s.presence || "ruby"]
    record ||= @versions[key]
    return true if record&.blocked?
    return false if record&.explicitly_approved?

    discovered_at = @discoveries[key]
    return true if discovered_at && discovered_at > @now - @quarantine_hours.hours
    return true if record&.quarantined? && record.published_at && record.published_at > @now - @quarantine_hours.hours

    @rules.any? do |rule|
      next false unless rule.global? || rule.gem_package.name == name

      rule.matches?(version.to_s, discovered_at || record&.first_seen_at, now: @now)
    end
  end

  def filter_specs(specs)
    specs.reject { |name, version, platform| excluded?(name, version, platform) }
  end
end
