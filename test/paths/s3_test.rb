# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../s3_stub"
require_relative "../range_cases"
require "logger"

module Paths
  class S3Test < Minitest::Test
    # Runs against the bucket in the 'S3_BUCKET_NAME' environment variable when it is set,
    # otherwise against an in-memory S3.
    describe IOStreams::Paths::S3 do
      before do
        IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
        S3Stub.install unless ENV["S3_BUCKET_NAME"]
      end

      after do
        S3Stub.uninstall unless ENV["S3_BUCKET_NAME"]
      end

      let :file_name do
        File.join(File.dirname(__FILE__), "..", "files", "text file.txt")
      end

      let :raw do
        File.read(file_name)
      end

      let(:root_path) { IOStreams::Paths::S3.new("s3://#{ENV.fetch('S3_BUCKET_NAME', 'iostreams-test')}/iostreams_test") }

      let :existing_path do
        path = root_path.join("test.txt")
        path.write(raw) unless path.exist?
        path
      end

      let :missing_path do
        root_path.join("unknown.txt")
      end

      let :write_path do
        root_path.join("writer_test.txt").delete
      end

      describe "#delete" do
        it "deletes an existing file, and returns the path" do
          path = existing_path

          assert_same path, path.delete
          refute_predicate path, :exist?
        end

        it "does nothing for a file that does not exist, and returns the path" do
          assert_same missing_path, missing_path.delete
          refute_predicate missing_path, :exist?
        end

        it "does nothing for the bucket itself, which is a directory, like any other directory" do
          existing_path
          bucket = IOStreams::Paths::S3.new("s3://#{root_path.bucket_name}")

          assert_same bucket, bucket.delete
          assert_predicate existing_path, :exist?
        end
      end

      describe "#delete_all" do
        it "deletes every key within the path, but not keys that only start with the same characters" do
          directory = root_path.join("delete_all_test")
          directory.join("a.txt").write(raw)
          directory.join("sub/b.txt").write(raw)
          sibling = root_path.join("delete_all_test.txt")
          sibling.write(raw)

          assert_same directory, directory.delete_all
          refute_predicate directory.join("a.txt"), :exist?
          refute_predicate directory.join("sub/b.txt"), :exist?
          assert_predicate sibling, :exist?
        ensure
          sibling&.delete
        end

        it "deletes a file" do
          path = root_path.join("delete_all_file.txt")
          path.write(raw)

          path.delete_all

          refute_predicate path, :exist?
        end

        it "does nothing when there is nothing to delete" do
          assert_same missing_path, missing_path.delete_all
        end
      end

      describe "#exist?" do
        it "existing file" do
          assert_predicate existing_path, :exist?
        end

        it "missing file" do
          refute_predicate missing_path, :exist?
        end
      end

      describe "#mkpath and #mkdir" do
        it "return the path, without creating anything, since S3 has no directories" do
          %i[mkpath mkdir].each do |operation|
            assert_same existing_path, existing_path.public_send(operation)
            assert_same missing_path, missing_path.public_send(operation)
          end
          refute_predicate missing_path, :exist?
        end
      end

      describe "#reader" do
        it "reads" do
          assert_equal raw, existing_path.read
        end

        it "reads lines like an IO, as the object is read" do
          lines = existing_path.reader { |io| [io.gets, io.gets(chomp: true)] }

          assert_equal raw.lines.first(2).map.with_index { |line, i| i.zero? ? line : line.chomp }, lines
        end

        it "raises NotFound for a file that does not exist" do
          error = assert_raises(IOStreams::Errors::NotFound) { missing_path.read }

          assert_instance_of Aws::S3::Errors::NoSuchKey, error
          assert_equal missing_path.display_name, error.display_name
          assert_includes error.message, missing_path.display_name
        end

        it "requests the object before the block is called, so that a missing file raises before the block runs" do
          called = false

          assert_raises(IOStreams::Errors::NotFound) { missing_path.reader { |_io| called = true } }
          refute called
        end

        it "does not change the target of a copy or move when the source is missing" do
          IOStreams.temp_file("iostreams_s3_target", ".txt") do |target|
            target.write("existing")

            assert_raises(IOStreams::Errors::NotFound) { target.copy_from(missing_path) }
            assert_raises(IOStreams::Errors::NotFound) { target.copy_from(missing_path, convert: false) }
            assert_raises(IOStreams::Errors::NotFound) { missing_path.copy_to(target) }
            assert_raises(IOStreams::Errors::NotFound) { missing_path.move_to(target) }
            assert_equal "existing", target.read
          end
        end
      end

      describe "reading a range" do
        def range_path(data)
          path = root_path.join("range_test.bin")
          path.write(data)
          path
        end

        let(:missing_range_path) { root_path.join("range_missing.bin") }

        include RangeCases

        describe "in memory" do
          before { skip "Checks the requests that the in-memory S3 records" if ENV["S3_BUCKET_NAME"] }

          # Returns [Array<Hash>] the parameters of each get_object request of the path.
          def get_requests(path)
            path.client.api_requests.filter_map { |request| request[:params] if request[:operation_name] == :get_object }
          end

          it "requests only the bytes of the range" do
            path = range_path("0123456789")
            path.client.api_requests.clear

            assert_equal "345", path.read(range: 3..5)
            assert_equal(["bytes=3-5"], get_requests(path).map { |params| params[:range] })
          end

          it "requests a large range in ranges of 8 MiB, each of the same object" do
            data = Random.new(42).bytes(IOStreams::Paths::S3::RangeReader::RANGE_SIZE + 100)
            path = range_path(data)
            path.client.api_requests.clear

            # Compares digests, so that data that differs is not displayed.
            assert_equal Digest::SHA256.hexdigest(data.byteslice(50..)), Digest::SHA256.hexdigest(path.read(range: 50..))
            requests = get_requests(path)

            assert_equal(["bytes=50-8388657", "bytes=8388658-8388707"], requests.map { |params| params[:range] })
            assert_nil requests.first[:if_match]
            assert_equal %("#{Digest::MD5.hexdigest(data)}"), requests.last[:if_match]
          end

          it "raises rather than mix two objects, when the object is replaced while a range is read" do
            path = range_path(Random.new(42).bytes(IOStreams::Paths::S3::RangeReader::RANGE_SIZE + 100))

            assert_raises(Aws::S3::Errors::PreconditionFailed) do
              path.reader(range: 0..) do |io|
                io.read(10)
                IOStreams.path(path.to_s).write("replaced")
                io.read
              end
            end
          end

          it "requests the size of the object for a range of no bytes, so that a missing object raises" do
            path = range_path("0123456789")
            path.client.api_requests.clear

            assert_equal "", path.read(range: 4...4)
            assert_equal(["bytes=0-0"], get_requests(path).map { |params| params[:range] })
          end

          it "requests the header, then only the frames that cover a range of the plaintext of an .encrypted object" do
            data = Random.new(42).bytes(10_000)
            path = root_path.join("range_test.bin.encrypted").option(:encrypted, frame_length: 1_000)
            path.write(data)
            header = IOStreams::Encrypted::Header.read(StringIO.new(IOStreams.path(path.to_s).raw.read)).length
            path.client.api_requests.clear

            assert_equal data.byteslice(2_500, 1_000), path.read(range: 2_500...3_500)
            # Frames 3 and 4, of 1,032 bytes each, the final frame of up to 1,040.
            assert_equal(["bytes=0-4095", "bytes=#{header + 2_064}-#{header + 4_135}"],
                         get_requests(path).map { |params| params[:range] })

            path.client.api_requests.clear

            assert_equal data.byteslice(9_990..), path.read(range: 9_990..)
            assert_equal(["bytes=0-4095", "bytes=#{header + 9_288}-#{header + 10_327}"],
                         get_requests(path).map { |params| params[:range] })
          end

          it "makes no request for a range through a stream" do
            path = root_path.join("range_test.csv.gz")
            path.client.api_requests.clear

            assert_raises(ArgumentError) { path.read(range: 0..3) }
            assert_empty path.client.api_requests
          end
        end

        it "reads a range of the stored bytes of a compressed object with #raw" do
          path = root_path.join("range_test.csv.gz")
          path.write("name\njack\n")
          stored = IOStreams.path(path.to_s).raw.read

          assert_equal stored.byteslice(2, 6), IOStreams.path(path.to_s).raw.read(range: 2...8)
        end

        it "raises ArgumentError for the range or part_number option, which already chooses the bytes, before any request" do
          error = assert_raises(ArgumentError) { IOStreams::Paths::S3.new(missing_range_path.to_s, range: "bytes=0-3").read(range: 0..1) }
          assert_includes error.message, "cannot be read with the S3 option :range, which already chooses the bytes to read"

          assert_raises(ArgumentError) { IOStreams::Paths::S3.new(missing_range_path.to_s, part_number: 1).read(range: 0..1) }
        end
      end

      describe "#mtime" do
        it "existing file" do
          assert_kind_of Time, existing_path.mtime
        end

        it "missing file" do
          assert_raises(IOStreams::Errors::NotFound) { missing_path.mtime }
        end
      end

      describe "#size" do
        it "existing file" do
          assert_equal raw.size, existing_path.size
        end

        it "missing file" do
          error = assert_raises(IOStreams::Errors::NotFound) { missing_path.size }

          assert_equal missing_path.display_name, error.display_name
        end
      end

      describe "file and directory predicates" do
        let(:dir) { root_path.join("predicates_test") }
        let(:keys) { %w[a/data.txt a/empty.txt folder/] }

        before do
          dir.join("a/data.txt").write(raw)
          dir.join("a/empty.txt").write("")
          # An empty folder, as created by the S3 console.
          dir.client.put_object(bucket: dir.bucket_name, key: "#{dir.path}/folder/", body: "")
        end

        after do
          keys.each { |key| dir.client.delete_object(bucket: dir.bucket_name, key: "#{dir.path}/#{key}") }
        end

        it "#file? is true for an object" do
          assert_predicate dir.join("a/data.txt"), :file?
          refute_predicate dir.join("a"), :file?
          refute_predicate dir.join("folder"), :file?
          refute_predicate dir.join("a/missing.txt"), :file?
        end

        it "#directory? is true for a path within a key, or a folder object" do
          assert_predicate dir, :directory?
          assert_predicate dir.join("a"), :directory?
          assert_predicate dir.join("folder"), :directory?
          assert_predicate IOStreams::Paths::S3.new("s3://#{dir.bucket_name}"), :directory?
          refute_predicate dir.join("a/data.txt"), :directory?
          refute_predicate dir.join("missing"), :directory?
        end

        it "#exist? is true for an object or a directory, like a local path" do
          assert_predicate dir.join("a/data.txt"), :exist?
          assert_predicate dir.join("a"), :exist?
          assert_predicate dir.join("folder"), :exist?
          assert_predicate IOStreams::Paths::S3.new("s3://#{dir.bucket_name}"), :exist?
          refute_predicate dir.join("a/missing.txt"), :exist?
          refute_predicate dir.join("missing"), :exist?
        end

        it "#size and #mtime raise NotFound for the bucket, which is not an object" do
          bucket = IOStreams::Paths::S3.new("s3://#{dir.bucket_name}")

          %i[size mtime].each do |operation|
            error = assert_raises(IOStreams::Errors::NotFound, operation.to_s) { bucket.public_send(operation) }

            assert_instance_of Errno::EISDIR, error
            assert_includes error.message, "s3://#{dir.bucket_name}/ is the bucket, which is not an object"
          end
          assert_nil bucket.size?
        end

        it "#empty? is true for an empty object or folder" do
          assert_predicate dir.join("a/empty.txt"), :empty?
          assert_predicate dir.join("folder"), :empty?
          refute_predicate dir.join("a/data.txt"), :empty?
          refute_predicate dir.join("a"), :empty?
          refute_predicate dir.join("missing"), :empty?
        end

        it "#size? returns the size of an object with data" do
          assert_equal raw.size, dir.join("a/data.txt").size?
          assert_nil dir.join("a/empty.txt").size?
          assert_nil dir.join("a/missing.txt").size?
        end
      end

      describe "#writer" do
        it "writes" do
          assert_equal(raw.size, write_path.writer { |io| io.write(raw) })
          assert_predicate write_path, :exist?
          assert_equal raw, write_path.read
        end
      end

      describe "temp files" do
        let(:pgp_path) { root_path.join("temp_files_test.csv.pgp") }

        after do
          pgp_path.delete
        end

        it "reads and writes a PGP file without a temp file" do
          result  = nil
          written = temp_files_created { pgp_path.option(:pgp, recipient: "receiver@example.org").write(raw) }
          read    = temp_files_created { result = pgp_path.option(:pgp, passphrase: "receiver_passphrase").read }

          assert_empty written
          assert_empty read
          assert_equal raw, result
        end

        it "uploads through a temp file when an option describes the whole object" do
          md5    = Digest::MD5.base64digest(raw)
          path   = IOStreams::Paths::S3.new(write_path.to_s, content_md5: md5)
          writes = temp_files_created { path.write(raw) }

          assert_equal %w[iostreams_s3], writes
          assert_equal raw, path.read
        end

        it "uploads the temp file when the block leaves early" do
          path = IOStreams::Paths::S3.new(write_path.to_s, content_md5: Digest::MD5.base64digest(raw))
          path.writer do |io|
            io.write(raw)
            break
          end

          assert_equal raw, path.read
        end

        it "uploads nothing when the thread writing the temp file is killed" do
          path    = IOStreams::Paths::S3.new(write_path.to_s, content_md5: Digest::MD5.base64digest(raw))
          started = Queue.new
          thread  = Thread.new do
            path.writer do |io|
              io.write(raw)
              started << true
              sleep
            end
          end
          started.pop
          thread.kill.join

          refute_predicate path, :exist?
        end

        it "downloads into a temp file when the range option chooses the bytes to read" do
          existing_path
          path   = IOStreams::Paths::S3.new(existing_path.to_s, range: "bytes=0-3")
          result = nil
          read   = temp_files_created { result = path.read }

          assert_equal %w[iostreams_s3], read
          assert_equal raw[0, 4], result
        end

        it "logs each temp file at debug level, with what it holds" do
          existing_path
          path     = IOStreams::Paths::S3.new(existing_path.to_s, range: "bytes=0-3")
          output   = StringIO.new
          original = IOStreams.logger
          IOStreams.logger = Logger.new(output, level: :debug)
          path.read

          assert_match(/Created temp file \S+ for the download of #{Regexp.escape(existing_path.display_name)}$/, output.string)
          assert_match(/Deleting temp file \S+, which held 4 bytes$/, output.string)
        ensure
          IOStreams.logger = original
        end
      end

      describe "#each_line" do
        it "reads line by line" do
          lines = []
          existing_path.each(:line) { |line| lines << line }

          assert_equal raw.lines.collect(&:chomp), lines
        end
      end

      describe "#each_child" do
        let(:abd_file_names) { %w[abd/test1.txt abd/test5.file abd/extra/file.csv] }
        let(:files_for_test) { abd_file_names + %w[xyz/test2.csv xyz/another.csv] }

        let :each_root do
          root_path.join("each_child_test")
        end

        let :multiple_paths do
          files_for_test.collect { |file_name| each_root.join(file_name) }
        end

        let :write_raw_data do
          multiple_paths.each { |path| path.write(raw) unless path.exist? }
        end

        it "existing file returns just the file itself" do
          # Glorified exists call
          existing_path

          assert_equal root_path.join("test.txt").to_s, root_path.children("test.txt").first.to_s
        end

        it "missing file does nothing" do
          # Glorified exists call
          assert_equal [], missing_path.children("readme").collect(&:to_s)
        end

        it "returns all the children" do
          write_raw_data

          assert_equal multiple_paths.collect(&:to_s).sort, each_root.children("**/*").collect(&:to_s).sort
        end

        it "returns all the children under a sub-dir" do
          write_raw_data
          expected = %w[abd/test1.txt abd/test5.file].collect { |file_name| each_root.join(file_name) }

          assert_equal expected.collect(&:to_s).sort, each_root.children("abd/*").collect(&:to_s).sort
        end

        it "returns the directories within the keys" do
          write_raw_data

          assert_equal %w[abd xyz].collect { |name| each_root.join(name).to_s },
                       each_root.children(directories: true).collect(&:to_s).sort
          assert_equal (%w[abd abd/extra xyz] + files_for_test).collect { |name| each_root.join(name).to_s }.sort,
                       each_root.children("**/*", directories: true).collect(&:to_s).sort
        end

        it "returns an empty folder as a directory" do
          folder = each_root.join("empty_folder")
          folder.client.put_object(bucket: folder.bucket_name, key: "#{folder.path}/", body: "")

          assert_includes each_root.children(directories: true).collect(&:to_s), folder.to_s
          refute_includes each_root.children("**/*").collect(&:to_s), "#{folder}/"
        ensure
          folder.client.delete_object(bucket: folder.bucket_name, key: "#{folder.path}/")
        end

        it "yields the attributes of an exact name" do
          write_raw_data
          children = each_root.each_child("abd/test1.txt").to_a

          assert_equal([each_root.join("abd/test1.txt").to_s], children.collect { |child, _| child.to_s })
          assert_equal raw.bytesize, children.first.last[:size]
        end

        it "returns an exact directory name only when requested" do
          write_raw_data

          assert_empty each_root.children("abd")
          assert_equal [each_root.join("abd").to_s], each_root.children("abd", directories: true).collect(&:to_s)
        end

        it "matches a pattern, or an exact name, ignoring case by default, like a local path" do
          write_raw_data
          directory = each_root.join("abd")

          assert_equal [directory.join("test1.txt").to_s], directory.children("TEST1.*").collect(&:to_s)
          assert_equal [directory.join("test1.txt").to_s], directory.children("TEST1.TXT").collect(&:to_s)
          assert_equal [each_root.join("abd").to_s], each_root.children("ABD", directories: true).collect(&:to_s)
        end

        it "matches a pattern, or an exact name, with case_sensitive: true" do
          write_raw_data
          directory = each_root.join("abd")

          assert_empty directory.children("TEST1.*", case_sensitive: true)
          assert_empty directory.children("TEST1.TXT", case_sensitive: true)
          assert_equal [directory.join("test1.txt").to_s], directory.children("test1.txt", case_sensitive: true).collect(&:to_s)
        end

        it "returns hidden children only when requested" do
          hidden = each_root.join("abd/.hidden.txt")
          hidden.write(raw)

          refute_includes each_root.children("abd/*").collect(&:to_s), hidden.to_s
          assert_includes each_root.children("abd/*", hidden: true).collect(&:to_s), hidden.to_s
        ensure
          hidden&.delete
        end

        it "missing path" do
          count = 0
          missing_path.each_child { |_| count += 1 }

          assert_equal 0, count
        end

        # Test is here since all the test artifacts have been created already in S3.
        describe "IOStreams.each_child" do
          it "returns all the children" do
            write_raw_data
            children = []
            IOStreams.each_child(each_root.join("**/*").to_s) { |child| children << child }

            assert_equal multiple_paths.collect(&:to_s).sort, children.collect(&:to_s).sort
          end
        end
      end

      describe "#move_to" do
        it "moves existing file" do
          source = root_path.join("move_test_source.txt")
          begin
            source.write("Hello World")
            target   = source.directory.join("move_test_target.txt")
            response = source.move_to(target)

            assert_equal target, response
            assert_predicate target, :exist?
            refute_predicate source, :exist?
            assert_equal "Hello World", response.read
            assert_equal target.to_s, response.to_s
          ensure
            source&.delete
            target&.delete
          end
        end

        it "deletes the copy, and raises, when it may not delete the file" do
          source = root_path.join("move_test_source.txt")
          target = source.directory.join("move_test_target.txt")
          source.write("Hello World")
          denied = IOStreams::Errors::PermissionDenied.tag(RuntimeError.new("Access Denied"), source.display_name)
          source.define_singleton_method(:delete) { raise denied }

          assert_raises(IOStreams::Errors::PermissionDenied) { source.move_to(target) }
          refute_predicate target, :exist?
          assert_equal "Hello World", source.read
        ensure
          source&.singleton_class&.remove_method(:delete)
          source&.delete
          target&.delete
        end

        it "keeps the copy, and raises, when deleting the file deleted it and still raised" do
          source = root_path.join("move_test_source.txt")
          target = source.directory.join("move_test_target.txt")
          source.write("Hello World")
          # As when the connection drops once the store deleted the file, before it replied.
          lost = IOStreams::Errors::Unavailable.tag(IOError.new("connection closed"), source.display_name)
          source.define_singleton_method(:delete) do
            super()
            raise lost
          end

          assert_raises(IOStreams::Errors::Unavailable) { source.move_to(target) }
          assert_equal "Hello World", target.read
          refute_predicate source, :exist?
        ensure
          source&.singleton_class&.remove_method(:delete)
          source&.delete
          target&.delete
        end

        it "deletes the copy of a local file, and raises, when it may not delete the file" do
          target = root_path.join("move_test_target.txt")
          IOStreams.temp_file("iostreams_move_test", ".txt") do |source|
            source.write("Hello World")
            denied = IOStreams::Errors::PermissionDenied.tag(Errno::EACCES.new, source.display_name)
            source.define_singleton_method(:delete) { raise denied }

            assert_raises(IOStreams::Errors::PermissionDenied) { source.move_to(target) }
            refute_predicate target, :exist?
            assert_equal "Hello World", source.read
          ensure
            source.singleton_class.remove_method(:delete)
          end
        ensure
          target&.delete
        end

        it "raises ArgumentError for a target that is the same object, and keeps it" do
          source = root_path.join("move_test_source.txt")
          source.write("Hello World")

          # With options that S3 accepts for a copy of an object onto itself, such as another storage class.
          [source, source.to_s, IOStreams.path(source.to_s, storage_class: "STANDARD_IA")].each do |target|
            error = assert_raises(ArgumentError) { source.move_to(target) }

            assert_includes error.message, "Cannot move #{source.display_name} onto itself"
          end
          assert_equal "Hello World", source.read
        ensure
          source&.delete
        end

        it "moves to a local file" do
          source = root_path.join("move_test_source.txt")
          Dir.mktmpdir do |dir|
            source.write("Hello World")
            target = IOStreams.path(dir, "move_test_target.txt")

            assert_equal target, source.move_to(target)
            assert_equal "Hello World", target.read
            refute_predicate source, :exist?
          end
        ensure
          source&.delete
        end

        it "missing source file" do
          source = root_path.join("move_test_source.txt")

          refute_predicate source, :exist?
          begin
            target = source.directory.join("move_test_target.txt")
            error  = assert_raises Aws::S3::Errors::NoSuchKey do
              source.move_to(target)
            end
            assert_kind_of IOStreams::Errors::NotFound, error
            assert_equal source.display_name, error.display_name
            refute_predicate target, :exist?
          ensure
            source&.delete
            target&.delete
          end
        end

        it "missing target directories" do
          source = root_path.join("move_test_source.txt")
          begin
            source.write("Hello World")
            target   = source.directory.join("a/b/c/move_test_target.txt")
            response = source.move_to(target)

            assert_equal target, response
            assert_predicate target, :exist?
            refute_predicate source, :exist?
            assert_equal "Hello World", response.read
            assert_equal target.to_s, response.to_s
          ensure
            source&.delete
            target&.delete
          end
        end
      end

      describe "direct copies" do
        let(:source) { root_path.join("copy test a+b %41 ?.txt") }
        let(:target) { root_path.join("copy test target a+b %41 ?.txt") }

        before { source.write("Hello World") }

        after do
          source.delete
          target.delete
        end

        it "copies a key that needs url-encoding with copy_from" do
          assert_equal 11, target.copy_from(source, convert: false)

          assert_equal "Hello World", target.read
        end

        it "raises for options that a direct copy cannot use" do
          error = assert_raises(ArgumentError) { target.copy_from(source, convert: false, delimiter: "|") }
          assert_equal ":delimiter cannot be used with `convert: false`, which copies the data as-is", error.message
          assert_raises(ArgumentError) { source.copy_to(target, convert: false, mode: :hash) }
          refute_predicate target, :exist?
        end

        it "copies a key that needs url-encoding with copy_to" do
          assert_equal 11, source.copy_to(target, convert: false)

          assert_equal "Hello World", target.read
        end

        it "raises NotFound for a source that does not exist, with its display name" do
          missing = root_path.join("copy test missing.txt")

          [-> { target.copy_from(missing, convert: false) }, -> { missing.copy_to(target, convert: false) }].each do |copy|
            error = assert_raises(IOStreams::Errors::NotFound, &copy)

            assert_equal missing.display_name, error.display_name
          end
          refute_predicate target, :exist?
        end
      end

      describe "#partial_files_visible?" do
        it "is false, since an object is only visible once its upload completes" do
          path = write_path
          path.writer do |io|
            io.write(raw)

            refute_predicate path, :exist?
          end

          refute_predicate path, :partial_files_visible?
          assert_predicate path, :exist?
        end
      end
    end

    # Unit tests that use a stubbed S3 client, so they run in every environment.
    describe "IOStreams::Paths::S3 without a connection" do
      let :client do
        IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
        client = Aws::S3::Client.new(stub_responses: true, region: "us-east-1", credentials: Aws::Credentials.new("id", "secret"))
        client.stub_responses(
          :list_objects_v2,
          {
            name:     "bucket",
            contents: [{key: "inbox/a+b.csv?acl=public-read"}, {key: "inbox/c%41 d.csv"}]
          }
        )
        client
      end

      describe "#initialize" do
        it "keeps a plus sign in the key" do
          path = IOStreams::Paths::S3.new("s3://bucket/reports/a+b.csv", client: client)

          assert_equal "reports/a+b.csv", path.path
        end

        it "keeps characters that are not ASCII in the key, so that it can be created again from its url" do
          path = IOStreams::Paths::S3.new("s3://bucket/données/café.csv", client: client)

          assert_equal "données/café.csv", path.path
          assert_equal path, IOStreams::Paths::S3.new(path.to_s, client: client)
        end

        it "percent-encodes each %, ? and # in the key in its url, so that it can be created again from its url" do
          directory = IOStreams::Paths::S3.new("s3://bucket/in", client: client)
          {"a#b.csv" => "a%23b.csv", "q?.csv" => "q%3F.csv", "100%.csv" => "100%25.csv"}.each_pair do |name, encoded|
            path = directory.join(name)

            assert_equal "s3://bucket/in/#{encoded}", path.to_s
            assert_equal "in/#{name}", IOStreams::Paths::S3.new(path.to_s, client: client).path
          end
        end

        it "raises ArgumentError for a part of the url that S3 does not use, rather than ignore it" do
          {
            "s3://bucket/a#b.csv"           => %(Invalid S3 url "s3://bucket/a": percent-encode a '#' in a key as '%23'),
            "s3://bucket:9000/a.csv"        => %(Invalid S3 url "s3://bucket:9000/a.csv": it cannot have a port. Supply the endpoint),
            "s3://AKIA:SECRET@bucket/a.csv" => %(Invalid S3 url "s3://bucket/a.csv": it cannot have a user name or password),
            "s3:///a.csv"                   => %(Invalid S3 url "s3:///a.csv": it must name a bucket, such as 's3://bucket/a.csv')
          }.each_pair do |url, message|
            error = assert_raises(ArgumentError, url) { IOStreams::Paths::S3.new(url, client: client) }

            assert_includes error.message, message, url
            refute_includes error.message, "SECRET"
          end
        end

        it "raises ArgumentError for a region or credentials supplied with a client, which already has them" do
          %i[region access_key_id secret_access_key].each do |name|
            error = assert_raises(ArgumentError, name.to_s) { IOStreams::Paths::S3.new("s3://bucket/a.csv", client: client, name => "x") }

            assert_includes error.message, "Supply #{name}: to Aws::S3::Client.new, or supply client: as a Hash of its options"
          end
          path = IOStreams::Paths::S3.new("s3://bucket/a.csv", client: {region: "eu-west-1", stub_responses: true}, region: "us-east-1")

          assert_equal "us-east-1", path.client.config.region
        end

        it "raises for a key that is not valid UTF-8, which S3 cannot hold" do
          latin1  = "caf\xE9.csv".dup.force_encoding(Encoding::UTF_8)
          creates = [
            -> { IOStreams::Paths::S3.new("s3://bucket/in/caf%E9.csv", client: client) },
            -> { IOStreams::Paths::S3.new("s3://bucket/in/#{latin1}", client: client) }
          ]
          # JRuby's `File.join`, used by `#join`, replaces each byte that is not valid UTF-8 with U+FFFD.
          creates << -> { IOStreams::Paths::S3.new("s3://bucket/in", client: client).join(latin1) } unless defined?(JRuby)
          creates.each do |create|
            error = assert_raises(ArgumentError) { create.call }

            assert_equal "S3 keys must be valid UTF-8: s3://bucket/in/caf\\xE9.csv", error.message
          end
        end
      end

      describe "options" do
        # Returns the parameters of each request the client received.
        #
        # A multipart upload sends its parts from several threads at once, which run in parallel on JRuby,
        # so each request is recorded under a lock.
        def capture_requests(client)
          requests = Hash.new { |hash, key| hash[key] = [] }
          lock     = Mutex.new
          client.handlers.add(Class.new(Seahorse::Client::Handler) do
            define_method(:call) do |context|
              lock.synchronize { requests[context.operation_name] << context.params }
              @handler.call(context)
            end
          end, step: :initialize)
          requests
        end

        it "reads a path with a writer option, such as acl" do
          client.stub_responses(:get_object, {body: "data"})
          path = IOStreams::Paths::S3.new("s3://bucket/a.txt?acl=public-read", client: client)
          requests = capture_requests(client)

          assert_equal "data", path.read
          refute requests[:get_object].first.key?(:acl)
        end

        it "writes with a writer option" do
          path = IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, acl: "bucket-owner-full-control")
          requests = capture_requests(client)
          path.write("data")

          assert_equal "bucket-owner-full-control", requests[:put_object].first[:acl]
        end

        describe "a file larger than MULTIPART_UPLOAD_SIZE" do
          # Holds the temp file for the whole test, since garbage collecting it deletes the file, which JRuby can do
          # while the parts of a multipart upload are still being read from it.
          let :temp_file do
            file = Tempfile.new("iostreams_s3_test")
            file.write("x" * (IOStreams::Paths::S3::MULTIPART_UPLOAD_SIZE + 1))
            file.close
            file
          end

          let :file_name do
            temp_file.path
          end

          after do
            temp_file.delete
          end

          it "uploads it with its options, without the upload method that the AWS SDK deprecated" do
            path     = IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, acl: "bucket-owner-full-control")
            requests = capture_requests(client)

            # The deprecated `Aws::S3::Object#upload_file` is reached through `Aws::S3::Resource`.
            _out, err = Aws::S3::Resource.stub(:new, ->(*) { flunk "Uses the deprecated upload" }) do
              capture_io { path.write_file(file_name) }
            end

            refute_match(/DEPRECATION/, err)
            assert_equal(["bucket-owner-full-control"], requests[:put_object].map { |params| params[:acl] })
          end

          it "uploads it in parts once it reaches the SDK's multipart threshold, with the options of each request" do
            client.stub_responses(:create_multipart_upload, {upload_id: "1"})
            requests = capture_requests(client)

            IOStreams::Paths::S3::Sdk.upload_file(
              client, file_name,
              bucket: "bucket", key: "a.txt", acl: "bucket-owner-full-control", request_payer: "requester",
              multipart_threshold: IOStreams::Paths::S3::MULTIPART_UPLOAD_SIZE
            )

            assert_equal(["bucket-owner-full-control"], requests[:create_multipart_upload].map { |params| params[:acl] })
            assert_equal([1, 2], requests[:upload_part].map { |params| params[:part_number] }.sort)
            assert_equal(%w[requester requester], requests[:upload_part].map { |params| params[:request_payer] })
            assert_equal 1, requests[:complete_multipart_upload].size
            assert_empty requests[:put_object]
          end

          it "uploads it with an AWS SDK that does not have the TransferManager" do
            path     = IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, acl: "bucket-owner-full-control")
            requests = capture_requests(client)

            IOStreams::Paths::S3::Sdk.stub(:transfer_manager?, false) do
              capture_io { path.write_file(file_name) }
            end

            assert_equal(["bucket-owner-full-control"], requests[:put_object].map { |params| params[:acl] })
          end
        end

        it "supplies an option to every request that accepts it" do
          client.stub_responses(:head_object, {content_length: 4})
          client.stub_responses(:get_object, {body: "data"})
          path = IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, request_payer: "requester")
          requests = capture_requests(client)
          path.size
          path.exist?
          path.read
          path.write("data")
          path.delete
          path.directory.each_child { |child| child }

          %i[head_object get_object put_object delete_object list_objects_v2].each do |operation|
            assert_equal ["requester"], requests[operation].map { |params| params[:request_payer] }.uniq, operation
          end
        end

        it "copies directly with the client and options of the target, and what S3 needs to read the source" do
          IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
          credentials   = Aws::Credentials.new("id", "secret")
          source_client = Aws::S3::Client.new(stub_responses: {head_object: {content_length: 4}}, region: "us-east-1", credentials: credentials)
          target_client = Aws::S3::Client.new(stub_responses: true, region: "us-east-1", credentials: credentials)
          key           = "k" * 32
          key_md5       = [Digest::MD5.digest(key)].pack("m0")
          source        = IOStreams::Paths::S3.new("s3://bucket-a/x.csv", client: source_client, storage_class: "GLACIER",
                                                                          request_payer: "requester", sse_customer_algorithm: "AES256",
                                                                          sse_customer_key: key, sse_customer_key_md5: key_md5)
          target        = IOStreams::Paths::S3.new("s3://bucket-b/y.csv", client: target_client, storage_class: "STANDARD_IA",
                                                                          acl: "bucket-owner-full-control")
          source_requests = capture_requests(source_client)
          target_requests = capture_requests(target_client)

          source.copy_to(target, convert: false)
          target.copy_from(source, convert: false)
          source.move_to(target)

          # The AWS SDK encodes the customer key in base64 before the request is sent.
          expected = {
            bucket: "bucket-b", key: "y.csv", copy_source: "bucket-a/x.csv", storage_class: "STANDARD_IA",
            acl: "bucket-owner-full-control", request_payer: "requester", copy_source_sse_customer_algorithm: "AES256",
            copy_source_sse_customer_key: [key].pack("m0"), copy_source_sse_customer_key_md5: key_md5
          }

          assert_empty source_requests[:copy_object]
          assert_equal([expected] * 3, target_requests[:copy_object].map { |params| params.slice(*expected.keys) })
          assert(target_requests[:copy_object].none? { |params| params.key?(:sse_customer_key) })
        end

        it "copies directly the version of the source that its version_id names" do
          IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
          client   = Aws::S3::Client.new(stub_responses: {head_object: {content_length: 4}}, region: "us-east-1",
                                         credentials: Aws::Credentials.new("id", "secret"))
          source   = IOStreams::Paths::S3.new("s3://bucket-a/x.csv", client: client, version_id: "3/L4kqtJlcpXro=")
          requests = capture_requests(client)

          source.copy_to(IOStreams::Paths::S3.new("s3://bucket-b/y.csv", client: client), convert: false)

          assert_equal(["3/L4kqtJlcpXro="], requests[:head_object].map { |params| params[:version_id] })
          assert_equal(["bucket-a/x.csv?versionId=3%2FL4kqtJlcpXro%3D"], requests[:copy_object].map { |params| params[:copy_source] })
        end

        it "raises for an option that no request accepts" do
          error = assert_raises(ArgumentError) { IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, acll: "public-read") }
          assert_equal "Unknown S3 option: :acll", error.message
          assert_raises(ArgumentError) { IOStreams.path("s3://bucket/a.txt?bogus=1&key=b") }
        end

        it "raises for a part of the query of the url that is not an option, such as the ? of a pattern, naming %3F" do
          error = assert_raises(ArgumentError) { IOStreams.path("s3://bucket/data/file?.csv") }

          assert_equal %(Invalid S3 url "s3://bucket/data/file": its query holds the options of its requests, but ".csv" ) +
                       %(is not one of the S3 options. Percent-encode a '?' in a key as '%3F'), error.message
          error = assert_raises(ArgumentError) { IOStreams.path("s3://bucket/a.txt?acl=private&bogus=1&key=b") }
          assert_equal %(Invalid S3 url "s3://bucket/a.txt": its query holds the options of its requests, but "bogus", ) +
                       %("key" are not S3 options), error.message
        end

        it "names %3F only for a part of the query without a value, which is more likely part of a key than an option" do
          error = assert_raises(ArgumentError) { IOStreams.path("s3://bucket/a.txt?bucket=other") }

          assert_equal %(Invalid S3 url "s3://bucket/a.txt": its query holds the options of its requests, but "bucket" ) +
                       "is not one of the S3 options", error.message
        end

        it "sets no options for an empty query" do
          path = IOStreams.path("s3://bucket/a.csv?")

          assert_equal "a.csv", path.path
          assert_empty path.options
        end

        it "raises for a request parameter that the path sets" do
          assert_raises(ArgumentError) { IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, bucket: "other") }
          assert_raises(ArgumentError) { IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, delimiter: "/") }
          assert_raises(ArgumentError) { IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, encoding_type: "url") }
          assert_raises(ArgumentError) { IOStreams::Paths::S3.new("s3://bucket/a.txt", client: client, start_after: "b") }
        end
      end

      describe "comparison" do
        it "is equal to the same key in the same bucket, whatever its options or client" do
          path  = IOStreams.path("s3://bucket/data/a b.csv")
          other = [
            IOStreams.path("s3://bucket/data/a%20b.csv"), IOStreams.path("S3://bucket/data/a b.csv"),
            IOStreams.path("s3://bucket/data/a b.csv?acl=bucket-owner-full-control&version_id=1"),
            IOStreams::Paths::S3.new("s3://bucket/data/a b.csv", client: client, request_payer: "requester")
          ]

          other.each { |other_path| assert_equal_paths path, other_path, other_path.inspect }
        end

        it "compares the bucket and the key as they are, since S3 compares every character" do
          path = IOStreams.path("s3://bucket/data/a.csv")
          urls = %w[
            s3://Bucket/data/a.csv s3://other/data/a.csv s3://bucket/data/A.csv s3://bucket/data/./a.csv
            s3://bucket//data/a.csv s3://bucket/data/a.csv/ s3://bucket/data%2Fa.csv%2F
          ]

          urls.each { |url| refute_equal_paths path, IOStreams.path(url), url }
        end
      end

      describe "#absolute?" do
        it "is always true" do
          %w[s3://bucket s3://bucket/a.csv s3://bucket/a/b.csv].each do |url|
            path = IOStreams::Paths::S3.new(url, client: client)

            assert_predicate path, :absolute?, url
            refute_predicate path, :relative?, url
          end
        end
      end

      describe "#directory" do
        it "returns the directory of the key" do
          path = IOStreams::Paths::S3.new("s3://bucket/a/b/c.csv", client: client)

          assert_equal "s3://bucket/a/b", path.directory.to_s
        end

        it "returns the bucket for a key without a directory" do
          %w[s3://bucket/a.csv s3://bucket/a/ s3://bucket].each do |url|
            directory = IOStreams::Paths::S3.new(url, client: client).directory

            assert_equal "", directory.path, url
            assert_equal "s3://bucket/", directory.to_s, url
            assert_equal "b.csv", directory.join("b.csv").path, url
          end
        end
      end

      describe "#join" do
        it "shares the client with the joined path" do
          path   = IOStreams::Paths::S3.new("s3://bucket/data", client: {stub_responses: true}, region: "eu-west-1").freeze
          joined = path.join("a.csv")

          assert_same path.client, joined.client
        end

        it "shares a client created by the joined path" do
          path   = IOStreams::Paths::S3.new("s3://bucket/data", client: {stub_responses: true}, region: "eu-west-1")
          joined = path.join("a.csv")

          assert_same joined.client, path.client
        end

        it "gives each copy its own options, and freezes those of a frozen path, such as a root path" do
          metadata = {"a" => "1"}
          root     = IOStreams::Paths::S3.new("s3://bucket/data", client: client, acl: "private", metadata: metadata).freeze
          metadata["a"] = "changed"
          joined = root.join("a.csv")
          joined.options[:acl] = "public-read"
          joined.options[:metadata]["a"] = "2"

          assert_equal({acl: "private", metadata: {"a" => "1"}}, root.options)
          assert_equal({acl: "public-read", metadata: {"a" => "2"}}, joined.options)
          assert_raises(FrozenError) { root.options[:acl] = "public-read" }
          assert_raises(FrozenError) { root.options[:metadata]["a"] = "2" }
        end

        it "joins a name that only shares a prefix with the key" do
          path = IOStreams::Paths::S3.new("s3://bucket/reports", client: client)

          assert_equal "s3://bucket/reports/reports_2024.csv", path.join("reports_2024.csv").to_s
        end

        it "joins a name onto the bucket root" do
          path = IOStreams::Paths::S3.new("s3://bucket", client: client)

          assert_equal "reports/2024.csv", path.join("reports/2024.csv").path
        end

        it "joins a name that starts with / onto the bucket as a key within it, as onto a local directory" do
          bucket = IOStreams::Paths::S3.new("s3://bucket", client: client)

          %w[/a.csv //a.csv].each do |name|
            joined = bucket / name

            assert_equal "a.csv", joined.path, name
            assert_equal "s3://bucket/a.csv", joined.to_s, name
          end
          assert_equal "exports/a.csv", bucket.join("/exports", "a.csv").path
          assert_equal "data/a.csv", IOStreams::Paths::S3.new("s3://bucket/data", client: client).join("/a.csv").path
        end

        it "is created again from its url, for a key that starts with /" do
          path = IOStreams::Paths::S3.new("s3://bucket//exports/a.csv", client: client)

          assert_equal "/exports/a.csv", path.path
          assert_equal "s3://bucket//exports/a.csv", path.to_s
          assert_equal path.path, IOStreams::Paths::S3.new(path.to_s, client: client).path
        end
      end

      describe "#each_child" do
        it "does not parse object keys as part of a url" do
          path     = IOStreams::Paths::S3.new("s3://bucket/inbox", client: client)
          children = path.each_child("**/*").to_a.map(&:first)

          assert_equal ["inbox/a+b.csv?acl=public-read", "inbox/c%41 d.csv"], children.map(&:path)
          children.each do |child|
            assert_instance_of IOStreams::Paths::S3, child
            assert_equal "bucket", child.bucket_name
            assert_empty child.options
          end
        end

        it "uses the same client for the children" do
          path     = IOStreams::Paths::S3.new("s3://bucket/inbox", client: client)
          children = path.each_child("**/*").to_a.map(&:first)

          children.each { |child| assert_same client, child.client }
        end

        it "lists the children of a frozen path" do
          path = IOStreams::Paths::S3.new("s3://bucket/inbox", client: {stub_responses: true}, region: "eu-west-1").freeze
          path.client.stub_responses(:list_objects_v2, {name: "bucket", contents: [{key: "inbox/a.csv"}]})

          assert_equal ["s3://bucket/inbox/a.csv"], path.children("*.csv").map(&:to_s)
          assert_same path.client, path.client
        end

        it "uses the same client options for the children" do
          path = IOStreams::Paths::S3.new("s3://bucket/inbox", client: {stub_responses: true}, region: "eu-west-1")
          path.client.stub_responses(:list_objects_v2, {name: "bucket", contents: [{key: "inbox/a.csv"}]})
          children = path.each_child("**/*").to_a.map(&:first)

          assert_equal ["inbox/a.csv"], children.map(&:path)
          assert_equal "eu-west-1", children.first.client.config.region
        end

        describe "with objects in the bucket" do
          before do
            IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
            S3Stub.install
            ["reports/a.csv", "reports/2024/b.csv", "reports_x.csv", "reports_2024/c.csv", "reports.csv", "dir a+b/d.csv", "100%/e.csv"].
              each { |key| IOStreams.path("s3://bucket").join(key).write("data") }
          end

          after do
            S3Stub.uninstall
          end

          it "only returns children within the path" do
            children = IOStreams.path("s3://bucket/reports").children("*.csv", hidden: true).map(&:to_s)

            assert_equal ["s3://bucket/reports/a.csv"], children
          end

          it "matches a pattern within the path even when it starts with the name of the path" do
            IOStreams.path("s3://bucket/reports/reports/inner.csv").write("data")
            children = IOStreams.path("s3://bucket/reports").children("reports/*.csv").map(&:to_s)

            assert_equal ["s3://bucket/reports/reports/inner.csv"], children
          end

          it "treats a backslash as escaping the next character, like local paths" do
            children = IOStreams.path("s3://bucket/reports").children("\\a.csv").map(&:to_s)

            assert_equal ["s3://bucket/reports/a.csv"], children
          end

          it "only returns children within the path when the pattern is recursive" do
            children = IOStreams.path("s3://bucket/reports").children("**/*.csv").map(&:to_s)

            assert_equal ["s3://bucket/reports/2024/b.csv", "s3://bucket/reports/a.csv"], children.sort
          end

          it "lists a key that contains characters a url parser would decode" do
            children = IOStreams.path("s3://bucket").join("dir a+b").children("*.csv").map(&:path)

            assert_equal ["dir a+b/d.csv"], children
          end

          it "lists a key that contains a percent sign" do
            children = IOStreams.path("s3://bucket").join("100%").children("*.csv").map(&:path)

            assert_equal ["100%/e.csv"], children
          end

          it "lists the whole bucket" do
            assert_includes IOStreams.path("s3://bucket").children("*.csv").map(&:path), "reports_x.csv"
          end

          it "uses the same options for the children" do
            children = IOStreams.path("s3://bucket/reports", request_payer: "requester").children("*.csv")

            assert_equal [{request_payer: "requester"}], children.map(&:options)
          end

          it "is listed by IOStreams.each_child, which keeps the query of the url as options" do
            children = []
            IOStreams.each_child("s3://bucket/reports/*.csv?request_payer=requester") { |child, _attributes| children << child }

            assert_equal ["s3://bucket/reports/a.csv"], children.map(&:to_s)
            assert_equal [{request_payer: "requester"}], children.map(&:options)
          end

          it "names the object by its url, with its bucket, in the failure of a stream" do
            # A zip file without any entries.
            IOStreams.path("s3://bucket/reports/folders.zip").raw.write("PK\x05\x06#{"\0" * 18}")
            error = assert_raises(IOStreams::Errors::MissingEntry) { IOStreams.path("s3://bucket/reports/folders.zip").read }

            assert_equal "s3://bucket/reports/folders.zip", error.display_name
            assert_equal "The zip file s3://bucket/reports/folders.zip does not contain a file", error.message
          end

          it "raises the exception that the block raises for an exact name, and yields it once" do
            missing = IOStreams.path("s3://bucket/missing.csv")
            [false, true].each do |directories|
              calls = 0
              error = assert_raises(IOStreams::Errors::NotFound) do
                IOStreams.path("s3://bucket/reports").each_child("a.csv", directories: directories) do |_child|
                  calls += 1
                  missing.size
                end
              end

              assert_equal missing.display_name, error.display_name
              assert_equal 1, calls
            end
          end
        end
      end

      describe "a key whose name within the path could leave a directory that it is joined onto" do
        let(:path) { IOStreams.path("s3://bucket/p") }
        # Keys whose names within `p/` stay within a directory that they are joined onto, including a repeated `/` after
        # the first name, and a name that starts with `~`, which `#join` keeps as it is.
        let(:kept) { %w[p/ok.csv p/.hidden.csv p/..dots.csv p/sub/b.csv p/2024//d.csv p/sub//e.csv p/~/t.csv p/~u.csv] }
        # Keys with a `.` or `..` name, or that start with `/` within `p/`, which `Pathname#+` reads as an absolute name.
        let(:skipped) { %w[p/../x.csv p//z.csv p/a/../../w.csv p/./y.csv p/sub/./v.csv] }

        before do
          IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
          S3Stub.install
          # S3 holds `.`, `..` and repeated `/` in a key as they are, so whoever can write below `p/` chooses them.
          (kept + skipped).each { |key| put_key(key) }
        end

        after do
          S3Stub.uninstall
        end

        def put_key(key)
          IOStreams.path("s3://bucket").client.put_object(bucket: "bucket", key: key, body: "data")
        end

        # Returns [String] what IOStreams.logger logs at warn level while the block runs.
        def warnings
          output   = StringIO.new
          original = IOStreams.logger
          IOStreams.logger = Logger.new(output, level: :warn)
          yield
          output.string
        ensure
          IOStreams.logger = original
        end

        it "lists only the children whose names stay within the path, with hidden: true" do
          assert_equal kept.sort, path.children("**/*", hidden: true).map(&:path).sort
        end

        it "lists the children without hidden: true, skipping a key whose name within the path starts with /" do
          assert_equal %w[p/2024//d.csv p/ok.csv p/sub//e.csv p/sub/b.csv p/~/t.csv p/~u.csv],
                       path.children("**/*").map(&:path).sort
        end

        it "skips the same keys whatever the directory of the pattern" do
          assert_equal %w[p/sub//e.csv p/sub/b.csv], path.children("sub/**/*", hidden: true).map(&:path).sort
        end

        # `p/a` is a directory, as `p/a/` is a common prefix directly within `p/`, though the only key within it is not.
        it "lists the same directories directly within the path, whether it lists the keys within it or below it" do
          below = path.children("**/*", hidden: true, directories: true).map(&:path) - kept

          assert_equal %w[p/2024 p/a p/sub p/~], below.sort
          assert_equal %w[p/..dots.csv p/.hidden.csv p/2024 p/a p/ok.csv p/sub p/~ p/~u.csv],
                       path.children("*", hidden: true, directories: true).map(&:path).sort
        end

        it "names each child within the path, so a mirror of it stays within its directory" do
          Dir.mktmpdir do |dir|
            target = IOStreams.path(dir, "backup")
            path.each_child("**/*", hidden: true) { |child| target.join(child.relative_path_from(path)).copy_from(child) }

            files = Dir.glob("**/*", ::File::FNM_DOTMATCH, base: dir).select { |name| ::File.file?(::File.join(dir, name)) }

            assert_equal %w[..dots.csv .hidden.csv 2024/d.csv ok.csv sub/b.csv sub/e.csv ~/t.csv ~u.csv].map { |name| "backup/#{name}" },
                         files.sort
          end
        end

        it "logs each key that it skips" do
          output = warnings { path.children("**/*", hidden: true) }

          skipped.each do |key|
            assert_includes output, "Skipping the key #{key.inspect} since its name within \"p/\" has a '.' or '..' name"
          end
          kept.each { |key| refute_includes output, key.inspect }
        end

        it "does not log a key that the pattern does not match" do
          output = warnings { assert_empty path.children("**/*.txt", hidden: true) }

          assert_empty output
        end

        it "logs each common prefix that it skips, when it lists the keys directly within the path" do
          output = warnings { path.children("*", hidden: true, directories: true) }

          %w[p/../ p/./ p//].each { |prefix| assert_includes output, "Skipping the common prefix #{prefix.inspect}" }
          refute_includes output, "p/a/"
        end

        it "skips a key that starts with / within a path that ends with /" do
          assert_equal %w[p/2024//d.csv p/ok.csv p/sub//e.csv p/sub/b.csv p/~/t.csv p/~u.csv],
                       IOStreams.path("s3://bucket/p/").children("**/*").map(&:path).sort
        end

        it "skips a key that starts with / or holds .. in the bucket" do
          %w[/root.csv ../up.csv top.csv].each { |key| put_key(key) }
          children = IOStreams.path("s3://bucket").children("**/*", hidden: true).map(&:path)

          assert_includes children, "top.csv"
          refute_includes children, "/root.csv"
          refute_includes children, "../up.csv"
        end

        it "is #empty? when it holds only keys that #each_child skips, which #delete_all deletes" do
          directory = IOStreams.path("s3://bucket/q")
          put_key("q/")
          put_key("q/../x.csv")
          put_key("q//y.csv")

          assert_empty directory.children("**/*", hidden: true)
          assert_predicate directory, :empty?
          refute_predicate path, :empty?
          # Without a folder object, the keys still make it a directory, which is empty, while a missing one is not.
          put_key("r/../z.csv")

          assert_predicate IOStreams.path("s3://bucket/r"), :empty?
          refute_predicate IOStreams.path("s3://bucket/missing"), :empty?

          directory.delete_all

          assert_empty IOStreams.path("s3://bucket").client.list_objects_v2(bucket: "bucket", prefix: "q/").contents
        end

        it "is not #empty? once it has listed five pages of only keys that #each_child skips" do
          S3Stub.uninstall
          S3Stub.install(page_size: 2)
          directory = IOStreams.path("s3://bucket/q")
          10.times { |index| put_key("q/../#{index}.csv") }

          assert_predicate directory, :empty?

          put_key("q/../10.csv")

          refute_predicate directory, :empty?
          assert_empty directory.children("**/*", hidden: true)
        end
      end

      describe "listing pages of upto two objects" do
        let(:keys) { %w[d/a.csv d/b.csv d/c.txt d/sub/d.csv d/sub/e.csv d/sub/f.csv d/sub/g.csv d/z/h.csv] }

        before do
          IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
          S3Stub.install(page_size: 2)
          keys.each { |key| IOStreams.path("s3://bucket").join(key).write("data") }
        end

        after do
          S3Stub.uninstall
        end

        # Returns [Array<Hash>] the parameters of each listing that the block requests.
        def listings(path)
          path.client.api_requests.clear
          yield
          path.client.api_requests.filter_map { |request| request[:params] if request[:operation_name] == :list_objects_v2 }
        end

        it "returns the children from every page" do
          directory = IOStreams.path("s3://bucket/d")

          assert_equal keys.grep(/\.csv\z/), directory.children("**/*.csv").map(&:path).sort
          assert_equal(%w[d/sub d/z], directory.children("*", directories: true).map(&:path).reject { |path| path.include?(".") })
        end

        it "lists only the keys directly within the directory for a pattern that cannot match below it" do
          directory = IOStreams.path("s3://bucket/d")
          children  = nil
          requests  = listings(directory) { children = directory.children("*.csv") }

          assert_equal %w[d/a.csv d/b.csv], children.map(&:path)
          # The keys a.csv, b.csv and c.txt, and the common prefixes sub/ and z/, in pages of two.
          assert_equal 3, requests.size
          assert(requests.all? { |params| params[:delimiter] == "/" })
        end

        it "lists only the keys and the directories directly within the directory, with directories: true" do
          directory = IOStreams.path("s3://bucket/d")
          children  = nil
          requests  = listings(directory) { children = directory.each_child("*", directories: true).to_a }

          assert_equal %w[d/a.csv d/b.csv d/c.txt d/sub d/z], children.map { |child, _| child.path }.sort
          assert_equal({}, children.to_h { |child, attributes| [child.path, attributes] }["d/sub"])
          # The keys a.csv, b.csv and c.txt, and the common prefixes sub/ and z/, in pages of two.
          assert_equal 3, requests.size
          assert(requests.all? { |params| params[:delimiter] == "/" })
        end

        it "lists only the directory for an exact name that is not found, ignoring case" do
          directory = IOStreams.path("s3://bucket/d")
          [false, true].each do |directories|
            children = nil
            requests = listings(directory) { children = directory.children("MISSING.csv", directories: directories) }

            assert_empty children
            # Apart from the request of one key that checks whether the name is a directory, with directories: true.
            directory_listings = requests.select { |params| params[:prefix] == "d/" }

            assert_equal 3, directory_listings.size, directories.inspect
            assert_equal ["/"], directory_listings.map { |params| params[:delimiter] }.uniq, directories.inspect
          end
        end

        it "finds a directory that differs only in case from an exact name, from the common prefixes" do
          directory = IOStreams.path("s3://bucket/d")

          assert_equal %w[d/sub], directory.children("SUB", directories: true).map(&:path)
          assert_empty directory.children("SUB")
        end

        it "returns an empty folder within the directory with empty attributes, and below it with those of its object" do
          directory = IOStreams.path("s3://bucket/d")
          directory.client.put_object(bucket: "bucket", key: "d/empty/", body: "")
          within = directory.each_child("*", directories: true).to_h { |child, attributes| [child.path, attributes] }
          below  = directory.each_child("**/*", directories: true).to_h { |child, attributes| [child.path, attributes] }

          assert_equal({}, within.fetch("d/empty"))
          assert_equal "d/empty/", below.fetch("d/empty")[:key]
        end

        it "deletes the keys of every page" do
          IOStreams.path("s3://bucket/d").delete_all

          assert_empty IOStreams.path("s3://bucket").children("**/*", hidden: true)
        end
      end

      describe "failures" do
        def stub_client(responses)
          IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
          Aws::S3::Client.new(stub_responses: responses, region: "us-east-1", credentials: Aws::Credentials.new("id", "secret"))
        end

        it "raises NotFound when listing a bucket that does not exist" do
          path  = IOStreams::Paths::S3.new("s3://missing-bucket/reports", client: stub_client(list_objects_v2: "NoSuchBucket"))
          error = assert_raises(IOStreams::Errors::NotFound) { path.children("*.csv") }

          assert_instance_of Aws::S3::Errors::NoSuchBucket, error
          assert_equal "s3://missing-bucket/reports", error.display_name
        end

        it "is not a path that exists, or a directory, for a bucket that does not exist" do
          path = IOStreams::Paths::S3.new("s3://missing-bucket", client: stub_client(list_objects_v2: "NoSuchBucket"))

          refute_predicate path, :exist?
          refute_predicate path, :directory?
        end

        it "raises NotFound when an exact child is in a bucket that does not exist" do
          client = stub_client(head_object: "NoSuchBucket")
          path   = IOStreams::Paths::S3.new("s3://missing-bucket/reports", client: client)
          error  = assert_raises(IOStreams::Errors::NotFound) { path.children("a.csv") }

          assert_equal "s3://missing-bucket/reports/a.csv", error.display_name
        end

        it "raises PermissionDenied for a HEAD request that is forbidden, such as for a key that does not exist " \
           "without the s3:ListBucket permission" do
          path  = IOStreams::Paths::S3.new("s3://bucket/a.csv", client: stub_client(head_object: "Forbidden"))
          error = assert_raises(IOStreams::Errors::PermissionDenied) { path.exist? }

          assert_instance_of Aws::S3::Errors::Forbidden, error
        end

        it "raises PermissionDenied without credentials" do
          IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
          client = Aws::S3::Client.new(region: "us-east-1", credentials: Aws::Credentials.new(nil, nil))
          path   = IOStreams::Paths::S3.new("s3://bucket/a.csv", client: client)
          error  = assert_raises(IOStreams::Errors::PermissionDenied) { path.read }

          assert_instance_of Aws::Errors::MissingCredentialsError, error
        end

        it "raises PermissionDenied with the display name of the target, when a direct copy is denied" do
          client = stub_client(head_object: {content_length: 4}, copy_object: "AccessDenied")
          source = IOStreams::Paths::S3.new("s3://bucket/a.csv", client: client)
          target = IOStreams::Paths::S3.new("s3://other-bucket/b.csv", client: client)
          error  = assert_raises(IOStreams::Errors::PermissionDenied) { source.copy_to(target, convert: false) }

          assert_equal "s3://other-bucket/b.csv", error.display_name
        end

        it "raises Unavailable when S3 cannot handle a HEAD request, whose code is only its status" do
          path  = IOStreams::Paths::S3.new("s3://bucket/a.csv", client: stub_client(head_object: {status_code: 503, headers: {}, body: ""}))
          error = assert_raises(IOStreams::Errors::Unavailable) { path.exist? }

          assert_instance_of Aws::S3::Errors::Http503Error, error
        end

        it "raises Unavailable for an internal error of S3" do
          internal_error = {status_code: 500, headers: {}, body: "<Error><Code>InternalError</Code><Message>Retry</Message></Error>"}
          path           = IOStreams::Paths::S3.new("s3://bucket/a.csv", client: stub_client(put_object: internal_error))
          error          = assert_raises(IOStreams::Errors::Unavailable) { path.write("data") }

          assert_instance_of Aws::S3::Errors::InternalError, error
        end

        it "is NotFound for an upload in parts to a bucket that does not exist, which the AWS SDK raises" do
          client = stub_client(upload_part: "NoSuchBucket")
          # The AWS SDK only sets the code of an error that it raised for a response.
          part   = assert_raises(Aws::S3::Errors::NoSuchBucket) do
            client.upload_part(bucket: "missing-bucket", key: "a.csv", upload_id: "1", part_number: 1, body: "data")
          end
          parts = Aws::S3::MultipartUploadError.new("multipart upload failed", [part])

          assert_equal IOStreams::Errors::NotFound, IOStreams::Paths::S3::Failure.kind(parts)
        end

        it "does not tag any other failure" do
          path  = IOStreams::Paths::S3.new("s3://bucket/a.csv", client: stub_client(get_object: "InvalidObjectState"))
          error = assert_raises(Aws::S3::Errors::InvalidObjectState) { path.read }

          refute_kind_of IOStreams::Errors::StorageError, error
        end
      end

      describe "#copy_from" do
        before do
          IOStreams::Utils.load_soft_dependency("aws-sdk-s3", "AWS S3")
          S3Stub.install
          IOStreams.path("s3://bucket/reports/a.csv").write("data")
        end

        after do
          S3Stub.uninstall
        end

        it "keeps an existing object when the copy fails" do
          target = IOStreams.path("s3://bucket/reports/a.csv")

          assert_raises(Errno::ENOENT) { target.copy_from("/does/not/exist.csv") }
          assert_equal "data", target.read
        end

        it "keeps an existing object when the copy fails part way" do
          target         = IOStreams.path("s3://bucket/reports/a.csv")
          failing_source = Object.new
          def failing_source.read(*)
            raise(IOError, "failed part way")
          end

          assert_raises(IOError) { target.copy_from(failing_source) }
          assert_equal "data", target.read
        end

        it "uploads without a head request" do
          target = IOStreams.path("s3://bucket/reports/new.csv")

          target.copy_from(StringIO.new("new data"))

          assert_equal([:put_object], target.client.api_requests.map { |request| request[:operation_name] })
          assert_equal "new data", target.read
        end

        it "does not delete a new object when the copy fails" do
          target         = IOStreams.path("s3://bucket/reports/new.csv")
          failing_source = Object.new
          def failing_source.read(*)
            raise(IOError, "failed part way")
          end

          assert_raises(IOError) { target.copy_from(failing_source) }
          assert_empty(target.client.api_requests.map { |request| request[:operation_name] })
        end
      end
    end
  end
end
