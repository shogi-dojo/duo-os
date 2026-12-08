require "optparse"
require_relative "manifest"
require_relative "deb"

module PackageBuild
  DEFAULT_MAINTAINER = "OpenDuo <noreply@example.org>"
  KERNEL_PKG = "openduo-kernel-#{PackageManifest::DEVICE}"
  KERNEL_DEFAULTS = <<~CONFIG
    # The kernel package's defaults (duo2-boot uses them when /etc/duo2/boot.conf
    # and the known-good duo2.conf say nothing): scripts/build-esp.sh's duo2.conf.
    DTB="sm8350-microsoft-surface-duo2-bringup-j.dtb"
    INITRD="/duo2/initrd-boot.img"
    OPTIONS="fw_devlink.sync_state=timeout mem_sleep_default=s2idle panic=30 console=tty0 quiet duo2.boot=root rw fw_devlink=permissive arm-smmu.disable_bypass=0 printk.devkmsg=on hung_task_panic=1 softlockup_panic=1 nmi_watchdog=panic fbcon=map:1 vt.global_cursor_default=0"
  CONFIG
  MODULE_EXCLUDES = %w[build source modules.alias* modules.dep* modules.symbols*
    modules.devname modules.softdep modules.weakdep modules.builtin.alias.bin modules.builtin.bin].freeze
  PINNED = %w[libcamera0.7 libcamera-ipa libcamera-tools libcamera-v4l2 gstreamer1.0-libcamera
    pipewire pipewire-* libpipewire-* libspa-0.2-* gstreamer1.0-pipewire].freeze
  REQUIRED = {
    "components" => %i[stage version], "release" => %i[stamp changelog os_release version],
    "keyring" => %i[key url version], "kernel" => %i[release kversion modules boot], "meta" => %i[version]
  }.freeze

  module_function

  def fields(pkg, version, arch, args, section: "misc", priority: "optional")
    [["Package", pkg], ["Version", version], ["Architecture", arch], ["Maintainer", args[:maintainer]],
      ["Section", section], ["Priority", priority]]
  end

  def package(root, fields, args, summary, description, **options)
    fields += [["Homepage", args[:homepage]], ["Description", DebianPackage.description(summary, description)]]
    DebianPackage.build(root, fields, args[:out], args[:epoch], **options)
  end

  def root_for(args, pkg)
    root = File.join(args[:work], pkg)
    FileUtils.rm_rf(root)
    root
  end

  def component_scripts(pkg, spec)
    env = spec.fetch("env", {}).sort.map { |key, value| "#{key}=#{value}" }.join(" ")
    postinst = DebianPackage.render("component.postinst", {
      "PKG" => pkg,
      "COMPONENT" => spec.fetch("component"),
      "USER_LINE" => spec["user"] ? "U=$(gui_user)" : ": no GUI user needed",
      "ARGS" => spec["user"] ? '"$U"' : "",
      "ENV" => env.empty? ? "" : "env #{env} ",
      "ENABLE" => spec.fetch("enable", []).empty? ? "$(:)" : spec["enable"].join(" "),
      "RESTART" => spec.fetch("restart", []).empty? ? "$(:)" : spec["restart"].join(" "),
      "REBOOT" => spec["reboot"] ? "yes" : "no"
    })
    {"postinst" => postinst}
  end

  def components(args)
    packages = PackageManifest.load(args[:manifest])
    only = args[:only]
    unknown = only - packages.keys
    raise ArgumentError, "unknown packages: #{unknown.sort.join(', ')}" unless unknown.empty?

    packages.sort.each do |pkg, spec|
      next if !only.empty? && !only.include?(pkg)

      component = spec.fetch("component")
      source = File.join(args[:stage], component)
      unless File.file?(File.join(source, "install-files.sh"))
        raise ArgumentError, "#{pkg}: #{source} is not staged (no install-files.sh)"
      end

      root = root_for(args, pkg)
      destination = File.join(root, "usr/lib/openduo/components", component)
      FileUtils.mkdir_p(File.dirname(destination))
      FileUtils.cp_r(source, destination, preserve: true, dereference_root: false)
      DebianPackage.doc(root, pkg, spec.fetch("license", PackageManifest::DEFAULT_LICENSE))
      control = fields(pkg, args[:version], spec.fetch("arch"), args)
      control += [["Depends", spec.fetch("depends", [])], ["Recommends", spec.fetch("recommends", [])]]
      puts package(root, control, args, spec.fetch("summary"), spec.fetch("description"),
        scripts: component_scripts(pkg, spec))
    end
  end

  def changes_field(markdown, limit = 3)
    sections = []
    markdown.each_line(chomp: true) do |line|
      if (heading = /\A## \[([^\]]+)\](?:\s*-\s*(\S+))?/.match(line))
        break if sections.size >= limit

        sections << {heading: "## [#{heading[1]}]#{' - ' + heading[2] if heading[2]}", lines: []}
      elsif !sections.empty? && !(line.start_with?("[") && line.include?("]: "))
        sections.last[:lines] << line
      end
    end
    text = sections.map do |section|
      body = section[:lines].join("\n").sub(/\A\n+/, "").sub(/\n+\z/, "")
      "#{section[:heading]}\n#{body}"
    end.join("\n\n").sub(/\n+\z/, "")
    return " ." if text.empty?

    text.lines(chomp: true).map { |line| " #{line.strip.empty? ? '.' : line}" }.join("\n")
  end

  def release(args)
    pkg = "openduo-release"
    root = root_for(args, pkg)
    dir = File.join(root, "usr/lib/openduo/release")
    FileUtils.mkdir_p(dir)
    IO.copy_stream(args[:stamp], File.join(dir, "duo2-release"))
    IO.copy_stream(args[:os_release], File.join(dir, "install-os-release.sh"))
    DebianPackage.doc(root, pkg, extra: {"CHANGELOG.md" => args[:changelog]})
    control = fields(pkg, args[:version], "all", args, section: "admin")
    control += [["Depends", %w[base-files dpkg]], ["OpenDuo-Changes", "\n#{changes_field(File.read(args[:changelog]))}"]]
    description = <<~DESCRIPTION
      /etc/duo2-release (Settings > About, bug reports) and /etc/os-release
      (NAME=OpenDuo, ID_LIKE=debian). Its OpenDuo-Changes field carries the
      newest CHANGELOG.md sections for Settings > Updates.
    DESCRIPTION
    puts package(root, control, args, "OpenDuo's version and build stamp", description,
      scripts: {"postinst" => DebianPackage.render("release.postinst", {"PKG" => pkg})})
  end

  def sources_text(url)
    <<~SOURCES
      # OpenDuo's own packages (docs/UPDATES.md); Debian's repositories stay for the base.
      # The testing channel is a second file beside this one (Settings > Updates,
      # developer mode: openduo-testing.sources).
      Types: deb
      URIs: #{url}
      Suites: stable
      Components: main
      Architectures: arm64
      Signed-By: /usr/share/keyrings/openduo-archive-keyring.asc
    SOURCES
  end

  def preferences_text
    <<~PREFERENCES
      # OpenDuo builds of Debian packages win over Debian's own (docs/UPDATES.md):
      # libcamera 0.7.2 (trixie's 0.4.0 has no helpers for these sensors) and
      # pipewire rebuilt against it. A Debian security fix to them means a
      # rebuild (camera/build-debs.sh; duo2-update check says so).
      Package: #{PINNED.join(' ')}
      Pin: release o=OpenDuo
      Pin-Priority: 990
    PREFERENCES
  end

  def keyring(args)
    url = args[:url]
    unless url.match?(/\A(?:https:\/\/|file:\/)\S+\z/)
      raise ArgumentError, "keyring: --url must be the repository's https URL (file:/ for a test)"
    end

    pkg = "openduo-archive-keyring"
    root = root_for(args, pkg)
    path = File.join(root, "usr/share/keyrings", "#{pkg}.asc")
    FileUtils.mkdir_p(File.dirname(path))
    IO.copy_stream(args[:key], path)
    sources = "/etc/apt/sources.list.d/openduo.sources"
    preferences = "/etc/apt/preferences.d/openduo"
    DebianPackage.write(File.join(root, sources), sources_text(url.sub(%r{/+\z}, "")))
    DebianPackage.write(File.join(root, preferences), preferences_text)
    DebianPackage.doc(root, pkg)
    control = fields(pkg, args[:version], "all", args, section: "admin", priority: "important")
    control << ["Depends", ["apt (>= 2.6)"]]
    puts package(root, control, args, "OpenDuo's repository key, its sources and pins",
      "The OpenDuo archive signing key, the deb822 sources file (signed-by) and the\n" \
      "pins that keep OpenDuo's rebuilds of Debian packages.", conffiles: [sources, preferences])
  end

  def copy_modules(source, destination)
    FileUtils.mkdir_p(destination)
    Dir.children(source).each do |name|
      next if MODULE_EXCLUDES.any? { |glob| File.fnmatch?(glob, name) }

      src = File.join(source, name)
      dst = File.join(destination, name)
      if File.directory?(src) && !File.symlink?(src)
        copy_modules(src, dst)
      else
        FileUtils.cp_r(src, dst, preserve: true, dereference_root: false)
      end
    end
    File.chmod(File.stat(source).mode & 0o7777, destination)
  end

  def kernel(args)
    rel = args[:release]
    pkg = "#{KERNEL_PKG}-#{rel}"
    raise ArgumentError, "kernel: #{pkg} is not a package name" unless PackageManifest::NAME.match?(pkg)

    mods = File.join(args[:modules], rel)
    raise ArgumentError, "kernel: no modules in #{mods}" unless File.directory?(mods)

    root = root_for(args, pkg)
    copy_modules(mods, File.join(root, "usr/lib/modules", rel))
    base = File.join(root, "usr/lib/openduo/kernel", rel)
    dtb_dir = File.join(args[:boot], "dts/qcom")
    dtbs = Dir.children(dtb_dir).grep(/\Asm8350-microsoft-surface-duo2.*\.dtb\z/).sort
    raise ArgumentError, "kernel: no Surface Duo 2 DTB in #{args[:boot]}" if dtbs.empty?

    FileUtils.mkdir_p(File.join(base, "dtbs/qcom"))
    IO.copy_stream(File.join(args[:boot], "Image"), File.join(base, "Image"))
    dtbs.each { |name| IO.copy_stream(File.join(dtb_dir, name), File.join(base, "dtbs/qcom", name)) }
    IO.copy_stream(args[:config], File.join(base, "config")) if args[:config]
    File.write(File.join(base, "boot.env"), KERNEL_DEFAULTS)
    DebianPackage.doc(root, pkg, "GPL-2.0-only")
    control = fields(pkg, args[:kversion], "arm64", args, section: "kernel")
    control += [["Depends", %w[kmod openduo-maint]], ["Provides", ["openduo-kernel"]]]
    scripts = %w[postinst prerm postrm].to_h do |name|
      [name, DebianPackage.render("kernel.#{name}", {"PKG" => pkg, "RELEASE" => rel})]
    end
    puts package(root, control, args, "OpenDuo's Linux #{rel} for the Surface Duo 2",
      "The kernel Image, the Surface Duo 2 device trees and the modules of the build\n" \
      "#{rel}. Installing it puts it on the ESP with its own boot entry, tried\n" \
      "three times before the previous kernel comes back (duo2-boot).", scripts: scripts)
  end

  def meta(args)
    packages = PackageManifest.load(args[:manifest])
    if args[:release]
      raise ArgumentError, "meta: --kversion is required with --release" unless args[:kversion]

      root = root_for(args, KERNEL_PKG)
      DebianPackage.doc(root, KERNEL_PKG, "GPL-2.0-only")
      control = fields(KERNEL_PKG, args[:kversion], "arm64", args, section: "kernel")
      control << ["Depends", ["#{KERNEL_PKG}-#{args[:release]} (= #{args[:kversion]})"]]
      puts package(root, control, args, "OpenDuo's kernel for the Surface Duo 2 (always the newest)",
        "Depends on the newest kernel build; older ones stay until\n" \
        "duo2-updates removes them (the previous good one is kept).")
    end

    pkg = "openduo-#{PackageManifest::DEVICE}"
    root = root_for(args, pkg)
    DebianPackage.doc(root, pkg)
    dependencies = packages.keys.sort.map { |name| "#{name} (>= #{args[:version]})" }
    dependencies += ["openduo-release (>= #{args[:version]})", "openduo-archive-keyring", KERNEL_PKG]
    control = fields(pkg, args[:version], "arm64", args, section: "metapackages")
    control << ["Depends", dependencies]
    puts package(root, control, args, "OpenDuo for the Surface Duo 2: the whole system",
      "Every OpenDuo package for the Surface Duo 2, its kernel and the\nrepository's key.")
  end

  def run(argv)
    command = argv.shift
    required = REQUIRED[command]
    raise ArgumentError, "expected build command: #{REQUIRED.keys.join(', ')}" unless required

    args = {
      manifest: PackageManifest::PATH,
      maintainer: ENV.fetch("OPENDUO_MAINTAINER", "").empty? ? DEFAULT_MAINTAINER : ENV["OPENDUO_MAINTAINER"],
      homepage: ENV.fetch("OPENDUO_HOMEPAGE", ""),
      only: []
    }
    if (start = argv.index("--only"))
      finish = (start + 1 ... argv.length).find { |i| argv[i].start_with?("-") } || argv.length
      args[:only] = argv.slice!(start...finish).drop(1)
    end
    parser = OptionParser.new do |options|
      options.banner = "Usage: pkgtool build #{command} [options]" + (command == "components" ? " [--only PKG...]" : "")
      %i[manifest stage out work version kversion maintainer homepage stamp changelog os_release key url
        release modules boot config].each do |key|
        options.on("--#{key.to_s.tr('_', '-')} VALUE") { |value| args[key] = value }
      end
      options.on("--epoch SECONDS", Integer) { |value| args[:epoch] = value }
    end
    parser.parse!(argv)
    raise ArgumentError, "unexpected arguments: #{argv.join(' ')}" unless argv.empty?

    (%i[out epoch] + required).each do |key|
      raise ArgumentError, "missing --#{key.to_s.tr('_', '-')}" unless args[key]
    end
    args[:work] ||= File.join(args[:out], ".work")
    %i[version kversion].each do |key|
      value = args[key]
      if value && !value.match?(/\A[0-9][0-9A-Za-z.+~]*\z/)
        raise ArgumentError, "not a package version: #{value.inspect}"
      end
    end
    public_send(command, args)
  end
end
