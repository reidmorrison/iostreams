# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../range_cases"
require "digest"
require "logger"
require "socket"

module Paths
  class SFTPTest < Minitest::Test
    describe IOStreams::Paths::SFTP do
      before do
        unless ENV["SFTP_HOSTNAME"]
          skip "Supply environment variables to test SFTP paths: SFTP_HOSTNAME, SFTP_USERNAME, SFTP_PASSWORD, and optional SFTP_DIR, SFTP_IDENTITY_FILE"
        end
      end

      let(:host_name) { ENV.fetch("SFTP_HOSTNAME", nil) }
      let(:username) { ENV.fetch("SFTP_USERNAME", nil) }
      let(:password) { ENV.fetch("SFTP_PASSWORD", nil) }
      let(:ftp_dir) { ENV["SFTP_DIR"] || "iostreams_test" }
      let(:identity_username) { ENV["SFTP_IDENTITY_USERNAME"] || username }

      let(:url) { File.join("sftp://", host_name, ftp_dir) }

      let(:file_name) { File.join(File.dirname(__FILE__), "..", "files", "text file.txt") }
      let(:raw) { File.read(file_name) }

      # Verify the server against the supplied host key instead of the `known_hosts` file.
      let(:host_key_options) { ENV["SFTP_HOST_KEY"] ? {"HostKey" => ENV["SFTP_HOST_KEY"]} : {} }

      let(:root_path) do
        IOStreams::Paths::SFTP.new(url, username: username, password: password, ssh_options: host_key_options)
      end

      let :existing_path do
        path = root_path.join("test.txt")
        path.write(raw)
        path
      end

      let :missing_path do
        root_path.join("unknown_path", "test_file.txt")
      end

      let :missing_file_path do
        root_path.join("test_file.txt")
      end

      let :write_path do
        root_path.join("writer_test.txt")
      end

      describe "#reader" do
        it "reads" do
          assert_equal raw, existing_path.read
        end

        it "raises NotFound when the file does not exist" do
          error = assert_raises(IOStreams::Errors::NotFound) { missing_file_path.read }

          assert_instance_of IOStreams::Errors::CommunicationsFailure, error
          assert_equal missing_file_path.display_name, error.display_name
        end

        it "raises NotFound when the directory does not exist" do
          error = assert_raises(IOStreams::Errors::NotFound) { missing_path.read }

          assert_instance_of IOStreams::Errors::CommunicationsFailure, error
          assert_equal missing_path.display_name, error.display_name
        end
      end

      describe "reading a range" do
        # Writing with a password waits several seconds per file, so each file is written once.
        def self.written
          @written ||= {}
        end

        def range_path(data)
          path = root_path.join("range_#{Digest::MD5.hexdigest(data)}.bin")
          self.class.written[path.to_s] ||= path.write(data) || true
          path
        end

        let(:missing_range_path) { root_path.join("range_missing.bin") }

        include RangeCases

        it "reads a range of a file larger than a request" do
          data = Random.new(42).bytes(200_000)

          assert_equal data.byteslice(70_000, 100_000), range_path(data).read(range: 70_000...170_000)
        end
      end

      describe "#each_child" do
        let(:each_root) { root_path.join("each_child_test") }
        let(:file_names) { %w[test1.txt test2.csv TEST4.CSV sub/test3.txt] }

        # Writing with a password waits several seconds per file, so only write the files once.
        def self.write_files_once
          @write_files_once ||= yield || true
        end

        before do
          self.class.write_files_once do
            file_names.each { |file_name| each_root.join(file_name).mkpath.write(raw) }
          end
        end

        it "returns the files in the directory" do
          assert_equal %w[TEST4.CSV test1.txt test2.csv].collect { |name| each_root.join(name).to_s },
                       each_root.children.collect(&:to_s).sort
        end

        it "returns the files in every directory" do
          assert_equal file_names.collect { |file_name| each_root.join(file_name).to_s }.sort,
                       each_root.children("**/*").collect(&:to_s).sort
        end

        it "returns the files that match the pattern, ignoring case" do
          assert_equal [each_root.join("TEST4.CSV").to_s, each_root.join("test2.csv").to_s],
                       each_root.children("*.csv").collect(&:to_s).sort
        end

        it "returns the files that match the pattern with case_sensitive: true" do
          assert_equal [each_root.join("test2.csv").to_s], each_root.children("*.csv", case_sensitive: true).collect(&:to_s)
        end

        it "returns nothing when the directory does not exist" do
          assert_empty each_root.join("missing").children
        end

        it "returns nothing for a file" do
          assert_empty each_root.join("test1.txt").children
        end

        it "returns directories" do
          assert_includes each_root.children(directories: true).collect(&:to_s), each_root.join("sub").to_s
        end

        it "yields the attributes" do
          attributes = {}
          each_root.each_child("test1.txt") { |child, attrs| attributes[child.to_s] = attrs }

          assert_equal raw.bytesize, attributes.fetch(each_root.join("test1.txt").to_s)[:size]
        end

        it "returns children that can be read" do
          assert_equal raw, each_root.children("*.txt").first.read
        end
      end

      describe "a name that is not ASCII" do
        let(:names_root) { root_path.join("names_test") }

        after do
          names_root.delete_all if ENV["SFTP_HOSTNAME"]
        end

        it "writes, lists and reads the file, also when created again from its url" do
          path = names_root.join("données", "café [1].csv")
          path.mkpath.write(raw)

          child = names_root.children("**/*.CSV").first

          assert_equal path.to_s, child.to_s
          assert_equal raw, child.read
          assert_equal raw, IOStreams.path(child.to_s, username: username, password: password, ssh_options: host_key_options).read
        end

        it "writes, lists and reads a file whose name is not valid UTF-8" do
          skip "JRuby replaces each byte of a file name that is not valid UTF-8 with U+FFFD" if defined?(JRuby)

          path = names_root.join("caf\xE9.csv".dup.force_encoding(Encoding::UTF_8))
          path.mkpath.write(raw)

          child = names_root.children("*.CSV").first

          assert_equal path.to_s.b, child.to_s.b
          assert_includes child.display_name, "caf\\xE9.csv"
          assert_equal raw, child.read
        end
      end

      describe "#delete" do
        it "deletes a file" do
          path = existing_path

          assert_same path, path.delete
          assert_raises(IOStreams::Errors::CommunicationsFailure) { path.read }
        end

        it "deletes an empty directory" do
          directory = root_path.join("delete_test_dir")
          directory.join("a.txt").mkpath.write(raw)
          directory.join("a.txt").delete
          directory.delete

          assert_empty root_path.children("delete_test_dir", directories: true)
        end

        it "does not raise when the file does not exist" do
          assert_same missing_file_path, missing_file_path.delete
        end
      end

      describe "#delete_all" do
        it "deletes a directory and everything within it" do
          directory = root_path.join("delete_all_test_dir")
          directory.join("a.txt").mkpath.write(raw)
          directory.join("sub/b.txt").mkpath.write(raw)

          assert_same directory, directory.delete_all
          refute_predicate directory, :exist?
        end
      end

      describe "file and directory predicates" do
        let(:dir) { root_path.join("predicates_test") }
        let(:empty_file) { dir.join("empty.txt") }
        let(:empty_dir) { dir.join("empty_dir") }

        before do
          existing_path
          dir.join("data.txt").mkpath.write(raw)
          empty_file.write("")
          empty_dir.join("a.txt").mkpath.write(raw)
          empty_dir.join("a.txt").delete
        end

        after do
          [dir.join("data.txt"), empty_file, empty_dir, dir].each(&:delete) if ENV["SFTP_HOSTNAME"]
        end

        it "#exist? and #size" do
          assert_predicate existing_path, :exist?
          assert_predicate dir, :exist?
          refute_predicate missing_file_path, :exist?
          assert_equal raw.size, existing_path.size
          assert_raises(IOStreams::Errors::NotFound) { missing_file_path.size }
        end

        it "#file? and #directory?" do
          assert_predicate existing_path, :file?
          refute_predicate existing_path, :directory?
          assert_predicate dir, :directory?
          refute_predicate dir, :file?
          refute_predicate missing_file_path, :file?
          refute_predicate missing_file_path, :directory?
        end

        it "#empty?" do
          assert_predicate empty_file, :empty?
          assert_predicate empty_dir, :empty?
          refute_predicate existing_path, :empty?
          refute_predicate dir, :empty?
          refute_predicate missing_file_path, :empty?
        end

        it "#size?" do
          assert_equal raw.size, existing_path.size?
          assert_nil empty_file.size?
          assert_nil missing_file_path.size?
        end
      end

      describe "#move_to" do
        it "moves the file" do
          target = root_path.join("move_test.txt")
          target.delete

          assert_equal target.to_s, existing_path.move_to(target).to_s
          assert_equal raw, target.read
          assert_raises(IOStreams::Errors::CommunicationsFailure) { existing_path.read }
        ensure
          target&.delete
        end
      end

      describe "#writer" do
        it "writes" do
          assert_equal(raw.size, write_path.writer { |io| io.write(raw) })
          assert_equal raw, write_path.read
        end

        it "fails when the directory does not exist" do
          assert_raises IOStreams::Errors::CommunicationsFailure do
            missing_path.write("Bad path")
          end
        end

        describe "use identity file instead of password" do
          let :root_path do
            IOStreams::Paths::SFTP.new(url, username: identity_username, ssh_options: host_key_options.merge("IdentityFile" => ENV.fetch("SFTP_IDENTITY_FILE", nil)))
          end

          it "writes" do
            skip "No identity file env var set: SFTP_IDENTITY_FILE" unless ENV["SFTP_IDENTITY_FILE"]

            assert_equal(raw.size, write_path.writer { |io| io.write(raw) })
            assert_equal raw, write_path.read
          end

          it "uploads what was written when the block leaves early" do
            skip "No identity file env var set: SFTP_IDENTITY_FILE" unless ENV["SFTP_IDENTITY_FILE"]

            path = write_path.delete
            path.writer do |io|
              io.write(raw)
              break
            end

            assert_equal raw, path.read
          end

          it "uploads nothing when the thread writing it is killed" do
            skip "No identity file env var set: SFTP_IDENTITY_FILE" unless ENV["SFTP_IDENTITY_FILE"]

            path    = write_path.delete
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
        end

        describe "use identity key instead of password" do
          let :root_path do
            key = File.binread(ENV.fetch("SFTP_IDENTITY_FILE", nil))
            IOStreams::Paths::SFTP.new(url, username: identity_username, ssh_options: host_key_options.merge("IdentityKey" => key))
          end

          it "writes" do
            skip "No identity file env var set: SFTP_IDENTITY_FILE" unless ENV["SFTP_IDENTITY_FILE"]

            assert_equal(raw.size, write_path.writer { |io| io.write(raw) })
            assert_equal raw, write_path.read
          end
        end
      end
    end

    module StubNetSFTP
      # Replaces Net::SFTP with the supplied stand-in while the block runs, then restores the real Net::SFTP when it
      # was loaded, so that the tests against a live server still work when they run afterwards.
      def self.replace(stub_sftp)
        original = Net.send(:remove_const, :SFTP) if defined?(Net::SFTP)
        Net.const_set(:SFTP, stub_sftp)
        yield
      ensure
        Net.send(:remove_const, :SFTP)
        Net.const_set(:SFTP, original) if original
      end
    end

    # Net::SFTP::StatusException, with the SFTP status code.
    class StubStatusException < StandardError
      attr_reader :code

      def initialize(code)
        super("SFTP status #{code}")
        @code = code
      end
    end

    # Minimal stand-in for a Net::SFTP session, with a directory containing the supplied file names, which can
    # include sub-directories, relative to `root`, which defaults to the first name looked up.
    # A missing directory raises "no such file", and an unreadable sub-directory "permission denied".
    #
    # Each of the supplied symbolic links, relative to `root`, refers to a name, which `stat!` follows, while the
    # directory listing has the link's own attributes, as a server lists it.
    class StubSFTPSession
      Attributes = Struct.new(:attributes, :type) do
        def directory? = type == :directory
        def file? = type == :file
        def symlink? = type == :link
      end
      Entry = Struct.new(:name, :attributes) do
        def directory? = attributes.directory?
        def file? = attributes.file?
        def symlink? = attributes.symlink?
      end

      # The remote directories that were listed.
      attr_reader :listed

      # Whether the SSH session was shut down, see #session.
      attr_reader :shut_down

      def initialize(names, root:, missing:, unreadable:, links: {})
        @names      = names
        @root       = root
        @missing    = missing
        @unreadable = unreadable
        @links      = links
        @listed     = []
      end

      def stat!(name)
        raise StubStatusException, 2 if @missing

        @root  ||= name
        relative = name.delete_prefix(@root).delete_prefix("/")
        relative = @links.fetch(relative, relative)
        return Attributes.new({}, :directory) if relative.empty? || @names.any? { |n| n.start_with?("#{relative}/") }
        raise StubStatusException, 2 unless @names.include?(relative)

        Attributes.new({size: 1}, :file)
      end

      def dir
        self
      end

      def entries(name)
        listed << name
        relative = name == @root ? "" : "#{name.delete_prefix("#{@root}/")}/"
        raise StubStatusException, 3 if @unreadable.include?(relative.chomp("/"))

        entries = @names.filter_map { |n| n.delete_prefix(relative).split("/") if n.start_with?(relative) }.
                  group_by(&:first).
                  map { |child, elements| Entry.new(child, Attributes.new({size: 1}, elements.first.size > 1 ? :directory : :file)) }
        links   = @links.keys.select { |link| link.start_with?(relative) && !link.delete_prefix(relative).include?("/") }.
                  map { |link| link.delete_prefix(relative) }
        entries + links.map { |link| Entry.new(link, Attributes.new({size: 99}, :link)) }
      end

      # The SSH session of this SFTP session.
      def session
        self
      end

      def shutdown!
        @shut_down = true
      end
    end

    # Minimal stand-in for a Net::SFTP session of a hostile server, which lists the supplied entries in each directory,
    # by name and type (:file or :directory), including names that no file system holds, such as `a/b` or `../x`.
    class StubListingSession
      # The [operation, remote name] of each file or directory that was deleted.
      attr_reader :deleted

      def initialize(directories)
        @directories = directories
        @deleted     = []
      end

      def stat!(name)
        raise StubStatusException, 2 unless @directories.key?(name)

        StubSFTPSession::Attributes.new({}, :directory)
      end

      def lstat!(name)
        stat!(name)
      end

      def dir
        self
      end

      def entries(name)
        @directories.fetch(name).map do |entry, type|
          StubSFTPSession::Entry.new(entry.b, StubSFTPSession::Attributes.new({size: 1}, type))
        end
      end

      def remove!(name)
        deleted << [:remove, name]
      end

      def rmdir!(name)
        deleted << [:rmdir, name]
      end

      def session
        self
      end

      def shutdown!
        nil
      end
    end

    # Minimal stand-in for a Net::SFTP session, which reads the supplied files, by remote name, at an offset, up to
    # `limit` bytes with each read, as a server limits each read, raising the SFTP status code `error` for each read
    # when supplied.
    class StubRangeSession
      Attributes = Data.define(:size)

      # The [operation, *arguments] of each request.
      attr_reader :requests

      def initialize(files, limit: nil, error: nil)
        @files    = files
        @limit    = limit
        @error    = error
        @requests = []
      end

      def open!(name, flags)
        requests << [:open, name, flags]
        raise StubStatusException, 2 unless @files.key?(name)

        name
      end

      def read!(handle, offset, length)
        requests << [:read, offset, length]
        raise StubStatusException, @error if @error

        data = @files.fetch(handle)
        offset >= data.bytesize ? nil : data.byteslice(offset, [length, @limit].compact.min)
      end

      def fstat!(handle)
        requests << [:fstat]
        Attributes.new(@files.fetch(handle).bytesize)
      end

      def close!(handle)
        requests << [:close, handle]
      end

      def session
        self
      end

      def shutdown!
        requests << [:shutdown]
      end
    end

    # Minimal stand-in for a Net::SFTP session, for deleting the supplied files and directories.
    # Raises the supplied SFTP status code, when given, instead of deleting.
    class StubDeleteSession
      Attributes = Struct.new(:directory) do
        def directory? = directory
      end
      Entry = Struct.new(:name, :directory) do
        def directory? = directory
      end

      # The [operation, remote name] of each file or directory that was deleted.
      attr_reader :deleted

      def initialize(files, directories, error)
        @files       = files
        @directories = directories
        @error       = error
        @deleted     = []
      end

      def lstat!(name)
        return Attributes.new(true) if @directories.include?(name)
        return Attributes.new(false) if @files.include?(name)

        raise StubStatusException, 2
      end

      def remove!(name)
        raise StubStatusException, @error if @error

        deleted << [:remove, name]
      end

      def rmdir!(name)
        raise StubStatusException, @error if @error

        deleted << [:rmdir, name]
      end

      def dir
        self
      end

      # The entries within the directory, from the files and directories whose parent it is.
      def entries(directory)
        children = (@files + @directories).select { |name| ::File.dirname(name) == directory }
        [Entry.new(".", true), Entry.new("..", true)] +
          children.sort.map { |name| Entry.new(::File.basename(name), @directories.include?(name)) }
      end
    end

    # Minimal stand-in for a Net::SFTP session, with the supplied remote files, as a Hash of name to size,
    # and directories, as a Hash of name to the names of their entries.
    class StubStatSession
      Attributes = Struct.new(:file_size, :directory) do
        def size = file_size
        def directory? = directory
        def file? = !directory
        def mtime = 1_791_000_000
      end
      Entry = Struct.new(:name)

      def initialize(files, directories)
        @files       = files
        @directories = directories
      end

      def stat!(name)
        return Attributes.new(4096, true) if @directories.key?(name)
        return Attributes.new(@files[name], false) if @files.key?(name)

        raise StubStatusException, 2
      end

      def dir
        self
      end

      def entries(name)
        %w[. ..].concat(@directories.fetch(name)).map { |entry| Entry.new(entry) }
      end
    end

    # Unit tests that exercise the pure logic of IOStreams::Paths::SFTP without
    # requiring a live SFTP server, so they run in every environment.
    describe "IOStreams::Paths::SFTP without a connection" do
      let(:url) { "sftp://example.org/path/file.txt" }

      def new_path(*args, **kwargs)
        IOStreams::Paths::SFTP.new(*args, **kwargs)
      end

      describe "#initialize" do
        it "parses the hostname, path, and default port" do
          path = new_path(url, username: "jack", password: "secret")

          assert_equal "example.org", path.hostname
          assert_equal "/path/file.txt", path.path
          assert_equal 22, path.port
          assert_equal url, path.url
        end

        it "is the root directory without a path" do
          assert_equal "/", new_path("sftp://example.org").path
          assert_equal "/", new_path("sftp://example.org/").path
          assert_equal new_path("sftp://example.org/").join("a.csv"), new_path("sftp://example.org").join("a.csv")
        end

        it "is within the login directory when the path starts with ~" do
          assert_equal "~", new_path("sftp://example.org/~").path
          assert_equal "~/data/a.csv", new_path("sftp://example.org/~/data/a.csv").path
          assert_equal "sftp://example.org/~", new_path("sftp://example.org/~/a.csv").directory.to_s
          assert_equal "/~data/a.csv", new_path("sftp://example.org/~data/a.csv").path
        end

        it "keeps a plus sign in the path" do
          path = new_path("sftp://example.org/path/a+b.txt", username: "jack", password: "secret")

          assert_equal "/path/a+b.txt", path.path
        end

        it "keeps characters that are not ASCII in the path, so that it can be created again from its url" do
          path = new_path("sftp://example.org/données/café.csv")

          assert_equal "/données/café.csv", path.path
          assert_equal path, IOStreams.path(path.to_s)
        end

        it "keeps the bytes of a name that is not valid UTF-8, so that it can be created again from its url" do
          path = new_path("sftp://example.org/in/caf\xE9.csv".dup.force_encoding(Encoding::UTF_8))

          assert_equal "/in/caf\xE9.csv".b, path.path.b
          assert_equal "sftp://example.org/in/caf\\xE9.csv", path.display_name
          assert_equal path, new_path(path.to_s)
          # JRuby's `File.join`, used by `#join`, replaces each byte that is not valid UTF-8 with U+FFFD.
          assert_equal path, new_path(new_path("sftp://example.org/in").join(path.basename).to_s) unless defined?(JRuby)
        end

        it "percent-encodes each %, ? and # in a name in its url, so that it can be created again from its url" do
          directory = new_path("sftp://example.org/in")
          {"a#b.csv" => "a%23b.csv", "q?.csv" => "q%3F.csv", "caf%E9.csv" => "caf%25E9.csv"}.each_pair do |name, encoded|
            path = directory.join(name)

            assert_equal "sftp://example.org/in/#{encoded}", path.to_s
            assert_equal "sftp://example.org/in/#{encoded}", path.display_name
            assert_equal "/in/#{name}", new_path(path.to_s).path
          end
        end

        it "takes the user name and password as they are, including characters that a url cannot hold" do
          {
            "sftp://jäck:päss@example.org/a.csv"   => %w[jäck päss],
            "sftp://jack:p%41ss@example.org/a.csv" => %w[jack p%41ss],
            "sftp://jack:p@[s]s@example.org/a.csv" => %w[jack p@[s]s]
          }.each_pair do |url, (username, password)|
            path = new_path(url)

            assert_equal "example.org", path.hostname, url
            assert_equal username, path.username, url
            assert_equal password, path.send(:password), url
            assert_equal "sftp://example.org/a.csv", path.display_name, url
          end
        end

        it "raises ArgumentError for a url that cannot be parsed, without its user name or password" do
          %w[/ # ?].each do |character|
            url   = "sftp://jack:TOP#{character}SECRET@example.org/a.csv"
            error = assert_raises(ArgumentError, url) { IOStreams.path(url) }

            assert_includes error.message, %(Invalid url "sftp://[FILTERED]@example.org/a.csv": it cannot be parsed)
            refute_includes error.full_message, "SECRET"
            refute_includes error.full_message, "jack"
            assert_nil error.cause
          end
          assert_raises(ArgumentError) { IOStreams.each_child("sftp://jack:TOP/SECRET@example.org/*.csv") }
        end

        it "raises for a host that is not ASCII, without the password" do
          error = assert_raises(ArgumentError) { new_path("sftp://jack:secret@bücher.example/a.csv") }

          assert_includes error.message, "bücher.example"
          assert_includes error.message, "xn--"
          refute_includes error.message, "secret"
        end

        it "joins a name to a host that is an IPv6 address" do
          path = new_path("sftp://[::1]:2222/data")

          assert_equal "::1", path.hostname
          assert_equal "sftp://[::1]:2222/data/a.csv", path.join("a.csv").to_s
        end

        it "reads the username and password from arguments" do
          path = new_path(url, username: "jack", password: "secret")

          assert_equal "jack", path.username
          assert_equal "secret", path.send(:password)
        end

        it "reads the username, password, and port from the url" do
          path = new_path("sftp://jack:secret@example.org:2222/path/file.txt")

          assert_equal "jack", path.username
          assert_equal "secret", path.send(:password)
          assert_equal 2222, path.port
        end

        it "prefers explicit arguments over url credentials" do
          path = new_path("sftp://urluser:urlpass@example.org/path/file.txt", username: "jack", password: "secret")

          assert_equal "jack", path.username
          assert_equal "secret", path.send(:password)
        end

        it "converts symbol ssh_options keys to strings" do
          path = new_path(url, username: "jack", ssh_options: {IdentityFile: "~/.ssh/id_rsa"})

          assert_equal({"IdentityFile" => "~/.ssh/id_rsa"}, path.ssh_options)
        end

        it "gives each copy its own ssh options, and freezes those of a frozen path, such as a root path" do
          identity_file = +"/keys/a"
          root          = new_path("sftp://example.org/data", ssh_options: {"IdentityFile" => identity_file}).freeze
          identity_file << "-changed"
          joined = root.join("a.csv")
          joined.ssh_options["IdentityFile"] = "/attacker"
          joined.ssh_options["ConnectTimeout"] = 1

          assert_equal({"IdentityFile" => "/keys/a"}, root.ssh_options)
          assert_equal({"IdentityFile" => "/attacker", "ConnectTimeout" => 1}, joined.ssh_options)
          assert_raises(FrozenError) { root.ssh_options["IdentityFile"] = "/attacker" }
          assert_raises(FrozenError) { root.ssh_options["IdentityFile"] << "x" }
        end

        it "raises when the scheme is not sftp" do
          assert_raises ArgumentError do
            new_path("http://example.org/path/file.txt")
          end
        end

        it "raises when the username could be read as an sftp option" do
          ["-Dtouch /tmp/pwned", "-oProxyCommand=id"].each do |username|
            error = assert_raises ArgumentError do
              new_path(url, username: username, password: "secret")
            end
            assert_includes error.message, "Invalid SFTP username"
          end
        end

        it "raises when the username contains control characters" do
          assert_raises ArgumentError do
            new_path(url, username: "jack\nbye", password: "secret")
          end
        end

        it "accepts a password that is not ASCII, or not valid UTF-8, or holds a tab" do
          ["pässwörd", "caf\xE9".b, "caf\xE9", "se\tcret"].each do |password|
            assert_equal password, new_path(url, username: "jack", password: password).send(:password)
          end
        end

        it "takes a password that the sftp program cannot use, since net-sftp lists and deletes files with any password" do
          path = new_path(url, username: "jack", password: "secret\n!id")

          assert_equal "secret\n!id", path.join("a.csv").send(:password)
        end

        it "takes a password that is a number, such as from YAML, as its text" do
          assert_equal "123456", new_path(url, username: "jack", password: 123_456).send(:password)
        end

        it "raises ArgumentError for a part of the url that SFTP does not use, rather than ignore it" do
          {
            "sftp://example.org/path/file.txt?ProxyCommand=id" =>
              %(Invalid SFTP url "sftp://example.org/path/file.txt": it cannot have a query. Supply ssh options with ssh_options:),
            "sftp://example.org/path/a#b.txt"                  =>
              %(Invalid SFTP url "sftp://example.org/path/a": percent-encode a '#' in a name as '%23'),
            "sftp:///path/file.txt"                            =>
              %(Invalid SFTP url "sftp:///path/file.txt": it must name a host, such as 'sftp://example.org/a.csv')
          }.each_pair do |url, message|
            error = assert_raises(ArgumentError, url) { new_path(url, username: "jack", password: "secret") }

            assert_includes error.message, message, url
          end
        end
      end

      describe "#relative?" do
        it "is always false" do
          refute_predicate new_path(url, username: "jack", password: "secret"), :relative?
        end
      end

      describe "#absolute?" do
        it "is always true" do
          %w[sftp://example.org sftp://example.org/a.csv sftp://example.org/~ sftp://example.org/~/a.csv].each do |url|
            path = new_path(url, username: "jack")

            assert_predicate path, :absolute?, url
            refute_predicate path, :relative?, url
          end
        end
      end

      describe "#to_s" do
        it "returns the url" do
          assert_equal url, new_path(url, username: "jack", password: "secret").to_s
        end

        it "returns a frozen url, leaving the url supplied as it is" do
          supplied = +url

          assert_predicate new_path(supplied).to_s, :frozen?
          refute_predicate supplied, :frozen?
          assert_predicate new_path(url).join("a.csv").to_s, :frozen?
          assert_predicate new_path(url).directory.to_s, :frozen?
        end

        it "returns the root directory of a url without a path" do
          %w[sftp://example.org sftp://example.org/].each do |url|
            path = new_path(url)

            assert_equal "sftp://example.org/", path.to_s, url
            assert_equal path.directory, path, url
          end
          assert_equal "sftp://jack@example.org:2222/", new_path("sftp://jack@example.org:2222").to_s
          assert_equal new_path("sftp://example.org"), new_path("sftp://example.org/")
        end

        it "returns the joined url" do
          path = new_path("sftp://jack:secret@example.org:2222/data", ssh_options: {"HostKey" => "key"}).join("in", "file.csv")

          assert_equal "/data/in/file.csv", path.path
          assert_equal "sftp://jack:secret@example.org:2222/data/in/file.csv", path.to_s
          assert_equal path.to_s, path.url
          assert_equal({"HostKey" => "key"}, path.ssh_options)
        end

        it "returns the url of the directory" do
          assert_equal "sftp://example.org/data", new_path("sftp://example.org/data/file.csv").directory.to_s
        end

        it "returns the url joined onto a url without a path" do
          assert_equal "sftp://example.org/file.csv", new_path("sftp://example.org").join("file.csv").to_s
        end
      end

      describe "comparison" do
        it "is equal to another spelling of the url" do
          path = new_path("sftp://example.org/data/a b.csv")
          urls = %w[
            sftp://EXAMPLE.org/data/a%20b.csv SFTP://example.org/data/a%20b.csv sftp://example.org:22/data/a%20b.csv
            sftp://example.org/data/a%20b%2Ecsv sftp://jack:secret@example.org/data/a%20b.csv
          ]

          urls.each { |url| assert_equal_paths path, new_path(url), url }
        end

        it "is equal whatever the user name or password, except within the login directory, whose user it is" do
          jack = new_path("sftp://example.org/~/a.csv", username: "jack")

          assert_equal_paths new_path("sftp://example.org/a.csv", username: "jack"), new_path("sftp://jill:secret@example.org/a.csv")
          assert_equal_paths jack, new_path("sftp://jack:secret@example.org/~/a.csv")
          assert_equal_paths jack, new_path("sftp://jill@example.org/~/a.csv", username: "jack", password: "secret")
          refute_equal_paths jack, new_path("sftp://example.org/~/a.csv", username: "jill")
          refute_equal_paths jack, new_path("sftp://example.org/~/a.csv")
        end

        it "is equal whatever the ssh options" do
          assert_equal_paths new_path(url, ssh_options: {"IdentityFile" => "~/.ssh/a"}), new_path(url)
        end

        it "decodes the path, since the server is sent the name of the file" do
          assert_equal_paths new_path("sftp://example.org/a%2Fb.csv"), new_path("sftp://example.org/a/b.csv")
          assert_equal_paths new_path("sftp://example.org/data").join("a#b.csv"), new_path("sftp://example.org/data/a%23b.csv")
          refute_equal_paths new_path("sftp://example.org/data").join("a#b.csv"), new_path("sftp://example.org/data/a")
        end

        it "compares the host without its case, and the port and the path as they are" do
          path = new_path("sftp://[FE80::1]/data/a.csv")
          urls = %w[
            sftp://[fe80::1]:2222/data/a.csv sftp://[fe80::1:2222]/data/a.csv sftp://example.org/data/a.csv
            sftp://[fe80::1]/data/A.csv sftp://[fe80::1]/data/./a.csv sftp://[fe80::1]//data/a.csv sftp://[fe80::1]/data/a.csv/
            sftp://[fe80::1]/~/data/a.csv
          ]

          assert_equal_paths path, new_path("sftp://[fe80::1]:22/data/a.csv")
          urls.each { |url| refute_equal_paths path, new_path(url), url }
          refute_equal_paths new_path("sftp://[fe80::1]:2222/data/a.csv"), new_path("sftp://[fe80::1:2222]/data/a.csv")
        end

        it "sorts by the url that it compares" do
          paths = %w[sftp://B.org/a.csv sftp://a.org:2222/a.csv sftp://a.org/b.csv SFTP://A.org:22/a.csv].map { |url| new_path(url) }

          assert_equal %w[SFTP://A.org:22/a.csv sftp://a.org/b.csv sftp://a.org:2222/a.csv sftp://B.org/a.csv], paths.sort.map(&:to_s)
        end
      end

      describe "#mkdir and #mkpath" do
        it "return self" do
          path = new_path(url, username: "jack", password: "secret")

          assert_same path, path.mkdir
          assert_same path, path.mkpath
        end

        it "return a copy of a frozen path, such as a root path, which cannot be changed" do
          path = new_path(url, username: "jack", password: "secret").freeze

          %i[mkdir mkpath].each do |operation|
            copy = path.public_send(operation)

            refute_same path, copy
            assert_equal path, copy
            refute_predicate copy, :frozen?
          end
        end
      end

      describe "#sftp_args" do
        it "uses password authentication options when a password is supplied" do
          path = new_path(url, username: "jack", password: "secret")
          args = path.send(:sftp_args, path.ssh_options)

          assert_equal [IOStreams::Paths::SFTP.sshpass_bin, "-e", IOStreams::Paths::SFTP.sftp_bin], args.first(3)
          refute_includes args, "secret"
          assert_includes args, "-oBatchMode=no"
          assert_includes args, "-oNumberOfPasswordPrompts=1"
          assert_includes args, "-oPubkeyAuthentication=no"
          assert_includes args, "-oStrictHostKeyChecking=yes"
          assert_includes args, "-b"
          assert_equal "jack@example.org", args.last
        end

        it "supplies a host that is an IPv6 address within [ and ], since sftp reads a : as the start of a path" do
          with_name = new_path("sftp://[::1]:2222/data", username: "jack")
          without   = new_path("sftp://[::1]:2222/data")

          assert_equal ["-oPort=2222", "jack@[::1]"], [with_name.send(:sftp_args, {}).grep(/Port/).first, with_name.send(:sftp_args, {}).last]
          assert_equal "[::1]", without.send(:sftp_args, {}).last
          assert_equal "example.org", new_path(url).send(:sftp_args, {}).last
        end

        it "ends options before the destination" do
          path = new_path(url, username: "jack", password: "secret")
          args = path.send(:sftp_args, path.ssh_options)

          assert_equal ["--", "jack@example.org"], args.last(2)
        end

        it "uses key-only authentication options when no password is supplied" do
          path = new_path(url, username: "jack", ssh_options: {IdentityFile: "~/.ssh/id_rsa"})
          args = path.send(:sftp_args, path.ssh_options)

          assert_equal IOStreams::Paths::SFTP.sftp_bin, args[0]
          refute_includes args, IOStreams::Paths::SFTP.sshpass_bin
          assert_includes args, "-oBatchMode=yes"
          assert_includes args, "-oPasswordAuthentication=no"
          assert_includes args, "-oIdentitiesOnly=yes"
          assert_includes args, "-oIdentityFile=~/.ssh/id_rsa"
        end

        it "omits the port option when using the default port" do
          path = new_path(url, username: "jack", password: "secret")

          refute(path.send(:sftp_args, path.ssh_options).any? { |arg| arg.start_with?("-oPort=") })
        end

        it "includes the port option for a non-default port" do
          path = new_path("sftp://example.org:2222/path/file.txt", username: "jack", password: "secret")

          assert_includes path.send(:sftp_args, path.ssh_options), "-oPort=2222"
        end

        it "passes through custom ssh_options" do
          path = new_path(url, username: "jack", password: "secret", ssh_options: {"ServerAliveInterval" => 60})

          assert_includes path.send(:sftp_args, path.ssh_options), "-oServerAliveInterval=60"
        end

        it "does not override an explicitly supplied StrictHostKeyChecking" do
          path = new_path(url, username: "jack", password: "secret", ssh_options: {"StrictHostKeyChecking" => "no"})
          args = path.send(:sftp_args, path.ssh_options)

          assert_includes args, "-oStrictHostKeyChecking=no"
          refute_includes args, "-oStrictHostKeyChecking=yes"
        end
      end

      describe "#with_sftp_args" do
        it "writes an IdentityKey to a 0600 temp file and references it" do
          path = new_path(url, username: "jack", ssh_options: {"IdentityKey" => "PRIVATE-KEY-DATA"})

          captured_args = contents = mode = nil
          path.send(:with_sftp_args) do |args|
            identity_arg = args.find { |arg| arg.start_with?("-oIdentityFile=") }
            file_name    = identity_arg.split("=", 2).last
            captured_args = args
            contents      = ::File.read(file_name)
            mode          = ::File.stat(file_name).mode & 0o777
          end

          assert_equal "PRIVATE-KEY-DATA", contents
          assert_equal 0o600, mode
          assert_includes captured_args, "-oIdentitiesOnly=yes"
        end

        it "writes a HostKey to a temp file and references it via UserKnownHostsFile" do
          path = new_path(url, username: "jack", password: "secret", ssh_options: {"HostKey" => "example.org ssh-rsa AAAA"})

          contents = nil
          path.send(:with_sftp_args) do |args|
            host_key_arg = args.find { |arg| arg.start_with?("-oUserKnownHostsFile=") }

            refute_nil host_key_arg
            contents = ::File.read(host_key_arg.split("=", 2).last)
          end

          assert_equal "example.org ssh-rsa AAAA", contents
        end

        it "writes both an IdentityKey and a HostKey to temp files, without changing the ssh options" do
          ssh_options = {"IdentityKey" => "PRIVATE-KEY-DATA", "HostKey" => "example.org ssh-rsa AAAA"}
          path        = new_path(url, username: "jack", ssh_options: ssh_options)

          contents = nil
          path.send(:with_sftp_args) do |args|
            contents = %w[IdentityFile UserKnownHostsFile].map do |option|
              ::File.read(args.find { |arg| arg.start_with?("-o#{option}=") }.split("=", 2).last)
            end
          end

          assert_equal ["PRIVATE-KEY-DATA", "example.org ssh-rsa AAAA"], contents
          assert_equal ssh_options, path.ssh_options
        end
      end

      # Minimal logger stub exposing a symbol level, like SemanticLogger.
      def logger_stub(level)
        Struct.new(:level).new(level)
      end

      describe "NetSSH.options" do
        def net_ssh_options(password: "secret")
          IOStreams::Paths::SFTP::NetSSH.options({}, port: 22, password: password) { |options| options }
        end

        it "fills in the default port, packet size, and password" do
          options = net_ssh_options

          assert_equal 22, options[:port]
          assert_equal 65_536, options[:max_pkt_size]
          assert_equal "secret", options[:password]
        end

        it "omits the logger when IOStreams.logger is nil" do
          with_io_streams_logger(nil) do
            refute net_ssh_options.key?(:logger)
          end
        end

        it "gives net-ssh a logger of its own, which forwards the messages at its level to IOStreams.logger" do
          output = StringIO.new
          logger = Logger.new(output, level: :info)

          with_io_streams_logger(logger) do
            net_ssh_logger = net_ssh_options[:logger]

            refute_same logger, net_ssh_logger

            net_ssh_logger.add(Logger::INFO, nil, "net.ssh") { "connected" }
            net_ssh_logger.add(Logger::DEBUG, nil, "net.ssh") { "below the level of IOStreams.logger" }
            # As net-ssh does for the LogLevel ssh option.
            net_ssh_logger.level = Logger::ERROR
            net_ssh_logger.add(Logger::WARN, nil, "net.ssh") { "below the level of the LogLevel ssh option" }
          end

          assert_includes output.string, "connected"
          refute_includes output.string, "below the level"
          assert_equal Logger::INFO, logger.level
        end

        it "does not change the level of IOStreams.logger for the LogLevel ssh option" do
          server = TCPServer.new("127.0.0.1", 0)
          port   = server.addr[1]
          server.close
          logger = Logger.new(StringIO.new, level: :warn)
          path   = new_path("sftp://127.0.0.1:#{port}/a.csv", username: "jack", ssh_options: {"LogLevel" => "DEBUG"})

          with_io_streams_logger(logger) do
            assert_raises(IOStreams::Errors::Unavailable) { path.exist? }
          end
          assert_equal Logger::WARN, logger.level
        end
      end

      describe "#raise_failure" do
        it "removes the password from the sftp output" do
          path  = new_path(url, username: "jack", password: "TOP-SECRET")
          error = assert_raises IOStreams::Errors::CommunicationsFailure do
            path.send(:raise_failure, "Download", "sftp> TOP-SECRET\nInvalid command.")
          end

          refute_includes error.message, "TOP-SECRET"
          assert_includes error.message, "Download failed"
          assert_includes error.message, "Invalid command."
        end

        it "handles missing output" do
          path  = new_path(url, username: "jack", password: "secret")
          error = assert_raises IOStreams::Errors::CommunicationsFailure do
            path.send(:raise_failure, "Upload", nil)
          end

          assert_includes error.message, "Upload failed"
          assert_includes error.message, "via sshpass"
        end

        it "does not mention sshpass when no password is supplied" do
          path  = new_path(url, username: "jack")
          error = assert_raises IOStreams::Errors::CommunicationsFailure do
            path.send(:raise_failure, "Upload", nil)
          end

          refute_includes error.message, "sshpass"
        end

        # The output of each version of OpenSSH when the remote file, or its directory, does not exist.
        [
          'File "/path/file.txt" not found.',
          'remote open "/path/file.txt": No such file or directory',
          'dest open "/path/file.txt": No such file or directory',
          'remote open("/path/file.txt"): No such file or directory',
          "Couldn't stat remote file: No such file or directory"
        ].each do |output|
          it "raises NotFound for: #{output}" do
            path  = new_path("sftp://jack:secret@example.org/path/file.txt")
            error = assert_raises IOStreams::Errors::NotFound do
              path.send(:raise_failure, "Download", "sftp> get \"/path/file.txt\" \"/tmp/x\"\n#{output}")
            end

            assert_instance_of IOStreams::Errors::CommunicationsFailure, error
            assert_equal "sftp://example.org/path/file.txt", error.display_name
            assert error.message.start_with?("sftp://example.org/path/file.txt: Download failed calling sftp via sshpass")
            refute_includes error.message, "secret"
          end
        end

        # The output of OpenSSH when the remote file cannot be accessed, or the user cannot log in.
        [
          'remote open "/path/file.txt": Permission denied',
          'dest open "/path/file.txt": Permission denied',
          'remote open("/path/file.txt"): Permission denied',
          "jack@example.org: Permission denied (publickey,password)."
        ].each do |output|
          it "raises PermissionDenied for: #{output}" do
            error = assert_raises IOStreams::Errors::PermissionDenied do
              new_path(url, username: "jack").send(:raise_failure, "Download", output)
            end

            assert_instance_of IOStreams::Errors::CommunicationsFailure, error
          end
        end

        it "raises PermissionDenied when sshpass reports that the password is not correct" do
          status = Struct.new(:exitstatus).new(5)
          error  = assert_raises IOStreams::Errors::PermissionDenied do
            new_path(url, username: "jack", password: "wrong").send(:raise_failure, "Download", "", status)
          end

          refute_includes error.message, "wrong"
        end

        it "does not tag the same exit status of the sftp program without sshpass" do
          status = Struct.new(:exitstatus).new(5)
          error  = assert_raises IOStreams::Errors::CommunicationsFailure do
            new_path(url, username: "jack").send(:raise_failure, "Download", "", status)
          end

          refute_kind_of IOStreams::Errors::StorageError, error
        end

        # The output of OpenSSH when it cannot reach the server, or the connection to it fails.
        [
          "ssh: connect to host example.org port 22: Connection refused",
          "ssh: connect to host example.org port 22: Operation timed out",
          "ssh: Could not resolve hostname example.org: Temporary failure in name resolution",
          "ssh: Could not resolve hostname example.org: temporary failure in name resolution",
          "ssh: Could not resolve hostname example.org: Try again",
          "kex_exchange_identification: read: Connection reset by peer",
          "Connection closed by 10.0.0.1 port 22",
          "Timeout, server example.org not responding."
        ].each do |output|
          it "raises Unavailable for: #{output}" do
            error = assert_raises IOStreams::Errors::Unavailable do
              new_path(url, username: "jack").send(:raise_failure, "Download", "#{output}\nConnection closed")
            end

            assert_instance_of IOStreams::Errors::CommunicationsFailure, error
          end
        end

        [
          "Host key verification failed.",
          # A host that does not resolve, on macOS, Linux with glibc, and musl.
          "ssh: Could not resolve hostname example.org: nodename nor servname provided, or not known",
          "ssh: Could not resolve hostname example.org: Name or service not known",
          "ssh: Could not resolve hostname example.org: Name does not resolve",
          %(Couldn't open local file "/tmp/x" for writing: No such file or directory),
          "Invalid command."
        ].each do |output|
          it "does not tag: #{output}" do
            error = assert_raises IOStreams::Errors::CommunicationsFailure do
              new_path(url, username: "jack").send(:raise_failure, "Download", output)
            end

            refute_kind_of IOStreams::Errors::StorageError, error
          end
        end
      end

      describe "net-sftp failures" do
        let(:path) { new_path("sftp://example.org/data/a.csv", username: "jack") }

        # Minimal stand-in for Net::SFTP, whose session raises the SFTP status code.
        def with_failing_net_sftp(code, &)
          session = Object.new
          session.define_singleton_method(:stat!) { |_name| raise StubStatusException, code }
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |_hostname, _username, _options, &block| block.call(session) }

          StubNetSFTP.replace(stub_sftp, &)
        end

        # Returns [Exception] the failure raised by a request of the session.
        def session_failure(code)
          with_failing_net_sftp(code) do
            path.send(:with_net_sftp, "test") { |sftp| sftp.stat!("/data/a.csv") }
          end
        rescue StandardError => e
          e
        end

        [2, 10].each do |code|
          it "raises NotFound for a file that does not exist, with status #{code}" do
            error = session_failure(code)

            assert_kind_of IOStreams::Errors::NotFound, error
            assert_instance_of StubStatusException, error
            assert_equal "sftp://example.org/data/a.csv", error.display_name
          end

          it "#exist? is false for a file that does not exist, with status #{code}" do
            with_failing_net_sftp(code) { refute_predicate path, :exist? }
          end
        end

        it "raises PermissionDenied for a file that cannot be accessed" do
          error = session_failure(3)

          assert_kind_of IOStreams::Errors::PermissionDenied, error
          assert_instance_of StubStatusException, error
        end

        it "raises PermissionDenied when the user cannot log in" do
          require "net/ssh"
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |*| raise Net::SSH::AuthenticationFailed, "Authentication failed" }

          StubNetSFTP.replace(stub_sftp) do
            error = assert_raises(IOStreams::Errors::PermissionDenied) { path.exist? }

            assert_instance_of Net::SSH::AuthenticationFailed, error
            assert_equal "sftp://example.org/data/a.csv", error.display_name
          end
        end

        it "raises Unavailable when the connection is lost" do
          assert_kind_of IOStreams::Errors::Unavailable, session_failure(7)
        end

        it "raises Unavailable when the server disconnects" do
          require "net/ssh"
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |*| raise Net::SSH::Disconnect, "connection closed by remote host" }

          StubNetSFTP.replace(stub_sftp) do
            assert_raises(IOStreams::Errors::Unavailable) { path.exist? }
          end
        end

        it "does not raise Unavailable when the host does not resolve" do
          skip_without_resolution_error
          error     = resolution_error(Socket::EAI_NONAME)
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |*| raise error }

          StubNetSFTP.replace(stub_sftp) do
            raised = assert_raises(Socket::ResolutionError) { path.exist? }

            refute_kind_of IOStreams::Errors::StorageError, raised
          end
        end

        it "raises Unavailable when name resolution fails temporarily" do
          skip_without_resolution_error
          error     = resolution_error(Socket::EAI_AGAIN)
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |*| raise error }

          StubNetSFTP.replace(stub_sftp) do
            assert_raises(IOStreams::Errors::Unavailable) { path.exist? }
          end
        end

        it "raises Unavailable when the server cannot be reached" do
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |*| raise Errno::ECONNREFUSED, "connect(2)" }

          StubNetSFTP.replace(stub_sftp) do
            error = assert_raises(IOStreams::Errors::Unavailable) { path.exist? }

            assert_instance_of Errno::ECONNREFUSED, error
            assert_equal "sftp://example.org/data/a.csv", error.display_name
          end
        end

        # Bundler requires the version file of a gem from a `path:` or `git:` source as it evaluates its gemspec, which
        # defines the module `Net::SFTP`, but not the rest of the gem. Other tests load the gem, so the path connects in
        # a process of its own.
        it "loads net-sftp when only its version is loaded" do
          script = <<~RUBY
            require "net/sftp/version"
            require "iostreams"
            require "socket"
            server = TCPServer.new("127.0.0.1", 0)
            port   = server.addr[1]
            server.close
            begin
              IOStreams.path("sftp://127.0.0.1:\#{port}/a.csv", username: "jack").size
            rescue IOStreams::Errors::Unavailable => e
              print e.class
            end
          RUBY

          assert_equal ["Errno::ECONNREFUSED"], run_script(script)
        end

        it "does not tag a failure to connect that the block of #each_child raises" do
          session = StubSFTPSession.new(["a.csv"], root: nil, missing: false, unreadable: [])
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |*, &block| block.call(session) }
          directory = new_path("sftp://example.org/data", username: "jack")

          # The block cannot reach its own server, such as a database.
          failing = ->(_child, _attributes) { raise Errno::ECONNREFUSED, "database" }

          StubNetSFTP.replace(stub_sftp) do
            error = assert_raises(Errno::ECONNREFUSED) { directory.each_child(&failing) }

            refute_kind_of IOStreams::Errors::StorageError, error
          end
        end

        it "does not tag any other failure" do
          error = session_failure(4)

          assert_instance_of StubStatusException, error
          refute_kind_of IOStreams::Errors::StorageError, error
        end
      end

      describe "the password" do
        # Runs the block with a stand-in for sshpass, which records its arguments, the SSHPASS variable of its
        # environment and its input into files in the directory, and exits.
        def with_fake_sshpass
          Dir.mktmpdir("iostreams-sshpass") do |dir|
            script = File.join(dir, "sshpass")
            File.write(script, <<~SH)
              #!/bin/sh
              printf '%s\n' "$@" > "#{dir}/args"
              printf '%s' "${SSHPASS-unset}" > "#{dir}/env"
              cat > "#{dir}/stdin"
            SH
            File.chmod(0o700, script)
            original = IOStreams::Paths::SFTP.sshpass_bin
            begin
              IOStreams::Paths::SFTP.sshpass_bin = script
              yield(->(name) { File.binread(File.join(dir, name)) })
            ensure
              IOStreams::Paths::SFTP.sshpass_bin = original
            end
          end
        end

        # A password that sftp would run in the local shell, were it read as a batch command.
        let(:password) { "!touch pwned" }

        it "is supplied to sshpass in its environment when writing, and the input of sftp holds only batch commands" do
          path = new_path("sftp://example.org/data/file.csv", username: "jack", password: password)

          with_fake_sshpass do |recorded|
            path.write("data")

            assert_equal password, recorded["env"]
            args = recorded["args"].lines(chomp: true)

            assert_equal ["-e", IOStreams::Paths::SFTP.sftp_bin], args.first(2)
            refute(args.any? { |arg| arg.include?(password) })
            commands = recorded["stdin"].lines(chomp: true)

            assert_match(%r{\Aput ".*" "/data/file.csv"\z}, commands.first)
            assert_equal "bye", commands.last
            assert_equal 2, commands.size
          end
        end

        it "is supplied to sshpass in its environment when reading, without waiting for it to be read" do
          path = new_path("sftp://example.org/data/file.csv", username: "jack", password: password)

          with_fake_sshpass do |recorded|
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            path.read

            assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.5
            assert_equal password, recorded["env"]
            commands = recorded["stdin"].lines(chomp: true)

            assert_match(%r{\Aget "/data/file.csv" ".*"\z}, commands.first)
            assert_equal ["bye"], commands.drop(1)
            refute_includes recorded["stdin"], password
          end
        end

        it "is a password of any length, so none of it is left for sftp to read as a batch command" do
          password = "#{'x' * 39}!id"
          path     = new_path("sftp://example.org/data/file.csv", username: "jack", password: password)

          with_fake_sshpass do |recorded|
            path.write("data")

            assert_equal password, recorded["env"]
            refute_includes recorded["stdin"], "!id"
          end
        end

        it "is a password with a tab, or a number, as its text" do
          {"se\tcret" => "se\tcret", 123_456 => "123456"}.each_pair do |password, text|
            with_fake_sshpass do |recorded|
              new_path("sftp://example.org/data/file.csv", username: "jack", password: password).write("data")

              assert_equal text, recorded["env"]
            end
          end
        end

        it "raises for a line break or a NUL before reading or writing, without including the password" do
          ["secret\n!id", "secret\r", "se\0cret", "caf\xE9\n".b].each do |password|
            path = new_path("sftp://example.org/data/file.csv", username: "jack", password: password)

            with_fake_sshpass do |recorded|
              written = false
              [-> { path.read }, -> { path.writer { |_io| written = true } }].each do |action|
                error = assert_raises(ArgumentError, password.inspect) { action.call }

                assert_equal "Invalid SFTP password for the sftp program: it cannot contain a line break or a NUL",
                             error.message
              end
              refute written, "The block must not be called"
              assert_raises(Errno::ENOENT, "The sftp program must not be run") { recorded["args"] }
            end
          end
        end

        it "is not in the environment of sftp without a password" do
          path = new_path("sftp://example.org/data/file.csv", username: "jack")

          assert_equal({}, path.send(:sftp_env))
        end
      end

      describe "the wait settings, which have no effect" do
        %i[sshpass_wait_seconds before_password_wait_seconds].each do |name|
          it "reports that .#{name} and .#{name}= are deprecated, and keeps the value" do
            original = IOStreams::Paths::SFTP.instance_variable_get(:"@#{name}")
            begin
              pattern = /IOStreams: IOStreams::Paths::SFTP\.#{name}=? is deprecated and has no effect/
              assert_deprecated(pattern) { IOStreams::Paths::SFTP.public_send(:"#{name}=", 0) }

              assert_equal 0, assert_deprecated(pattern) { IOStreams::Paths::SFTP.public_send(name) }
            ensure
              IOStreams::Paths::SFTP.instance_variable_set(:"@#{name}", original)
            end
          end
        end
      end

      describe "writing" do
        # Runs the block with a stand-in for the sftp executable, returning the arguments and batch commands it received.
        def with_stub_sftp
          calls = []
          popen = lambda do |*args, &block|
            commands = StringIO.new
            calls << [args, commands]
            block.call(commands, StringIO.new(""), Struct.new(:value).new(Struct.new(:success?).new(true)))
          end
          Open3.stub(:popen2e, popen) { yield(calls) }
        end

        it "returns the result of the block" do
          path = new_path("sftp://example.org/data/file.csv", username: "jack")

          with_stub_sftp do
            assert_equal(:done, path.writer { |io| io.write("data") && :done })
          end
        end

        it "names a file that is not ASCII, or not valid UTF-8, by its bytes" do
          {
            "sftp://example.org/data/café.csv"    => %("/data/caf\xC3\xA9.csv").b,
            "sftp://example.org/data/caf%E9.csv"  => %("/data/caf\xE9.csv").b,
            %(sftp://example.org/data/a"b\\c.csv) => %("/data/a\\"b\\\\c.csv").b
          }.each_pair do |url, quoted|
            with_stub_sftp do |calls|
              new_path(url, username: "jack").write("data")

              command = calls.first.last.string.b.lines(chomp: true).find { |line| line.start_with?("put ") }

              assert command.end_with?(" #{quoted}".b), "#{url}: #{command.inspect}"
            end
          end
        end

        it "raises for a file name with a control character, since each sftp command is a line" do
          path = new_path("sftp://example.org/data/a%0Ab.csv", username: "jack")

          with_stub_sftp do |calls|
            error = assert_raises(ArgumentError) { path.write("data") }

            assert_includes error.message, "control character"
            assert_empty calls
          end
        end

        it "creates the directories of the file when requested" do
          path = new_path("sftp://example.org/data/in/file.csv", username: "jack")

          with_stub_sftp do |calls|
            path.mkpath.write("data")

            commands = calls.first.last.string.lines(chomp: true)

            assert_equal ['-mkdir "/data"', '-mkdir "/data/in"'], commands.first(2)
            assert_match(%r{\Aput ".*" "/data/in/file.csv"\z}, commands[2])
          end
        end

        it "creates the directories of a path joined to a directory" do
          directory = new_path("sftp://example.org/data/in", username: "jack").mkdir

          with_stub_sftp do |calls|
            directory.join("file.csv").write("data")

            assert_equal ['-mkdir "/data"', '-mkdir "/data/in"'], calls.first.last.string.lines(chomp: true).first(2)
          end
        end

        it "does not create directories unless requested" do
          path = new_path("sftp://example.org/data/in/file.csv", username: "jack")

          with_stub_sftp do |calls|
            path.write("data")

            refute_match(/mkdir/, calls.first.last.string)
          end
        end

        it "writes a path within the login directory relative to it" do
          path = new_path("sftp://example.org/~", username: "jack").join("in", "file.csv")

          with_stub_sftp do |calls|
            path.mkpath.write("data")

            commands = calls.first.last.string.lines(chomp: true)

            assert_equal "sftp://example.org/~/in/file.csv", path.to_s
            assert_equal '-mkdir "in"', commands.first
            assert_match(%r{\Aput ".*" "in/file.csv"\z}, commands[1])
          end
        end

        it "connects without a username" do
          path = new_path("sftp://example.org/data/file.csv")

          with_stub_sftp do |calls|
            path.write("data")

            assert_equal "example.org", calls.first.first.last
          end
        end

        it "connects with a username" do
          path = new_path("sftp://example.org/data/file.csv", username: "jack")

          with_stub_sftp do |calls|
            path.write("data")

            assert_equal "jack@example.org", calls.first.first.last
          end
        end

        it "is the target of a move, which creates its directories, without changing the target supplied" do
          Dir.mktmpdir do |dir|
            source = IOStreams.path(dir, "file.csv")
            source.write("data")
            target = new_path("sftp://example.org/data/in/file.csv", username: "jack")

            with_stub_sftp do |calls|
              assert_equal target, source.move_to(target)
              target.write("data")

              assert_match(%r{-mkdir "/data/in"}, calls.first.last.string)
              refute_match(/mkdir/, calls.last.last.string)
            end
            refute_predicate source, :exist?
          end
        end

        it "creates the directories of a frozen path, such as a root path, through the copy that #mkpath returns" do
          root = new_path("sftp://example.org/data/in/file.csv", username: "jack").freeze

          with_stub_sftp do |calls|
            root.mkpath.write("data")
            root.write("data")

            assert_match(%r{-mkdir "/data/in"}, calls.first.last.string)
            refute_match(/mkdir/, calls.last.last.string)
          end
        end
      end

      describe "#move_to" do
        # Runs the block with a stand-in for the sftp program, which succeeds, and for Net::SFTP, whose session deletes
        # the supplied files. Yields the session.
        def with_stub_sftp_and_net_sftp(files, &)
          session   = StubDeleteSession.new(files, [], nil)
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |*, &block| block.call(session) }
          status = Struct.new(:value).new(Struct.new(:success?).new(true))
          popen  = ->(*_args, &block) { block.call(StringIO.new, StringIO.new(""), status) }

          Open3.stub(:popen2e, popen) { StubNetSFTP.replace(stub_sftp) { yield(session) } }
        end

        it "raises ArgumentError for a target that is the same file, by any spelling, without connecting" do
          source = new_path("sftp://example.org/data/a.csv", username: "jack")

          Open3.stub(:popen2e, ->(*) { flunk "The sftp program must not be run" }) do
            [source, source.to_s, "sftp://EXAMPLE.org:22/data/./in/../a.csv", "sftp://jill@example.org//data/a.csv",
             "sftp://example.org/data/a%2Ecsv"].each do |target|
              error = assert_raises(ArgumentError, target.to_s) { source.move_to(target) }

              assert_includes error.message, "Cannot move sftp://example.org/data/a.csv onto itself"
            end
          end
        end

        it "raises ArgumentError for a target within the login directory of the same user, by any spelling" do
          source  = new_path("sftp://example.org/~/data/a.csv", username: "jack")
          targets = [new_path("sftp://jack@EXAMPLE.org:22/~/data/in/../a.csv"), new_path("sftp://example.org/~/data/./a.csv", username: "jack")]

          Open3.stub(:popen2e, ->(*) { flunk "The sftp program must not be run" }) do
            targets.each do |target|
              error = assert_raises(ArgumentError, target.to_s) { source.move_to(target) }

              assert_includes error.message, "Cannot move sftp://example.org/~/data/a.csv onto itself"
            end
          end
        end

        it "moves a file within the login directory to the same name for another user, whose login directory it is" do
          source = new_path("sftp://example.org/~/a.csv", username: "jack")
          target = new_path("sftp://example.org/~/a.csv", username: "jill")

          with_stub_sftp_and_net_sftp(["a.csv"]) do |session|
            assert_same target, source.move_to(target)
            assert_equal [[:remove, "a.csv"]], session.deleted
          end
        end
      end

      describe "#each_child" do
        # Minimal stand-in for Net::SFTP. Records the options supplied to `start`, and the directories listed.
        # Calls `on_start` with the arguments of `start`, while they are in use, such as a temp file that they name.
        def with_stub_net_sftp(names, root: nil, missing: false, unreadable: [], links: {}, on_start: nil)
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) do |hostname, username, options, &block|
            stub_sftp.instance_variable_set(:@started, [hostname, username, options])
            on_start&.call(hostname, username, options)
            session = StubSFTPSession.new(names, root: root, missing: missing, unreadable: unreadable, links: links)
            stub_sftp.instance_variable_set(:@listed, session.listed)
            stub_sftp.instance_variable_set(:@session, session)
            block.call(session)
          end

          StubNetSFTP.replace(stub_sftp) { yield(stub_sftp) }
        end

        it "shuts the session down when the block leaves early, since Net::SFTP.start would leave it open" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[a.csv b.csv]) do |stub_sftp|
            child, _attributes = path.each_child.first

            assert_equal "/data/a.csv", child.path
            assert stub_sftp.instance_variable_get(:@session).shut_down
          end
        end

        it "leaves the session for Net::SFTP.start to close when the block returns" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[a.csv b.csv]) do |stub_sftp|
            path.each_child { |_child| nil }

            refute stub_sftp.instance_variable_get(:@session).shut_down
          end
        end

        it "does not parse remote file names as part of a url" do
          path = new_path("sftp://example.org/data", username: "jack", password: "secret",
                                                       ssh_options: {"ServerAliveInterval" => 60})

          children = nil
          started  = []
          with_stub_net_sftp(["inbox/a+b.csv?acl=public-read", "inbox/c%41#d.csv"]) do |stub_sftp|
            children = path.each_child("**/*").to_a.map(&:first)
            # Each child connects with the credentials and options of the path.
            children.each do |child|
              assert_predicate child, :exist?
              started << stub_sftp.instance_variable_get(:@started)
            end
          end

          assert_equal ["/data/inbox/a+b.csv?acl=public-read", "/data/inbox/c%41#d.csv"], children.map(&:path)
          assert_equal "sftp://example.org/data/inbox/a+b.csv%3Facl=public-read", children.first.to_s
          assert_equal "sftp://example.org/data/inbox/c%2541%23d.csv", children.last.to_s
          assert_equal(children.map(&:path), children.map { |child| IOStreams.path(child.to_s).path })
          children.each do |child|
            assert_instance_of IOStreams::Paths::SFTP, child
            assert_equal({"ServerAliveInterval" => 60}, child.ssh_options)
          end
          assert_equal([["example.org", "jack", "secret"]] * 2, started.map { |host, user, options| [host, user, options[:password]] })
        end

        it "labels the names of remote files UTF-8" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(["café.csv".b]) do
            child = path.each_child.to_a.map(&:first).first

            assert_equal "/data/café.csv", child.path
            assert_equal Encoding::UTF_8, child.path.encoding
            assert_equal "sftp://example.org/data/café.csv", child.display_name
          end
        end

        it "keeps the bytes of a remote name that is not valid UTF-8" do
          skip "JRuby replaces each byte of a file name that is not valid UTF-8 with U+FFFD" if defined?(JRuby)

          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(["caf\xE9.txt".b]) do
            latin1 = path.each_child.to_a.map(&:first).first

            assert_equal Encoding::UTF_8, latin1.path.encoding
            assert_equal "/data/caf\xE9.txt".b, latin1.path.b
            assert_equal "sftp://example.org/data/caf\\xE9.txt", latin1.display_name
            assert_equal "sftp://example.org/data/archive/caf\\xE9.txt", latin1.directory.join("archive", latin1.basename).display_name
          end
        end

        it "lists the path's directory" do
          path = new_path("sftp://example.org/data/in", username: "jack")

          with_stub_net_sftp(["a.csv"]) do |stub_sftp|
            children = path.each_child.to_a.map(&:first)

            assert_equal ["/data/in"], stub_sftp.instance_variable_get(:@listed)
            assert_equal ["/data/in/a.csv"], children.map(&:path)
            assert_equal ["sftp://example.org/data/in/a.csv"], children.map(&:to_s)
          end
        end

        it "lists the root directory when the url has no path" do
          %w[sftp://example.org sftp://example.org/].each do |url|
            path = new_path(url, username: "jack")

            with_stub_net_sftp(["a.csv"]) do |stub_sftp|
              children = path.each_child.to_a.map(&:first)

              assert_equal ["/"], stub_sftp.instance_variable_get(:@listed)
              assert_equal ["/a.csv"], children.map(&:path)
              assert_equal ["sftp://example.org/a.csv"], children.map(&:to_s)
            end
          end
        end

        it "lists the login directory" do
          path = new_path("sftp://example.org/~", username: "jack")

          with_stub_net_sftp(["a.csv"]) do |stub_sftp|
            children = path.each_child.to_a.map(&:first)

            assert_equal ["."], stub_sftp.instance_variable_get(:@listed)
            assert_equal ["~/a.csv"], children.map(&:path)
            assert_equal ["sftp://example.org/~/a.csv"], children.map(&:to_s)
          end
        end

        it "lists a directory within the login directory" do
          path = new_path("sftp://example.org/~/data", username: "jack")

          with_stub_net_sftp(["a.csv"]) do |stub_sftp|
            children = path.each_child.to_a.map(&:first)

            assert_equal ["data"], stub_sftp.instance_variable_get(:@listed)
            assert_equal ["sftp://example.org/~/data/a.csv"], children.map(&:to_s)
          end
        end

        it "only lists the directories that the pattern can match within" do
          path  = new_path("sftp://example.org/data", username: "jack")
          names = %w[a.csv sub/b.csv sub/deeper/c.csv]

          {
            "*.csv"    => [%w[/data], %w[a.csv]],
            "*/*.csv"  => [%w[/data /data/sub], %w[sub/b.csv]],
            "sub/*"    => [%w[/data/sub], %w[sub/b.csv]],
            "**/*.csv" => [%w[/data /data/sub /data/sub/deeper], %w[a.csv sub/b.csv sub/deeper/c.csv]]
          }.each_pair do |pattern, (listed, expected)|
            with_stub_net_sftp(names, root: "/data") do |stub_sftp|
              children = path.children(pattern)

              assert_equal listed, stub_sftp.instance_variable_get(:@listed), pattern
              assert_equal(expected.map { |name| "/data/#{name}" }, children.map(&:path), pattern)
            end
          end
        end

        it "matches a pattern within the path even when it starts with the name of the path" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[a.csv data/inner.csv], root: "/data") do |stub_sftp|
            children = path.children("data/*.csv")

            assert_equal %w[/data/data], stub_sftp.instance_variable_get(:@listed)
            assert_equal %w[/data/data/inner.csv], children.map(&:path)
          end
        end

        it "treats a backslash as escaping the next character, like local paths" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[ab.csv], root: "/data") do
            assert_equal %w[/data/ab.csv], path.children("a\\b.csv").map(&:path)
          end
        end

        it "returns nothing when the directory does not exist" do
          with_stub_net_sftp(["a.csv"], missing: true) do
            assert_empty new_path("sftp://example.org/missing", username: "jack").children
          end
        end

        it "skips a sub-directory that cannot be read" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[a.csv locked/b.csv sub/c.csv], unreadable: ["locked"]) do
            assert_equal %w[/data/a.csv /data/sub/c.csv], path.children("**/*").map(&:path)
          end
        end

        it "is case-insensitive by default, for a pattern or an exact name" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[a.csv B.CSV], root: "/data") do
            assert_equal %w[/data/B.CSV /data/a.csv], path.children("*.csv").map(&:path)
            assert_equal %w[/data/a.csv], path.children("*.csv", case_sensitive: true).map(&:path)
            assert_equal %w[/data/a.csv], path.children("A.CSV").map(&:path)
            assert_empty path.children("A.CSV", case_sensitive: true)
          end
        end

        it "returns directories" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[a.csv sub/b.csv]) do
            assert_equal %w[/data/a.csv /data/sub], path.children(directories: true).map(&:path)
          end
        end

        it "returns a symbolic link by what it refers to, with its attributes, like a local path" do
          path  = new_path("sftp://example.org/data", username: "jack")
          links = {"link.csv" => "a.csv", "dangling.csv" => "missing.csv", "dir_link" => "sub"}

          with_stub_net_sftp(%w[a.csv sub/b.csv], root: "/data", links: links) do
            files = path.each_child("*").to_a.map { |child, attributes| [child.path, attributes] }

            assert_equal [["/data/a.csv", {size: 1}], ["/data/link.csv", {size: 1}]], files
            assert_includes path.children("*", directories: true).map(&:path), "/data/dir_link"
            assert_equal %w[/data/a.csv /data/link.csv /data/sub/b.csv], path.children("**/*").map(&:path)
          end
        end

        it "yields an exact name with its attributes, without listing its directory" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[a.csv], root: "/data") do |stub_sftp|
            children = path.each_child("a.csv").to_a

            assert_equal([["/data/a.csv", {size: 1}]], children.map { |child, attributes| [child.path, attributes] })
            assert_empty stub_sftp.instance_variable_get(:@listed)
          end
        end

        it "lists the directory of an exact name that is not found, to match it ignoring case" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(%w[a.csv sub/A.CSV], root: "/data") do |stub_sftp|
            children = path.each_child("sub/a.csv").to_a

            assert_equal([["/data/sub/A.CSV", {size: 1}]], children.map { |child, attributes| [child.path, attributes] })
            assert_equal ["/data/sub"], stub_sftp.instance_variable_get(:@listed)
          end
        end

        it "is listed by IOStreams.each_child, which takes the pattern from the path of the url" do
          {
            "sftp://[::1]:2222/data/*.csv"               => ["::1", nil, "sftp://[::1]:2222/data/a.csv"],
            "sftp://jack:p*ss@example.org/data/[ab].csv" => ["example.org", "jack", "sftp://example.org/data/a.csv"]
          }.each_pair do |url, (hostname, username, child)|
            with_stub_net_sftp(%w[a.csv b.txt], root: "/data") do |stub_sftp|
              children = []
              IOStreams.each_child(url) { |path, _attributes| children << path.to_s }

              assert_equal [child], children, url
              assert_equal [hostname, username], stub_sftp.instance_variable_get(:@started).first(2), url
            end
          end
        end

        it "keeps the port in the children" do
          path = new_path("sftp://example.org:2222/data", username: "jack")

          with_stub_net_sftp(["a.csv"]) do
            child = path.each_child.to_a.first.first

            assert_equal 2222, child.port
            assert_equal "sftp://example.org:2222/data/a.csv", child.to_s
          end
        end

        it "requires a known host key" do
          path = new_path(url, username: "jack", password: "secret")

          with_stub_net_sftp([]) do |stub_sftp|
            path.each_child.to_a
            _hostname, _username, options = stub_sftp.instance_variable_get(:@started)

            assert_equal :always, options[:verify_host_key]
          end
        end

        # Returns [Hash] the options that #each_child supplied to Net::SFTP.start, and the contents of the
        # known hosts file at that time, since it is a temp file that is deleted afterwards.
        def net_ssh_options(path)
          known_hosts = nil
          options     = nil
          on_start    = lambda do |_hostname, _username, opts|
            options = opts
            file    = opts[:user_known_hosts_file]&.first
            known_hosts = File.read(file) if file&.include?("iostreams-sftp-known-hosts")
          end
          with_stub_net_sftp([], on_start: on_start) { path.each_child.to_a }
          [options, known_hosts]
        end

        it "supplies only options that net-ssh accepts" do
          require "net/ssh"
          path = new_path(url, username: "jack", password: "secret",
                                     ssh_options: {"HostKey" => "host-key", "IdentityKey" => "key", "LogLevel" => "DEBUG"})
          options, = net_ssh_options(path)

          assert_empty options.keys - Net::SSH::VALID_OPTIONS
        end

        it "uses HostKey as the known hosts file" do
          path                 = new_path(url, username: "jack", ssh_options: {"HostKey" => "[example.org]:22 ssh-ed25519 AAAA"})
          options, known_hosts = net_ssh_options(path)

          assert_equal "[example.org]:22 ssh-ed25519 AAAA", known_hosts
          assert_equal :always, options[:verify_host_key]
        end

        it "uses HostKey instead of UserKnownHostsFile" do
          path                 = new_path(url, username:    "jack",
                                               ssh_options: {"HostKey" => "host-key", "UserKnownHostsFile" => "/known_hosts"})
          options, known_hosts = net_ssh_options(path)

          assert_equal "host-key", known_hosts
          refute_includes options[:user_known_hosts_file], "/known_hosts"
        end

        it "uses UserKnownHostsFile" do
          path = new_path(url, username: "jack", ssh_options: {"UserKnownHostsFile" => "/a/known_hosts /b/known_hosts"})
          options, = net_ssh_options(path)

          assert_equal ["/a/known_hosts", "/b/known_hosts"], options[:user_known_hosts_file]
        end

        it "uses only the supplied identity" do
          path = new_path(url, username: "jack", ssh_options: {"IdentityKey" => "private-key"})
          options, = net_ssh_options(path)

          assert_equal ["private-key"], options[:key_data]
          assert options[:keys_only]
          assert_equal %w[publickey], options[:auth_methods]
        end

        it "uses the identity file" do
          path = new_path(url, username: "jack", ssh_options: {"IdentityFile" => "~/.ssh/private_key"})
          options, = net_ssh_options(path)

          assert_equal ["~/.ssh/private_key"], options[:keys]
          assert options[:keys_only]
        end

        it "uses only the password when one is supplied" do
          options, = net_ssh_options(new_path(url, username: "jack", password: "secret"))

          assert_equal "secret", options[:password]
          assert_equal %w[password keyboard-interactive], options[:auth_methods]
          assert options[:non_interactive]
        end

        it "translates the remaining supported options" do
          path = new_path(url, username: "jack", ssh_options: {
                            "StrictHostKeyChecking" => "accept-new", "ConnectTimeout" => "10",
                                  "ServerAliveInterval" => 60, "ServerAliveCountMax" => "3", "LogLevel" => "ERROR"
                          })
          options, = net_ssh_options(path)

          assert_equal :accept_new, options[:verify_host_key]
          assert_equal 10, options[:timeout]
          assert options[:keepalive]
          assert_equal 60, options[:keepalive_interval]
          assert_equal 3, options[:keepalive_maxcount]
          assert_equal :error, options[:verbose]
        end

        it "rejects an ssh option that net-ssh does not support" do
          path = new_path(url, username: "jack", ssh_options: {"Compression" => "yes"})

          error = assert_raises(ArgumentError) { net_ssh_options(path) }
          assert_includes error.message, "does not support the ssh option \"Compression\""
        end

        it "rejects an invalid StrictHostKeyChecking value" do
          path = new_path(url, username: "jack", ssh_options: {"StrictHostKeyChecking" => "maybe"})

          assert_raises(ArgumentError) { net_ssh_options(path) }
        end
      end

      describe "entries of a hostile server" do
        # The entries of each directory: `.` and `..`, as every server lists them, ordinary names, some hidden, and names
        # that are not within the directory, or are not one name, which a hostile server can list.
        let(:directories) do
          {
            "/data"     => [
              [".", :directory], ["..", :directory], ["a.csv", :file], [".hidden.csv", :file], ["..dots.csv", :file],
              ["sub", :directory], ["../outside.csv", :file], ["a/b", :file], ["", :file], ["x\0y", :file],
              ["../../etc", :directory]
            ],
            "/data/sub" => [[".", :directory], ["..", :directory], ["b.csv", :file], ["../../escaped.csv", :file]]
          }
        end
        let(:path) { new_path("sftp://example.org/data", username: "jack") }

        def with_listing_session
          session   = StubListingSession.new(directories)
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |*, &block| block.call(session) }

          StubNetSFTP.replace(stub_sftp) { yield(session) }
        end

        it "lists only the children within the directory, with hidden: true" do
          with_listing_session do
            assert_equal %w[/data/..dots.csv /data/.hidden.csv /data/a.csv /data/sub/b.csv],
                         path.children("**/*", hidden: true).map(&:path).sort
            assert_equal %w[/data/..dots.csv /data/.hidden.csv /data/a.csv /data/sub],
                         path.children("*", hidden: true, directories: true).map(&:path).sort
          end
        end

        it "names each child within the directory" do
          with_listing_session do
            names = path.children("**/*", hidden: true, directories: true).map { |child| child.relative_path_from(path) }

            assert_equal %w[..dots.csv .hidden.csv a.csv sub sub/b.csv], names.sort
          end
        end

        it "logs each entry that it skips, but not . and .." do
          output   = StringIO.new
          original = IOStreams.logger
          IOStreams.logger = Logger.new(output, level: :warn)
          with_listing_session { path.children("**/*", hidden: true) }

          ['"../outside.csv"', '"a/b"', '""', '"x\\u0000y"', '"../../etc"'].each do |name|
            assert_includes output.string, "Skipping the entry #{name} that the SFTP server listed in \"/data\""
          end
          assert_includes output.string, 'Skipping the entry "../../escaped.csv" that the SFTP server listed in "/data/sub"'
          refute_includes output.string, 'Skipping the entry "."'
          refute_includes output.string, 'Skipping the entry ".."'
        ensure
          IOStreams.logger = original
        end

        it "deletes only the entries within the directory with #delete_all, and raises naming those it left" do
          with_listing_session do |session|
            error = assert_raises(IOStreams::Errors::AccessDenied) { path.delete_all }

            refute_kind_of IOStreams::Errors::StorageError, error
            assert_equal "Access denied to delete all of sftp://example.org/data: the SFTP server listed entries that " \
                         "are not the names of files or directories within their directories, which were left with the " \
                         'directories that hold them: "../../escaped.csv" in "/data/sub", "../outside.csv" in "/data", ' \
                         '"a/b" in "/data", "" in "/data", "x\u0000y" in "/data", "../../etc" in "/data"',
                         error.message
            # Neither directory is empty, so neither is removed.
            assert_equal [
              [:remove, "/data/a.csv"], [:remove, "/data/.hidden.csv"], [:remove, "/data/..dots.csv"],
              [:remove, "/data/sub/b.csv"]
            ], session.deleted
          end
        end

        it "removes a directory with #delete_all once the server lists only names within it, and . and .." do
          directories.replace("/data" => [[".", :directory], ["..", :directory], ["a.csv", :file]])
          with_listing_session do |session|
            assert_same path, path.delete_all
            assert_equal [[:remove, "/data/a.csv"], [:rmdir, "/data"]], session.deleted
          end
        end
      end

      describe "reading a range" do
        let(:files) { {} }
        let(:session) { StubRangeSession.new(files) }

        # Replaces Net::SFTP with a stand-in whose session reads the files, while each test runs.
        before do
          session = self.session
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |_hostname, _username, _options, &block| block.call(session) }
          @original_sftp = Net.send(:remove_const, :SFTP) if defined?(Net::SFTP)
          Net.const_set(:SFTP, stub_sftp)
        end

        after do
          Net.send(:remove_const, :SFTP)
          Net.const_set(:SFTP, @original_sftp) if @original_sftp
        end

        def range_path(data)
          name        = "/data/file#{files.size}.bin"
          files[name] = data
          new_path("sftp://example.org#{name}", username: "jack")
        end

        let(:missing_range_path) { new_path("sftp://example.org/data/missing.bin", username: "jack") }

        include RangeCases

        it "reads only the bytes of the range, up to 64 KiB with each request, and closes the file" do
          path = range_path(Random.new(42).bytes(200_000))

          assert_equal files.values.first.byteslice(10, 150_000), path.read(range: 10...150_010)
          assert_equal [[:open, "/data/file0.bin", "r"], [:read, 10, 65_536], [:read, 65_546, 65_536],
                        [:read, 131_082, 18_928], [:close, "/data/file0.bin"]], session.requests
        end

        describe "a server that returns fewer bytes than requested" do
          let(:session) { StubRangeSession.new(files, limit: 3) }

          it "reads again from where the server stopped" do
            files["/data/a.bin"] = "0123456789"
            path = new_path("sftp://example.org/data/a.bin", username: "jack")

            assert_equal "2345678", path.read(range: 2..8)
            assert_equal([[:read, 2, 7], [:read, 5, 4], [:read, 8, 1]], session.requests.select { |request| request.first == :read })
          end
        end

        it "reads a range within the login directory" do
          files["data/a.bin"] = "0123456789"

          assert_equal "345", new_path("sftp://example.org/~/data/a.bin", username: "jack").read(range: 3..5)
        end

        it "knows the size of the file, for the ranges that a stream format asks for in turn" do
          path = range_path("0123456789")
          read = path.send(:open_ranges) { |source| [source.size, source.read(IOStreams::ByteRange.new(8))] }

          assert_equal [10, "89"], read
        end

        describe "a server that refuses each read" do
          let(:session) { StubRangeSession.new(files, error: 3) }

          it "tags the failure of a read as a failure of the path" do
            files["/data/a.bin"] = "0123456789"
            path  = new_path("sftp://example.org/data/a.bin", username: "jack")
            error = assert_raises(IOStreams::Errors::PermissionDenied) { path.read(range: 0..3) }

            assert_instance_of StubStatusException, error
            assert_equal "sftp://example.org/data/a.bin", error.display_name
          end
        end

        it "raises what the block raises as it is, rather than as a failure of the path" do
          path  = range_path("0123456789")
          error = assert_raises(StubStatusException) { path.reader(range: 0..3) { |_io| raise StubStatusException, 2 } }

          refute_kind_of IOStreams::Errors::NotFound, error
        end

        it "raises ArgumentError for an ssh option that net-sftp does not support, before it connects" do
          path  = new_path("sftp://example.org/data/a.bin", username: "jack", ssh_options: {"ProxyCommand" => "nc %h %p"})
          error = assert_raises(ArgumentError) { path.read(range: 0..3) }

          assert_includes error.message, "does not support the ssh option \"ProxyCommand\""
          assert_empty session.requests
        end
      end

      describe "#delete" do
        # Minimal stand-in for Net::SFTP, with a session that holds the supplied remote files and directories.
        def with_stub_net_sftp(files: [], directories: [], error: nil)
          session = StubDeleteSession.new(files, directories, error)
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |_hostname, _username, _options, &block| block.call(session) }

          StubNetSFTP.replace(stub_sftp) { yield(session) }
        end

        it "removes a file" do
          path = new_path("sftp://example.org/data/a.csv", username: "jack")

          with_stub_net_sftp(files: ["/data/a.csv"]) do |session|
            assert_same path, path.delete
            assert_equal [[:remove, "/data/a.csv"]], session.deleted
          end
        end

        it "removes a directory" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(directories: ["/data"]) do |session|
            path.delete

            assert_equal [[:rmdir, "/data"]], session.deleted
          end
        end

        it "removes a file within the login directory" do
          path = new_path("sftp://example.org/~/a.csv", username: "jack")

          with_stub_net_sftp(files: ["a.csv"]) do |session|
            path.delete

            assert_equal [[:remove, "a.csv"]], session.deleted
          end
        end

        it "does not raise when the file does not exist" do
          path = new_path("sftp://example.org/data/a.csv", username: "jack")

          with_stub_net_sftp do |session|
            assert_same path, path.delete
            assert_empty session.deleted
          end
        end

        it "raises any other failure" do
          path = new_path("sftp://example.org/data/a.csv", username: "jack")

          with_stub_net_sftp(files: ["/data/a.csv"], error: 3) do
            error = assert_raises(StubStatusException) { path.delete }

            assert_equal 3, error.code
          end
        end
      end

      describe "#delete_all" do
        def with_stub_net_sftp(files: [], directories: [], error: nil)
          session = StubDeleteSession.new(files, directories, error)
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |_hostname, _username, _options, &block| block.call(session) }

          StubNetSFTP.replace(stub_sftp) { yield(session) }
        end

        it "removes a directory and everything within it, deepest first" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp(files: ["/data/a.csv", "/data/sub/b.csv"], directories: ["/data", "/data/sub"]) do |session|
            assert_same path, path.delete_all
            assert_equal [[:remove, "/data/a.csv"], [:remove, "/data/sub/b.csv"], [:rmdir, "/data/sub"], [:rmdir, "/data"]],
                         session.deleted
          end
        end

        it "removes a file" do
          path = new_path("sftp://example.org/data/a.csv", username: "jack")

          with_stub_net_sftp(files: ["/data/a.csv"]) do |session|
            path.delete_all

            assert_equal [[:remove, "/data/a.csv"]], session.deleted
          end
        end

        it "does not raise when the path does not exist" do
          path = new_path("sftp://example.org/data", username: "jack")

          with_stub_net_sftp do |session|
            assert_same path, path.delete_all
            assert_empty session.deleted
          end
        end
      end

      describe "file and directory predicates" do
        def with_stub_net_sftp(&)
          session = StubStatSession.new(
            {"/data/a.csv" => 5, "/data/empty.csv" => 0, "a.csv" => 3},
            {"/data" => %w[a.csv empty.csv], "/data/empty" => [], "." => %w[a.csv]}
          )
          stub_sftp = Module.new
          stub_sftp.const_set(:StatusException, StubStatusException)
          stub_sftp.define_singleton_method(:start) { |_hostname, _username, _options, &block| block.call(session) }

          StubNetSFTP.replace(stub_sftp, &)
        end

        def path(name)
          new_path("sftp://example.org#{name}", username: "jack")
        end

        it "#exist?" do
          with_stub_net_sftp do
            assert_predicate path("/data/a.csv"), :exist?
            assert_predicate path("/data"), :exist?
            refute_predicate path("/data/missing.csv"), :exist?
          end
        end

        it "#mtime" do
          with_stub_net_sftp do
            assert_equal Time.at(1_791_000_000), path("/data/a.csv").mtime
          end
        end

        it "#size" do
          with_stub_net_sftp do
            assert_equal 5, path("/data/a.csv").size
            assert_equal 3, path("/~/a.csv").size
            assert_raises(IOStreams::Errors::NotFound) { path("/data/missing.csv").size }
          end
        end

        it "#size?" do
          with_stub_net_sftp do
            assert_equal 5, path("/data/a.csv").size?
            assert_nil path("/data/empty.csv").size?
            assert_nil path("/data/missing.csv").size?
          end
        end

        it "#file?" do
          with_stub_net_sftp do
            assert_predicate path("/data/a.csv"), :file?
            refute_predicate path("/data"), :file?
            refute_predicate path("/data/missing.csv"), :file?
          end
        end

        it "#directory?" do
          with_stub_net_sftp do
            assert_predicate path("/data"), :directory?
            assert_predicate path("/~"), :directory?
            refute_predicate path("/data/a.csv"), :directory?
            refute_predicate path("/data/missing"), :directory?
          end
        end

        it "#empty?" do
          with_stub_net_sftp do
            assert_predicate path("/data/empty.csv"), :empty?
            assert_predicate path("/data/empty"), :empty?
            refute_predicate path("/data/a.csv"), :empty?
            refute_predicate path("/data"), :empty?
            refute_predicate path("/~"), :empty?
            refute_predicate path("/data/missing"), :empty?
          end
        end
      end

      describe "the LogLevel of the sftp program" do
        it "defaults to INFO without a logger" do
          path = new_path(url, username: "jack", password: "secret")

          with_io_streams_logger(nil) do
            assert_includes path.send(:sftp_args, {}), "-oLogLevel=INFO"
          end
        end

        it "maps the levels of IOStreams.logger to sftp log levels" do
          path = new_path(url, username: "jack", password: "secret")
          {trace: "DEBUG3", warn: "ERROR", debug: "debug", info: "info", error: "error"}.each_pair do |level, expected|
            with_io_streams_logger(logger_stub(level)) do
              assert_includes path.send(:sftp_args, {}), "-oLogLevel=#{expected}", "level #{level.inspect}"
            end
          end
        end

        it "is the LogLevel ssh option when it is supplied" do
          path = new_path(url, username: "jack", ssh_options: {"LogLevel" => "QUIET"})

          assert_equal ["-oLogLevel=QUIET"], path.send(:sftp_args, path.ssh_options).grep(/LogLevel/)
        end
      end

      def with_io_streams_logger(logger)
        original           = IOStreams.logger
        IOStreams.logger   = logger
        yield
      ensure
        IOStreams.logger = original
      end
    end
  end
end
