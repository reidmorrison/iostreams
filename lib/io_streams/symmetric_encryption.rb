# frozen_string_literal: true

module IOStreams
  # The format of `.enc` files, which the `symmetric-encryption` gem encrypts and decrypts.
  #
  # From version 5 the gem provides the format of `.enc` files itself, `SymmetricEncryption::IOStreams::Format`, whose
  # reader and writer this format hands reading and writing to, see .reader_class and .writer_class, so that the gem
  # that writes the format decides its options and the kinds of its failures. With version 4, which does not provide
  # it, this format reads and writes with its own reader and writer, which is deprecated, see `Version4`, and so it does
  # when the gem is not installed, whose reader and writer then raise LoadError.
  #
  # `.enc` stays registered to this format, rather than to the gem's, so that a file named `.enc` is encrypted, or
  # raises, whatever version of the gem is installed, or none, rather than written as it is.
  #
  # It also loads the gem for the rest of IOStreams, such as the `:symmetric_encryption` keyring of `.encrypted` files,
  # see .load_gem, so that one place decides which of its files IOStreams requires, and when.
  module SymmetricEncryption
    extend StreamFormat

    autoload :Reader,   "io_streams/symmetric_encryption/reader"
    autoload :Version4, "io_streams/symmetric_encryption/version4"
    autoload :Writer,   "io_streams/symmetric_encryption/writer"

    # The file of the `symmetric-encryption` gem that IOStreams requires, see .load_gem.
    GEM_FEATURE = "symmetric_encryption/core"
    # What this format needs the gem for, which the message of the LoadError names when it is not installed.
    PURPOSE = ".enc streaming"
    private_constant :GEM_FEATURE, :PURPOSE

    # Returns [Class] the class that decrypts: the reader of the format of the installed gem, see .installed_format, or
    # this format's own when the gem is not installed.
    def self.reader_class
      format = installed_format
      format ? format.reader_class : Reader
    end

    # Returns [Class] the class that encrypts: the writer of the format of the installed gem, see .installed_format, or
    # this format's own when the gem is not installed.
    def self.writer_class
      format = installed_format
      format ? format.writer_class : Writer
    end

    # Returns [true|false] whether data in this format is compressed: false, since compression within an
    # encrypted file is optional, and only its header records whether it was used.
    #
    # Answered without loading the gem, as is .encrypted?.
    def self.compressed?
      false
    end

    # Returns [true|false] whether data in this format is encrypted.
    def self.encrypted?
      true
    end

    # Loads the `symmetric-encryption` gem unless its reader is defined, which `symmetric_encryption/core` defines with
    # the rest of what IOStreams uses of the gem, rather than its module, which its version file defines alone, such as
    # when Bundler evaluates the gemspec of the gem from a `path:` or `git:` source. It does not `require` each time,
    # since in a Ractor other than the main one `require` waits for the main Ractor, even for a gem that is loaded, see
    # `Utils.load_soft_dependency`.
    #
    # It requires `symmetric_encryption/core`, rather than `symmetric-encryption`, the gem's full entry point, which
    # also loads Rails and Active Support when they are installed, and adds the gem's attributes to Active Record:
    # IOStreams needs only the ciphers, their header, and the reader and writer of files, or the format that the gem
    # provides, so it does not load the rest into an application that did not load the gem itself. An application that
    # uses the gem with Rails loads it as it starts, such as with `Bundler.require`, since the Rails integration of a gem
    # loaded later does not configure its ciphers.
    #
    # It loads only the gem, never `Version4`, so it reports no deprecation, see .installed_format.
    #
    # Raises LoadError, naming the gem and what it is needed for, when it is not installed.
    #
    # Parameters
    #   purpose: [String]
    #     What the gem is needed for, which the message of the LoadError names, such as the keyring of `.encrypted`
    #     files that wraps data keys with the gem's ciphers.
    #     Default: ".enc streaming"
    def self.load_gem(purpose: PURPOSE)
      return if gem_defined?

      Utils.load_soft_dependency("symmetric-encryption", purpose, GEM_FEATURE)
    end

    # Returns [Module|nil] the format of `.enc` files of the installed `symmetric-encryption` gem, loading the gem when it
    # is not loaded, see .load_gem: the one that the gem provides from version 5, `SymmetricEncryption::IOStreams::Format`,
    # otherwise `Version4`, the reader and writer of this format for version 4, whose file reports that it is deprecated
    # as it loads, once in a process, or nil when the gem is not installed.
    #
    # It asks each time, rather than keep the answer, since the class-level state of IOStreams can only be set in the
    # main Ractor, and a constant that is defined costs little to look up. `const_defined?` does not search `Object`,
    # where `IOStreams` itself is defined, and is true for a constant that the gem autoloads, which then loads.
    def self.installed_format
      return unless gem_loaded?
      return Version4 unless ::SymmetricEncryption.const_defined?(:IOStreams, false)

      streams = ::SymmetricEncryption::IOStreams
      streams.const_defined?(:Format, false) ? streams::Format : Version4
    end
    private_class_method :installed_format

    # Returns [true|false] whether the `symmetric-encryption` gem is loaded, loading it when it is installed, see
    # .load_gem. When it is not installed, the reader and writer of this format raise its LoadError when they read or
    # write, while the options of `.enc` can still be set and displayed. Since nothing is kept, each call then looks for
    # the gem again, which costs a search of the load path, in a process that cannot read or write `.enc` anyway.
    #
    # Raises LoadError when the gem is installed but cannot be loaded, such as when a gem that it requires is missing,
    # see `Utils.soft_dependency_installed?`, rather than take it for a gem that is not installed, whose options are
    # those of symmetric-encryption 4.
    def self.gem_loaded?
      return true if gem_defined?

      Utils.soft_dependency_installed?("symmetric-encryption", PURPOSE, GEM_FEATURE)
    end
    private_class_method :gem_loaded?

    # Returns [true|false] whether the `symmetric-encryption` gem is loaded, by whether its reader is defined, see
    # .load_gem. Both .load_gem and .gem_loaded? ask it, so that they tell a loaded gem the same way.
    def self.gem_defined?
      !defined?(::SymmetricEncryption::Reader).nil?
    end
    private_class_method :gem_defined?
  end
end
