# frozen_string_literal: true

module Vxlan
  # 连接器仅用于采集和交互式变更，纯解析安装无需加载它。
  module Dependencies
    NET_CONNECTOR = [ ">= 0.21.0", "< 0.23" ].freeze
  end
end
