require "tempfile"

class AtomicFile
  def self.write(path, data)
    FileUtils.mkdir_p(File.dirname(path))
    Tempfile.create([".gemguard-", ".tmp"], File.dirname(path), binmode: true) do |file|
      file.write(data)
      file.flush
      file.fsync
      File.rename(file.path, path)
    end
  end

  def self.lock(path)
    locks = ActiveSupport::IsolatedExecutionState[:gemguard_file_locks] ||= Set.new
    key = path.to_s
    return yield if locks.include?(key)

    FileUtils.mkdir_p(File.dirname(path))
    File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |file|
      file.flock(File::LOCK_EX)
      locks.add(key)
      yield
    ensure
      locks.delete(key)
      file.flock(File::LOCK_UN)
    end
  end
end
