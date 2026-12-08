require "minitest/autorun"
require "open3"
require "rbconfig"
require "tempfile"

class TestGenFeatured < Minitest::Test
  SOFTWARE = File.expand_path("../software", __dir__)
  GENERATOR = File.join(SOFTWARE, "gen-featured.rb")

  def test_checked_in_catalog
    output, error, status = generate(File.join(SOFTWARE, "works-on-duo.txt"))
    assert status.success?, error
    assert_equal File.read(File.join(SOFTWARE, "works-on-duo.xml")), output
  end

  def test_comments_suffixes_order_and_xml_escaping
    with_list("# heading\n\norg.example.B.desktop\ttried # note\norg.example.A&<>\tdeclared\n") do |path|
      output, error, status = generate(path)
      assert status.success?, error
      assert_equal [
        "org.example.B", "org.example.B.desktop",
        "org.example.A&amp;&lt;&gt;", "org.example.A&amp;&lt;&gt;.desktop"
      ], output.scan(%r{<id>(.*?)</id>}).flatten
    end
  end

  def test_invalid_or_missing_status_produces_no_xml
    ["org.example.B\tunknown", "org.example.B"].each do |invalid|
      with_list("org.example.A\ttried\n#{invalid}\n") do |path|
        output, error, status = generate(path)
        refute status.success?
        assert_empty output
        assert_includes error, "#{path}: org.example.B: status must be tried or declared"
      end
    end
  end

  def test_missing_input_reports_usage
    output, error, status = generate
    refute status.success?
    assert_empty output
    assert_includes error, "usage: gen-featured.rb works-on-duo.txt"
  end

  private

  def generate(*args)
    Open3.capture3(RbConfig.ruby, GENERATOR, *args)
  end

  def with_list(contents)
    Tempfile.create do |file|
      file.write(contents)
      file.flush
      yield file.path
    end
  end
end
