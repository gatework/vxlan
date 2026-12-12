# frozen_string_literal: true

require_relative "../safe_inspection"

module Vxlan
  module CLI
    # 可选传输适配器；只由联网采集使用，解析库不引用 net-connector。
    class Connector
      include SafeInspection

      # 固定设备与接入选项，不在构造时建立会话。
      def initialize(device, settings)
        host = device.fetch("host")
        raise ArgumentError, "Connector host differs from selected device" unless settings.fetch(:host, host) == host

        # 复制接入文本和挑战列表，保留传输、日志及事件回调对象的身份。
        @settings = settings.merge(host: host).transform_values do |value|
          case value
          when String, Array then value.dup.freeze
          else value
          end
        end.freeze
      end

      # 向 Collector 声明已知平台，不把品牌猜测当作型号识别。
      def platform = :cisco_nxos

      # 连接器拥有原生会话；CtxDriver 仅借用，不负责关闭或重连。
      def open
        Net::Connector.open(:cisco_nxos, **@settings) do |native|
          native.with_operation(:vxlan) { yield native }
        end
      end
    end
  end
end
