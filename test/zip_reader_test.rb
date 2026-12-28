# frozen_string_literal: true

require_relative "test_helper"
require "rbconfig"
require "zip"

class ZipReaderTest < Minitest::Test
  describe IOStreams::Zip::Reader do
    let :file_name do
      File.join(File.dirname(__FILE__), "files", "text.zip")
    end

    let :multiple_zip_file_name do
      File.join(File.dirname(__FILE__), "files", "multiple_files.zip")
    end

    let :contents_test_txt do
      File.read(File.join(File.dirname(__FILE__), "files", "text.txt"))
    end

    let :contents_test_json do
      File.read(File.join(File.dirname(__FILE__), "files", "test.json"))
    end

    let :decompressed do
      Zip::File.open(file_name) { |zip_file| zip_file.first.get_input_stream.read }
    end

    describe ".file" do
      it "reads the first file, skipping folders" do
        Dir.mktmpdir do |dir|
          zip_file_name = File.join(dir, "folder.zip")
          Zip::File.open(zip_file_name, create: true) do |zip|
            zip.mkdir("folder")
            zip.get_output_stream("folder/data.csv") { |io| io.write("a,b\n") }
          end

          assert_equal "a,b\n", IOStreams.path(zip_file_name).read
        end
      end

      it "reads the first file" do
        result = IOStreams::Zip::Reader.file(file_name, &:read)

        assert_equal decompressed, result
      end

      it "raises LoadError asking to install rubyzip when it is not installed" do
        skip "JRuby reads zip files with java.util.zip" if defined?(JRuby)

        # A new process, since the tests have already loaded rubyzip, which hides it, as if it were not installed.
        script = <<~'RUBY'
          module Kernel
            alias_method :require_installed, :require

            def require(name)
              raise(LoadError, "cannot load such file -- #{name}") if name == "zip"

              require_installed(name)
            end
          end
          require "iostreams"
          begin
            IOStreams.path(ARGV.first).read
          rescue LoadError => e
            print e.message
          end
        RUBY
        lib     = File.expand_path("../lib", __dir__)
        message = IO.popen([RbConfig.ruby, "-I", lib, "-e", script, file_name], err: File::NULL, &:read)

        assert_equal "Please install the gem 'rubyzip' to support Zip. cannot load such file -- zip", message
      end

      it "reads entry within zip file" do
        result = IOStreams::Zip::Reader.file(multiple_zip_file_name, entry_file_name: "text.txt", &:read)

        assert_equal contents_test_txt, result
      end

      it "reads another entry within zip file" do
        result = IOStreams::Zip::Reader.file(multiple_zip_file_name, entry_file_name: "test.json", &:read)

        assert_equal contents_test_json, result
      end

      describe "by a name that is not ASCII" do
        let :dir do
          Dir.mktmpdir("iostreams")
        end

        let :zip_file_name do
          File.join(dir, "names.zip")
        end

        after do
          FileUtils.rm_rf(dir)
        end

        it "reads the file that was written by the same name" do
          IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").write("a,b\n")

          assert_equal "a,b\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").read
        end

        it "reads the file by its name in another encoding" do
          IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").write("a,b\n")
          latin1 = "café.csv".encode("ISO-8859-1")

          assert_equal "a,b\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: latin1).read
          assert_equal "a,b\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv".b).read
        end

        describe "of a zip file that another program named its files in" do
          # Writes a zip file that names its files by the supplied names, without flagging them as UTF-8.
          def write_unflagged(*names)
            ::Zip::OutputStream.open(zip_file_name) do |zip|
              names.each do |name|
                zip.put_next_entry(name.b)
                zip.write("#{name.b.unpack1('H*')}\n")
              end
            end
          end

          it "reads a file named by bytes that are not UTF-8, by those bytes and by its name in ISO-8859-1" do
            write_unflagged("caf\xE9.csv".b)

            assert_equal "636166e92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "caf\xE9.csv".b).read
            assert_equal "636166e92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").read
          end

          it "reads every other file, and the first file, of a zip file with a name that is not UTF-8" do
            write_unflagged("caf\xE9.csv".b, "data.csv")

            assert_equal "636166e92e637376\n", IOStreams.path(zip_file_name).read
            assert_equal "646174612e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "data.csv").read
          end

          it "reads a file named in UTF-8 without the flag, by its name" do
            write_unflagged("日本.csv")

            assert_equal "e697a5e69cac2e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "日本.csv").read
          end

          it "reads the file of the name, rather than one that has it by its bytes in ISO-8859-1" do
            write_unflagged("caf\xE9.csv".b, "café.csv")

            assert_equal "636166c3a92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").read
            assert_equal "636166e92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "caf\xE9.csv".b).read
            assert_equal "636166c3a92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv".encode("ISO-8859-1")).read
            assert_equal "636166c3a92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv".encode("Windows-1252")).read
          end

          it "reads a file named by the bytes of a name in another encoding than ISO-8859-1, by that name" do
            write_unflagged("\x80.csv".b)

            assert_equal "802e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "€.csv".encode("Windows-1252")).read
          end

          it "reads a file that has the name by the bytes that it was given, rather than by its bytes in ISO-8859-1" do
            write_unflagged("caf\xE9.csv".b, "caf\x82.csv".b)

            assert_equal "636166822e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv".encode("IBM437")).read
          end

          it "reads the first file that has the name by its bytes in ISO-8859-1, after the others and any folders" do
            write_unflagged("dir/", "data.csv", "sub/", "caf\xE9.csv".b, "b\xE9.csv".b, "last.csv")

            assert_equal "636166e92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").read
            assert_equal "62e92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "bé.csv").read
          end

          it "reads a file by a name that differs only in case, when rubyzip holds the names as text and ignores case" do
            skip "JRuby reads zip files with java.util.zip" if defined?(JRuby)

            write_unflagged("café.csv")
            encoding = ::Zip.force_entry_names_encoding
            case_insensitive = ::Zip.case_insensitive_match
            begin
              ::Zip.force_entry_names_encoding = "UTF-8"
              ::Zip.case_insensitive_match = true

              assert_equal "636166c3a92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "CAFÉ.csv").read

              write_unflagged("caf\xC9.csv".b)
              ::Zip.force_entry_names_encoding = "Windows-1252"

              assert_equal "636166c92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").read
              assert_equal "636166c92e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv".encode("Windows-1252")).read
            ensure
              ::Zip.force_entry_names_encoding = encoding
              ::Zip.case_insensitive_match = case_insensitive
            end
          end

          it "does not read a file that is named in UTF-8 by the bytes of its name in ISO-8859-1" do
            IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").write("a,b\n")

            error = assert_raises(IOStreams::Errors::StreamFailure) do
              IOStreams.path(zip_file_name).option(:zip, entry_file_name: "caf\xE9.csv".b).read
            end
            assert_kind_of IOStreams::Errors::MissingEntry, error
          end

          it "does not read a file named in another encoding by a name that ISO-8859-1 does not hold" do
            write_unflagged("日本.csv".encode("Shift_JIS"))

            error = assert_raises(IOStreams::Errors::StreamFailure) do
              IOStreams.path(zip_file_name).option(:zip, entry_file_name: "日本.csv").read
            end
            assert_kind_of IOStreams::Errors::MissingEntry, error
            assert_equal "93fa967b2e637376\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "日本.csv".encode("Shift_JIS").b).read
          end
        end

        it "reads a file by its name in an encoding that is not ASCII-compatible" do
          IOStreams.path(zip_file_name).option(:zip, entry_file_name: "data.csv").write("a,b\n")

          assert_equal "a,b\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: "data.csv".encode("UTF-16LE")).read
        end

        it "reads a file by a Symbol, by its name" do
          IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").write("a,b\n")

          assert_equal "a,b\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: :"café.csv").read
          IOStreams.path(zip_file_name).option(:zip, entry_file_name: "data.csv").write("c,d\n")

          assert_equal "c,d\n", IOStreams.path(zip_file_name).option(:zip, entry_file_name: :"data.csv").read
          error = assert_raises(IOStreams::Errors::StreamFailure) do
            IOStreams.path(zip_file_name).option(:zip, entry_file_name: :missing).read
          end
          assert_kind_of IOStreams::Errors::MissingEntry, error
        end

        it "raises for a name that the zip file does not hold" do
          IOStreams.path(zip_file_name).option(:zip, entry_file_name: "café.csv").write("a,b\n")

          error = assert_raises(IOStreams::Errors::StreamFailure) do
            IOStreams.path(zip_file_name).option(:zip, entry_file_name: "cafe.csv").read
          end
          assert_kind_of IOStreams::Errors::MissingEntry, error
        end
      end

      describe "a zip file that cannot be read" do
        let :dir do
          Dir.mktmpdir("iostreams")
        end

        let :data do
          Array.new(20_000) { |i| "#{i},#{Random.new(i).bytes(8).unpack1('H*')}\n" }.join
        end

        after do
          FileUtils.rm_rf(dir)
        end

        # Returns [String] the name of a zip file holding the data as "data.csv", with one bit of its data flipped.
        def corrupt_zip(compression_method)
          zip_file_name = File.join(dir, "corrupt.zip")
          Zip::File.open(zip_file_name, create: true) do |zip|
            zip.get_output_stream("data.csv", compression_method: compression_method) { |io| io.write(data) }
          end
          bytes  = File.binread(zip_file_name)
          middle = bytes.bytesize / 2
          bytes.setbyte(middle, bytes.getbyte(middle) ^ 0x01)
          File.binwrite(zip_file_name, bytes)
          zip_file_name
        end

        # Returns [String] the name of a zip file holding the data as "data.csv", compressed, which records the supplied
        # size for it: in its local header, which starts the zip file, 22 bytes into it, and in its header in the central
        # directory, 24 bytes into it, at the offset that the end record holds 16 bytes into it. It is written without
        # Zip64, which rubyzip 3 writes by default, so that those headers hold the size, rather than its Zip64 extra field.
        def zip_recording_size(size)
          zip_file_name = File.join(dir, "size.zip")
          zip64         = ::Zip.write_zip64_support
          begin
            ::Zip.write_zip64_support = false
            Zip::File.open(zip_file_name, create: true) { |zip| zip.get_output_stream("data.csv") { |io| io.write(data) } }
          ensure
            ::Zip.write_zip64_support = zip64
          end
          bytes   = File.binread(zip_file_name)
          central = bytes.byteslice(bytes.rindex("PK\x05\x06".b) + 16, 4).unpack1("V")
          [22, central + 24].each do |offset|
            assert_equal data.bytesize, bytes.byteslice(offset, 4).unpack1("V")
            bytes[offset, 4] = [size].pack("V")
          end
          File.binwrite(zip_file_name, bytes)
          zip_file_name
        end

        # Returns [true|false] whether rubyzip, which reads zip files on MRI, raises its own error for a file that is
        # larger than the zip file records, as soon as it has read more than that, as it does from 3.9, before IOStreams
        # checks the size of the whole file. JRuby reads zip files with java.util.zip.
        def rubyzip_checks_size?
          !defined?(JRuby) && Gem::Version.new(Zip::VERSION) >= Gem::Version.new("3.9")
        end

        # Returns [true|false] whether rubyzip, which reads zip files on MRI, raises its own error for a file whose CRC32
        # is not the one that the zip file records, as it does from 3.10, before IOStreams checks it.
        def rubyzip_checks_crc?
          !defined?(JRuby) && Gem::Version.new(Zip::VERSION) >= Gem::Version.new("3.10")
        end

        # Returns [IOStreams::Errors::StreamFailure] that the block raises, once it checks that it is tagged with the
        # supplied kind of failure, and names the zip file as its display name.
        def assert_stream_failure(kind, zip_file_name, &)
          error = assert_raises(kind, &)
          assert_instance_of IOStreams::Errors::StreamFailure, error
          assert_equal zip_file_name, error.display_name
          error
        end

        # Returns [Zip::EntrySizeError] that the block raises, the error of rubyzip from 3.9 for a file that is larger
        # than the zip file records, once it checks that it is kept, tagged as Corrupt, that it names the zip file as its
        # display name, and that its message starts with the zip file and names the file.
        def assert_entry_size_error(zip_file_name, &)
          error = assert_raises(IOStreams::Errors::Corrupt, &)
          assert_instance_of Zip::EntrySizeError, error
          assert_equal zip_file_name, error.display_name
          assert_match(/\A#{Regexp.escape(zip_file_name)}: .*'data\.csv'/, error.message)
          error
        end

        # Checks that the block raises for a file whose CRC32 is not the one that the zip file of the supplied name
        # records, tagged as Corrupt, naming the zip file and the file: the error of rubyzip from 3.10, which is kept,
        # and otherwise that of IOStreams.
        def assert_crc_error(zip_file_name, &)
          if rubyzip_checks_crc?
            error = assert_raises(IOStreams::Errors::Corrupt, &)
            assert_instance_of Zip::EntryCRCError, error
            assert_equal zip_file_name, error.display_name
            assert_match(/\A#{Regexp.escape(zip_file_name)}: .*'data\.csv'.*CRC/, error.message)
          else
            error = assert_stream_failure(IOStreams::Errors::Corrupt, zip_file_name, &)
            assert_match(/\AThe file "data.csv" within the zip file #{Regexp.escape(zip_file_name)} is corrupt: invalid entry CRC \(expected 0x\h+ but got 0x\h+\)\z/,
                         error.message)
          end
        end

        it "raises Corrupt naming the file and the zip file when the data of the file is corrupt" do
          zip_file_name = corrupt_zip(Zip::Entry::STORED)

          assert_crc_error(zip_file_name) { IOStreams.path(zip_file_name).read }
        end

        it "raises Corrupt when the compressed data of the file is corrupt" do
          zip_file_name = corrupt_zip(Zip::Entry::DEFLATED)

          # On MRI the flipped bit inflates the file to more data than the zip file records, which rubyzip finds from 3.9.
          if rubyzip_checks_size?
            assert_entry_size_error(zip_file_name) { IOStreams.path(zip_file_name).read }
          else
            error = assert_stream_failure(IOStreams::Errors::Corrupt, zip_file_name) { IOStreams.path(zip_file_name).read }
            # Java checks the CRC32 before the size.
            assert_match(/\AThe file "data.csv" within the zip file #{Regexp.escape(zip_file_name)} is corrupt: invalid entry (size|CRC)/,
                         error.message)
          end
        end

        it "raises Corrupt naming the file and the zip file when the file is larger than the zip file records" do
          zip_file_name = zip_recording_size(data.bytesize - 1)

          if rubyzip_checks_size?
            # rubyzip raises its own error, which is kept, tagged, as soon as it has read more than the zip file records.
            assert_entry_size_error(zip_file_name) { IOStreams.path(zip_file_name).read }
          else
            error = assert_stream_failure(IOStreams::Errors::Corrupt, zip_file_name) { IOStreams.path(zip_file_name).read }
            assert_equal "The file \"data.csv\" within the zip file #{zip_file_name} is corrupt: invalid entry size " \
                         "(expected #{data.bytesize - 1} but got #{data.bytesize} bytes)", error.message
          end
        end

        it "raises Corrupt naming the file and the zip file when the file is smaller than the zip file records" do
          zip_file_name = zip_recording_size(data.bytesize + 1)

          # rubyzip does not check it, also from 3.9, so IOStreams does, once it has read the whole file.
          error = assert_stream_failure(IOStreams::Errors::Corrupt, zip_file_name) { IOStreams.path(zip_file_name).read }
          assert_equal "The file \"data.csv\" within the zip file #{zip_file_name} is corrupt: invalid entry size " \
                       "(expected #{data.bytesize + 1} but got #{data.bytesize} bytes)", error.message
        end

        it "raises Corrupt for compressed data that cannot be decompressed" do
          zip_file_name = corrupt_zip(Zip::Entry::DEFLATED)
          bytes         = File.binread(zip_file_name)
          # The compressed data follows the local header of the file, its name and its extra field. Starting it with a
          # block of a type that deflate does not have, 3, makes zlib raise.
          name_length, extra_length = bytes.byteslice(26, 4).unpack("vv")
          bytes.setbyte(30 + name_length + extra_length, 0xFF)
          File.binwrite(zip_file_name, bytes)

          error = assert_raises(IOStreams::Errors::Corrupt) { IOStreams.path(zip_file_name).read }
          # On MRI rubyzip raises its own error for data that it cannot decompress, which is tagged.
          assert_instance_of(defined?(JRuby) ? IOStreams::Errors::StreamFailure : Zip::DecompressionError, error)
          assert_equal zip_file_name, error.display_name
          assert_includes error.message, zip_file_name
          assert_includes error.message, "invalid block type"
        end

        it "raises Corrupt for a file that is not a zip file" do
          zip_file_name = File.join(dir, "text.zip")
          File.write(zip_file_name, "Not a zip file\n" * 100)

          error = assert_raises(IOStreams::Errors::Corrupt) { IOStreams.path(zip_file_name).read }
          if defined?(JRuby)
            assert_instance_of IOStreams::Errors::StreamFailure, error
            assert_equal "The file #{zip_file_name} is not a zip file", error.message
          else
            # rubyzip raises its own error, which is tagged, so that it can still be rescued as in v2.1.
            assert_instance_of Zip::Error, error
            assert_equal "#{zip_file_name}: Zip end of central directory signature not found", error.message
          end

          assert_equal zip_file_name, error.display_name
        end

        it "raises Corrupt for a zip file whose end record is cut short" do
          zip_file_name = File.join(dir, "data.zip")
          Zip::File.open(zip_file_name, create: true) { |zip| zip.get_output_stream("data.csv") { |io| io.write(data) } }
          bytes = File.binread(zip_file_name)

          # The end of central directory record is 22 bytes. rubyzip 3.7.0 raises NoMethodError, TypeError or
          # ArgumentError for most of these, which are tagged too.
          (1..22).each do |cut|
            File.binwrite(zip_file_name, bytes.byteslice(0, bytes.bytesize - cut))
            if defined?(JRuby)
              # java.util.zip reads the header before each file, so the end record does not matter.
              assert_equal data, IOStreams.path(zip_file_name).read
            else
              error = assert_raises(IOStreams::Errors::Corrupt, "cut #{cut}") { IOStreams.path(zip_file_name).read }
              assert_equal zip_file_name, error.display_name
            end
          end
        end

        it "raises Corrupt for an empty file" do
          zip_file_name = File.join(dir, "empty.zip")
          File.write(zip_file_name, "")

          error = assert_raises(IOStreams::Errors::Corrupt) { IOStreams.path(zip_file_name).read }
          assert_equal zip_file_name, error.display_name
        end

        it "reads the data of a file that is not corrupt" do
          zip_file_name = File.join(dir, "data.zip")
          Zip::File.open(zip_file_name, create: true) { |zip| zip.get_output_stream("data.csv") { |io| io.write(data) } }

          assert_equal data, IOStreams.path(zip_file_name).read
        end

        it "raises MissingEntry naming the zip file when it does not contain a file, only folders" do
          zip_file_name = File.join(dir, "folders.zip")
          Zip::File.open(zip_file_name, create: true) { |zip| zip.mkdir("folder") }

          called = false
          error  = assert_stream_failure(IOStreams::Errors::MissingEntry, zip_file_name) do
            IOStreams.path(zip_file_name).reader { called = true }
          end
          assert_equal "The zip file #{zip_file_name} does not contain a file", error.message
          refute called
        end

        it "raises MissingEntry for a zip file without any entries" do
          zip_file_name = File.join(dir, "no_entries.zip")
          # The end of the central directory of a zip file without any entries.
          File.binwrite(zip_file_name, "PK\x05\x06#{"\0" * 18}")

          error = assert_stream_failure(IOStreams::Errors::MissingEntry, zip_file_name) { IOStreams.path(zip_file_name).read }
          assert_equal "The zip file #{zip_file_name} does not contain a file", error.message
        end

        it "raises MissingEntry naming the file and the zip file when the zip file does not contain the file to read" do
          # Named as the path names it, see #display_name.
          zip_file_name = multiple_zip_file_name

          error = assert_stream_failure(IOStreams::Errors::MissingEntry, zip_file_name) do
            IOStreams.path(multiple_zip_file_name).option(:zip, entry_file_name: "missing.csv").read
          end
          assert_equal "The zip file #{zip_file_name} does not contain the file \"missing.csv\"", error.message
        end

        it "names the zip file that is read, rather than the temp file that it is copied into" do
          zip_file_name = File.join(dir, "folders.zip")
          Zip::File.open(zip_file_name, create: true) { |zip| zip.mkdir("folder") }
          stream = IOStreams.stream(StringIO.new(File.binread(zip_file_name))).file_name("archive/folders.zip")

          error = assert_stream_failure(IOStreams::Errors::MissingEntry, "archive/folders.zip") { stream.read }
          assert_equal "The zip file archive/folders.zip does not contain a file", error.message
        end

        it "names the path that is read, rather than the file name that is set to choose its streams" do
          zip_file_name = File.join(dir, "upload-1234")
          File.binwrite(zip_file_name, "PK\x05\x06#{"\0" * 18}")
          path = IOStreams.path(zip_file_name).file_name("folders.zip")

          error = assert_stream_failure(IOStreams::Errors::MissingEntry, zip_file_name) { path.read }
          assert_equal "The zip file #{zip_file_name} does not contain a file", error.message
        end

        it "names the zip file of a corrupt file that is read from a stream" do
          stream = IOStreams.stream(StringIO.new(File.binread(corrupt_zip(Zip::Entry::STORED)))).file_name("archive/corrupt.zip")

          assert_crc_error("archive/corrupt.zip") { stream.read }
        end

        it "names the zip file that is read when it is not a zip file" do
          stream = IOStreams.stream(StringIO.new("not a zip file")).file_name("archive/bad.zip")

          error = assert_raises(IOStreams::Errors::Corrupt) { stream.read }
          if defined?(JRuby)
            assert_instance_of IOStreams::Errors::StreamFailure, error
            assert_equal "The file archive/bad.zip is not a zip file", error.message
          else
            assert_instance_of Zip::Error, error
            assert_equal "archive/bad.zip: Zip end of central directory signature not found", error.message
          end

          assert_equal "archive/bad.zip", error.display_name
        end

        it "raises MissingEntry when the file to read is a folder" do
          zip_file_name = File.join(dir, "folder.zip")
          Zip::File.open(zip_file_name, create: true) do |zip|
            zip.mkdir("folder")
            zip.get_output_stream("folder/data.csv") { |io| io.write("a,b\n") }
          end

          error = assert_stream_failure(IOStreams::Errors::MissingEntry, zip_file_name) do
            IOStreams.path(zip_file_name).option(:zip, entry_file_name: "folder/").read
          end
          assert_equal "The zip file #{zip_file_name} does not contain the file \"folder/\"", error.message
        end

        it "does not tag an exception that the block raises" do
          zip_file_name = File.join(dir, "data.zip")
          Zip::File.open(zip_file_name, create: true) { |zip| zip.get_output_stream("data.csv") { |io| io.write(data) } }

          error = assert_raises(Zip::Error) { IOStreams.path(zip_file_name).reader { raise(Zip::Error, "from the block") } }
          refute_kind_of IOStreams::Errors::StreamError, error
        end
      end

      it "reads, and raises MissingEntry, without rubyzip on JRuby, which reads zip files with java.util.zip" do
        skip "MRI reads zip files with rubyzip" unless defined?(JRuby)

        # A new process, since the tests have already loaded rubyzip, which hides it, as if it were not installed.
        script = <<~'RUBY'
          module Kernel
            alias_method :require_installed, :require

            def require(name)
              raise(LoadError, "cannot load such file -- #{name}") if name == "zip"

              require_installed(name)
            end
          end
          require "iostreams"
          print IOStreams.path(ARGV.first).read.bytesize
          begin
            IOStreams.path(ARGV.first).option(:zip, entry_file_name: "missing.csv").read
          rescue IOStreams::Errors::MissingEntry => e
            print " #{e.class}"
          end
          print " #{defined?(Zip::Error).inspect}"
        RUBY
        lib    = File.expand_path("../lib", __dir__)
        output = IO.popen([RbConfig.ruby, "-I", lib, "-e", script, file_name], err: File::NULL, &:read)

        assert_equal "#{decompressed.bytesize} IOStreams::Errors::StreamFailure nil", output
      end
    end
  end
end
