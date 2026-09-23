class ProxyStorage
  def self.path(*parts)
    root = Rails.env.test? ? Rails.root.join("tmp", "proxy-test-#{Process.pid}") : Rails.root.join("storage")
    root.join(*parts)
  end
end
