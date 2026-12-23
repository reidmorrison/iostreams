# frozen_string_literal: true

require_relative "test_helper"
require_relative "range_cases"

# Reading a range of the bytes of a path or stream with `read(range:)` and `reader(range:)`, see `IOStreams::Stream#read`.
class RangeTest < Minitest::Test
  describe "a local file" do
    let(:dir) { Dir.mktmpdir("iostreams_range") }

    after do
      FileUtils.rm_rf(dir)
    end

    def range_path(data, name = "data.bin")
      path = IOStreams.path(dir, name)
      File.binwrite(path.to_s, data)
      path
    end

    let(:missing_range_path) { IOStreams.path(dir, "missing.bin") }

    include RangeCases

    it "reads a range of a file larger than a block" do
      data = Random.new(42).bytes(200_000)

      assert_equal data.byteslice(70_000, 100_000), range_path(data).read(range: 70_000...170_000)
      assert_equal data.byteslice(150_000..), range_path(data).read(range: 150_000..)
    end

    it "reads a range of the bytes of a file without streams, such as CSV or Parquet, as they are stored" do
      assert_equal "a,b", range_path("a,b\n1,2\n", "data.csv").read(range: 0..2)
      assert_equal "PAR1", range_path("PAR1data", "data.parquet").read(range: 0...4)
    end

    describe "invalid ranges" do
      {
        "a range without a start"            => [..3, "range: must start at a byte offset"],
        "a negative start"                   => [-1..3, "range: cannot hold a negative offset"],
        "a negative end"                     => [0..-1, "range: cannot hold a negative offset"],
        "a range that ends before it starts" => [5..3, "range: ends before it starts: 5..3"],
        "an offset that is not an Integer"   => [0.5..3, "The offsets of range: must be Integers"],
        "an end that is not an Integer"      => [0..Float::INFINITY, "The offsets of range: must be Integers"],
        "a Range of Strings"                 => ["a".."c", "The offsets of range: must be Integers"],
        "an Integer"                         => [3, "range: must be a Range of byte offsets"],
        "an Array"                           => [[0, 3], "range: must be a Range of byte offsets"]
      }.each_pair do |name, (range, message)|
        it "raises ArgumentError for #{name}, before the file is opened" do
          error = assert_raises(ArgumentError) { missing_range_path.read(range: range) }
          assert_includes error.message, message

          error = assert_raises(ArgumentError) { missing_range_path.reader(range: range, &:read) }
          assert_includes error.message, message
        end
      end

      it "raises ArgumentError for a length or buffer with a range" do
        error = assert_raises(ArgumentError) { missing_range_path.read(4, range: 0..3) }
        assert_equal "A length or buffer cannot be supplied with range:, which says which bytes to read", error.message

        assert_raises(ArgumentError) { missing_range_path.read(nil, +"", range: 0..3) }
      end

      %i[line array hash slice].each do |mode|
        it "raises ArgumentError for a range in the #{mode.inspect} mode" do
          error = assert_raises(ArgumentError) { missing_range_path.reader(mode, range: 0..3) { |io| io } }
          assert_includes error.message, "range: reads a range of bytes, in the :stream mode, not #{mode.inspect}"
        end
      end

      it "raises ArgumentError for a range of #each" do
        error = assert_raises(ArgumentError) { missing_range_path.each(:line, range: 0..3) { |line| line } }
        assert_includes error.message, "in the :stream mode, not :line"
      end

      it "raises ArgumentError for a range with an encoding, which a range of bytes can split" do
        error = assert_raises(ArgumentError) { missing_range_path.encoding("UTF-8").read(range: 0..3) }
        assert_includes error.message, "A range of bytes cannot be read with #encoding"

        assert_raises(ArgumentError) { missing_range_path.encoding("UTF-8", replace: "?").read(range: 0..3) }
      end

      it "reads the whole file with range: nil" do
        assert_equal "abc", range_path("abc").read(range: nil)
      end

      it "raises ArgumentError for any other option of the :stream mode" do
        assert_raises(ArgumentError) { missing_range_path.reader(range: 0..3, length: 4) { |io| io } }
      end
    end

    describe "through streams" do
      %w[gz gzip bz2 zst zip pgp enc xlsx].each do |extension|
        it "raises ArgumentError for a range of a .#{extension} file, naming its stream, before it is opened" do
          path  = IOStreams.path(dir, "missing.csv.#{extension}")
          error = assert_raises(ArgumentError) { path.read(range: 0..3) }

          assert_equal "A range of the data of #{path} cannot be read through its :#{extension} stream, which " \
                       "cannot read a range of its data without reading every byte before it. Use #raw to read a " \
                       "range of the bytes as they are stored, such as path.raw.read(range: 0..1023)", error.message
        end
      end

      it "reads a range of the plaintext of an .encrypted file, from only the frames that cover it" do
        data = Random.new(42).bytes(10_000)
        path = IOStreams.path(dir, "data.bin.encrypted").option(:encrypted, frame_length: 1_000)
        path.write(data)

        assert_equal data.byteslice(2_500, 1_000), path.read(range: 2_500...3_500)
        assert_equal data.byteslice(9_990..), path.read(range: 9_990..)
        assert_equal "", path.read(range: 10_000..)
        assert_equal data.byteslice(9_000..), path.reader(range: 9_000..1_000_000) { |io| io.read(400) + io.read }
      end

      it "raises NotFound for an .encrypted file that does not exist" do
        assert_raises(IOStreams::Errors::NotFound) { IOStreams.path(dir, "missing.csv.encrypted").read(range: 0..3) }
      end

      it "raises ArgumentError for a range of an .encrypted file through a stream that does not read ranges" do
        error = assert_raises(ArgumentError) { IOStreams.path(dir, "missing.csv.gz.encrypted").read(range: 0..3) }

        assert_includes error.message, "through its :gz stream"
      end

      it "raises ArgumentError for a stream set with #stream" do
        error = assert_raises(ArgumentError) { missing_range_path.stream(:bz2).read(range: 0..3) }
        assert_includes error.message, "through its :bz2 stream"
      end

      it "raises ArgumentError for the stream of a format that the application registered" do
        IOStreams.register_extension(:rangexz, IOStreams::Gzip::Reader, IOStreams::Gzip::Writer)
        error = assert_raises(ArgumentError) { IOStreams.path(dir, "missing.csv.rangexz").read(range: 0..3) }

        assert_includes error.message, "through its :rangexz stream"
      ensure
        IOStreams.deregister_extension(:rangexz)
      end

      it "reads a range of the stored bytes with #raw" do
        path = IOStreams.path(dir, "data.csv.gz")
        path.write("name\njack\n")
        stored = File.binread(path.to_s)

        assert_equal stored.byteslice(0, 4), IOStreams.path(path.to_s).raw.read(range: 0..3)
        assert_equal stored.byteslice(10..), IOStreams.path(path.to_s).raw.read(range: 10..)
      end
    end
  end

  describe "IOStreams.stream" do
    it "counts a range from where an IO that can seek is, and leaves it after the last byte read" do
      io = StringIO.new("0123456789")
      io.read(2)

      assert_equal "345", IOStreams.stream(io).read(range: 1..3)
      assert_equal 6, io.pos
      refute_predicate io, :closed?
    end

    it "reads a range of a File" do
      Tempfile.create("iostreams_range") do |file|
        file.write("0123456789")
        file.rewind

        assert_equal "789", IOStreams.stream(file).read(range: 7..)
        assert_equal "", IOStreams.stream(file).read(range: 0..3)
        refute_predicate file, :closed?
      end
    end

    it "reads and discards up to a range of an IO that cannot seek, such as a pipe" do
      reader, writer = IO.pipe
      writer.write("0123456789")
      writer.close

      assert_equal "345", IOStreams.stream(reader).read(range: 3..5)
      assert_equal "6", reader.read(1)
      refute_predicate reader, :closed?
    ensure
      reader&.close
    end

    it "reads a range of an IO with only #read" do
      data   = +"0123456789"
      source = Object.new
      source.define_singleton_method(:read) do |length = nil, _buffer = nil|
        chunk = length ? data.slice!(0, [length, 3].min) : data.slice!(0..)
        chunk.empty? && length ? nil : chunk
      end

      assert_equal "45678", IOStreams.stream(source).read(range: 4...9)
    end

    it "raises ArgumentError for a range through a stream" do
      error = assert_raises(ArgumentError) { IOStreams.stream(StringIO.new("abc")).stream(:gz).read(range: 0..1) }
      assert_includes error.message, "A range of the data of the stream cannot be read through its :gz stream"
    end

    it "raises ArgumentError for a range of the rows of a slice, which holds no bytes" do
      slice = IOStreams::Slice.new(["1"], header: %w[a], format: :csv)

      assert_raises(ArgumentError) { IOStreams.stream(slice).read(range: 0..1) }
    end
  end

  describe IOStreams::IORanges do
    it "reads several ranges of an IO that can seek, in any order, and knows its size" do
      ranges = IOStreams::IORanges.new(StringIO.new("0123456789"))

      assert_equal 10, ranges.size
      assert_equal "678", ranges.read(IOStreams::ByteRange.new(6, 9))
      assert_equal "01", ranges.read(IOStreams::ByteRange.new(0, 2))
      assert_equal "89", ranges.read(IOStreams::ByteRange.new(8))
    end

    it "reads the ranges of an IO that cannot seek in turn, and does not know its size" do
      reader, writer = IO.pipe
      writer.write("0123456789")
      writer.close
      ranges = IOStreams::IORanges.new(reader)

      assert_nil ranges.size
      assert_equal "12", ranges.read(IOStreams::ByteRange.new(1, 3))
      assert_equal "56", ranges.read(IOStreams::ByteRange.new(5, 7))
      error = assert_raises(ArgumentError) { ranges.read(IOStreams::ByteRange.new(6, 8)) }
      assert_includes error.message, "Cannot read bytes 6...8 of an IO that cannot seek"
    ensure
      reader&.close
    end

    it "reads none of an IO that cannot seek for a range of no bytes" do
      reader, writer = IO.pipe
      writer.write("0123456789")
      writer.close
      ranges = IOStreams::IORanges.new(reader)

      assert_equal "", ranges.read(IOStreams::ByteRange.new(8, 8))
      assert_equal "23", ranges.read(IOStreams::ByteRange.new(2, 4))
    ensure
      reader&.close
    end
  end

  describe IOStreams::ByteRange do
    it "is the bytes of an inclusive, exclusive or endless Range" do
      assert_equal IOStreams::ByteRange.new(2, 5), IOStreams::ByteRange.from(2..4)
      assert_equal IOStreams::ByteRange.new(2, 5), IOStreams::ByteRange.from(2...5)
      assert_equal IOStreams::ByteRange.new(2), IOStreams::ByteRange.from(2..)
      assert_equal IOStreams::ByteRange.new(2), IOStreams::ByteRange.from(2...)
    end

    it "knows its length, last byte, and whether it is empty or endless" do
      range = IOStreams::ByteRange.new(2, 5)

      assert_equal [2, 5, 4, 3], [range.first, range.stop, range.last, range.length]
      refute_predicate range, :empty?
      refute_predicate range, :endless?
      assert_predicate IOStreams::ByteRange.from(5..4), :empty?
      assert_predicate IOStreams::ByteRange.new(2), :endless?
      assert_nil IOStreams::ByteRange.new(2).length
    end

    it "returns the part of it within a size" do
      assert_equal IOStreams::ByteRange.new(2, 5), IOStreams::ByteRange.new(2, 5).within(10)
      assert_equal IOStreams::ByteRange.new(8, 10), IOStreams::ByteRange.new(8, 15).within(10)
      assert_equal IOStreams::ByteRange.new(8, 10), IOStreams::ByteRange.new(8).within(10)
      assert_equal IOStreams::ByteRange.new(10, 10), IOStreams::ByteRange.new(12).within(10)
      assert_equal IOStreams::ByteRange.new(8), IOStreams::ByteRange.new(8).within(nil)
    end

    it "is frozen, so that it can be shared" do
      assert_predicate IOStreams::ByteRange.new(2, 5), :frozen?
    end

    it "raises ArgumentError for offsets that are not Integers of 0 or more, in order" do
      assert_raises(ArgumentError) { IOStreams::ByteRange.new(-1) }
      assert_raises(ArgumentError) { IOStreams::ByteRange.new(1.0) }
      assert_raises(ArgumentError) { IOStreams::ByteRange.new(5, 4) }
      assert_raises(ArgumentError) { IOStreams::ByteRange.new(5, 5.5) }
    end
  end

  # Holds each file in memory, and reads the whole of it, as a path class that an application registers may.
  class MemoryPath < IOStreams::Path
    FILES = {"memory://data.bin" => "0123456789"}.freeze

    def stored_arguments = {}

    private

    def stream_reader(&)
      data = FILES.fetch(path) { raise(IOStreams::Errors::NotFound.tag(Errno::ENOENT.new(path), path)) }
      builder.reader(StringIO.new(data), &)
    end
  end

  # A format whose data follows a header of 4 bytes, "HDR4", which reads a range of its data from the bytes after the
  # header, so that the ranges that a format asks of the source of the bytes below it are checked.
  module HeaderFormat
    extend IOStreams::StreamFormat

    HEADER = "HDR4"

    def self.compressed? = false
    def self.encrypted? = false
    def self.reads_ranges? = true
    def self.reader_class = Reader
    def self.writer_class = nil

    class Reader < IOStreams::Reader
      def self.option_names = %i[check]

      def self.stream(input_stream, check: true)
        header = input_stream.read(HEADER.bytesize)
        raise(IOStreams::Errors::Corrupt, "No header") if check && header != HEADER

        yield(input_stream)
      end

      def self.open_ranges(source, check: true)
        header = source.read(IOStreams::ByteRange.new(0, HEADER.bytesize))
        raise(ArgumentError, "No header: #{header.inspect}") if check && header != HEADER

        yield(Data.new(source))
      end
    end

    # The data after the header, read by ranges.
    class Data
      include IOStreams::RangeSource

      attr_reader :requested

      def initialize(source)
        @source    = source
        @requested = []
      end

      def size
        @source.size && [@source.size - HEADER.bytesize, 0].max
      end

      def reader(range, &)
        stored = IOStreams::ByteRange.new(range.first + HEADER.bytesize, range.stop && (range.stop + HEADER.bytesize))
        @source.reader(stored, &)
      end
    end
  end

  describe "a format that reads ranges of its data" do
    let(:dir) { Dir.mktmpdir("iostreams_range") }

    before do
      IOStreams.register_extension(:hdr4, HeaderFormat)
      IOStreams.register_extension(:hdr4b, HeaderFormat)
    end

    after do
      IOStreams.deregister_extension(:hdr4)
      IOStreams.deregister_extension(:hdr4b)
      FileUtils.rm_rf(dir)
    end

    let(:path) do
      path = IOStreams.path(dir, "data.txt.hdr4")
      File.binwrite(path.to_s, "HDR40123456789")
      path
    end

    it "reads a range of its data from ranges of the bytes below it" do
      assert_equal "0123456789", path.read
      assert_equal "234", path.read(range: 2..4)
      assert_equal "89", path.read(range: 8..)
      assert_equal "", path.read(range: 10..)
    end

    it "is given its options, and raises for one that it does not take" do
      File.binwrite(path.to_s, "XXXX0123456789")

      assert_raises(ArgumentError) { path.read(range: 2..4) }
      assert_equal "234", IOStreams.path(path.to_s).option(:hdr4, check: false).read(range: 2..4)
      assert_raises(ArgumentError) { IOStreams.path(path.to_s).option(:hdr4, bogus: 1) }
    end

    it "reads ranges through each such format in turn" do
      nested = IOStreams.path(dir, "data.txt.hdr4.hdr4b")
      File.binwrite(nested.to_s, "HDR4HDR40123456789")

      assert_equal "234", nested.read(range: 2..4)
    end

    it "raises ArgumentError for a stream below it that does not read ranges" do
      error = assert_raises(ArgumentError) { IOStreams.path(dir, "data.txt.hdr4.gz").read(range: 2..4) }
      assert_includes error.message, "through its :gz stream"
    end

    it "is not required of a format that answers its other methods itself" do
      methods = IOStreams::StreamFormat.public_instance_methods(false) - IOStreams::StreamFormat::INTERNAL_METHODS
      format  = Module.new
      (methods + %i[reader_class writer_class compressed? encrypted?]).each do |name|
        format.define_singleton_method(name) { |*args, **kwargs, &block| IOStreams::Gzip.public_send(name, *args, **kwargs, &block) }
      end
      IOStreams.register_extension(:gzlike, format)

      error = assert_raises(ArgumentError) { IOStreams.path(dir, "missing.csv.gzlike").read(range: 0..3) }
      assert_includes error.message, "through its :gzlike stream"
    ensure
      IOStreams.deregister_extension(:gzlike)
    end
  end

  describe "a path class registered with IOStreams.register_scheme" do
    before { IOStreams.register_scheme(:memory, MemoryPath) }
    after { TestRegistry.remove_scheme(:memory) }

    it "reads a range of the stored bytes, from the whole file" do
      assert_equal "345", IOStreams.path("memory://data.bin").read(range: 3..5)
      assert_equal "89", IOStreams.path("memory://data.bin").read(range: 8..)
      assert_raises(IOStreams::Errors::NotFound) { IOStreams.path("memory://missing.bin").read(range: 0..1) }
    end
  end
end
