#!/usr/bin/env ruby
# Build the automatic brightness daemon for Debian ARM64.
require "fileutils"

repo = File.expand_path("../..", __dir__)
output = File.join(__dir__, "out")
image = "duo-nim-arm64:2.4.2-trixie"
FileUtils.mkdir_p(output)

system("docker", "build", "-q", "--platform", "linux/arm64", "-t", image,
       File.join(repo, "build/nim-arm64"), out: File::NULL, exception: true)
exec("docker", "run", "--rm", "--platform", "linux/arm64", "--user", "#{Process.uid}:#{Process.gid}",
     "-v", "#{File.join(repo, 'nim')}:/src:ro", "-v", "#{output}:/out", image,
     "nim", "c", "--hints:off", "-d:release", "--nimcache:/out/nimcache",
     "-o:/out/duo-brightness", "/src/duo_brightness.nim")
