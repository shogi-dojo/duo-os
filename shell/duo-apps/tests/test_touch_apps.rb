require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "zlib"

class TestTouchApps < Minitest::Test
  GENERATOR = File.expand_path("../touch-apps.rb", __dir__)

  def test_dep11_combines_relations_and_sorts_unique_rows
    catalog = <<~YAML
      ---
      File: DEP-11
      ---
      Type: desktop-application
      ID: org.example.B
      Package: app-b
      Name: {C: Example B}
      Releases: [{version: '1.0', date: 2026-01-01}]
      Requires: [{control: touch}]
      Supports: [{display_length: {compare: le, value: 420}}]
      ---
      Type: web-application
      ID: org.example.A
      Recommends: [{control: touch}, {display_length: xsmall}]
      ---
      Type: web-application
      ID: org.example.A
      Recommends: [{control: touch}, {display_length: xsmall}]
      ---
      Type: desktop-application
      ID: org.example.C
      Requires: [{control: touch}, {display_length: {compare: ge, px: 300}}]
      ---
      Type: desktop-application
      ID: org.example.D
      Requires: [{control: keyboard}, {display_length: 240}]
    YAML
    assert_equal "org.example.A\t\t\norg.example.B\tapp-b\tExample B\n", scan("catalog.yml.gz", catalog)
  end

  def test_appstream_accepts_xml_and_gzip
    catalog = <<~XML
      <components>
        <component type="desktop">
          <id>org.example.A</id><bundle>app/example</bundle><name>A &amp; B</name>
          <supports><control> touch </control></supports>
          <requires><display_length compare="lt">420</display_length></requires>
        </component>
        <component type="desktop-application">
          <id>org.example.B</id>
          <supports><control>touch</control><display_length>421</display_length></supports>
        </component>
        <component type="addon">
          <id>org.example.C</id>
          <supports><control>touch</control><display_length>small</display_length></supports>
        </component>
      </components>
    XML
    %w[catalog.xml catalog.xml.gz].each do |name|
      assert_equal "org.example.A\tapp/example\tA & B\n", scan(name, catalog)
    end
  end

  def test_yaml_rejects_arbitrary_classes
    Dir.mktmpdir do |dir|
      path = File.join(dir, "catalog.yml")
      File.write(path, "--- !ruby/object:Object {}")
      output, error, status = Open3.capture3(RbConfig.ruby, GENERATOR, path)
      refute status.success?
      assert_empty output
      assert_includes error, "Object"
    end
  end

  private

  def scan(name, contents)
    Dir.mktmpdir do |dir|
      path = File.join(dir, name)
      if name.end_with?(".gz")
        Zlib::GzipWriter.open(path) { |file| file.write(contents) }
      else
        File.write(path, contents)
      end
      output, error, status = Open3.capture3(RbConfig.ruby, GENERATOR, path)
      assert status.success?, error
      return output
    end
  end
end
