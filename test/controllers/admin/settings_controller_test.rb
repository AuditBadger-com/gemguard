require "test_helper"

class Admin::SettingsControllerTest < ActionDispatch::IntegrationTest
  test "show returns success" do
    get admin_settings_path
    assert_response :success
  end

  test "show displays current settings" do
    get admin_settings_path

    assert_select "input[name='quarantine_hours']"
    assert_select "input[name='cache_gems']"
    assert_select "input[name='upstream_source']"
  end

  test "show displays default values" do
    get admin_settings_path

    assert_select "input[name='quarantine_hours'][value='72']"
    assert_select "input[name='upstream_source'][value='https://rubygems.org']"
  end

  test "update changes quarantine_hours" do
    patch admin_settings_path, params: {quarantine_hours: 48}

    assert_redirected_to admin_settings_path
    assert_equal 48, Setting.quarantine_hours
  end

  test "update changes cache_gems" do
    patch admin_settings_path, params: {cache_gems: "0"}

    assert_redirected_to admin_settings_path
    assert_not Setting.cache_gems?
  end

  test "update changes upstream_source" do
    patch admin_settings_path, params: {upstream_source: "https://custom.rubygems.org"}

    assert_redirected_to admin_settings_path
    assert_equal "https://custom.rubygems.org", Setting.upstream_source
  end

  test "update multiple settings at once" do
    patch admin_settings_path, params: {
      quarantine_hours: 96,
      cache_gems: "1",
      upstream_source: "https://mirror.rubygems.org"
    }

    assert_redirected_to admin_settings_path
    assert_equal 96, Setting.quarantine_hours
    assert Setting.cache_gems?
    assert_equal "https://mirror.rubygems.org", Setting.upstream_source
  end

  test "update sets flash notice" do
    patch admin_settings_path, params: {quarantine_hours: 24}

    assert_redirected_to admin_settings_path
    follow_redirect!
    assert_select ".alert-success", text: /Settings updated/
  end

  test "import_baseline enqueues specs import job" do
    assert_enqueued_with(job: ImportSpecsBaselineJob) do
      post import_baseline_admin_settings_path
    end

    assert_redirected_to admin_settings_path
    follow_redirect!
    assert_select ".alert-success", text: /Baseline import started/
  end

  test "import_baseline passes include_prerelease option" do
    assert_enqueued_with(job: ImportSpecsBaselineJob, args: [{include_prerelease: true}]) do
      post import_baseline_admin_settings_path, params: {include_prerelease: "1"}
    end
  end

  test "import_baseline rejects when baseline already imported" do
    Setting.set(:baseline_imported_at, Time.current.iso8601)

    assert_no_enqueued_jobs(only: ImportSpecsBaselineJob) do
      post import_baseline_admin_settings_path
    end

    assert_redirected_to admin_settings_path
    follow_redirect!
    assert_select ".alert-error", text: /already imported/
  end

  test "unsupported baseline sources are rejected rather than silently ignored" do
    %w[rubygems_dump csv].each do |source|
      assert_no_enqueued_jobs(only: ImportSpecsBaselineJob) do
        post import_baseline_admin_settings_path, params: {source: source, baseline_url: "https://example.test/baseline.csv"}
      end
      assert_redirected_to admin_settings_path
      assert_match(/Only specs/, flash[:alert])
    end
    get admin_settings_path
    assert_select "input[name='baseline_url']", count: 0
    assert_select "input[name='source'][value='specs']", count: 1
  end

  test "invalid settings roll back the whole update" do
    patch admin_settings_path, params: {quarantine_hours: "bad", cache_gems: "0"}
    assert_redirected_to admin_settings_path
    assert_equal 72, Setting.quarantine_hours
    assert Setting.cache_gems?
    refute AuditLog.exists?(action: "settings_update")
  end

  test "settings changes record the request actor information" do
    patch admin_settings_path, params: {quarantine_hours: "96"}, headers: {"User-Agent" => "GemGuard test operator"}
    log = AuditLog.find_by!(action: "settings_update")
    assert_equal "GemGuard test operator", log.user_agent
    assert log.ip_address.present?
  end
end
