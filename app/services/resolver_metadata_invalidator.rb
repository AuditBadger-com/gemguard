class ResolverMetadataInvalidator
  SPEC_FILES = %w[specs.4.8.gz latest_specs.4.8.gz prerelease_specs.4.8.gz].freeze

  def self.batch
    return yield if ActiveSupport::IsolatedExecutionState[:gemguard_invalidations]

    changes = {names: Set.new, all: false, changed: false}
    ActiveSupport::IsolatedExecutionState[:gemguard_invalidations] = changes
    begin
      yield
    ensure
      ActiveSupport::IsolatedExecutionState.delete(:gemguard_invalidations)
      refresh!(gem_names: changes[:all] ? nil : changes[:names].to_a) if changes[:changed]
    end
  end

  def self.refresh!(gem_names: nil)
    if (changes = ActiveSupport::IsolatedExecutionState[:gemguard_invalidations])
      changes[:changed] = true
      changes[:all] ||= gem_names.nil?
      changes[:names].merge(Array(gem_names))
      return
    end

    invalidate!(gem_names: gem_names)
    %i[all latest prerelease].each { |type| RegenerateFilteredSpecsJob.perform_later(type: type) }
    SyncCompactIndexJob.perform_later(type: :versions)
  end

  def self.invalidate!(gem_names: nil, legacy: true, compact: true)
    synchronize { invalidate_files(gem_names: gem_names, legacy: legacy, compact: compact) }
  end

  def self.synchronize(&block)
    AtomicFile.lock(ProxyStorage.path("resolver-metadata"), &block)
  end

  def self.invalidate_files(gem_names:, legacy:, compact:)
    if legacy
      SPEC_FILES.each { |name| FileUtils.rm_f(ProxyStorage.path("specs", name)) }
    end
    return unless compact

    FileUtils.rm_f(CompactIndexService.storage_path.join("versions"))
    paths = if gem_names.nil?
      Dir.glob(CompactIndexService.storage_path.join("info", "*"))
    else
      Array(gem_names).compact_blank.flat_map do |name|
        path = CompactIndexService.storage_path.join("info", name)
        [path, "#{path}.etag"]
      end
    end
    paths.each { |path| FileUtils.rm_f(path) }
  end
end
