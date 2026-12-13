require "spec"
require "file_utils"
require "../../../src/utils/dir_listing"

private def with_temp_dir(&)
  dir = File.tempname("noir-dir-listing")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Noir::DirListing do
  describe ".list" do
    it "lists an empty directory with no entries, no flags and no error" do
      with_temp_dir do |dir|
        listing = Noir::DirListing.list(dir)

        listing.entries.should be_empty
        listing.has_shard.should be_false
        listing.has_cachedir_tag.should be_false
        listing.error.should be_nil
      end
    end

    it "sets has_shard alone when only shard.yml is present" do
      with_temp_dir do |dir|
        File.write(File.join(dir, "shard.yml"), "name: x\n")

        listing = Noir::DirListing.list(dir)

        listing.has_shard.should be_true
        listing.has_cachedir_tag.should be_false
        listing.error.should be_nil
      end
    end

    it "sets has_cachedir_tag alone when only CACHEDIR.TAG is present" do
      with_temp_dir do |dir|
        File.write(File.join(dir, "CACHEDIR.TAG"), "Signature: 8a477f597d28d172789f06886806bc55\n")

        listing = Noir::DirListing.list(dir)

        listing.has_cachedir_tag.should be_true
        listing.has_shard.should be_false
        listing.error.should be_nil
      end
    end

    it "lists files and subdirectories with their lstat information" do
      with_temp_dir do |dir|
        File.write(File.join(dir, "shard.yml"), "name: x\n")
        File.write(File.join(dir, "CACHEDIR.TAG"), "Signature: 8a477f597d28d172789f06886806bc55\n")
        Dir.mkdir(File.join(dir, "src"))

        listing = Noir::DirListing.list(dir)

        listing.has_shard.should be_true
        listing.has_cachedir_tag.should be_true
        listing.error.should be_nil
        listing.entries.map(&.name).sort!.should eq(["CACHEDIR.TAG", "shard.yml", "src"])

        by_name = listing.entries.to_h { |entry| {entry.name, entry} }
        by_name.each_value do |entry|
          entry.stat_error.should be_nil
          entry.info.should_not be_nil
        end
        by_name["src"].info.not_nil!.directory?.should be_true
        by_name["shard.yml"].info.not_nil!.file?.should be_true
        by_name["CACHEDIR.TAG"].info.not_nil!.file?.should be_true
      end
    end

    it "returns an empty listing with a File::Error for a missing directory" do
      with_temp_dir do |dir|
        listing = Noir::DirListing.list(File.join(dir, "missing"))

        listing.entries.should be_empty
        listing.has_shard.should be_false
        listing.has_cachedir_tag.should be_false
        listing.error.should be_a(File::Error)
      end
    end
  end
end
