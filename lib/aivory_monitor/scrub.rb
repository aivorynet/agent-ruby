# frozen_string_literal: true

module AIVoryMonitor
  # Removes secrets before data leaves the process.
  module Scrub
    HIDDEN = "[hidden]"

    SECRET_NAME = /pass(word|wd|phrase)?\z|pwd|secret|token|api_?key|access_?key|private_?key|credential|
                   authorization|cookie|session_?id|dsn\z|connection_?string/ix

    SECRET_TEXT = [
      # user:password@host in a URL
      [%r{(\b[a-z][a-z0-9+.-]*://[^\s:/@]*:)[^\s@/]+(@)}i, "\\1#{HIDDEN}\\2"],
      [%r{\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}}i, "\\1 #{HIDDEN}"],
      [/\b((?:password|passwd|pwd|secret|token|api_?key)["']?\s*[=:]\s*["']?)[^\s"'&,;}]+/i, "\\1#{HIDDEN}"],
      [/\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*/, HIDDEN],
      [/\b(?:sk|pk|rk|ghp|gho|ghs|glpat|xox[abpr]|aiv_mon|AKIA)[-_]?[A-Za-z0-9_-]{12,}/, HIDDEN],
      [/-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)/, HIDDEN]
    ].freeze

    class << self
      def text(value)
        unless value.encoding == Encoding::UTF_8 && value.valid_encoding?
          value = value.dup.force_encoding(Encoding::UTF_8).scrub("?")
        end
        SECRET_TEXT.reduce(value) { |result, (pattern, replacement)| result.gsub(pattern, replacement) }
      end

      # A copy without secrets that JSON.generate accepts. The input does not change.
      def scrub(value, depth = 0, parents = {}.compare_by_identity)
        case value
        when String then text(value)
        when Symbol then text(value.to_s)
        when Float then value.finite? ? value : value.to_s
        when Numeric, true, false, nil then value
        when Hash, Array
          return "[not shown]" if depth > 24 || parents.key?(value)

          parents[value] = true
          result = value.is_a?(Array) ? value.map { |v| scrub(v, depth + 1, parents) } : hash(value, depth, parents)
          parents.delete(value)
          result
        when Exception then text("#{value.class}: #{value.message}")
        when Time then value.to_s
        else value.class.name
        end
      end

      private

      def hash(source, depth, parents)
        # A captured variable: { name: "password", type: "String", value: "..." }
        name = source[:name] || source["name"]
        if name.is_a?(String) && SECRET_NAME.match?(name) && (source.key?(:value) || source.key?("value"))
          return { name: name, type: source[:type] || source["type"], value: HIDDEN }
        end

        source.to_h do |key, item|
          secret = !item.nil? && SECRET_NAME.match?(key.to_s)
          [key, secret ? HIDDEN : scrub(item, depth + 1, parents)]
        end
      end
    end
  end
end
