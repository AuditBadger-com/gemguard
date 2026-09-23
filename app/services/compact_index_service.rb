class CompactIndexService
  LEGACY_SPEC_FILES = %w[specs.4.8.gz latest_specs.4.8.gz prerelease_specs.4.8.gz].freeze

  class << self
    def sync_versions
      new.sync_versions
    end

    def sync_info(gem_name)
      new.sync_info(gem_name)
    end

    def regenerate_info(gem_name)
      new.regenerate_info(gem_name)
    end

    def sync_names
      new.sync_names
    end

    def regenerate_versions
      new.regenerate_versions
    end

    def storage_path
      ProxyStorage.path("compact_index")
    end

    def raw_storage_path
      ProxyStorage.path("compact_index", "raw")
    end
  end

  def sync_versions
    upstream_url = "#{Setting.upstream_source}/versions"
    response = fetch_with_etag(upstream_url, raw_versions_path)

    return regenerate_versions unless response

    ResolverMetadataInvalidator.synchronize do
      @policy = nil
      if response.is_a?(String)
        validate_index!(response)
        track_new_versions_from_compact_index(response, previous_versions_entries)
        write_file(raw_versions_path, response)
        write_file(versions_path, filter_versions(response))
      elsif File.exist?(raw_versions_path)
        write_file(versions_path, filter_versions(File.read(raw_versions_path)))
        FileUtils.touch(raw_versions_path)
      else
        return false
      end
    end

    true
  rescue => e
    Rails.logger.error("CompactIndexService#sync_versions failed: #{e.message}")
    false
  end

  def regenerate_versions
    return false unless File.exist?(raw_versions_path)

    ResolverMetadataInvalidator.synchronize do
      @policy = nil
      raw_content = File.read(raw_versions_path)
      write_file(versions_path, filter_versions(raw_content))
    end

    Rails.logger.info("CompactIndexService: Regenerated versions from raw cache")
    true
  rescue => e
    Rails.logger.error("CompactIndexService#regenerate_versions failed: #{e.message}")
    false
  end

  def sync_info(gem_name)
    # A warm versions snapshot is shared by all per-gem requests.
    unless File.exist?(raw_versions_path) && File.mtime(raw_versions_path) > Setting.sync_interval_minutes.minutes.ago
      return false unless sync_versions || File.exist?(raw_versions_path)
    end

    upstream_url = "#{Setting.upstream_source}/info/#{gem_name}"
    info_file_path = info_path(gem_name)
    raw_info_file_path = raw_info_path(gem_name)

    response = fetch_with_etag(upstream_url, raw_info_file_path)

    unless response
      return regenerate_info(gem_name) && :stale
    end

    ResolverMetadataInvalidator.synchronize do
      @policy = nil
      if response.is_a?(String)
        validate_index!(response)
        write_file(raw_info_file_path, response)
        write_file(info_file_path, filter_info(gem_name, response))
      elsif File.exist?(raw_info_file_path)
        write_file(info_file_path, filter_info(gem_name, File.read(raw_info_file_path)))
      else
        return false
      end
    end

    true
  rescue => e
    Rails.logger.error("CompactIndexService#sync_info(#{gem_name}) failed: #{e.message}")
    regenerate_info(gem_name) && :stale
  end

  def regenerate_info(gem_name)
    path = raw_info_path(gem_name)
    return false unless File.file?(path)

    ResolverMetadataInvalidator.synchronize do
      @policy = nil
      write_file(info_path(gem_name), filter_info(gem_name, File.read(path)))
    end
    true
  end

  def sync_names
    upstream_url = "#{Setting.upstream_source}/names"

    response = HTTParty.get(upstream_url, timeout: 60)
    return false unless response.success?

    # Names file doesn't need filtering - just gem names
    write_file(names_path, response.body)
    true
  rescue => e
    Rails.logger.error("CompactIndexService#sync_names failed: #{e.message}")
    false
  end

  private

  def fetch_with_etag(url, local_path)
    headers = {}

    if File.exist?(local_path)
      headers["If-None-Match"] = %("#{Digest::MD5.file(local_path).hexdigest}")
    end

    response = HTTParty.get(url, headers: headers, timeout: 120)

    if response.code == 304
      :not_modified
    elsif response.success?
      response.body
    else
      Rails.logger.warn("Compact index fetch failed: #{url} returned #{response.code}")
      nil
    end
  end

  def validate_index!(content)
    raise ArgumentError, "Invalid compact index" unless content.lines.any? { |line| line.strip == "---" }
  end

  def policy
    @policy ||= AvailabilityPolicy.new
  end

  def filter_versions(content)
    lines = content.lines
    header_end = lines.index { |line| line.strip == "---" }
    header = header_end ? lines[0..header_end].join : ""
    entries = {}
    body_lines(content).each do |line|
      name, tokens, checksum = line.split(" ", 3)
      next unless tokens

      entry = entries[name] ||= {tokens: Set.new}
      tokens.split(",").each do |token|
        token.start_with?("-") ? entry[:tokens].delete(token.delete_prefix("-")) : entry[:tokens].add(token)
      end
      entry[:checksum] = checksum.to_s.strip
    end

    body = entries.filter_map do |name, entry|
      tokens = entry[:tokens].reject { |token| policy.excluded?(name, *parse_version_token(token)) }
      next if tokens.empty?

      checksum = if tokens.size == entry[:tokens].size
        entry[:checksum]
      else
        filtered_info_checksum(name, entry[:checksum])
      end
      # An empty checksum is supported by Bundler: it revalidates /info on demand.
      # This avoids fetching info for every quarantined gem during global rebuilds.
      "#{name} #{tokens.join(",")} #{checksum}\n"
    end
    header + body.join
  end

  def filter_info(gem_name, content)
    lines = content.lines
    header_end = lines.index { |line| line.strip == "---" }
    header = header_end ? lines[0..header_end] : []
    body = header_end ? lines[(header_end + 1)..] : lines
    (header + body.reject do |line|
      token = line.split(" ").first
      token && policy.excluded?(gem_name, *parse_version_token(token))
    end).join
  end

  def filtered_info_checksum(gem_name, upstream_checksum)
    path = raw_info_path(gem_name)
    return "" unless File.file?(path)
    raw = File.read(path)
    return "" unless Digest::MD5.hexdigest(raw) == upstream_checksum

    filtered = filter_info(gem_name, raw)
    write_file(info_path(gem_name), filtered)
    Digest::MD5.hexdigest(filtered)
  end

  def track_new_versions_from_compact_index(current_content, previous_entries)
    return if previous_entries.nil?

    new_entries = parse_versions_entries(current_content) - previous_entries
    return if new_entries.empty?

    now = Time.current
    records = new_entries.map do |name, version, platform|
      {name: name, version: version, platform: platform, first_seen_at: now, created_at: now, updated_at: now}
    end
    QuarantinedVersion.insert_all(records, unique_by: [:name, :version, :platform])
    ResolverMetadataInvalidator.invalidate!(gem_names: new_entries.map(&:first).uniq)
    enqueue_metadata_refresh_for_tracked_gems(new_entries)
    @policy = nil
  end

  def previous_versions_entries
    return parse_versions_entries(File.read(raw_versions_path)) if File.exist?(raw_versions_path)

    legacy_specs_entries
  end

  def legacy_specs_entries
    return nil unless LEGACY_SPEC_FILES.any? { |filename| File.file?(ProxyStorage.path("specs", "raw", filename)) }

    LEGACY_SPEC_FILES.each_with_object(Set.new) do |filename, entries|
      path = ProxyStorage.path("specs", "raw", filename)
      next unless File.exist?(path)

      RubygemsClient.parse_specs(File.binread(path)).each do |name, version, platform|
        entries << [name, version.to_s, platform.to_s.presence || "ruby"]
      end
    end
  end

  def parse_versions_entries(content)
    entries = Set.new
    body_lines(content).each do |line|
      name, tokens = line.split(" ")
      next unless tokens

      tokens.split(",").each do |token|
        if token.start_with?("-")
          entries.delete([name, *parse_version_token(token.delete_prefix("-"))])
        else
          entries.add([name, *parse_version_token(token)])
        end
      end
    end
    entries
  end

  def body_lines(content)
    lines = content.lines
    header_end = lines.index { |line| line.strip == "---" }
    header_end ? lines[(header_end + 1)..] : lines
  end

  def parse_version_token(token)
    version, platform = token.split("-", 2)
    [version, platform || "ruby"]
  end

  def enqueue_metadata_refresh_for_tracked_gems(entries)
    gem_names = entries.map(&:first).uniq
    tracked_names = GemPackage.tracked.where(name: gem_names).pluck(:name)
    return if tracked_names.empty?

    RefreshGemMetadataJob.perform_later(tracked_names)
  end

  def write_file(path, content)
    AtomicFile.write(path, content)
  end

  def versions_path
    self.class.storage_path.join("versions")
  end

  def raw_versions_path
    self.class.raw_storage_path.join("versions")
  end

  def names_path
    self.class.storage_path.join("names")
  end

  def info_path(gem_name)
    self.class.storage_path.join("info", gem_name)
  end

  def raw_info_path(gem_name)
    self.class.raw_storage_path.join("info", gem_name)
  end
end
