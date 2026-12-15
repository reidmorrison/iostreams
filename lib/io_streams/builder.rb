# frozen_string_literal: true

module IOStreams
  # Build the streams that need to be applied to a path during reading or writing.
  #
  # It holds the streams that read and write the bytes of a file, and their options. The settings that describe the rows
  # of the file, such as the options of the rows of a Parquet file, are held apart, see `IOStreams::Tabular::Settings`.
  class Builder
    attr_accessor :file_name
    attr_reader :streams, :options

    # Keywords that cannot be registered as a file name extension with `IOStreams.register_extension`, with what to use
    # instead of supplying them to `#option` and `#stream`, which raise ArgumentError for them, see
    # #reject_reserved_keyword:
    #   :encode
    #     The built-in encode stream, see `IOStreams::Encode`. It converts the text that the application reads or
    #     writes, so file names do not name it. It applies whenever its options are set with `#encoding`, and is
    #     always closest to the application. v2.2 deprecates setting it with `#option` and `#stream`, which v3.0
    #     removed.
    #   :none
    #     Applied no streams when supplied to `#stream`, which v2.2 deprecates, and v3.0 removed, see #raw, which reads
    #     and writes the data as stored. It stays reserved, so that `stream(:none)` keeps raising, rather than apply an
    #     extension of that name.
    RESERVED_KEYWORDS = {
      encode: "set the encoding of the text with #encoding instead",
      none:   "use #raw to read or write the data as it is stored, or #file_name to read a file that is not named for " \
              "its format"
    }.freeze

    # Returns [true|false] whether the name is a reserved keyword, see `RESERVED_KEYWORDS`.
    def self.reserved_keyword?(name)
      RESERVED_KEYWORDS.key?(name)
    end

    # Returns [true|false] whether `#option` and `#stream` take the supplied name, a Symbol, as a stream of this builder:
    # a reserved keyword, see `RESERVED_KEYWORDS`, or a file name extension registered with `IOStreams.register_extension`,
    # in any case, see `IOStreams::Utils.extension_name`.
    def self.stream_name?(name)
      name = Utils.extension_name(name)
      reserved_keyword?(name) || !IOStreams.extension(name).nil?
    end

    # Returns the format of the stream, such as `IOStreams::Gzip` for `:gz` or `:GZ`, or nil when it is not registered.
    def self.find_format(stream)
      stream = Utils.extension_name(stream)
      stream == :encode ? Encode : IOStreams.extension(stream)
    end

    def initialize(file_name = nil)
      @file_name = file_name
      @streams   = nil
      @options   = nil
      @encoding  = nil
      @raw       = false
    end

    # Freezes this builder, holding frozen copies of its streams and options, so that neither its methods nor a change to
    # the Hashes that #setting and #pipeline return can change it, see `IOStreams::Stream#freeze`. The objects that the
    # caller supplied are not frozen.
    def freeze
      @streams  = Utils.frozen_copy(@streams)
      @options  = Utils.frozen_copy(@options)
      @encoding = Utils.frozen_copy(@encoding)
      super
    end

    # A copy has its own streams and options, so that changing them does not change the original.
    def initialize_copy(source)
      super
      @streams  = @streams&.transform_values(&:dup)
      @options  = @options&.transform_values(&:dup)
      @encoding = @encoding&.dup
    end

    # Supply an option that is only applied once the file name extensions have been parsed.
    # Note:
    # - An option for a format applies to each of its extensions, such as `option(:pgp, ...)` to a `.gpg` file,
    #   `option(:gz, ...)` to a `.gzip` file, and `option(:xlsx, ...)` to a `.xlsm` file. When options are set for
    #   more than one extension of a format, those for the extension in the file name take precedence.
    # - Cannot set both `stream` and `option`
    # - Raises ArgumentError for an option that neither the reader nor the writer for the stream accepts,
    #   even when the file name does not include the stream. So a misspelled option raises wherever the code
    #   runs, rather than only where the path, for example from configuration, includes the stream.
    # - The name of the stream is compared without case, as the extensions of a file name are, so `option(:GZ, ...)`
    #   sets the options of `:gz`, see `IOStreams::Utils.extension_name`. So do #stream, #setting and
    #   #remove_from_pipeline.
    # - Raises ArgumentError for a reserved keyword, see `RESERVED_KEYWORDS`, such as `:encode`, whose options are set
    #   with #encoding.
    def option(stream, **options)
      stream = Utils.extension_name(stream)
      reject_reserved_keyword("#option", stream)
      raise_if_raw!("#option")
      add_option(stream, options)
      self
    end

    # Applies the supplied stream, with any others set with #stream, instead of the streams that the file name implies.
    #
    # Raises ArgumentError for a reserved keyword, see `RESERVED_KEYWORDS`, such as `:none`, see #raw, which applies no
    # streams.
    def stream(stream, **options)
      stream = Utils.extension_name(stream)
      reject_reserved_keyword("#stream", stream)
      raise_if_raw!("#stream")
      add_stream(stream, options)
      self
    end

    # Sets the encoding of the text that the application reads or writes, and the other options of the built-in
    # encode stream, see `IOStreams::Encode`, merging them with those already set.
    #
    # Unlike `#option`, it can be combined with `#stream`, and needs no file name. Unlike `#stream`, it does not
    # stop the streams being taken from the file name.
    #
    # Raises ArgumentError when neither an encoding nor any options are supplied, when the encoding is supplied
    # both as an argument and as the `encoding:` option, or for an option that the encode stream does not take.
    def encoding(encoding = nil, **options)
      if encoding
        raise(ArgumentError, "Supply the encoding as an argument or as `encoding:`, not both") if options.key?(:encoding)

        options = {encoding: encoding, **options}
      end
      raise(ArgumentError, "Supply the encoding, or options for the encode stream") if options.empty?

      merge_encoding(options)
    end

    # Reads and writes the data as it is stored: applies no streams, neither those that the file name implies nor
    # any already set with #stream or #option, and no encoding, so text is read and written as bytes. For example,
    # to download a zip file without unzipping it, or to write data that is already compressed.
    #
    # Since the data is as stored, setting a stream, option or encoding afterwards raises ArgumentError. To read a
    # file whose name implies the wrong streams, set the file name that names its format instead.
    def raw
      @streams  = {}
      @options  = nil
      @encoding = nil
      @raw      = true
      self
    end

    # Returns [true|false] whether the data is read and written as it is stored, see #raw.
    def raw?
      @raw
    end

    # Sets the options of the stream as #option does when the file name is known and no streams were set, otherwise as
    # #stream does, and raises ArgumentError as they do for a reserved keyword, naming this method.
    def option_or_stream(stream, **options)
      stream = Utils.extension_name(stream)
      reject_reserved_keyword("#option_or_stream", stream)
      raise_if_raw!("#option_or_stream")
      streams || file_name.nil? ? add_stream(stream, options) : add_option(stream, options)
      self
    end

    # Returns [IOStreams::Builder] a copy that reads and writes text through the encode stream in the supplied
    # encoding, unless an encoding was already set, see #encoding. The other encode options already set,
    # such as `replace` and `cleaner`, are kept.
    #
    # So that a format whose text has an encoding of its own, such as fixed width files, see
    # `IOStreams::Tabular#encoding`, uses it by default, while the caller can still set the encoding of the data.
    #
    # After #raw the copy reads and writes the data as stored, without an encoding.
    def with_default_encoding(encoding)
      copy = dup
      copy.encoding(encoding) unless raw? || setting(:encode)&.key?(:encoding)
      copy
    end

    # Returns [String|Encoding|nil] the `encoding` option that reading converts the text with, see `IOStreams::Encode`:
    # the encoding set, see #encoding, otherwise the supplied default, such as that of a format, as #with_default_encoding
    # applies it, or nil for the default of the encode stream, UTF-8, and when the data is read as it is stored, see
    # #raw.
    def read_encoding(default = nil)
      builder = default ? with_default_encoding(default) : self
      builder.setting(:encode)&.fetch(:encoding, nil)
    end

    # Return the options set for either a stream or option.
    def setting(stream)
      stream = Utils.extension_name(stream)
      return @encoding if stream == :encode
      return streams[stream] if streams

      options[stream] if options
    end

    # Yields the stream that reads the supplied stream through this pipeline, with the methods of an IO that read, such
    # as `#gets` and `#each_line`, whichever format yields it, see #io_like. A stream whose failures name the
    # file that it reads, such as zip, names it by the display name, such as the url of a path, see
    # `IOStreams::Path#display_name`, otherwise by the file name, see `IOStreams::Reader.takes_display_name?`.
    def reader(io_stream, display_name: nil, &)
      execute(:reader, pipeline, io_stream, display_name: display_name || file_name, &)
    end

    # Raises what writing through the pipeline would raise before anything is written, such as an option value that a
    # stream does not accept, or the gem of a stream that is not installed, as each stream's format answers, see
    # `IOStreams::StreamFormat#check_stream`, the stream closest to the application with the arguments of its rows, see
    # #for_rows. So that a path can check before it opens its output, which would replace an existing file, see
    # `IOStreams::Stream#open_writer`.
    def check_writer
      pipeline.each_pair do |stream, opts|
        arguments = @rows_arguments if @rows_arguments && stream == application_stream
        stream_format(stream).check_stream(:writer, opts, name: stream, file_name: file_name, arguments: arguments)
      end
      nil
    end

    # Yields the stream that writes to the supplied stream through this pipeline, with the methods of an IO that write,
    # such as `#puts` and `#<<`, whichever format yields it, see #io_like.
    #
    # The streams write bytes, those of a compressed or encrypted stream, or of text in the encoding set with
    # #encoding, which the supplied stream stores as they are, even when it converts the text written to it, such as a
    # `StringIO`, see `IOStreams::BytesOutput`. Without any streams, or with only an encode stream that sets no
    # encoding, such as one that only cleanses the text, the block writes text to the supplied stream itself, which
    # converts it, as it converts the text written to it without IOStreams.
    def writer(io_stream, &)
      pipeline = self.pipeline
      output   = writes_bytes?(pipeline) ? BytesOutput.for(io_stream) : io_stream
      execute(:writer, pipeline, output, &)
    end

    # Yields a stream that reads the supplied stream, which reads the data through this pipeline, as text,
    # for reading lines, rows or records.
    #
    # Text is decoded by the built-in encode stream, see `IOStreams::Encode`. So unless the pipeline already
    # includes it, see #encoding, the supplied stream is read through the encode stream with its
    # default options, which read UTF-8. After #raw the supplied stream is read as bytes.
    def text_reader(io_stream, &)
      return yield(io_stream) if raw? || pipeline.key?(:encode)

      open_stream(:reader, :encode, io_stream, {}, &)
    end

    # Returns [String] the whole of the data that was read through this pipeline, as text.
    #
    # Like `File.read`, the data is tagged with the default encoding of the encode stream, UTF-8, without checking
    # that it is valid, so that a binary file can be read too, since its bytes are unchanged. The data is returned
    # as it is when the pipeline includes the encode stream, which gave it its encoding, or when the pipeline is
    # empty and the data has an encoding other than binary, which the supplied stream gave it, such as an IO opened
    # with an external encoding. After #raw the data is returned as it was read.
    def text(data)
      return data if data.nil? || raw? || pipeline.key?(:encode)
      return data if pipeline.empty? && data.encoding != Encoding::BINARY

      encoding = Encode.default_encoding
      data.frozen? ? data.dup.force_encoding(encoding) : data.force_encoding(encoding)
    end

    # Returns [Hash<Symbol:Hash>] the pipeline of streams
    # with their options that will be applied when the reader or writer is invoked.
    #
    # The streams are in order from the one closest to the application to the one closest to the data. The encode
    # stream, which converts the text that the application reads or writes, comes first, see #encoding.
    def pipeline
      encode = @encoding ? {encode: @encoding} : {}
      encode.merge(streams || build_pipeline).freeze
    end

    # Removes the named stream from the current pipeline.
    # If the stream pipeline has not yet been built it will be built from the file_name if present.
    # Note: Any options must be set _before_ calling this method.
    def remove_from_pipeline(stream_name)
      @streams ||= build_pipeline
      stream_name = Utils.extension_name(stream_name)
      return @streams.delete(stream_name) unless stream_name == :encode

      encoding  = @encoding
      @encoding = nil
      encoding
    end

    # The keys of #to_h, which #restore takes.
    STORED_KEYS = %w[streams options encoding raw].freeze

    # Returns [Hash] the streams, options and encoding that were set, and whether the data is read and written as it is
    # stored, see #raw, each one only when it is set, in a form that JSON holds as it is, with String keys, which #restore
    # sets again, see `IOStreams::Path#to_h`. The file name is not included, since the path that holds this builder
    # knows its own.
    #
    # Raises ArgumentError for an option that holds a secret, as the format of its stream decides, see
    # `IOStreams::StreamFormat#sensitive_option_names`, such as a PGP passphrase, and for a value that JSON does not hold
    # as it is, see `IOStreams::Storable.options`. A secret is kept, rather than raising, only when `secrets` is true.
    def to_h(secrets: false)
      return {"raw" => true} if raw?

      hash = {}
      hash["streams"] = Storable.streams(@streams, "stream", secrets: secrets) { |name| stream_format(name) } if @streams
      # Once streams are set, such as by #remove_from_pipeline, they hold the options, which #restore cannot set again.
      if @options && !@streams
        hash["options"] = Storable.streams(@options, "stream", secrets: secrets) { |name| stream_format(name) }
      end
      if @encoding
        hash["encoding"] = Storable.options(@encoding, "The encoding", Encode.sensitive_option_names, secrets: secrets)
      end
      hash
    end

    # Sets the streams, options and encoding, or #raw, that the supplied Hash, which #to_h returned, holds, with String
    # or Symbol keys, through #stream, #option, #encoding and #raw, which check each one as they do when it is first set.
    #
    # Raises ArgumentError for a key that #to_h does not return, or for a value that those methods do not take.
    def restore(hash)
      hash = Storable.stored_keys(hash, STORED_KEYS, "The streams of a path")
      # Before the others, which then raise, as they do after #raw.
      raw if Storable.flag?(hash["raw"], "The \"raw\" of the streams of a path")
      # No streams at all, such as after #remove_from_pipeline, rather than those of the file name.
      @streams = {} if hash["streams"] == {} && !raw?
      Storable.each_stream(hash["streams"], "streams") { |name, options| stream(name, **options) }
      Storable.each_stream(hash["options"], "options") { |name, options| option(name, **options) }
      encoding(**Storable.keywords(hash["encoding"], "The encoding of a path")) if hash["encoding"]
      self
    end

    # Returns [IOStreams::Builder] a copy to display, for example by `#inspect`, with the value of each sensitive
    # option, such as a passphrase, replaced. Each stream's format decides which of its options are sensitive,
    # see `IOStreams::StreamFormat#redact_options`.
    def redacted
      copy = dup
      copy.redact!
      copy
    end

    # Does not display the values of sensitive options, see #inspect_fields.
    def inspect
      "#<#{self.class.name} @file_name=#{file_name.inspect}#{inspect_fields}#{inspect_pipeline}>"
    end

    # Returns [String] the streams, options and encoding that are set, each one only when it is set, for #inspect, and
    # for `#inspect` on a path, see `IOStreams::Path#inspect`, which shows them before the settings of its rows. The
    # value of each sensitive option is replaced, see #redacted. The streams set with #stream are shown as `@builder`, as
    # a path has always shown them.
    def inspect_fields
      copy = redacted
      str  = +""
      str << " @builder=#{copy.streams.inspect}" if copy.streams
      str << " @options=#{copy.options.inspect}" if copy.options
      str << " @encoding=#{copy.setting(:encode).inspect}" if copy.setting(:encode)
      str
    end

    # Returns [String] the pipeline, see #pipeline, for #inspect, and for `#inspect` on a path, which shows it last, with
    # the value of each sensitive option replaced, see #redacted.
    def inspect_pipeline
      " pipeline=#{redacted.pipeline.inspect}"
    end

    # Returns [Symbol|nil] the tabular format of the text that the stream closest to the application reads and writes,
    # when its format decides it, such as `:csv` for a spreadsheet, see `IOStreams::StreamFormat#text_format`, otherwise
    # nil. The encode stream converts that text, so it is the stream after it.
    def text_format
      stream = application_stream
      stream_format(stream).text_format if stream
    end

    # Returns [Symbol|nil] the name of the stream closest to the application, the one after the encode stream, which
    # converts its text, such as `:xlsx`, or nil without streams.
    def application_stream
      pipeline.each_key.find { |name| name != :encode }
    end

    # Returns [Symbol|nil] the tabular format of the rows that the stream closest to the application reads and writes
    # itself, rather than as text, when the rows and records of the stream are read or written, such as `:array` for a
    # spreadsheet, see `IOStreams::StreamFormat#rows_format`, or nil when the streams only read and write bytes.
    def rows_format
      stream = application_stream
      stream_format(stream).rows_format if stream
    end

    # Returns [Symbol|nil] the form in which the rows that the stream closest to the application reads and writes itself
    # hold the values of a schema, see `IOStreams::StreamFormat#rows_value_form`, or nil when the streams only read and
    # write bytes.
    def rows_value_form
      stream = application_stream
      stream_format(stream).rows_value_form if stream
    end

    # Returns [true|false] whether the text of the stream closest to the application holds the cells of typed values
    # that it reads as the default text of each, such as `1234.5` for a number cell of a spreadsheet, see
    # `IOStreams::StreamFormat#cell_text?`, or false when the streams only read and write bytes.
    def cell_text?
      stream = application_stream
      stream ? stream_format(stream).cell_text? : false
    end

    # Returns [IOStreams::Builder] a copy that opens the stream closest to the application with the supplied arguments
    # and `rows: true`, so that it reads and writes rows rather than text, see #rows_format, and without an encode stream,
    # since rows are not text, see `IOStreams::Stream#rows_stream`.
    def for_rows(**arguments)
      copy = dup
      copy.instance_variable_set(:@rows_arguments, {rows: true, **arguments}.freeze)
      copy
    end

    # Returns [true|false] whether the lines of the text that the application reads are the lines of the file, so that
    # their numbers name its lines, such as those of a CSV file, also once it is decompressed or decrypted. False when
    # the stream closest to the application decides the format of the text, see #text_format, since it turns its data
    # into text of its own, such as the CSV text of a spreadsheet, whose lines are not its rows.
    def lines_of_file?
      text_format.nil?
    end

    # Returns [true|false] whether a stream in the pipeline compresses the data.
    # Each stream's format answers for itself, see `IOStreams.register_extension`.
    def compressed?
      pipeline.each_key.any? { |stream| stream_format(stream).compressed? }
    end

    # Returns [true|false] whether a stream in the pipeline encrypts the data.
    # Each stream's format answers for itself, see `IOStreams.register_extension`.
    def encrypted?
      pipeline.each_key.any? { |stream| stream_format(stream).encrypted? }
    end

    protected

    # Replaces the value of each sensitive option of this copy, see #redacted, as the format of each stream decides, or
    # every value of a stream that is no longer registered, since then no format can say which are sensitive.
    def redact!
      @streams  = Utils.redact_streams(@streams) { |stream| self.class.find_format(stream) } if @streams
      @options  = Utils.redact_streams(@options) { |stream| self.class.find_format(stream) } if @options
      @encoding = Encode.redact_options(@encoding) if @encoding
    end

    private

    def build_pipeline
      return {} unless file_name

      parse_extensions.to_h { |stream| [stream, extension_options(stream)] }
    end

    # Returns [Hash] the options of the stream for an extension in the file name: those set for every extension of
    # its format, such as `option(:pgp, ...)` for a `.gpg` file, and then those set for the extension itself, which
    # take precedence. So a file name held in configuration can change between the extensions of a format, such as
    # from `.pgp` to `.gpg`, without the code that sets the options changing.
    def extension_options(stream)
      return {} unless options

      format = self.class.find_format(stream)
      merged = {}
      options.each_pair do |name, opts|
        merged.merge!(opts) if name != stream && self.class.find_format(name) == format
      end
      merged.merge!(options[stream]) if options.key?(stream)
      merged
    end

    # Validates the options of the encode stream and merges them with those already set, see #encoding.
    #
    # Raises ArgumentError for the name or the value of an option that the encode stream does not accept, such as an
    # encoding that Ruby does not know, see `IOStreams::Encode.check`, as soon as it is set.
    def merge_encoding(options)
      raise_if_raw!("#encoding")
      Encode.validate_options(nil, options, name: :encode)
      encoding = (@encoding || {}).merge(options)
      Encode.check(**encoding)
      @encoding = encoding
      self
    end

    # Options are strict: raise rather than ignore a setting that #raw would not apply.
    # Sets the options of a stream that is applied once the file name extensions have been parsed, see #option, or of
    # the encode stream, see #encoding.
    def add_option(stream, options)
      format = self.class.find_format(stream) || raise(ArgumentError, "Invalid stream: #{stream.inspect}")
      raise(ArgumentError, "Cannot call both #option and #stream on the same streams instance") if @streams
      raise(ArgumentError, "Cannot call #option unless the `file_name` was already set") unless file_name

      format.validate_options(nil, options, name: stream)
      @options ||= {}
      if (opts = @options[stream])
        opts.merge!(options)
      else
        @options[stream] = options.dup
      end
    end

    # Adds a stream, in place of the streams that the file name implies, see #stream.
    def add_stream(stream, options)
      raise(ArgumentError, "Cannot call both #option and #stream on the same streams instance") if @options

      format = self.class.find_format(stream) || raise(ArgumentError, "Invalid stream: #{stream.inspect}")

      format.validate_options(nil, options, name: stream)
      @streams ||= {}
      if (opts = @streams[stream])
        opts.merge!(options)
      else
        @streams[stream] = options.dup
      end
    end

    # Raises ArgumentError for a reserved keyword supplied to the method, see `RESERVED_KEYWORDS`, naming what to use
    # instead.
    def reject_reserved_keyword(method, stream)
      advice = RESERVED_KEYWORDS[stream]
      raise(ArgumentError, "Cannot call #{method} with #{stream.inspect}, #{advice}") if advice
    end

    def raise_if_raw!(method)
      return unless raw?

      raise(ArgumentError, "Cannot call #{method} after #raw, which reads and writes the data as it is stored")
    end

    # Returns the format of the stream, see .find_format, or raises when there is none.
    def stream_format(stream)
      self.class.find_format(stream) || raise(ArgumentError, "Unknown Stream type: #{stream.inspect}")
    end

    # Returns the streams for the supplied file_name
    def parse_extensions
      parts      = Utils.file_name_extensions(file_name)
      extensions = []
      while (extension = parts.pop)
        name = Utils.extension_name(extension)
        break unless IOStreams.extension(name)

        extensions.unshift(name)
      end
      extensions
    end

    # Returns [true|false] whether the streams of the pipeline write bytes to the stream that they write to, see #writer:
    # any stream but the encode stream, or the encode stream with an encoding.
    def writes_bytes?(pipeline)
      pipeline.any? { |stream, options| stream != :encode || options.key?(:encoding) }
    end

    # Executes the streams that need to be executed.
    def execute(type, pipeline, io_stream, display_name: nil, &block)
      raise(ArgumentError, "IOStreams call is missing mandatory block") if block.nil?

      pipeline = pipeline.except(:encode) if @rows_arguments
      # The supplied stream is yielded as it is, since it belongs to the caller.
      return block.call(io_stream) if pipeline.empty?

      # Daisy chain the streams together: each one reads or writes the stream that the one below it yields, see #io_like,
      # and the one closest to the data the supplied stream, as it is.
      *upper, lowest = pipeline.keys
      inner = upper.inject(application_block(type, block)) do |above, stream|
        ->(io) { open_stream(type, stream, io_like(type, io), pipeline[stream], display_name: display_name, &above) }
      end
      open_stream(type, lowest, io_stream, pipeline[lowest], display_name: display_name, &inner)
    end

    # Returns [Proc] the block that the stream closest to the application yields to, which supplies the application's
    # block with that stream with the methods of an IO, see #io_like, and with anything else that it yields, as it is,
    # or the application's block itself when the stream reads or writes its rows, see #for_rows, which it yields as they
    # are.
    def application_block(type, block)
      @rows_arguments ? block : ->(io, *others, **options) { block.call(io_like(type, io), *others, **options) }
    end

    # Returns the stream that a format yielded, for the stream above it or the application, with the methods of an IO
    # that read (type: :reader) or write (:writer), such as `#gets` and `#puts`, whichever format yields it, since a path
    # is configuration: code that reads or writes a `.gz` file keeps working when its file name names a format that an
    # application registered, whose reader or writer need only yield a stream that responds to
    # `#read(length = nil, outbuf = nil)` or `#write`, and so does a built-in format above it, such as `.enc`, which asks
    # the stream below it for `#eof?`. A stream that already has them, such as that of a built-in format, is returned as it
    # is, see `IOStreams::ChunkReader::Supplement.for` and `IOStreams::Writable::Supplement.for`.
    def io_like(type, stream)
      type == :reader ? ChunkReader::Supplement.for(stream) : Writable::Supplement.for(stream)
    end

    # Asks the stream's format to open its reader or writer, see `IOStreams::StreamFormat#open_stream`, the stream
    # closest to the application with the arguments of its rows, see #for_rows.
    def open_stream(type, stream, io_stream, opts, display_name: nil, &)
      arguments = @rows_arguments if @rows_arguments && stream == application_stream
      stream_format(stream).open_stream(
        type, io_stream, opts, name: stream, file_name: file_name, display_name: display_name, arguments: arguments, &
      )
    end
  end
end
