# frozen_string_literal: true

module IOStreams
  module Encrypted
    # The keyrings of `.encrypted`: those that the application registers by name, see `IOStreams.register_keyring`, and
    # the types that IOStreams builds in, see `IOStreams.keyring`, and which of them the `keyring` option of a reader or
    # writer names.
    #
    # A keyring is any object that answers:
    #   #wrap(data_key, context): [IOStreams::Encrypted::WrappedKey] the data key, of 32 binary bytes, wrapped with the
    #     keyring's key, as a message stores it beside the others, with what identifies that key.
    #   #unwrap(wrapped_keys, context): [String] the data key of one of the wrapped data keys of a message, an Array of
    #     `IOStreams::Encrypted::WrappedKey`, that is the keyring's own, or nil when none of them is, or none unwraps
    #     with its key.
    # Each receives the encryption context of the message, an `IOStreams::Encrypted::Context`, whose `#to_h` returns its
    # pairs, and `#serialize` the bytes that the message authenticates. A keyring tags a failure of its own, such as of
    # its key service, with the kind of failure, such as `IOStreams::Errors::Unavailable`, so that the reader asks the
    # other keyrings, and raises it only when none of them unwraps a data key.
    #
    # A built-in type is a class of this module that its table names, see TYPES, which builds a keyring from the keyword
    # arguments of `IOStreams.keyring`, and which can also answer `.identity(wrapped_key)`: the key that a wrapped data
    # key of its kind names, as text for a failure to show, or nil when it is not of its kind, see .identity, showing
    # the text that it reads from the wrapped data key with .quote.
    module Keyrings
      autoload :AwsKms,              "io_streams/encrypted/keyrings/aws_kms"
      autoload :RawAes,              "io_streams/encrypted/keyrings/raw_aes"
      autoload :SymmetricEncryption, "io_streams/encrypted/keyrings/symmetric_encryption"

      # The class that builds each type of keyring that IOStreams builds in, by the name of its type.
      TYPES = {
        raw_aes:              :RawAes,
        symmetric_encryption: :SymmetricEncryption,
        aws_kms:              :AwsKms
      }.freeze

      # The registry of keyrings by name, which is replaced rather than modified, under the lock, so that it can be read
      # without the lock while another thread registers one, such as at boot.
      @mutex      = Mutex.new
      @registered = {}.freeze

      # Registers the keyring under the supplied name, replacing any that the name had, see
      # `IOStreams.register_keyring`. Returns the keyring.
      #
      # The registry holds the keyring as it is, since a keyring of the application, such as one that holds the client
      # of its key service, may not be frozen. A keyring that is not shareable, see `Ractor.shareable?`, makes the
      # registry unreadable in a Ractor other than the main Ractor, while the built-in keyrings are frozen.
      #
      # Raises ArgumentError for a name that is not a Symbol or a String, or is empty, and for a keyring that does not
      # answer #wrap and #unwrap.
      def self.register(name, keyring)
        name = key(name) || raise(ArgumentError, "The name of a keyring must be a Symbol or a String: #{name.inspect}")
        unless keyring?(keyring)
          raise(ArgumentError, "A keyring must answer #wrap and #unwrap, see IOStreams.register_keyring: " \
                               "#{keyring.class} does not")
        end

        @mutex.synchronize { @registered = @registered.merge(name => keyring).freeze }
        keyring
      end

      # Returns the keyring of the supplied type, built from the supplied arguments, see `IOStreams.keyring`.
      #
      # Raises ArgumentError for a type that is not built in, naming those that are, and what the class of the type
      # raises for its arguments.
      def self.build(type, **)
        class_name = TYPES[key(type)]
        unless class_name
          raise(ArgumentError, "Unknown type of keyring #{type.inspect}. Types of keyring: " \
                               "#{TYPES.keys.map(&:inspect).join(', ')}")
        end

        const_get(class_name).new(**)
      end

      # Returns [Array] the keyrings that the `keyring` option of a writer names, each once, which each wrap the data key
      # of the message: the keyring registered as `:default` when it is nil.
      #
      # Raises ArgumentError when the option is not a name, an Array of names or a keyring, or names a keyring that is
      # not registered.
      def self.for_writing(option)
        resolve(option.nil? ? :default : option)
      end

      # Returns [Array] the keyrings that the `keyring` option of a reader names, each once, which are asked in turn to
      # unwrap a data key of the message: every registered keyring when it is nil.
      #
      # Raises ArgumentError when the option is not a name, an Array of names or a keyring, or names a keyring that is
      # not registered, or when it is nil and no keyring is registered.
      def self.for_reading(option)
        return resolve(option) unless option.nil?

        keyrings = @registered.values.uniq(&:__id__)
        return keyrings unless keyrings.empty?

        raise(ArgumentError, "No keyrings are registered to read encrypted data with: register one with " \
                             "IOStreams.register_keyring, or supply one with the keyring option")
      end

      # Returns [String] the key that the wrapped data key names, as a failure shows it: as a built-in type of keyring
      # describes the wrapped data keys of its kind, such as the namespace and name of a raw AES key, otherwise by its
      # provider ID, and its provider information when it is text.
      def self.identity(wrapped_key)
        TYPES.each_value do |class_name|
          klass    = const_get(class_name)
          identity = klass.identity(wrapped_key) if klass.respond_to?(:identity)
          return identity if identity
        end

        info = Encrypted.utf8(wrapped_key.provider_info)
        info = nil unless info&.match?(/\A[[:print:]]+\z/)
        "the key of provider #{quote(wrapped_key.provider_id)}#{" with provider information #{quote(info)}" if info}"
      end

      # Returns [String] text read from a wrapped data key of a message, as a failure shows it: with its quotes, and cut
      # short when it is long, see `IOStreams::Encrypted.quote`, for a built-in type's .identity.
      def self.quote(value)
        Encrypted.quote(value)
      end

      # Returns [Array] the keyrings that the option names, each once.
      def self.resolve(option)
        keyrings =
          case option
          when Symbol, String
            [registered(option)]
          when Array
            raise(ArgumentError, "The keyring option holds no names of keyrings") if option.empty?

            option.map { |name| registered(name) }
          else
            unless keyring?(option)
              raise(ArgumentError, "The keyring option must be the name of a registered keyring, an Array of names, or " \
                                   "a keyring, which answers #wrap and #unwrap, not a #{option.class}")
            end

            [option]
          end
        keyrings.uniq(&:__id__)
      end
      private_class_method :resolve

      # Returns the keyring registered under the supplied name.
      def self.registered(name)
        unless name.is_a?(Symbol) || name.is_a?(String)
          raise(ArgumentError, "An Array of keyrings holds the names of registered keyrings, as Symbols or Strings, not " \
                               "a #{name.class}")
        end

        registry = @registered
        keyring  = registry[key(name)]
        return keyring if keyring

        registered = registry.empty? ? "No keyrings are registered" : "Registered: #{registry.keys.map(&:inspect).join(', ')}"
        raise(ArgumentError, "No keyring is registered as #{name.to_sym.inspect}: register one with " \
                             "IOStreams.register_keyring(#{name.to_sym.inspect}, keyring). #{registered}.")
      end
      private_class_method :registered

      # Returns [Symbol] the supplied name, or type, as a Symbol, or nil when it is not a Symbol or a String, or is empty.
      def self.key(name)
        return if !(name.is_a?(Symbol) || name.is_a?(String)) || name.empty?

        name.to_sym
      end
      private_class_method :key

      # Returns [true|false] whether the supplied object answers #wrap and #unwrap.
      def self.keyring?(keyring)
        keyring.respond_to?(:wrap) && keyring.respond_to?(:unwrap)
      end
      private_class_method :keyring?
    end
  end
end
