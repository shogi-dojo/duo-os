# Assemble the metadata and archive of an already staged Debian package.
require "digest"
require "fileutils"
require "find"

module DebianPackage
  TEMPLATES = File.expand_path("../templates", __dir__)
  MIT_TEXT = <<~LICENSE
    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
  LICENSE

  module_function

  def description(summary, long_text)
    paragraphs = long_text.strip.split("\n\n").map do |paragraph|
      paragraph.lines.map { |line| " #{line.strip}" }.join("\n")
    end
    return summary.strip if paragraphs.empty?

    "#{summary.strip}\n#{paragraphs.join("\n .\n")}"
  end

  def control_text(fields)
    fields.filter_map do |name, value|
      next if value.nil? || value.empty?

      value = value.join(", ") if value.is_a?(Array)
      "#{name}:#{' ' unless value.start_with?("\n")}#{value}\n"
    end.join
  end

  def render(template, values)
    text = File.read(File.join(TEMPLATES, template))
    values.each { |key, value| text = text.gsub("@#{key}@") { value } }
    left = text.scan(/@[A-Z_]+@/).uniq.sort
    raise ArgumentError, "#{template}: unfilled #{left.join(', ')}" unless left.empty?

    text
  end

  def copyright_text(pkg, license_id)
    header = <<~HEADER
      Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
      Upstream-Name: OpenDuo (#{pkg})

      Files: *
      Copyright: The OpenDuo authors
      License: #{license_id}
    HEADER
    common = PackageManifest::LICENSES.fetch(license_id)
    return header + " On Debian systems the full text is in #{common}.\n" if common

    header + MIT_TEXT.lines(chomp: true).map { |line| " #{line.empty? ? '.' : line}\n" }.join
  end

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def doc(root, pkg, license_id = PackageManifest::DEFAULT_LICENSE, extra: {})
    dir = File.join(root, "usr/share/doc", pkg)
    write(File.join(dir, "copyright"), copyright_text(pkg, license_id))
    extra.each { |name, source| IO.copy_stream(source, File.join(dir, name)) }
  end

  def clean_tree(root, epoch)
    time = Time.at(epoch)
    Find.find(root) do |path|
      stat = File.lstat(path)
      if stat.symlink?
        File.lutime(time, time, path)
      else
        File.chmod(path == root ? 0o755 : stat.mode & 0o7755, path)
        File.utime(time, time, path)
      end
    end
  end

  def contents(root)
    sums = {}
    # DEBIAN contributes one directory to the previous builder's size estimate.
    size = 1
    Find.find(root) do |path|
      next if path == root
      Find.prune if path == File.join(root, "DEBIAN")
      stat = File.lstat(path)
      if stat.directory? || stat.symlink?
        size += 1
      else
        size += (stat.size + 1023) / 1024
        if stat.file?
          sums[path.delete_prefix("#{root}/")] = Digest::MD5.file(path).hexdigest
        end
      end
    end
    [size, sums.sort.map { |path, digest| "#{digest}  #{path}\n" }.join]
  end

  def build(root, fields, outdir, epoch, scripts: {}, conffiles: [], triggers: [])
    deb = File.join(root, "DEBIAN")
    FileUtils.mkdir_p(deb)
    scripts.each { |name, text| File.write(File.join(deb, name), text) }
    {"conffiles" => conffiles, "triggers" => triggers}.each do |name, lines|
      File.write(File.join(deb, name), lines.map { |line| "#{line}\n" }.join) unless lines.empty?
    end
    size, sums = contents(root)
    File.write(File.join(deb, "md5sums"), sums) unless sums.empty?
    fields = fields.dup
    fields.insert(fields.index { |name, _| name == "Maintainer" } + 1, ["Installed-Size", size.to_s])
    File.write(File.join(deb, "control"), control_text(fields))
    clean_tree(root, epoch)
    Dir.children(deb).each { |name| File.chmod(scripts.key?(name) ? 0o755 : 0o644, File.join(deb, name)) }
    metadata = fields.to_h
    version = metadata.fetch("Version").split(":").last
    output = File.join(outdir, "#{metadata.fetch('Package')}_#{version}_#{metadata.fetch('Architecture')}.deb")
    FileUtils.mkdir_p(outdir)
    system({"SOURCE_DATE_EPOCH" => epoch.to_s}, "dpkg-deb", "--root-owner-group", "-Zxz", "-z6", "--build",
      root, output, out: File::NULL, exception: true)
    output
  end
end
