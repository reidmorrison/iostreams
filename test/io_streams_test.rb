# frozen_string_literal: true

require_relative "test_helper"
require "etc"
require "json"
require "open3"
require "pathname"
require "rbconfig"

module IOStreams
  class IOStreamsTest < Minitest::Test
    describe IOStreams do
      it "loads BigDecimal, so that an application can build the values of a number field" do
        script = %(require "iostreams"; print BigDecimal("12.5").to_s("F"))
        output, = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script)

        assert_equal "12.5", output
      end

      let :records do
        [
          {"name" => "Jack Jones", "login" => "jjones"},
          {"name" => "Jill Smith", "login" => "jsmith"}
        ]
      end

      let :expected_json do
        "#{records.collect(&:to_json).join("\n")}\n"
      end

      let(:dir) { Dir.mktmpdir("iostreams_test") }

      let :json_file_name do
        ::File.join(dir, "abc.json")
      end

      after do
        FileUtils.rm_rf(dir)
      end

      describe ".root" do
        it "return default path" do
          path = ::File.expand_path(::File.join(__dir__, "../tmp/default"))

          assert_equal path, IOStreams.root.to_s
        end

        it "return downloads path" do
          path = ::File.expand_path(::File.join(__dir__, "../tmp/downloads"))

          assert_equal path, IOStreams.root(:downloads).to_s
        end

        it "returns a copy that does not change the root" do
          IOStreams.root.stream(:gz)

          assert_equal({}, IOStreams.root.pipeline)
        end
      end

      describe ".home" do
        it "returns the current user's home path" do
          assert_instance_of IOStreams::Paths::File, IOStreams.home
          assert_equal Dir.home, IOStreams.home.to_s
          assert_equal ::File.join(Dir.home, "a.txt"), IOStreams.home.join("a.txt").to_s
        end

        it "returns a named user's home path" do
          user = Etc.getpwuid.name

          assert_equal Dir.home(user), IOStreams.home(user).to_s
        end
      end

      describe ".working_path" do
        it "returns the current working path" do
          assert_instance_of IOStreams::Paths::File, IOStreams.working_path
          assert_equal Dir.pwd, IOStreams.working_path.to_s
        end
      end

      describe ".join" do
        it "returns path" do
          assert_equal IOStreams.root.to_s, IOStreams.join.to_s
        end

        it "returns a copy of the root without elements" do
          IOStreams.join.stream(:gz)

          assert_equal({}, IOStreams.root.pipeline)
          assert_equal IOStreams.root, IOStreams.join
        end

        it "adds path to root" do
          assert_equal ::File.join(IOStreams.root.to_s, "test"), IOStreams.join("test").to_s
        end

        it "adds paths to root" do
          assert_equal ::File.join(IOStreams.root.to_s, "test", "second", "third"), IOStreams.join("test", "second", "third").to_s
        end

        it "returns path and filename" do
          path = ::File.join(IOStreams.root.to_s, "file.xls")

          assert_equal path, IOStreams.join("file.xls").to_s
        end

        it "adds path to root and filename" do
          path = ::File.join(IOStreams.root.to_s, "test", "file.xls")

          assert_equal path, IOStreams.join("test", "file.xls").to_s
        end

        it "adds paths to root" do
          path = ::File.join(IOStreams.root.to_s, "test", "second", "third", "file.xls")

          assert_equal path, IOStreams.join("test", "second", "third", "file.xls").to_s
        end

        it "return path as sent in when full path" do
          path = ::File.join(IOStreams.root.to_s, "file.xls")

          assert_equal path, IOStreams.join(path).to_s
        end
      end

      describe ".path" do
        it "default" do
          path = IOStreams.path("a.xyz")

          assert_kind_of IOStreams::Paths::File, path, path
        end

        it "returns a copy of a path, with its streams and options" do
          original = IOStreams.path("a.csv.pgp").option(:pgp, passphrase: "secret")
          path     = IOStreams.path(original)

          refute_same original, path
          assert_equal original, path
          assert_equal({passphrase: "secret"}, path.setting(:pgp))
        end

        it "does not change the path supplied" do
          original = IOStreams.path("a.csv.pgp").option(:pgp, passphrase: "secret")
          IOStreams.path(original).option(:pgp, passphrase: "changed").encoding("UTF-8")

          assert_equal({passphrase: "secret"}, original.setting(:pgp))
          assert_nil original.setting(:encode)
        end

        it "returns the path class registered for the scheme of a url" do
          {
            "/tmp/a.xyz"            => IOStreams::Paths::File,
            "file:///tmp/a.xyz"     => IOStreams::Paths::File,
            "http://example.org/a"  => IOStreams::Paths::HTTP,
            "https://example.org/a" => IOStreams::Paths::HTTP,
            "sftp://example.org/a"  => IOStreams::Paths::SFTP,
            "s3://bucket/a.xyz"     => IOStreams::Paths::S3
          }.each_pair do |url, path_class|
            assert_instance_of path_class, IOStreams.path(url), url
          end
        end

        it "hash writer detects json format from file name" do
          path = IOStreams.path(json_file_name)
          path.writer(:hash) do |io|
            records.each { |hash| io << hash }
          end
          actual = path.read
          path.delete

          assert_equal expected_json, actual
        end

        it "hash reader detects json format from file name" do
          ::File.binwrite(json_file_name, expected_json)
          rows = []
          path = IOStreams.path(json_file_name)
          path.each(:hash) do |row|
            rows << row
          end
          actual = "#{rows.collect(&:to_json).join("\n")}\n"
          path.delete

          assert_equal expected_json, actual
        end

        it "array writer detects json format from file name" do
          # A schema gives the columns of the rows of a format without a header row.
          path = IOStreams.path(json_file_name).schema(fields: [{name: "name"}, {name: "login"}])
          path.writer(:array) do |io|
            io << ["Jack Jones", "jjones"]
            io << ["Jill Smith", "jsmith"]
          end
          actual = path.read
          path.delete

          assert_equal expected_json, actual
        end
      end

      describe ".temp_file" do
        it "returns value from block" do
          result = IOStreams.temp_file("base", ".ext") { |_path| 257 }

          assert_equal 257, result
        end

        it "supplies new temp file_name" do
          path1 = nil
          path2 = nil
          IOStreams.temp_file("base", ".ext") { |path| path1 = path }
          IOStreams.temp_file("base", ".ext") { |path| path2 = path }

          refute_equal path1.to_s, path2.to_s
          assert_kind_of IOStreams::Paths::File, path1, path1
          assert_kind_of IOStreams::Paths::File, path2, path2
        end

        it "applies the streams that the extension implies, like any other path" do
          IOStreams.temp_file("base", ".csv.gz") do |path|
            path.write("name\nJos\u00e9\n")

            assert_predicate path, :compressed?
            assert_equal "name\nJos\u00e9\n", Zlib::GzipReader.open(path.to_s, &:read).force_encoding("UTF-8")
            assert_equal "name\nJos\u00e9\n", path.read
          end
        end

        it "reads and writes the data as stored with #raw" do
          IOStreams.temp_file("base", ".csv.gz") do |path|
            path.raw.write("not compressed")

            assert_equal "not compressed".b, ::File.binread(path.to_s)
          end
        end
      end

      describe "settings" do
        # Each setting of a String, by the class or module that holds it.
        let(:settings) do
          [
            [IOStreams::Pgp, :executable], [IOStreams::Pgp::Reader, :default_passphrase],
            [IOStreams::Pgp::Writer, :default_signer], [IOStreams::Pgp::Writer, :default_signer_passphrase],
            [IOStreams::Pgp::Writer, :audit_recipient], [IOStreams::Paths::SFTP, :sftp_bin],
            [IOStreams::Paths::SFTP, :sshpass_bin]
          ]
        end

        it "keeps a frozen copy of the String supplied to each one, leaving the caller's String as it is" do
          version = IOStreams::Pgp.instance_variable_get(:@pgp_version)
          settings.each do |owner, name|
            original = owner.instance_variable_get(:"@#{name}")
            value    = +"value"
            owner.public_send(:"#{name}=", value)
            kept = owner.instance_variable_get(:"@#{name}")

            assert_equal "value", kept, "#{owner}.#{name}"
            assert_predicate kept, :frozen?, "#{owner}.#{name}"
            refute_predicate value, :frozen?, "#{owner}.#{name}"
          ensure
            owner.instance_variable_set(:"@#{name}", original)
          end
        ensure
          # Setting the executable forgets the version of gpg.
          IOStreams::Pgp.instance_variable_set(:@pgp_version, version)
        end

        it "keeps a temp directory frozen" do
          temp_dir = IOStreams.instance_variable_get(:@temp_dir)
          IOStreams.temp_dir = Dir.tmpdir.dup

          assert_predicate IOStreams.temp_dir, :frozen?
        ensure
          IOStreams.instance_variable_set(:@temp_dir, temp_dir)
        end
      end

      describe ".logger" do
        it "is nil in a Ractor other than the main Ractor when the logger cannot be shared, which a shared one is not" do
          skip("#{RUBY_ENGINE} has no Ractors") unless defined?(Ractor)

          script = <<~RUBY
            require "iostreams"
            require "logger"
            Warning[:experimental] = false
            result = ->(ractor) { ractor.respond_to?(:value) ? ractor.value : ractor.take }
            IOStreams.logger = Logger.new($stderr)
            unshared = result.call(Ractor.new { IOStreams.logger.inspect })
            IOStreams.logger = Ractor.make_shareable(Struct.new(:name).new("shared"))
            shared = result.call(Ractor.new { IOStreams.logger.name })
            p [unshared, shared, IOStreams.logger.name]
          RUBY
          out, err, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script)

          assert_predicate status, :success?, err
          assert_equal %w[nil shared shared].inspect, out.chomp
        end
      end

      describe ".temp_dir" do
        before { @temp_dir = IOStreams.instance_variable_get(:@temp_dir) }

        after { IOStreams.instance_variable_set(:@temp_dir, @temp_dir) }

        it "is the system's temp directory by default" do
          IOStreams.instance_variable_set(:@temp_dir, nil)

          assert_equal Dir.tmpdir, IOStreams.temp_dir
        end

        it "finds the system's temp directory once" do
          IOStreams.instance_variable_set(:@temp_dir, nil)

          Dir.stub(:tmpdir, +"/first") { assert_equal "/first", IOStreams.temp_dir }
          Dir.stub(:tmpdir, +"/second") { assert_equal "/first", IOStreams.temp_dir }
          assert_predicate IOStreams.temp_dir, :frozen?
        end

        it "can be read in a process that has loaded nothing else" do
          script = %(require "iostreams"; print IOStreams.temp_dir)
          output, = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script)

          assert_equal Dir.tmpdir, output
        end

        it "is the directory that is set, which is created" do
          Dir.mktmpdir do |dir|
            IOStreams.temp_dir = File.join(dir, "a", "b")

            assert_equal File.join(dir, "a", "b"), IOStreams.temp_dir
            assert File.directory?(IOStreams.temp_dir)
          end
        end
      end

      describe ".enforce_column_restrictions=" do
        it "is removed, since v3.0 removed the column options that it applied to" do
          refute_respond_to IOStreams, :enforce_column_restrictions=
          refute_respond_to IOStreams, :enforce_column_restrictions?
        end
      end

      describe ".add_root" do
        it "raises for a name that ends with a line break" do
          assert_raises(ArgumentError) { IOStreams.add_root("x\n", "/tmp") }
        end

        it "raises an exception for an invalid root name" do
          assert_raises ArgumentError do
            IOStreams.add_root("invalid name", "/tmp")
          end
        end

        it "freezes the root path it returns" do
          root = IOStreams.add_root(:frozen_test, "/tmp/frozen_test")

          assert_predicate root, :frozen?
          assert_raises(FrozenError) { root.stream(:gz) }
          refute_predicate IOStreams.root(:frozen_test), :frozen?
          assert_equal({gz: {}}, IOStreams.root(:frozen_test).stream(:gz).pipeline)
          assert_equal "/tmp/frozen_test/a.csv", IOStreams.join("a.csv", root: :frozen_test).to_s
        ensure
          TestRegistry.remove_root(:frozen_test)
        end

        it "freezes a root that already has a builder, and can still read it" do
          root = IOStreams.add_root(:frozen_test, IOStreams.path("exports.csv.gz").option(:gz, level: 1))

          assert_predicate root, :frozen?
          assert_equal({gz: {level: 1}}, root.pipeline)
          assert_raises(FrozenError) { root.option(:gz, level: 9) }
          assert_raises(FrozenError) { root.encoding("BINARY") }
          assert_raises(FrozenError) { root.file_name = "b.csv" }
          assert_raises(FrozenError) { root.file_name("b.csv") }
          assert_equal "exports.csv.gz", root.file_name
          assert_equal({gz: {level: 1}}, IOStreams.root(:frozen_test).pipeline)
        ensure
          TestRegistry.remove_root(:frozen_test)
        end

        it "cannot be changed through the settings that it returns" do
          fields  = [{name: :id, width: 2}]
          options = {level: 1}
          root    = IOStreams.add_root(
            :frozen_test, IOStreams.path("exports.csv.gz").option(:gz, **options).encoding("UTF-8").schema(fields: fields)
          )

          assert_raises(FrozenError) { root.setting(:gz)[:level] = 9 }
          assert_raises(FrozenError) { root.pipeline[:encode][:encoding] = "BINARY" }
          assert_raises(FrozenError) { root.schema[:fields] << {name: :x, width: 1} }
          assert_raises(FrozenError) { root.option_or_stream(:gz, level: 9) }
          assert_raises(FrozenError) { root.remove_from_pipeline(:gz) }
          assert_equal({encode: {encoding: "UTF-8"}, gz: {level: 1}}, IOStreams.root(:frozen_test).pipeline)
          assert_equal [{name: :id, width: 2}], IOStreams.root(:frozen_test).schema[:fields]
          # The objects that the caller supplied are not frozen.
          refute_predicate fields, :frozen?
          refute_predicate options, :frozen?
        ensure
          TestRegistry.remove_root(:frozen_test)
        end
      end

      describe ".roots" do
        it "returns the registered roots" do
          assert_includes IOStreams.roots.keys, :default
          assert_includes IOStreams.roots.keys, :downloads
        end

        it "returns copies that do not change the roots" do
          IOStreams.roots[:default].stream(:gz)

          assert_equal({}, IOStreams.root.pipeline)
        end
      end

      describe ".stream" do
        it "wraps an io stream" do
          stream = IOStreams.stream(StringIO.new("Hello World"))

          assert_kind_of IOStreams::Stream, stream
        end

        it "returns a copy if already a stream" do
          stream = IOStreams.stream(StringIO.new("Hello World"))

          copy = IOStreams.stream(stream)

          assert_kind_of IOStreams::Stream, copy
          refute_same stream, copy
          assert_equal "Hello World", copy.read
        end

        it "does not change the stream supplied" do
          stream = IOStreams.stream(StringIO.new("Hello World")).stream(:gz)
          IOStreams.stream(stream).stream(:gz, level: 1).stream(:enc)

          assert_equal({gz: {}}, stream.pipeline)
        end

        it "rejects a string argument" do
          assert_raises ArgumentError do
            IOStreams.stream("file_name.txt")
          end
        end

        it "rejects a Pathname, which names a file" do
          error = assert_raises(ArgumentError) { IOStreams.stream(Pathname.new("file_name.txt")) }

          assert_includes error.message, "see IOStreams.path"
        end

        it "rejects a Hash, such as one that Path#to_h returned, without showing it, since it can hold a secret" do
          stored = IOStreams.path("sftp://example.org/people.csv", username: "jack", password: "OpenSesame").to_h(secrets: true)
          error  = assert_raises(ArgumentError) { IOStreams.stream(stored) }

          assert_equal "io_stream must be an IO, not a Hash, such as one that IOStreams::Path#to_h returned, which " \
                       "describes a path: see IOStreams.path", error.message
          assert_raises(ArgumentError) { IOStreams.stream({}) }
        end

        it "rejects an Enumerator, such as the one that find_each returns, which is not an IO" do
          error = assert_raises(ArgumentError) { IOStreams.stream([1, 2].each) }

          assert_match(/\Aio_stream must be an IO, not an Enumerator, /, error.message)
          assert_raises(ArgumentError) { IOStreams.new([1, 2].each_slice(1)) }
        end
      end

      describe ".new" do
        it "returns a path for a file name" do
          assert_kind_of IOStreams::Paths::File, IOStreams.new("file_name.txt")
        end

        it "returns a path for a Pathname, such as Rails.root.join returns" do
          path = IOStreams.new(Pathname.new("/data/file_name.csv.gz"))

          assert_instance_of IOStreams::Paths::File, path
          assert_equal "/data/file_name.csv.gz", path.to_s
          assert_equal({gz: {}}, path.pipeline)
        end

        it "is what a copy reads, so that a Pathname is copied as the file that it names" do
          Dir.mktmpdir do |dir|
            source = Pathname.new(File.join(dir, "source.csv.gz"))
            IOStreams.path(source).write("name\nJack\n")
            target = IOStreams.path(dir, "target.csv")
            target.copy_from(source)

            assert_equal "name\nJack\n", target.read
          end
        end

        it "returns the path of a Hash that Path#to_h returned, such as one that a job stored as JSON" do
          path   = IOStreams.path("/data/export_2527").file_name("people.csv.gz").option(:gz, level: 1)
          stored = JSON.parse(JSON.generate(path.to_h))
          copy   = IOStreams.new(stored)

          assert_instance_of IOStreams::Paths::File, copy
          assert_equal path, copy
          assert_equal "people.csv.gz", copy.file_name
          assert_equal({gz: {level: 1}}, copy.pipeline)
          assert_equal :csv, copy.format
        end

        it "returns the path of a Hash with Symbol keys, or of a subclass of Hash, such as a document of a database" do
          document = Class.new(Hash).new.merge!("url" => "people.json", "rows" => {"format" => "json"})

          assert_equal :json, IOStreams.new({url: "people.txt", rows: {format: :json}}).format
          assert_instance_of IOStreams::Paths::File, IOStreams.new(document)
          assert_equal "people.json", IOStreams.new(document).to_s
        end

        it "raises for a Hash that does not describe a path" do
          assert_raises(ArgumentError) { IOStreams.new({}) }
          assert_raises(ArgumentError) { IOStreams.new({"url" => 1}) }
          assert_raises(ArgumentError) { IOStreams.new({"url" => "people.csv", "other" => 1}) }
        end

        it "is what a copy and a move take, so that a stored path is copied as the file that it describes" do
          Dir.mktmpdir do |dir|
            source = IOStreams.path(dir, "source.csv.gz").to_h
            IOStreams.path(source).write("name\nJack\n")

            target = IOStreams.path(dir, "target.csv")
            target.copy_from(source)

            assert_equal "name\nJack\n", target.read

            copy = IOStreams.path(dir, "copy.gz").to_h
            target.copy_to(copy)

            assert_equal "name\nJack\n", Zlib.gunzip(IOStreams.path(copy).raw.read)

            moved = IOStreams.path(dir, "moved.csv").to_h

            assert_equal IOStreams.path(moved), target.move_to(moved)
            assert_equal "name\nJack\n", IOStreams.path(moved).read
            refute_predicate target, :exist?
          end
        end

        it "returns a stream for an io stream" do
          stream = IOStreams.new(StringIO.new("Hello World"))

          assert_kind_of IOStreams::Stream, stream
          refute_kind_of IOStreams::Path, stream
        end

        it "returns a copy of a stream, which writes to the same IO" do
          io     = StringIO.new
          stream = IOStreams.stream(io).stream(:gz)
          copy   = IOStreams.new(stream)
          copy.stream(:enc)
          copy.write("Hello World")

          assert_equal({gz: {}}, stream.pipeline)
          assert_equal "Hello World", IOStreams.stream(StringIO.new(io.string)).stream(:gz).stream(:enc).read
        end
      end

      describe ".register_extension" do
        let(:compressed_format) do
          Module.new do
            extend IOStreams::StreamFormat

            def self.reader_class
              IOStreams::Gzip::Reader
            end

            def self.writer_class
              IOStreams::Gzip::Writer
            end

            def self.compressed?
              true
            end

            def self.encrypted?
              false
            end
          end
        end

        it "registers a new extension" do
          IOStreams.register_extension(:abc123, IOStreams::Gzip::Reader, IOStreams::Gzip::Writer)

          assert extension = IOStreams.extensions[:abc123]
          assert_instance_of IOStreams::Extension, extension
          assert_equal IOStreams::Gzip::Reader, extension.reader_class
          assert_equal IOStreams::Gzip::Writer, extension.writer_class
        ensure
          IOStreams.deregister_extension(:abc123)
        end

        it "registers an extension in any case, which matches file names whatever their case" do
          IOStreams.register_extension(:ABC123, compressed_format)

          assert_equal compressed_format, IOStreams.extensions[:abc123]
          assert_equal({abc123: {}}, IOStreams.path("data.csv.abc123").pipeline)
          assert_equal({abc123: {}}, IOStreams.path("data.csv.ABC123").pipeline)
          # And is set by the name it was registered with.
          assert_equal({abc123: {}}, IOStreams.path("data.csv").stream(:ABC123).pipeline)
        ensure
          IOStreams.deregister_extension(:abc123)
        end

        it "raises for a name that ends with a line break, or that is a reserved keyword in any case" do
          assert_raises(ArgumentError) { IOStreams.register_extension("xz\n", compressed_format) }
          error = assert_raises(ArgumentError) { IOStreams.register_extension("Encode", compressed_format) }

          assert_equal %(Cannot register the extension "Encode", which is a reserved keyword), error.message
          refute IOStreams.extensions.key?(:"xz\n")
        end

        it "registers reader and writer classes as a format that is neither compressed nor encrypted" do
          IOStreams.register_extension(:abc123, IOStreams::Gzip::Reader, IOStreams::Gzip::Writer)

          refute_predicate IOStreams.extensions[:abc123], :compressed?
          refute_predicate IOStreams.extensions[:abc123], :encrypted?
          refute_predicate IOStreams.path("data.csv.abc123"), :compressed?
        ensure
          IOStreams.deregister_extension(:abc123)
        end

        it "does not allow the registered classes to be changed" do
          IOStreams.register_extension(:abc123, IOStreams::Gzip::Reader, IOStreams::Gzip::Writer)

          assert_raises(FrozenError) { IOStreams.extensions[:abc123].writer_class = String }
          assert_equal IOStreams::Gzip::Writer, IOStreams.extensions[:abc123].writer_class
        ensure
          IOStreams.deregister_extension(:abc123)
        end

        it "registers a format" do
          IOStreams.register_extension(:abc123, compressed_format)

          assert_equal compressed_format, IOStreams.extensions[:abc123]
          assert_predicate IOStreams.path("data.csv.abc123"), :compressed?
          refute_predicate IOStreams.path("data.csv.abc123"), :encrypted?
        ensure
          IOStreams.deregister_extension(:abc123)
        end

        it "validates the options of a format" do
          IOStreams.register_extension(:abc123, compressed_format)

          error = assert_raises(ArgumentError) { IOStreams.path("data.csv.abc123").option(:abc123, bogus: 1) }
          assert_equal "Unknown option :bogus for a :abc123 stream. Valid options: :level.", error.message
        ensure
          IOStreams.deregister_extension(:abc123)
        end

        it "raises an exception for a format that does not respond to every method" do
          error = assert_raises ArgumentError do
            IOStreams.register_extension(:abc123, Module.new)
          end

          assert_includes error.message,
                          "does not respond to reader_class, writer_class, compressed?, encrypted?, cell_text?, " \
                          "check_stream, extension_arguments, open_stream, option_names, redact_options, rows_format, " \
                          "rows_value_form, sensitive_option_names, text_format, valid_option_names, validate_options. " \
                          "See IOStreams.register_extension."
          refute IOStreams.extensions.key?(:abc123)
        end

        it "raises an exception for a format that does not extend IOStreams::StreamFormat" do
          format = Module.new do
            def self.reader_class = IOStreams::Gzip::Reader
            def self.writer_class = IOStreams::Gzip::Writer
            def self.compressed? = true
            def self.encrypted? = false
          end
          error = assert_raises(ArgumentError) { IOStreams.register_extension(:abc123, format) }

          assert_includes error.message,
                          "does not respond to cell_text?, check_stream, extension_arguments, open_stream, option_names, " \
                          "redact_options, rows_format, rows_value_form, sensitive_option_names, text_format, valid_option_names, " \
                          "validate_options."
          refute IOStreams.extensions.key?(:abc123)
        end

        it "raises an exception for the wrong number of arguments" do
          error = assert_raises(ArgumentError) { IOStreams.register_extension(:abc123) }

          assert_includes error.message, "given 1, expected 2..3"
          assert_raises ArgumentError do
            IOStreams.register_extension(:abc123, IOStreams::Gzip::Reader, IOStreams::Gzip::Writer, IOStreams::Gzip)
          end
          refute IOStreams.extensions.key?(:abc123)
        end

        it "raises an exception for an invalid extension name" do
          assert_raises ArgumentError do
            IOStreams.register_extension("invalid name", IOStreams::Gzip::Reader, IOStreams::Gzip::Writer)
          end
          assert_raises ArgumentError do
            IOStreams.register_extension("invalid name", IOStreams::Gzip)
          end
        end

        it "raises an exception for the reserved keyword encode" do
          error = assert_raises(ArgumentError) { IOStreams.register_extension("encode", IOStreams::Gzip) }

          assert_equal "Cannot register the extension \"encode\", which is a reserved keyword", error.message
          refute IOStreams.extensions.key?(:encode)
          lines = []
          IOStreams.stream(StringIO.new("ok\n")).each(:line) { |line| lines << line }

          assert_equal ["ok"], lines
        end

        it "raises an exception for the reserved keyword none" do
          error = assert_raises(ArgumentError) { IOStreams.register_extension(:none, IOStreams::Gzip::Reader, IOStreams::Gzip::Writer) }

          assert_equal "Cannot register the extension :none, which is a reserved keyword", error.message
          refute IOStreams.extensions.key?(:none)
        end
      end

      describe ".deregister_extension" do
        it "removes the extension" do
          IOStreams.register_extension(:abc123, IOStreams::Gzip::Reader, IOStreams::Gzip::Writer)
          IOStreams.deregister_extension(:abc123)

          refute IOStreams.extensions.key?(:abc123)
        end

        it "returns nil for the built-in encode stream, which is not registered" do
          assert_nil IOStreams.deregister_extension(:encode)
          assert_equal({encode: {encoding: "BINARY"}}, IOStreams.stream(StringIO.new).encoding("BINARY").pipeline)
        end

        it "removes the extension whatever its case, and returns its format" do
          IOStreams.register_extension(:abc123, IOStreams::Gzip)

          assert_equal IOStreams::Gzip, IOStreams.deregister_extension(:ABC123)
          refute IOStreams.extensions.key?(:abc123)
          assert_nil IOStreams.deregister_extension(:abc123)
        end

        it "raises an exception for an invalid extension name" do
          assert_raises ArgumentError do
            IOStreams.deregister_extension("invalid name")
          end
        end
      end

      describe ".extensions" do
        it "includes the registered extensions" do
          %i[bz2 enc gz gzip zip pgp gpg xlsx xlsm zst].each do |extension|
            assert_includes IOStreams.extensions.keys, extension
          end
        end

        it "does not include the built-in encode stream, which file names do not name" do
          refute IOStreams.extensions.key?(:encode)
        end

        it "returns the format registered for each built-in extension" do
          {
            bz2:  IOStreams::Bzip2,
            enc:  IOStreams::SymmetricEncryption,
            gz:   IOStreams::Gzip,
            gzip: IOStreams::Gzip,
            zip:  IOStreams::Zip,
            pgp:  IOStreams::Pgp,
            gpg:  IOStreams::Pgp,
            xlsx: IOStreams::Xlsx,
            xlsm: IOStreams::Xlsx,
            zst:  IOStreams::Zstd
          }.each_pair do |extension, format|
            assert_equal format, IOStreams.extensions[extension], extension
          end
        end

        it "declares whether each built-in format is compressed or encrypted" do
          compressed = %i[bz2 gz gzip zip xlsx xlsm zst]
          encrypted  = %i[enc pgp gpg]
          %i[bz2 enc gz gzip zip pgp gpg xlsx xlsm zst].each do |extension|
            format = IOStreams.extensions[extension]

            assert_equal compressed.include?(extension), format.compressed?, extension
            assert_equal encrypted.include?(extension), format.encrypted?, extension
          end
        end

        it "returns a copy, which can be changed without changing the registry" do
          extensions = IOStreams.extensions
          extensions.delete(:gz)

          assert_equal IOStreams::Gzip, IOStreams.extensions[:gz]
        end
      end

      describe ".extension" do
        it "returns the format registered for the extension, in any case" do
          assert_equal IOStreams::Gzip, IOStreams.extension(:gz)
          assert_equal IOStreams::Gzip, IOStreams.extension("GZ")
          assert_equal IOStreams::Pgp, IOStreams.extension(:Gpg)
        end

        it "returns nil for an extension that is not registered, or the built-in encode stream" do
          assert_nil IOStreams.extension(:unknown)
          assert_nil IOStreams.extension(:encode)
        end

        it "returns the format of an extension registered in upper case" do
          IOStreams.register_extension(:ABC123, IOStreams::Gzip)

          assert_equal IOStreams::Gzip, IOStreams.extension(:ABC123)
          assert_equal IOStreams::Gzip, IOStreams.extension(:abc123)
        ensure
          IOStreams.deregister_extension(:abc123)
        end
      end

      describe ".scheme" do
        it "returns the registered scheme" do
          assert_equal IOStreams::Paths::S3, IOStreams.scheme(:s3)
        end

        it "returns the registered scheme in any case, as it is registered" do
          assert_equal IOStreams::Paths::S3, IOStreams.scheme(:S3)
          assert_equal IOStreams::Paths::HTTP, IOStreams.scheme("HTTPS")
          assert_equal IOStreams::Paths::File, IOStreams.scheme(nil)
        end

        it "raises an exception for an unknown scheme" do
          assert_raises ArgumentError do
            IOStreams.scheme(:unknown_scheme)
          end
        end
      end

      describe ".redact_path_options" do
        it "replaces the SFTP password and identity key" do
          options = {"username" => "jack", "password" => "a", "ssh_options" => {"IdentityKey" => "b", "IdentityFile" => "~/.ssh/id"}}

          assert_equal({"username" => "jack", "password" => "[FILTERED]",
                        "ssh_options" => {"IdentityKey" => "[FILTERED]", "IdentityFile" => "~/.ssh/id"}},
                       IOStreams.redact_path_options("sftp://example.org/a.csv", options))
        end

        it "replaces the S3 secrets, also within the client options" do
          options = {client: {region: "east", secret_access_key: "a", session_token: "b"}, acl: "private", sse_customer_key: "c"}

          assert_equal({client: {region: "east", secret_access_key: "[FILTERED]", session_token: "[FILTERED]"},
                        acl: "private", sse_customer_key: "[FILTERED]"},
                       IOStreams.redact_path_options("s3://bucket/a.csv", options))
        end

        it "replaces the HTTP password, parameters and authentication headers" do
          options = {username: "jack", password: "a", parameters: {key: "b"},
                     headers: {"Authorization" => "c", "X-Api-Key" => "d", "Cookie" => "e", "Accept" => "text/csv"}}

          assert_equal({username: "jack", password: "[FILTERED]", parameters: "[FILTERED]",
                        headers: {"Authorization" => "[FILTERED]", "X-Api-Key" => "[FILTERED]", "Cookie" => "[FILTERED]",
                                  "Accept" => "text/csv"}},
                       IOStreams.redact_path_options("https://example.org/a.csv", options))
        end

        it "keeps the options of a local path" do
          assert_equal({create_path: false}, IOStreams.redact_path_options("/tmp/a.csv", create_path: false))
        end

        it "replaces every value when the url is not valid, since its path class is not known" do
          assert_equal({password: "[FILTERED]", port: "[FILTERED]"}, IOStreams.redact_path_options("ftp://example.org/a", password: "a", port: 21))
          assert_equal({port: "[FILTERED]"}, IOStreams.redact_path_options("sftp://example.org:ssh/a", port: 22))
        end

        it "replaces every value when the class registered for the scheme cannot say which are sensitive" do
          IOStreams.register_scheme(:other, Class.new)

          assert_equal({region: "[FILTERED]"}, IOStreams.redact_path_options("other://bucket/a.csv", region: "east"))
        ensure
          TestRegistry.remove_scheme(:other)
        end
      end

      describe ".redact_stream_options" do
        it "replaces the sensitive options of each stream" do
          streams = {pgp: {passphrase: "a", recipient: "a@b.org"}, zip: nil}

          assert_equal({pgp: {passphrase: "[FILTERED]", recipient: "a@b.org"}, zip: nil}, IOStreams.redact_stream_options(streams))
        end

        it "replaces every option of a stream that is not registered" do
          assert_equal({gone: {region: "[FILTERED]"}}, IOStreams.redact_stream_options(gone: {region: "east"}))
        end

        it "replaces options that are not a Hash, since they cannot say which of their values are sensitive" do
          assert_equal({pgp: "[FILTERED]"}, IOStreams.redact_stream_options(pgp: "secret"))
          assert_equal({pgp: "[FILTERED]"}, IOStreams.redact_stream_options(pgp: [[:passphrase, "secret"]]))
        end

        it "replaces the sensitive options of the rows of a tabular format as its format decides, as #inspect does" do
          assert_equal({parquet: {compression: "zstd"}}, IOStreams.redact_stream_options(parquet: {compression: "zstd"}))
          assert_equal({parquet: {compression: "zstd"}, gz: {level: 1}}, IOStreams.redact_stream_options(parquet: {compression: "zstd"}, gz: {level: 1}))
        end

        it "replaces the options of a name that a registered extension takes as the extension decides, as #option does" do
          reader = Class.new(IOStreams::Reader) do
            def self.option_names = %i[compression]
            def self.sensitive_option_names = %i[compression]
          end
          IOStreams.register_extension(:parquet, reader, nil)

          assert_equal({parquet: {compression: "[FILTERED]"}}, IOStreams.redact_stream_options(parquet: {compression: "zstd"}))
        ensure
          IOStreams.deregister_extension(:parquet)
        end
      end

      describe ".tabular_formats" do
        it "includes the registered formats" do
          %i[array csv fixed hash json parquet psv text].each do |format|
            assert_includes IOStreams.tabular_formats, format
          end
        end

        it "does not include the formats of the streams, which are extensions" do
          refute_includes IOStreams.tabular_formats, :gz
        end

        it "includes each format that a path accepts" do
          IOStreams.tabular_formats.each do |format|
            assert_equal format, IOStreams.path("sample").format(format).format
          end
        end

        it "is frozen, so that it cannot change the formats" do
          assert_predicate IOStreams.tabular_formats, :frozen?
        end
      end

      describe ".schemes" do
        it "includes the registered schemes" do
          %i[file http https sftp s3 gs].each do |scheme|
            assert_includes IOStreams.schemes.keys, scheme
          end
        end
      end

      describe ".register_scheme" do
        it "raises an exception for an invalid scheme name" do
          assert_raises ArgumentError do
            IOStreams.register_scheme("invalid name", IOStreams::Paths::File)
          end
        end
      end

      describe ".each_child" do
        let :child_files do
          %w[abc.csv def.csv ghi.txt]
        end

        before do
          child_files.each { |name| IOStreams.join("each_child_test", name).write("data") }
        end

        after do
          child_files.each { |name| IOStreams.join("each_child_test", name).delete }
        end

        it "yields the path when the pattern is an exact file name" do
          children = []
          IOStreams.each_child(IOStreams.join("each_child_test", "abc.csv").to_s) { |path| children << path.to_s }

          assert_equal [IOStreams.join("each_child_test", "abc.csv").to_s], children
        end

        it "yields an exact directory name only when requested" do
          directory = IOStreams.join("each_child_test").to_s
          children  = []
          IOStreams.each_child(directory) { |path| children << path.to_s }

          assert_empty children
          IOStreams.each_child(directory, directories: true) { |path| children << path.to_s }

          assert_equal [directory], children
        end

        it "yields an exact file name in the current directory" do
          children = []
          Dir.chdir(IOStreams.join("each_child_test").to_s) do
            IOStreams.each_child("abc.csv") { |path| children << path.to_s }
          end

          assert_equal ["abc.csv"], children
        end

        it "yields matching children" do
          children = []
          IOStreams.each_child(IOStreams.join("each_child_test", "*.csv").to_s) { |path| children << path.to_s }

          assert_equal(%w[abc.csv def.csv].map { |name| IOStreams.join("each_child_test", name).to_s }, children.sort)
        end

        it "takes the pattern from the path of a url, decoded like the rest of its path" do
          IOStreams.join("each_child_test", "100%.csv").write("data")
          directory = IOStreams.join("each_child_test").to_s
          children  = []
          IOStreams.each_child("file://#{directory}/100%25*.csv") { |path| children << path.to_s }

          assert_equal [IOStreams.join("each_child_test", "100%.csv").to_s], children
        ensure
          IOStreams.join("each_child_test", "100%.csv").delete
        end

        it "searches the current directory when the pattern has no directory" do
          children = []
          Dir.chdir(IOStreams.join("each_child_test").to_s) do
            IOStreams.each_child("*.csv") { |path| children << path.to_s }
          end

          assert_equal %w[abc.csv def.csv], children.sort
        end

        it "raises ArgumentError for a pattern that is not a String, as the #each_child of a local, S3 or SFTP path does" do
          directory = IOStreams.join("each_child_test").to_s
          patterns  = [Pathname.new("#{directory}/*.csv"), :"s3://bucket/data/*.csv", :"sftp://example.org/data/*.csv", false, nil, 1]
          patterns.each do |pattern|
            error = assert_raises(ArgumentError, pattern.inspect) { IOStreams.each_child(pattern) { |path| flunk(path.to_s) } }
            assert_equal "The pattern must be a String, not #{pattern.inspect}", error.message
          end

          paths = [IOStreams.path(directory), IOStreams.path("s3://bucket/data"), IOStreams.path("sftp://example.org/data")]
          paths.product([Pathname.new("*.csv"), false]).each do |path, pattern|
            assert_raises(ArgumentError, "#{path} #{pattern.inspect}") { path.each_child(pattern) { |child| flunk(child.to_s) } }
            assert_raises(ArgumentError, "#{path} #{pattern.inspect}") { path.children(pattern) }
          end
        end
      end

      describe ".display_name" do
        it "is the display name of a path without a pattern" do
          ["/in/a.csv", "data/a.csv", "s3://bucket/in/a.csv", "sftp://jack:secret@example.org/in/a.csv",
           "https://jack:secret@example.org/in/a.csv", "sftp://jack:secret@example.org/", "s3://bucket/", "/",
           "sftp://jack:secret@example.org/in/a%3Fb.csv"].each do |name|
            assert_equal IOStreams.path(name).display_name, IOStreams.display_name(name), name
          end
        end

        it "shows a local pattern as it is" do
          assert_equal "*.csv", IOStreams.display_name("*.csv")
          assert_equal "in/**/*.csv", IOStreams.display_name("in/**/*.csv")
          assert_equal "/in/*.{csv,txt}", IOStreams.display_name("/in/*.{csv,txt}")
        end

        it "shows the pattern of a url without its user name or password, also with characters a url cannot hold" do
          assert_equal "sftp://example.org/in/*.{csv,txt}",
                       IOStreams.display_name("sftp://jack:secret@example.org/in/*.{csv,txt}")
          assert_equal "sftp://example.org/*.csv", IOStreams.display_name("sftp://jack:secret@example.org/*.csv")
          assert_equal "https://example.org/in/*.csv", IOStreams.display_name("https://jack:secret@example.org/in/*.csv")
          assert_equal "s3://bucket/in/**/*.csv", IOStreams.display_name("s3://bucket/in/**/*.csv")
        end

        it "shows the pattern of a url as the url writes it, so that an encoded ? does not read as a query" do
          assert_equal "s3://bucket/in/caf%C3%A9*.csv", IOStreams.display_name("s3://bucket/in/caf%C3%A9*.csv")
          assert_equal "sftp://example.org/in/a%3Fb*.csv", IOStreams.display_name("sftp://jack:secret@example.org/in/a%3Fb*.csv")
        end

        it "shows a pattern at the root of a url once" do
          assert_equal "sftp://example.org/*.csv", IOStreams.display_name("sftp://jack:secret@example.org/*.csv")
          assert_equal "s3://bucket/**/*.csv", IOStreams.display_name("s3://bucket/**/*.csv")
          assert_equal "/*.csv", IOStreams.display_name("/*.csv")
        end

        it "shows each byte of a pattern that is not valid UTF-8 as \\xHH" do
          assert_equal "in/caf\\xE9*.csv", IOStreams.display_name("in/caf\xE9*.csv".b)
        end

        it "raises, rather than show credentials, for a url that each_child rejects" do
          ["sftp://jack:secret@ho{st/in/*.csv", "sftp://jack:secret@example.org/in/*.csv?password=secret"].each do |name|
            error = assert_raises(ArgumentError) { IOStreams.display_name(name) }
            refute_includes error.message, "secret"
          end
        end

        it "raises for a pattern that is not a String, as each_child does" do
          assert_raises(ArgumentError) { IOStreams.display_name(Pathname.new("*.csv")) }
        end
      end
    end
  end
end
