require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "socket"
require "timeout"
require "tmpdir"

class TestDuoVm < Minitest::Test
  VM = File.expand_path("../duo-vm.sh", __dir__)

  def test_run_and_headless_forward_qemu_arguments
    Dir.mktmpdir do |dir|
      %w[Image rootfs.qcow2].each { |name| FileUtils.touch(File.join(dir, name)) }
      qemu = File.join(dir, "qemu-system-aarch64")
      File.write(qemu, "#!/bin/sh\nprintf '%s\\n' \"\$@\"\n")
      File.chmod(0o755, qemu)
      env = {
        "PATH" => "#{dir}:#{File.dirname(RbConfig.ruby)}:#{ENV.fetch('PATH')}",
        "DUO_VM_OUT" => dir, "DUO_VM_RUN" => File.join(dir, "run"), "DUO_VM_SSH" => "4322",
        "DUO_VM_APPEND" => "example=1"
      }

      %w[run headless].each do |mode|
        output, error, status = Open3.capture3(env, VM, mode)
        assert status.success?, error
        assert_includes output, "-kernel\n#{dir}/Image\n"
        assert_includes output, "hostfwd=tcp:127.0.0.1:4322-:22"
        assert_includes output, " fbcon=map:1 example=1\n"
        assert_includes output, "virtio-gpu-pci,id=video0,max_outputs=2"
        assert_includes output, mode == "headless" ? "-daemonize\n" : "-display\ncocoa,show-cursor=on\n"
      end
    end
  end

  def test_shot_skips_qmp_events_and_preserves_filename
    Dir.mktmpdir("duo-vm", "/tmp") do |dir|
      prefix = File.join(dir, 'shot "both"')
      socket_path = File.join(dir, "qmp.sock")
      UNIXServer.open(socket_path) do |server|
        thread = Thread.new do
          2.times.map do
            socket = server.accept
            begin
              socket.puts '{"QMP":{}}'
              capabilities = JSON.parse(socket.readline)
              socket.puts '{"event":"RESET"}', '{"return":{}}'
              request = JSON.parse(socket.readline)
              socket.puts '{"return":{}}'
              [capabilities, request]
            ensure
              socket.close
            end
          end
        end
        output, error, status = Timeout.timeout(10) { Open3.capture3({"DUO_VM_RUN" => dir}, VM, "shot", prefix) }
        assert status.success?, error
        assert_equal [1, 2].map { |panel| "#{prefix}-DSI-#{panel}.png" }, output.lines(chomp: true)
        Timeout.timeout(10) { thread.value }.each_with_index do |(capabilities, request), head|
          assert_equal "qmp_capabilities", capabilities.fetch("execute")
          assert_equal "screendump", request.fetch("execute")
          assert_equal head, request.fetch("arguments").fetch("head")
          assert_equal "#{prefix}-DSI-#{head + 1}.png", request.fetch("arguments").fetch("filename")
        end
      end
    end
  end

  def test_stop_is_successful_with_no_running_vm
    Dir.mktmpdir do |dir|
      _, error, status = Open3.capture3({"DUO_VM_RUN" => dir}, VM, "stop")
      assert status.success?, error
    end
  end
end
