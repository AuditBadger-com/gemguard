class SpecsBaselineImporter
  class ImportError < StandardError; end

  SPEC_TYPES = {all: "specs.4.8.gz", latest: "latest_specs.4.8.gz", prerelease: "prerelease_specs.4.8.gz"}.freeze

  class << self
    def import(include_prerelease: false)
      # Validate every download before replacing any usable baseline.
      downloads = SPEC_TYPES.to_h do |type, filename|
        data = RubygemsClient.fetch_specs(type)
        raise ImportError, "Failed to download #{filename}" unless data

        specs = RubygemsClient.parse_specs(data, strict: true)
        raise ImportError, "Empty full specs baseline" if type == :all && specs.empty?
        [type, [data, specs]]
      end

      ResolverMetadataInvalidator.synchronize do
        policy = AvailabilityPolicy.new
        downloads.each do |type, (data, specs)|
          AtomicFile.write(raw_specs_path.join(SPEC_TYPES.fetch(type)), data)
          filtered = policy.filter_specs(specs)
          AtomicFile.write(filtered_specs_path.join(SPEC_TYPES.fetch(type)), RubygemsClient.encode_specs(filtered))
        end

        Setting.set(:baseline_imported_at, Time.current.iso8601)
        Setting.set(:baseline_source, "specs")
      end
      downloads.sum { |type, (_, specs)| (type == :prerelease && !include_prerelease) ? 0 : specs.size }
    rescue Zlib::Error, TypeError, ArgumentError => e
      raise ImportError, "Invalid specs baseline: #{e.message}"
    end

    def baseline_imported?
      Setting.baseline_imported?
    end

    private

    def raw_specs_path
      ProxyStorage.path("specs", "raw")
    end

    def filtered_specs_path
      ProxyStorage.path("specs")
    end
  end
end
