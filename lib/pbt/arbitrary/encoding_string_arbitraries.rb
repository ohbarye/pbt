# frozen_string_literal: true

module Pbt
  module Arbitrary
    # Generates raw `ASCII-8BIT` (`BINARY`) byte strings constrained by `bytesize`.
    class BinaryStringArbitrary < Arbitrary
      # @param min [Integer] Minimum byte length. Default is `0`.
      # @param max [Integer] Maximum byte length. Default is `10`.
      # @param empty [Boolean] Whether empty byte strings are allowed when `min` is `0`. Default is `true`.
      def initialize(min: 0, max: 10, empty: true)
        raise ArgumentError, "min must be zero or positive number, got #{min.inspect}" unless min.is_a?(Integer) && min >= 0
        raise ArgumentError, "max must be a non-negative Integer, got #{max.inspect}" unless max.is_a?(Integer) && max >= 0

        min = 1 if min.zero? && !empty
        @min_bytes = min
        @max_bytes = max
        @bytes_arb = ArrayArbitrary.new(IntegerArbitrary.new(0, 255), @min_bytes, @max_bytes)
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        @bytes_arb.generate(rng).pack("C*")
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each unless cover?(current)

        Enumerator.new do |y|
          @bytes_arb.shrink(current.bytes).each do |bytes|
            y << bytes.pack("C*")
          end
        end
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return false unless value.is_a?(String)
        return false unless value.encoding == Encoding::ASCII_8BIT

        value.bytesize.between?(@min_bytes, @max_bytes)
      end
    end

    # Generates valid strings in an explicit Ruby `Encoding` (e.g. `UTF-8`, `Shift_JIS`, `EUC-JP`, `ISO-8859-1`, `UTF-16LE`).
    class EncodedStringArbitrary < Arbitrary
      class << self
        # Build and cache a pool of valid characters representable in `encoding` (Fiber/Ractor-local cache).
        # Printable ASCII is placed first so shrinking moves toward simpler ASCII characters.
        def char_pool_for(encoding)
          cache = (Thread.current[:__pbt_encoded_char_pools] ||= {})
          return cache[encoding] if cache.key?(encoding)

          cache[encoding] = build_char_pool(encoding)
        end

        private

        def build_char_pool(encoding)
          chars = []

          # 1. Printable ASCII (0x20..0x7E) plus common whitespace controls
          (0x20..0x7E).each do |cp|
            try_encode(cp, encoding, chars)
          end
          [0x09, 0x0A, 0x0D].each do |cp|
            try_encode(cp, encoding, chars)
          end

          # 2. Representative BMP ranges (Latin-1, Greek/Cyrillic, Hiragana/Katakana, CJK, symbols)
          [
            0x00A0..0x00FF,
            0x0391..0x044F,
            0x2010..0x203B,
            0x3041..0x3096,
            0x30A1..0x30FA,
            0x4E00..0x4E80,
            0xFF01..0xFF5E
          ].each do |range|
            range.each { |cp| try_encode(cp, encoding, chars) }
          end

          # 3. Known edge-case characters across legacy encodings (Shift_JIS 0x5C-trailing kanji, wave dash, Euro sign)
          [0x20AC, 0x301C, 0xFF5E, 0x5642, 0x80FD, 0x8868, 0x5341].each do |cp|
            try_encode(cp, encoding, chars)
          end

          chars.uniq.freeze
        end

        def try_encode(codepoint, encoding, dest)
          ch = codepoint.chr(Encoding::UTF_8).encode(encoding)
          dest << ch if ch.valid_encoding? && ch.length == 1
        rescue Encoding::UndefinedConversionError, Encoding::InvalidByteSequenceError, Encoding::ConverterNotFoundError
          nil
        end
      end

      # @param encoding [Encoding, String] Target encoding (must not be a dummy encoding).
      # @param min [Integer] Minimum character length. Default is `0`.
      # @param max [Integer] Maximum character length. Default is `10`.
      # @param empty [Boolean] Whether empty strings are allowed when `min` is `0`. Default is `true`.
      def initialize(encoding, min: 0, max: 10, empty: true)
        @encoding = resolve_encoding!(encoding)
        raise ArgumentError, "min must be zero or positive number, got #{min.inspect}" unless min.is_a?(Integer) && min >= 0
        raise ArgumentError, "max must be a non-negative Integer, got #{max.inspect}" unless max.is_a?(Integer) && max >= 0

        min = 1 if min.zero? && !empty
        @min_length = min
        @max_length = max
        @empty_string = "".encode(@encoding).freeze
        @pool_set = nil
        @char_arb = build_char_arbitrary(@encoding)
        @chars_arb = ArrayArbitrary.new(@char_arb, @min_length, @max_length)
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        join_chars(@chars_arb.generate(rng))
      end

      # @private
      def contextual?
        Sample.contextual?(@chars_arb)
      end

      # @see Arbitrary#sample
      def sample(rng = Random.new)
        @chars_arb.sample(rng).map { |chars| join_chars(chars) }
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each unless cover?(current)

        Enumerator.new do |y|
          @chars_arb.shrink(current.chars).each do |chars|
            y << join_chars(chars)
          end
        end
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return false unless value.is_a?(String)
        return false unless value.encoding == @encoding
        return false unless value.valid_encoding?
        return false unless value.length.between?(@min_length, @max_length)

        if @pool_set
          value.each_char.all? { |ch| @pool_set.key?(ch) }
        else
          true
        end
      end

      private

      def resolve_encoding!(encoding)
        enc = encoding.is_a?(Encoding) ? encoding : Encoding.find(encoding)
        raise ArgumentError, "dummy encoding is not supported: #{enc.name}" if enc.dummy?

        enc
      rescue TypeError
        raise ArgumentError, "encoding must be an Encoding or String, got #{encoding.inspect}"
      end

      def build_char_arbitrary(encoding)
        case encoding
        when Encoding::UTF_8
          Pbt.char
        when Encoding::US_ASCII
          IntegerArbitrary.new(0, 127).map(->(b) { b.chr(Encoding::US_ASCII) }, ->(s) { s.ord })
        when Encoding::ASCII_8BIT
          IntegerArbitrary.new(0, 255).map(->(b) { [b].pack("C*") }, ->(s) { s.getbyte(0) })
        else
          pool = self.class.char_pool_for(encoding)
          raise EmptyDomainError, "no representable characters found for encoding #{encoding.name}" if pool.empty?

          @pool_set = pool.each_with_object({}) { |ch, h| h[ch] = true }.freeze
          ConstantFromArbitrary.new(pool)
        end
      end

      def join_chars(chars)
        return @empty_string.dup if chars.empty?

        chars.join.force_encoding(@encoding)
      end
    end

    # Generates strings tagged as `UTF-8` whose byte sequences are guaranteed invalid (`valid_encoding? == false`),
    # useful for testing parsers, serializers, and encoding-boundary error handling.
    class InvalidUtf8StringArbitrary < Arbitrary
      # Curated invalid UTF-8 fragments: lone continuations, overlongs, UTF-16 surrogates, truncated leads, 0xF5..0xFF.
      INVALID_FRAGMENTS = [
        [0x80],             # lone continuation byte
        [0xBF],             # lone continuation byte (high)
        [0xC0],             # invalid start byte
        [0xC1],             # invalid start byte
        [0xC2],             # truncated 2-byte sequence
        [0xE0],             # truncated 3-byte sequence
        [0xF0],             # truncated 4-byte sequence
        [0xF5],             # out-of-range UTF-8 lead
        [0xFE],             # BOM-like invalid byte
        [0xFF],             # invalid byte
        [0xC0, 0xAF],       # overlong '/'
        [0xC1, 0xBF],       # overlong 2-byte
        [0xE0, 0x80],       # truncated overlong 3-byte
        [0xE0, 0xA0],       # truncated 3-byte
        [0xED, 0xA0, 0x80], # UTF-16 high surrogate U+D800
        [0xED, 0xBF, 0xBF], # UTF-16 low surrogate U+DFFF
        [0xE0, 0x80, 0xAF], # overlong 3-byte '/'
        [0xF0, 0x80, 0x80], # truncated overlong 4-byte
        [0xF4, 0x90, 0x80, 0x80] # codepoint > U+10FFFF
      ].map(&:freeze).freeze
      private_constant :INVALID_FRAGMENTS

      # @param min [Integer] Minimum byte length (>= 1). Default is `1`.
      # @param max [Integer] Maximum byte length (>= min). Default is `10`.
      def initialize(min: 1, max: 10)
        raise ArgumentError, "min must be a positive Integer (>= 1), got #{min.inspect}" unless min.is_a?(Integer) && min >= 1
        raise ArgumentError, "max must be a positive Integer, got #{max.inspect}" unless max.is_a?(Integer) && max >= 1

        @min_bytes = min
        @max_bytes = max
        @empty = @min_bytes > @max_bytes
        @length_arb = @empty ? nil : IntegerArbitrary.new(@min_bytes, @max_bytes)
        @byte_arb = IntegerArbitrary.new(0, 255)
      end

      # @see Arbitrary#generate
      def generate(rng = Random.new)
        raise EmptyDomainError, "min (#{@min_bytes}) cannot exceed max (#{@max_bytes})" if @empty

        target_len = @length_arb.generate(rng)
        fitting = INVALID_FRAGMENTS.select { |frag| frag.size <= target_len }
        frag = fitting[rng.rand(fitting.size)]

        remaining = target_len - frag.size
        prefix_len = (remaining > 0) ? rng.rand(0..remaining) : 0
        suffix_len = remaining - prefix_len

        bytes = []
        prefix_len.times { bytes << draw_filler_byte(rng) }
        bytes.concat(frag)
        suffix_len.times { bytes << draw_filler_byte(rng) }

        str = bytes.pack("C*").force_encoding(Encoding::UTF_8)
        # Ensure the combined bytes remain invalid even if filler accidentally completed a truncated fragment
        if str.valid_encoding?
          bytes[0] = 0x80
          str = bytes.pack("C*").force_encoding(Encoding::UTF_8)
        end
        str
      end

      # @see Arbitrary#cover?
      def cover?(value)
        return false unless value.is_a?(String)
        return false unless value.encoding == Encoding::UTF_8
        return false if value.valid_encoding?

        value.bytesize.between?(@min_bytes, @max_bytes)
      end

      # @see Arbitrary#shrink
      def shrink(current)
        return [].each if @empty || !cover?(current)

        bytes = current.bytes
        bytes_arb = ArrayArbitrary.new(@byte_arb, @min_bytes, @max_bytes)

        Enumerator.new do |y|
          seen = {bytes => true}

          # Canonical minimal invalid UTF-8 byte sequences: [0x00, ..., 0x00, 0x80] at `@min_bytes` and at `bytes.size`.
          # Enforce strict shortlex order (shorter, or same length and lexicographically smaller) to guarantee termination.
          canonical_min = Array.new(@min_bytes - 1, 0x00) << 0x80
          if strictly_smaller_bytes?(canonical_min, bytes) && !seen.key?(canonical_min)
            seen[canonical_min] = true
            y << canonical_min.pack("C*").force_encoding(Encoding::UTF_8)
          end

          if bytes.size > @min_bytes
            canonical_same_len = Array.new(bytes.size - 1, 0x00) << 0x80
            if strictly_smaller_bytes?(canonical_same_len, bytes) && !seen.key?(canonical_same_len)
              seen[canonical_same_len] = true
              y << canonical_same_len.pack("C*").force_encoding(Encoding::UTF_8)
            end
          end

          bytes_arb.shrink(bytes).each do |cand_bytes|
            next if seen.key?(cand_bytes)
            next unless strictly_smaller_bytes?(cand_bytes, bytes)

            cand_str = cand_bytes.pack("C*").force_encoding(Encoding::UTF_8)
            next if cand_str.valid_encoding?

            seen[cand_bytes] = true
            y << cand_str
          end
        end
      end

      private

      def strictly_smaller_bytes?(candidate, current)
        return true if candidate.size < current.size
        return false if candidate.size > current.size

        (candidate <=> current) == -1
      end

      def draw_filler_byte(rng)
        if rng.rand(2).zero?
          rng.rand(0x20..0x7E)
        else
          rng.rand(0x00..0xFF)
        end
      end
    end
  end
end
