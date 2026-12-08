require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"

class TestChangedComponents < Minitest::Test
  DETECTOR = File.expand_path("changed-components.rb", __dir__)

  def test_pull_request_preserves_filenames_and_cross_component_triggers
    with_repository do |repo, base|
      File.delete(File.join(repo, "kernel/patches/old.patch"))
      write(repo, "kernel/patches/review later.patch")
      write(repo, "homecrypt/new config.py")
      head = commit(repo)
      result = detect(repo, "pull_request", base, head)

      assert_equal ["homecrypt", "duo-shell"], result.fetch("py").map { |row| row.fetch("name") }
      assert_equal ["homecrypt/new config.py", "kernel/patches/review later.patch"], result.fetch("files")
      assert_equal ["kernel/patches/review later.patch"], result.fetch("patches")
      assert result.fetch("kernel")
      refute result.fetch("duowc")
    end
  end

  def test_push_uses_the_supplied_range
    with_repository do |repo, base|
      write(repo, "README.md")
      head = commit(repo)
      result = detect(repo, "push", base, head)
      assert_equal ["README.md"], result.fetch("files")
      assert_empty result.fetch("py")
      assert_empty result.fetch("lint")
    end
  end

  def test_manual_run_first_push_and_detector_changes_run_everything
    with_repository do |repo, base|
      write(repo, ".github/scripts/changed-components.rb")
      head = commit(repo)
      [["workflow_dispatch", ""], ["push", "0" * 40], ["pull_request", base]].each do |event, start|
        result = detect(repo, event, start, head)
        assert_equal ["--all"], result.fetch("files")
        assert result.fetch("duowc")
        assert_equal ["kernel/patches/old.patch"], result.fetch("patches")
      end
    end
  end

  private

  def with_repository
    Dir.mktmpdir do |repo|
      git(repo, "init", "-q")
      write(repo, "kernel/patches/old.patch")
      yield repo, commit(repo)
    end
  end

  def write(repo, relative)
    path = File.join(repo, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, relative)
  end

  def commit(repo)
    git(repo, "add", "-A")
    git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-qm", "fixture")
    git(repo, "rev-parse", "HEAD").strip
  end

  def git(repo, *args)
    output, error, status = Open3.capture3("git", *args, chdir: repo)
    assert status.success?, error
    output
  end

  def detect(repo, event, base, head)
    path = File.join(repo, "outputs")
    File.write(path, "")
    env = { "EVENT" => event, "BASE" => base, "HEAD" => head, "GITHUB_OUTPUT" => path }
    _, error, status = Open3.capture3(env, RbConfig.ruby, DETECTOR, chdir: repo)
    assert status.success?, error
    File.readlines(path, chomp: true).to_h do |line|
      name, json = line.split("=", 2)
      [name, JSON.parse(json)]
    end
  end
end
