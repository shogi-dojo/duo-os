# Read and validate the package manifest for the host tools and builder.
gem "tomlrb", "3.0.0"
require "tomlrb"

module PackageManifest
  PATH = File.expand_path("../packages.toml", __dir__)
  DEVICE = "surface-duo2"
  NAME = /\A[a-z0-9][a-z0-9+.-]+\z/
  CHOICE = /\A[A-Za-z0-9@+._:-]+\z/
  LICENSES = {
    "GPL-3.0-or-later" => "/usr/share/common-licenses/GPL-3",
    "GPL-2.0-only" => "/usr/share/common-licenses/GPL-2",
    "Apache-2.0" => "/usr/share/common-licenses/Apache-2.0",
    "MIT" => nil
  }.freeze
  DEFAULT_LICENSE = "GPL-3.0-or-later"

  module_function

  def load(path = PATH)
    packages = Tomlrb.load_file(path).fetch("package", {})
    packages.each do |name, spec|
      problems = check_spec(name, spec)
      raise ArgumentError, "#{name}: #{problems.join('; ')}" unless problems.empty?
    end
    packages
  rescue Tomlrb::ParseError => error
    raise ArgumentError, "#{path}: #{error.message}"
  end

  def check_spec(name, spec)
    problems = []
    problems << "a package name starts with openduo- and is lower case" unless NAME.match?(name) && name.start_with?("openduo-")
    if spec["device"]
      problems << "a device package's name ends in -#{DEVICE}" unless name.end_with?("-#{DEVICE}")
    elsif name.include?(DEVICE)
      problems << "device = true for a #{DEVICE} package"
    end
    problems << "arch is all or arm64" unless %w[all arm64].include?(spec["arch"])
    %w[component summary description].each do |key|
      problems << "no #{key}" unless spec[key].is_a?(String) && !spec[key].empty?
    end
    %w[depends recommends enable restart].each do |key|
      entries = spec.fetch(key, [])
      unless entries.is_a?(Array) && entries.all? { |value| value.is_a?(String) && CHOICE.match?(value) }
        problems << "#{key}: plain names only"
      end
    end
    problems << "unknown license" unless LICENSES.key?(spec.fetch("license", DEFAULT_LICENSE))
    problems
  end
end
