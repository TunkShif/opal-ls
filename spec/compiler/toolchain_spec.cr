require "../spec_helper"
require "file_utils"

include Opal::Compiler

describe Opal::Compiler::Job do
  it "collects output and exit status" do
    r = Opal::Compiler::Job.new("sh", ["-c", "echo out; echo err >&2; exit 3"]).wait
    {r.exit_code, r.stdout, r.stderr}.should eq({3, "out\n", "err\n"})
    r.completed?.should be_true
    r.success?.should be_false
  end

  it "kills on timeout and on cancel" do
    r = Opal::Compiler::Job.new("sleep", ["5"], timeout: 50.milliseconds).wait
    r.timed_out.should be_true
    r.completed?.should be_false
    r.elapsed.should be < 2.seconds

    job = Opal::Compiler::Job.new("sleep", ["5"])
    spawn { sleep 20.milliseconds; job.cancel }
    r = job.wait
    r.cancelled.should be_true
    r.elapsed.should be < 2.seconds
  end

  it "reports a missing executable" do
    r = Opal::Compiler::Job.new("/nonexistent/crystal", ["--version"]).wait
    r.launch_error.should_not be_nil
    r.completed?.should be_false
  end
end
