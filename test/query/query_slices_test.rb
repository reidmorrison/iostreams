# frozen_string_literal: true

require_relative "query_helper"

# The slices of the rows of an Active Record query, see `IOStreams::Query::Stream`, stored and read elsewhere, as
# Rocket Job's workers read the slices that a job uploads, on each database of QueryDatabase.
class QuerySlicesTest < Minitest::Test
  QueryDatabase.each do |database|
    describe "the slices of #{IOStreams::Query::Stream.name} on #{database.name}" do
      let(:db) { database }
      let(:relation) { db.order.order(:id).select(:shipped_on, :weight) }
      # The schema of the columns, which each slice carries without the `$schema` that `#infer_schema` adds to a draft.
      let(:schema) { IOStreams::Schema.new(IOStreams.stream(relation).infer_schema.to_h.except(:$schema)) }
      # The second order has neither a date shipped nor a weight, so every value of its row is null.
      let(:expected) do
        [{"shipped_on" => Date.new(2026, 10, 1), "weight" => 1.5}, {"shipped_on" => nil, "weight" => nil},
         {"shipped_on" => Date.new(1969, 12, 31), "weight" => nil}]
      end

      before { db.load }

      # Returns [Array<Hash>] the slices of the query, each stored as JSON and turned back from its Hash.
      def stored_slices(size: 2)
        list = []
        IOStreams.stream(relation).each(:slice, size: size) { |slice| list << JSON.generate(slice.to_h) }
        list.map { |json| IOStreams.slice(JSON.parse(json)) }
      end

      def each(stream, mode = :hash, **)
        list = []
        stream.each(mode, **) { |row| list << row }
        list
      end

      it "holds that each row is a record, so that a row whose every value is null is read as one where it is stored" do
        slices = stored_slices

        assert_equal [false, false], slices.map(&:blank_rows?)
        assert_equal [1, 3], slices.map(&:record_number)
        assert_equal [nil, nil], slices.map(&:line_number)
        assert_equal(expected, slices.flat_map { |slice| each(IOStreams.stream(slice).schema(schema)) })
        assert_equal(expected, slices.flat_map { |slice| each(IOStreams.stream(slice).schema(schema), :hash, skip_blanks: true) })
      end

      it "carries the schema of the columns, which Active Record cast the values of its rows to, through JSON" do
        slices = stored_slices

        assert_equal [schema, schema], slices.map(&:schema)
        assert_equal(expected, slices.flat_map { |slice| each(IOStreams.stream(slice)) })
        assert_equal(expected, slices.flat_map { |slice| each(IOStreams.stream(slice).schema(schema)) })
      end

      it "carries the schema of the columns also with a schema that was set, since it describes the values of its rows" do
        own    = {"fields" => [{"name" => "shipped_on", "type" => "string"}, {"name" => "weight", "type" => "string"}]}
        slices = []
        IOStreams.stream(relation).schema(own).each(:slice, size: 5) { |slice| slices << slice }

        assert_equal [schema], slices.map(&:schema)
      end

      it "resumes the slices and records of the query at a record, as a job that resumes them reads them" do
        slices = []
        IOStreams.stream(relation).each(:slice, size: 5, resume_at: 2) { |slice| slices << slice }

        assert_equal([[2, 3]], slices.map { |slice| [slice.record_number, slice.record_number_at(-1)] })
        assert_equal expected.drop(1), each(IOStreams.stream(relation), :hash, resume_at: 2)
      end

      it "numbers the records of the query, and of its stored slices, without lines, as a worker reads them" do
        numbered = lambda do |stream, **options|
          list = []
          stream.each_with_numbers(:hash, **options) { |record, line_number, record_number| list << [record, line_number, record_number] }
          list
        end
        expected_numbers = expected.each_with_index.map { |record, index| [record, nil, index + 1] }

        assert_equal expected_numbers, numbered.call(IOStreams.stream(relation))
        assert_equal expected_numbers.drop(1), numbered.call(IOStreams.stream(relation), resume_at: 2)
        assert_equal(expected_numbers, stored_slices.flat_map { |slice| numbered.call(IOStreams.stream(slice)) })
      end

      it "copies the records to a store of slices as lines of CSV, by the schema of the query" do
        store = Class.new do
          include IOStreams::Slice::Target

          attr_reader :slices

          def slice_size
            2
          end

          def write_slice(slice)
            (@slices ||= []) << slice
          end
        end.new
        IOStreams.stream(store).copy_from(relation, mode: :hash)

        assert_equal [%w[shipped_on weight], %w[shipped_on weight]], store.slices.map(&:header)
        assert_equal [["2026-10-01,1.5", ","], ["1969-12-31,"]], store.slices.map(&:rows)
        # The rows of a query are not lines of a file, so each row holds its record number, and no line.
        assert_equal [1, 3], store.slices.map(&:record_number)
        assert_equal [nil, nil], store.slices.map(&:line_number)
        # A row of nulls is a line of only commas, which each slice holds is a record, as each(:slice) of the query does.
        assert_equal [false, false], store.slices.map(&:blank_rows?)
        assert_equal(expected, store.slices.flat_map { |slice| each(IOStreams.stream(slice).schema(schema)) })
        assert_equal(expected, store.slices.flat_map { |slice| each(IOStreams.stream(slice).schema(schema), :hash, skip_blanks: true) })
      end

      it "writes its slices to a file, by the schema of the query, keeping a row whose every value is null" do
        output = StringIO.new
        IOStreams.stream(output).format(:json).schema(schema).writer(:slice) do |io|
          stored_slices.each { |slice| io << slice }
        end

        assert_equal %({"shipped_on":"2026-10-01","weight":1.5}\n{"shipped_on":null,"weight":null}\n) +
                     %({"shipped_on":"1969-12-31","weight":null}\n), output.string
      end

      it "holds blank_rows: false and the schema of the columns in the Hash of each slice" do
        hashes = []
        IOStreams.stream(relation).each(:slice, size: 5) { |slice| hashes << slice.to_h }

        assert_equal [%w[rows header format blank_rows schema record_number]], hashes.map(&:keys)
        refute hashes.first["blank_rows"]
        assert_equal IOStreams::Utils.string_keys(schema.to_h), hashes.first["schema"]
      end

      it "is written as JSON by ActiveSupport, which applies the options of as_json to it as to a Hash" do
        slices = []
        IOStreams.stream(relation).each(:slice, size: 5) { |slice| slices << slice }
        slice = slices.first

        assert_equal slice.to_h.as_json, slice.as_json
        assert_equal({"rows" => slice.to_h["rows"].as_json}, slice.as_json(only: "rows"))
        assert_equal %w[rows format blank_rows schema record_number], slice.as_json(except: "header").keys
      end

      it "copies a row whose every value is null from the slice that holds it" do
        output = StringIO.new
        IOStreams.stream(output).format(:json).copy_from(IOStreams.stream(stored_slices.first).schema(schema), mode: :hash)

        assert_equal %({"shipped_on":"2026-10-01","weight":1.5}\n{"shipped_on":null,"weight":null}\n), output.string
      end

      it "reads a row whose every value is empty text, or null, as a record too, with empty text as a missing value" do
        relation = db.order.order(:id).select("'' AS note", "NULL AS other")
        list     = []
        IOStreams.stream(relation).each(:slice, size: 5) { |slice| list << IOStreams.slice(JSON.parse(JSON.generate(slice.to_h))) }

        assert_equal [{"note" => nil, "other" => nil}] * 3, each(IOStreams.stream(list.first), :hash, skip_blanks: true)
      end
    end
  end
end
