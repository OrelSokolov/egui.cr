# SingleInstance: the socket gate (src/egui/single_instance.cr).
# Headless core coverage — the acquire/probe/forward/stale-cleanup
# logic needs no driver (SystemPorts::Window.focus is the headless
# no-op there). The window-raise half is driver territory: eyeballed
# per AGENTS.md.
require "../src/egui"
require "spec"

def with_single_instance(app_id : String, &)
  Egui::SingleInstance.release
  yield
ensure
  Egui::SingleInstance.release
end

describe Egui::SingleInstance do
  it "grants the first copy and refuses the second" do
    with_single_instance("spec-first") do
      Egui::SingleInstance.acquire("spec-first").should be_true
      # The second copy's probe: the socket is live (our own server
      # answers the connect) → refused.
      Egui::SingleInstance.acquire("spec-first").should be_false
    end
  end

  it "cleans up a stale socket left by a crashed copy" do
    id = "spec-stale-#{rand(UInt32)}"
    path = Egui::SingleInstance.socket_path(id).not_nil!

    begin
      # A crashed owner leaves a corpse behind (a live server's #close
      # unlinks the file, so only a kill -9 produces one). The file
      # answers no probe → stale → removed and rebound. (A plain file
      # walks the exact probe-fails path; ENOTSOCK reads as dead.)
      File.write(path, "corpse")

      File.exists?(path).should be_true
      Egui::SingleInstance.acquire(id).should be_true
      # acquire rebinds over the corpse — the path is a live socket
      # (owned by us) now.
      File.exists?(path).should be_true
    ensure
      Egui::SingleInstance.release
    end
  end

  it "fails open when the lock is unavailable" do
    id = "spec-open-#{rand(UInt32)}"
    path = Egui::SingleInstance.socket_path(id).not_nil!

    begin
      # Occupy the path with a directory: the probe reads dead, the
      # unlink cannot remove it, the bind fails → warn + true (the
      # feature never blocks the app).
      Dir.mkdir(path)
      Egui::SingleInstance.acquire(id).should be_true
    ensure
      Dir.delete(path) rescue nil
      Egui::SingleInstance.release
    end
  end

  it "forwards focus + args to the live copy" do
    with_single_instance("spec-forward") do
      Egui::SingleInstance.acquire("spec-forward").should be_true
      Egui::SingleInstance.listen

      # The second copy's half: forward "focus" + argv lines.
      Egui::SingleInstance.forward("spec-forward",
        ["--open", "file.txt"])

      # The listener fiber parks the args; poll until they land
      # (fiber scheduling, not a blocking channel — sleep parks this
      # fiber so the event loop can service the accept).
      deadline = Time.instant + 2.seconds
      until (args = Egui::SingleInstance.take_second_launch_args) ||
            Time.instant > deadline
        sleep 10.milliseconds
      end
      args.should eq ["--open", "file.txt"]

      # Consuming: the next take is empty until a new message.
      Egui::SingleInstance.take_second_launch_args.should be_nil
    end
  end

  it "forward is best-effort when no owner answers" do
    id = "spec-dead-#{rand(UInt32)}"
    # Nobody acquired; forward must not raise.
    Egui::SingleInstance.forward(id, ["x"]).should be_nil
  end
end
