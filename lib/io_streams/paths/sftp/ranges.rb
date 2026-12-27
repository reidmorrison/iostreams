# frozen_string_literal: true

module IOStreams
  module Paths
    class SFTP < IOStreams::Path
      # The bytes of a file on an SFTP server, read a range at a time, see `IOStreams::RangeSource`, with the net-sftp
      # gem, which reads a file at an offset, up to `BLOCK_SIZE` bytes with each request, as the caller reads them.
      #
      # Every range is read from the same file, which the SFTP path opens once, so a file that is replaced by another of
      # its name while it is read, such as by a rename, is still read from the file that was opened, on a server whose
      # file system keeps a file that is open, as a POSIX one does.
      #
      # Used internally by the SFTP path, which connects, opens the file, and tags the failure of each request.
      class Ranges
        include IOStreams::RangeSource

        # The number of bytes requested at a time, which a server can return fewer of, such as OpenSSH's limit of each
        # read, which is then requested again from where it stopped.
        BLOCK_SIZE = 65_536

        # Parameters:
        #   sftp: [Net::SFTP::Session]
        #
        #   handle: [String]
        #     The handle of the file that the session opened.
        #
        #   tag_failure: [Proc]
        #     Makes the request of its block, tagging a failure of it as a failure of the path, see
        #     `IOStreams::Path#tag_failure`.
        def initialize(sftp, handle, tag_failure)
          @sftp        = sftp
          @handle      = handle
          @tag_failure = tag_failure
          @size        = nil
        end

        # Returns [Integer] the size of the file, from the server.
        def size
          @size ||= @tag_failure.call { @sftp.fstat!(@handle).size }
        end

        # Yields the stream of the bytes of the supplied range, see `IOStreams::RangeSource#reader`.
        def reader(range)
          yield(RangeWindow.new(Cursor.new(self, range.first), length: range.length, block_size: BLOCK_SIZE))
        end

        # Returns [String|nil] up to `length` bytes of the file from the offset, or nil at its end.
        def read_at(offset, length)
          @tag_failure.call { @sftp.read!(@handle, offset, length) }
        end

        # Reads the bytes of the file in turn from an offset, as an IO does, see `IOStreams::RangeWindow`.
        class Cursor
          def initialize(ranges, offset)
            @ranges = ranges
            @offset = offset
          end

          # Returns [String|nil] up to `length` bytes from the offset, which then follows them, or nil at the end.
          def read(length)
            data = @ranges.read_at(@offset, length)
            @offset += data.bytesize if data
            data
          end
        end
        private_constant :Cursor
      end
    end
  end
end
