module Admin
  class QuarantinedVersionsController < BaseController
    include Pagy::Method

    before_action :require_specs_available, only: [:approve, :block, :destroy, :approve_all_expired]

    def index
      scope = QuarantinedVersion.order(first_seen_at: :desc)

      if params[:search].present?
        scope = scope.where("name LIKE ?", "%#{params[:search]}%")
      end

      if params[:status].present?
        case params[:status]
        when "active"
          scope = scope.active
        when "expired"
          scope = scope.expired
        end
      end

      if params[:usage] == "used"
        scope = scope.where(name: GemPackage.select(:name))
      end

      @pagy, @quarantined_versions = pagy(scope, limit: 50)
    end

    def approve
      ResolverMetadataInvalidator.batch do
        @quarantined_version = QuarantinedVersion.find(params[:id])

        # Create or update GemVersion as approved
        gem_package = GemPackage.find_or_create_by!(name: @quarantined_version.name)
        gem_version = gem_package.versions.find_or_initialize_by(
          version: @quarantined_version.version,
          platform: @quarantined_version.platform
        )
        gem_version.status = :approved
        gem_version.explicitly_approved = true
        gem_version.first_seen_at ||= @quarantined_version.first_seen_at
        gem_version.save!

        # Remove from quarantine (callback triggers specs regeneration)
        @quarantined_version.destroy
      end
      AuditLog.log_admin(action: "approve", gem_name: @quarantined_version.name, version: @quarantined_version.version, request: request)

      redirect_to admin_quarantined_versions_path, notice: "#{@quarantined_version.name} #{@quarantined_version.version} approved"
    end

    def block
      @quarantined_version = QuarantinedVersion.find(params[:id])

      # Create or update GemVersion as blocked
      gem_package = GemPackage.find_or_create_by!(name: @quarantined_version.name)
      gem_version = gem_package.versions.find_or_initialize_by(
        version: @quarantined_version.version,
        platform: @quarantined_version.platform
      )
      gem_version.status = :blocked
      gem_version.explicitly_approved = false
      gem_version.first_seen_at ||= @quarantined_version.first_seen_at
      gem_version.save!

      # Keep the quarantine row so the resolver still excludes this version,
      # then regenerate both legacy specs and compact index metadata.
      AuditLog.log_admin(action: "block", gem_name: @quarantined_version.name, version: @quarantined_version.version, request: request)
      redirect_to admin_quarantined_versions_path, notice: "#{@quarantined_version.name} #{@quarantined_version.version} blocked"
    end

    def destroy
      @quarantined_version = QuarantinedVersion.find(params[:id])
      # Callback triggers specs regeneration
      @quarantined_version.destroy
      AuditLog.log_admin(action: "remove_quarantine", gem_name: @quarantined_version.name, version: @quarantined_version.version, request: request)

      redirect_to admin_quarantined_versions_path, notice: "#{@quarantined_version.name} #{@quarantined_version.version} removed from quarantine"
    end

    def approve_all_expired
      expired = QuarantinedVersion.expired
      count = 0
      policy = AvailabilityPolicy.new

      ResolverMetadataInvalidator.batch do
        expired.find_each do |qv|
          gem_package = GemPackage.find_or_create_by!(name: qv.name)
          gem_version = gem_package.versions.find_or_initialize_by(
            version: qv.version,
            platform: qv.platform
          )
          next if gem_version.blocked? || policy.excluded?(qv.name, qv.version, qv.platform)
          gem_version.status = :approved
          gem_version.first_seen_at ||= qv.first_seen_at
          gem_version.save!
          qv.destroy!
          count += 1
        end
      end
      AuditLog.log_admin(action: "approve_expired", gem_name: "quarantine", version: count.to_s, request: request)

      redirect_to admin_quarantined_versions_path, notice: "#{count} expired versions approved"
    end

    private

    def require_specs_available
      return if SpecsAvailabilityService.available?

      redirect_to admin_quarantined_versions_path,
        alert: "Cannot modify gem status: #{SpecsAvailabilityService.status_message}"
    end
  end
end
