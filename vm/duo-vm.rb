#!/usr/bin/env ruby
# Launch and control the Surface Duo 2 development VM on the Mac.

require "fileutils"
require "json"
require "socket"
require "timeout"

def qmp_line(connection)
  Timeout.timeout(5, IOError, "QMP reply timed out") { JSON.parse(connection.readline) }
end

def qmp(socket, command, arguments = nil)
  UNIXSocket.open(socket) do |connection|
    qmp_line(connection)
    {
      "qmp_capabilities" => nil,
      command => arguments
    }.each do |name, params|
      message = {execute: name}
      message[:arguments] = params if params
      connection.puts(JSON.generate(message))
      loop do
        response = qmp_line(connection)
        next if response.key?("event")

        raise IOError, response.fetch("error").fetch("desc") if response.key?("error")

        break
      end
    end
  end
end

def stop(socket)
  qmp(socket, "system_powerdown")
  20.times do
    sleep 1
    qmp(socket, "query-status")
  end
  qmp(socket, "quit")
rescue SystemCallError, IOError, JSON::ParserError
  # The guest or QEMU may already have exited.
end

root = File.expand_path("..", __dir__)
out = ENV.fetch("DUO_VM_OUT", File.expand_path("../vm-out", root))
run_dir = ENV.fetch("DUO_VM_RUN", "/tmp/duo-vm")
socket = File.join(run_dir, "qmp.sock")
ssh_port = ENV.fetch("DUO_VM_SSH", "2222")
mode = ARGV.first || "run"

case mode
when "shot"
  prefix = ARGV[1] || File.join(run_dir, "shot")
  2.times do |head|
    filename = "#{prefix}-DSI-#{head + 1}.png"
    qmp(socket, "screendump", {filename: filename, device: "video0", head: head, format: "png"})
    puts filename
  end
  exit
when "stop"
  stop(socket)
  exit
when "run", "gpu", "headless"
  # Launch below after checking the image and selecting a display backend.
else
  warn "usage: vm/duo-vm.sh [run|gpu|headless|shot [PREFIX]|stop]"
  exit 2
end

kernel = File.join(out, "Image")
disk = File.join(out, "rootfs.qcow2")
[kernel, disk].each do |path|
  abort "no #{path}: build it in duo-build (vm/build-vm.sh)" unless File.file?(path)
end

qemu = "qemu-system-aarch64"
gpu = "virtio-gpu-pci"
if mode == "gpu"
  qemu = File.join(root, "out-host", "qemu-utm")
  unless File.executable?(qemu) || system(File.join(__dir__, "utm", "build.sh"), out: File::NULL)
    abort "could not build qemu-utm"
  end
  gpu = "virtio-gpu-gl-pci"
end

FileUtils.mkdir_p(run_dir)
sim_socket = File.join(run_dir, "sim.sock")
FileUtils.rm_f([socket, sim_socket])

kernel_args = "root=/dev/vda rw rootwait console=ttyAMA0 duo2.vm=1 fbcon=map:1"
extra = ENV["DUO_VM_APPEND"]
kernel_args += " #{extra}" if extra && !extra.empty?
audio = mode == "headless" ? "none" : "coreaudio"
console = "file:#{File.join(run_dir, 'console.log')}"

args = [
  "-name", "duo-vm",
  "-machine", "virt,highmem=on", "-accel", "hvf", "-cpu", "host",
  "-smp", ENV.fetch("DUO_VM_CPUS", "6"), "-m", ENV.fetch("DUO_VM_MEM", "8G"),
  "-kernel", kernel, "-append", kernel_args,
  "-drive", "if=none,id=root,file=#{disk},format=qcow2,discard=unmap",
  "-device", "virtio-blk-pci,drive=root",
  "-device", "#{gpu},id=video0,max_outputs=2,xres=1344,yres=1892",
  "-device", "virtio-multitouch-pci",
  "-device", "virtio-keyboard-pci",
  "-device", "virtio-tablet-pci",
  "-device", "virtio-rng-pci",
  "-audiodev", "#{audio},id=snd",
  "-device", "virtio-sound-pci,audiodev=snd",
  "-netdev", "user,id=net0,hostfwd=tcp:127.0.0.1:#{ssh_port}-:22",
  "-device", "virtio-net-pci,netdev=net0",
  "-device", "virtio-serial-pci",
  "-chardev", "socket,id=sim,path=#{sim_socket},server=on,wait=off",
  "-device", "virtserialport,chardev=sim,name=duo.sim",
  "-qmp", "unix:#{socket},server=on,wait=off"
]

case mode
when "headless"
  args += ["-display", "none", "-serial", console, "-daemonize", "-pidfile", File.join(run_dir, "qemu.pid")]
when "gpu"
  # UTM's build exposes the GL frames through SPICE.
  utm = ENV.fetch("UTM_APP", "/Applications/UTM.app")
  spice = File.join(run_dir, "spice.sock")
  args += [
    "-L", File.join(utm, "Contents", "Resources", "qemu"), "-display", "none",
    "-spice", "unix=on,addr=#{spice},disable-ticketing=on,gl=on", "-serial", console
  ]
  puts "duo-vm (GPU): ssh -p #{ssh_port} duo@127.0.0.1; SPICE #{spice}; console #{run_dir}/console.log"
else
  args += ["-display", "cocoa,show-cursor=on", "-serial", "mon:stdio"]
end
exec(qemu, *args)
