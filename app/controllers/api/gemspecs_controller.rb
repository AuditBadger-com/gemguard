module Api
  class GemspecsController < BaseController
    include GemVersionLookup

    def show
      gemspec_file = params[:id]
      return head :bad_request unless gemspec_file.end_with?(".gemspec.rz")

      parsed = parse_gem_identifier(gemspec_file, ".gemspec.rz")
      return head :bad_request unless parsed

      gem_version = find_or_fetch_gem_version(parsed)

      handle_gem_version_response(gem_version) do |gv|
        serve_gemspec(gv, gemspec_file)
      end
    end

    private

    def serve_gemspec(gem_version, gemspec_file)
      local_path = specs_path.join("quick", gemspec_file)

      return serve_uncached(gem_version) unless Setting.cache_gems?

      unless File.exist?(local_path)
        success = download_gemspec(gem_version, local_path)
        unless success
          head :bad_gateway
          return
        end
      end

      AuditLog.log_gemspec_request(gem_name: gem_version.gem_name, version: gem_version.version, request: request)
      send_file local_path, type: "application/x-deflate", disposition: "inline"
    end

    def download_gemspec(gem_version, local_path)
      return false unless Setting.cache_gems?

      FileUtils.mkdir_p(File.dirname(local_path))

      upstream = Setting.upstream_source
      url = "#{upstream}/quick/Marshal.4.8/#{gem_version.gemspec_file_name}"

      RubygemsClient.download_file(url, local_path)
    end

    def serve_uncached(gem_version)
      url = "#{Setting.upstream_source}/quick/Marshal.4.8/#{gem_version.gemspec_file_name}"
      upstream = HTTParty.get(url, timeout: 30)
      return head :bad_gateway unless upstream.success?

      AuditLog.log_gemspec_request(gem_name: gem_version.gem_name, version: gem_version.version, request: request)
      send_data upstream.body, type: "application/x-deflate", disposition: "inline"
    rescue => e
      Rails.logger.error("Failed to fetch gemspec: #{e.class}")
      head :bad_gateway
    end
  end
end
