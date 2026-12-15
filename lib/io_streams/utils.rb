# frozen_string_literal: true

require "uri"
require "tmpdir"
module IOStreams
  module Utils
    MAX_TEMP_FILE_NAME_ATTEMPTS = 5

    # Replaces the value of a sensitive option for display, see .redact_options.
    FILTERED = "[FILTERED]"

    # Option names whose values are hidden as a precaution, even when they are not declared sensitive.
    # Matched against the name in lower case without `_` or `-`, see .redact_options.
    SENSITIVE_NAME = /passphrase|password|secret|token|credential|auth|apikey|privatekey/
    private_constant :SENSITIVE_NAME

    # Returns [Hash] the options with the value of each sensitive option replaced with FILTERED, so that they can be
    # displayed, for example by `#inspect`, or in a web interface.
    #
    # An option is sensitive when its name is one of the supplied `sensitive_names`, or, as a precaution, contains
    # `passphrase`, `password`, `secret`, `token`, `credential`, `auth`, `apikey` or `privatekey`. Names are compared in
    # lower case, ignoring `_` and `-`, so that `:identity_key` matches the ssh option "IdentityKey", and the header
    # "X-Api-Key" contains `apikey`. The options in a Hash value, such as `ssh_options:` or `headers:`, are redacted the
    # same way, as are those in an Array value, whether its elements are Hashes or `[name, value]` pairs.
    def self.redact_options(options, sensitive_names = [])
      redact_hash(options, sensitive_names.map { |name| normalize_option_name(name) })
    end

    # Returns [true|false] whether the option of the supplied name holds a secret, as .redact_options decides it: its name
    # is one of the supplied `sensitive_names`, or contains one of the words that are always sensitive.
    def self.sensitive_option?(name, sensitive_names = [])
      key = normalize_option_name(name)
      sensitive_names.any? { |sensitive| normalize_option_name(sensitive) == key } || key.match?(SENSITIVE_NAME)
    end

    # Returns [Hash] the options of each stream, by its name, such as those supplied to `IOStreams::Stream#stream`, with
    # the value of each sensitive option replaced with FILTERED, as the format that the block returns for the name of the
    # stream decides, see `IOStreams::StreamFormat#redact_options`.
    #
    # Every value of a stream is replaced when the block returns nil, since no format can say which are sensitive, and
    # options that are not a Hash are replaced whole, since they cannot say which of their values are sensitive. Options
    # that are nil are kept.
    def self.redact_streams(streams)
      streams.to_h do |name, options|
        next [name, options] if options.nil?
        next [name, FILTERED] unless options.is_a?(Hash)

        format = yield(name)
        [name, format ? format.redact_options(options) : options.transform_values { FILTERED }]
      end
    end

    def self.redact_hash(options, sensitive)
      options.to_h { |name, value| [name, redact_option(name, value, sensitive)] }
    end
    private_class_method :redact_hash

    # Returns the value of the named option for display, see .redact_options.
    def self.redact_option(name, value, sensitive)
      key = normalize_option_name(name)
      return FILTERED if sensitive.include?(key) || key.match?(SENSITIVE_NAME)

      redact_value(value, sensitive)
    end
    private_class_method :redact_option

    # Returns the value with the options within it redacted, when it is a Hash or an Array, see .redact_options.
    def self.redact_value(value, sensitive)
      case value
      when Hash
        redact_hash(value, sensitive)
      when Array
        value.map do |element|
          if element.is_a?(Array) && element.size == 2 && (element.first.is_a?(String) || element.first.is_a?(Symbol))
            [element.first, redact_option(element.first, element.last, sensitive)]
          else
            redact_value(element, sensitive)
          end
        end
      else
        value
      end
    end
    private_class_method :redact_value

    def self.normalize_option_name(name)
      name.to_s.downcase.delete("_-")
    end
    private_class_method :normalize_option_name

    # Lazy load dependent gem so that it remains a soft dependency.
    #
    # A caller that loads the gem only when it is missing checks for a class or method of the gem, never its module
    # alone, which the version file of the gem defines without the rest, such as when Bundler evaluates the gemspec of a
    # gem from a `path:` or `git:` source. It checks rather than call this each time, since `require` in a Ractor other
    # than the main one waits for the main Ractor, even for a gem that is loaded.
    def self.load_soft_dependency(gem_name, stream_type, require_name = gem_name)
      require require_name
    rescue LoadError => e
      raise(LoadError, "Please install the gem '#{gem_name}' to support #{stream_type}. #{e.message}")
    end

    # Returns [true|false] whether the soft dependency is installed, loading it when it is, see .load_soft_dependency.
    #
    # Raises LoadError when the gem is installed but cannot be loaded, such as when a gem that it requires is missing,
    # so that a broken installation is reported, rather than treated as a gem that is not installed.
    def self.soft_dependency_installed?(gem_name, stream_type, require_name = gem_name)
      load_soft_dependency(gem_name, stream_type, require_name)
      true
    rescue LoadError => e
      raise unless e.cause.is_a?(LoadError) && e.cause.path == require_name

      false
    end

    # Text that is blank, see .blank_text?: empty, or only whitespace, as Rails' `String#blank?` matches it.
    BLANK_TEXT = /\A[[:space:]]*\z/
    private_constant :BLANK_TEXT

    # Returns [Regexp] the pattern of BLANK_TEXT in the supplied encoding, see .blank_text?.
    def self.blank_text_in(encoding)
      Regexp.new(BLANK_TEXT.source.encode(encoding), BLANK_TEXT.options | Regexp::FIXEDENCODING)
    end
    private_class_method :blank_text_in

    # The pattern of BLANK_TEXT in each encoding of text that it cannot be matched against, such as UTF-16LE, see
    # .blank_text?, built as the file is loaded, since a class-level cache could only be set in the main Ractor, see
    # .main_ractor?.
    ENCODED_BLANK_TEXTS = ::Encoding.list.reject { |encoding| encoding.ascii_compatible? || encoding.dummy? }.
                          to_h { |encoding| [encoding, blank_text_in(encoding).freeze] }.freeze
    private_constant :ENCODED_BLANK_TEXTS

    # Returns [true|false] whether the value is blank, by the rules of Rails' `Object#blank?`: nil, false, text that is
    # blank, see .blank_text?, or anything else that is empty, such as an empty Array or Hash. Any other value is not
    # blank, such as true or 0.
    #
    # Raises ArgumentError for text whose bytes are not valid in its encoding, as Rails does.
    def self.blank?(value)
      return true if value.nil?
      return blank_text?(value) if value.is_a?(String)

      value.respond_to?(:empty?) ? value.empty? : !value
    end

    # Returns [true|false] whether the text is blank, by the rules of Rails' `String#blank?`: empty, or only whitespace,
    # which is any Unicode whitespace, such as a no-break space (U+00A0) or an ideographic space (U+3000), not only a
    # space, tab, or line ending. A zero width space (U+200B) and a byte order mark (U+FEFF) are not whitespace. Text in
    # an encoding that is not ASCII compatible, such as UTF-16, is matched in its own encoding, as Rails matches it.
    #
    # Raises ArgumentError for text whose bytes are not valid in its encoding, as Rails does.
    def self.blank_text?(text)
      text.empty? || BLANK_TEXT.match?(text)
    rescue Encoding::CompatibilityError
      encoded_blank_text(text.encoding).match?(text)
    end

    # Returns [true|false] whether a value within a row or record is blank, so that it holds no data: nil, or text that
    # is blank, see .blank_text?. Any other value is data, such as false, 0, an empty Array, or text whose bytes are not
    # valid in its encoding, since it is not text that is known to be blank.
    def self.blank_value?(value)
      value.nil? || (value.is_a?(String) && value.valid_encoding? && blank_text?(value))
    end

    # Returns [true|false] whether a row or record is blank, so that it holds no data: nil, or an Array or Hash without
    # values, or whose every value is blank, see .blank_value?, such as the row of a line of CSV of only commas, or a
    # record of JSON whose every value is null. Reading treats it as a blank line in every format, see
    # `IOStreams::Tabular::Mapping`.
    def self.blank_row?(row)
      case row
      when nil then true
      when ::Hash then row.each_value.all? { |value| blank_value?(value) }
      when ::Array then row.all? { |value| blank_value?(value) }
      else false
      end
    end

    # Raises ArgumentError unless the value of the option of the supplied name is true or false, rather than take any
    # other value as truthy or falsy, so that a misspelled value, such as `"no"`, is reported.
    def self.check_boolean(name, value)
      return if [true, false].include?(value)

      raise(ArgumentError, "Invalid #{name} #{value.inspect}: supply true or false")
    end

    # Raises ArgumentError for a value of the option of the supplied name that is neither nil nor a positive Integer,
    # such as the number of the record that reading resumes at, see `IOStreams::Row::Reader`.
    def self.check_record_number(name, value)
      return if value.nil? || (value.is_a?(Integer) && value.positive?)

      raise(ArgumentError, "Invalid #{name} #{value.inspect}: supply the number of a record, counting from 1, or nil")
    end

    # Returns [Regexp] the pattern of blank text in the supplied encoding, see .blank_text?, from ENCODED_BLANK_TEXTS,
    # otherwise built for a dummy encoding, such as "UTF-16" without its byte order, for which Regexp raises.
    def self.encoded_blank_text(encoding)
      ENCODED_BLANK_TEXTS[encoding] || blank_text_in(encoding)
    end
    private_class_method :encoded_blank_text

    # Returns [Array<String>] the extensions of the file name, in lower case, for example `["csv", "gz"]` for `"Data.CSV.gz"`.
    # The name of the file before the first `.` is not an extension, so a file named `gz` has no extensions.
    def self.file_name_extensions(file_name)
      parts = matchable(PathName.basename(file_name.to_s)).sub(/\A\.+/, "").split(".")
      parts.shift
      parts.map(&:downcase)
    end

    # Returns [Symbol] the name of a file name extension, as it is registered, see `IOStreams.register_extension`, and as
    # the streams of a path are named, see `IOStreams::Builder`: in lower case, since the extensions of a file name are
    # compared without case, see .file_name_extensions, so `:GZ` and `"gz"` are `:gz`. Returns nil for nil.
    def self.extension_name(name)
      name.to_s.downcase.to_sym unless name.nil?
    end

    # The names of a path, which `::File.join`, `::File.dirname` and `::File.extname` join and split, apart from where
    # they change a name that is not valid UTF-8, as JRuby's do, see FILE_KEEPS_NAMES, where it joins and splits them by
    # their bytes, as CRuby does.
    module PathName
      # The byte of the separator of the names in a path, `/`, which every encoding that a path can be in, those that are
      # ASCII-compatible, holds as this byte, see .join.
      SEPARATOR = "/".ord
      private_constant :SEPARATOR

      # The byte of the `.` that starts the extension of a name, see .extname.
      DOT = ".".ord
      private_constant :DOT

      # The names `.` and `..` as bytes, which name the directory itself and its parent, see .stays_within?.
      DOT_NAMES = [".".b.freeze, "..".b.freeze].freeze
      private_constant :DOT_NAMES

      # The first of the characters that replace the bytes above 127 of a name, see .keeping_bytes: U+0100 onwards, which
      # are valid UTF-8, and above every byte.
      BYTE_CHARACTERS = 0x100
      private_constant :BYTE_CHARACTERS

      # Whether `::File.join`, `::File.dirname`, `::File.extname` and `::File.basename` keep the bytes of a name that is
      # not valid UTF-8, as CRuby does, rather than changing them, as JRuby does, see
      # https://github.com/jruby/jruby/issues/9880, such as the name of a file in Latin-1 that SFTP lists as bytes, or
      # that IOStreams labels as UTF-8, so that the path no longer names the file. Found by what they do, so that
      # IOStreams uses them again once JRuby keeps the bytes.
      FILE_KEEPS_NAMES =
        begin
          name  = "a\xE9".b
          label = name.dup.force_encoding(Encoding::UTF_8)
          ::File.join(name, name).b == "a\xE9/a\xE9".b && ::File.dirname("#{name}/x").b == name &&
            ::File.extname("x.".b + name).b == ".a\xE9".b && ::File.basename("x/#{label}").b == name
        end

      # Returns [String] the supplied names joined into a path, as `::File.join` joins Strings: with one `/` between
      # each name and the next, whose separators decide which are kept, keeping the bytes and the encoding of each name,
      # where `::File.join` does, see FILE_KEEPS_NAMES, otherwise by .join_names.
      def self.join(*names)
        FILE_KEEPS_NAMES ? ::File.join(*names) : join_names(names)
      end

      # Returns [String] the directory of the supplied path, as `::File.dirname` returns it, see .join.
      def self.dirname(path)
        FILE_KEEPS_NAMES ? ::File.dirname(path) : dirname_of(path)
      end

      # Returns [String] the extension of the last name of the supplied path, as `::File.extname` returns it, see .join.
      def self.extname(path)
        FILE_KEEPS_NAMES ? ::File.extname(path) : extname_of(path)
      end

      # Returns [String] the last name of the supplied path, as `::File.basename` returns it, without the supplied
      # suffix when it ends with it, see .join.
      def self.basename(path, suffix = nil)
        return basename_of(path, suffix) unless FILE_KEEPS_NAMES

        suffix.nil? ? ::File.basename(path) : ::File.basename(path, suffix)
      end

      # Returns [true|false] whether the supplied name is a single name within a directory, such as an entry that SFTP
      # lists: not empty, `.` or `..`, and without a `/`, or a NUL, which no file system holds in a name. Its bytes are
      # compared, so a name that is not valid in its encoding is checked too.
      def self.element?(name)
        bytes = name.b
        !(bytes.empty? || bytes == "." || bytes == ".." || bytes.include?("/") || bytes.include?("\0"))
      end

      # Returns [true|false] whether the supplied relative name, such as an S3 key within the prefix that listed it,
      # stays within any directory that it is joined onto, by `IOStreams::Path#join`, `File.join` or `Pathname#+`, and
      # names the same file, as a local path does: it is not empty, has no `.` or `..` name and no NUL, and does not
      # start with `/`, which `Pathname#+` takes as an absolute name. A repeated `/` after its first name, such as in
      # `2024//a.csv`, stays within the directory, though a local path reads it as `2024/a.csv`.
      #
      # Names are split at `/` only, so a `\` that Windows takes as a separator is not checked, and `File.expand_path`
      # takes a name that starts with `~` as a home directory, so prefix such a name with `./` before expanding it.
      def self.stays_within?(name)
        bytes = name.b
        return false if bytes.empty? || bytes.start_with?("/") || bytes.include?("\0")

        !bytes.split("/").intersect?(DOT_NAMES)
      end

      # Returns [String] the bytes of the name that the block returns for the supplied names, which it yields as they
      # are where `::File` keeps the bytes of a name that is not valid UTF-8, see FILE_KEEPS_NAMES, otherwise as valid
      # UTF-8, each byte above 127 replaced with a character of its own, which the bytes of the name that it returns
      # are found from again. So that `Pathname`, which joins and splits names with `::File`, such as for `#cleanpath`,
      # keeps the bytes, since a path is split and joined only at `/` and `.`, which the replacement keeps.
      def self.keeping_bytes(*names)
        return yield(*names).b if FILE_KEEPS_NAMES

        valid = names.map { |name| name.b.unpack("C*").map { |byte| byte < 0x80 ? byte : BYTE_CHARACTERS + byte }.pack("U*") }
        yield(*valid).unpack("U*").map { |code| code < BYTE_CHARACTERS ? code : code - BYTE_CHARACTERS }.pack("C*")
      end

      # Returns [String] the supplied Strings joined into a path, as CRuby's `File.join` joins them on POSIX, by their
      # bytes: each name after the first is joined to the path so far with one `/`, unless the path ends with `/`, when
      # it is added as it is, or the name starts with `/`, when the path loses its trailing `/` before it. The path starts
      # in the encoding of the first name, and takes that of a name whose text needs it, as for `String#<<`, which raises
      # `Encoding::CompatibilityError` for names that have no encoding in common.
      #
      # Used where `::File.join` changes names, see .join, and public, so that its tests compare it with CRuby's.
      def self.join_names(names)
        joined = String.new(encoding: names.first&.encoding || Encoding::BINARY)
        names.each_with_index do |name, index|
          if index.positive?
            tail = trailing_separators(joined)
            if name.getbyte(0) == SEPARATOR
              joined = joined.byteslice(0, tail)
            elsif tail == joined.bytesize
              joined << "/"
            end
          end
          joined << name
        end
        joined
      end

      # Returns [String] the directory of the supplied path, as CRuby's `File.dirname` returns it on POSIX, by its bytes:
      # the path before the separators of its last name, `/` for a path of only separators, or `.` for a single name, in
      # the encoding of the path.
      #
      # Used where `::File.dirname` changes names, see .dirname, and public, so that its tests compare it with CRuby's.
      def self.dirname_of(path)
        root   = leading_separators(path)
        start  = root > 1 ? root - 1 : 0
        finish = last_separator(path, root) || root
        return String.new(".", encoding: path.encoding) if finish == start

        path.byteslice(start, finish - start)
      end

      # Returns [String] the extension of the last name of the supplied path, as CRuby's `File.extname` returns it on
      # POSIX, by its bytes: from its last `.`, unless only dots start the name, in the encoding of the path, or an
      # empty String when it has none.
      #
      # Used where `::File.extname` changes names, see .extname, and public, so that its tests compare it with CRuby's.
      def self.extname_of(path)
        separator = last_separator(path, 0)
        position  = separator ? separator + 1 : 0
        position += 1 while position < path.bytesize && path.getbyte(position) == SEPARATOR
        position += 1 while position < path.bytesize && path.getbyte(position) == DOT
        dot = nil
        while position < path.bytesize
          byte = path.getbyte(position)
          break if byte == SEPARATOR

          dot = position if byte == DOT
          position += 1
        end
        return "".b if dot.nil?

        path.byteslice(dot, position - dot)
      end

      # Returns [String] the last name of the supplied path, as CRuby's `File.basename` returns it on POSIX, by its
      # bytes: the name after its last separators, without the separators at its end, `/` for a path of only
      # separators, in the encoding of the path. The supplied suffix is removed when the name ends with it, `.*` removes
      # the extension of the name, see .extname, and a character followed by `*` removes the name from the last of that
      # character, unless that would leave nothing. A suffix without an encoding in common with the path is not
      # removed.
      #
      # Raises ArgumentError, as CRuby does, when the first character of the suffix, or for a character followed by
      # `*`, a character of the name, is not valid in the encoding that they have in common.
      #
      # Used where `::File.basename` changes names, see .basename, and public, so that its tests compare it with CRuby's.
      def self.basename_of(path, suffix = nil)
        return path.dup if path.empty?

        start = leading_separators(path)
        return path.byteslice(start - 1, 1) if start == path.bytesize

        separator = last_separator(path, start)
        if separator
          start = separator
          start += 1 while path.getbyte(start) == SEPARATOR
        end
        length   = trailing_separators(path) - start
        encoding = suffix && Encoding.compatible?(path, suffix)
        kept     = encoding ? without_suffix(path, start, length, suffix.dup.force_encoding(encoding)) : 0
        path.byteslice(start, kept.positive? ? kept : length)
      end

      # Returns [Integer] the number of bytes of the name of the supplied length, from the supplied position of the
      # supplied path, that are kept once the supplied suffix is removed, see .basename_of, or 0 when the suffix is not
      # removed, as CRuby's `rmext` does.
      def self.without_suffix(path, start, length, suffix)
        return 0 if suffix.empty?

        first = valid_character(suffix[0])
        if suffix.bytesize == first.bytesize + 1 && suffix.getbyte(first.bytesize) == "*".ord
          return stem_length(path, start, length) if first == "."

          name  = valid_character(path.byteslice(start, length).force_encoding(suffix.encoding))
          index = name.rindex(first)
          return index ? name[0, index].bytesize : length
        end
        return length if length < suffix.bytesize

        from = start + length - suffix.bytesize
        return 0 unless character_start?(path, from, suffix.encoding)

        path.byteslice(from, suffix.bytesize).b == suffix.b ? length - suffix.bytesize : 0
      end

      # Returns [String] the supplied text.
      #
      # Raises ArgumentError when it is not valid in its encoding, as CRuby does when it reads its characters.
      def self.valid_character(text)
        return text if text.valid_encoding?

        raise(ArgumentError, "invalid byte sequence in #{text.encoding}")
      end
      private_class_method :valid_character
      private_class_method :without_suffix

      # Returns [Integer] the number of bytes of the name of the supplied length, from the supplied position of the
      # supplied path, before its extension, see .extname_of: before its last `.`, unless only dots start the name.
      def self.stem_length(path, start, length)
        position = start
        position += 1 while position - start < length && path.getbyte(position) == DOT
        dot = nil
        while position - start < length
          dot = position if path.getbyte(position) == DOT
          position += 1
        end
        dot ? dot - start : length
      end
      private_class_method :stem_length

      # Returns [true|false] whether a character of the supplied path, read in the supplied encoding, starts at the
      # supplied position: always for a single byte encoding, and for UTF-8 unless its byte continues a character.
      def self.character_start?(path, position, encoding)
        return true unless encoding == Encoding::UTF_8

        !(0x80..0xBF).cover?(path.getbyte(position))
      end
      private_class_method :character_start?

      # Returns [Integer] the number of bytes of the supplied path before the separators at its end.
      def self.trailing_separators(path)
        tail = path.bytesize
        tail -= 1 while tail.positive? && path.getbyte(tail - 1) == SEPARATOR
        tail
      end
      private_class_method :trailing_separators

      # Returns [Integer] the number of separators at the start of the supplied path.
      def self.leading_separators(path)
        count = 0
        count += 1 while count < path.bytesize && path.getbyte(count) == SEPARATOR
        count
      end
      private_class_method :leading_separators

      # Returns [Integer] the position of the first of the last separators of the supplied path, from the supplied
      # position on, that a name follows, or nil when it has none, as CRuby's `strrdirsep` finds it.
      def self.last_separator(path, from)
        last     = nil
        position = from
        while position < path.bytesize
          if path.getbyte(position) == SEPARATOR
            separator = position
            position += 1 while position < path.bytesize && path.getbyte(position) == SEPARATOR
            break if position >= path.bytesize

            last = separator
          else
            position += 1
          end
        end
        last
      end
      private_class_method :last_separator
    end

    # Returns [String] the supplied string, or its bytes when it is not valid in its encoding, so that a Regexp,
    # `split` or `File.fnmatch?` can be applied to it, since Ruby raises ArgumentError for those otherwise.
    #
    # For example the name of a file that a program wrote in Latin-1 to a file system of UTF-8 names, such as
    # `caf\xE9.csv` on Linux, is not valid UTF-8. Its bytes are used as they are, so that the file can still be
    # found, matched and opened by its name.
    def self.matchable(string)
      string.valid_encoding? ? string : string.b
    end

    # Returns [String] the supplied string as valid UTF-8, to display or log it: a binary string is read as UTF-8,
    # and each byte that is still not valid UTF-8 is shown as `\xHH`, as `String#inspect` shows it.
    #
    # For example the name of a file in Latin-1, `caf\xE9.csv`, is displayed as "caf\\xE9.csv".
    def self.display_text(string)
      text = string.encoding == Encoding::BINARY ? string.dup.force_encoding(Encoding::UTF_8) : string
      return text if text.valid_encoding?

      text.scrub { |bytes| bytes.unpack("C*").map { |byte| format("\\x%02X", byte) }.join }
    end

    # Returns [String] the Ruby of the supplied value, as `#inspect` writes it, with each format character of Unicode,
    # such as a right-to-left override (U+202E), a zero-width space or U+FEFF, written as `\u{202E}`, so that Ruby
    # written for a person to review, see `IOStreams::Contract.to_dsl`, reads as Ruby parses it (Trojan Source,
    # CVE-2021-42574). `#inspect` already escapes line and paragraph separators, and leaves other text readable, such
    # as `€`. A Symbol of a format character is quoted, since `Symbol#inspect` writes it without quotes.
    def self.visible_inspect(value)
      text = value.is_a?(Symbol) && FORMAT_CHARACTER.match?(value.to_s) ? ":#{value.to_s.inspect}" : value.inspect
      text.gsub(FORMAT_CHARACTER) { |char| format("\\u{%X}", char.ord) }
    end

    # A format character of Unicode, see .visible_inspect.
    FORMAT_CHARACTER = /\p{Cf}/
    private_constant :FORMAT_CHARACTER

    # Yields the path to a temporary file_name.
    #
    # The file is not created, and is deleted upon completion if present.
    #
    # Only the name is chosen within `Dir::Tmpname.create`, which retries whenever its block raises
    # `Errno::EEXIST`, so that the supplied block is never run again when it raises `Errno::EEXIST` itself.
    def self.temp_file_name(basename, extension = "")
      file_name = ::Dir::Tmpname.create([basename, extension], IOStreams.temp_dir,
                                        max_try: MAX_TEMP_FILE_NAME_ATTEMPTS) do |tmpname|
        raise(Errno::EEXIST, tmpname) if ::File.exist?(tmpname) || ::File.symlink?(tmpname)
      end

      begin
        yield(file_name)
      ensure
        ::FileUtils.rm_f(file_name)
      end
    end

    # Returns [true|false] whether the value names a file rather than being an IO: a String, or a Pathname, such as
    # `Rails.root.join("data.csv")`, so that it is read as the file it names, rather than as an IO.
    def self.file_name?(value)
      value.is_a?(String) || (defined?(::Pathname) && value.is_a?(::Pathname)) || false
    end

    # Returns a copy of the value, whose Hashes, Arrays and Strings are copies too, so that changing the copy, such as
    # the options of a copy of a path, does not change the value. Any other value, such as a Proc or a Symbol, is
    # returned as it is.
    def self.deep_copy(value)
      case value
      when Hash then value.to_h { |key, item| [key, deep_copy(item)] }
      when Array then value.map { |item| deep_copy(item) }
      when String then value.dup
      else value
      end
    end

    # Returns a copy of the value whose Hashes, within it too, have String keys, such as a schema to store as JSON or BSON
    # holds it, see `IOStreams::Slice#to_h`.
    def self.string_keys(value)
      case value
      when Hash then value.to_h { |key, item| [key.is_a?(Symbol) ? key.name : key, string_keys(item)] }
      when Array then value.map { |item| string_keys(item) }
      else value
      end
    end

    # Returns [true|false] whether class-level state can be set here, such as a value that a class remembers once for
    # each process: always, apart from in a Ractor other than the main Ractor, which can never set the instance
    # variables of a class or module, so that a class remembers such a value only when this is true, and finds it again
    # otherwise. JRuby has no Ractors.
    def self.main_ractor?
      !defined?(::Ractor) || ::Ractor.current.equal?(::Ractor.main)
    end

    # Returns the value deeply frozen, with every object within it, so that every Ractor can read it, such as a constant
    # of a Hash of Arrays, or a lambda that reads only its arguments and constants. It freezes the value itself rather
    # than a copy, so supply only a value that holds nothing but objects of IOStreams' own: never one that a caller
    # supplied, see .frozen_copy, nor an object that another library caches or shares, such as the `Gem::Version`s that
    # RubyGems caches for the whole process, which a `Gem::Requirement` holds. JRuby has no Ractors, so there it freezes
    # only the value.
    def self.shareable(value)
      defined?(::Ractor) ? ::Ractor.make_shareable(value) : value.freeze
    end

    # Returns a frozen copy of the value, whose Hashes, Arrays and Strings are frozen copies too, so that freezing an
    # object that holds options does not freeze the objects that the caller supplied. Any other value, such as a Proc
    # or a Symbol, is returned as it is.
    def self.frozen_copy(value)
      case value
      when Hash then value.to_h { |key, item| [frozen_copy(key), frozen_copy(item)] }.freeze
      when Array then value.map { |item| frozen_copy(item) }.freeze
      when String then value.frozen? ? value : value.dup.freeze
      else value
      end
    end

    # Returns [File] the open local file that the IO reads or writes: the IO itself when it is a `File`, or the file of a
    # `Tempfile`, which delegates to it, also within the `IOStreams::BytesOutput` that the streams write the IO
    # supplied to `IOStreams.stream` through. Returns nil for any other IO, such as a pipe, a socket or a StringIO, and
    # for a file that is closed. A delegator of a `Tempfile` is not unwrapped any further, since it can change what is
    # read, such as by decoding it, so that it is read through its own methods.
    def self.local_file(io)
      io   = io.__getobj__ if io.is_a?(BytesOutput)
      file = defined?(::Delegator) && io.is_a?(::Delegator) ? io.__getobj__ : io
      file if file.is_a?(::File) && !file.closed?
    end

    # Returns [String] the absolute name of the local file that the IO reads, see .local_file, so that a reader that
    # only works on files, such as zip, can open the file itself instead of a temp copy of it.
    #
    # Only when the IO is a regular file at its start, and its name still refers to it, which for example a
    # relative name no longer does after the current directory changes.
    # Returns nil for any other IO, such as a pipe, a socket or a StringIO.
    #
    # The name is absolute so that it still refers to the file when the current directory changes before the
    # reader opens it.
    def self.local_file_name(io)
      file = local_file(io)
      return unless file&.path

      name = ::File.absolute_path(file.path)
      name if file.stat.file? && file.pos.zero? && ::File.identical?(file, name)
    rescue SystemCallError
      nil
    end

    # Returns [true|false] whether the value responds to `#call`, and its `#parameters` name no required parameter and
    # no required keyword, so that it can be called with no arguments. A Proc that is not a lambda has no required
    # parameter, since it takes nil for each argument that it is not given, but it can have a required keyword.
    #
    # Only asks the value whether it responds to `#call`, and otherwise looks at it with the methods of `Kernel`, since
    # an object that can be called may have methods of the same names, such as a Struct with a `method` member, or none,
    # such as a mock. Returns true when `#parameters` cannot be found, such as for an object that answers `#call` with
    # `method_missing`, and when they say nothing of what is required, such as for a delegator or a method of Java,
    # since only calling it tells.
    def self.callable_without_arguments?(value)
      return false unless value.respond_to?(:call)

      # Module#=== asks the class, rather than the value, which can lack #is_a?
      call = ::Proc === value || ::Method === value ? value : kernel_method(value, :call) # rubocop:disable Style/CaseEquality
      call.nil? || call.parameters.none? { |type, _name| %i[req keyreq].include?(type) }
    end

    # Returns [Method] the method of the value of that name, found with `Kernel#method`, rather than the value's own
    # `#method`, or nil when it cannot be found.
    def self.kernel_method(value, name)
      ::Kernel.instance_method(:method).bind_call(value, name)
    rescue ::NameError, ::TypeError
      nil
    end
    private_class_method :kernel_method

    # Returns [true|false] whether the current thread is being killed, such as by `Thread#kill`, and is running its
    # `ensure` blocks, since killing a thread raises no exception that it can rescue.
    def self.thread_aborting?
      Thread.current.status == "aborting"
    end

    # Yields, then calls `finish`, such as to copy or upload what the block wrote, once the block returns, including
    # when it leaves early, such as with `break`, which keeps what was written so far. Calls `abort` instead, such as to
    # remove what the block wrote, when it raises, or its thread is killed while it runs, since what it wrote is not
    # complete.
    #
    # A thread that was already being killed when the block started, such as one whose `ensure` block writes a file as
    # it stops, cannot be killed again, see .thread_aborting?, so the block ran to its end, and is finished.
    #
    # The writer of a format that an application registers, which cannot call this internal method, calls
    # `IOStreams::Writer.finish_or_abort`, which calls it.
    #
    # Returns the result of the block.
    def self.finish_or_abort(finish: nil, abort: nil)
      aborting = thread_aborting?
      failed   = false
      begin
        yield
      rescue Exception # rubocop:disable Lint/RescueException -- so that no error finishes what the block did not
        failed = true
        raise
      ensure
        if failed || (!aborting && thread_aborting?)
          abort&.call
        else
          finish&.call
        end
      end
    end

    # Yields the name of a new, empty temporary file that only the current user can read or write.
    #
    # The file is created exclusively, so that an existing file, or a link planted in a shared
    # temp directory, is never written to. Only a name collision when creating the file is retried,
    # and the file is only deleted once it was created here, so that another process's file is never removed.
    #
    # Parameters:
    #   purpose: [String]
    #     What the file holds, such as "the download of s3://bucket/a.csv", which is logged at debug level
    #     via `IOStreams.logger` when the file is created. Its size is logged when it is deleted.
    #
    # Returns the value from the block.
    def self.private_temp_file(basename, extension = "", purpose:)
      file_name = ::Dir::Tmpname.create([basename, extension], IOStreams.temp_dir,
                                        max_try: MAX_TEMP_FILE_NAME_ATTEMPTS) do |tmpname|
        ::File.open(tmpname, ::File::WRONLY | ::File::CREAT | ::File::EXCL, 0o600, &:close)
      end
      IOStreams.logger&.debug { "Created temp file #{file_name} for #{purpose}" }

      begin
        yield(file_name)
      ensure
        IOStreams.logger&.debug { "Deleting temp file #{file_name}, which held #{::File.size?(file_name).to_i} bytes" }
        ::FileUtils.rm_f(file_name)
      end
    end

    # Parses an S3, SFTP or other url whose path is the name of an object or file as it is, see `.escape`.
    #
    # Also answers the parts of such a url, by its bytes, so that a url with a name that is not valid UTF-8 can be
    # taken apart and put together again, see `.authority`, `.split`, `.root`, `.without_userinfo_or_query` and
    # `.encode_path`.
    class URI
      attr_reader :scheme, :hostname, :path, :user, :password, :port, :query, :fragment

      # A space, a control character, or a byte of a character that is not ASCII, none of which `::URI` parses.
      UNPARSEABLE_BYTE           = /[^\x21-\x7E]/n
      # The characters that `::URI` does not parse in a path, but that a file name can hold, such as `report [1].csv`.
      UNPARSEABLE_PATH_CHARACTER = /["<>\[\\\]^`{|}]/n
      # Each byte that `::URI` does not parse in a user name or password: any but a letter, a digit, `-._~!$&'()*+,;=`,
      # and `:` between them. Includes `%`, so that a user name or password is taken as it is, see `#user`.
      UNPARSEABLE_USERINFO_BYTE  = /[^A-Za-z0-9\-._~!$&'()*+,;=:]/n
      # The scheme, the user name and password, which end at the last `@`, and the host and port of a url.
      # The host can be an IPv6 address within `[` and `]`.
      AUTHORITY                  = %r{\A(?<scheme>[^:/?#]+://)(?:(?<userinfo>[^/?#]*)@)?(?<host>[^/?#]*)}n
      # The characters that `.new` reads in a path as an escape, the query or a fragment, see `.encode_path`.
      PATH_DELIMITER             = /[%?#]/n
      # The characters that RFC 3986 calls unreserved, which a url can hold anywhere as they are, see `.normalize_escapes`.
      UNRESERVED                 = /\A[A-Za-z0-9\-._~]\z/n
      private_constant :UNPARSEABLE_BYTE, :UNPARSEABLE_PATH_CHARACTER, :UNPARSEABLE_USERINFO_BYTE, :AUTHORITY,
                       :PATH_DELIMITER, :UNRESERVED

      # The user name and password are as they are in the url, including any character that is not ASCII, or `@`,
      # rather than percent-decoded, as they always have been, so that a password such as `p%41ss` is unchanged.
      #
      # Raises ArgumentError when the host has a space, or a character that is not ASCII, or when the url cannot be
      # parsed, see `.parse`.
      def initialize(url)
        uri       = self.class.parse(self.class.escape(url), name: url)
        @scheme   = uri.scheme
        @hostname = uri.hostname
        # Unlike a query string, `+` in a path is not a space.
        @path     = ::URI.decode_uri_component(uri.path)
        @user     = uri.user && ::URI.decode_uri_component(uri.user)
        @password = uri.password && ::URI.decode_uri_component(uri.password)
        @port     = uri.port
        @fragment = uri.fragment
        return unless uri.query

        @query = {}
        ::URI.decode_www_form(uri.query).each { |key, value| @query[key] = value }
      rescue ::URI::InvalidURIError
        # Without the url, which can hold a password, as the cause, since its message is the url.
        raise(ArgumentError, self.class.unparseable(url), cause: nil)
      end

      # Returns [::URI::Generic] the url parsed by `::URI`.
      #
      # Raises ArgumentError when it cannot be parsed, rather than `URI::InvalidURIError`, whose message is the whole
      # url, which can hold a password, or the signature of a pre-signed url in its query. The message names the url,
      # or the supplied name of it, without them, see `.redact`.
      def self.parse(url, name: url)
        ::URI.parse(url)
      rescue ::URI::InvalidURIError
        raise(ArgumentError, unparseable(name), cause: nil)
      end

      # Returns [ArgumentError] for a url that a path of the kind, such as "S3", cannot use, naming the url without
      # its user name, password, query or fragment, see `.without_userinfo_or_query`, and the problem with it.
      def self.invalid(kind, url, problem)
        ArgumentError.new("Invalid #{kind} url #{Utils.display_text(without_userinfo_or_query(url)).inspect}: #{problem}")
      end

      # Returns [String] the message for a url that cannot be parsed, see `.parse`.
      def self.unparseable(url)
        "Invalid url #{redact(url).inspect}: it cannot be parsed. Percent-encode a character that a url cannot hold, " \
          "such as a space as '%20'. For an SFTP or HTTP url, supply a user name or password that has a '/', '?' or " \
          "'#' with the username: and password: arguments."
      end

      # Returns [String] a url that cannot be parsed without anything that could be its user name, password, query or
      # fragment, since its parts cannot be told apart: what is before the last `@` after its scheme is replaced with
      # `[FILTERED]`, and what follows the first `?` or `#` after that is removed. A password can hold a `/`, `?`, `#`
      # or `@`, so they cannot end it.
      def self.redact(url)
        text = Utils.display_text(url.to_s)
        scheme, separator, rest = text.partition("://")
        return text.sub(/[?#].*\z/m, "") if separator.empty?

        _userinfo, at, after = rest.rpartition("@")
        rest = "#{Utils::FILTERED}@#{after}" unless at.empty?
        "#{scheme}://#{rest.sub(/[?#].*\z/m, '')}"
      end

      # Returns [String] the url with each byte that `::URI` cannot parse percent-encoded, to be decoded again with
      # its path, since the path of an S3 or SFTP url is the name of the object or file as it is, such as
      # `s3://bucket/café [1].csv`. A `%`, `?` or `#` in the path is not encoded, since it starts an escape, the query
      # or a fragment. Each byte of the user name and password that `::URI` cannot parse, including `%`, is encoded, to
      # be decoded again, see `#user`.
      #
      # Raises ArgumentError when the host has a space, or a character that is not ASCII, which no store accepts.
      def self.escape(url)
        bytes     = url.b
        authority = AUTHORITY.match(bytes)
        path      = percent_encode(percent_encode(authority ? authority.post_match : bytes, UNPARSEABLE_BYTE),
                                   UNPARSEABLE_PATH_CHARACTER)
        "#{escape_authority(authority)}#{path}".force_encoding(Encoding::UTF_8)
      end

      # Returns [String] the scheme, user name, password, host and port of the url, such as
      # `sftp://jack:secret@example.org:2222`, as they are in the url, or an empty string when it has no scheme.
      def self.authority(url)
        AUTHORITY.match(url.b).to_s.dup.force_encoding(url.encoding)
      end

      # Returns [Array(String, String, String)] the url in three parts, which join to make it again: its scheme, user
      # name, password, host and port, see `.authority`, its path, as it is written, and its query and fragment, such
      # as `["s3://bucket", "/data/*.csv", "?request_payer=requester"]`. A name that is not a url is all path.
      def self.split(url)
        authority = AUTHORITY.match(url.b)
        return ["", url, ""] unless authority

        path, rest = authority.post_match.match(/\A([^?#]*)(.*)\z/mn).captures
        [authority.to_s, path, rest].map { |part| part.force_encoding(url.encoding) }
      end

      # Returns [String] the name that a path of a url, as it is written, holds, such as `a#b.csv` for `a%23b.csv`,
      # decoded as `.new` decodes it.
      def self.decode_path(path)
        ::URI.decode_uri_component(path)
      end

      # Returns [String] the url with the path `/` when it has no path, such as `sftp://host` or `https://host?a=1`,
      # so that the root of a host is always written the same way, like the root of an S3 bucket, `s3://bucket/`.
      def self.root(url)
        authority = AUTHORITY.match(url.b)
        return url unless authority&.post_match&.match?(/\A(?:[?#]|\z)/n)

        "#{authority}/#{authority.post_match}".force_encoding(url.encoding)
      end

      # Returns [String] the url without its user name, password, query or fragment, which can hold credentials or
      # ssh options such as a key, so that it can be displayed, such as `sftp://example.org/data/a.csv`.
      def self.without_userinfo_or_query(url)
        bytes     = url.b
        authority = AUTHORITY.match(bytes)
        origin    = authority ? "#{authority[:scheme]}#{authority[:host]}" : ""
        path      = (authority ? authority.post_match : bytes).sub(/[?#].*\z/mn, "")
        "#{origin}#{path}".force_encoding(url.encoding)
      end

      # Returns [String] the name as the path of a url, with each `%`, `?` and `#` percent-encoded, so that `.new`
      # parses the path of the url as the name again, such as `a%23b.csv` for the file `a#b.csv`.
      # Every other character is as it is, see `.escape`.
      def self.encode_path(name)
        percent_encode(name.b, PATH_DELIMITER).force_encoding(name.encoding)
      end

      # Returns [String] the host and port as a url writes them, such as `example.org:2222`: an IPv6 address within `[`
      # and `]`, such as `[::1]:2222`, so that the port is not read as part of it, and without the port when it is the
      # supplied default port.
      def self.host_and_port(hostname, port, default_port)
        host = hostname.include?(":") ? "[#{hostname}]" : hostname
        port == default_port ? host : "#{host}:#{port}"
      end

      # Returns [String] the supplied part of a url, such as its path or query, with each percent-encoded character
      # spelled as RFC 3986 normalizes it: a letter, digit, `-`, `.`, `_` or `~`, which a url can hold anywhere as it is,
      # is decoded, since it is the same as its percent-encoding, so `%7E` is `~`, and the hexadecimal digits of any
      # other are in upper case, so `%2f` is `%2F`. Any other character is not the same as its percent-encoding, such as
      # `/` and `%2F`, so they are kept apart.
      def self.normalize_escapes(text)
        text.gsub(/%\h\h/) do |escape|
          character = escape.delete_prefix("%").hex.chr
          character.match?(UNRESERVED) ? character : escape.upcase
        end
      end

      # Returns [String] the scheme, user name, password, host and port of the url that `::URI` can parse.
      def self.escape_authority(authority)
        return "" unless authority

        host = authority[:host]
        if host.match?(UNPARSEABLE_BYTE)
          # Without the url, which can hold a password.
          raise(ArgumentError,
                "The host of a url cannot have a space or a character that is not ASCII: " \
                "#{Utils.display_text(host).inspect}. Supply an international domain name in its ASCII form, " \
                "which starts with 'xn--'.")
        end

        userinfo = authority[:userinfo] && "#{percent_encode(authority[:userinfo], UNPARSEABLE_USERINFO_BYTE)}@"
        "#{authority[:scheme]}#{userinfo}#{host}"
      end

      def self.percent_encode(bytes, pattern)
        bytes.gsub(pattern) { |byte| format("%%%02X", byte.ord) }
      end

      private_class_method :escape_authority, :percent_encode, :redact
    end
  end
end
