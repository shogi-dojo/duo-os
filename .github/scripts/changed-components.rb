# Write the component matrix and output variables for CI.
require "json"
require "open3"

def git_paths(*args)
  output, status = Open3.capture2("git", *args)
  abort "git #{args.first} failed (#{status.exitstatus})" unless status.success?

  output.split("\0")
end

def changed_files(event, base, head)
  case event
  when "pull_request"
    git_paths("diff", "--name-only", "-z", "#{base}...#{head}")
  when "push"
    git_paths("diff", "--name-only", "-z", base, head) unless base.empty? || base.match?(/\A0+\z/)
  end
end

files = changed_files(ENV.fetch("EVENT"), ENV.fetch("BASE", ""), ENV.fetch("HEAD", ""))
files = nil if files&.intersect?([".github/workflows/ci.yml", ".github/scripts/changed-components.rb"])
hit = ->(*prefixes) { files.nil? || files.any? { |path| path.start_with?(*prefixes) } }

python_components = %w[android battery devmode homecrypt hotspot maint power scripts telephony
  shell/duo-settings shell/duo-shell shell/duo-screencast sensors/duo-posed sensors/duo-brightness]
extra_python_triggers = {
  "devmode" => ["scripts/check-personal-data"],
  "shell/duo-shell" => ["homecrypt/"]
}
python = python_components.filter_map do |component|
  next unless hit.call("#{component}/", *extra_python_triggers.fetch(component, []))

  sensor = component.start_with?("sensors/")
  {
    name: File.basename(component), dir: component,
    start: sensor ? "." : "tests", pattern: sensor ? "test_*.py" : "test*.py"
  }
end

lint_components = %w[power telephony hotspot sensors android maint battery camera video devmode
  firewall homecrypt rootfs scripts shell/duo-settings touch shell/duo-shell shell/duo-screencast
  shell/duo-apps compositor/duo-wc apps/nibfair apps/claude]
lint = lint_components.filter_map do |component|
  { component: component, advisory: false } if hit.call("#{component}/", "scripts/lint-services")
end

patches = if files
  files.select { |path| path.start_with?("kernel/") && path.end_with?(".patch") && File.exist?(path) }
else
  git_paths("ls-files", "-z", "kernel/*.patch")
end

outputs = {
  py: python,
  lint: lint,
  touch: hit.call("touch/"),
  nim: hit.call("nim/", "apps/claude/", "scripts/tests/filter_export_fixture.py",
    "scripts/tests/release_audit_fixture.py", "scripts/build-release.sh", "battery/", "build/nim-arm64/", "Makefile"),
  netns: hit.call("firewall/", "hotspot/", "android/firewall.nft"),
  duowc: hit.call("compositor/duo-wc/"),
  nibfair: hit.call("apps/nibfair/"),
  kernel: hit.call("kernel/patches/"),
  patches: patches,
  files: files ? files.select { |path| File.file?(path) } : ["--all"]
}

File.open(ENV.fetch("GITHUB_OUTPUT"), "a") do |out|
  outputs.each { |name, value| out.puts "#{name}=#{JSON.generate(value)}" }
end
puts(files ? "#{files.length} changed files" : "everything")
puts "Python tests: #{python.map { |row| row.fetch(:name) }.join(', ')}"
puts "Lint: #{lint.map { |row| row.fetch(:component) }.join(', ')}"
