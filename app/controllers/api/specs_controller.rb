module Api
  class SpecsController < BaseController
    SPEC_TYPES = {
      "specs.4.8.gz" => :all,
      "latest_specs.4.8.gz" => :latest,
      "prerelease_specs.4.8.gz" => :prerelease
    }.freeze

    def index
      serve_specs("specs.4.8.gz")
    end

    def latest
      serve_specs("latest_specs.4.8.gz")
    end

    def prerelease
      serve_specs("prerelease_specs.4.8.gz")
    end

    private

    def serve_specs(filename)
      filtered_path = filtered_specs_path.join(filename)

      if File.exist?(filtered_path) && fresh_cache?(filtered_path)
        serve_file(filtered_path, filename)
      else
        sync_and_serve(filename, filtered_path)
      end
    end

    def sync_and_serve(filename, filtered_path)
      type = SPEC_TYPES[filename]
      sync_success = false

      begin
        sync_success = SyncSpecsJob.perform_now(type: type) == true
      rescue => e
        Rails.logger.error("SpecsController: Sync failed: #{e.message}")
      end

      # Prefer serving local file (even if stale) over proxying
      # This ensures offline operation works with cached data
      RegenerateFilteredSpecsJob.perform_now(type: type) unless File.exist?(filtered_path)
      if File.exist?(filtered_path)
        serve_file(filtered_path, filename, stale: !sync_success)
      else
        # No local file - try upstream as a last resort, but keep filtering closed.
        proxy_from_upstream(filename)
      end
    end

    def serve_file(path, filename, stale: false)
      etag = Digest::MD5.file(path).hexdigest
      set_cache_headers(File.mtime(path), etag)

      # Handle conditional GET - return 304 if content unchanged
      if request.headers["If-None-Match"] == %("#{etag}")
        head :not_modified
        return
      end

      AuditLog.log_spec_request(request: request, spec_type: filename)

      # Indicate when serving stale data (upstream unavailable)
      if stale
        response.headers["X-GemGuard-Stale"] = "true"
        Rails.logger.info("SpecsController: Serving stale #{filename} (upstream unavailable)")
      end

      send_file path, type: "application/x-gzip", disposition: "inline"
    end

    def proxy_from_upstream(filename)
      url = "#{Setting.upstream_source}/#{filename}"
      response = fetch_upstream(url)

      unless response&.success?
        head :bad_gateway
        return
      end

      if response.code == 304
        head :not_modified
        return
      end

      body = response.body
      return head(:bad_gateway) if body.nil? || body.empty?

      # Filter specs before serving to ensure quarantined/blocked gems are never exposed
      filtered_body = filter_specs(body)

      AuditLog.log_spec_request(request: request, spec_type: filename)
      set_cache_headers(Time.current, Digest::MD5.hexdigest(filtered_body))
      send_data filtered_body, type: "application/x-gzip", disposition: "inline"
    end

    def filter_specs(gzipped_data)
      # Parse the specs
      specs = RubygemsClient.parse_specs(gzipped_data)
      return build_empty_specs if specs.empty?

      filtered_specs = AvailabilityPolicy.new.filter_specs(specs)

      # Re-gzip and return
      io = StringIO.new
      gz = Zlib::GzipWriter.new(io)
      gz.write(Marshal.dump(filtered_specs))
      gz.close
      io.string
    rescue => e
      Rails.logger.error("SpecsController: Failed to filter specs: #{e.message}")
      # Fail closed so blocked or quarantined versions are never exposed by an
      # unfiltered upstream fallback.
      build_empty_specs
    end

    def build_empty_specs
      io = StringIO.new
      gz = Zlib::GzipWriter.new(io)
      gz.write(Marshal.dump([]))
      gz.close
      io.string
    end

    def fetch_upstream(url)
      HTTParty.get(url, timeout: 30, headers: upstream_headers)
    rescue => e
      Rails.logger.error("Failed to fetch #{url}: #{e.message}")
      nil
    end

    def upstream_headers
      {"User-Agent" => "GemGuard/1.0"}
    end

    def fresh_cache?(path)
      File.mtime(path) > 5.minutes.ago
    end

    def set_cache_headers(last_modified, etag)
      response.headers["ETag"] = %("#{etag}")
      response.headers["Last-Modified"] = last_modified.httpdate
      # Force revalidation - bundler must check with GemGuard before using cached data
      # This ensures quarantine changes take effect immediately
      response.headers["Cache-Control"] = "public, no-cache"
    end

    def filtered_specs_path
      ProxyStorage.path("specs")
    end
  end
end
