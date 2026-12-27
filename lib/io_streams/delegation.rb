# frozen_string_literal: true

module IOStreams
  # What a stream that passes the requests it does not answer itself on to the stream that it wraps, a
  # `SimpleDelegator`, does with a request for a method of `Kernel` that reads the standard input or writes the standard
  # output, such as `#gets` of a stream that writes, or `#puts` of one that reads, which the stream that it wraps does
  # not have: raises NoMethodError, as an IO or any other object does for a private method of `Kernel`, rather than
  # calling the method of `Kernel`, as `Delegator#method_missing` does, which reads `$stdin`, or the files named on the
  # command line, or writes what the application meant for the file to `$stdout`.
  #
  # Included into `IOStreams::Writable::Adapter` and `IOStreams::ChunkReader::Supplement`, the streams that the
  # application reads or writes that pass requests on. Every other request is passed on as `Delegator` passes it on.
  module Delegation
    # The private methods of `Kernel` that read the standard input, or the files named on the command line, or write
    # the standard output, and `#select`, which, like each of them but `#p` and `#pp`, an IO has too, with a meaning of
    # its own, from `Enumerable`, rather than the one of `Kernel`, which waits for IOs to be ready, see `IO.select`.
    STANDARD_STREAM_METHODS = %i[gets readline readlines print printf putc puts p pp select].freeze

    private

    # Raises NoMethodError for a method of STANDARD_STREAM_METHODS that the stream that this one wraps does not have,
    # see above, otherwise passes the request on, as `Delegator#method_missing` does.
    def method_missing(name, ...) # rubocop:disable Style/MissingRespondToMissing -- SimpleDelegator answers for the stream
      return super unless STANDARD_STREAM_METHODS.include?(name) && !__getobj__.respond_to?(name)

      # Raises NoMethodError, with Ruby's message of an undefined method, as `Delegator#method_missing` does for a
      # method that neither the stream nor `Kernel` has.
      ::BasicObject.instance_method(:method_missing).bind_call(self, name, ...)
    end
  end
end
