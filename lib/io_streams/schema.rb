# frozen_string_literal: true

require "json"

module IOStreams
  # The fields of the rows and records of a tabular file and the type of each one, described with a Frictionless Table
  # Schema, see https://datapackage.org/standard/table-schema/, so that reading rows and records returns each value
  # as its type, such as an Integer or a Date, and writing them writes each value in the text form of its type.
  #
  # Supply a schema with `IOStreams::Stream#schema`, as a Hash, or as the path or url of a JSON file. It applies to
  # every tabular format. A fixed width file also needs the `width` of each field, which IOStreams adds to the
  # properties of Frictionless, see `IOStreams::Schema::Field`.
  #
  # The columns of a file are matched to the fields by their names, see #field_for, and the keys of each record that is
  # read are the names of its fields. The columns that the schema does not list are skipped when `fieldsMatch` allows
  # them, or kept with `extraColumns`, see `IOStreams::Schema::Columns`.
  #
  # Properties at the top level of the schema:
  #   fields: [Array<Hash>]
  #     The fields, in the order of the columns of the file, see `IOStreams::Schema::Field`.
  #
  #   fieldsMatch: [String]
  #     How the columns of the file must match the fields, as Frictionless defines it:
  #       "exact":    the columns are the fields, in the same order.
  #       "equal":    the columns are the fields, in any order.
  #       "subset":   the columns include every field, and the columns that the schema does not list are skipped.
  #       "superset": every column is a field, but a field can be missing.
  #       "partial":  at least one column is a field, and the columns that the schema does not list are skipped.
  #     Whatever its value, a field whose `constraints` are `required` must be one of the columns, see
  #     `IOStreams::Schema::Field`. A format whose records supply their own keys, such as JSON, applies it to the keys
  #     of each record, in any order. The columns of a file without a header row, see `header`, are the fields in
  #     order, so for a format with a header row, such as CSV, it only accepts "exact". A fixed width file always has
  #     every field, in order.
  #     Default: "exact"
  #
  #   header: [true|false]
  #     Whether the file has a header row, as the `header` of a Frictionless Table Dialect says. When false, the
  #     columns of a file of a format with a header row, such as CSV, are the fields, in order: reading takes every line
  #     as a row, and writing writes no header row, and the fields in order, so the schema needs fields, and fieldsMatch
  #     "exact", see #check_fields_in_order. A format without a header row, such as JSON or fixed width, ignores it.
  #     Default: true
  #
  #   width: [Integer|"remainder"]
  #     The width of every line of a fixed width file, when it ends after the last field, such as after a filler.
  #     "remainder" accepts lines of any length, ignoring what follows the last field.
  #     Default: the end of the last field.
  #
  #   keyType: [String]
  #     How the key of each field in the records read is formed from its name, which IOStreams adds to the properties
  #     of Frictionless, see #key_for:
  #       "string":         the name as a String, such as "zip" for the name :zip.
  #       "cleansed":       the name once cleansed as a header row without a schema is, see .cleansed, such as
  #                         "first_name" for the name "First Name".
  #       "symbol":         the name as a Symbol, such as :zip for the name "zip", so that a schema held as JSON, whose
  #                         names are Strings, reads Symbol keys.
  #       "cleansedSymbol": the cleansed name as a Symbol, such as :first_name for the name "First Name".
  #     The names of the fields are still the columns of the header row written, and the keys of the records written
  #     can be the keys that it forms, as well as the names, see #field_for.
  #     Default: the names as they are given, a String or a Symbol.
  #
  #   missingValues: [Array<String|Hash>]
  #     The text that is a missing value of every field, read as nil, as Frictionless defines it, such as
  #     `["", "NA"]`, or objects of the text and a label, such as `[{value: "-99", label: "Refused"}]`, see
  #     `IOStreams::Schema::MissingValues`. A field with its own `missingValues` replaces them, see
  #     `IOStreams::Schema::Field`.
  #     Default: `[""]`
  #
  #   primaryKey: [String|Array<String>]
  #     The field, or fields, whose values identify each record, as Frictionless defines it: the value of each record,
  #     of every field together, must be unique within the file, and each field is required, as if its `constraints`
  #     were `required`, see `IOStreams::Schema::Field`. A String is the name of one field, as Frictionless v1 wrote it.
  #
  #   uniqueKeys: [Array<Array<String>>]
  #     The fields of each key whose values, of every field together, must be unique within the file, as Frictionless
  #     defines it, such as `[["email"], ["first_name", "last_name"]]`. A record with a value of nil in any field of a key
  #     is not compared, as SQL compares a unique key.
  #
  #   uniqueLimit: [Integer]
  #     The most distinct values of each field or key that must be unique that a read or write remembers, which
  #     IOStreams adds to the properties of Frictionless, see `IOStreams::Schema::Uniqueness`.
  #     Default: 1,000,000
  #
  #   extraColumns: [String]
  #     What reading does with the columns that the schema does not list, which `fieldsMatch` "subset" and "partial"
  #     accept, which IOStreams adds to the properties of Frictionless:
  #       "skip": leaves them out of the rows and records read.
  #       "keep": keeps them, after the fields, in the order of the columns, each by the key that `keyType` forms from
  #               its column, see #key_for, and with its value as it is, as for a field of type "any". So a schema can
  #               then have no fields, with "subset", to read every column. The keys of each JSON record are kept the
  #               same way. A fixed width file has only its fields, so it ignores it.
  #     Writing writes only the fields, whichever it is, since a file that is written has the columns of its fields.
  #     Raises ArgumentError for "keep" with any other `fieldsMatch`, which does not accept those columns.
  #     Default: "skip"
  #
  # Properties that only describe the schema to people, `$schema`, `title` and `description`, are accepted and have
  # no effect, as are the properties of other tools, such as `"mytool:owner"`, and any other property that IOStreams
  # does not know, which is kept, as Frictionless allows, unless it is close to a property that it knows, such as
  # `fieldMatch`, which raises `ArgumentError`, see `IOStreams::Schema::NearMiss`, as do those of Frictionless that
  # IOStreams does not support yet, such as `foreignKeys`, so that a schema never appears to apply a rule that it does
  # not.
  #
  # A schema is an object, which `IOStreams::Stream#infer_schema` returns, and `IOStreams::Stream#schema` takes, as
  # well as a Hash or the path of a JSON file. Its public methods are .new, .read, #fields, #fields_match, #to_h,
  # #==, #contract_errors, #contract_valid?, #validate_contract!, and those of its fields, see
  # `IOStreams::Schema::Field`, so that a program reads a schema without knowing the keys of its Hash or their
  # defaults, and checks it against a contract without a file:
  #
  #   schema = IOStreams.path("orders.parquet").infer_schema
  #   schema.fields_match                   # => "exact"
  #   schema.fields.map(&:name)             # => ["id", "amount", "ordered_at"]
  #   File.write("orders.json", JSON.pretty_generate(schema.to_h))
  #
  # Its other methods are used by the readers and writers of IOStreams, which can change them.
  class Schema
    autoload :Columns,         "io_streams/schema/columns"
    autoload :Constraints,     "io_streams/schema/constraints"
    autoload :ContractColumns, "io_streams/schema/contract_columns"
    autoload :Field,           "io_streams/schema/field"
    autoload :Geopoint,        "io_streams/schema/geopoint"
    autoload :Inference,       "io_streams/schema/inference"
    autoload :JsonNumber,      "io_streams/schema/json_number"
    autoload :Keys,            "io_streams/schema/keys"
    autoload :MissingValues,   "io_streams/schema/missing_values"
    autoload :NearMiss,        "io_streams/schema/near_miss"
    autoload :NumberRange,     "io_streams/schema/number_range"
    autoload :NumberText,      "io_streams/schema/number_text"
    autoload :Pattern,         "io_streams/schema/pattern"
    autoload :Source,          "io_streams/schema/source"
    autoload :TimeZone,        "io_streams/schema/time_zone"
    autoload :Uniqueness,      "io_streams/schema/uniqueness"

    # The properties of a schema that IOStreams supports.
    PROPERTIES = %w[fields fieldsMatch header width keyType extraColumns missingValues primaryKey uniqueKeys uniqueLimit].freeze

    # The properties of a schema that lay out a file, whether it has a header row and the width of its lines, which a
    # contract never has, see `IOStreams::Contract`. Those of a field are `IOStreams::Schema::Field::LAYOUT_PROPERTIES`.
    LAYOUT_PROPERTIES = %w[header width].freeze

    # The properties of a schema that say how a file writes the text of its values, which the target of a copy does not
    # take from its source, see #without_text, as `IOStreams::Schema::Field::TEXT_PROPERTIES` are those of a field.
    TEXT_PROPERTIES = %w[missingValues].freeze

    # The properties of a schema that only describe it to people.
    DESCRIPTIVE_PROPERTIES = %w[$schema title description].freeze

    # The `$schema` of a schema that IOStreams drafts, see #drafted: the profile of Frictionless Table Schema v2, whose
    # properties a draft uses, such as `fieldsMatch`, since Frictionless reads a schema without `$schema` as v1.
    PROFILE = "https://datapackage.org/profiles/2.0/tableschema.json"

    # The properties of a Frictionless Table Schema that IOStreams does not support yet.
    UNSUPPORTED_PROPERTIES = %w[foreignKeys].freeze

    # The properties of a schema that IOStreams knows, which a property that it does not know must not be close to, see
    # #check_properties.
    KNOWN_PROPERTIES = (PROPERTIES + DESCRIPTIVE_PROPERTIES + UNSUPPORTED_PROPERTIES).freeze

    # The most distinct values of each field or key that must be unique that a read or write remembers, see
    # `uniqueLimit` above.
    UNIQUE_LIMIT = 1_000_000

    # The values of `fieldsMatch`, see above, those that skip the columns that the schema does not list, and those that
    # need every field.
    FIELDS_MATCH      = %w[exact equal subset superset partial].freeze
    SKIPS_UNKNOWN     = %w[subset partial].freeze
    NEEDS_EVERY_FIELD = %w[exact equal subset].freeze
    # How each problem of a schema of a file that a contract meets without a file starts, see #file_schema_problems.
    FILE_SCHEMA_SUBJECT = "The schema of the file does not meet the contract:"

    # The values of `extraColumns`, see above.
    EXTRA_COLUMNS = %w[skip keep].freeze

    # The characters that the loose comparison of a column and a field ignores, see .match_key: all but letters, the
    # marks that combine with them, and digits, in every language.
    UNMATCHED = /[^\p{L}\p{M}\p{N}]/

    # The characters that the loose comparison ignores in ASCII text, and in binary text, whose other bytes are not
    # letters that it can compare: all but the ASCII letters and digits.
    UNMATCHED_ASCII  = /[^a-z0-9]/
    UNMATCHED_BINARY = /[^a-z0-9]/n

    # The bytes of the byte order mark that some editors, such as Notepad, write at the start of UTF-8 text.
    BYTE_ORDER_MARK = "\xEF\xBB\xBF".b.freeze

    # Returns [Array<IOStreams::Schema::Field>] the fields, in the order of the columns of the file.
    attr_reader :fields

    # Returns [String] how the columns of the file must match the fields, see `fieldsMatch` above.
    attr_reader :fields_match

    # Returns [Integer|:remainder|nil] the width of every line of a fixed width file, or nil when it ends after the last
    # field.
    attr_reader :width

    # Returns [String] the text of the label once it is cleansed as a header row was cleansed without a schema, see
    # `IOStreams::Tabular::Header.cleanse_column`, so that a field named as the cleansing named its column, such as
    # `area_m` for the column `Area (m²)`, matches the column, see #field_for.
    def self.cleansed(label)
      IOStreams::Tabular::Header.cleanse_column(label)
    end

    # Returns [IOStreams::Schema] the schema of the descriptor read from the supplied path or url, a String or a
    # path, such as `"s3://bucket/schemas/people.json"`, whose text is JSON.
    #
    # A byte order mark at the start of the text is ignored, as reading lines, rows and records removes it from their
    # data, since it is not part of the JSON.
    #
    # Raises ArgumentError when the file is not JSON, or is not a valid schema.
    def self.read(location)
      path = location.is_a?(IOStreams::Stream) ? location : IOStreams.path(location)
      text = path.read
      # Compared as bytes, since the text is binary when the path is read as it is stored, see IOStreams::Stream#raw.
      text = text.byteslice(BYTE_ORDER_MARK.bytesize..) if text.byteslice(0, BYTE_ORDER_MARK.bytesize).b == BYTE_ORDER_MARK
      begin
        new(JSON.parse(text))
      rescue JSON::ParserError, ArgumentError => e
        name = path.respond_to?(:display_name) ? path.display_name : path.inspect
        raise(ArgumentError, "Invalid schema in #{name}: #{e.message}")
      end
    end

    # Returns [String|nil] the text by which a column is compared loosely to the names and aliases of the fields, see
    # #field_for: its letters and digits, in every language, without their case, and with the forms of a character that
    # Unicode treats as the same made the same, such as the full width `ＩＤ` and `ID`. So `First Name`, `first_name`,
    # `first.name` and `FIRSTNAME` are the same, as are `E-mail` and `email`.
    #
    # Returns nil when the label has no letters or digits, such as `#`, so that it is not compared loosely, or is not
    # valid text in its encoding.
    def self.match_key(label)
      text = label.is_a?(String) ? label : label.to_s
      return unless text.valid_encoding?

      key =
        if text.ascii_only?
          text.downcase(:ascii).gsub(UNMATCHED_ASCII, "")
        elsif text.encoding == Encoding::BINARY
          text.downcase(:ascii).gsub(UNMATCHED_BINARY, "")
        else
          text.encode(Encoding::UTF_8).unicode_normalize(:nfkc).downcase(:fold).gsub(UNMATCHED, "")
        end
      key unless key.empty?
    rescue EncodingError
      nil
    end

    # Parameters:
    #   descriptor: [Hash]
    #     The schema, see above, whose keys are Strings or Symbols.
    #
    # Raises ArgumentError when the descriptor is not a valid schema.
    def initialize(descriptor) # rubocop:disable Metrics/AbcSize -- one check for each property of a schema
      raise(ArgumentError, "A schema must be a Hash: #{descriptor.inspect}") unless descriptor.is_a?(Hash)

      # A frozen copy, so that the schema holds none of the caller's Hashes, Arrays or Strings, which the caller can still
      # change, and which freezing a schema, such as that of a contract, would freeze.
      descriptor = Utils.frozen_copy(descriptor.transform_keys(&:to_s))
      check_properties(descriptor)
      @missing      = build_missing_values(descriptor)
      primary_key   = check_key("primaryKey", primary_key_names(descriptor["primaryKey"]))
      @fields       = build_fields(descriptor["fields"], primary_key)
      @unique_keys  = build_unique_keys(primary_key, descriptor["uniqueKeys"])
      @unique_limit = check_unique_limit(descriptor["uniqueLimit"])
      @header       = check_header(descriptor["header"])
      @fields_match = check_fields_match(descriptor["fieldsMatch"])
      @width        = check_width(descriptor["width"])
      @keys         = Keys.new(descriptor["keyType"], @fields)
      @namesakes    = build_namesakes
      @keep_extra   = check_extra_columns(descriptor["extraColumns"])
      @named        = build_named
      @loose        = build_loose { |name| self.class.match_key(name) }
      @cleansed     = build_loose { |name| self.class.match_key(self.class.cleansed(name)) }
      @decimals     = @fields.any?(&:decimal?)
      @strings      = @fields.any?(&:string?)
      @missing_text = @fields.any?(&:missing_text?)
      @zoned_times  = @fields.any?(&:zoned_time?)
      @properties   = properties_of(descriptor)
      @hash         = [self.class, @properties, @fields].hash
      freeze
    end

    # Returns [Hash] the schema as a Frictionless Table Schema, as it was given: its properties, then its fields, each
    # as `IOStreams::Schema::Field#to_h` returns it, with Symbol keys, whether they were given as Strings or Symbols.
    # A new Hash each time, which the caller can change, such as to save it as JSON, or to set a changed copy:
    #
    #   IOStreams.path("orders.parquet").infer_schema.to_h
    #   # => {"$schema": "https://datapackage.org/profiles/2.0/tableschema.json",
    #   #     fields:    [{name: "id", type: "integer", constraints: {required: true}},
    #   #                 {name: "amount", type: "number", decimals: 2}]}
    def to_h
      Utils.deep_copy(@properties).merge(fields: fields.map(&:to_h))
    end

    # Returns [true|false] whether the other is a schema of the same properties and fields, see #to_h.
    def ==(other)
      equal?(other) || (other.instance_of?(self.class) && properties == other.properties && fields == other.fields)
    end

    # Returns [true|false] whether the other is a schema of the same properties and fields, compared by `eql?`, as a
    # Hash key is.
    def eql?(other)
      equal?(other) || (other.instance_of?(self.class) && properties.eql?(other.properties) && fields.eql?(other.fields))
    end

    # Returns [Integer] the hash of the properties and fields of the schema, worked out once, since a schema never
    # changes.
    attr_reader :hash

    # Returns [String] the class and the schema as a Hash, see #to_h, rather than every instance variable.
    def inspect
      "#<#{self.class.name} #{to_h.inspect}>"
    end

    # Returns [true|false] whether a field is a number that keeps every digit, see `IOStreams::Schema::Field#decimal?`,
    # so that a format that reads numbers itself, such as JSON, reads them without rounding them.
    def decimals?
      @decimals
    end

    # Returns [true|false] whether a field holds text, a `string` or a `list` of strings, see
    # `IOStreams::Schema::Field#string?`, so that a format that reads its numbers as Floats, such as a spreadsheet, reads
    # as text the number that each cell holds, to the digits that Excel displays, see
    # `IOStreams::Tabular#string_positions`.
    def strings?
      @strings
    end

    # Returns [true|false] whether a field has a missing value of text other than empty text, such as "-99", so that a
    # format whose values are not text, such as a spreadsheet, compares the text of each value of the field with them,
    # see `IOStreams::Tabular#missing_positions`.
    def missing_text?
      @missing_text
    end

    # Returns [true|false] whether a field is a `time` with a `timeZone`, see `IOStreams::Schema::Field#zoned_time?`, so
    # that a copy reads the times of day that its source holds as clocks without a zone by this schema, see
    # `IOStreams::Stream#copy_clocks_schema`, and does nothing for a schema without one.
    def zoned_times?
      @zoned_times
    end

    # Returns [true|false] whether the file has a header row, see `header` above.
    def header?
      @header
    end

    # Returns [String|nil] how the keys of the records read are formed from the names of the fields, see `keyType`
    # above, or nil when they are the names as they are given.
    def key_type
      @keys.type
    end

    # Returns [String|Symbol] the key in the records read of the field or column with the supplied name, formed as
    # `keyType` says, see `IOStreams::Schema::Keys#key_for`.
    def key_for(name)
      @keys.key_for(name)
    end

    # Returns [String|Symbol] the key of the field in the records read, see #key_for.
    def key(field)
      @keys[field]
    end

    # Returns [IOStreams::Schema::Columns] a new matcher of the columns of one file to these fields, which a reader or
    # writer holds while it reads or writes the file. With `every_field`, each record and row read has every field, nil
    # for a field that the file does not have, as a contract reads them, see `IOStreams::Contract`, with `keys_vary`
    # a key that a record leaves out is a missing value, `form` is the form of the values read, see
    # `IOStreams::Schema::Columns#initialize`, with `read` the values read are those that the schema of the file
    # already read, see `IOStreams::Schema::ContractColumns`, with `part_of_file` the rows are only a part of the
    # file, such as those of a slice, whose values that must be unique within the file are not checked, and with
    # `cell_text` the text of the values read is the text of the cells of a source of typed values, such as a slice of a
    # spreadsheet, see `IOStreams::Schema::Field#parse_cell_text`.
    def columns(typed: false, every_field: false, keys_vary: false, form: :typed, read: false, part_of_file: false,
                cell_text: false)
      Columns.new(self, typed: typed, every_field: every_field, keys_vary: keys_vary, form: form, read: read,
                        part_of_file: part_of_file, cell_text: cell_text)
    end

    # Returns [Array<String>] the properties of this schema that lay out a file, see LAYOUT_PROPERTIES, each as it
    # applies, such as `"width"` or `"width of the field \"id\""`, which a contract rejects, see `IOStreams::Contract`.
    def layout_properties
      LAYOUT_PROPERTIES.select { |name| @properties.key?(name.to_sym) } +
        fields.flat_map { |field| field.layout_properties.map { |name| "#{name} of the field #{field.name.to_s.inspect}" } }
    end

    # Returns [Class] a new contract, see `IOStreams::Contract`, of what this schema says about the values of the
    # records, without what lays out the file: its `header` and `width`, the `width`, `start` and `truncate` of each
    # field, the fields that only hold the place of a column, `skip: true`, and the `format` of a date, datetime, time or
    # geopoint, since how a file writes its text stays in its schema, so that a contract drafted from one file reads the
    # same records from any other, such as from a schema that `IOStreams::Stream#infer_schema` drafted. It keeps the
    # `timeZone` of a datetime or time, since the records of the program are in that zone, such as a time of day in New
    # York, whatever file they are read from.
    def to_contract
      descriptor = to_h.except(*LAYOUT_PROPERTIES.map(&:to_sym))
      descriptor[:fields] = fields.reject(&:skip?).map(&:to_contract_h)
      IOStreams::Contract.new(descriptor)
    end

    # Returns [IOStreams::Schema] the schema as IOStreams drafts it for a person to save, see
    # `IOStreams::Stream#infer_schema`: the same properties and fields, after a `$schema` of PROFILE, which names the
    # version of Frictionless whose properties it uses, so that another tool reads it as v2 rather than v1. This schema
    # itself when it already names a version.
    def drafted
      return self if @properties.key?(:$schema)

      self.class.new({"$schema": PROFILE, **to_h})
    end

    # Returns [IOStreams::Schema] a schema of the same properties and fields, without what says how a file writes the
    # text of their values, such as the `format` of a date, see `IOStreams::Schema::Field::TEXT_PROPERTIES`, so that the
    # target of a copy that takes the types of its source writes its own text, see `IOStreams::Stream#copy_from`.
    def without_text
      self.class.new(to_h.except(*TEXT_PROPERTIES.map(&:to_sym)).merge(fields: fields.map(&:without_text_h)))
    end

    # Returns [IOStreams::Schema] the schema that the target of a copy takes from its source, when it has neither a
    # schema nor a contract of its own, see `IOStreams::Stream#copy_from`: the same properties and fields, without what
    # says how the file of the source is laid out, see #layout_properties, such as `header` and the `width` of a field,
    # nor the fields that only hold the place of a column, whose values are not read, see
    # `IOStreams::Schema::Field#skip?`, nor what says how it writes the text of its values, see #without_text, so that
    # the target writes the values of the source by their types, such as with the `decimals` of a number and the
    # `timeZone` of a time, in the layout and text of its own format.
    def for_copy
      descriptor = to_h.except(*(TEXT_PROPERTIES + LAYOUT_PROPERTIES).map(&:to_sym))
      descriptor[:fields] = fields.reject(&:skip?).map(&:for_copy_h)
      self.class.new(descriptor)
    end

    # Returns [String] the Ruby of a class that declares the contract of this schema, see #to_contract, for a person to
    # review and commit, such as of a schema that `IOStreams::Stream#infer_schema` drafted, see
    # `IOStreams::Contract.to_dsl`. The `format` of a field, which the contract leaves to the schema of the file, is a
    # comment, so that the reviewer sets it there:
    #
    #   # The schema of the file reads "ordered_on" with format "%m/%d/%Y", which this contract leaves to it
    def to_dsl(class_name = "Contract")
      lines = to_contract.to_dsl(class_name).lines
      notes = fields.reject(&:skip?).filter_map do |field|
        format = field.to_h[:format]
        next unless format

        "  # The schema of the file reads #{Utils.visible_inspect(field.name.to_s)} with format " \
          "#{Utils.visible_inspect(format)}, which this contract leaves to it\n"
      end
      [lines.first, *notes, *lines.drop(1)].join
    end

    # Returns [IOStreams::Schema::Field] the field that the supplied column of a header row, or key of a record, names:
    # the field whose name, alias or key, see #key, it is, whether it is a String or a Symbol, so that a record written
    # with the keys of the records read is written, otherwise the field whose name or alias
    # is the same once both are compared loosely, see .match_key, so that the field `first_name` is the column
    # `First Name`, and the field `E-mail` is the key `email`, otherwise the field whose name or alias is the same once
    # both are cleansed, see .cleansed, and then compared loosely. Cleansing drops the characters that Unicode makes
    # digits when it compares them loosely, such as `²`, `½` and `①`, so that the field `area_m`, named as
    # a header row without a schema names the column, is still the column `Area (m²)`, and the field `area_m2` is too.
    #
    # A column that is the same as the names or aliases of several fields once compared loosely, or as none, is the
    # field whose name or alias is the column once cleansed, if there is one, so that a schema whose fields are named as
    # a header row without a schema names the columns finds every column that it found, such as `E-mail` for the field
    # `e_mail` beside the field `email`.
    #
    # Returns nil when no field is the column, including a column whose bytes are not valid in its encoding, which is
    # only the field whose name it is.
    #
    # Raises `IOStreams::Errors::InvalidHeader` when the column is the same as the names or aliases of several fields
    # once compared loosely, and is not the name or alias of one of them once cleansed, since either could be meant.
    # The noun, such as "column" or "key", names it.
    def field_for(label, noun = "column")
      return if label.nil?

      @named[label.is_a?(String) ? label : label.to_s] || loose_field(label, noun)
    end

    # Raises `IOStreams::Errors::InvalidHeader` unless the columns of a header row, or the keys of a record, match the
    # fields as `fieldsMatch` requires, and every required field is among them, see `constraints` in
    # `IOStreams::Schema::Field`.
    #
    # Parameters:
    #   found: [Array<IOStreams::Schema::Field>]
    #     The fields of the columns, in the order of the columns, see #field_for.
    #
    #   unknown: [Array]
    #     The columns that are not fields.
    #
    #   ordered: [true|false]
    #     Whether the order of the columns matters, as it does for a header row, but not for the keys of a record.
    #
    #   noun: [String]
    #     What the columns are, "column" or "key", for the message.
    #
    #   missing: [true|false]
    #     Whether a field that is not one of the columns is a problem, as `fieldsMatch` and `constraints` say, rather
    #     than a missing value, as a key that a JSON record leaves out is, see `IOStreams::Schema::Columns#initialize`.
    def check_columns(found, unknown, ordered:, noun:, missing: true)
      problems = column_problems(found, unknown, ordered: ordered, noun: noun, missing: missing)
      raise(IOStreams::Errors::InvalidHeader, "#{subject(noun)} #{problems.join('; ')}") unless problems.empty?
    end

    # Returns [Array<IOStreams::Errors::InvalidHeader>] each way that the columns of a header row, or the keys of a
    # record, do not match the fields, see #check_columns, which raises them as one, not raised, so that every problem
    # can be listed at once, such as for an upload screen, see `IOStreams::Stream#contract_errors`.
    def column_errors(found, unknown, ordered:, noun:, missing: true)
      column_problems(found, unknown, ordered: ordered, noun: noun, missing: missing).map do |problem|
        IOStreams::Errors::InvalidHeader.new("#{subject(noun)} #{problem}")
      end
    end

    # Raises `IOStreams::Errors::IncompatibleType` for each column of the supplied schema of a source, such as that of
    # a Parquet file or a database query, whose declared type can never be the type of its field, such as a boolean for
    # a number, see `IOStreams::Schema::Field#converts?`, before the first row is read, see `IOStreams::Stream#as`.
    def check_types(source)
      errors = type_errors(source)
      raise(IOStreams::Errors::IncompatibleType, errors.map(&:message).join("; ")) unless errors.empty?
    end

    # Returns [Array<IOStreams::Errors::IncompatibleType>] each column of the supplied schema of a source whose declared
    # type can never be the type of its field, see #check_types, not raised. A column that is no field, or several,
    # is left to the matching of the columns, see #column_errors.
    def type_errors(source)
      source.fields.filter_map do |column|
        next if column.skip?

        field = begin
          field_for(column.name)
        rescue IOStreams::Errors::InvalidHeader
          nil
        end
        next if field.nil? || field.converts?(column.type)

        IOStreams::Errors::IncompatibleType.new(
          "The column #{column.name.to_s.inspect} holds values of type #{column.type}, which the #{field.type} field " \
          "#{field.name.to_s.inspect} never accepts"
        )
      end
    end

    # Returns [Array<IOStreams::Errors::Error>] each way that a file that this schema reads can fail to meet the supplied
    # contract, without a file, such as when the configuration that holds the schema is saved, long before a file
    # arrives, or an empty Array when every file that it reads meets it, as far as its columns and their types go:
    # - An `IOStreams::Errors::InvalidHeader` for each problem of its fields as the contract meets them, see
    #   `IOStreams::Stream#as`: a field that the contract needs, which it does not have, or does not require, so that a
    #   file can lack it, and a field that is not one of the contract, which the `fieldsMatch` of the contract does not
    #   accept.
    # - An `IOStreams::Errors::IncompatibleType` for each field whose type can never be that of its field in the
    #   contract, such as a boolean for a number.
    #
    # It is strict: a file can lack a field that this schema does not require, unless its `fieldsMatch` is "exact",
    # "equal" or "subset", or it describes a file without a header row, `header: false`, which always has every field.
    # It does not take the `width` of a field for a fixed width file, since the same schema can read a file with a
    # header row, such as CSV. So a field that the contract requires must be required here too, with
    # `constraints: {required: true}`, or its `fieldsMatch` must need every field. It checks the columns as a file with a
    # header row has them, whatever the format, though a key that a JSON record leaves out is a missing value, which
    # reading checks, as it checks every value.
    #
    # Parameters:
    #   contract: [Class|Hash|IOStreams::Schema]
    #     A contract, see `IOStreams::Contract`, or the Hash or schema of one, as `IOStreams::Stream#as` takes it.
    #
    # Raises ArgumentError for anything else, such as a record of a contract, or for a Hash or a schema that is not a
    # valid contract.
    #
    # Example:
    #   schema = IOStreams::Schema.read("config/schemas/orders.json")
    #   schema.contract_errors(Order).map(&:message)
    #   # => ["The schema of the file does not meet the contract: it has no field for the required field \"id\" of the
    #   #     contract"]
    def contract_errors(contract)
      IOStreams::Contract::Coercion.call(contract).schema.file_schema_errors(self)
    end

    # Returns [true|false] whether every file that this schema reads meets the supplied contract, see #contract_errors.
    def contract_valid?(contract)
      contract_errors(contract).empty?
    end

    # Returns [true] when every file that this schema reads meets the supplied contract, see #contract_errors.
    #
    # Raises the first kind of the errors of #contract_errors, one `IOStreams::Errors::InvalidHeader` that names each
    # problem of the fields when there are any, otherwise an `IOStreams::Errors::IncompatibleType` that names each field whose
    # type can never be that of its field.
    def validate_contract!(contract)
      errors = contract_errors(contract)
      return true if errors.empty?

      kind     = errors.first.class
      messages = errors.select { |error| error.instance_of?(kind) }.map(&:message)
      return raise(kind, messages.join("; ")) unless kind == IOStreams::Errors::InvalidHeader

      problems = messages.map { |message| message.delete_prefix("#{FILE_SCHEMA_SUBJECT} ") }
      raise(kind, "#{FILE_SCHEMA_SUBJECT} #{problems.join('; ')}")
    end

    # Returns [Array<String|Symbol>] the keys of the fields of this schema, as the schema of a file, that a contract meets,
    # see `IOStreams::Schema::ContractColumns`, without those that only hold the place of a column, see
    # `IOStreams::Schema::Field#skip?`. With `every_file`, only those that every file that it reads has, see
    # #contract_errors.
    def contract_keys(every_file: false)
      every = !every_file || every_field? || !header?
      fields.filter_map { |field| key(field) if !field.skip? && (every || field.required?) }
    end

    # Returns [Array<IOStreams::Errors::Error>] each way that a file that the supplied schema of a file reads can fail to
    # meet this schema, of a contract, see #contract_errors.
    def file_schema_errors(source)
      columns(every_field: true).file_schema_errors(source.contract_keys, source.contract_keys(every_file: true),
                                                    keeps_extra: source.keep_extra?) + type_errors(source)
    end

    # Returns [Array<IOStreams::Errors::InvalidHeader>] each problem of the fields of a schema of a file as this schema,
    # of a contract, meets them, see #file_schema_errors and #contract_errors.
    #
    # Parameters:
    #   found: [Array<IOStreams::Schema::Field>]
    #     The fields of this schema that are fields of the schema of the file, in its order.
    #
    #   unknown: [Array<String|Symbol>]
    #     The keys of the fields of the schema of the file that are not fields of this schema.
    #
    #   optional: [Array<Array(IOStreams::Schema::Field, String|Symbol)>]
    #     Each field of `found` that a file can lack, since the schema of the file does not require it, with its key in
    #     that schema.
    #
    #   keeps_extra: [true|false]
    #     Whether the schema of the file keeps the columns that a file has besides its fields, see `extraColumns`, which
    #     the contract then meets too.
    def file_schema_problems(found, unknown, optional, keeps_extra: false)
      lacking  = every_field? ? optional : optional.select { |field, _key| field.required? }
      problems = [
        unknown_fields_problem(unknown),
        extra_columns_problem(keeps_extra),
        absent_fields_problem(found),
        lacking_fields_problem(lacking),
        partial_problem(found, optional, lacking)
      ].compact
      if fields_match == "exact" && problems.empty? && found != fields
        problems << "its fields are not in the order of the fields of the contract, #{names_of(fields)}, which " \
                    "fieldsMatch \"exact\" requires; \"equal\" accepts any order"
      end
      problems.map { |problem| IOStreams::Errors::InvalidHeader.new("#{FILE_SCHEMA_SUBJECT} #{problem}") }
    end

    # Raises `IOStreams::Errors::InvalidHeader` when a record or row that is written has columns, keys or values that
    # are not fields, unless `fieldsMatch` skips them. A file that is written always has every field, so this is the
    # only part of `fieldsMatch` that applies to writing. Reading also applies it to the values of a row after its
    # last column, see `IOStreams::Schema::Columns#row`.
    #
    # Parameters:
    #   unknown: [Array]
    #     The keys or columns that are not fields, or the values after the last field or column of a row.
    #
    #   noun: [String]
    #     What they are, "key", "column" or "value", for the message.
    #
    #   last: [String]
    #     What the values of a row come after, "field" or "column", for the message.
    #
    #   fields_in_order: [true|false]
    #     Whether the columns of the file are the fields in order, see #check_fields_in_order, so that the message says
    #     why `header: false` does not accept them, rather than suggest a `fieldsMatch` that it does not accept.
    def check_unknown(unknown, noun:, last: "field", fields_in_order: false)
      return if unknown.empty? || skip_unknown?

      problem = unknown_problem(unknown, noun, last: last, fields_in_order: fields_in_order)
      raise(IOStreams::Errors::InvalidHeader, "#{subject(noun)} #{problem}")
    end

    # Raises `IOStreams::Errors::InvalidHeader` unless the columns of a header row that is written before its rows, see
    # `IOStreams::Schema::Columns#match_written`, match the fields: a column that is not a field raises, unless
    # `fieldsMatch` skips it, see #check_unknown, and so does a header row without a column that is a field, whatever
    # `fieldsMatch` is, as reading with "partial" needs at least one, since the rows after it would have no value for
    # any field, such as a row of values written as a header row.
    #
    # Parameters:
    #   found: [Array<IOStreams::Schema::Field>]
    #     The fields of the columns, see #check_columns.
    #
    #   unknown: [Array]
    #     The columns that are not fields.
    #
    #   fields_in_order: [true|false]
    #     See #check_unknown.
    def check_written_columns(found, unknown, fields_in_order: false)
      check_unknown(unknown, noun: "column", fields_in_order: fields_in_order)
      return unless found.empty?

      columns =
        if unknown.empty?
          "it has no columns"
        else
          "#{describe(unknown, 'column')} #{unknown.size == 1 ? 'is not a field' : 'are not fields'} of the schema"
        end
      raise(IOStreams::Errors::InvalidHeader, "#{subject('column')} #{columns}, so the rows after it would have no value " \
                                              "for any field. A header row names the column of each value of the rows " \
                                              "after it, so give it the names of the fields, or of their columns, or " \
                                              "write rows of the values of the fields, in order, without one")
    end

    # Raises ArgumentError unless the columns of a file can be the fields in order, as they are for a format with a
    # header row, such as CSV, whose rows have none, see `header` above, or that their source says have none, see
    # `headerless:` of `IOStreams::Tabular#initialize`: the schema needs fields, and `fieldsMatch` "exact", since rows
    # without a header row have no names to match their columns by. A format without a header row, such as JSON, ignores
    # `header`, so these rules only apply to a format with one, once it is known, see
    # `IOStreams::Schema::Columns#match_fields`.
    def check_fields_in_order
      if fields.empty?
        raise(ArgumentError, "Rows without a header row, such as of a schema with header: false, are read by the " \
                             "fields of the schema, in order, so it needs fields")
      end
      return if fields_match == "exact"

      raise(ArgumentError, "Rows without a header row, such as of a schema with header: false, have the fields of the " \
                           "schema in order, so its fieldsMatch must be \"exact\": #{fields_match.inspect}")
    end

    # Returns [Array] the columns of a file that its fields are read from, in the order of the columns, for a reader that
    # can read only some of the columns of a file, such as Parquet, so that it skips the others. A column is matched to
    # its field as by #field_for.
    #
    # Returns nil when every column must be read: when `fieldsMatch` does not skip the columns that the schema does not
    # list, so that they are checked, see #check_columns, or when the schema keeps them, see #keep_extra?, or when no
    # column, or several columns, are the same field, so that reading them raises as it does without skipping any.
    #
    # Yields to get the columns of the file, in order, only when some could be skipped, since a reader may have to read
    # them from the file, such as from the end of a Parquet file.
    def projection
      return if !skip_unknown? || keep_extra?

      labels = yield

      seen     = {}.compare_by_identity
      selected = labels.select do |label|
        field = field_for(label)
        next false unless field
        return nil if seen.key?(field)

        seen[field] = true
      end
      selected unless selected.empty?
    end

    # Returns [true|false] whether the columns that the schema does not list are skipped, rather than raise, see
    # `fieldsMatch` above.
    def skip_unknown?
      SKIPS_UNKNOWN.include?(fields_match)
    end

    # Returns [IOStreams::Schema::Uniqueness|nil] a new tracker of the values of each field and key whose values must be
    # unique, see `unique` in `IOStreams::Schema::Constraints`, and `primaryKey` and `uniqueKeys` above, which one read
    # or write of a file holds, see `IOStreams::Schema::Columns`, or nil when the schema has none.
    def uniqueness
      return if @unique_keys.empty?

      Uniqueness.new(@unique_keys, @unique_limit)
    end

    # Raises ArgumentError when two fields have the same key in the records read and written, such as two fields of the
    # same name, which Frictionless accepts, but a record could not hold both, for a reader or writer of records, see
    # `IOStreams::Tabular#check_records`, of a format whose rows are records, such as JSON, see
    # `IOStreams::Tabular::SchemaMapping`, or a contract, whose records are keyed by their fields, see
    # `IOStreams::Contract`. The rows of a format whose columns are in order, such as CSV, read and write them, by their
    # positions, see #namesake.
    def check_record_keys
      @keys.check_unique
    end

    # Returns [IOStreams::Schema::Field|nil] the first field of the same name as the supplied field that is not among
    # those taken, a Hash of fields by identity, so that the columns of a header row of the same name are the fields of
    # that name in order, see `IOStreams::Schema::Columns`, or nil when there is none.
    def namesake(field, taken)
      @namesakes[field]&.find { |other| !taken.key?(other) }
    end

    # Returns [Integer] the number of fields of the name of the supplied field, see #namesake, 1 for a field whose name
    # no other field has, for the message of an error.
    def namesake_count(field)
      @namesakes[field]&.size || 1
    end

    # Returns [true|false] whether reading keeps the columns that the schema does not list, see `extraColumns` above.
    def keep_extra?
      @keep_extra
    end

    protected

    # Returns [Hash] the frozen properties of the schema, other than its fields, for #== and #eql?, without the copy that
    # #to_h makes.
    attr_reader :properties

    private

    # Returns [Array<IOStreams::Schema::Field>] the fields that are not among those found, which are fields of this
    # schema, compared by identity, since a field equals another of the same properties, see Field#==, which costs more
    # for each record that this checks.
    def missing_fields(found)
      found = found.each_with_object({}.compare_by_identity) { |field, set| set[field] = true }
      fields.reject { |field| found.key?(field) }
    end

    # Returns [Array<String>] each way that the columns of a header row, or the keys of a record, do not match the
    # fields, see #check_columns.
    def column_problems(found, unknown, ordered:, noun:, missing: true)
      problems = []
      problems << unknown_problem(unknown, noun) unless unknown.empty? || skip_unknown?
      absent = missing ? missing_fields(found) : []
      if every_field? && !absent.empty?
        problems << "missing the #{plural('field', absent)} #{names_of(absent)}, which fieldsMatch #{fields_match.inspect} " \
                    "requires; \"superset\" and \"partial\" accept missing fields"
      else
        required = absent.select(&:required?)
        problems << "missing the required #{plural('field', required)} #{names_of(required)}" unless required.empty?
      end
      if fields_match == "partial" && found.empty?
        problems << "no #{noun} is a field of the schema, but fieldsMatch \"partial\" needs at least one"
      end
      if ordered && fields_match == "exact" && problems.empty? && found != fields
        problems << "the #{noun}s are not in the order of the fields, #{names_of(fields)}, which fieldsMatch \"exact\" " \
                    "requires; \"equal\" accepts any order"
      end
      problems
    end

    # Returns [true|false] whether every field must be one of the columns.
    def every_field?
      NEEDS_EVERY_FIELD.include?(fields_match)
    end

    # Returns [String|nil] why the supplied keys of the fields of a schema of a file are a problem, since they are not
    # fields of this contract, unless its `fieldsMatch` skips them, see #file_schema_problems.
    def unknown_fields_problem(unknown)
      return if unknown.empty? || skip_unknown?

      "its #{plural('field', unknown)} #{sentence(unknown.map { |key| key.to_s.inspect })} " \
        "#{unknown.size == 1 ? 'is not a field' : 'are not fields'} of the contract, whose fieldsMatch " \
        "#{fields_match.inspect} does not accept #{unknown.size == 1 ? 'it' : 'them'}; \"subset\" and \"partial\" skip them"
    end

    # Returns [String|nil] why a schema of a file that keeps the columns that a file has besides its fields is a problem,
    # since the contract then meets them, unless its `fieldsMatch` skips them, see #file_schema_problems.
    def extra_columns_problem(keeps_extra)
      return if !keeps_extra || skip_unknown?

      "it keeps the columns of a file that are not its fields, with extraColumns \"keep\", which the contract, whose " \
        "fieldsMatch is #{fields_match.inspect}, does not accept; \"subset\" and \"partial\" skip them"
    end

    # Returns [String|nil] the fields of this contract that it needs, which the schema of a file does not have, see
    # #file_schema_problems.
    def absent_fields_problem(found)
      absent = missing_fields(found)
      absent = absent.select(&:required?) unless every_field?
      return if absent.empty?

      "it has no field for the #{needed(absent)} #{names_of(absent)} of the contract#{needs_every}"
    end

    # Returns [String|nil] the fields of a schema of a file that a file can lack, which this contract needs, see
    # #file_schema_problems.
    def lacking_fields_problem(lacking)
      return if lacking.empty?

      keys = lacking.map { |_field, key| key }
      "a file can lack its #{plural('field', keys)} #{sentence(keys.map { |key| key.to_s.inspect })}, " \
        "#{keys.size == 1 ? 'which is' : 'which are'} not required, for the #{needed(lacking)} " \
        "#{names_of(lacking.map(&:first))} of the contract#{needs_every}: add constraints: {required: true} " \
        "to #{keys.size == 1 ? 'it' : 'them'}, or make its fieldsMatch \"exact\", \"equal\" or \"subset\""
    end

    # Returns [String|nil] why a file of a schema can have none of the fields of this contract, whose `fieldsMatch`
    # "partial" needs at least one, unless a lacking field already says so, see #file_schema_problems.
    def partial_problem(found, optional, lacking)
      return unless fields_match == "partial"
      return "none of its fields is a field of the contract, whose fieldsMatch \"partial\" needs at least one" if found.empty?
      return unless found.size == optional.size && lacking.empty?

      "a file can lack each of its fields that is a field of the contract, whose fieldsMatch \"partial\" needs at " \
        "least one: add constraints: {required: true} to one of them"
    end

    # Returns [String] how the fields of this contract that a schema of a file lacks are named: "required field" unless
    # the contract needs every field, see #needs_every.
    def needed(fields)
      "#{'required ' unless every_field?}#{plural('field', fields)}"
    end

    # Returns [String] why the contract needs every field, when it does, see #file_schema_problems.
    def needs_every
      every_field? ? ", whose fieldsMatch #{fields_match.inspect} needs every field" : ""
    end

    def subject(noun)
      case noun
      when "key" then "The keys of a record do not match the schema:"
      when "value" then "The values of a row do not match the schema:"
      else "The header row does not match the schema:"
      end
    end

    # Returns [String] why the columns, keys or values are not accepted, and the values of `fieldsMatch` that skip them,
    # unless the columns of the file are the fields in order, see #check_fields_in_order, so that it only accepts
    # "exact".
    def unknown_problem(unknown, noun, last: "field", fields_in_order: false)
      text =
        if noun == "value"
          "#{unknown.size} #{plural('value', unknown)} after the last #{last}"
        else
          "#{describe(unknown, noun)} #{unknown.size == 1 ? 'is not a field' : 'are not fields'} of the schema"
        end
      if fields_in_order
        return "#{text}, which rows without a header row, such as of a schema with header: false, do not accept, " \
               "since their columns are the fields in order"
      end

      "#{text}, which fieldsMatch #{fields_match.inspect} does not accept; \"subset\" and \"partial\" skip them"
    end

    # Returns [String] the columns, with those without a name counted, since they cannot be named, which are blank, see
    # `IOStreams::Utils.blank_value?`.
    def describe(labels, noun)
      blank, named = labels.partition { |label| IOStreams::Utils.blank_value?(label) }
      parts = []
      parts << "the #{plural(noun, named)} #{sentence(named.map(&:inspect))}" unless named.empty?
      parts << (blank.size == 1 ? "a #{noun} without a name" : "#{blank.size} #{noun}s without a name") unless blank.empty?
      parts.join(" and ")
    end

    def names_of(fields)
      sentence(fields.map { |field| field.name.to_s.inspect })
    end

    def plural(noun, items)
      items.size == 1 ? noun : "#{noun}s"
    end

    def sentence(parts)
      parts.size <= 2 ? parts.join(" and ") : "#{parts[0..-2].join(', ')} and #{parts.last}"
    end

    # Returns [IOStreams::Schema::Field] the field whose name or alias is the label once both are compared loosely, or
    # else once both are cleansed and compared loosely, see #field_for. When that finds no field, or several, the field
    # whose name or alias is the label once cleansed, if there is one, see .cleansed, as a header row without a schema
    # names the column, so that `E-mail` is the field `e_mail` rather than either of `e_mail` and `email`, and ` _ ` is
    # the field `_`, which has no letters or digits to compare loosely. A label whose bytes are not valid in its
    # encoding is no field, since its text cannot be compared, nor cleansed.
    def loose_field(label, noun)
      text = label.is_a?(String) ? label : label.to_s
      return unless text.valid_encoding?

      key    = self.class.match_key(text)
      fields = key && @loose[key]
      return fields.first if fields&.size == 1

      cleansed = self.class.cleansed(text)
      fields ||= key && @cleansed[self.class.match_key(cleansed)]
      return fields.first if fields&.size == 1

      named = @named[cleansed]
      return named if named
      return if fields.nil?

      raise(
        IOStreams::Errors::InvalidHeader,
        "The #{noun} #{label.inspect} could be any of the fields #{names_of(fields)}, which are the same once compared " \
        "without their case, spaces and punctuation. Rename the #{noun}, or give the field that it is an alias that is " \
        "the #{noun} exactly"
      )
    end

    # Raises ArgumentError for a property of Frictionless that IOStreams does not support yet, and for a property that
    # is close to one that it knows, see `IOStreams::Schema::NearMiss`, such as `fieldMatch`, which is most likely a
    # mistyped `fieldsMatch`. Any other property is kept, see #to_h, and has no effect, as Frictionless allows the
    # properties of other tools.
    def check_properties(descriptor)
      descriptor.each_key do |name|
        next if PROPERTIES.include?(name) || DESCRIPTIVE_PROPERTIES.include?(name)

        raise(ArgumentError, "The schema property #{name.inspect} is not supported") if UNSUPPORTED_PROPERTIES.include?(name)

        close = NearMiss.find(name, KNOWN_PROPERTIES)
        next if close.nil?

        raise(ArgumentError, "Unknown schema property #{name.inspect}, which is close to #{close.inspect}: correct it, or " \
                             "name the property of another tool with a prefix, such as \"mytool:#{name}\"")
      end
    end

    def build_fields(fields, primary_key)
      raise(ArgumentError, "A schema must have an Array of fields: #{fields.inspect}") unless fields.is_a?(Array)

      fields.collect do |field|
        key = field.is_a?(Hash) && primary_key.include?((field["name"] || field[:name]).to_s)
        Field.new(field, missing_values: @missing, primary_key: key)
      end
    end

    # Returns [Hash<IOStreams::Schema::Field, Array<IOStreams::Schema::Field>>] the fields of each field whose name
    # another field has too, in order, which Frictionless accepts, see #namesake, compared by identity.
    #
    # Raises ArgumentError for such a field with `aliases`, since a column of an alias would not say which of the fields
    # of that name it is.
    def build_namesakes
      by_name = @fields.group_by { |field| field.name.to_s }
      by_name.each_value.with_object({}.compare_by_identity) do |fields, namesakes|
        next if fields.size < 2

        if fields.any? { |field| !field.aliases.empty? }
          raise(ArgumentError, "Field #{fields.first.name.inspect}: a field whose name another field has too cannot have " \
                               "aliases, since a column of an alias would not say which of them it is")
        end
        fields.each { |field| namesakes[field] = fields.freeze }
      end.freeze
    end

    # Returns [Hash<String, IOStreams::Schema::Field>] the field of each name, alias and key, see #key, as text.
    #
    # Raises ArgumentError for an alias or key that is the name or alias of another field, since a column of that name
    # could be either field.
    def build_named
      # The first field of each name, of the fields of the same name, see #namesake.
      named = @fields.reverse.to_h { |field| [field.name.to_s, field] }
      @fields.each do |field|
        field.aliases.each { |name| add_named(named, name, field, "the alias #{name.inspect}") }
        next unless key_type

        name = key(field).to_s
        add_named(named, name, field, "its key #{name.inspect}, which keyType #{key_type.inspect} forms,")
      end
      named
    end

    def add_named(named, name, field, what)
      other = named[name]
      if other && !other.equal?(field) && !namesake?(other, field)
        raise(ArgumentError, "Field #{field.name.inspect}: #{what} is already the name or an alias of the field " \
                             "#{other.name.inspect}")
      end

      named[name] = field
    end

    # Returns [Hash<String, Array<IOStreams::Schema::Field>>] the fields whose names or aliases are the same when compared
    # loosely, by the text that the block returns for each name or alias, see .match_key. Several fields can share one,
    # such as `Amount ($)` and `Amount (€)`, whose names are still matched exactly.
    def build_loose
      loose = {}
      @fields.each do |field|
        [field.name, *field.aliases].each do |name|
          key = yield(name)
          next unless key

          # Only the first of the fields of the same name, whose columns take the others in order, see #namesake.
          list = (loose[key] ||= [])
          list << field unless list.any? { |other| other.equal?(field) || namesake?(other, field) }
        end
      end
      loose
    end

    # Returns [Hash] a frozen copy of the properties of the schema other than its fields, with Symbol keys, also within
    # the objects of its `missingValues`, see #to_h.
    def properties_of(descriptor)
      # The descriptor is already a frozen copy, see #initialize, so only what this builds is frozen here.
      properties = descriptor.except("fields").transform_keys(&:to_sym)
      properties[:missingValues] = Utils.frozen_copy(@missing.descriptor) if properties.key?(:missingValues)
      properties.freeze
    end

    # Returns [Array<String>] the names of the fields of the `primaryKey`, see above, a String or an Array of them, each
    # as text, so that a Symbol names the field of its name, as a field named with a Symbol is.
    #
    # Raises ArgumentError for a value that is neither.
    def primary_key_names(primary_key)
      return [] if primary_key.nil?
      return [primary_key.to_s] if name?(primary_key)

      names = primary_key.is_a?(Array) && !primary_key.empty? && primary_key.all? { |name| name?(name) }
      return primary_key.map(&:to_s) if names

      raise(ArgumentError, "The schema primaryKey must be the name of a field, or an Array of them: #{primary_key.inspect}")
    end

    # Returns [Array<String>] the names of the fields of a key, see `primaryKey` and `uniqueKeys` above, once checked.
    #
    # Raises ArgumentError for a name that is not that of a field of the schema, once they are built, or that the key
    # names twice.
    def check_key(property, names)
      duplicate = names.find { |name| names.count(name) > 1 }
      raise(ArgumentError, "The schema #{property} names the field #{duplicate.inspect} twice") if duplicate

      names
    end

    # Returns [Array<Array(String, Array<IOStreams::Schema::Field>)>] each field and key whose values must be unique, see
    # #uniqueness, with what it is, for the messages of its errors: the fields whose constraints are `unique`, then the
    # `primaryKey`, then each of the `uniqueKeys`, each once.
    #
    # Raises ArgumentError for a key that names a field that the schema does not have, or that is not an Array of the
    # names of fields.
    def build_unique_keys(primary_key, unique_keys)
      keys = fields.select(&:unique?).map { |field| ["Field #{field.name.inspect}", [field]] }
      keys << [key_label("primaryKey", primary_key), key_fields("primaryKey", primary_key)] unless primary_key.empty?
      unique_key_names(unique_keys).each do |names|
        keys << [key_label("uniqueKey", names), key_fields("uniqueKeys", names)]
      end
      keys.uniq { |_label, key| key.map(&:object_id) }.freeze
    end

    # Returns [Array<Array<String>>] the names of the fields of each of the `uniqueKeys`, see above, which Frictionless
    # requires to be an Array of at least one key.
    def unique_key_names(unique_keys)
      return [] if unique_keys.nil?

      valid = unique_keys.is_a?(Array) && !unique_keys.empty? &&
              unique_keys.all? { |names| names.is_a?(Array) && !names.empty? && names.all? { |name| name?(name) } }
      return unique_keys.map { |names| check_key("uniqueKeys", names.map(&:to_s)) } if valid

      raise(ArgumentError, "The schema uniqueKeys must be an Array of Arrays of the names of fields, such as " \
                           "[[\"email\"], [\"first_name\", \"last_name\"]]: #{unique_keys.inspect}")
    end

    # Returns [true|false] whether the value names a field, a String or a Symbol, see `primaryKey` and `uniqueKeys` above.
    def name?(name)
      name.is_a?(String) || name.is_a?(Symbol)
    end

    # Returns [String] what a key is, for the messages of its errors, such as `The primaryKey "id"`, or
    # `The uniqueKey "first_name", "last_name"` of several fields, see `IOStreams::Schema::Uniqueness`.
    def key_label(property, names)
      "The #{property} #{names.map(&:inspect).join(', ')}"
    end

    # Returns [Array<IOStreams::Schema::Field>] the fields of the supplied names of a key.
    #
    # Raises ArgumentError for a name that is not that of a field, or is that of a field that only holds the place of a
    # column, see `skip` in `IOStreams::Schema::Field`, whose values are never read.
    def key_fields(property, names)
      names.map do |name|
        named = fields.select { |field| field.name.to_s == name }
        raise(ArgumentError, "The schema #{property} names #{name.inspect}, which is not a field of the schema") if named.empty?
        if named.size > 1
          raise(ArgumentError, "The schema #{property} names #{name.inspect}, which is the name of #{named.size} fields")
        end
        next named.first unless named.first.skip?

        raise(ArgumentError, "The schema #{property} names #{name.inspect}, a field with skip: true, whose values are " \
                             "never read")
      end
    end

    def check_unique_limit(limit)
      return UNIQUE_LIMIT if limit.nil?
      return limit if limit.is_a?(Integer) && limit.positive?

      raise(ArgumentError, "The schema uniqueLimit must be a positive Integer: #{limit.inspect}")
    end

    # Returns [IOStreams::Schema::MissingValues] the missing values of the fields, see `missingValues` above, which a field
    # can replace with its own.
    def build_missing_values(descriptor)
      return MissingValues::DEFAULT unless descriptor.key?("missingValues")

      MissingValues.new(descriptor["missingValues"])
    end

    # Returns [true|false] whether the fields have the same name, see #namesake.
    def namesake?(field, other)
      @namesakes[field]&.include?(other) || false
    end

    def check_header(header)
      return true if header.nil?
      raise(ArgumentError, "The schema header must be true or false: #{header.inspect}") unless [true, false].include?(header)

      header
    end

    def check_fields_match(fields_match)
      return "exact" if fields_match.nil?

      unless FIELDS_MATCH.include?(fields_match)
        raise(ArgumentError, "The schema fieldsMatch must be one of #{sentence(FIELDS_MATCH.map(&:inspect))}: " \
                             "#{fields_match.inspect}")
      end

      fields_match
    end

    def check_extra_columns(extra_columns)
      return false if extra_columns.nil?

      unless EXTRA_COLUMNS.include?(extra_columns)
        raise(ArgumentError, "The schema extraColumns must be one of #{sentence(EXTRA_COLUMNS.map(&:inspect))}: " \
                             "#{extra_columns.inspect}")
      end
      return false if extra_columns == "skip"
      return true if skip_unknown?

      raise(ArgumentError, "The schema extraColumns \"keep\" keeps the columns that the schema does not list, which " \
                           "fieldsMatch #{fields_match.inspect} does not accept; \"subset\" and \"partial\" accept them")
    end

    def check_width(width)
      return if width.nil?
      return :remainder if [:remainder, "remainder"].include?(width)
      return width if width.is_a?(Integer) && width.positive?

      raise(ArgumentError, "The schema width must be a positive Integer or \"remainder\": #{width.inspect}")
    end
  end
end
