# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "symmetric_encryption_five_stub"

class SymmetricEncryptionTest < Minitest::Test
  describe IOStreams::SymmetricEncryption do
    let(:data) { "name,login\nJack Jones,jjones\n" }

    let(:dir) { Dir.mktmpdir("iostreams") }

    after { FileUtils.rm_rf(dir) }

    # The options of `.enc` in IOStreams v3.0, which keep their names, meanings and defaults with either version.
    let(:v3_options) { %i[buffer_size version compress cipher_name header random_key random_iv] }

    # Skips the test unless the installed symmetric-encryption is version 4, which does not provide the format of `.enc`
    # files, and which the Gemfile installs when SYMMETRIC_ENCRYPTION_VERSION names it, as one job of CI does.
    def skip_unless_symmetric_encryption4
      return unless ::SymmetricEncryption.const_defined?(:IOStreams, false)

      skip("symmetric-encryption #{::SymmetricEncryption::VERSION} provides the format of .enc files")
    end

    it "answers whether its data is compressed and encrypted itself" do
      refute_predicate IOStreams::SymmetricEncryption, :compressed?
      assert_predicate IOStreams::SymmetricEncryption, :encrypted?
    end

    it "does not require the gem again once it is loaded" do
      IOStreams::Utils.stub(:load_soft_dependency, ->(*) { flunk("required symmetric-encryption again") }) do
        IOStreams::SymmetricEncryption.reader_class
        IOStreams::SymmetricEncryption.writer_class
        IOStreams::SymmetricEncryption.load_gem
      end
    end

    describe "with symmetric-encryption 4, which does not provide the format of .enc files" do
      let(:path) { IOStreams.path(dir, "people.csv.enc") }

      before { skip_unless_symmetric_encryption4 }

      it "reads and writes with its own reader and writer" do
        assert_equal IOStreams::SymmetricEncryption::Reader, IOStreams::SymmetricEncryption.reader_class
        assert_equal IOStreams::SymmetricEncryption::Writer, IOStreams::SymmetricEncryption.writer_class
      end

      it "takes the options of v3.0" do
        assert_equal v3_options, IOStreams::SymmetricEncryption.valid_option_names
      end

      it "raises for chunk_size, an option of symmetric-encryption 5" do
        error = assert_raises(ArgumentError) { path.option(:enc, chunk_size: 1024) }
        assert_equal "Unknown option :chunk_size for a :enc stream. " \
                     "Valid options: :buffer_size, :version, :compress, :cipher_name, :header, :random_key, :random_iv.",
                     error.message
      end
    end

    # The test helper has used symmetric-encryption 4 already, which reports its deprecation once in a process, so each
    # script runs in a new process, with deprecation warnings on, and its warnings written to its output.
    describe "the deprecation of symmetric-encryption 4" do
      let(:prelude) do
        <<~RUBY
          $stderr = $stdout
          require "iostreams"
          require "tmpdir"
          require "symmetric-encryption"
          SymmetricEncryption.cipher = SymmetricEncryption::Cipher.new(
            cipher_name: "aes-128-cbc", key: "1234567890ABCDEF", iv: "1234567890ABCDEF", encoding: :base64strict
          )
          dir = Dir.mktmpdir
          Warning[:deprecated] = true
        RUBY
      end

      it "is reported once in a process, at the line of the application that first uses it" do
        skip_unless_symmetric_encryption4
        script = prelude + <<~'RUBY'
          path = IOStreams.path(dir, "people.csv.enc").option(:enc, compress: false) # The first use.
          path.write("name\nJack\n")
          path.read
          IOStreams.path(dir, "other.csv.enc").write("data")
          IOStreams.stream(StringIO.new(IOStreams.path(dir, "other.csv.enc").raw.read)).stream(:enc).read
          puts "loaded: #{IOStreams::SymmetricEncryption.autoload?(:Version4).nil?}"
        RUBY
        first = script.lines.index { |line| line.include?("# The first use.") } + 1
        lines = run_script(script)

        assert_equal ["-e:#{first}: warning: IOStreams: Reading and writing .enc files with symmetric-encryption 4 is " \
                      "deprecated, upgrade to symmetric-encryption 5, which reads and writes them itself, including every " \
                      ".enc file that earlier versions wrote. IOStreams v4.0 will need symmetric-encryption 5 or later for " \
                      ".enc files"],
                     lines.grep(/IOStreams: /)
        assert_includes lines, "loaded: true"
      end

      it "is not reported later when deprecation warnings are off as it is first used" do
        skip_unless_symmetric_encryption4
        lines = run_script(prelude + <<~RUBY)
          Warning[:deprecated] = false
          IOStreams.path(dir, "people.csv.enc").write("data")
          Warning[:deprecated] = true
          IOStreams.path(dir, "people.csv.enc").read
          IOStreams.path(dir, "people.csv.enc").write("data")
          puts "done"
        RUBY

        assert_equal ["done"], lines.grep_v(/literal string will be frozen/)
      end

      it "is not reported with symmetric-encryption 5" do
        lines = run_script(prelude + <<~'RUBY')
          require "symmetric_encryption_five_stub"
          SymmetricEncryptionFiveStub.install
          path = IOStreams.path(dir, "people.csv.enc").option(:enc, chunk_size: 1024)
          path.write("name\nJack\n")
          puts path.read.inspect
          puts path.inspect.include?("chunk_size")
          puts "loaded: #{IOStreams::SymmetricEncryption.autoload?(:Version4).nil?}"
        RUBY

        assert_equal ["name\nJack\n".inspect, "true", "loaded: false"], lines
      end

      # As the documentation of symmetric-encryption 5 tells an application of IOStreams 3.0 to do.
      it "is not reported when .enc is registered to the format of symmetric-encryption 5" do
        lines = run_script(prelude + <<~'RUBY')
          require "symmetric_encryption_five_stub"
          IOStreams.register_extension(:enc, SymmetricEncryptionFiveStub::Format)
          path = IOStreams.path(dir, "people.csv.enc").option(:enc, chunk_size: 1024)
          path.write("name\nJack\n")
          puts path.read.inspect
          puts File.binread(path.to_s).start_with?("stub ")
          puts "loaded: #{IOStreams::SymmetricEncryption.autoload?(:Version4).nil?}"
        RUBY

        assert_equal ["name\nJack\n".inspect, "true", "loaded: false"], lines
      end
    end

    describe "with symmetric-encryption 5, which provides the format of .enc files" do
      let(:path) { IOStreams.path(dir, "people.csv.enc") }

      before { SymmetricEncryptionFiveStub.install }

      after { SymmetricEncryptionFiveStub.uninstall }

      it "reads and writes with the reader and writer of the gem's format" do
        assert_equal SymmetricEncryptionFiveStub::Reader, IOStreams::SymmetricEncryption.reader_class
        assert_equal SymmetricEncryptionFiveStub::Writer, IOStreams::SymmetricEncryption.writer_class
      end

      it "answers whether its data is compressed and encrypted itself, rather than the gem's format" do
        refute_predicate IOStreams::SymmetricEncryption, :compressed?
        assert_predicate IOStreams::SymmetricEncryption, :encrypted?
      end

      it "takes the options of the gem's format, which keep those of v3.0" do
        assert_equal v3_options + %i[chunk_size], IOStreams::SymmetricEncryption.valid_option_names
      end

      it "writes and reads a file with the gem's format, reporting no deprecation" do
        read = refute_deprecated do
          path.write(data)
          path.read
        end

        assert_equal data, read
        stored = File.binread(path.to_s)

        assert_equal "stub compress=true version= cipher_name= header=true random_key=true random_iv=true chunk_size=65536",
                     stored.lines.first.chomp
        refute_includes stored, "Jack"
      end

      it "hands the gem's format the options that it takes, such as chunk_size" do
        enc = path.option(:enc, chunk_size: 1024, compress: false)
        enc.write(data)

        assert_equal "stub compress=false version= cipher_name= header=true random_key=true random_iv=true chunk_size=1024",
                     File.binread(path.to_s).lines.first.chomp
        assert_equal data, enc.read
      end

      it "raises for an option that the gem's format does not take, naming those that it does" do
        error = assert_raises(ArgumentError) { path.option(:enc, chunk_sise: 1024) }
        assert_equal "Unknown option :chunk_sise for a :enc stream. Valid options: :buffer_size, :version, :compress, " \
                     ":cipher_name, :header, :random_key, :random_iv, :chunk_size.",
                     error.message
      end

      it "displays and stores the options of the gem's format" do
        enc = path.option(:enc, chunk_size: 1024)

        assert_includes enc.inspect, {enc: {chunk_size: 1024}}.inspect
        restored = IOStreams.path(enc.to_h)
        restored.write(data)

        assert_equal "1024", File.binread(path.to_s).lines.first[/chunk_size=(\d+)/, 1]
      end

      it "gives the stream of the gem's format the methods of an IO that it lacks, keeping its own" do
        enc = path.option(:enc, compress: false)
        enc.writer do |io|
          io.puts("name,login")
          io << "Jack Jones,jjones\n"
          io.print("Jill,", "jhill\n")
        end

        assert_equal "name,login\nJACK JONES,JJONES\nJill,jhill\n", enc.read
      end

      it "gives the stream of the gem's format the methods of an IO" do
        path.writer do |io|
          io.puts("name,login")
          io << "Jack Jones,jjones\n"
        end

        read = path.reader { |io| [io.gets, io.read, io.eof?] }

        assert_equal ["name,login\n", "Jack Jones,jjones\n", true], read
      end
    end

    describe "without symmetric-encryption" do
      # The test helper loads the gem, so the script runs in a new process, which takes the gem out of the load path, as
      # if it were not installed, so that requiring it raises LoadError for the file required, as Ruby does for a gem
      # that is not installed, see `IOStreams::Utils.soft_dependency_installed?`.
      it "takes and displays the options of v3.0, and raises LoadError naming the gem when reading or writing, " \
         "reporting no deprecation" do
        script = <<~'RUBY'
          $LOAD_PATH.reject! { |dir| dir.include?("/symmetric-encryption-") }
          $stderr = $stdout
          require "iostreams"
          require "stringio"
          Warning[:deprecated] = true

          puts IOStreams::SymmetricEncryption.reader_class, IOStreams::SymmetricEncryption.writer_class
          puts IOStreams.path("people.csv.enc").option(:enc, compress: false).inspect
          begin
            IOStreams.path("people.csv.enc").option(:enc, chunk_size: 1024)
          rescue ArgumentError => e
            puts e.message
          end
          begin
            IOStreams.stream(StringIO.new("data")).stream(:enc).read
          rescue LoadError => e
            puts e.message
          end
          begin
            IOStreams.stream(StringIO.new).stream(:enc).write("data")
          rescue LoadError => e
            puts e.message
          end
          puts "loaded: #{IOStreams::SymmetricEncryption.autoload?(:Version4).nil?}"
        RUBY
        lines = run_script(script)

        assert_equal "IOStreams::SymmetricEncryption::Reader", lines[0]
        assert_equal "IOStreams::SymmetricEncryption::Writer", lines[1]
        assert_includes lines[2], {enc: {compress: false}}.inspect
        assert_match(/\AUnknown option :chunk_size for a :enc stream\./, lines[3])
        message = "Please install the gem 'symmetric-encryption' to support .enc streaming. " \
                  "cannot load such file -- symmetric_encryption/core"

        # Reading and writing without the gem is not deprecated, so it reports no deprecation warning.
        assert_equal [message, message, "loaded: false"], lines[4..]
      end
    end

    describe "when the gem is installed, but cannot be loaded" do
      # Takes a gem that symmetric-encryption requires out of the load path, as if it were missing.
      it "raises its LoadError when asked for the reader or writer, such as to set the options of .enc" do
        lines = run_script(<<~RUBY)
          $LOAD_PATH.reject! { |dir| dir.include?("/coercible-") }
          require "iostreams"
          begin
            IOStreams.path("people.csv.enc").option(:enc, compress: false)
          rescue LoadError => e
            puts e.message
          end
        RUBY

        assert_equal ["Please install the gem 'symmetric-encryption' to support .enc streaming. " \
                      "cannot load such file -- coercible"],
                     lines
      end
    end

    describe "when the gem is not loaded" do
      it "loads only what it needs, without the gem's Rails integration, when asked for its reader or writer" do
        lines = run_script(<<~RUBY)
          require "iostreams"
          IOStreams::SymmetricEncryption.writer_class
          puts defined?(::SymmetricEncryption::Writer).inspect
          puts $LOADED_FEATURES.any? { |feature| feature.end_with?("/symmetric_encryption/core.rb") }
          puts $LOADED_FEATURES.any? { |feature| feature.end_with?("/symmetric-encryption.rb", "/lib/symmetric_encryption.rb") }
        RUBY

        assert_equal ["\"constant\"", "true", "false"], lines
      end

      it "loads nothing for the answers of the format itself" do
        lines = run_script(<<~RUBY)
          require "iostreams"
          IOStreams::SymmetricEncryption.compressed?
          IOStreams::SymmetricEncryption.encrypted?
          IOStreams.path("people.csv.enc")
          puts defined?(::SymmetricEncryption).inspect
        RUBY

        assert_equal ["nil"], lines
      end

      it "leaves out the gem's Rails integration when the application loaded only its core" do
        lines = run_script(<<~RUBY)
          require "symmetric_encryption/core"
          require "iostreams"
          IOStreams::SymmetricEncryption.reader_class
          puts $LOADED_FEATURES.any? { |feature| feature.end_with?("/symmetric-encryption.rb", "/lib/symmetric_encryption.rb") }
        RUBY

        assert_equal ["false"], lines
      end
    end
  end
end
