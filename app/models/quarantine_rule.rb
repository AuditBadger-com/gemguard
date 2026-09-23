class QuarantineRule < ApplicationRecord
  belongs_to :gem_package, optional: true

  enum :rule_type, {time_based: 0, version_pattern: 1, manual: 2}

  validates :rule_type, presence: true
  validate :valid_value
  after_commit -> { ResolverMetadataInvalidator.refresh! }

  scope :enabled, -> { where(enabled: true) }
  scope :global, -> { where(gem_package_id: nil) }
  scope :for_gem, ->(gem_package) { where(gem_package: gem_package).or(global) }

  def global?
    gem_package_id.nil?
  end

  def applies_to?(gem_version)
    return false unless enabled?
    return false if gem_package_id.present? && gem_package_id != gem_version.gem_package_id

    matches?(gem_version.version, gem_version.first_seen_at)
  end

  def matches?(version, first_seen_at, now: Time.current)
    case rule_type
    when "time_based"
      first_seen_at && first_seen_at > now - value.to_i.hours
    when "version_pattern"
      Regexp.new(value, timeout: 0.05).match?(version)
    when "manual"
      true
    end
  rescue RegexpError
    true # Invalid legacy rules fail closed until corrected.
  end

  private

  def valid_value
    if time_based?
      errors.add(:value, "must be a whole number of hours between 0 and 8760") unless /\A\d+\z/.match?(value.to_s) && value.to_i.between?(0, 8760)
    elsif version_pattern?
      errors.add(:value, "must be present") if value.blank?
      Regexp.new(value.to_s, timeout: 0.05)
    end
  rescue RegexpError
    errors.add(:value, "must be a valid regular expression")
  end
end
