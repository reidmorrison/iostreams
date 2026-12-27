# frozen_string_literal: true

module IOStreams
  # Files encrypted with AES-256-GCM in frames, each file with a new random data key that a keyring of the application
  # wraps, in version 2 of the message format of the AWS Encryption SDK, so that the SDKs of other languages, and the
  # AWS Encryption CLI, read them: the files are compatible with the AWS Encryption SDK. The specification of the
  # format: https://github.com/awslabs/aws-encryption-sdk-specification, in data-format/ and framework/.
  #
  # Each part of the format belongs to a class of its own:
  # - Header: the fields of the header of a message, which it reads and writes, and how its tag authenticates them.
  # - Suite: the algorithm suites, and the keys that a suite derives from a data key.
  # - Context: the encryption context, the pairs of text that are authenticated with a message.
  # - WrappedKey: a data key as a keyring wraps it, with what identifies the keyring's key.
  # - Cipher: AES-256-GCM of one frame, or of the tag of a header, on this Ruby.
  # - FieldReader: reads the fields of the format from an IO, raising for data that ends within one.
  # - Body: the frames that follow the header, which it seals and opens in turn.
  # - Signature and Footer: the signature of a message in the signed suite, which verifies the header and the body,
  #   and the footer that holds it, after the final frame.
  # - Writer and Reader: write and read a whole message, through the keyrings that wrap and unwrap its data key, and
  #   Reader::Ranges reads a range of the plaintext of a message from only the frames that hold it.
  # - Keyrings: the keyrings that the application registers, and those that IOStreams builds in, such as
  #   `Keyrings::RawAes`. A keyring wraps a data key, and unwraps a wrapped data key that is its own, but never sees the
  #   layout of a message, while the reader and writer never see how a keyring wraps a data key.
  module Encrypted
    extend StreamFormat

    autoload :Body,        "io_streams/encrypted/body"
    autoload :Cipher,      "io_streams/encrypted/cipher"
    autoload :Context,     "io_streams/encrypted/context"
    autoload :FieldReader, "io_streams/encrypted/field_reader"
    autoload :Footer,      "io_streams/encrypted/footer"
    autoload :Header,      "io_streams/encrypted/header"
    autoload :Keyrings,    "io_streams/encrypted/keyrings"
    autoload :Reader,      "io_streams/encrypted/reader"
    autoload :Signature,   "io_streams/encrypted/signature"
    autoload :Suite,       "io_streams/encrypted/suite"
    autoload :WrappedKey,  "io_streams/encrypted/wrapped_key"
    autoload :Writer,      "io_streams/encrypted/writer"

    # The most bytes of plaintext in a frame that IOStreams reads or writes, 16 MiB, so that a hostile header cannot
    # make a reader hold more for one frame, which the format would allow up to 4 GiB.
    MAX_FRAME_LENGTH = 16 * 1024 * 1024

    # The most wrapped data keys in a header that IOStreams reads or writes, one for each keyring that wraps the data
    # key, so that a hostile header cannot make a reader hold more, which the format would allow up to 65,535, of up
    # to 192 KiB each.
    MAX_WRAPPED_KEYS = 16

    # Returns [Class] the class that decrypts.
    def self.reader_class
      Reader
    end

    # Returns [Class] the class that encrypts.
    def self.writer_class
      Writer
    end

    # Returns [true|false] whether data in this format is compressed: false, since the frames hold the plaintext as it
    # was written, such as the data of a `.csv.gz.encrypted` file, which the gzip stream compressed.
    def self.compressed?
      false
    end

    # Returns [true|false] whether data in this format is encrypted.
    def self.encrypted?
      true
    end

    # Internal: returns [true|false] whether this format reads a range of its data from ranges of the bytes below it,
    # see `IOStreams::StreamFormat#reads_ranges?`: true, since each frame but the final one holds the frame length of
    # plaintext, and is authenticated on its own, so that a range of the plaintext is read from only the frames that
    # hold it, see `IOStreams::Encrypted::Reader.open_ranges`.
    def self.reads_ranges?
      true
    end

    # Returns [IOStreams::Errors::StreamFailure] the failure for encrypted data that cannot be read, for the supplied
    # reason, tagged as `IOStreams::Errors::Corrupt`: data that was changed, damaged or cut short, that is not in this
    # format at all, or that uses a part of the format that IOStreams does not read, such as version 1.
    def self.corrupt(reason)
      Errors::Corrupt.tag(Errors::StreamFailure.new(reason))
    end

    # Returns [String] the supplied String as UTF-8 text, frozen, or nil when it is not valid UTF-8: text in another
    # encoding is converted, and a binary String is read as the bytes of UTF-8 text, as IOStreams reads binary keys
    # elsewhere.
    def self.utf8(value)
      text = value.encoding == Encoding::BINARY ? value.dup.force_encoding(Encoding::UTF_8) : value.encode(Encoding::UTF_8)
      return unless text.valid_encoding?

      text.frozen? ? text : text.dup.freeze
    rescue EncodingError
      nil
    end

    # Returns [String] text read from a message, as a failure shows it: with its quotes, and cut short when it is
    # long, since whoever writes a message chooses that text, and each of its fields can hold up to 64 KiB of it, such
    # as a key of its encryption context, or the provider ID or information of each wrapped data key.
    def self.quote(value)
      value.length > 100 ? "#{value[0, 100].inspect}..." : value.inspect
    end
  end
end
