#!/usr/bin/env ruby
# Write the OpenDuo build stamp consumed by images, packages and Settings.

require "open3"

def git_value(repo, *args)
  output, _, status = Open3.capture3("git", "-C", repo, *args)
  output.chomp if status.success?
rescue Errno::ENOENT
  nil
end

repo = ARGV.first || File.expand_path("../..", __dir__)
if ARGV.length > 1
  abort "usage: #{File.basename($PROGRAM_NAME)} [REPO]"
end
version_path = File.join(repo, "VERSION")
version = File.file?(version_path) ? File.read(version_path).delete(" \t\r\n") : ""
hash = git_value(repo, "rev-parse", "--short=7", "HEAD") || "unknown"
dirty = git_value(repo, "status", "--porcelain", "--untracked-files=no").to_s.empty? ? "" : "-dirty"

epoch = ENV["SOURCE_DATE_EPOCH"]
begin
  built = epoch.nil? || epoch.empty? ? Time.now.utc : Time.at(Integer(epoch, 10)).utc
rescue ArgumentError, RangeError
  abort "release-stamp: SOURCE_DATE_EPOCH must be a Unix timestamp"
end

puts "openduo=#{version.empty? ? 'unknown' : version}"
puts "build=#{built.strftime('%Y%m%d')}.#{hash}#{dirty}"
puts "version=#{git_value(repo, 'describe', '--always', '--tags') || 'unknown'}"
puts "branch=#{git_value(repo, 'branch', '--show-current')}"
puts "built=#{built.strftime('%Y-%m-%dT%H:%M:%SZ')}"
