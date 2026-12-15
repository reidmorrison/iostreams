# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"
require "tmpdir"

class SymmetricEncryptionDependencyTest < Minitest::Test
  describe "the symmetric-encryption gem" do
    # The test helper requires the gem, so each check runs in a new process that has not, after requiring `first`, when
    # supplied.
    # Returns [String] "loaded" when the gem was loaded, otherwise the output of the process.
    def run_without_gem(code, first: nil)
      script = <<~RUBY
        #{"require #{first.inspect}" if first}
        require "iostreams"
        require "stringio"
        begin
          #{code}
        rescue SymmetricEncryption::ConfigError
          # No cipher is configured in the new process, so the gem raises once it is loaded.
        end
        print "loaded" if defined?(::SymmetricEncryption::Writer)
      RUBY
      output, = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script)
      output
    end

    it "is loaded when reading" do
      assert_equal "loaded", run_without_gem('IOStreams.stream(StringIO.new("data")).stream(:enc).read')
    end

    it "is loaded when writing a stream" do
      assert_equal "loaded", run_without_gem('IOStreams.stream(StringIO.new).stream(:enc).write("data")')
    end

    it "is loaded when writing a file" do
      Dir.mktmpdir do |dir|
        file_name = File.join(dir, "data.enc")

        assert_equal "loaded", run_without_gem(
          "IOStreams.path(#{file_name.inspect}).write('data')"
        )
      end
    end

    # Bundler requires the version file of a gem from a `path:` or `git:` source as it evaluates its gemspec, which
    # defines the module `SymmetricEncryption`, but not the rest of the gem.
    describe "when only its version is loaded" do
      let(:first) { "symmetric_encryption/version" }

      it "is loaded when reading" do
        assert_equal "loaded", run_without_gem('IOStreams.stream(StringIO.new("data")).stream(:enc).read', first: first)
      end

      it "is loaded when writing a stream" do
        assert_equal "loaded", run_without_gem('IOStreams.stream(StringIO.new).stream(:enc).write("data")', first: first)
      end

      it "is loaded when writing a file" do
        Dir.mktmpdir do |dir|
          file_name = File.join(dir, "data.enc")

          assert_equal "loaded", run_without_gem("IOStreams.path(#{file_name.inspect}).write('data')", first: first)
        end
      end

      # A path checks the writer first, which loads the gem, so the writer is called on its own.
      it "is loaded by the writer" do
        assert_equal "loaded", run_without_gem(
          'IOStreams::SymmetricEncryption::Writer.stream(StringIO.new) { |io| io.write("data") }', first: first
        )
      end
    end
  end
end
