require "test_helper"
require "webmock/minitest"
require "bundler/compact_index_client"
require "bundler/vendored_net_http"

class ProxyPolicyTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  parallelize(workers: 1)

  setup do
    WebMock.disable_net_connect!
    FileUtils.rm_rf(ProxyStorage.path)
    @package = create(:gem_package, name: "rack")
    @old = create(:gem_version, :approved, gem_package: @package, version: "1.0.0", first_seen_at: 1.year.ago)
    @new = create(:gem_version, :approved, gem_package: @package, version: "2.0.0", first_seen_at: 1.year.ago)
    @specs = [["rack", Gem::Version.new("1.0.0"), "ruby"], ["rack", Gem::Version.new("2.0.0"), "ruby"]]
    @info = "---\n1.0.0 |checksum:abc\n2.0.0 |checksum:def\n"
    @versions = "created_at: 2026-09-22T00:00:00Z\n---\nrack 1.0.0,2.0.0 #{Digest::MD5.hexdigest(@info)}\n"
    seed_indices
    stub_request(:get, "https://rubygems.org/versions").to_return(body: @versions)
    stub_request(:get, "https://rubygems.org/info/rack").to_return(body: @info)
    stub_request(:get, "https://rubygems.org/api/v1/versions/rack.json").to_return(body: "[]")
    stub_request(:get, "https://rubygems.org/api/v1/dependencies").with(query: {gems: "rack"})
      .to_return(body: Marshal.dump(@specs.map { |name, version, platform| {name: name, number: version.to_s, platform: platform} }))
  end

  teardown do
    FileUtils.rm_rf(ProxyStorage.path)
    WebMock.allow_net_connect!
  end

  test "pattern rules apply to legacy compact dependency and download endpoints" do
    rule = create(:quarantine_rule, :version_pattern, value: '^2\.')
    assert_visible_versions ["1.0.0"]
    get "/gems/rack-2.0.0.gem"
    assert_response :service_unavailable
    assert_equal "download_quarantined", AuditLog.last.action
    get "/quick/Marshal.4.8/rack-2.0.0.gemspec.rz"
    assert_response :service_unavailable

    rule.update!(enabled: false)
    assert_visible_versions ["1.0.0", "2.0.0"]
  end

  test "explicit approval survives metadata refresh and overrides rules until blocked" do
    @new.update!(status: :quarantined, published_at: 1.hour.ago, first_seen_at: 1.hour.ago)
    create(:quarantine_rule, :manual, gem_package: @package)
    post approve_admin_quarantined_version_path(QuarantinedVersion.find_by!(name: "rack", version: "2.0.0"))
    assert_response :redirect
    assert @new.reload.explicitly_approved?
    stub_request(:get, "https://rubygems.org/api/v1/gems/rack.json").to_return(body: {name: "rack"}.to_json)
    stub_request(:get, "https://rubygems.org/api/v1/versions/rack.json")
      .to_return(body: [{number: "2.0.0", platform: "ruby", created_at: 1.hour.ago.iso8601}].to_json)
    assert GemRefreshService.new(@package).call
    assert @new.reload.approved?
    assert_visible_versions ["2.0.0"]
    stub_request(:get, "https://rubygems.org/gems/rack-2.0.0.gem").to_return(body: "complete gem")
    get "/gems/rack-2.0.0.gem"
    assert_response :success

    @new.block!
    assert_visible_versions []
    get "/gems/rack-2.0.0.gem"
    assert_response :forbidden
    assert_equal "download_blocked", AuditLog.last.action
  end

  test "time rules outlive default quarantine and automatic approval respects them" do
    @new.update!(status: :quarantined, first_seen_at: 80.hours.ago, published_at: 80.hours.ago)
    create(:quarantine_rule, :time_based, gem_package: @package, value: "168")
    CleanupQuarantinedVersionsJob.perform_now
    ApproveExpiredQuarantineJob.perform_now
    assert QuarantinedVersion.exists?(name: "rack", version: "2.0.0")
    assert @new.reload.quarantined?
    assert_visible_versions ["1.0.0"]
    travel 90.hours do
      CleanupQuarantinedVersionsJob.perform_now
      ApproveExpiredQuarantineJob.perform_now
      assert @new.reload.approved?
      assert_visible_versions ["1.0.0", "2.0.0"]
    end
  end

  test "bulk expiry preserves explicit blocks and batches metadata work" do
    @new.block!
    QuarantinedVersion.find_by!(name: "rack", version: "2.0.0").update!(first_seen_at: 100.hours.ago)
    20.times { |i| create(:quarantined_version, name: "expired#{i}", first_seen_at: 100.hours.ago) }
    clear_enqueued_jobs
    assert_enqueued_jobs 4, only: [RegenerateFilteredSpecsJob, SyncCompactIndexJob] do
      post approve_all_expired_admin_quarantined_versions_path
    end
    assert @new.reload.blocked?
    assert QuarantinedVersion.exists?(name: "rack", version: "2.0.0")
  end

  test "cleanup schedules one rebuild per index regardless of record count" do
    20.times { |i| create(:quarantined_version, name: "expired#{i}", first_seen_at: 100.hours.ago) }
    clear_enqueued_jobs
    assert_enqueued_jobs 4 do
      CleanupQuarantinedVersionsJob.perform_now
    end
    assert_equal 0, QuarantinedVersion.count
  end

  test "Bundler client handles filtered checksums and policy changes with a warm client cache" do
    create(:quarantined_version, name: "rack", version: "2.0.0")
    # There is deliberately no raw info cache; rebuilding /versions must not fetch /info.
    FileUtils.rm_f(CompactIndexService.raw_storage_path.join("info", "rack"))
    assert CompactIndexService.regenerate_versions
    assert_not_requested :get, "https://rubygems.org/info/rack"
    client = Bundler::CompactIndexClient.new(ProxyStorage.path("bundler"), method(:bundler_fetch))
    assert_equal [["rack", "1.0.0"]], client.versions.fetch("rack")
    assert_equal ["1.0.0"], client.info("rack").map { |row| row[1] }

    @new.approve!
    client = Bundler::CompactIndexClient.new(ProxyStorage.path("bundler"), method(:bundler_fetch))
    assert_equal [["rack", "1.0.0"], ["rack", "2.0.0"]], client.versions.fetch("rack")
    assert_equal ["1.0.0", "2.0.0"], client.info("rack").map { |row| row[1] }

    @new.block!
    client = Bundler::CompactIndexClient.new(ProxyStorage.path("bundler"), method(:bundler_fetch))
    assert_equal [["rack", "1.0.0"]], client.versions.fetch("rack")
    assert_equal ["1.0.0"], client.info("rack").map { |row| row[1] }
  end

  test "policy changes rebuild cached metadata while upstream is down" do
    create(:quarantine_rule, :version_pattern, value: '^2\.')
    stub_request(:get, %r{https://rubygems.org/}).to_return(status: 503)
    get "/specs.4.8.gz"
    assert_response :success
    assert_equal ["1.0.0"], RubygemsClient.parse_specs(response.body).map { |row| row[1].to_s }
    get "/versions"
    assert_response :success
    assert_includes response.body, "rack 1.0.0 "
    refute_includes response.body, "2.0.0"
    FileUtils.rm_f(CompactIndexService.storage_path.join("info", "rack"))
    get "/info/rack"
    assert_response :success
    refute_includes response.body, "2.0.0"
    assert_equal "true", response.headers["X-GemGuard-Stale"]
  end

  private

  def seed_indices
    SpecsBaselineImporter::SPEC_TYPES.each_value do |filename|
      AtomicFile.write(ProxyStorage.path("specs", "raw", filename), RubygemsClient.encode_specs(@specs))
    end
    AtomicFile.write(CompactIndexService.raw_storage_path.join("versions"), @versions)
    AtomicFile.write(CompactIndexService.raw_storage_path.join("info", "rack"), @info)
  end

  def assert_visible_versions(expected)
    SpecsBaselineImporter::SPEC_TYPES.each do |type, filename|
      RegenerateFilteredSpecsJob.perform_now(type: type)
      path = ProxyStorage.path("specs", filename)
      File.utime(Time.current.to_time, Time.current.to_time, path)
      get "/#{filename}"
      assert_response :success
      assert_equal expected, RubygemsClient.parse_specs(response.body).map { |row| row[1].to_s }
    end
    assert CompactIndexService.regenerate_versions
    get "/versions"
    assert_response :success
    line = response.body.lines.find { |row| row.start_with?("rack ") }
    assert_equal expected, line ? line.split(" ")[1].split(",") : []
    get "/info/rack"
    assert_response :success
    assert_equal expected, response.body.lines.drop_while { |row| row.strip != "---" }.drop(1).map { |row| row.split(" ").first }
    get "/api/v1/dependencies", params: {gems: "rack"}
    assert_response :success
    assert_equal expected, RubygemsClient.parse_dependencies(response.body).map { |row| row[:number] }
  end

  def bundler_fetch(path, headers)
    get "/#{path}", headers: headers
    assert_includes [200, 304], response.status
    http = Gem::Net::HTTPResponse::CODE_TO_OBJ.fetch(response.status.to_s).new("1.1", response.status.to_s, response.message)
    response.headers.each { |name, value| http[name] = value }
    http.body = response.body
    http.instance_variable_set(:@read, true)
    http
  end
end
