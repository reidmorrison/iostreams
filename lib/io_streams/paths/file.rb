# frozen_string_literal: true

require "fileutils"

module IOStreams
  module Paths
    class File < IOStreams::Path
      attr_accessor :create_path

      # A file name within the home directory, `~` or starting with `~/`, rather than `~user` or `~$Book1.xlsx`.
      HOME_DIRECTORY = %r{\A~(?:/|\z)}

      # Parameters:
      #   file_name [String]
      #     The name of the file, relative to the current directory unless it starts with `/`.
      #     A name of `~`, or starting with `~/`, is within the current user's home directory, as with
      #     `sftp://hostname/~/a.txt` for the login directory, so that a configured path can change between
      #     local files and SFTP without changing the code. Use `./~` for a directory called `~` in the current directory.
      #     Or a `file://` url, which is always absolute: `file:///home/user/a.txt`, or `file://localhost/home/user/a.txt`.
      #     A `file://` url can also start with `~` for the home directory, such as `file://~/a.txt` or `file:///~/a.txt`.
      #     Characters in the url such as a space, `?` or `#` must be percent-encoded, for example `%20`.
      def initialize(file_name, create_path: true)
        @create_path = create_path
        file_name    = file_name.to_s
        url          = Utils.matchable(file_name).match?(%r{\Afile://}i)
        super(url ? self.class.path_from_url(file_name) : self.class.home_path(file_name))
      end

      # Returns [String] the absolute path of a `file://` url.
      def self.path_from_url(url)
        host, separator, path = url[7..].partition("/")
        path                  = "" if separator.empty?
        # `file://~/a.txt` is not a standard file url, since `~` is the host, but it is the same as `file:///~/a.txt`.
        if host == "~"
          host = ""
          path = "~/#{path}"
        end
        unless host.empty? || host.casecmp?("localhost")
          raise(ArgumentError,
                "Invalid file url #{url.inspect}: a file url is absolute, such as 'file:///home/user/a.txt', " \
                "or within the home directory, such as 'file://~/a.txt'. " \
                "Supply a relative path without 'file://', such as 'a.txt'.")
        end
        # A name that is not valid UTF-8 is matched and decoded by its bytes, see `IOStreams::Utils.matchable`.
        bytes = Utils.matchable(path)
        if bytes.match?(/[?#]/)
          raise(ArgumentError, "Invalid file url #{url.inspect}: percent-encode '?' as '%3F' and '#' as '%23'.")
        end

        name = ::URI.decode_uri_component(bytes).force_encoding(url.encoding)
        bytes.match?(HOME_DIRECTORY) ? home_path(name) : "/#{name}"
      end

      # Returns [String] the file name with a leading `~` replaced by the home directory, or the file name unchanged.
      def self.home_path(file_name)
        return file_name unless Utils.matchable(file_name).match?(HOME_DIRECTORY)

        home = "#{Dir.home}/#{file_name.delete_prefix('~').delete_prefix('/')}".chomp("/")
        if ::File.directory?("~")
          IOStreams.logger&.warn(
            "#{file_name} is within the home directory: #{home}. " \
            "Use ./#{file_name} for the directory called ~ in the current directory: #{Dir.pwd}"
          )
        end
        home
      end

      # Yields Paths within the current path.
      #
      # Examples:
      #
      # # Case Insensitive file name lookup:
      # IOStreams.path("ruby").each_child("r*.md") { |path| puts path }
      #
      # # Case Sensitive file name lookup:
      # IOStreams.path("ruby").each_child("R*.md", case_sensitive: true) { |path| puts path }
      #
      # # Also return the names of directories found during the search:
      # IOStreams.path("ruby").each_child("R*.md", directories: true) { |path| puts path }
      #
      # # Case Insensitive recursive file name lookup:
      # IOStreams.path("ruby").each_child("**/*.md") { |path| puts path }
      #
      # Parameters:
      #   pattern [String]
      #     The pattern is not a regexp, it is a string that may contain the following metacharacters:
      #     `*`      Matches all regular files.
      #     `c*`     Matches all regular files beginning with `c`.
      #     `*c`     Matches all regular files ending with `c`.
      #     `*c*`    Matches all regular files that have `c` in them.
      #
      #     `**`     Matches recursively into subdirectories.
      #
      #     `?`      Matches any one character.
      #
      #     `[set]`  Matches any one character in the supplied `set`.
      #     `[^set]` Does not matches any one character in the supplied `set`.
      #
      #     `\`      Escapes the next metacharacter.
      #
      #     `{a,b}`  Matches on either pattern `a` or pattern `b`.
      #
      #   case_sensitive [true|false]
      #     Whether the pattern is case-sensitive.
      #
      #   directories [true|false]
      #     Whether to yield directory names.
      #
      #   hidden [true|false]
      #     Whether to yield hidden paths.
      #
      # Examples:
      #
      # Pattern:    File name:       match?   Reason                        Options
      # =========== ================ ======   ============================= ===========================
      # "cat"       "cat"            true     # Match entire string
      # "cat"       "category"       false    # Only match partial string
      #
      # "c{at,ub}s" "cats"           true     # { } is supported
      #
      # "c?t"       "cat"            true     # "?" match only 1 character
      # "c??t"      "cat"            false    # ditto
      # "c*"        "cats"           true     # "*" match 0 or more characters
      # "c*t"       "c/a/b/t"        true     # ditto
      # "ca[a-z]"   "cat"            true     # inclusive bracket expression
      # "ca[^t]"    "cat"            false    # exclusive bracket expression ("^" or "!")
      #
      # "cat"       "CAT"            false    # case sensitive              {case_sensitive: false}
      # "cat"       "CAT"            true     # case insensitive
      #
      # "\?"        "?"              true     # escaped wildcard becomes ordinary
      # "\a"        "a"              true     # escaped ordinary remains ordinary
      # "[\?]"      "?"              true     # can escape inside bracket expression
      #
      # "*"         ".profile"       false    # wildcard doesn't match leading period by default
      # "*"         ".profile"       true     # unless hidden is enabled    {hidden: true}
      # ".*"        ".profile"       true     # leading period is explicit
      #
      # "**/*.rb"   "main.rb"        false
      # "**/*.rb"   "./main.rb"      false
      # "**/*.rb"   "lib/song.rb"    true
      # "**.rb"     "main.rb"        true
      # "**.rb"     "./main.rb"      false
      # "**.rb"     "lib/song.rb"    true
      # "*"         "dave/.profile"  true
      def each_child(pattern = "*", case_sensitive: false, directories: false, hidden: false)
        unless block_given?
          return to_enum(__method__, pattern,
                         case_sensitive: case_sensitive, directories: directories, hidden: hidden)
        end

        authorize!

        # A name without pattern characters is also matched within its directory, so that `case_sensitive` applies.
        matcher   = Matcher.new(pattern, case_sensitive: case_sensitive, hidden: hidden)
        directory = local_directory(matcher.directory)
        return unless listable?(directory || ".")

        # `Dir.glob` ignores FNM_CASEFOLD on a case-sensitive file system, such as on Linux, so it lists every
        # candidate and the matcher matches the pattern. The directory is supplied as `base`, so that
        # characters such as `[` in its name are not pattern characters.
        glob_flags = matcher.hidden? ? ::File::FNM_DOTMATCH : 0
        candidates = Dir.glob(candidate_pattern(matcher.depth), glob_flags, base: directory)
        # A name that is not valid UTF-8, such as one written in Latin-1, is listed too, see `IOStreams::Utils.matchable`.
        # With FNM_DOTMATCH a wildcard also matches the `.` that `Dir.glob` lists in each directory, such as `./a` for
        # `*/*`, which is not a child at that depth, and is skipped, as SFTP never lists it, see
        # `IOStreams::Utils::PathName.element?`.
        results    = candidates.filter_map do |name|
          next if !name.b.split("/").all? { |element| Utils::PathName.element?(element) } || !matcher.match?(name)

          full_name = directory ? Utils::PathName.join(directory, name) : name
          # A child of the current directory called `~` is not the home directory.
          Utils.matchable(full_name).match?(HOME_DIRECTORY) ? "./#{full_name}" : full_name
        end

        results.each do |full_path|
          next if !directories && ::File.directory?(full_path)

          child = self.class.new(full_path, create_path: create_path)
          yield(child) if allowed_child?(child)
        end
        nil
      end

      # Moves this file to the `target_path`, renaming it, or copying it when the target is on another file system, and
      # then deleting it, or deleting the copy when it cannot, see `IOStreams::Path#move_to`.
      #
      # Raises ArgumentError when the target is the same file, see #same_location?, or is a directory, since another
      # path cannot move a file onto a directory either.
      def move_to(target_path)
        target = to_stream(target_path)
        return super(target) unless target.is_a?(self.class)

        authorize!
        target.authorize!
        reject_move_onto_itself!(target)
        if ::File.directory?(target.path)
          raise(ArgumentError, "Cannot move #{display_name} onto the directory #{target.display_name}: supply the name " \
                               "of the file within it, such as #{target.join(basename).display_name}")
        end

        target.mkpath
        # The target failed when its directory cannot be written to, otherwise this file did.
        failed = ::File.writable?(Utils::PathName.dirname(target.to_s)) ? self : target
        begin
          tag_failure(failed) { ::File.rename(path, target.to_s) }
        rescue Errno::EXDEV
          # The target is on another file system, so the file is copied, and then deleted, or the copy is deleted when it
          # cannot be, see IOStreams::Path#delete_after_move.
          copy_across_file_systems(target)
          delete_after_move(target)
        end
        target
      end

      def mkpath
        authorize!
        dir = Utils::PathName.dirname(path)
        tag_failure { FileUtils.mkdir_p(dir) }
        self
      end

      def mkdir
        authorize!
        tag_failure { FileUtils.mkdir_p(path) }
        self
      end

      def exist?
        authorize!
        ::File.exist?(path)
      end

      def size
        authorize!
        tag_failure { ::File.size(path) }
      end

      def mtime
        authorize!
        tag_failure { ::File.mtime(path) }
      end

      def size?
        authorize!
        ::File.size?(path)
      end

      def file?
        authorize!
        ::File.file?(path)
      end

      def directory?
        authorize!
        ::File.directory?(path)
      end

      def empty?
        authorize!
        tag_failure { ::File.directory?(path) ? Dir.empty?(path) : ::File.empty?(path) }
      end

      # A symbolic link is deleted, rather than what it refers to, including one that refers to nothing.
      def delete
        authorize!
        status = link_status
        tag_failure { status.directory? ? Dir.delete(path) : ::File.unlink(path) } if status
        self
      end

      # A symbolic link is deleted, rather than what it refers to, and the links within a directory are not followed.
      def delete_all
        authorize!
        status = link_status
        tag_failure { status.directory? ? FileUtils.remove_dir(path) : ::File.unlink(path) } if status
        self
      end

      # Returns the real path by stripping `.`, `..` and expands any symlinks.
      # Returns [IOStreams::Paths::File] a copy of this path with `.`, `..` and symbolic links resolved.
      # The copy keeps its streams, options and `create_path`, since it is the same file.
      def realpath
        authorize!
        real      = dup
        real.path = tag_failure { ::File.realpath(path) }
        real
      end

      protected

      # Returns [Hash] `create_path: false` when it was set, see `IOStreams::Path#stored_arguments`.
      def stored_arguments
        create_path ? {} : {create_path: false}
      end

      # Returns [String] the name of the file, which identifies it, see `IOStreams::Path#identity`, as it is written,
      # as `Pathname#==` compares it: a relative name is not its absolute name, and the case of each letter counts, even
      # on a file system that ignores it, such as on macOS, since only the file system knows whether it does.
      # A `file://` url, or a name within the home directory, `~`, is already its absolute name.
      def identity
        path
      end

      # Returns [true|false] whether the other path is the same file, see `IOStreams::Path#same_location?`, also by
      # another name, such as a relative name, one with `.` or `..`, or a symbolic link to it, when both exist.
      def same_location?(other)
        super || (other.instance_of?(self.class) && ::File.identical?(path, other.path))
      end

      private

      # Copies this file to the supplied target on another file system, keeping its permissions and times, as a rename
      # keeps them. The file is copied to a hidden file in the target's directory, which is then renamed onto the target,
      # so that a copy that fails, such as when that file system is full, leaves no partial file at the target, and keeps
      # a file that was already there.
      def copy_across_file_systems(target)
        temp_name = Utils::PathName.join(
          Utils::PathName.dirname(target.to_s), ".iostreams-move-#{Random.urandom(8).unpack1('H*')}"
        )
        tag_failure(target) do
          FileUtils.copy_entry(path, temp_name, true)
          ::File.rename(temp_name, target.to_s)
        ensure
          # Once renamed, there is no file of this name left to delete.
          ::FileUtils.rm_f(temp_name)
        end
      end

      # Returns [Module] the kind of failure that an exception raised by the file system means,
      # see `IOStreams::Path#failure_kind`.
      #
      # A file below another file, such as `a.csv/b.csv`, is not found, as on SFTP and S3.
      def failure_kind(exception)
        case exception
        when Errno::ENOENT, Errno::ENOTDIR
          Errors::NotFound
        when Errno::EACCES, Errno::EPERM
          Errors::PermissionDenied
        end
      end

      # Returns [String] the supplied directory within this path, see `IOStreams::Paths::Matcher#directory`,
      # or nil for the current directory.
      def local_directory(directory)
        return (path unless path.empty?) if directory.empty?

        path.empty? ? directory : Utils::PathName.join(path, directory)
      end

      # Returns [true|false] whether the directory exists, so that it can be listed: false when it does not exist, or
      # is a file, as on SFTP and S3.
      #
      # Raises [Errno::EACCES] tagged as `IOStreams::Errors::PermissionDenied` when it cannot be read, as SFTP does,
      # rather than list nothing, as `Dir.glob` does. A directory within it that cannot be read is still skipped.
      def listable?(directory)
        tag_failure { Dir.open(directory).close }
        true
      rescue Errno::ENOENT, Errno::ENOTDIR
        false
      end

      # Returns [String] a pattern for `Dir.glob` that lists every file within the depth that a pattern can match,
      # see `IOStreams::Paths::Matcher#depth`.
      def candidate_pattern(depth)
        depth.nil? ? "**/*" : Array.new(depth + 1, "*").join("/")
      end

      # Returns [String] the real path of this file, following any symbolic links, which is compared
      # against the allowed paths.
      #
      # The part of the path that does not exist yet, for example a file that is about to be written,
      # is appended to the real path of the part that does exist. It cannot contain `.` or `..`, since
      # what they refer to depends on directories that have not been created yet.
      def allowed_location
        existing = ::File.absolute_path?(path) ? path : Utils::PathName.join(Dir.pwd, path)
        missing  = []
        until present?(existing)
          parent = Utils::PathName.dirname(existing)
          break if parent == existing

          missing.unshift(Utils::PathName.basename(existing))
          existing = parent
        end

        if missing.intersect?([".", ".."])
          raise(Errors::AccessDenied, "Access denied to #{path}: '.' and '..' are not allowed after a missing directory")
        end

        Utils::PathName.join(::File.realpath(existing), *missing)
      rescue SystemCallError => e
        raise(Errors::AccessDenied, "Access denied to #{path}: #{e.message}")
      end

      # Returns [File::Stat] the status of this file or directory, or of a symbolic link itself, rather than what it
      # refers to, or nil when it does not exist.
      def link_status
        tag_failure { ::File.lstat(path) }
      rescue Errno::ENOENT, Errno::ENOTDIR
        nil
      end

      # Returns [true|false] whether the file, directory or symbolic link exists, without following the link.
      def present?(file_name)
        ::File.lstat(file_name)
        true
      rescue SystemCallError
        false
      end

      # Read from file
      #
      # The file is opened before the block is called, so that only a failure to open it is tagged as a failure of
      # this path, see `IOStreams::Errors::StorageError`.
      def stream_reader(&)
        file = tag_failure { ::File.open(path, "rb") }
        begin
          builder.reader(file, display_name: display_name, &)
        ensure
          file.close
        end
      end

      # Yields the source of the bytes of the file, which seeks to each range, see `IOStreams::IORanges`. The file is
      # opened before the block is called, so that a file that does not exist raises `IOStreams::Errors::NotFound`, as
      # #stream_reader does.
      def open_ranges
        file = tag_failure { ::File.open(path, "rb") }
        begin
          yield(IOStreams::IORanges.new(file))
        ensure
          file.close
        end
      end

      # Write to file
      #
      # Note:
      #   If an exception is raised whilst the file is being written to the file is removed to
      #   prevent incomplete / partial files from being created. This includes an exception that is
      #   not a StandardError, such as `Interrupt`, or the one that `Timeout` raises within its block.
      #   A block that exits with `return`, `break` or `throw` completes the file. The file is also
      #   removed when the thread writing it is killed, see `IOStreams::Utils.finish_or_abort`. A file
      #   that could not be opened, such as one that cannot be written to, is left as it is.
      def stream_writer(&)
        mkpath if create_path
        file = nil
        Utils.finish_or_abort(abort: -> { ::FileUtils.rm_f(path) if file }) do
          file = tag_failure { ::File.open(path, "wb") }
          begin
            builder.writer(file, &)
          ensure
            file.close
          end
        end
      end
    end
  end
end
