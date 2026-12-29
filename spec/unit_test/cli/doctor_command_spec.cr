require "../../spec_helper"
require "../../../src/cli/commands/doctor"

private def with_doctor_file(& : String ->)
  file = File.tempfile("noir-doctor")
  file.close
  yield file.path
ensure
  file.try &.delete
end

describe Noir::CLI::DoctorCommand do
  it "checks the nearest existing parent without creating directories" do
    path = File.join(Dir.tempdir, "noir-doctor-#{Random.new.hex(8)}", "cache", "ai")
    Noir::CLI::DoctorCommand.directory_problem(path).should be_nil
    File.exists?(File.dirname(File.dirname(path))).should be_false
  end

  {% unless flag?(:windows) %}
    it "follows valid links and distinguishes dangling links from missing paths" do
      link = File.tempname("noir-doctor-link")
      begin
        with_doctor_file do |path|
          File.symlink(path, link)
          Noir::CLI::DoctorCommand.config_problem(link).should be_nil
          Noir::CLI::DoctorCommand.directory_problem(link).should_not be_nil
        end
        Noir::CLI::DoctorCommand.config_problem(link).to_s.should contain("regular file")
        Noir::CLI::DoctorCommand.directory_problem(link).should_not be_nil
      ensure
        File.delete?(link)
      end
    end

    it "requires read access only for an existing target, not its parent" do
      parent = File.tempname("noir-doctor")
      Dir.mkdir(parent, 0o700)
      begin
        File.chmod(parent, 0o300)
        next if File::Info.readable?(parent) # Privileged users can still list the directory.
        missing = File.join(parent, "cache", "ai")
        Noir::CLI::DoctorCommand.directory_problem(missing).should be_nil
        Noir::CLI::DoctorCommand.directory_problem(parent).to_s.should contain("read permissions")
        File.chmod(parent, 0o100)
        Noir::CLI::DoctorCommand.directory_problem(missing).to_s.should contain("write permissions")
      ensure
        File.chmod(parent, 0o700)
        Dir.delete(parent)
      end
    end
  {% end %}

  it "rejects a file blocking the directory path" do
    with_doctor_file do |path|
      Noir::CLI::DoctorCommand.directory_problem(File.join(path, "cache")).should_not be_nil
    end
  end

  it "accepts empty files and mappings, and rejects non-mappings and invalid bytes" do
    with_doctor_file do |path|
      Noir::CLI::DoctorCommand.config_problem(path).should be_nil
      File.write(path, "format: json")
      Noir::CLI::DoctorCommand.config_problem(path).should be_nil
      File.write(path, "- json")
      Noir::CLI::DoctorCommand.config_problem(path).to_s.should contain("mapping")
      File.write(path, Bytes[0xff])
      Noir::CLI::DoctorCommand.config_problem(path).to_s.should contain("UTF-8")
    end
  end

  it "does not expose configuration values in syntax errors" do
    with_doctor_file do |path|
      File.write(path, "value: [private-example")
      message = Noir::CLI::DoctorCommand.config_problem(path).to_s
      message.should contain("YAML")
      message.should_not contain("private-example")
    end
  end
end
