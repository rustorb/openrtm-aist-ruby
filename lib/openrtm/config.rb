# frozen_string_literal: true

module OpenRTM
  # Configuration parameters cross librtmc as strings; a bound parameter
  # takes the Ruby type of its default value.
  module Config
    TRUE_WORDS = %w[true yes on 1].freeze

    module_function

    def to_param(value)
      case value
      when Array then value.map { |v| to_param(v) }.join(",")
      else value.to_s
      end
    end

    # The string value as the type of default (raises ArgumentError when it
    # does not convert).
    def convert(value, default)
      case default
      when Integer then Integer(value.strip, 10)
      when Float then Float(value.strip)
      when true, false then TRUE_WORDS.include?(value.strip.downcase)
      when Symbol then value.strip.to_sym
      when Array then value.split(",").map { |v| convert(v.strip, default.first || "") }
      else value
      end
    end
  end
end
