module Api
  class GemsController < BaseController
    include GemVersionLookup

    def show
      gem_file = params[:id]
      return head :bad_request unless gem_file.end_with?(".gem")

      parsed = parse_gem_identifier(gem_file, ".gem")
      return head :bad_request unless parsed

      gem_version = find_or_fetch_gem_version(parsed)

      handle_gem_version_response(gem_version) do |gv|
        serve_gem(gv, gem_file)
      end
    end

    private

    # Hook: mark gem package as tracked when first created
    def configure_new_gem_package(pkg)
      pkg.tracked_at = Time.current
    end

    # Hook: ensure existing packages get tracked too
    def after_gem_package_found(gem_package)
      gem_package.track!
    end

    def serve_gem(gem_version, gem_file)
      local_path = gems_path.join(gem_file)

      # Mark the gem as tracked when it's actually downloaded
      gem_version.gem_package.track!

      return serve_uncached(gem_version) unless Setting.cache_gems?
      unless verified_cache?(gem_version, local_path)
        return head(:bad_gateway) unless download_gem(gem_version, local_path)
      end

      AuditLog.log_download(gem_name: gem_version.gem_name, version: gem_version.version, request: request)
      set_gem_headers(gem_version, local_path)
      send_file local_path, type: "application/octet-stream", disposition: "attachment"
    end

    def download_gem(gem_version, local_path)
      return false unless Setting.cache_gems?

      upstream = Setting.upstream_source
      url = "#{upstream}/gems/#{gem_version.gem_file_name}"

      success = RubygemsClient.download_file(url, local_path, checksum: gem_version.checksum)

      if success && File.exist?(local_path)
        gem_version.update!(cached_at: Time.current, file_size: File.size(local_path), checksum: Digest::SHA256.file(local_path).hexdigest)
      end

      success
    end

    def verified_cache?(gem_version, path)
      gem_version.cached? && gem_version.checksum.present? && File.file?(path) &&
        Digest::SHA256.file(path).hexdigest == gem_version.checksum
    end

    def serve_uncached(gem_version)
      Tempfile.create(["gemguard-", ".gem"], Rails.root.join("tmp")) do |file|
        url = "#{Setting.upstream_source}/gems/#{gem_version.gem_file_name}"
        return head(:bad_gateway) unless RubygemsClient.download_file(url, file.path, checksum: gem_version.checksum)

        AuditLog.log_download(gem_name: gem_version.gem_name, version: gem_version.version, request: request)
        send_data File.binread(file.path), type: "application/octet-stream", disposition: "attachment"
      ensure
        FileUtils.rm_f("#{file.path}.lock") if file.path
      end
    end

    def set_gem_headers(gem_version, path)
      response.headers["Content-Length"] = File.size(path).to_s
      response.headers["ETag"] = gem_version.checksum if gem_version.checksum.present?
    end
  end
end
