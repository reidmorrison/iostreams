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
      # supplied to the block responds to the methods of an IO that write, see `IOStreams::Writable`.
      #
      # The last block of the cipher is written when the block returns, including when it leaves early, such as with
      # `break`. It is not written when the block raises, or its thread is killed, so that the output cannot be
      # decrypted as a complete file of the partial data.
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
                      random_iv: true, &block)
        SymmetricEncryption.load_gem

        writer = ::SymmetricEncryption::Writer.new(
          Output.for(output_stream),
          compress: compress, version: version, cipher_name: cipher_name, header: header, random_key: random_key,
          random_iv: random_iv
        )
        # Its `#flush` returns what the `#flush` of its output stream returns, such as the File of a path, which the
        # application would then write to without encrypting, see `IOStreams::Writable::FlushReturnsWriter`.
        writer.extend(Writable::FlushReturnsWriter)
        Utils.finish_or_abort(finish: -> { writer.close(false) }) do
          compress ? Gzip::Writer.stream(writer, &block) : block.call(Writable::Adapter.new(writer))
        end
      end

      # The output stream that the writer gives `SymmetricEncryption::Writer` in place of one without `#flush`, such as
      # the stream of a zip entry, since the `#flush` of the gem calls the `#flush` of the stream that it writes to
      # without asking whether it has one, so that `io.flush` raised `NoMethodError` for a `.enc` file within a `.zip`
      # file. Its `#flush` flushes nothing, as there is nothing below it to flush. Every other request is passed on to the
      # output stream.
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
