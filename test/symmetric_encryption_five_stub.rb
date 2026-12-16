# frozen_string_literal: true

require "iostreams"

# A stand-in for the format of `.enc` files that symmetric-encryption 5 provides, `SymmetricEncryption::IOStreams`, which
# the tests of symmetric-encryption 5 set as that constant while they run, see .install and
# test/symmetric_encryption_test.rb, so that they run whichever version the Gemfile installs, also 4.6 when
# SYMMETRIC_ENCRYPTION_VERSION names it, as one job of CI does. Its writer writes a line that names the options that it
# was given, and then the data with ROT13, and its reader reads it back, so that a test can tell that the format read
# and wrote a file, and with which options. Its reader yields a stream with only `#read`, and its writer one with only
# `#write`, as a format need only yield, or without compression one with #write and #<<.
module SymmetricEncryptionFiveStub
  def self.rot13(data)
    data.tr("A-Za-z", "N-ZA-Mn-za-m")
  end

  # Sets this stub as `SymmetricEncryption::IOStreams`, in place of the format of the installed gem, when it provides
  # one, as version 5 does, which .uninstall restores.
  def self.install
    @replaced = (::SymmetricEncryption.const_get(:IOStreams, false) if ::SymmetricEncryption.const_defined?(:IOStreams, false))
    ::SymmetricEncryption.send(:remove_const, :IOStreams) if @replaced
    ::SymmetricEncryption.const_set(:IOStreams, self)
  end

  # Removes this stub, see .install.
  def self.uninstall
    ::SymmetricEncryption.send(:remove_const, :IOStreams)
    ::SymmetricEncryption.const_set(:IOStreams, @replaced) if @replaced
    @replaced = nil
  end

  module Format
    extend IOStreams::StreamFormat

    def self.reader_class
      Reader
    end

    def self.writer_class
      Writer
    end

    # The opposite of the answers of IOStreams, so that a test can tell that IOStreams answers them itself.
    def self.compressed?
      true
    end

    def self.encrypted?
      false
    end
  end

  class Reader < IOStreams::Reader
    def self.option_names
      %i[buffer_size version]
    end

    def self.stream(input_stream, buffer_size: 16_384, version: nil)
      raise(ArgumentError, "buffer_size: #{buffer_size.inspect}, version: #{version.inspect}") unless buffer_size.positive?

      header = input_stream.gets
      unless header&.start_with?("stub ")
        raise(IOStreams::Errors::Corrupt.tag(IOStreams::Errors::StreamFailure.new("Not the data of the stub")))
      end

      yield BareReader.new(input_stream)
    end
  end

  class Writer < IOStreams::Writer
    def self.option_names
      %i[compress version cipher_name header random_key random_iv chunk_size]
    end

    def self.stream(output_stream, compress: true, version: nil, cipher_name: nil, header: true, random_key: true,
                    random_iv: true, chunk_size: 65_536)
      options = {compress: compress, version: version, cipher_name: cipher_name, header: header, random_key: random_key,
                 random_iv: random_iv, chunk_size: chunk_size}
      output_stream.write("stub #{options.map { |name, value| "#{name}=#{value}" }.join(' ')}\n")
      # As the writer of symmetric-encryption 5 yields a `Zlib::GzipWriter` when it compresses, and its own writer, which
      # responds to #write and #<<, when it does not.
      yield compress ? BareWriter.new(output_stream) : ShovelWriter.new(output_stream)
    end
  end

  # Responds only to #read, see `IOStreams::Builder#io_like`.
  class BareReader
    def initialize(input_stream)
      @input_stream = input_stream
    end

    def read(length = nil, outbuf = nil)
      data = @input_stream.read(length)
      data &&= SymmetricEncryptionFiveStub.rot13(data)
      return data unless outbuf

      outbuf.replace(data || "")
      data && outbuf
    end
  end

  # Responds only to #write, see `IOStreams::Builder#io_like`.
  class BareWriter
    def initialize(output_stream)
      @output_stream = output_stream
    end

    def write(data)
      @output_stream.write(SymmetricEncryptionFiveStub.rot13(data.to_s))
    end
  end

  # Responds to #write and #<<, whose own #<< the stream that the application receives keeps, see
  # `IOStreams::Builder#io_like`. Its #<< writes the data in upper case, so that a test can tell that its own was
  # called.
  class ShovelWriter < BareWriter
    def <<(data)
      write(data.to_s.upcase)
      self
    end
  end
end
