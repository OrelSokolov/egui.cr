require "spec"
require "../src/egui"

# Egui::Busy — the fire-and-forget job: done/error pollable from the
# frame, the body off the worker thread, exceptions captured (never
# escaping the job), and the registry tracking live jobs only.

describe Egui::Busy do
  it "runs the body and flips done" do
    Egui::Busy.reset
    job = Egui::Busy.run("spec-ok") { }
    deadline = Time.instant + 5.seconds
    while !job.done? && Time.instant < deadline
      sleep 5.milliseconds
    end
    job.done?.should be_true
    job.failed?.should be_false
    job.error.should be_nil
  end

  it "captures the body's exception as error" do
    Egui::Busy.reset
    job = Egui::Busy.run("spec-err") { raise "boom" }
    deadline = Time.instant + 5.seconds
    while !job.done? && Time.instant < deadline
      sleep 5.milliseconds
    end
    job.done?.should be_true
    job.failed?.should be_true
    job.error.should eq("boom")
  end

  it "tracks running jobs and prunes finished ones" do
    Egui::Busy.reset
    started = Channel(Nil).new
    release = Channel(Nil).new
    Egui::Busy.run("spec-running") { started.send(nil); release.receive }
    started.receive
    Egui::Busy.running?.should be_true

    release.send(nil)
    deadline = Time.instant + 5.seconds
    while Egui::Busy.running? && Time.instant < deadline
      sleep 5.milliseconds
    end
    Egui::Busy.running?.should be_false
  end
end
