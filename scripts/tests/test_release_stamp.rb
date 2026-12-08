require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"

class TestReleaseStamp < Minitest::Test
  STAMP = File.expand_path("../lib/release-stamp.rb", __dir__)

  def test_tag_branch_dirty_suffix_and_reproducible_utc_timestamp
    Dir.mktmpdir("duo release") do |repo|
      git(repo, "init", "-q", "-b", "fixture")
      write_version(repo, " 0.2.0\n")
      git(repo, "add", "VERSION")
      git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-qm", "fixture")
      git(repo, "tag", "v0.2.0")
      hash = git(repo, "rev-parse", "--short=7", "HEAD").strip
      File.write(File.join(repo, "ignored-untracked"), "")

      assert_equal [
        "openduo=0.2.0",
        "build=20260101.#{hash}",
        "version=v0.2.0",
        "branch=fixture",
        "built=2026-01-01T00:00:00Z"
      ], stamp(repo).lines(chomp: true)

      write_version(repo, "0.2.1\n")
      assert_includes stamp(repo), "build=20260101.#{hash}-dirty"
      git(repo, "checkout", "--detach", "-q")
      assert_includes stamp(repo), "branch=\n"
    end
  end

  def test_missing_repository_metadata
    Dir.mktmpdir do |repo|
      assert_equal [
        "openduo=unknown", "build=20260101.unknown", "version=unknown",
        "branch=", "built=2026-01-01T00:00:00Z"
      ], stamp(repo).lines(chomp: true)
    end
  end

  def test_invalid_epoch_emits_no_stamp
    Dir.mktmpdir do |repo|
      output, error, status = Open3.capture3(
        {"SOURCE_DATE_EPOCH" => "invalid"}, RbConfig.ruby, STAMP, repo
      )
      refute status.success?
      assert_empty output
      assert_includes error, "SOURCE_DATE_EPOCH"
    end
  end

  private

  def stamp(repo)
    out, error, status = Open3.capture3(
      {"SOURCE_DATE_EPOCH" => "1767225600", "TZ" => "Pacific/Honolulu"}, RbConfig.ruby, STAMP, repo
    )
    assert status.success?, error
    out
  end

  def write_version(repo, version)
    File.write(File.join(repo, "VERSION"), version)
  end

  def git(repo, *args)
    out, error, status = Open3.capture3("git", "-C", repo, *args)
    assert status.success?, error
    out
  end
end
