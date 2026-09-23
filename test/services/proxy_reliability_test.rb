require "test_helper"
require "webmock/minitest"
require "minitest/mock"

class ProxyReliabilityTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  parallelize(workers: 1)

  setup do
    WebMock.disable_net_connect!
    FileUtils.rm_rf(ProxyStorage.path)
  end

  teardown do
    FileUtils.rm_rf(ProxyStorage.path)
    WebMock.allow_net_connect!
  end

  test "failed and malformed baseline downloads remain retryable" do
    stub_request(:get, "https://rubygems.org/specs.4.8.gz").to_return(status: 503)
    assert_raises(SpecsBaselineImporter::ImportError) { SpecsBaselineImporter.import }
    refute Setting.baseline_imported?
    stub_baseline
    stub_request(:get, "https://rubygems.org/latest_specs.4.8.gz").to_return(body: "invalid gzip")
    assert_raises(SpecsBaselineImporter::ImportError) { SpecsBaselineImporter.import }
    refute Setting.baseline_imported?
    refute File.exist?(ProxyStorage.path("specs", "raw", "specs.4.8.gz"))
    stub_baseline
    assert_equal 2, SpecsBaselineImporter.import
    assert Setting.baseline_imported?
  end

  test "failed reimport preserves baseline and successful reimport respects blocks" do
    stub_baseline
    SpecsBaselineImporter.import
    path = ProxyStorage.path("specs", "specs.4.8.gz")
    old = File.binread(path)
    marker = Setting.get(:baseline_imported_at)
    stub_request(:get, "https://rubygems.org/prerelease_specs.4.8.gz").to_return(status: 500)
    assert_raises(SpecsBaselineImporter::ImportError) { SpecsBaselineImporter.import }
    assert_equal old, File.binread(path)
    assert_equal marker, Setting.get(:baseline_imported_at)
    create(:gem_version, :blocked, gem_package: create(:gem_package, name: "rack"), version: "1.0.0")
    stub_baseline
    SpecsBaselineImporter.import
    assert_empty RubygemsClient.parse_specs(File.binread(path))
  end

  test "failed downloads and checksum mismatches cannot replace complete cached files" do
    path = ProxyStorage.path("gems", "rack-1.0.0.gem")
    AtomicFile.write(path, "complete")
    url = "https://rubygems.org/gems/rack-1.0.0.gem"
    stub_request(:get, url).to_return(status: 500, body: "broken")
    refute RubygemsClient.download_file(url, path)
    assert_equal "complete", File.binread(path)
    stub_request(:get, url).to_return(body: "wrong checksum")
    refute RubygemsClient.download_file(url, path, checksum: Digest::SHA256.hexdigest("complete"))
    assert_equal "complete", File.binread(path)
    stub_request(:get, url).to_timeout
    refute RubygemsClient.download_file(url, path)
    assert_equal "complete", File.binread(path)
    stub_request(:get, url).to_return(body: "replacement")
    assert RubygemsClient.download_file(url, path, checksum: Digest::SHA256.hexdigest("replacement"))
    assert_equal "replacement", File.binread(path)
    assert_empty Dir.glob(path.dirname.join(".download-*"))
  end

  test "concurrent downloads never concatenate artifact bytes" do
    path = ProxyStorage.path("gems", "rack-1.0.0.gem")
    url = "https://rubygems.org/gems/rack-1.0.0.gem"
    body = "complete gem bytes" * 10_000
    stub_request(:get, url).to_return(body: body)
    results = 4.times.map { Thread.new { RubygemsClient.download_file(url, path, checksum: Digest::SHA256.hexdigest(body)) } }.map(&:value)
    assert_equal [true] * 4, results
    assert_equal body, File.binread(path)
  end

  test "custom upstream supplies metadata and platform-specific checksums" do
    Setting.set(:upstream_source, "https://mirror.example.test")
    stub_request(:get, "https://mirror.example.test/api/v1/gems/rack.json").to_return(body: {name: "rack"}.to_json)
    stub_request(:get, "https://mirror.example.test/api/v1/versions/rack.json").to_return(body: [
      {number: "1.0.0", platform: "ruby", sha: "ruby-sha", created_at: 1.year.ago.iso8601},
      {number: "1.0.0", platform: "arm64-darwin-23", sha: "native-sha", created_at: 1.year.ago.iso8601}
    ].to_json)
    assert_equal "native-sha", RubygemsClient.fetch_version_info("rack", "1.0.0", "arm64-darwin-23")["sha"]
    package = create(:gem_package, name: "rack")
    assert GemRefreshService.new(package).call
    assert_equal "native-sha", package.versions.find_by!(platform: "arm64-darwin-23").checksum
    assert_raises(ActiveRecord::RecordInvalid) { Setting.set(:upstream_source, "https://another.example.test") }
  end

  test "lockfile approvals remain explicit and do not unblock blocked versions" do
    package = create(:gem_package, name: "rack")
    blocked = create(:gem_version, :blocked, gem_package: package, version: "1.0.0")
    LockfileImporter.import("GEM\n  specs:\n    rack (1.0.0)\n    native (2.0.0-arm64-darwin-23)\n")
    assert blocked.reload.blocked?
    native = GemVersion.joins(:gem_package).find_by!(gem_packages: {name: "native"})
    assert native.explicitly_approved?
    assert_equal "2.0.0", native.version
    assert_equal "arm64-darwin-23", native.platform
  end

  test "compact versions rebuild does not fetch info for uncached quarantined gems" do
    25.times { |i| create(:quarantined_version, name: "package#{i}", version: "2.0.0") }
    content = "---\n" + 25.times.map { |i| "package#{i} 1.0.0,2.0.0 abc\n" }.join
    stub_request(:get, "https://rubygems.org/versions").to_return(body: content)
    assert CompactIndexService.sync_versions
    assert_not_requested :get, %r{/info/}
    result = File.read(CompactIndexService.storage_path.join("versions"))
    refute_includes result, "2.0.0"
    assert_equal 26, result.lines.size
  end

  test "compact index rejects an invalid successful response without replacing raw cache" do
    path = CompactIndexService.raw_storage_path.join("versions")
    original = "---\nrack 1.0.0 abc\n"
    AtomicFile.write(path, original)
    stub_request(:get, "https://rubygems.org/versions").to_return(body: "<html>upstream error</html>")
    refute CompactIndexService.sync_versions
    assert_equal original, File.read(path)
  end

  test "first version in an initially empty prerelease index is quarantined" do
    filename = "prerelease_specs.4.8.gz"
    AtomicFile.write(ProxyStorage.path("specs", "raw", filename), RubygemsClient.encode_specs([]))
    specs = [["rack", Gem::Version.new("3.0.0.beta1"), "ruby"]]
    stub_request(:get, "https://rubygems.org/#{filename}").to_return(body: RubygemsClient.encode_specs(specs))
    assert SyncSpecsJob.perform_now(type: :prerelease)
    assert QuarantinedVersion.exists?(name: "rack", version: "3.0.0.beta1")
    assert_empty RubygemsClient.parse_specs(File.binread(ProxyStorage.path("specs", filename)))
  end

  test "invalid rules and quarantine settings are rejected" do
    refute build(:quarantine_rule, :version_pattern, value: "[").valid?
    refute build(:quarantine_rule, :time_based, value: "-1").valid?
    assert_raises(ActiveRecord::RecordInvalid) { Setting.set(:quarantine_hours, "wrong", value_type: "integer") }
    assert_equal 72, Setting.quarantine_hours
  end

  test "interruption after receiving bytes leaves no partially published artifact" do
    path = ProxyStorage.path("gems", "partial.gem")
    AtomicFile.write(path, "previous complete version")
    interrupted = ->(*, **, &stream) do
      stream.call("partial bytes")
      raise IOError, "connection closed"
    end
    HTTParty.stub(:get, interrupted) do
      refute RubygemsClient.download_file("https://rubygems.org/gems/partial.gem", path)
    end
    assert_equal "previous complete version", File.binread(path)
    assert_empty Dir.glob(path.dirname.join(".download-*"))
  end

  test "deploy bootstrap fails visibly and succeeds on retry" do
    require "rake"
    unless Rake::Task.task_defined?("deploy:bootstrap")
      Rake::Task.define_task(:environment)
      load Rails.root.join("lib/tasks/deploy.rake")
    end
    stub_request(:get, "https://rubygems.org/versions").to_return(status: 503)
    Rake::Task["deploy:bootstrap"].reenable
    Rake::Task["deploy:rebootstrap"].reenable
    assert_raises(RuntimeError) { Rake::Task["deploy:bootstrap"].invoke }
    refute Setting.baseline_imported?
    assert_nil Setting.get(:bootstrapped_at)
    stub_request(:get, "https://rubygems.org/versions").to_return(body: "---\nrack 1.0.0 abc\n")
    stub_request(:get, "https://rubygems.org/names").to_return(body: "---\nrack\n")
    stub_baseline
    Rake::Task["deploy:bootstrap"].reenable
    Rake::Task["deploy:rebootstrap"].reenable
    capture_io { Rake::Task["deploy:bootstrap"].invoke }
    assert Setting.baseline_imported?
    assert Setting.get(:bootstrapped_at)
  end

  test "304 revalidation keeps the shared versions snapshot fresh for subsequent info requests" do
    path = CompactIndexService.raw_storage_path.join("versions")
    AtomicFile.write(path, "---\nrack 1.0.0 abc\n")
    File.utime(1.hour.ago.to_time, 1.hour.ago.to_time, path)
    stub_request(:get, "https://rubygems.org/versions").to_return(status: 304)
    stub_request(:get, "https://rubygems.org/info/rack").to_return(body: "---\n1.0.0 |checksum:abc\n")
    3.times { assert CompactIndexService.sync_info("rack") }
    assert_requested :get, "https://rubygems.org/versions", times: 1
  end

  private

  def stub_baseline
    SpecsBaselineImporter::SPEC_TYPES.each do |type, filename|
      specs = (type == :prerelease) ? [] : [["rack", Gem::Version.new("1.0.0"), "ruby"]]
      stub_request(:get, "https://rubygems.org/#{filename}").to_return(body: RubygemsClient.encode_specs(specs))
    end
  end
end
