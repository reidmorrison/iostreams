# frozen_string_literal: true

module IOStreams
  module SymmetricEncryption
    # Reads and writes `.enc` files with symmetric-encryption 4, which does not provide the format of `.enc` files
    # itself, as version 5 does, with the reader and writer of IOStreams, see `IOStreams::SymmetricEncryption.reader_class`.
    #
    # Deprecated, since IOStreams v4.0 will need symmetric-encryption 5. Ruby loads this file once in a process, the first
    # time that IOStreams uses symmetric-encryption 4 for `.enc`, such as to read or write a file, or to check the options
    # set for `.enc`, so it reports the deprecation once, as it loads, see `IOStreams::Deprecation.warn`, at that line of
    # the application, rather than each time, since the application cannot change the line that uses it, only the
    # version of the gem, and without keeping state of its own. When deprecation warnings are off at that moment, which
    # they are by default, the process does not report it later, once they are turned on.
    module Version4
      Deprecation.warn(
        "Reading and writing .enc files with symmetric-encryption 4 is deprecated, upgrade to symmetric-encryption 5, " \
        "which reads and writes them itself, including every .enc file that earlier versions wrote. IOStreams v4.0 will " \
        "need symmetric-encryption 5 or later for .enc files"
      )

      # Returns [Class] the class that decrypts.
      def self.reader_class
        Reader
      end

      # Returns [Class] the class that encrypts.
      def self.writer_class
        Writer
      end
    end
  end
end
