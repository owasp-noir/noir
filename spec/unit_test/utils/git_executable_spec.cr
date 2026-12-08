require "spec"
require "file_utils"
require "../../../src/utils/git_executable"

describe Noir::GitExecutable do
  it "resolves git only from absolute PATH entries" do
    root = File.realpath(File.tempname("noir-git-exe-spec-").tap { |dir| Dir.mkdir(dir) })
    begin
      {"cwd-bin", "abs-bin"}.each do |name|
        Dir.mkdir(File.join(root, name))
        File.write(File.join(root, name, Noir::GitExecutable::NAME), "#!/bin/sh\n", perm: 0o755)
      end
      Dir.cd(root) do
        delimiter = Process::PATH_DELIMITER
        # Empty, "." and relative entries all point into the current
        # directory and must be passed over.
        path_env = ["", ".", "cwd-bin", File.join(root, "abs-bin")].join(delimiter)
        Noir::GitExecutable.resolve(path_env).should eq(File.join(root, "abs-bin", Noir::GitExecutable::NAME))
        Noir::GitExecutable.resolve([".", "cwd-bin"].join(delimiter)).should be_nil
        Noir::GitExecutable.resolve(nil).should be_nil
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
