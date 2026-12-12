# frozen_string_literal: true

module Vxlan
  # 调试输出只展示对象类型。显式导出仍由各领域对象自己的 to_h 控制。
  module SafeInspection
    def inspect = "#<#{self.class.name}>"
    def to_s = inspect
    def pretty_print(printer) = printer.text(inspect)
  end
end
