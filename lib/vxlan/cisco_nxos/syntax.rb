# frozen_string_literal: true

module Vxlan
  module CiscoNxos
    module Syntax
      # 仅设备输入值无效时使用。公共来源跟踪器按 ArgumentError 记录最内层出错行。
      class InvalidValue < ArgumentError; end

      # 仅包装公共标量转换器，避免把分派、来源捕获或表格解析的程序错误当作设备数据问题。
      def self.parse_value
        yield
      rescue ArgumentError
        raise InvalidValue, "Invalid device value", cause: nil
      end
    end
  end
end
