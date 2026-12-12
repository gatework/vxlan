# frozen_string_literal: true

require_relative "../change_plan"

module Vxlan
  class ChangePlan
    # 仅为空 SVI 补齐同业务网关，不替换已有地址或租户身份。
    class SviGateway < ChangePlan
      KIND = "svi_gateway_add"
      FIELDS = [ *ChangePlan::FIELDS, "vrf", "address" ].freeze

      private

      def validate_parameters!
        super
        validate_gateway!
      end

      def render
        [ [ "configure terminal", "interface #{svi_name}", "  ip address #{@change['address']}", "end" ],
          [ "configure terminal", "interface #{svi_name}", "  no ip address #{@change['address']}", "end" ] ]
      end

      def eligible_state?(config)
        svi = mapped_svi(config)
        svi && gateway_context?(config) && svi["addresses"] == []
      end

      def target_state?(config)
        gateway_context?(config) && config.dig("interfaces", svi_name, "addresses") == [ @change["address"] ]
      end

      def remove_changed_fields!(context)
        context.dig("interfaces", svi_name)&.delete("addresses")
      end
    end
  end
end
