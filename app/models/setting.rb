class Setting < ApplicationRecord
  DEFAULTS = {
    "quarantine_hours" => 72,
    "sync_interval_minutes" => 5,
    "cache_gems" => true,
    "upstream_source" => "https://rubygems.org",
    "baseline_url" => "https://gemguard.example.com/baseline.csv.gz",
    "baseline_imported_at" => nil
  }.freeze

  validates :key, presence: true, uniqueness: true
  validates :value_type, inclusion: {in: %w[string integer boolean json]}
  validate :valid_proxy_setting
  after_commit :refresh_policy, if: -> { key == "quarantine_hours" && saved_change_to_value? }

  def typed_value
    case value_type
    when "integer" then value.to_i
    when "boolean" then value == "true"
    when "json" then JSON.parse(value)
    else value
    end
  end

  def typed_value=(new_value)
    self.value = (new_value.is_a?(Hash) || new_value.is_a?(Array)) ? new_value.to_json : new_value.to_s
  end

  private

  def valid_proxy_setting
    if key == "quarantine_hours"
      errors.add(:value, "must be a whole number between 0 and 8760") unless /\A\d+\z/.match?(value.to_s) && value.to_i.between?(0, 8760)
    elsif key == "upstream_source"
      uri = URI.parse(value.to_s)
      unless %w[http https].include?(uri.scheme) && uri.host.present? && uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
        errors.add(:value, "must be an HTTP(S) URL without credentials, a query, or fragment")
      end
      previous = value_in_database || DEFAULTS["upstream_source"]
      if value != previous && (Setting.baseline_imported? || GemVersion.exists? || QuarantinedVersion.exists?)
        errors.add(:value, "cannot change upstream after importing data; use a fresh instance for a different source")
      end
    end
  rescue URI::InvalidURIError
    errors.add(:value, "must be a valid HTTP(S) URL")
  end

  def refresh_policy
    ResolverMetadataInvalidator.refresh!
  end

  public

  class << self
    def get(key)
      setting = find_by(key: key)
      setting ? setting.typed_value : DEFAULTS[key.to_s]
    end

    def set(key, value, value_type: nil)
      setting = find_or_initialize_by(key: key)
      setting.value_type = value_type || infer_type(value)
      setting.typed_value = value
      setting.save!
      setting.typed_value
    end

    def quarantine_hours
      get("quarantine_hours")
    end

    def quarantine_period
      quarantine_hours.hours
    end

    def sync_interval_minutes
      get("sync_interval_minutes")
    end

    def cache_gems?
      get("cache_gems")
    end

    def upstream_source
      get("upstream_source")
    end

    def baseline_url
      get("baseline_url")
    end

    def baseline_imported_at
      value = get("baseline_imported_at")
      value.present? ? Time.parse(value) : nil
    end

    def baseline_imported?
      baseline_imported_at.present?
    end

    private

    def infer_type(value)
      case value
      when Integer then "integer"
      when TrueClass, FalseClass then "boolean"
      when Hash, Array then "json"
      else "string"
      end
    end
  end
end
