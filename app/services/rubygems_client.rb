class RubygemsClient
  include HTTParty

  class << self
    def get(path, **options)
      HTTParty.get("#{Setting.upstream_source}#{path}", **options)
    rescue HTTParty::Error, IOError, SystemCallError, Timeout::Error, SocketError => e
      Rails.logger.warn("RubyGems request failed: #{e.class}")
      nil
    end

    def fetch_specs(type = :all)
      filename = case type
      when :latest then "latest_specs.4.8.gz"
      when :prerelease then "prerelease_specs.4.8.gz"
      else "specs.4.8.gz"
      end

      response = get("/#{filename}", timeout: 60)
      return nil unless response&.success?

      response.body
    end

    def fetch_gem_info(gem_name)
      response = get("/api/v1/gems/#{gem_name}.json", timeout: 10)
      return nil unless response&.success?

      JSON.parse(response.body)
    rescue JSON::ParserError
      nil
    end

    def fetch_version_info(gem_name, version, platform = "ruby")
      versions = fetch_all_versions(gem_name)
      return nil unless versions

      versions.find { |v| v["number"] == version && (v["platform"].presence || "ruby") == platform }
    end

    def fetch_all_versions(gem_name)
      response = get("/api/v1/versions/#{gem_name}.json", timeout: 10)
      return nil unless response&.success?

      JSON.parse(response.body)
    rescue JSON::ParserError
      nil
    end

    def download_file(url, local_path, checksum: nil)
      FileUtils.mkdir_p(File.dirname(local_path))
      AtomicFile.lock(local_path) do
        Tempfile.create([".download-", ".tmp"], File.dirname(local_path), binmode: true) do |file|
          response = HTTParty.get(url, timeout: 120, stream_body: true) do |fragment|
            file.write(fragment)
          end
          return false unless response.success?

          file.flush
          file.fsync
          if checksum.present? && Digest::SHA256.file(file.path).hexdigest != checksum
            Rails.logger.error("Gem download checksum mismatch")
            return false
          end
          File.rename(file.path, local_path)
        end
      end
      true
    rescue => e
      Rails.logger.error("Gem download failed: #{e.class}")
      false
    end

    def fetch_dependencies(gems)
      response = get(
        "/api/v1/dependencies",
        query: {gems: Array(gems).join(",")},
        timeout: 30
      )
      return nil unless response&.success?

      response.body
    end

    # Parses RubyGems specs from gzipped Marshal data.
    #
    # Security note: Marshal.load is required here because RubyGems uses Marshal
    # format for specs files (specs.4.8.gz). Only use a trusted upstream:
    # Marshal deserialization happens before tuple validation. The default
    # upstream is https://rubygems.org; custom mirrors share this trust boundary.
    #
    # rubocop:disable Security/MarshalLoad
    def parse_specs(gzipped_data, strict: false)
      return [] unless gzipped_data

      io = StringIO.new(gzipped_data)
      gz = Zlib::GzipReader.new(io)
      specs = Marshal.load(gz.read)
      unless specs.is_a?(Array) && specs.all? { |row| row.is_a?(Array) && row.size == 3 && row[0].is_a?(String) && row[1].is_a?(Gem::Version) }
        raise TypeError, "Invalid specs structure"
      end
      specs
    rescue => e
      raise if strict
      Rails.logger.error("Failed to parse specs: #{e.message}")
      []
    end
    # rubocop:enable Security/MarshalLoad

    def encode_specs(specs)
      io = StringIO.new
      gz = Zlib::GzipWriter.new(io)
      gz.write(Marshal.dump(specs))
      gz.close
      io.string
    end

    # The dependency API returns a Marshal-serialized array of hashes.
    # rubocop:disable Security/MarshalLoad
    def parse_dependencies(payload)
      return [] unless payload

      Marshal.load(payload)
    rescue => e
      Rails.logger.error("Failed to parse dependencies: #{e.message}")
      []
    end
    # rubocop:enable Security/MarshalLoad
  end
end
