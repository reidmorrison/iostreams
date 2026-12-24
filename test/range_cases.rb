# frozen_string_literal: true

# The ranges that every scheme reads alike, included in the tests of each scheme, which supply:
#   range_path(data)    a path whose stored bytes are the data, such as a file that it writes.
#   missing_range_path  a path of a file that does not exist.
module RangeCases
  def self.included(spec)
    spec.class_eval do
      let(:range_data) { "0123456789abcdefghij" }
      let(:range_file) { range_path(range_data) }
    end
    define_range_cases(spec)
    define_empty_cases(spec)
    define_byte_cases(spec)
  end

  # The cases of where a range starts and ends, within the file and beyond it.
  def self.define_range_cases(spec)
    spec.class_eval do
      it "reads a range at the start" do
        assert_equal "0123", range_file.read(range: 0..3)
      end

      it "reads a range in the middle, inclusive or exclusive" do
        assert_equal "5678", range_file.read(range: 5..8)
        assert_equal "5678", range_file.read(range: 5...9)
      end

      it "reads a range at the end" do
        assert_equal "ghij", range_file.read(range: 16..19)
      end

      it "reads the bytes within the file of a range that runs past its end" do
        assert_equal "fghij", range_file.read(range: 15..100)
      end

      it "reads every byte from the start of an endless range" do
        assert_equal "cdefghij", range_file.read(range: 12..)
        assert_equal range_data, range_file.read(range: 0..)
      end
    end
  end

  # The cases of a range that reads no bytes.
  def self.define_empty_cases(spec)
    spec.class_eval do
      it "reads no bytes of a range that starts at or after the end" do
        assert_equal "", range_file.read(range: 20..)
        assert_equal "", range_file.read(range: 25..30)
      end

      it "reads no bytes of a range of no bytes" do
        assert_equal "", range_file.read(range: 3...3)
        assert_equal "", range_file.read(range: 3..2)
      end

      it "reads no bytes of an empty file" do
        empty = range_path("")

        assert_equal "", empty.read(range: 0..9)
        assert_equal "", empty.read(range: 0..)
      end
    end
  end

  # The cases of the bytes that a range reads, and of the stream that #reader yields.
  def self.define_byte_cases(spec)
    spec.class_eval do
      it "returns binary bytes" do
        data = "café".encode("UTF-8")

        assert_equal "caf\xC3".b, range_path(data).read(range: 0..3)
        assert_equal Encoding::BINARY, range_file.read(range: 0..3).encoding
      end

      it "raises NotFound for a file that does not exist, also for a range of no bytes" do
        assert_raises(IOStreams::Errors::NotFound) { missing_range_path.read(range: 0..3) }
        assert_raises(IOStreams::Errors::NotFound) { missing_range_path.read(range: 3...3) }
      end

      it "streams a range in blocks with #reader, as an IO" do
        result = range_file.reader(range: 4..) do |io|
          [io.read(3), io.gets("e"), io.read, io.eof?, io.read(1)]
        end

        assert_equal ["456", "789abcde", "fghij", true, nil], result
      end

      it "raises ArgumentError for a range through a stream, before the file is opened" do
        error = assert_raises(ArgumentError) { missing_range_path.stream(:gz).read(range: 0..3) }

        assert_includes error.message, "through its :gz stream"
      end
    end
  end
end
