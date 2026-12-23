# frozen_string_literal: true

require "csv"

module IOStreams
  module Xlsx
    class Writer < IOStreams::Writer
      include Writable

      # The characters that Excel does not allow in the name of a worksheet.
      INVALID_SHEET_NAME_CHARACTERS = %r{[\[\]:*?/\\]}

      # A control character, or another character that XML cannot hold, such as U+FFFE, which the name of a worksheet
      # cannot hold.
      CONTROL_CHARACTER = /[[:cntrl:]]|[^\t\n\r\u0020-\uD7FF\uE000-\uFFFD\u{10000}-\u{10FFFF}]/

      # The bytes that can end a CSV record.
      LINE_BREAK      = /[\r\n]/n
      CARRIAGE_RETURN = "\r".ord
      NEWLINE         = "\n".ord

      def self.option_names
        %i[sheet_name auto_format use_shared_strings]
      end

      # Returns [Array<Symbol>] the arguments that a stream supplies, rather than a caller, which are not options: those
      # of the rows that it writes, see .stream, and that of its extension, see `IOStreams::Xlsx.extension_arguments`.
      def self.argument_names
        %i[rows text_columns time_columns number_columns macro_enabled]
      end

      # Raises ArgumentError for a `sheet_name` that Excel rejects, which would make it report the workbook as corrupt,
      # and LoadError when the `zip_kit` gem, which writes the zip file, is not installed, so that they raise before a
      # path opens its output, which would replace an existing file, see `IOStreams::StreamFormat#check_stream`.
      #
      # Excel rejects a name that is empty, longer than 31 characters of UTF-16, see `IOStreams::Xlsx::Text.length`,
      # contains any of `[ ] : * ? / \`, or starts or ends with an apostrophe.
      # rubocop:disable-next Lint/UnusedMethodArgument -- takes the arguments of .stream, which only it uses
      def self.check(sheet_name: "Sheet1", auto_format: false, use_shared_strings: false, rows: false, text_columns: nil,
                     time_columns: nil, number_columns: nil, macro_enabled: false)
        Utils.load_soft_dependency("zip_kit", "Xlsx") unless defined?(ZipKit::Streamer)

        problem = sheet_name_problem(sheet_name)
        raise(ArgumentError, "Invalid sheet_name #{sheet_name.inspect}: #{problem}") if problem
      end

      # Returns [String|nil] why the name of the worksheet cannot be written, or nil when it can, including nil, for
      # which the worksheet is named "Sheet1".
      def self.sheet_name_problem(sheet_name)
        if sheet_name.nil? then nil
        elsif !sheet_name.is_a?(String) then "supply the name of the worksheet as a String"
        elsif (problem = utf8_problem(sheet_name)) then problem
        elsif (sheet_name = Text.utf8(sheet_name)).empty? then "Excel rejects an empty name for a worksheet"
        elsif sheet_name.match?(CONTROL_CHARACTER)
          "Excel rejects the name of a worksheet with a control character, or one that XML cannot hold"
        elsif Text.length(sheet_name) > 31
          "Excel rejects the name of a worksheet that is longer than 31 characters, counted in UTF-16, as Excel counts " \
            "them, so that an emoji counts as two"
        elsif sheet_name.match?(INVALID_SHEET_NAME_CHARACTERS)
          "Excel rejects the name of a worksheet that contains any of [ ] : * ? / \\"
        elsif sheet_name.start_with?("'") || sheet_name.end_with?("'")
          "Excel rejects the name of a worksheet that starts or ends with an apostrophe"
        end
      end

      # Returns [String|nil] why the name of the worksheet cannot be written as UTF-8, as the workbook holds it, or nil
      # when it can, see `IOStreams::Xlsx::Text.utf8`, whose checks of its characters it is then converted for.
      def self.utf8_problem(sheet_name)
        Text.utf8(sheet_name, place: "the name of the worksheet")
        nil
      rescue Errors::InvalidEncoding => e
        e.message
      end
      private_class_method :sheet_name_problem, :utf8_problem

      # Write CSV text as the rows of a workbook with one worksheet, to the supplied output stream.
      #
      # The workbook is streamed with `zip_kit`, see `IOStreams::Xlsx::WorkbookWriter`, so it is written straight to
      # the output stream without a temp file, even when the output cannot seek, such as a pipe to `gpg`.
      #
      # Parameters
      #   output_stream [IO]
      #     Output stream to write to
      #
      #   sheet_name: [String]
      #     Name of the worksheet, which Excel limits, see .check.
      #     Default: "Sheet1"
      #
      #   auto_format: [true|false]
      #     Whether to write values that look like numbers, dates, times or booleans, such as "1.5" or
      #     "2026-10-09", as Excel numbers, dates and booleans. Values such as "01234" may then not read back
      #     exactly as they were written.
      #     Default: false, every cell is written as text, so reading the workbook returns the same CSV.
      #
      #   use_shared_strings: [true|false]
      #     Whether to store each distinct value once in a shared string table, which makes the workbook
      #     smaller when values repeat, but holds every distinct value in memory until the workbook is complete.
      #     Default: false
      #
      #   rows: [true|false]
      #     Whether the block writes rows rather than CSV text, see `IOStreams::Xlsx.rows_format`: each an Array of the
      #     values of its cells, which keep their types, or nil for a blank row, written as a row without cells, see
      #     `IOStreams::Xlsx::RowsWriter`.
      #     Default: false
      #
      #   text_columns: [Array<Integer>]
      #     With `rows: true`, the positions of the columns whose values are text by their field of a schema or contract,
      #     whose text `auto_format` leaves as it is, such as `01234`, since it only converts the values of columns
      #     whose type is not known.
      #     Default: none
      #
      #   time_columns: [Array<Integer>]
      #     With `rows: true`, the positions of the columns whose values are times of day by their field of a schema or
      #     contract, a `time`, whose cells are written as times of day, of Excel's time format `h:mm:ss`, rather than as
      #     dates and times.
      #     Default: none
      #
      #   number_columns: [Hash<Integer, IOStreams::Schema::Field>]
      #     With `rows: true`, the fields of a schema or contract of the columns whose values are numbers, a `number` or
      #     an `integer`, by their positions, whose cells show each number with the `decimals` of its field, such as
      #     `12.50` in the format `0.00`, and hold the text of its field for a number that a cell cannot hold, see
      #     `IOStreams::Xlsx::RowsWriter`.
      #     Default: none
      #
      #   macro_enabled: [true|false]
      #     Whether the workbook is macro-enabled, as a `.xlsm` file is, see `IOStreams::Xlsx.extension_arguments`, which
      #     Excel requires of that extension. It holds no macros.
      #     Default: false
      #
      # The stream supplied to the block responds to the methods of an IO that write, see `IOStreams::Writable`, and
      # expects CSV text in UTF-8. Each CSV record is parsed into a row, so a quoted value can contain a newline. A record
      # whose quoting is not valid raises the csv gem's `CSV::MalformedCSVError`, tagged as an
      # `IOStreams::Errors::RowError` that names the line of the CSV text that the record starts on, see #add_row. It also
      # responds to `#flush` and `#close`, see #flush and #close.
      #
      # A workbook is written even when nothing is, with an empty worksheet.
      #
      # The output stream is not closed, since it belongs to the caller, also when the block closes the stream.
      #
      # The workbook is ended when the block returns, including when it leaves early, such as with `break`, so that
      # what was written is a complete workbook. It is not ended when the block raises, or its thread is killed, so
      # that the output is not a workbook that can be read, unless the block closed the stream first, which ends it at
      # once, see #close.
      def self.stream(output_stream, sheet_name: "Sheet1", auto_format: false, use_shared_strings: false, rows: false,
                      text_columns: nil, time_columns: nil, number_columns: nil, macro_enabled: false)
        check(sheet_name: sheet_name, auto_format: auto_format, use_shared_strings: use_shared_strings,
              time_columns: time_columns)

        workbook = WorkbookWriter.new(output_stream, sheet_name:         sheet_name || "Sheet1",
                                                     use_shared_strings: use_shared_strings, macro_enabled: macro_enabled)
        # Rows hold their types, so only the values of the columns whose type is not known are formatted, while each
        # value of the CSV text is text, which `auto_format` formats, see RowsWriter.
        rows_writer = RowsWriter.new(workbook.worksheet, auto_format: auto_format, text_columns: text_columns,
                                                         time_columns: time_columns, number_columns: number_columns)
        writer      = rows ? rows_writer : new(rows_writer, workbook)
        finish      = lambda do
          rows ? writer.finish : writer.__send__(:complete)
          # Ends the zip file without closing the output stream.
          workbook.close
        rescue Exception # rubocop:disable Lint/RescueException -- releases the part whatever ends the finish
          workbook.abort
          raise
        end
        Utils.finish_or_abort(finish: finish, abort: -> { workbook.abort }) { yield(writer) }
      end

      # Parameters
      #   rows_writer: [IOStreams::Xlsx::RowsWriter]
      #     Receives each row that is written.
      #
      #   workbook: [IOStreams::Xlsx::WorkbookWriter]
      #     The workbook of the rows, which is flushed and closed, see #flush and #close.
      def initialize(rows_writer, workbook)
        super(rows_writer)
        @workbook = workbook
        @closed   = false
        @buffer   = String.new(encoding: Encoding::BINARY)
        @scanned  = 0
        @quotes   = 0
        # The line of the CSV text that the next record starts on, and the line breaks within the quoted values of the
        # record being read, so that a record that cannot be parsed names its line, see #add_row.
        @line_number = 1
        @breaks      = 0
      end

      # Writes the last record, when it does not end with a line break.
      # Raises [CSV::MalformedCSVError] tagged as an `IOStreams::Errors::RowError` when it ends within a quoted value,
      # see #add_row.
      def finish
        unless @buffer.empty?
          # A carriage return that ends the data, outside a quoted value, which an even number of quotes leaves closed,
          # ends the last record, see #write_data.
          ends = @buffer.end_with?("\r") && @buffer.count('"').even?
          add_row(ends ? @buffer.byteslice(0, @buffer.bytesize - 1) : @buffer)
        end
        @buffer = String.new(encoding: Encoding::BINARY)
      end

      # Like `IO#flush`: hands the rows of the CSV records written so far on to the workbook, and the workbook what it can
      # write of them, see `IOStreams::Xlsx::WorkbookWriter#flush`, and flushes the output stream, when it has `#flush`.
      # A record that is not complete stays until the rest of it is written, since a row is written whole, and a
      # workbook can only be read once it is complete, so a flush does not make what was written so far readable, but
      # hands it on, such as to a slow upload. Can be called at any time, including before anything is written.
      # Returns self, as `IO#flush` returns the IO.
      #
      # Raises IOError once the stream is closed, as `IO#flush` does.
      def flush
        check_open
        @workbook.flush
        self
      end

      # Like `IO#close`: writes the last record, ends the workbook at once, so that the output holds a complete workbook
      # of what was written, even when the block then raises, and flushes the output stream, when it has `#flush`, as
      # `IO#close` flushes what it holds, after which nothing more can be written, see #write. Returns nil, as `IO#close`
      # does, and does nothing once the stream is closed. The writer ends the workbook itself once the block returns, so
      # the block need not close the stream.
      #
      # The stream is closed even when this raises, as an IO is closed when its `#close` raises: for a last record that
      # ends within a quoted value, see #finish, or when ending the workbook fails, such as when the output stream fails,
      # see `IOStreams::Xlsx::WorkbookWriter#close`. The writer then raises once the block returns, even when the block
      # rescued it, so that the output is not kept as a complete workbook.
      #
      # Leaves the output stream open, since it belongs to the caller.
      def close
        return if closed?

        @closed = true
        finish
        @workbook.close
        @workbook.flush
        nil
      end

      # Returns [true|false] whether the stream is closed, see #close, or the block of the writer has returned.
      def closed?
        @closed
      end

      # Like `IO#write`, see `IOStreams::Writable#write`. Raises IOError once the stream is closed, even for no objects,
      # as `IO#write` does.
      def write(*objects)
        check_open
        super
      end

      private

      # Writes the last record once the block returns, unless #close wrote it, and closes the stream, so that a write
      # once the block has returned raises, as it does once the block closed it, rather than adding a row to a workbook
      # that has ended. Raises as #finish does, also when #close raised for the last record, which it still holds.
      def complete
        @closed = true
        finish
      end

      # Raises IOError once the stream is closed, as an IO does.
      def check_open
        raise(IOError, "closed stream") if closed?
      end

      # Write CSV text, which can end part way through a record, since the rest of the record is written next.
      # Returns [Integer] the number of bytes written.
      #
      # A record ends with a line break, "\r\n", "\n" or "\r", outside a quoted value, whichever line ending the CSV
      # was written with, such as with `writer(:line, delimiter: "\r")`.
      #
      # The text of a spreadsheet is UTF-8, so text in another encoding is converted to UTF-8, such as a Windows-1252
      # String written with `#puts`, which writes each object in its own encoding, see `IOStreams::Encode.utf8`, while
      # binary data, such as the bytes of a file being copied, is UTF-8 already, which the CSV parser checks, see
      # #add_row.
      #
      # Raises [IOStreams::Errors::InvalidEncoding] for text in another encoding that UTF-8 cannot hold, such as a
      # Windows-1252 byte that is no character, at its byte offset within the String written, so each String written in
      # another encoding must hold whole characters, as a String does. Text in UTF-8 or binary that is not valid UTF-8
      # raises the error of the CSV parser instead, tagged as a `RowError` on its line, see #add_row.
      def write_data(data)
        unless [Encoding::BINARY, Encoding::UTF_8].include?(data.encoding)
          data = IOStreams::Encode.utf8(data, place: "a String of CSV text written to a spreadsheet")
        end
        @buffer << data.b

        record_start = 0
        while (line_break = @buffer.index(LINE_BREAK, @scanned))
          @quotes += @buffer.byteslice(@scanned, line_break - @scanned).count('"')
          @scanned = line_break
          # A line break within a quoted value, which an odd number of quotes so far leaves open, does not end the record.
          if @quotes.odd?
            @breaks  += 1 unless crlf_end?(line_break)
            @scanned += 1
            next
          end

          record_end = line_break + 1
          if @buffer.getbyte(line_break) == CARRIAGE_RETURN
            # Until the next byte is written, a carriage return could be the start of "\r\n".
            break if record_end == @buffer.bytesize

            record_end += 1 if @buffer.getbyte(record_end) == NEWLINE
          end
          add_row(@buffer.byteslice(record_start, line_break - record_start))
          record_start = @scanned = record_end
          @quotes      = 0
        end
        if record_start.positive?
          @buffer   = @buffer.byteslice(record_start, @buffer.bytesize - record_start)
          @scanned -= record_start
        end
        data.bytesize
      end

      # Writes the row of the CSV record, without its line break, so that a line break within a quoted value is read
      # as part of the value, whichever line ending the record has.
      #
      # Raises [CSV::MalformedCSVError] for a record whose quoting is not valid, tagged as an
      # `IOStreams::Errors::RowError` as the CSV parser tags it, see `IOStreams::Tabular::Parser::Csv.row_error`, at the
      # line of the CSV text that the record starts on, such as "Illegal quoting, on line 2", so that a caller rescues
      # the error of IOStreams rather than that of the gem. The CSV text has no record numbers, since only the writer of
      # the text knows whether it starts with a header row.
      def add_row(record)
        begin
          row = CSV.parse_line(record.force_encoding(Encoding::UTF_8))
        rescue CSV::MalformedCSVError => e
          raise IOStreams::Tabular::Parser::Csv.row_error(e).at(line_number: @line_number)
        end
        output_stream << (row || [])
        @line_number += 1 + @breaks
        @breaks       = 0
      end

      # Returns [true|false] whether the line break at the supplied index of the buffer is the newline of a "\r\n",
      # whose carriage return was counted as the line break, see #write_data.
      def crlf_end?(index)
        index.positive? && @buffer.getbyte(index) == NEWLINE && @buffer.getbyte(index - 1) == CARRIAGE_RETURN
      end
    end
  end
end
