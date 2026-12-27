# frozen_string_literal: true

require "delegate"
require "stringio"

module IOStreams
  module SymmetricEncryption
    # Encrypts `.enc` data with symmetric-encryption 4, which does not provide the format of `.enc` files itself, as
    # version 5 does, see `IOStreams::SymmetricEncryption.writer_class`. Writing with version 4 is deprecated, see
    # `IOStreams::SymmetricEncryption::Version4`.
    class Writer < IOStreams::Writer
      def self.option_names
        %i[compress version cipher_name header random_key random_iv]
      end

      # Raises what .stream would raise before it writes anything, such as when no cipher is configured, for a `version`
      # of a cipher that is not, or a `cipher_name` without a random key and IV, and LoadError when the
      # `symmetric-encryption` gem is not installed, so that they raise before a path opens its output, which would
      # replace an existing file, see `IOStreams::StreamFormat#check_stream`.
      #
      # The gem checks them as it creates its writer, so one is created on an output that is discarded.
      def self.check(compress: true, version: nil, cipher_name: nil, header: true, random_key: true, random_iv: true)
        SymmetricEncryption.load_gem

        ::SymmetricEncryption::Writer.new(
          ::StringIO.new,
          compress: compress, version: version, cipher_name: cipher_name, header: header, random_key: random_key,
          random_iv: random_iv
        )
        nil
      end

      # Write to stream using Symmetric Encryption
      # By default the data is compressed before it is encrypted.
      # If the data is already compressed consider setting compress: false.
      #
      # Like `SymmetricEncryption::Writer.open`, but does not close the output stream, which belongs to the caller.
      #
      # The data is compressed by the gzip stream, see `IOStreams::Gzip::Writer`, before it is encrypted. The stream
      # supplied to the block responds to the methods of an IO that write, see `IOStreams::Writable`, and its `#close`
      # ends the data without closing the output stream, see Stream and CompressedStream.
      #
      # The last block of the cipher is written when the block returns, including when it leaves early, such as with
      # `break`. It is not written when the block raises, or its thread is killed, so that the output cannot be
      # decrypted as a complete file of the partial data, unless the block closed the stream first, which writes it at
      # once, see `Stream#close`.
      #
      # Parameters are passed through to `SymmetricEncryption::Writer`, with the same defaults:
      #   compress: [true|false]
      #     Whether to compress the data before it is encrypted.
      #     Default: true
      #
      #   version: [Integer]
      #     The version of the cipher to encrypt with.
      #     Default: the primary cipher
      #
      #   cipher_name: [String]
      #     The name of the OpenSSL cipher to encrypt with, with a random key and IV.
      #     Default: the cipher of the version
      #
      #   header: [true|false]
      #     Whether to write a header, which records the cipher, the key and the IV, and whether the data is compressed.
      #     Default: true
      #
      #   random_key: [true|false]
      #     Whether to encrypt with a random key, which the header holds encrypted.
      #     Default: true
      #
      #   random_iv: [true|false]
      #     Whether to encrypt with a random IV, which the header holds.
      #     Default: true
      def self.stream(output_stream, compress: true, version: nil, cipher_name: nil, header: true, random_key: true,
                      random_iv: true, &)
        SymmetricEncryption.load_gem

        output = Output.for(output_stream)
        writer = ::SymmetricEncryption::Writer.new(
          output,
          compress: compress, version: version, cipher_name: cipher_name, header: header, random_key: random_key,
          random_iv: random_iv
        )
        (compress ? CompressedStream : Stream).write(writer, output, &)
      end

      # The stream that the writer yields without compression: the `SymmetricEncryption::Writer`, with the methods of an
      # IO that write, see `IOStreams::Writable::Adapter`. Its `#close` ends the data, as `IO#close` does, but leaves the
      # output stream open, since it belongs to the caller, and its `#flush` returns the stream, as `IO#flush` returns
      # the IO, see #close and #flush. Every other method is that of the stream it holds. With compression, the writer
      # yields a CompressedStream.
      class Stream < Writable::Adapter
        # Yields a new stream that writes to the writer, and ends the encrypted data once the block returns, including
        # when it leaves early, such as with `break`, after which the stream takes no more data, see #write_data. The
        # data is not ended when the block raises, or its thread is killed, see `IOStreams::Utils.finish_or_abort`.
        # Returns the result of the block.
        #
        # Parameters
        #   writer: [SymmetricEncryption::Writer]
        #     The writer that encrypts.
        #
        #   output: [IOStreams::SymmetricEncryption::Writer::Output|IO]
        #     The output stream that the writer writes to, see `Output.for`.
        def self.write(writer, output)
          stream = new(writer, output)
          Utils.finish_or_abort(finish: -> { stream.__send__(:finish_encryption) }) { yield stream }
        end

        private_class_method :new

        # Parameters: see .write
        def initialize(writer, output)
          super(writer)
          @writer = writer
          @output = output
          @closed = false
          @failed = false
        end

        # Like `IO#flush`: flushes the writer, which flushes the output stream, with the arguments of its `#flush`, and
        # returns self, as `IO#flush` returns the IO, rather than what the `#flush` of the gem's writer returns, what the
        # `#flush` of the output stream returns, such as the File of a path, which the application would then write to
        # without encrypting.
        #
        # Raises IOError once ending the data with #close failed, see #check_failure.
        def flush(...)
          check_failure
          @writer.flush(...)
          self
        end

        # Like `IO#close`: ends the data, see #end_data, and flushes the output stream, as `IO#close` flushes what it
        # holds, after which nothing more can be written. Returns nil, as `IO#close` does, and can be called again, which
        # does nothing once the data has ended, as `IO#close` does nothing once the IO is closed, also when the caller has
        # closed the output stream since. .write ends the data itself once the block returns, so the block need not
        # close the stream.
        #
        # Unlike `SymmetricEncryption::Writer#close`, leaves the output stream open, since it belongs to the caller. It
        # takes the argument of the gem's `#close`, `close_child_stream`, as true, false or nil, so that code written for
        # the gem's writer, which IOStreams 3.0 yielded, keeps working, but leaves the output stream open even when it is
        # true, which asked the gem's writer to close it, as it did by default. Raises ArgumentError for any other.
        #
        # When ending the data raises, such as when the output stream fails as the last block of the cipher is written,
        # the data is not complete, so .write raises once the block returns, even when the block rescued the failure,
        # and the stream takes no more, see #check_failure.
        def close(close_child_stream = false) # rubocop:disable Style/OptionalBooleanParameter -- the gem's argument
          unless [true, false, nil].include?(close_child_stream)
            raise(::ArgumentError, "Invalid argument for #close of the stream of the .enc writer: " \
                                   "#{close_child_stream.inspect}, supply true or false, or none")
          end
          return if @closed

          end_data
          @output.flush
          nil
        end

        private

        # Ends the data that the application wrote: the encrypted data, see #finish_encryption.
        def end_data
          finish_encryption
        end

        # Ends the encrypted data, writing the last block of the cipher, after which this stream takes no more data, see
        # #write_data, when #close closes it, or .write, once its block returns. Raises IOError once ending it failed,
        # see #check_failure, rather than end it again.
        def finish_encryption
          check_failure
          begin
            @writer.close(false)
          rescue ::Exception # rubocop:disable Lint/RescueException -- whatever stops the end of the encrypted data
            @failed = true
            raise
          end
          @closed = true
        end

        # Raises IOError once ending the encrypted data failed, see #finish_encryption, so that the stream takes no more,
        # and .write does not keep the output as a complete file once the block returns, even when the block rescued the
        # failure: `SymmetricEncryption::Writer` raises nothing then, but goes on as though nothing had failed, encrypting
        # what is written next, and ending the data again with another last block of the cipher, after the one that the
        # output stream failed to write, which damages the file.
        def check_failure
          raise(::IOError, "The .enc data is not complete, since ending it with #close failed") if @failed
        end

        # Raises IOError once the encrypted data has ended, see #finish_encryption, as `IO#write` does once the IO is
        # closed, since `SymmetricEncryption::Writer#write` would encrypt the data after the last block of the cipher,
        # which corrupts the file, and once ending it failed, see #check_failure.
        #
        # Asks its own state rather than `SymmetricEncryption::Writer#closed?`, which asks the output stream too, which
        # costs a write several times as much as this check.
        def write_data(data)
          raise(::IOError, "closed stream") if @closed

          check_failure if @failed
          super
        end
      end

      # The stream that the writer yields with compression: the gzip stream that compresses the data before it is
      # encrypted, see `IOStreams::Gzip::Writer::Stream`. Its `#close` ends the compressed data, then the encrypted
      # data, see Stream, and its `#flush` flushes the gzip stream. Every other method is that of the gzip stream, such
      # as `#finish`, which ends only the compression.
      class CompressedStream < Stream
        # Yields a new stream that writes to a gzip stream that writes to the writer, see `IOStreams::Gzip::Writer`,
        # which ends the compressed data once the block returns, after which this method ends the encrypted data through
        # the stream, see `Stream.write`. Returns the result of the block.
        #
        # Parameters: see `Stream.write`
        def self.write(writer, output)
          stream = nil
          Utils.finish_or_abort(finish: -> { stream.__send__(:finish_encryption) }) do
            Gzip::Writer.stream(writer) { |gzip| yield(stream = new(writer, output, gzip)) }
          end
        end

        # Parameters
        #   writer: [SymmetricEncryption::Writer]
        #     The writer that encrypts.
        #
        #   output: [IOStreams::SymmetricEncryption::Writer::Output|IO]
        #     The output stream that the writer writes to, see `Output.for`.
        #
        #   compressor: [IOStreams::Gzip::Writer::Stream]
        #     The gzip stream that compresses the data before the writer encrypts it.
        def initialize(writer, output, compressor)
          super(writer, output)
          __setobj__(compressor)
          @compressor = compressor
        end

        # Like `IO#write`, see `IOStreams::Writable#write`: the gzip stream writes the objects, as this stream would,
        # rather than each write passing through the methods of both streams. It raises once the compressed data has
        # ended, see `IOStreams::Gzip::Writer::Stream`.
        def write(*objects)
          @compressor.write(*objects)
        end

        # Like `IO#flush`: flushes the gzip stream, with the arguments of its `#flush`, which flushes the writer, and
        # returns self, see `Stream#flush`.
        #
        # Raises once ending the data with #close failed: on MRI the `Zlib::GzipFile::Error` of the gzip stream, as
        # before, whose gem raises it since the compressed data has ended, and otherwise IOError, see
        # `Stream#check_failure`.
        def flush(...)
          @compressor.flush(...)
          check_failure
          self
        end

        private

        # Ends the compressed data, then the encrypted data.
        def end_data
          @compressor.close
          super
        end
      end

      # The output stream that the writer gives `SymmetricEncryption::Writer` in place of one without `#flush`, such as
      # the stream of a format that an application registers, since the `#flush` of the gem calls the `#flush` of the
      # stream that it writes to without asking whether it has one, so that `io.flush` raised `NoMethodError` for a
      # `.enc` file within a `.zip` file, whose stream had no `#flush` before IOStreams 3.1. Its `#flush` flushes
      # nothing, as there is nothing below it to flush. Every other request is passed on to the output stream.
      class Output < SimpleDelegator
        # Returns the output stream itself when it has `#flush`, such as a File, so that the gem writes to it directly,
        # otherwise an Output around it.
        def self.for(output_stream)
          output_stream.respond_to?(:flush) ? output_stream : new(output_stream)
        end

        # Writes the data to the output stream, which the gem does with each block that it encrypts, without passing it
        # through `Delegator#method_missing`. Returns what the output stream's `#write` returns.
        def write(data)
          __getobj__.write(data)
        end

        # Returns self, as `IO#flush` returns the IO.
        def flush
          self
        end
      end
    end
  end
end
