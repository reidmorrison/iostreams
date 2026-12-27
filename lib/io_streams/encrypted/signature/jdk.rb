# frozen_string_literal: true

require "java"

module IOStreams
  module Encrypted
    class Signature
      # ECDSA with P-384 and SHA-384 through the JDK's `java.security`, which `IOStreams::Encrypted::Signature` uses on
      # JRuby: its SHA-384 hashes a message about three times as fast as jruby-openssl's. The JDK builds a public key
      # only from both coordinates of its point, so this decompresses the point itself, as section 2.3.4 of SEC 1
      # version 2.0 describes, with the curve's parameters from the JDK.
      class Jdk
        # The name of the signature algorithm in the JDK, which hashes the message as it is updated.
        ALGORITHM = "SHA384withECDSA"

        # The name of the curve P-384 in the JDK.
        CURVE = "secp384r1"

        # Returns [IOStreams::Encrypted::Signature::Jdk] a new verifier of the public key of the supplied compressed
        # point, or nil when it is not a point of the curve.
        def self.verifier(point)
          return if point.nil?

          parameters = parameters()
          y          = y(point, parameters.curve)
          return if y.nil?

          x    = java.math.BigInteger.new(point.byteslice(1..).unpack1("H*"), 16)
          spec = java.security.spec.ECPublicKeySpec.new(
            java.security.spec.ECPoint.new(x, java.math.BigInteger.new(y.to_s)), parameters
          )
          new(java.security.KeyFactory.get_instance("EC").generate_public(spec))
        rescue java.security.GeneralSecurityException
          nil
        end

        # Returns [java.security.spec.ECParameterSpec] the parameters of the curve P-384.
        def self.parameters
          parameters = java.security.AlgorithmParameters.get_instance("EC")
          parameters.init(java.security.spec.ECGenParameterSpec.new(CURVE))
          parameters.get_parameter_spec(java.security.spec.ECParameterSpec.java_class)
        end
        private_class_method :parameters

        # Returns [Integer] the y of the supplied compressed point of the curve, whose prefix says whether y is even or
        # odd, or nil when its x is not that of a point of the curve: y is a square root of x^3 + ax + b modulo the prime
        # p of the curve, which for P-384, whose p is 3 modulo 4, is that value to the power of (p + 1) / 4 modulo p.
        def self.y(point, curve)
          prime = curve.field.p
          x     = point.byteslice(1..).unpack1("H*").to_i(16)
          return if x >= prime

          square = (x.pow(3, prime) + (curve.a * x) + curve.b) % prime
          y      = square.pow((prime + 1) / 4, prime)
          return unless y.pow(2, prime) == square

          y.odd? == (point.getbyte(0) == 3) ? y : prime - y
        end
        private_class_method :y

        private_class_method :new

        def initialize(key)
          @signature = java.security.Signature.get_instance(ALGORITHM)
          @signature.init_verify(key)
        end

        # Hashes the supplied bytes of the message.
        def update(data)
          @signature.update(data.to_java_bytes)
        end

        # Returns [true|false] whether the supplied DER of a signature verifies over the bytes hashed. The JDK raises
        # for a signature that is not the DER of one.
        def verify?(signature)
          @signature.verify(signature.to_java_bytes)
        rescue java.security.SignatureException
          false
        end
      end
    end
  end
end
