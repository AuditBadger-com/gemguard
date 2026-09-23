class RegenerateFilteredSpecsJob < ApplicationJob
  queue_as :default

  # Limit to one concurrent job per spec type to avoid race conditions
  # Conflicting jobs wait; callers batch invalidations to avoid redundant work.
  limits_concurrency to: 1, key: ->(options = {}) { options[:type] || options["type"] || :all }

  SPEC_TYPES = {
    all: "specs.4.8.gz",
    latest: "latest_specs.4.8.gz",
    prerelease: "prerelease_specs.4.8.gz"
  }.freeze

  def perform(options = {})
    type = (options[:type] || options["type"] || :all).to_sym
    Rails.logger.info("RegenerateFilteredSpecsJob: Regenerating #{type} specs")

    ResolverMetadataInvalidator.synchronize do
      raw_path = raw_specs_path.join(SPEC_TYPES[type])
      unless File.exist?(raw_path)
        Rails.logger.warn("RegenerateFilteredSpecsJob: No raw specs found at #{raw_path}")
        return
      end

      raw_data = File.binread(raw_path)
      current_specs = parse_specs(raw_data)

      build_filtered_specs(type, current_specs)
      Rails.logger.info("RegenerateFilteredSpecsJob: Completed regeneration for #{type}")
    end
  end

  private

  def parse_specs(gzipped_data)
    RubygemsClient.parse_specs(gzipped_data)
  end

  def build_filtered_specs(type, current_specs)
    filtered_specs = AvailabilityPolicy.new.filter_specs(current_specs)

    removed_count = current_specs.size - filtered_specs.size
    Rails.logger.info("RegenerateFilteredSpecsJob: Filtered #{removed_count} versions from specs")

    # Build gzipped Marshal data
    filtered_data = build_gzipped_specs(filtered_specs)

    # Save filtered specs for serving
    path = filtered_specs_path.join(SPEC_TYPES[type])
    atomic_write(path, filtered_data)
    Rails.logger.info("RegenerateFilteredSpecsJob: Saved filtered specs to #{path}")
  end

  def build_gzipped_specs(specs)
    io = StringIO.new
    gz = Zlib::GzipWriter.new(io)
    gz.write(Marshal.dump(specs))
    gz.close
    io.string
  end

  def atomic_write(path, data)
    AtomicFile.write(path, data)
  end

  def raw_specs_path
    ProxyStorage.path("specs", "raw")
  end

  def filtered_specs_path
    ProxyStorage.path("specs")
  end
end
