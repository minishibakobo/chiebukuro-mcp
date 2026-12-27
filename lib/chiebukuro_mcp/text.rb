module ChiebukuroMcp
  # SQLite は列の型を強いないので、文が BLOB で入っている DB がある (sqlite3 gem は、binary の文字列を BLOB で書く)。
  # BLOB は binary の文字列で返り、JSON にできない。UTF-8 として読める物は、文として返す。
  module Text
    def self.readable(value)
      case value
      when Hash then value.transform_values { |item| readable(item) }
      when Array then value.map { |item| readable(item) }
      when String then value.encoding == Encoding::BINARY ? as_utf8(value) : value
      else value
      end
    end

    def self.as_utf8(bytes)
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : bytes
    end
    private_class_method :as_utf8
  end
end
