class GemVersion < ApplicationRecord
  belongs_to :gem_package

  enum :status, {quarantined: 0, approved: 1, blocked: 2}

  validates :version, presence: true
  validates :platform, presence: true
  validates :first_seen_at, presence: true
  validates :version, uniqueness: {scope: [:gem_package_id, :platform]}

  # A quarantined status alone is not enough for resolver filtering. We also
  # persist a QuarantinedVersion row because that table is what filtered specs
  # and compact index generation consult.
  after_commit :ensure_quarantined_version_exists, on: [:create, :update], if: :quarantined?
  after_commit :refresh_resolver_metadata, if: -> { saved_change_to_explicitly_approved? || (saved_change_to_status? && !saved_change_to_id?) || blocked? }

  scope :cached, -> { where.not(cached_at: nil) }

  delegate :name, to: :gem_package, prefix: :gem

  def full_name
    (platform == "ruby") ? "#{gem_name}-#{version}" : "#{gem_name}-#{version}-#{platform}"
  end

  def to_s
    version
  end

  def gem_file_name
    "#{full_name}.gem"
  end

  def gemspec_file_name
    "#{full_name}.gemspec.rz"
  end

  def cached?
    cached_at.present?
  end

  def available?
    !blocked? && !actively_quarantined?
  end

  def actively_quarantined?
    !blocked? && AvailabilityPolicy.new.excluded?(gem_name, version, platform, record: self)
  end

  def approve!
    ResolverMetadataInvalidator.batch do
      transaction do
        update!(status: :approved, explicitly_approved: true)
        QuarantinedVersion.where(name: gem_name, version: version, platform: platform).destroy_all
      end
    end
  end

  def block!
    ResolverMetadataInvalidator.batch do
      update!(status: :blocked, explicitly_approved: false)
      QuarantinedVersion.find_or_create_by!(name: gem_name, version: version, platform: platform) do |record|
        record.first_seen_at = Time.current
      end
    end
  end

  private

  def refresh_resolver_metadata
    ResolverMetadataInvalidator.refresh!(gem_names: [gem_name])
  end

  def ensure_quarantined_version_exists
    QuarantinedVersion.find_or_create_by!(
      name: gem_name,
      version: version,
      platform: platform
    ) do |qv|
      qv.first_seen_at = first_seen_at || Time.current
    end
  rescue ActiveRecord::RecordNotUnique
    # Already exists
  end
end
