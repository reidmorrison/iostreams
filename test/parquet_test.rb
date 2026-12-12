# frozen_string_literal: true

require_relative "test_helper"

class ParquetTest < Minitest::Test
  describe "Parquet" do
    let :dir do
      Dir.mktmpdir("iostreams")
    end

    let :schema do
      {
        fields: [
          {name: "id", type: "integer", constraints: {required: true}},
          {name: "name", type: "string"},
          {name: "amount", type: "number", decimals: 2},
          {name: "ratio", type: "number", floatNumber: true},
          {name: "born", type: "date"},
          {name: "at", type: "datetime"},
          {name: "active", type: "boolean"}
        ]
      }
    end

    let :records do
      [
        {
          "id"     => 1,
          "name"   => "Jack",
          "amount" => BigDecimal("12.345"),
          "ratio"  => 0.5,
          "born"   => Date.new(2000, 2, 29),
          "at"     => Time.new(2026, 10, 13, 9, 30, 0, "+09:00"),
          "active" => true
        },
        {"id" => 2, "name" => nil, "amount" => nil, "ratio" => nil, "born" => nil, "at" => nil, "active" => nil}
      ]
    end

    # The records read back, with the amount rounded to its decimals, and the time in UTC.
    let :expected do
      [
        records[0].merge("amount" => BigDecimal("12.35"), "at" => Time.utc(2026, 10, 13, 0, 30, 0)),
        records[1]
      ]
    end

    before do
      skip "The parquet gem is a Rust extension, which JRuby cannot load" if defined?(JRuby)
    end

    after do
      FileUtils.rm_rf(dir)
    end

    def path(name = "people.parquet")
      IOStreams.path(dir, name)
    end

    def write(target = path.schema(schema), list = records)
      target.writer(:hash) { |writer| list.each { |record| writer << record } }
    end

    def read(source = path)
      list = []
      source.each(:hash) { |record| list << record }
      list
    end

    it "gives each row its record number, counting from 1, and no line, since its rows are not lines" do
      write(path.schema(schema), records * 3)
      list = []
      path.schema(schema).each(:slice, size: 4) { |slice| list << slice }

      assert_equal [1, 5], list.map(&:record_number)
      assert_equal [nil, nil], list.map(&:line_number)
      assert_equal [[nil, 5], [nil, 6]], list.last.each.map { |_row, line, record| [line, record] }.first(2)
    end

    # Runs the block with the local time zone of the process.
    def in_time_zone(zone)
      original  = ENV.fetch("TZ", nil)
      ENV["TZ"] = zone
      yield
    ensure
      ENV["TZ"] = original
    end

    describe "empty text that another writer stored" do
      before do
        require "parquet"
        columns = [{"name" => "string"}, {"data" => "binary"}, {"note" => "string"}, {"age" => "int64"}]
        ::Parquet.write_rows([["", "".b, " ", 1]].each, schema: columns, write_to: path.to_s)
      end

      let :missing do
        [{"name" => nil, "data" => nil, "note" => " ", "age" => 1}]
      end

      it "reads empty text, and empty binary data, as nil, a missing value, without a schema, as its slices and copies do" do
        slices = []
        path.each(:slice, size: 10) { |slice| slices << slice }
        output = StringIO.new
        path.copy_to(IOStreams.stream(output).format(:json), mode: :hash)

        assert_equal missing, read
        assert_equal(missing, slices.flat_map { |slice| read(IOStreams.stream(slice)) })
        assert_equal %({"name":null,"data":null,"note":" ","age":1}\n), output.string
      end

      it "reads it as nil with a schema too" do
        assert_equal missing, read(path.schema(path.infer_schema))
      end
    end

    it "reads slices that carry the schema of the file, whose values JSON keeps exactly" do
      path = IOStreams.path(dir, "people.parquet")
      path.schema(schema).writer(:hash) { |io| records.each { |record| io << record } }

      slices = []
      IOStreams.path(dir, "people.parquet").each(:slice, size: 10) { |slice| slices << slice }
      stored = IOStreams.slice(JSON.parse(JSON.generate(slices.first.to_h)))
      read   = []
      IOStreams.stream(stored).each(:hash) { |record| read << record }

      assert_equal IOStreams.path(dir, "people.parquet").infer_schema.to_h.except(:$schema), slices.first.schema.to_h
      assert_equal expected, read
    end

    describe "a file that cannot be read" do
      it "raises Corrupt for a file that is not Parquet" do
        File.write(path.to_s, "id,name\n1,Jack\n")

        error = assert_raises(IOStreams::Errors::Corrupt) { read }
        assert_instance_of RuntimeError, error
      end

      it "raises Corrupt for an empty file" do
        File.write(path.to_s, "")

        assert_raises(IOStreams::Errors::Corrupt) { read }
      end

      it "raises Corrupt for a file that is cut short" do
        write
        bytes = File.binread(path.to_s)
        File.binwrite(path.to_s, bytes.byteslice(0, bytes.bytesize / 2))

        assert_raises(IOStreams::Errors::Corrupt) { read }
      end

      it "raises Corrupt for a damaged file when it reads the columns for a schema" do
        File.write(path.to_s, "not a Parquet file")
        subset = schema.merge(fieldsMatch: "subset")

        assert_raises(IOStreams::Errors::Corrupt) { read(path.schema(subset)) }
      end

      it "does not tag an exception that the block raises, which the gem raises again" do
        write
        raised = RuntimeError.new("Parquet error: from the block")

        error = assert_raises(RuntimeError) { path.each(:hash) { |record| raise(raised) if record } }
        assert_same raised, error
        refute_kind_of IOStreams::Errors::StreamError, error
      end

      it "keeps the tag of a damaged file that the block reads, rather than tagging it again" do
        write
        damaged = path("damaged.parquet")
        File.write(damaged.to_s, "not a Parquet file")

        error = assert_raises(IOStreams::Errors::Corrupt) { path.each(:hash) { read(damaged) } }
        assert_instance_of RuntimeError, error
      end

      it "names the file that it cannot read" do
        File.write(path.to_s, "not a Parquet file")

        error = assert_raises(IOStreams::Errors::Corrupt) { read }
        assert_equal path.display_name, error.display_name
        assert_match(/\A#{Regexp.escape(path.display_name)}: /, error.message)
      end

      describe "a damaged file that makes the gem panic" do
        before do
          require "parquet"
        end

        # A file of one integer column with one byte changed, which the parquet gem 0.9.0 reads as a panic of its Rust
        # code, raised as Ruby's `fatal`, which `rescue StandardError` does not rescue, while it reads its schema.
        let :damaged do
          IOStreams.path(File.join(File.dirname(__FILE__), "files", "damaged.parquet"))
        end

        # The class of the exception that the gem raises for a panic, which has no constant.
        let :fatal do
          ObjectSpace.each_object(Class).find { |klass| klass.name == "fatal" }
        end

        # Raises the panic as the parquet gem raises a panic of its Rust code, with Ruby's `rb_exc_fatal`, which no
        # `rescue` rescues until it has passed an `ensure` clause, see `IOStreams::Parquet.within_gem`. A plain
        # `raise(panic)` would only check that a `fatal` is converted, since Ruby's `raise` can be rescued without
        # passing an `ensure`, and not that IOStreams rescues the `fatal` that the gem raises.
        def raise_panic(panic)
          require "fiddle"
          # Ruby's C functions must be called with the GVL, which Fiddle otherwise releases.
          fatal_error = Fiddle::Function.new(Fiddle::Handle::DEFAULT["rb_exc_fatal"], [Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOID,
                                             need_gvl: true)
          fatal_error.call(Fiddle.dlwrap(panic))
        end

        # Returns the StandardError that the block raises, or nil.
        def rescue_standard_error
          yield
          nil
        rescue StandardError => e
          e
        end

        # Returns [String] what the block writes to the standard error of the process, where the Rust code of the gem
        # writes the message of each panic, which is restored once the block returns or raises.
        def capture_stderr
          require "tempfile"
          stderr = $stderr.dup
          Tempfile.create("iostreams_stderr") do |file|
            $stderr.reopen(file)
            begin
              yield
            ensure
              $stderr.reopen(stderr)
              stderr.close
            end
            File.read(file.path)
          end
        end

        it "raises Corrupt, which rescue StandardError rescues, naming the file" do
          error  = nil
          output = capture_stderr { error = rescue_standard_error { read(damaged) } }

          assert_kind_of IOStreams::Errors::Corrupt, error
          assert_instance_of IOStreams::Errors::StreamFailure, error
          assert_equal damaged.display_name, error.display_name
          assert_equal "#{damaged.display_name}: The parquet gem could not read the file: offset + len out of bounds", error.message
          assert_equal "fatal", error.cause.class.name
          # The gem writes the message of the panic itself.
          assert_includes output, "offset + len out of bounds"
        end

        it "raises Corrupt for each mode that reads the rows, also of a compressed file" do
          compressed = path("damaged.parquet.gz")
          compressed.writer(:stream) { |io| io.write(File.binread(damaged.to_s)) }
          errors = []
          capture_stderr do
            errors << rescue_standard_error { damaged.each(:array) { nil } }
            errors << rescue_standard_error { damaged.each(:slice, size: 10) { nil } }
            errors << rescue_standard_error { read(compressed) }
          end

          errors.each { |error| assert_kind_of IOStreams::Errors::Corrupt, error }
          assert_equal compressed.display_name, errors.last.display_name
        end

        it "raises Corrupt in a thread other than the main thread, without stopping the main thread" do
          error = nil
          capture_stderr { error = Thread.new { rescue_standard_error { read(damaged) } }.value }

          assert_kind_of IOStreams::Errors::Corrupt, error
        end

        it "reads the schema that the file declares, which does not screen it" do
          assert_equal [{name: "id", type: "integer"}], damaged.infer_schema.to_h[:fields]
        end

        it "reads another file once it panicked" do
          write
          capture_stderr { rescue_standard_error { read(damaged) } }

          assert_equal expected, read(path.schema(schema))
        end

        it "raises a panic of the gem as a StreamFailure, tagged as Corrupt, whose cause is the panic" do
          write
          panic = fatal.new("index out of bounds")

          error = ::Parquet.stub(:each_row, ->(*, **) { raise_panic(panic) }) { rescue_standard_error { read } }

          assert_instance_of IOStreams::Errors::StreamFailure, error
          assert_kind_of IOStreams::Errors::Corrupt, error
          assert_equal "#{path.display_name}: The parquet gem could not read the file: index out of bounds", error.message
          assert_same panic, error.cause
        end

        it "raises a panic of the gem as Corrupt when it reads the columns of the file" do
          write
          panic = fatal.new("index out of bounds")

          error = ::Parquet.stub(:metadata, ->(*) { raise_panic(panic) }) { rescue_standard_error { path.infer_schema } }

          assert_kind_of IOStreams::Errors::Corrupt, error
          assert_same panic, error.cause
        end

        it "raises the fatal that the block raises as it is" do
          write
          raised = fatal.new("from the block")

          error = assert_raises(fatal) { path.each(:hash) { |record| raise_panic(raised) if record } }
          assert_same raised, error
        end

        it "raises a panic of the gem when it writes, in the thread of the gem, as a StreamFailure, and writes nothing" do
          panic = fatal.new("index out of bounds")

          error = ::Parquet.stub(:write_rows, ->(*, **) { raise_panic(panic) }) { rescue_standard_error { write } }

          assert_instance_of IOStreams::Errors::StreamFailure, error
          assert_equal "#{path.display_name}: The parquet gem could not write the file: index out of bounds", error.message
          assert_same panic, error.cause
          refute_path_exists path.to_s
        end
      end
    end

    it "reads the records written, with the type of each field" do
      write

      assert_equal expected, read(path.schema(schema))
    end

    it "reads the typed values of a file without a schema" do
      write
      list = read

      assert_equal expected, list
      assert_instance_of BigDecimal, list.first["amount"]
      assert_instance_of Date, list.first["born"]
      assert_instance_of Time, list.first["at"]
    end

    it "converts the text of each value to the type of its field when writing" do
      text = {"id" => "3", "name" => "Jill", "amount" => "7.1", "ratio" => "1e3", "born" => "1999-12-31",
              "at" => "2026-10-13T00:00:00Z", "active" => "false"}
      write(path.schema(schema), [text])

      assert_equal(
        [{"id" => 3, "name" => "Jill", "amount" => BigDecimal("7.1"), "ratio" => 1000.0, "born" => Date.new(1999, 12, 31),
          "at" => Time.utc(2026, 10, 13), "active" => false}],
        read
      )
    end

    it "writes each date as the same day, whatever the time zone of the process" do
      dates = [Date.new(1950, 1, 12), Date.new(1969, 12, 31), Date.new(1970, 1, 1), Date.new(1970, 1, 2),
               Date.new(2026, 10, 20)]
      born  = {fields: [{name: "born", type: "date"}]}

      %w[America/New_York Europe/Berlin Asia/Tokyo Pacific/Honolulu].each do |zone|
        in_time_zone(zone) do
          write(path.schema(born), dates.map { |date| {"born" => date} })

          assert_equal dates, read.map { |record| record["born"] }, zone
        end
      end
    end

    it "writes a time before 1970 with its fraction of a second" do
      times = [Time.utc(1969, 12, 31, 23, 59, 59.5r), Time.new(1950, 1, 12, 6, 30, 15.123456r, "+05:30")]
      at    = {fields: [{name: "at", type: "datetime"}]}

      in_time_zone("America/New_York") { write(path.schema(at), times.map { |time| {"at" => time} }) }

      assert_equal(
        [Time.utc(1969, 12, 31, 23, 59, 59.5r), Time.utc(1950, 1, 12, 1, 0, 15.123456r)],
        read.map { |record| record["at"] }
      )
    end

    it "writes a time that acts as a Time without being one, such as the ActiveSupport::TimeWithZone of Rails" do
      # Answers is_a?(Time), as ActiveSupport::TimeWithZone does, which a gem that checks the class itself does not take.
      zoned = Class.new(SimpleDelegator) do
        def is_a?(klass)
          klass == Time || super
        end
        alias_method :kind_of?, :is_a?
      end
      time = zoned.new(Time.new(2026, 10, 20, 9, 30, 0.25r, "-04:00"))

      write(path.schema(schema), [{"id" => 1, "at" => time}])

      assert_equal Time.utc(2026, 10, 20, 13, 30, 0.25r), read.first["at"]
    end

    describe "a time of day" do
      let :times do
        {fields: [{name: "id", type: "integer"}, {name: "at", type: "time"}]}
      end

      before do
        zoned = Class.new(SimpleDelegator) do
          def is_a?(klass)
            klass == Time || super
          end
          alias_method :kind_of?, :is_a?
        end
        values = ["09:30:15.123456-05:00", Time.new(2026, 7, 15, 23, 45, 0, "+02:00"),
                  zoned.new(Time.new(2000, 1, 1, 9, 30, 0.25r, "-05:00")), nil]
        write(path.schema(times), values.each_with_index.map { |value, index| {"id" => index, "at" => value} })
      end

      # The time of the clock of each value written, in UTC, on 2000-01-01.
      let :clocks do
        [Time.utc(2000, 1, 1, 9, 30, 15.123456r), Time.utc(2000, 1, 1, 23, 45), Time.utc(2000, 1, 1, 9, 30, 0.25r), nil]
      end

      it "writes the time of its clock, in a column that is not adjusted to UTC" do
        column = ::Parquet.metadata(path.to_s)["schema"]["fields"].find { |field| field["name"] == "at" }

        assert_equal({"type" => "Time", "is_adjusted_to_utc" => "false", "unit" => "micros"}, column["logical_type"])
      end

      it "reads it on 2000-01-01, rather than on the day that it is read, with or without a schema" do
        assert_equal(clocks, read.map { |record| record["at"] })
        assert_equal(clocks, read(path.schema(times)).map { |record| record["at"] })
      end

      it "reads it with a schema that skips the other columns, or skips it" do
        at = read(path.schema(fields: [{name: "at", type: "time"}], fieldsMatch: "subset"))
        id = read(path.schema(fields: [{name: "id", type: "integer"}], fieldsMatch: "subset"))

        # The last record, whose only value read is null, is still a record.
        assert_equal(clocks, at.map { |record| record.fetch("at") })
        assert_equal([0, 1, 2, 3], id.map { |record| record["id"] })
      end

      it "copies it into a CSV file with the schema as the time of its clock" do
        csv = path("times.csv").schema(times)
        csv.copy_from(path, mode: :hash)

        assert_equal "id,at\n0,09:30:15.123456\n1,23:45:00\n2,09:30:00.250\n3,\n", csv.read
      end

      describe "copied into a file whose time field has a timeZone" do
        let :new_york do
          {fields: [{name: "id", type: "integer"}, {name: "at", type: "time", timeZone: "America/New_York"}]}
        end

        # The clocks of the file, which a time field in New York writes as they are.
        let :clocks_text do
          "id,at\n0,09:30:15.123456\n1,23:45:00\n2,09:30:00.250\n3,\n"
        end

        # Returns [String] the text of a CSV file that the records of the source, read through the contract of the
        # target, are written to through it, which a copy writes too.
        def read_then_write(source, contract)
          records = []
          source.as(contract).each(:hash) { |record| records << record }
          csv = path("read-then-written.csv").as(contract)
          csv.writer(:hash) { |writer| records.each { |record| writer << record } }
          csv.read
        end

        it "writes the clock that the file holds, as reading it through the contract of the target does, in every mode" do
          [nil, :array, :hash].each do |mode|
            csv = path("times-#{mode}.csv").as(new_york)
            csv.copy_from(path, mode: mode)

            assert_equal clocks_text, csv.read, mode.inspect
          end
          assert_equal clocks_text, read_then_write(path, new_york)
        end

        it "writes the clock with a schema of the file written" do
          csv = path("times.csv").schema(new_york)
          csv.copy_from(path)

          assert_equal clocks_text, csv.read
        end

        it "writes the clock of a slice of the file, which holds it as the file does" do
          slices = []
          path.each(:slice, size: 10) { |slice| slices << slice }
          csv = path("times.csv").as(new_york)
          csv.copy_from(IOStreams.stream(slices.first))

          assert_equal clocks_text, csv.read
        end

        it "writes a time of a source with a schema of its own as that schema reads it, a clock in UTC without a zone" do
          csv = path("times.csv").as(new_york)
          csv.copy_from(path.schema(times))

          # 09:30 in UTC is 04:30 in New York on 2000-01-01, as reading the source through the contract reads it.
          assert_equal "id,at\n0,04:30:15.123456\n1,18:45:00\n2,04:30:00.250\n3,\n", csv.read
          assert_equal csv.read, read_then_write(path.schema(times), new_york)
        end

        it "leaves the source as it is" do
          source = path
          path("times.csv").as(new_york).copy_from(source)

          assert_nil source.schema
          assert_equal(clocks, read(source).map { |record| record["at"] })
        end

        it "writes the clock to a writer that is already open, by its own schema, in either mode" do
          %i[array hash].each do |mode|
            csv = path("times-#{mode}.csv").as(new_york)
            csv.writer(mode) do |writer|
              # Which schema it writes by is not part of the interface of the writer.
              refute_respond_to writer, :clocks_schema
              IOStreams.stream(writer).copy_from(path, mode: mode)
            end

            assert_equal clocks_text, csv.read, mode.inspect
          end
        end

        it "finds the schema of the target only for rows that declare times of day" do
          unused   = -> { flunk "The schema of the target was found for rows without times of day" }
          declared = IOStreams::Schema.new(fields: [{name: "id", type: "integer"}])

          csv = IOStreams::Tabular.new(format: :csv, clocks_schema: unused)
          # A format of text declares no times of day, so neither the block nor the Proc is called.
          csv.read_declared { flunk }

          assert_nil IOStreams::Tabular::Parser::Parquet.clocks(unused) { declared }
          assert_nil IOStreams::Tabular::Parser::Parquet.clocks(-> {}) { IOStreams::Schema.new(times) }
          refute_nil IOStreams::Tabular::Parser::Parquet.clocks(-> { IOStreams::Schema.new(new_york) }) { IOStreams::Schema.new(times) }
        end

        describe "with both a schema and a contract" do
          let :utc_times do
            {fields: [{name: "id", type: "integer"}, {name: "at", type: "time"}]}
          end

          # Returns [String] what a target with the schema and the contract holds once a loop has written each record of
          # the file, read through the contract, which casts each value before the schema renders it.
          def loop_text(schema, contract)
            records = []
            path.as(contract).each(:hash) { |record| records << record }
            csv = path("loop.csv").schema(schema).as(contract)
            csv.writer(:hash) { |writer| records.each { |record| writer << record } }
            csv.read
          end

          it "reads the clocks by the contract, which takes each value first, as reading through it does" do
            [[utc_times, new_york], [new_york, utc_times]].each do |schema, contract|
              expected = loop_text(schema, contract)
              %i[array hash].each do |mode|
                csv = path("times-#{mode}.csv").schema(schema).as(contract)
                csv.copy_from(path, mode: mode)

                assert_equal expected, csv.read, [schema, contract, mode].inspect
              end
              open = path("open.csv").schema(schema).as(contract)
              open.writer(:hash) { |writer| IOStreams.stream(writer).copy_from(path, mode: :hash) }

              assert_equal expected, open.read, [schema, contract].inspect
            end
            # The contract in New York reads the clocks of the file as they are.
            assert_equal "id,at\n0,09:30:15.123456\n1,23:45:00\n2,09:30:00.250\n3,\n", loop_text(utc_times, new_york)
          end
        end

        it "writes the clock from a loop that reads through the contract of the target, rather than as a time in UTC" do
          loop_text = lambda do |source|
            csv = path("times.csv").as(new_york)
            csv.writer(:hash) { |writer| source.each(:hash) { |record| writer << record } }
            csv.read
          end

          assert_equal clocks_text, loop_text.call(path.as(new_york))
          # Without a schema, a time of day leaves IOStreams as a time on 2000-01-01 in UTC, which is 04:30 in New York.
          assert_equal "id,at\n0,04:30:15.123456\n1,18:45:00\n2,04:30:00.250\n3,\n", loop_text.call(path)
        end

        it "reads the schema of the target from its file only once the source is open, as before" do
          schema = ::File.join(dir, "broken.json")
          ::File.write(schema, "{")
          csv = path("times.csv").schema(schema)

          # The source that cannot be read raises, rather than the schema that the copy has not needed yet.
          assert_raises(IOStreams::Errors::NotFound) { csv.copy_from(path("missing.parquet")) }
        end
      end
    end

    it "copies a datetime into a file whose datetime field has a timeZone as the time that it is" do
      write
      fields   = [{name: "id", type: "integer"}, {name: "at", type: "datetime", timeZone: "America/New_York"}]
      contract = {fields: fields, fieldsMatch: "subset"}
      csv = path("at.csv").as(contract)
      csv.copy_from(path, mode: :hash)

      assert_equal "id,at\n1,2026-10-13T00:30:00Z\n2,\n", csv.read
    end

    it "writes a duration as its ISO 8601 text, which a schema with the field reads back as a Duration" do
      durations = {fields: [{name: "id", type: "integer"}, {name: "length", type: "duration"}]}
      write(path.schema(durations), [{"id" => 1, "length" => "P1M2DT3H"}, {"id" => 2, "length" => nil}])

      assert_equal [{"id" => 1, "length" => "P1M2DT3H"}, {"id" => 2, "length" => nil}], read
      length = read(path.schema(durations)).first["length"]

      assert_instance_of ActiveSupport::Duration, length
      assert_equal({months: 1, days: 2, hours: 3}, length.parts)
    end

    it "writes object and array fields as their JSON text, which a schema with the fields reads back" do
      json   = {fields: [{name: "id", type: "integer"}, {name: "prefs", type: "object"}, {name: "tags", type: "array"}]}
      record = {"id" => 1, "prefs" => {"theme" => "dark", "limit" => BigDecimal("12.5")}, "tags" => ["a", 1]}

      write(path.schema(json), [record])

      assert_equal [{"id" => 1, "prefs" => {"theme" => "dark", "limit" => "12.5"}, "tags" => ["a", 1]}], read(path.schema(json))
      assert_equal [{"id" => 1, "prefs" => %({"theme":"dark","limit":"12.5"}), "tags" => %(["a",1])}], read
    end

    it "writes the fields that a record does not have as null" do
      write(path.schema(schema), [{"id" => 4}])

      assert_equal [{"id" => 4, "name" => nil, "amount" => nil, "ratio" => nil, "born" => nil, "at" => nil, "active" => nil}],
                   read
    end

    it "writes rows in the order of the fields" do
      path.schema(schema).writer(:array) { |writer| writer << [5, "Joe"] }

      assert_equal [{"id" => 5, "name" => "Joe", "amount" => nil, "ratio" => nil, "born" => nil, "at" => nil, "active" => nil}],
                   read
    end

    it "reads each row as the value of every field of the schema, in order, after a header row of the names of the fields" do
      write
      rows = []
      path.schema(schema).each(:array) { |row| rows << row }

      assert_equal [schema[:fields].map { |field| field[:name] }, *expected.map(&:values)], rows
      assert path.schema(schema).reader(:array, &:header?)

      rows = []
      path.schema(fieldsMatch: "subset", fields: [{name: "Name", type: "string"}, {name: "ID", type: "integer"}]).each(:array) { |row| rows << row }

      assert_equal [%w[Name ID], ["Jack", 1], [nil, 2]], rows
    end

    it "reads the rows of a file without a schema after a header row of its columns" do
      write
      rows = []
      path.each(:array) { |row| rows << row }

      assert_equal [expected.first.keys, *expected.map(&:values)], rows
      assert path.reader(:array, &:header?)
    end

    it "copies the rows of a file without a schema into a CSV file, with its columns as the header row" do
      write
      path("people.csv").copy_from(path, mode: :array)

      assert_equal "id,name,amount,ratio,born,at,active\n1,Jack,12.35,0.5,2000-02-29,2026-10-13T00:30:00Z,true\n2,,,,,,\n",
                   File.read(File.join(dir, "people.csv"))
    end

    it "writes the rows that it reads into a file with the same records" do
      write
      rows = []
      path.schema(schema).each(:array) { |row| rows << row }
      path("copy.parquet").schema(schema).writer(:array) { |writer| rows.each { |row| writer << row } }

      assert_equal expected, read(path("copy.parquet"))
    end

    it "copies its rows into a CSV file, with a header row of the names of the fields" do
      write
      subset = {fieldsMatch: "subset", fields: [{name: "name", type: "string"}, {name: "id", type: "integer"}]}
      path("people.csv").copy_from(path.schema(subset), mode: :array)

      assert_equal "name,id\nJack,1\n,2\n", File.read(File.join(dir, "people.csv"))
    end

    it "reads the columns of a file by the fields of a schema that skips the others" do
      write
      subset = {fieldsMatch: "subset", fields: [{name: "ID", type: "integer"}, {name: "Name", type: "string"}]}

      assert_equal [{"ID" => 1, "Name" => "Jack"}, {"ID" => 2, "Name" => nil}], read(path.schema(subset))
    end

    it "raises when the columns of a file do not match the schema" do
      write
      other = {fields: [{name: "id", type: "integer"}]}

      assert_raises(IOStreams::Errors::InvalidHeader) { read(path.schema(other)) }
    end

    it "raises when a value is not of the type of its field" do
      write
      dates = {fieldsMatch: "subset", fields: [{name: "name", type: "date"}]}

      assert_raises(IOStreams::Errors::InvalidValue) { read(path.schema(dates)) }
    end

    it "reads and writes a compressed file" do
      write(path("people.parquet.gz").schema(schema))

      assert_equal expected, read(path("people.parquet.gz"))
    end

    it "reads a stream that is not a file" do
      write
      io = StringIO.new(File.binread(File.join(dir, "people.parquet")))

      assert_equal expected, read(IOStreams.stream(io).format(:parquet))
    end

    it "copies records to and from CSV" do
      write
      path("people.csv").schema(schema).copy_from(path, mode: :hash)

      assert_equal "id,name,amount,ratio,born,at,active\n" \
                   "1,Jack,12.35,0.5,2000-02-29,2026-10-13T00:30:00Z,true\n" \
                   "2,,,,,,\n",
                   File.read(File.join(dir, "people.csv"))

      path("copy.parquet").schema(schema).copy_from(path("people.csv").schema(schema), mode: :hash)

      assert_equal expected, read(path("copy.parquet"))
    end

    it "copies the rows of a CSV file, whose first row is its header row" do
      File.write(File.join(dir, "people.csv"), "name,id\nJack,1\nJill,2\n")
      path.schema(fields: [{name: "id", type: "integer"}, {name: "name", type: "string"}]).
        copy_from(path("people.csv"), mode: :array)

      assert_equal [{"id" => 1, "name" => "Jack"}, {"id" => 2, "name" => "Jill"}], read
    end

    it "keeps the records written before the block leaves early" do
      result = path.schema(schema).writer(:hash) do |writer|
        writer << records[0]
        break :left
      end

      assert_equal :left, result
      assert_equal [expected[0]], read
    end

    it "writes nothing when the block raises" do
      error = assert_raises(RuntimeError) do
        path.schema(schema).writer(:hash) do |writer|
          writer << records[0]
          raise "boom"
        end
      end

      assert_equal "boom", error.message
      refute_path_exists File.join(dir, "people.parquet")
    end

    it "writes nothing when the thread that writes the records is killed" do
      started = Queue.new
      thread  = Thread.new do
        path.schema(schema).writer(:hash) do |writer|
          writer << records[0]
          started << true
          sleep
        end
      end
      started.pop
      thread.kill.join

      refute_path_exists File.join(dir, "people.parquet")
    end

    it "raises when a required field has no value" do
      assert_raises(IOStreams::Errors::InvalidValue) { write(path.schema(schema), [{"name" => "Jack"}]) }
    end

    it "writes a required field that allows blank values as a column that can be null" do
      blank = {fields: [{name: "id", type: "integer"}, {name: "email", type: "string", constraints: {required: true}, allowBlank: true}]}
      write(path.schema(blank), [{"id" => 1, "email" => nil}, {"id" => 2, "email" => "jack@example.org"}])

      assert_equal [{"id" => 1, "email" => nil}, {"id" => 2, "email" => "jack@example.org"}], read(path.schema(blank))
    end

    it "writes a record or row without values as a row of nulls, which is read back as a record, since a row is never blank" do
      people = {fields: [{name: "name", type: "string"}, {name: "age", type: "integer"}]}
      write(path.schema(people), [{"name" => "Jack", "age" => 21}, {}])
      path("rows.parquet").schema(people).writer(:array) do |writer|
        writer << ["Jill", 22]
        writer << []
      end

      assert_equal [{"name" => "Jack", "age" => 21}, {"name" => nil, "age" => nil}], read(path.schema(people))
      assert_equal [{"name" => "Jill", "age" => 22}, {"name" => nil, "age" => nil}], read(path("rows.parquet").schema(people))
    end

    it "raises for a record without values written with a field that is required" do
      required = {fields: [{name: "name", type: "string", constraints: {required: true}}]}

      error = assert_raises(IOStreams::Errors::InvalidValue) { write(path.schema(required), [{}]) }
      assert_match(/Field "name" is required/, error.message)
    end

    it "raises when writing without a schema, before it replaces an existing file" do
      File.write(File.join(dir, "people.parquet"), "existing")
      error = assert_raises(ArgumentError) { write(path) }

      assert_match(/needs a schema/, error.message)
      assert_equal "existing", File.read(File.join(dir, "people.parquet"))
    end

    it "raises for a number without decimals or floatNumber" do
      numbers = {fields: [{name: "amount", type: "number"}]}

      error = assert_raises(ArgumentError) { write(path.schema(numbers), [{"amount" => 1}]) }
      assert_match(/needs `decimals`/, error.message)
    end

    it "raises for a field of type any, before it replaces an existing file" do
      File.write(File.join(dir, "people.parquet"), "existing")
      any = {fields: [{name: "value"}]}

      error = assert_raises(ArgumentError) { write(path.schema(any), [{"value" => 1}]) }
      assert_match(/has no Parquet type/, error.message)
      assert_equal "existing", File.read(File.join(dir, "people.parquet"))
    end

    it "raises for a number that a decimal cannot hold, naming its field, as Frictionless spells it" do
      error = assert_raises(IOStreams::Errors::InvalidValue) { write(path.schema(schema), [{"id" => 1, "amount" => "NaN"}]) }
      assert_match(/\AField "amount": NaN is not finite, so it cannot be written as a Parquet decimal/, error.message)
      assert_equal "amount", error.field
      assert_predicate error.value, :nan?

      error = assert_raises(IOStreams::Errors::InvalidValue) { write(path.schema(schema), [{"id" => 1, "amount" => "-Infinity"}]) }
      assert_match(/\AField "amount": -INF is not finite/, error.message)
    end

    it "rounds a number to its decimals as CSV writes it" do
      numbers = {
        fields: [
          {name: "pay", type: "number", floatNumber: true, decimals: 2},
          {name: "whole", type: "number", floatNumber: true, decimals: 0},
          {name: "amount", type: "number", decimals: 2}
        ]
      }
      values  = [0.125, 0.375, 2.675, 2.5]
      list    = values.map { |value| {"pay" => value, "whole" => value, "amount" => value} }
      write(path.schema(numbers), list)
      write(path("people.csv").schema(numbers), list)
      csv = read(path("people.csv").schema(numbers))

      assert_equal csv, read
      assert_equal(values.map { |value| Float(format("%.2f", value)) }, read.map { |record| record["pay"] })
      assert_equal(values.map { |value| Float(format("%.0f", value)) }, read.map { |record| record["whole"] })
    end

    it "reads a decimal of more digits after its point than the decimals of its field rounded to them, and zero for -0.0049" do
      wide   = {fields: [{name: "amount", type: "number", decimals: 4}]}
      narrow = {fields: [{name: "amount", type: "number", decimals: 2}]}
      write(path.schema(wide), [{"amount" => "12.3456"}, {"amount" => "-0.0049"}])

      assert_equal([BigDecimal("12.3456"), BigDecimal("-0.0049")], read.map { |record| record["amount"] })
      amounts = read(path.schema(narrow)).map { |record| record["amount"] }

      assert_equal [BigDecimal("12.35"), BigDecimal("0")], amounts
      assert_equal "0.0", amounts.last.to_s
    end

    it "writes a double that is not finite, whatever its decimals" do
      doubles = {fields: [{name: "ratio", type: "number", floatNumber: true, decimals: 0}]}
      write(path.schema(doubles), [{"ratio" => Float::NAN}, {"ratio" => -Float::INFINITY}])
      ratios = read.map { |record| record["ratio"] }

      assert_predicate ratios.first, :nan?
      assert_equal(-Float::INFINITY, ratios.last)
    end

    it "raises for an integer outside the range of an int64, naming its field, when the record is written" do
      path.schema(schema).writer(:hash) do |writer|
        writer << records[0]
        error = assert_raises(IOStreams::Errors::InvalidValue) { writer << {"id" => 2**63} }
        assert_match(/Field "id": .* outside the range of a Parquet int64/, error.message)
        assert_equal ["id", 2**63], [error.field, error.value]
        writer << {"id" => -(2**63)}
        break
      end

      assert_equal([expected[0]["id"], -(2**63)], read.map { |record| record["id"] })
    end

    it "raises for a number with more digits before its decimal point than its decimal holds" do
      wide = {fields: [{name: "amount", type: "number", decimals: 36}]}

      error = assert_raises(IOStreams::Errors::InvalidValue) { write(path.schema(wide), [{"amount" => "123.5"}]) }
      assert_match(/Field "amount": 123.5000* has more than 2 digits before its decimal point/, error.message)
      assert_equal ["amount", BigDecimal("123.5")], [error.field, error.value]
      write(path.schema(wide), [{"amount" => "99.5"}])

      assert_equal [{"amount" => BigDecimal("99.5")}], read
    end

    it "raises for the line mode" do
      write

      error = assert_raises(ArgumentError) { path.each(:line) { nil } }
      assert_match(/has no lines/, error.message)
      assert_raises(ArgumentError) { path("other.parquet").writer(:line) { nil } }
    end

    it "raises for the options of lines" do
      write

      assert_raises(ArgumentError) { path.each(:hash, delimiter: "\n") { nil } }
      assert_raises(ArgumentError) { path.each(:array, embedded_within: '"') { nil } }
      error = assert_raises(ArgumentError) { path.each(:hash, buffer_size: 4096) { nil } }
      assert_equal ":buffer_size cannot be used with the :parquet format, whose rows are not lines of text", error.message
      assert_raises(ArgumentError) { path("other.parquet").schema(schema).writer(:hash, delimiter: "\n") { nil } }
    end

    it "raises for an encoding, since its rows are not text" do
      write

      error = assert_raises(ArgumentError) { path.encoding("ISO-8859-1").each(:hash) { nil } }
      assert_match(/#encoding cannot be used with the :parquet format/, error.message)
      assert_raises(ArgumentError) { path("other.parquet").encoding("UTF-8").schema(schema).writer(:hash) { nil } }
    end

    describe "#option" do
      # Returns [Array<String>] the compression of each column of the file written.
      def compressions(name = "people.parquet")
        ::Parquet.metadata(File.join(dir, name))["row_groups"].first["columns"].map { |column| column["compression"] }
      end

      it "writes with the compression set" do
        write(path.schema(schema).option(:parquet, compression: "zstd"))

        assert(compressions.all? { |compression| compression.start_with?("ZSTD") })
        assert_equal expected, read
      end

      it "writes snappy by default" do
        write

        assert_equal ["SNAPPY"], compressions.uniq
      end

      it "accepts a symbol" do
        write(path.schema(schema).option(:parquet, compression: :gzip))

        assert(compressions.all? { |compression| compression.start_with?("GZIP") })
      end

      it "ignores the compression when reading, since the file records it" do
        write

        assert_equal expected, read(path.option(:parquet, compression: "zstd"))
      end

      it "applies to a stream without a file name" do
        io = StringIO.new(+"")
        IOStreams.stream(io).format(:parquet).schema(schema).option(:parquet, compression: "lz4").writer(:hash) do |writer|
          writer << records[0]
        end

        assert_equal [expected[0]], read(IOStreams.stream(StringIO.new(io.string)).format(:parquet))
      end

      it "is ignored for a file that is not Parquet" do
        target = path("people.csv").schema(schema).option(:parquet, compression: "zstd")
        write(target)

        assert_equal 3, File.readlines(File.join(dir, "people.csv")).size
      end

      it "raises for an option that Parquet does not have, as soon as it is set" do
        error = assert_raises(ArgumentError) { path.option(:parquet, level: 3) }

        assert_match(/Unknown option :level for a :parquet stream/, error.message)
      end

      it "raises for a compression that Parquet does not have, before it replaces an existing file" do
        File.write(File.join(dir, "people.parquet"), "existing")
        error = assert_raises(ArgumentError) { write(path.schema(schema).option(:parquet, compression: "xz")) }

        assert_match(/Unknown Parquet compression: "xz"/, error.message)
        assert_equal "existing", File.read(File.join(dir, "people.parquet"))
      end

      it "returns the options set" do
        target = path.option(:parquet, compression: "zstd")

        assert_equal({compression: "zstd"}, target.setting(:parquet))
      end

      it "gives a copy its own options" do
        original = path.option(:parquet, compression: "zstd")
        copy     = original.dup.option(:parquet, compression: "gzip")

        assert_equal({compression: "zstd"}, original.setting(:parquet))
        assert_equal({compression: "gzip"}, copy.setting(:parquet))
      end

      it "accepts the name of the format as a String, such as from configuration" do
        assert_equal({compression: "zstd"}, path.option("parquet", compression: "zstd").setting("parquet"))
      end

      it "is set with #option_or_stream, whether or not streams were set" do
        assert_equal({compression: "zstd"}, path.option_or_stream(:parquet, compression: "zstd").setting(:parquet))
        assert_equal({compression: "zstd"}, path.stream(:gz).option_or_stream(:parquet, compression: "zstd").setting(:parquet))
      end

      it "is kept by #raw, which only changes how the bytes are stored" do
        target = path.option(:parquet, compression: "zstd").raw

        assert_equal({compression: "zstd"}, target.setting(:parquet))
        assert_equal({compression: "gzip"}, target.option(:parquet, compression: "gzip").setting(:parquet))
      end

      it "cannot be changed on a frozen path, nor through the options that it returns" do
        target = path.option(:parquet, compression: "zstd").freeze

        assert_raises(FrozenError) { target.option(:parquet, compression: "gzip") }
        assert_raises(FrozenError) { target.setting(:parquet)[:compression] = "gzip" }
        assert_equal({compression: "zstd"}, target.setting(:parquet))
      end

      it "is cleared by #join and #directory, since it was set for the file of the original path" do
        target = IOStreams.path(dir).option(:parquet, compression: "zstd")

        assert_nil target.join("people.parquet").setting(:parquet)
        assert_nil target.directory.setting(:parquet)
      end

      it "is set with #stream as with #option, without stopping the streams taken from the file name" do
        target = path("people.parquet.gz").schema(schema).stream(:parquet, compression: "zstd")
        write(target)

        assert_equal({compression: "zstd"}, target.setting(:parquet))
        assert_equal expected, read(path("people.parquet.gz"))
        assert(::Zlib::GzipReader.open(File.join(dir, "people.parquet.gz"), &:read).start_with?("PAR1"))
      end

      it "is shown by #inspect" do
        assert_includes path.option(:parquet, compression: "zstd").inspect, "@row_options=#{{parquet: {compression: 'zstd'}}.inspect}"
      end

      it "is shown by #inspect once an extension is registered with the same name" do
        target = path.option(:parquet, compression: "zstd")
        IOStreams.register_extension(:parquet, IOStreams::Reader, IOStreams::Writer)

        assert_includes target.inspect, "@row_options=#{{parquet: {compression: 'zstd'}}.inspect}"
      ensure
        IOStreams.deregister_extension(:parquet)
      end

      it "goes to an extension registered with the same name, rather than to Parquet" do
        reader = Class.new(IOStreams::Reader) { def self.option_names = %i[level] }
        writer = Class.new(IOStreams::Writer) { def self.option_names = %i[level] }
        IOStreams.register_extension(:parquet, reader, writer)

        assert_equal({level: 3}, path.option(:parquet, level: 3).setting(:parquet))
        assert_includes path.option(:parquet, level: 3).inspect, "@options=#{{parquet: {level: 3}}.inspect}"
      ensure
        IOStreams.deregister_extension(:parquet)
      end
    end

    it "forms the keys of the records read as keyType says, and writes the names of the fields" do
      write(path.schema(schema.merge(keyType: "symbol")), records.map { |record| record.transform_keys(&:to_sym) })

      assert_equal(expected.map { |record| record.transform_keys(&:to_sym) }, read(path.schema(schema.merge(keyType: "symbol"))))
      assert_equal expected, read
    end

    it "writes no column for a field that is skipped, and reads its column as nothing" do
      skipping = {fields: [{name: "id", type: "integer"}, {name: "unused", skip: true}, {name: "name", type: "string"}]}
      write(path.schema(skipping), [{"id" => 1, "unused" => "x", "name" => "Jack"}])

      assert_equal [{"id" => 1, "name" => "Jack"}], read(path.schema(fieldsMatch: "exact", fields: [{name: "id", type: "integer"}, {name: "name", type: "string"}]))
      assert_equal [{"id" => 1, "name" => "Jack"}], read(path.schema(fieldsMatch: "superset", fields: skipping[:fields]))
    end

    describe "a schema that skips the columns that it does not list" do
      # Returns [Array] the columns that each read within the block asks the gem for.
      def requested_columns(&)
        requested = []
        each_row  = ::Parquet.method(:each_row)
        ::Parquet.stub(:each_row, lambda { |file, **options, &block|
          requested << options[:columns]
          each_row.call(file, **options, &block)
        }, &)
        requested
      end

      # Returns [Array] the columns that each read asks the gem for, and the records read.
      def read_columns(source)
        list = nil
        [requested_columns { list = read(source) }, list]
      end

      it "reads every column into its slices, which carry the schema of the whole file" do
        write
        contract = Class.new(IOStreams::Contract) do
          fields_match "subset"
          field :id, :integer
          field :born, :date
        end
        slices    = []
        requested = requested_columns do
          path.as(contract).each(:slice, size: 10) { |slice| slices << IOStreams.slice(JSON.parse(JSON.generate(slice.to_h))) }
        end

        assert_equal [nil], requested
        assert_equal path.infer_schema.to_h.except(:$schema), slices.first.schema.to_h
        assert_equal(expected, slices.flat_map { |slice| read(IOStreams.stream(slice)) })
        assert_equal([{"id" => 1, "born" => Date.new(2000, 2, 29)}, {"id" => 2, "born" => nil}],
                     slices.flat_map { |slice| read(IOStreams.stream(slice).as(contract)) })
      end

      it "reads a row whose columns read are all null as a record, as its slices and a file of CSV do" do
        write
        born = Class.new(IOStreams::Contract) do
          fields_match "subset"
          field :born, :date
        end
        required = Class.new(IOStreams::Contract) do
          fields_match "subset"
          field :born, :date, required: true
        end
        slices = []
        path.as(born).each(:slice, size: 10) { |slice| slices << slice }
        csv = path("people.csv")
        csv.copy_from(path, mode: :hash)

        assert_equal [{"born" => Date.new(2000, 2, 29)}, {"born" => nil}], read(path.as(born))
        assert_equal(read(path.as(born)), slices.flat_map { |slice| read(IOStreams.stream(slice).as(born)) })
        assert_equal read(csv.as(born)), read(path.as(born))
        [path, csv, IOStreams.stream(slices.first)].each do |source|
          error = assert_raises(IOStreams::Errors::InvalidValue) { read(source.as(required)) }
          assert_match(/Field "born" is required, but has no value, in record 2/, error.message)
        end
      end

      it "reads only the columns of its fields" do
        write
        subset = {fieldsMatch: "subset", fields: [{name: "Name", type: "string"}, {name: "ID", type: "integer"}]}

        requested, list = read_columns(path.schema(subset))

        assert_equal [%w[id name]], requested
        assert_equal [{"Name" => "Jack", "ID" => 1}, {"Name" => nil, "ID" => 2}], list
      end

      it "reads only the columns of its fields with partial" do
        write
        partial = {fieldsMatch: "partial", fields: [{name: "born", type: "date"}, {name: "missing", type: "string"}]}

        requested, list = read_columns(path.schema(partial))

        assert_equal [%w[born]], requested
        # The record of the second row holds no value in the only column read, and is still a record, as its row is.
        assert_equal [{"born" => Date.new(2000, 2, 29)}, {"born" => nil}], list
      end

      it "reads every column when the schema keeps the others, after its fields" do
        write
        keep = {fieldsMatch: "partial", extraColumns: "keep", fields: [{name: "name", type: "string"}]}

        requested, list = read_columns(path.schema(keep))

        assert_equal [nil], requested
        assert_equal(expected.map { |record| {"name" => record["name"]}.merge(record.except("name")) }, list)
        assert_equal ["name", *(expected.first.keys - ["name"])], list.first.keys
      end

      it "raises for the rows of a schema that keeps the others, since each record can have keys that its header row does not name" do
        write
        keep = {fieldsMatch: "partial", extraColumns: "keep", fields: [{name: "name", type: "string"}]}

        assert_raises(ArgumentError) { path.schema(keep).each(:array) { |_row| nil } }
      end

      it "reads every column when the schema checks the others" do
        write

        requested, list = read_columns(path.schema(schema))

        assert_equal [nil], requested
        assert_equal expected, list
      end

      it "reads every column when no column is a field, so that reading raises" do
        write
        partial = {fieldsMatch: "partial", fields: [{name: "missing", type: "string"}]}

        assert_raises(IOStreams::Errors::InvalidHeader) { read_columns(path.schema(partial)) }
      end

      it "is decided by the reader, which is given the schema as the writer is" do
        write
        subset    = IOStreams::Schema.new(fieldsMatch: "subset", fields: [{name: "Name", type: "string"}])
        requested = []
        each_row  = ::Parquet.method(:each_row)
        rows      = []
        ::Parquet.stub(:each_row, lambda { |file, **options, &block|
          requested << options[:columns]
          each_row.call(file, **options, &block)
        }) do
          IOStreams::Parquet::Reader.file(File.join(dir, "people.parquet"), schema: subset) do |reader|
            refute_respond_to reader, :read_only
            refute_respond_to reader, :labels
            reader.each { |row| rows << row }
          end
        end

        assert_equal [%w[name]], requested
        assert_equal [{"name" => "Jack"}, {"name" => nil}], rows
      end

      it "reads every column when two columns are the same field, so that reading raises" do
        target = path("twice.parquet").schema(fields: [{name: "id", type: "integer"}, {name: "ID", type: "integer"}])
        write(target, [{"id" => 1, "ID" => 2}])
        subset = {fieldsMatch: "subset", fields: [{name: "Id", type: "integer"}]}

        assert_raises(IOStreams::Errors::InvalidHeader) { read_columns(path("twice.parquet").schema(subset)) }
      end
    end

    it "infers the format from the file name" do
      assert_equal :parquet, path.format
      assert_equal :parquet, path("people.parquet.gz.pgp").format
    end
  end
end
