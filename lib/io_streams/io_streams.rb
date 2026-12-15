# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "uri"

# Streaming library for Ruby, see `IOStreams.path` and `IOStreams.stream`.
#
# The streams of a file are taken from the extensions at the end of its name that are registered, see
# `IOStreams.register_extension`, so `data.csv.gz.pgp` is decrypted with PGP, then decompressed with gzip, and its
# rows are read as CSV:
#   IOStreams.path("data.csv.gz.pgp").pipeline
#   # => {gz: {}, pgp: {}}
module IOStreams
  # Returns [IOStreams::Path] the path of the supplied elements, joined with `/`, of the class that its scheme names,
  # such as `IOStreams::Paths::S3` for `s3://`, or a local file without a scheme. Each element can be a String, a
  # `Pathname`, or anything else whose `to_s` is a name.
  #
  # Example:
  #    IOStreams.path("/usr", "local", "sample")
  #    # => #<IOStreams::Paths::File:/usr/local/sample pipeline={}>
  #
  #    IOStreams.path("s3://mybucket/path/file.csv.gz")
  #    # => #<IOStreams::Paths::S3:s3://mybucket/path/file.csv.gz pipeline={gz: {}}>
  #
  #    IOStreams.path("files", "file.xlsx").to_s
  #    # => "files/file.xlsx"
  #
  #    IOStreams.path("data.csv.zip").each(:hash) { |record| p record }
  #    IOStreams.path("tempfile2527").stream(:zip).encoding("BINARY").read
  #
  # A path supplied on its own is copied, keeping its streams and options, so that changing the
  # returned path, for example with `#option`, does not change the path supplied.
  #
  # A Hash supplied on its own is what `IOStreams::Path#to_h` returned, such as one that a job stored, with String or
  # Symbol keys, which creates that path again, with its arguments, streams, options, encoding, format, schema and the
  # options of its rows, each of which is checked again as it is set:
  #   stored = IOStreams.path("s3://uploads/people.fixed.gz").schema("config/schemas/people_fixed.json").to_h
  #   IOStreams.path(stored).each(:hash) { |person| p person }
  #
  # Raises ArgumentError for a Hash that does not describe a path, see `IOStreams::Path.from_h`, or that is supplied
  # with other elements or arguments.
  def self.path(*elements, **args)
    return elements.first.dup if (elements.size == 1) && args.empty? && elements.first.is_a?(IOStreams::Path)

    if elements.any?(Hash)
      unless elements.size == 1 && args.empty?
        raise(ArgumentError, "A Hash of a path, see IOStreams::Path#to_h, is supplied on its own, without other elements " \
                             "or arguments")
      end

      return Path.from_h(elements.first)
    end

    elements = elements.collect(&:to_s)
    path     = Utils::PathName.join(*elements)
    klass    = path_class(path)
    args.empty? ? klass.new(path) : klass.new(path, **args)
  end

  # Returns [Hash] the options for creating the path of the url with `IOStreams.path(url, **options)`, with the value
  # of each sensitive option, such as a password, replaced with "[FILTERED]", so that they can be displayed, for
  # example by an application that stores a url and its options to create the path later.
  #
  # The path class of the url's scheme decides which options are sensitive, see `IOStreams::Path.redact_options`.
  # Every value is replaced when the url is not valid, since then that class is not known, or when the class
  # registered for the scheme, see `IOStreams.register_scheme`, cannot say which are sensitive.
  #
  # Example:
  #   IOStreams.redact_path_options("sftp://example.org/a.csv", username: "jack", password: "secret")
  #   # => {username: "jack", password: "[FILTERED]"}
  def self.redact_path_options(url, options)
    klass = path_class(url.to_s)
    return klass.redact_options(options) if klass.respond_to?(:redact_options)

    options.to_h { |name, _value| [name, Utils::FILTERED] }
  rescue ArgumentError, ::URI::Error
    options.to_h { |name, _value| [name, Utils::FILTERED] }
  end

  # Returns [Hash<Symbol:Hash>] the options of each stream, as supplied to `IOStreams::Path#stream`, with the value of
  # each sensitive option, such as a PGP passphrase, replaced with "[FILTERED]", so that they can be displayed.
  #
  # Each stream's format decides which of its options are sensitive, see `IOStreams::StreamFormat#redact_options`, as
  # it does for `#inspect`, including the format of the rows of a tabular format, such as `parquet:`, whose options
  # `IOStreams::Path#option` also sets, see `IOStreams::Stream.stream_format`. Every value of a stream whose format is
  # not registered is replaced.
  #
  # Example:
  #   IOStreams.redact_stream_options(pgp: {passphrase: "secret", recipient: "a@b.org"})
  #   # => {pgp: {passphrase: "[FILTERED]", recipient: "a@b.org"}}
  def self.redact_stream_options(streams)
    Utils.redact_streams(streams) { |name| Stream.stream_format(name) }
  end

  # Returns [Class] the path class of the scheme of the supplied path or url, such as `IOStreams::Paths::SFTP`.
  def self.path_class(path)
    scheme(path.include?("://") ? Utils::URI.new(path).scheme : nil)
  end
  private_class_method :path_class

  # Returns [IOStreams::Stream] a stream that reads or writes the supplied IO, which it never closes, since it
  # belongs to the caller:
  #   IOStreams.stream(io).file_name("blah.csv.zip").each(:line) { |line| p line }
  #   IOStreams.stream(io).stream(:zip).stream(:pgp, passphrase: "receiver_passphrase").read
  #
  # A stream supplied is copied, keeping its streams and options, so that changing the
  # returned stream does not change the stream supplied.
  #
  # A slice of the rows of a file, see `IOStreams::Stream#each(:slice)` and `IOStreams.slice`, returns the stream of its
  # rows, which reads them as the rows of the file, by its header row and format, in the `:array` and `:hash` modes,
  # see `IOStreams::Slice::Stream`:
  #   schema = JSON.parse(IOStreams.path("people.json").read) # Once, rather than once for each slice
  #   IOStreams.stream(slice).schema(schema).each(:hash) { |person| p person }
  #
  # A store of slices, whose class includes `IOStreams::Slice::Target`, returns a stream that writes the lines, rows or
  # records written to it, or copied to it, to the store in slices of its `#slice_size`, see
  # `IOStreams::Slice::TargetStream`:
  #   IOStreams.stream(store).schema(schema).copy_from("people.csv", mode: :line)
  #
  # An Active Record relation returns the stream of the rows of its query, which reads them as one query, typed by its
  # columns, and `relation.in_batches(...)` reads them in those batches, see `IOStreams::Query::Stream`:
  #   IOStreams.stream(Order.where(paid: true)).each(:hash) { |order| p order }
  #   IOStreams.path("orders.parquet").copy_from(Order.where(paid: true).order(:created_at), mode: :hash)
  #
  # Raises ArgumentError for a String or a Pathname, which name a file, and for a Hash, such as one that
  # `IOStreams::Path#to_h` returned, which describes a path: see `IOStreams.path`, and for an Enumerator, such as the
  # one that `find_each` returns, which is not an IO.
  def self.stream(io_stream)
    return io_stream.dup if io_stream.is_a?(Stream)
    return Slice::Stream.new(io_stream) if io_stream.is_a?(Slice)
    return Slice::TargetStream.new(io_stream) if io_stream.is_a?(Slice::Target)
    return Query::Stream.new(io_stream) if Query.query?(io_stream)

    # After a store of slices, whose class can be a Hash. Without the Hash itself, which can hold a secret, such as one
    # that `IOStreams::Path#to_h(secrets: true)` returned.
    if io_stream.is_a?(Hash)
      raise(ArgumentError, "io_stream must be an IO, not a Hash, such as one that IOStreams::Path#to_h returned, which " \
                           "describes a path: see IOStreams.path")
    end

    Stream.new(io_stream)
  end

  # Returns [IOStreams::Stream] the path of a file name, such as a String or a Pathname, or of a Hash that
  # `IOStreams::Path#to_h` returned, such as one that a job stored, see `IOStreams.path`, or the stream of an IO, see
  # `IOStreams.stream`. `#copy_from`, `#copy_to` and `#move_to` take each of them, since they call it.
  #
  # Raises ArgumentError for a Hash that does not describe a path, see `IOStreams::Path.from_h`.
  def self.new(file_name_or_io)
    return file_name_or_io.dup if file_name_or_io.is_a?(Stream)
    # A store of slices, whose class can be a Hash, is the target of a stream, see `IOStreams.stream`.
    return path(file_name_or_io) if file_name_or_io.is_a?(Hash) && !file_name_or_io.is_a?(Slice::Target)

    Utils.file_name?(file_name_or_io) ? path(file_name_or_io) : stream(file_name_or_io)
  end

  # Join the supplied path elements to a root path.
  #
  # Roots allow paths to reference a particular root directory, so that all path names
  # are appended to that root. Use `IOStreams.join` instead of `IOStreams.path` so that
  # the exact same code can run in production and development, yet use completely
  # different data sources in each. For example, in production the root can point to
  # an S3 bucket, while in development it points to the local file system.
  #
  # Roots are configured via an initializer at startup. Multiple roots can be setup,
  # for example one for input files, another for output files, another for reports, etc.
  # The `:default` root is used whenever a root is not supplied when calling `IOStreams.join`.
  #
  # Example:
  #    IOStreams.add_root(:default, "tmp/export")
  #    IOStreams.add_root(:ftp, "tmp/ftp")
  #
  #    IOStreams.join("file.xls").to_s
  #    # => "tmp/export/file.xls"
  #
  #    IOStreams.join("sample", "file.xls", root: :ftp).to_s
  #    # => "tmp/ftp/sample/file.xls"
  #
  # Notes:
  # * Add the root path first against which this path is permitted to operate.
  #     `IOStreams.add_root(:default, "/usr/local/var/files")`
  def self.join(*elements, root: :default)
    root(root).join(*elements)
  end

  # Yields [IOStreams::Paths::File] the path of a temporary file, which is deleted when the block returns, if it
  # exists. Returns the result of the block.
  #
  # Parameters:
  #   basename: [String]
  #     Base file name to include in the temp file name.
  #
  #   extension: [String]
  #     Optional extension to add to the tempfile. Like any other path, the streams that it implies are
  #     applied, so writing to a temp file with the extension ".csv.gz" compresses the data. Call #raw on the
  #     path to read or write the data as it is stored.
  #
  # Example:
  #   IOStreams.temp_file("export", ".csv") { |path| path.write("Hello World") }
  #
  # Note: The temp file is accessible even when it is not within the allowed paths, see `IOStreams.add_allowed_path`.
  def self.temp_file(basename, extension = "")
    Utils.temp_file_name(basename, extension) do |file_name|
      # `Path#permit!` is not public, since it would let any caller access a path outside the allowed paths.
      yield(Paths::File.new(file_name).send(:permit!))
    end
  end

  # Returns [IOStreams::Paths::File] current or named users home path
  def self.home(username = nil)
    IOStreams::Paths::File.new(Dir.home(username))
  end

  # Returns [IOStreams::Paths::File] the current working path for this process.
  def self.working_path
    IOStreams::Paths::File.new(Dir.pwd)
  end

  # Yields Paths within the current path.
  #
  # Examples:
  #
  # # Return all children in a complete path:
  # IOStreams.each_child("/exports/files/customer/*") { |path| puts path }
  #
  # # Return all children in a complete path on S3:
  # IOStreams.each_child("s3://my_bucket/exports/files/customer/*") { |path| puts path }
  #
  # # Case Insensitive file name lookup:
  # IOStreams.each_child("/exports/files/customer/R*") { |path| puts path }
  #
  # # Case Sensitive file name lookup:
  # IOStreams.each_child("/exports/files/customer/R*", case_sensitive: true) { |path| puts path }
  #
  # # Case Insensitive recursive file name lookup:
  # IOStreams.each_child("source_files/**/fast*.rb") { |name| puts name }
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
  #
  # Raises ArgumentError for a pattern that is not a String, such as a Pathname, as `#each_child` of every path does,
  # see `IOStreams::Paths::Matcher.check_pattern`.
  def self.each_child(pattern, case_sensitive: false, directories: false, hidden: false, &)
    directory, pattern = split_pattern(pattern)
    directory.each_child(pattern, case_sensitive: case_sensitive, directories: directories, hidden: hidden, &)
  end

  # Returns [String] the supplied path or pattern, such as one that `.each_child` lists, without any credentials, so
  # that it can be logged or displayed, see `IOStreams::Path#display_name`: a user name, password or query in an SFTP
  # or HTTP url is removed, and each byte that is not valid UTF-8 is shown as `\xHH`.
  #
  # A pattern is split as `.each_child` splits it, into the directory that is listed and the pattern matched within it,
  # since a url cannot hold some pattern characters, such as the braces of `*.{csv,txt}`. Its directory is shown
  # without credentials, followed by the pattern within it as the url writes it, still percent-encoded like the rest of
  # the url, so that an encoded `?`, `#` or `/` in it does not read as a query, a fragment or another directory.
  #
  # Raises ArgumentError for a path or pattern that cannot be parsed or split, as `.each_child` raises for it, such as
  # one that is not a String, or a url that is not valid, rather than display a name that could hold credentials. It
  # does not check that the pattern can be listed, so it shows a pattern of a store that cannot list its files, such as
  # HTTP.
  #
  # Example:
  #   IOStreams.display_name("sftp://jack:secret@example.org/in/*.{csv,txt}")
  #   # => "sftp://example.org/in/*.{csv,txt}"
  def self.display_name(path_or_pattern)
    directory, pattern = split_pattern(path_or_pattern, decode: false)
    pattern            = Utils.display_text(pattern)
    shown              = directory.display_name
    return pattern if shown.empty?

    "#{shown.chomp('/')}/#{pattern.delete_prefix('/')}"
  end

  # Returns [Array(IOStreams::Path, String)] the supplied pattern, see `.each_child`, split into the path of the
  # directory before the first element with pattern characters, such as `s3://bucket/data` for
  # `s3://bucket/data/*.csv`, and the pattern within it, which it lists. Only the path of a url holds the pattern, so
  # that the `[` and `]` of an IPv6 host, a password or a query is not part of it, once the matcher checks that the
  # pattern is text, as every path does. The pattern of a url is decoded like the rest of its path, see
  # `IOStreams::Utils::URI.split`, unless `decode: false`, which returns it as the url writes it.
  def self.split_pattern(pattern, decode: true)
    authority, name, query = Utils::URI.split(Paths::Matcher.check_pattern(pattern))
    matcher   = Paths::Matcher.new(name)
    directory = path("#{authority}#{matcher.directory}#{query}")
    [directory, authority.empty? || !decode ? matcher.pattern : Utils::URI.decode_path(matcher.pattern)]
  end
  private_class_method :split_pattern

  # Returns [IOStreams::Path] a copy of the default root path, or the named root path,
  # so that changing it does not change the root.
  def self.root(root = :default)
    path = @root_paths[root.to_sym] || raise(ArgumentError, "Root: #{root.inspect} has not been registered.")
    path.dup
  end

  # Add a named root path
  #
  # Returns [IOStreams::Path] the root path, which is frozen so that it cannot be changed for the whole process.
  # `IOStreams.root` and `IOStreams.join` return copies of it that can be changed.
  def self.add_root(root, *elements, **args)
    raise(ArgumentError, "Invalid characters in root name #{root.inspect}") unless root.to_s.match?(/\A\w+\z/)

    path = path(*elements, **args).freeze
    @registry_mutex.synchronize { @root_paths = @root_paths.merge(root.to_sym => path).freeze }
    path
  end

  # Returns [Hash<Symbol, IOStreams::Path>] a copy of each root path, by name.
  def self.roots
    @root_paths.transform_values(&:dup)
  end

  # Restrict IOStreams to only access paths within the supplied path.
  #
  # Once any allowed path has been added, reading, writing, listing, deleting or otherwise accessing
  # a path that is not within one of the allowed paths raises `IOStreams::Errors::AccessDenied`.
  # This prevents an untrusted file name, for example one supplied by a user, from accessing anything
  # else that the process can access.
  #
  # Parameters: Same as `IOStreams.path`
  #
  # Returns [String] the normalized path that was added, against which paths are compared.
  #
  # Example:
  #    IOStreams.add_allowed_path("/var/data/uploads")
  #    IOStreams.add_allowed_path("s3://my-bucket/exports")
  #
  #    IOStreams.path("/var/data/uploads/file.csv").read
  #    IOStreams.path("/etc/passwd").read
  #    # => IOStreams::Errors::AccessDenied
  #
  # Notes:
  # * By default no allowed paths are added, and every path is accessible.
  # * Add allowed paths in an initializer at startup, where they cannot be changed by untrusted input.
  # * Paths are normalized before they are compared, so `..` cannot be used to leave an allowed path:
  #   * Local file names are resolved to their real path, following symbolic links.
  #     A relative path is resolved against the current working directory when it is added.
  #   * For S3 and Google Cloud Storage the scheme and bucket must match, and keys containing `.` or `..` segments
  #     are denied.
  #   * For SFTP and HTTP the host and port must match, and `.` and `..` segments are resolved.
  # * `#each_child` skips children that are not within the allowed paths, for example a symbolic link
  #   to a file elsewhere.
  # * Temp files created by `IOStreams.temp_file` are always accessible.
  # * Paths from a scheme registered with `IOStreams.register_scheme` are denied, unless its path class
  #   implements the private method `#allowed_location`.
  # * A local file could be replaced with a symbolic link after it is checked but before it is opened.
  #   Allowed paths do not prevent this, so do not allow paths where untrusted users can create files.
  def self.add_allowed_path(*elements, **args)
    location = Utils.frozen_copy(allowed_location(path(*elements, **args)))
    @allowed_paths_mutex.synchronize { @allowed_paths = (@allowed_paths + [location]).uniq.freeze }
    location
  end

  # Removes a path previously added with `IOStreams.add_allowed_path`.
  #
  # Returns [String] the normalized path that was removed.
  def self.delete_allowed_path(*elements, **args)
    location = allowed_location(path(*elements, **args))
    @allowed_paths_mutex.synchronize { @allowed_paths = (@allowed_paths - [location]).freeze }
    location
  end

  # Returns [Array<String>] the normalized allowed paths, see `IOStreams.add_allowed_path`.
  def self.allowed_paths
    @allowed_paths
  end

  # Returns [true|false] whether the supplied path can be accessed, see `IOStreams.add_allowed_path`.
  #
  # Always true when no allowed paths have been added.
  #
  # Parameters: Same as `IOStreams.path`
  def self.allowed_path?(*elements, **args)
    path(*elements, **args).allowed?
  end

  def self.allowed_location(path)
    # `Path#allowed_location` is not public, so that how each path is normalized is not part of the public API.
    path.send(:allowed_location)
  rescue Errors::AccessDenied => e
    raise(ArgumentError, e.message)
  end

  private_class_method :allowed_location

  # Set the temporary path to use when creating local temp files.
  def self.temp_dir=(temp_dir)
    temp_dir = File.expand_path(temp_dir)
    FileUtils.mkdir_p(temp_dir)

    @temp_dir = temp_dir.freeze
  end

  # Returns the temporary path used when creating local temp files.
  #
  # Default, see `Dir.tmpdir`, found once for each process where class-level state can be set, see
  # `IOStreams::Utils.main_ractor?`, and each time elsewhere:
  #   ENV['TMPDIR'], or ENV['TMP'], or ENV['TEMP'], or `Etc.systmpdir`, or '/tmp', otherwise '.'
  def self.temp_dir
    return @temp_dir ||= Dir.tmpdir.freeze if Utils.main_ractor?

    @temp_dir || Dir.tmpdir
  end

  @temp_dir = nil

  # The longest time, in seconds, that the `pattern` constraint of a schema's field may take to match one value, see
  # `IOStreams::Schema::Constraints`, so that a pattern that backtracks without end, such as `(?:(a+)\1?)+`, cannot hold
  # up a read or write when its schema or its values come from a user. A value that takes longer raises
  # `IOStreams::Errors::InvalidValue`. The limit is the time that passes while one value is matched, so a lawful match
  # of a very large value on a busy machine can exceed it too; raise it for such values.
  #
  # A schema or contract reads it when it is built, and keeps it, so set it before any are defined, such as in an
  # initializer that runs before the contract classes load: a contract class builds its schema when its body runs, and
  # those built earlier keep the limit they were built with.
  #
  # When `Regexp.timeout` is also set, the stricter of the two applies. Set it to nil for no limit of IOStreams' own, so
  # that a pattern takes `Regexp.timeout`, which is nil, no limit, by default.
  #
  # Raises ArgumentError for a value that is not a number of seconds more than 0, or nil.
  def self.pattern_timeout=(seconds)
    unless seconds.nil? || (seconds.is_a?(Numeric) && seconds.real? && seconds.positive? && seconds.finite?)
      raise(ArgumentError, "IOStreams.pattern_timeout must be a number of seconds more than 0, or nil: #{seconds.inspect}")
    end

    @pattern_timeout = Utils.frozen_copy(seconds)
  end

  # Returns [Numeric|nil] the longest time, in seconds, that the `pattern` constraint of a field may take to match one
  # value, see `IOStreams.pattern_timeout=`.
  #
  # Default: 0.1
  def self.pattern_timeout
    @pattern_timeout
  end

  @pattern_timeout = 0.1

  # Returns [Logger] the logger used by IOStreams for debug logging.
  #
  # When SemanticLogger is loaded a SemanticLogger instance is used by default,
  # otherwise no logging is performed unless a logger is assigned via #logger=.
  #
  # Returns nil in a Ractor other than the main Ractor when the logger cannot be shared, see `Ractor.shareable?`, such
  # as SemanticLogger's, so that IOStreams logs nothing there rather than raise.
  def self.logger
    @logger
  rescue ::Ractor::IsolationError
    nil
  end

  # Replace the logger used by IOStreams.
  #
  # Set to nil to disable logging.
  def self.logger=(logger)
    @logger = logger
  end

  @logger = (SemanticLogger[IOStreams] if defined?(SemanticLogger::Logger))

  # Register a file extension and the format that reads and writes it.
  #
  # The format, usually a module such as `IOStreams::Gzip`, extends `IOStreams::StreamFormat`, which checks the
  # options of its reader and writer and opens them, and answers:
  #   reader_class: [Class|nil] the class that reads the format, or nil when it cannot be read.
  #   writer_class: [Class|nil] the class that writes the format, or nil when it cannot be written.
  #   compressed?:  [true|false] whether data in the format is compressed.
  #   encrypted?:   [true|false] whether data in the format is encrypted.
  #
  # Or supply just the reader and writer classes, for a format that is neither compressed nor encrypted.
  #
  # The reader and writer classes must implement `.open`, see `IOStreams::Reader` and `IOStreams::Writer`.
  #
  # Raises ArgumentError for a reserved keyword, such as `:encode` or `:none`.
  #
  # The extension matches file names whatever its case, as the extensions of a file name are compared, so
  # registering `:XZ` registers `:xz`.
  #
  # Example:
  #   register_extension(:xz, MyXz)
  #
  #   register_extension(:xls, MyXls::Reader, MyXls::Writer)
  def self.register_extension(extension, *format_or_classes)
    format =
      case format_or_classes.size
      when 1
        format_or_classes.first
      when 2
        Extension.new(*format_or_classes).freeze
      else
        raise(ArgumentError, "wrong number of arguments (given #{format_or_classes.size + 1}, expected 2..3)")
      end
    raise(ArgumentError, "Invalid extension #{extension.inspect}") unless extension.nil? || extension.to_s.match?(/\A\w+\z/)

    name = Utils.extension_name(extension)
    if Builder.reserved_keyword?(name)
      raise(ArgumentError, "Cannot register the extension #{extension.inspect}, which is a reserved keyword")
    end

    missing = StreamFormat.missing_methods(format)
    unless missing.empty?
      raise(ArgumentError,
            "Invalid format for extension #{extension.inspect}: #{format.inspect} does not respond to " \
            "#{missing.join(', ')}. See IOStreams.register_extension.")
    end

    @registry_mutex.synchronize { @extensions = @extensions.merge(name => format).freeze }
    format
  end

  # De-Register a file extension
  #
  # Returns the format that was registered for the extension, or nil if the extension was not registered
  #
  # Example:
  #   deregister_extension(:xls)
  def self.deregister_extension(extension)
    raise(ArgumentError, "Invalid extension #{extension.inspect}") unless extension.to_s.match?(/\A\w+\z/)

    name = Utils.extension_name(extension)
    @registry_mutex.synchronize do
      removed     = @extensions[name]
      @extensions = @extensions.except(name).freeze
      removed
    end
  end

  # Returns [Hash<Symbol, Object>] the format registered for each file extension, see `register_extension`.
  # A format registered by its reader and writer classes is a frozen `IOStreams::Extension`.
  def self.extensions
    @extensions.dup
  end

  # Returns the format registered for the file extension, whatever its case, as it is registered, such as
  # `IOStreams::Gzip` for `:gz` or `"GZ"`, or nil when none is, see `register_extension`.
  #
  # Unlike `extensions`, it does not copy the registry, so it can be called for every stream of every path.
  def self.extension(name)
    @extensions[Utils.extension_name(name)]
  end

  # Returns [Array<Symbol>] the names of the formats of the rows and records of a file that `IOStreams::Stream#format`
  # accepts, such as `:csv`, `:json` or `:fixed`, frozen. The list grows as formats are added, so check whether a name
  # is included, rather than rely on its order or its length.
  def self.tabular_formats
    Tabular.registered_formats.freeze
  end

  # Returns [IOStreams::Slice] the slice that the supplied Hash describes, which `IOStreams::Slice#to_h` returned, such
  # as one that a job stored, with its rows, the header row of its file, the format of its rows, and whether its blank
  # rows are records, see `IOStreams::Slice#blank_rows?`, so that its rows can be parsed where the slice is processed.
  #
  # Parameters:
  #   hash: [Hash]
  #     What `IOStreams::Slice#to_h` returned, as it was stored, with String or Symbol keys. Only `rows` is required,
  #     and a key that a slice does not have is ignored, such as the `_id` of a database document that holds the keys
  #     of `#to_h` as its own fields.
  #
  # Raises ArgumentError when it does not describe a slice, such as a Hash without `rows`, see
  # `IOStreams::Slice.from_h`.
  #
  # Example:
  #   IOStreams.path("people.csv").schema("people.json").each(:slice, size: 100) { |slice| store << slice.to_h }
  #
  #   # Elsewhere:
  #   slice = IOStreams.slice(store.pop)
  def self.slice(hash)
    Slice.from_h(hash)
  end

  # Register a keyring under a name, for `.encrypted` files, replacing any keyring that the name had.
  #
  # A keyring wraps the random data key of each file that it writes, so that the file holds the data key only wrapped,
  # and unwraps it to read the file. Name a keyring by its purpose, never by its key: the keyring registered as
  # `:default` writes every `.encrypted` file whose path names no other, and reading asks every registered keyring,
  # each of which unwraps only a data key that names its own key. So a key is rotated by registering the new one as
  # `:default`, and the old one under another name, such as `:previous`, for reading.
  #
  # Build a keyring with `IOStreams.keyring`, or supply any object that answers `#wrap(data_key, context)` and
  # `#unwrap(wrapped_keys, context)`, see `IOStreams::Encrypted::Keyrings`. Register keyrings as the application
  # starts, in the main Ractor.
  #
  # Raises ArgumentError for a name that is not a Symbol or a String, or for a keyring that does not answer #wrap and
  # #unwrap.
  #
  # Example:
  #   keyring = IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: ENV.fetch("FILES_KEY"))
  #   IOStreams.register_keyring(:default, keyring)
  #
  #   IOStreams.path("export.csv.encrypted").write("name,login\nJack Jones,jjones\n")
  #   IOStreams.path("export.csv.encrypted").read
  #   # => "name,login\nJack Jones,jjones\n"
  def self.register_keyring(name, keyring)
    Encrypted::Keyrings.register(name, keyring)
  end

  # Returns a keyring that IOStreams builds in, for `.encrypted` files, of the supplied type, built from the supplied
  # keyword arguments, to register with `IOStreams.register_keyring`, or to supply to the `keyring` option of an
  # `.encrypted` stream:
  #   :raw_aes: wraps each data key with an AES-256 key that the application holds, as the raw AES keyring of every AWS
  #     Encryption SDK does, so that they read the files it writes, given the same namespace, name and key:
  #       namespace: [String] the namespace of the key, such as the name of the application.
  #       name:      [String] the name of the key, which names this key forever, such as "files-2026-12".
  #       key:       [String] the key, the Base64 text of 32 random bytes, such as `IOStreams.generate_key` returns.
  #   :symmetric_encryption: wraps each data key with the primary cipher that the `symmetric-encryption` gem is
  #     configured with, as for `.enc` files, so that only Ruby with the same configuration reads the files it writes.
  #     It takes no arguments. Raises LoadError when the gem is not installed, `SymmetricEncryption::ConfigError` when
  #     the gem has no cipher configured, and ArgumentError when the gem does not decrypt what its primary cipher
  #     encrypts.
  #   :aws_kms: wraps each data key with a key of AWS KMS, as the AWS KMS keyring of every AWS Encryption SDK does, so
  #     that they, and the AWS Encryption CLI, read the files it writes, given the same key. Needs the `aws-sdk-kms` gem:
  #       key_id:       [String] the ARN of the KMS key, by which every file it wraps a data key of names it, so only a
  #                     keyring of the key ARN reads them, though an alias ARN, a key ID or an alias name also writes.
  #       client:       [Aws::KMS::Client] the client that makes the requests, with its credentials and region.
  #                     Default: a new client of the key ARN's region, with the credentials that the AWS SDK finds.
  #       grant_tokens: [Array<String>] the grant tokens that each request supplies. Default: none
  #
  # Raises ArgumentError for a type that is not built in, naming those that are, or arguments that its keyring does not
  # take. The message never shows a key. Raises LoadError for a type whose gem is not installed, such as `aws-sdk-kms`.
  #
  # Example:
  #   IOStreams.keyring(:raw_aes, namespace: "acme", name: "files-2026-12", key: ENV.fetch("FILES_KEY"))
  #   IOStreams.keyring(:symmetric_encryption)
  #   IOStreams.keyring(:aws_kms, key_id: "arn:aws:kms:us-east-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab")
  def self.keyring(type, **)
    Encrypted::Keyrings.build(type, **)
  end

  # Returns [String] a new key for a raw AES keyring, see `IOStreams.keyring`: 32 random bytes as Base64, 44 characters,
  # to keep where the application keeps its secrets, for an application that has no key yet.
  #
  # Example:
  #   IOStreams.generate_key
  #   # => "q3W8m0uE1JQqk3n5yq8lT0m0bU4v5pQe2r9cJx7Gk1A="
  def self.generate_key
    Encrypted::Keyrings::RawAes.generate_key
  end

  # Register a URI scheme and the path class that handles it
  #
  # For its paths to be stored with `IOStreams::Path#to_h`, the class returns the keyword arguments it was created with
  # from its protected `#stored_arguments` method, `{}` when it takes none, see `IOStreams::Path#stored_arguments`.
  #
  # Example:
  #   register_scheme(:az, MyAzureBlobStoragePath)
  def self.register_scheme(scheme, klass)
    raise(ArgumentError, "Invalid scheme #{scheme.inspect}") unless scheme.nil? || scheme.to_s.match?(/\A\w+\z/)

    name = scheme.to_s.downcase.to_sym unless scheme.nil?
    @registry_mutex.synchronize { @schemes = @schemes.merge(name => klass).freeze }
    klass
  end

  # Returns [Hash<Symbol, Class>] the path class registered for each url scheme, see `register_scheme`.
  def self.schemes
    @schemes.dup
  end

  # Returns [Class] the path class registered for the url scheme, whatever its case, as it is registered, such as
  # `IOStreams::Paths::S3` for `:s3` or `"S3"`, or for nil, a name without a scheme. Raises ArgumentError for a scheme
  # that is not registered.
  def self.scheme(scheme_name)
    name = scheme_name.to_s.downcase.to_sym unless scheme_name.nil?
    @schemes[name] || raise(ArgumentError, "Unknown Scheme type: #{scheme_name.inspect}")
  end

  # A format registered with `register_extension` by its reader and writer classes,
  # whose data is neither compressed nor encrypted.
  Extension = Struct.new(:reader_class, :writer_class) do
    include StreamFormat

    def compressed?
      false
    end

    def encrypted?
      false
    end
  end

  # The registries of root paths, of the formats of file name extensions, and of the path classes of url schemes. Each
  # is replaced rather than modified, under the lock, so that it can be read, and iterated, without the lock, while
  # another thread registers one, such as at boot.
  @registry_mutex = Mutex.new
  @root_paths     = {}.freeze
  @extensions     = {}.freeze
  @schemes        = {}.freeze

  # Hold allowed paths. Replaced rather than modified, so that it can be read without a lock.
  @allowed_paths       = [].freeze
  @allowed_paths_mutex = Mutex.new

  # Register File extensions
  register_extension(:bz2, IOStreams::Bzip2)
  register_extension(:enc, IOStreams::SymmetricEncryption)
  register_extension(:encrypted, IOStreams::Encrypted)
  register_extension(:gz, IOStreams::Gzip)
  register_extension(:gzip, IOStreams::Gzip)
  register_extension(:zip, IOStreams::Zip)
  register_extension(:pgp, IOStreams::Pgp)
  register_extension(:gpg, IOStreams::Pgp)
  register_extension(:xlsx, IOStreams::Xlsx)
  register_extension(:xlsm, IOStreams::Xlsx)
  register_extension(:zst, IOStreams::Zstd)

  # Register Schemes
  #
  # Examples:
  #    path/file_name
  #    http://hostname/path/file_name
  #    https://hostname/path/file_name
  #    sftp://hostname/path/file_name
  #    s3://bucket/key
  #    gs://bucket/name
  register_scheme(nil, IOStreams::Paths::File)
  register_scheme(:file, IOStreams::Paths::File)
  register_scheme(:http, IOStreams::Paths::HTTP)
  register_scheme(:https, IOStreams::Paths::HTTP)
  register_scheme(:sftp, IOStreams::Paths::SFTP)
  register_scheme(:s3, IOStreams::Paths::S3)
  register_scheme(:gs, IOStreams::Paths::GCS)
end
