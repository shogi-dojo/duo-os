require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../lib/build"
require_relative "../lib/version"

class TestPackaging < Minitest::Test
  REPO = File.expand_path("../..", __dir__)
  TOOL = File.join(REPO, "packaging/pkgtool")
  EPOCH = 1_794_872_280
  VERSION = "0.1.0~dev+20261116233800.gabcdef1"
  KERNEL = "7.3.4-duo2-gabcdef1"
  KVERSION = "7.3.4+20261116233800.gabcdef1"

  def test_version_order
    packages = [
      PackageVersion.deb_version("0.1.0-dev", EPOCH, "fffffff"),
      PackageVersion.deb_version("0.1.0-dev", EPOCH + 1, "0000000"),
      PackageVersion.deb_version("0.1.0", EPOCH - 86_400, "abcdef1"),
      PackageVersion.deb_version("0.1.1-dev", EPOCH - 172_800, "abcdef1"),
      PackageVersion.deb_version("0.2.0-rc1", EPOCH, "abcdef1"),
      PackageVersion.deb_version("0.2.0", EPOCH, "abcdef1")
    ]
    packages.each_cons(2) { |a, b| assert system("dpkg", "--compare-versions", a, "lt", b), [a, b].inspect }
    assert_equal "#{VERSION}.dirty", PackageVersion.deb_version("0.1.0-dev\n", EPOCH, "abcdef1", dirty: true)
    assert_equal ["7.3.4", "abcdef1", true], PackageVersion.kernel_release_parts("#{KERNEL}-dirty")
    assert_equal KVERSION, PackageVersion.kernel_version(KERNEL, EPOCH)
    assert_raises(ArgumentError) { PackageVersion.deb_version("v0.1.0", EPOCH, "abcdef1") }
    assert_raises(ArgumentError) { PackageVersion.deb_version("0.1.0", EPOCH, "abc") }
    assert_raises(ArgumentError) { PackageVersion.kernel_release_parts("7.3.4") }
  end

  def test_manifest_validation
    spec = {"component" => "test", "arch" => "all", "summary" => "summary", "description" => "description"}
    assert_empty PackageManifest.check_spec("openduo-test", spec)
    assert_equal ["a device package's name ends in -surface-duo2"],
      PackageManifest.check_spec("openduo-test", spec.merge("device" => true))
    assert_equal ["depends: plain names only"],
      PackageManifest.check_spec("openduo-test", spec.merge("depends" => ["package (>= 1)"]))
    refute_empty PackageManifest.check_spec("openduo-test-surface-duo2", spec)
    refute_empty PackageManifest.check_spec("openduo-test", spec.merge("arch" => "amd64"))
  end

  def test_manifest_installers_and_rendered_scripts
    dirs = {
      "duo-wc" => "compositor/duo-wc", "duo-shell" => "shell/duo-shell",
      "duo-apps" => "shell/duo-apps", "duo-settings" => "shell/duo-settings",
      "duo-screencast" => "shell/duo-screencast", "plymouth" => "rootfs/plymouth",
      "nibfair" => "apps/nibfair"
    }
    stage = File.read(File.join(REPO, "scripts/lib/stage-components.sh"))
    packages = PackageManifest.load
    %w[touch sensors].each { |name| assert packages.fetch("openduo-#{name}-surface-duo2")["device"] }
    packages.each do |name, spec|
      component = spec.fetch("component")
      assert_includes stage, component
      assert File.file?(File.join(REPO, dirs.fetch(component, component), "install-files.sh")), name
      assert spec.fetch("check", []).all? { |value| value.start_with?("/", "enabled:", "enabled-global:") }, name
      assert name.end_with?("-surface-duo2") if spec["device"]

      script = PackageBuild.component_scripts(name, spec).fetch("postinst")
      refute_match(/@[A-Z_]+@/, script)
      assert_includes script, "install-files.sh"
      assert_includes script, 'install-files.sh "$U"' if spec["user"]
      _, error, ok = Open3.capture3("sh", "-n", stdin_data: script)
      assert ok.success?, error
    end
    dev = PackageBuild.component_scripts("openduo-devmode", packages.fetch("openduo-devmode"))
    assert_includes dev.fetch("postinst"), "env DEVELOPER_MODE=off sh ./install-files.sh"
    %w[postinst prerm postrm].each do |name|
      script = DebianPackage.render("kernel.#{name}", {"PKG" => "openduo-kernel-test", "RELEASE" => KERNEL})
      refute_match(/@[A-Z_]+@/, script)
      _, error, ok = Open3.capture3("sh", "-n", stdin_data: script)
      assert ok.success?, error
    end
    assert_raises(ArgumentError) { DebianPackage.render("kernel.postinst", {"PKG" => "p"}) }
  end

  def test_control_fields
    assert_equal "Summary\n first\n second\n .\n third",
      DebianPackage.description("Summary", "first\nsecond\n\nthird")
    fields = [["Package", "openduo-test"], ["Depends", ["a", "b (>= 1)"]], ["Recommends", []],
      ["OpenDuo-Changes", "\n ## [0.1.0]\n .\n - x"], ["Description", "s\n l"]]
    assert_equal "Package: openduo-test\nDepends: a, b (>= 1)\nOpenDuo-Changes:\n ## [0.1.0]\n .\n - x\nDescription: s\n l\n",
      DebianPackage.control_text(fields)
    markdown = "## [Unreleased]\n\n- One\n\n## [0.1.0] - 2026-10-01\n\n- Two\n\n[0.1.0]: https://example.org\n"
    assert_equal " ## [Unreleased]\n - One\n .\n ## [0.1.0] - 2026-10-01\n - Two",
      PackageBuild.changes_field(markdown)
    assert_includes PackageBuild.sources_text("https://example.org/apt"), "Signed-By: /usr/share/keyrings/openduo-archive-keyring.asc"
    assert_includes PackageBuild.preferences_text, "Pin: release o=OpenDuo\nPin-Priority: 990"
  end

  def test_cli_queries
    assert_equal "duo-apps firewall\n", cli("components", "openduo-firewall", "openduo-duo-apps")
    assert_includes cli("depends").split, "systemd"
    assert_includes cli("checks").lines(chomp: true), "openduo-firewall /etc/duo-firewall/firewall.nft"
    version_path = File.join(REPO, "VERSION")
    expected = PackageVersion.deb_version(File.read(version_path), EPOCH, "abcdef1")
    assert_equal "#{expected}\n", cli("version", version_path, EPOCH.to_s, "abcdef1")
  end

  def test_component_package_is_reproducible
    Dir.mktmpdir("duo-packaging") do |dir|
      stage = File.join(dir, "stage")
      source = File.join(stage, "firewall")
      FileUtils.mkdir_p(source)
      File.write(File.join(source, "install-files.sh"), "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, File.join(source, "install-files.sh"))
      File.write(File.join(source, "fixture.conf"), "fixture\n")
      File.symlink("fixture.conf", File.join(source, "link"))
      version = ["--version", VERSION, "--epoch", EPOCH.to_s, "--stage", stage, "--only", "openduo-firewall"]
      first = cli("build", "components", "--out", File.join(dir, "first"), *version).strip
      second = cli("build", "components", "--out", File.join(dir, "second"), *version).strip
      assert_equal Digest::SHA256.file(first).hexdigest, Digest::SHA256.file(second).hexdigest
      fields, error, ok = Open3.capture3("dpkg-deb", "-f", first)
      assert ok.success?, error
      assert_includes fields, "Package: openduo-firewall"
      assert_includes fields, "Version: #{VERSION}"
      assert_includes fields, "Depends: nftables, systemd-resolved"
    end
  end

  private

  def cli(*args)
    output, error, status = Open3.capture3(RbConfig.ruby, TOOL, *args)
    assert status.success?, error
    output
  end
end
