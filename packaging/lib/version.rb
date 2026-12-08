# Debian version strings shared by the package-builder commands.
module PackageVersion
  VERSION = /\A\d+\.\d+\.\d+(?:-[0-9A-Za-z][0-9A-Za-z.]*)?\z/
  HASH = /\A[0-9a-f]{7,40}\z/
  KERNEL = /\A(\d+\.\d+(?:\.\d+)?)-.*?-g([0-9a-f]{7,40})(-dirty)?\z/

  module_function

  def stamp(epoch)
    Time.at(Integer(epoch)).utc.strftime("%Y%m%d%H%M%S")
  end

  def deb_version(version, epoch, hash, dirty: false)
    version = version.to_s.strip
    raise ArgumentError, "VERSION must be X.Y.Z or X.Y.Z-tag" unless VERSION.match?(version)
    raise ArgumentError, "not a commit hash: #{hash.inspect}" unless HASH.match?(hash.to_s)

    "#{version.sub('-', '~')}+#{stamp(epoch)}.g#{hash}#{'.dirty' if dirty}"
  end

  def kernel_release_parts(release)
    match = KERNEL.match(release.to_s)
    raise ArgumentError, "not an OpenDuo kernel release: #{release.inspect}" unless match

    [match[1], match[2], !match[3].nil?]
  end

  def kernel_version(release, epoch)
    base, hash, dirty = kernel_release_parts(release)
    "#{base}+#{stamp(epoch)}.g#{hash}#{'.dirty' if dirty}"
  end
end
