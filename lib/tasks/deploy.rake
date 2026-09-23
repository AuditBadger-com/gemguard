namespace :deploy do
  desc "Bootstrap GemGuard on first deploy"
  task bootstrap: :environment do
    if Setting.baseline_imported? && SpecsAvailabilityService.all_available? &&
        File.exist?(CompactIndexService.raw_storage_path.join("versions")) &&
        File.exist?(CompactIndexService.storage_path.join("names"))
      puts "Already bootstrapped."
    else
      Rake::Task["deploy:rebootstrap"].invoke
    end
  end

  desc "Download and validate all baseline index files"
  task rebootstrap: :environment do
    raise "Compact Index versions sync failed" unless CompactIndexService.sync_versions
    raise "Compact Index names sync failed" unless CompactIndexService.sync_names
    SpecsBaselineImporter.import(include_prerelease: true)
    Setting.set(:bootstrapped_at, Time.current.iso8601)
    puts "Bootstrap complete."
  end
end
