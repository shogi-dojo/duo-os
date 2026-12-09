#!/usr/bin/env ruby
# Build the native sensor programs for Debian ARM64.
require "fileutils"

name = ARGV.fetch(0)
directory, source = {
  "duo-brightness" => ["duo-brightness", "duo_brightness.nim"],
  "duo2-ssc" => ["duo-posed", "duo2_ssc.nim"],
  "duo-posed" => ["duo-posed", "duo_posed.nim"]
}.fetch(name)
repo = File.expand_path("..", __dir__)
output = File.join(__dir__, directory, "out")
image = "duo-nim-arm64:2.4.2-trixie"
FileUtils.mkdir_p(output)

system("docker", "build", "-q", "--platform", "linux/arm64", "-t", image,
       File.join(repo, "build/nim-arm64"), out: File::NULL, exception: true)
exec("docker", "run", "--rm", "--platform", "linux/arm64", "--user", "#{Process.uid}:#{Process.gid}",
     "-v", "#{File.join(repo, 'nim')}:/src:ro", "-v", "#{output}:/out", image,
     "nim", "c", "--hints:off", "-d:release", "--nimcache:/out/nimcache",
     "-o:/out/#{name}", "/src/#{source}")
