# frozen_string_literal: true

require_relative "../safe_inspection"
require_relative "../service/mapping"
require_relative "../change_plan"

module Vxlan
  module Fabric
    # 网关和缺失映射均需核对同一 Fabric 内的网段占用。
    class GatewayReview
      include SafeInspection

      def initialize(context, subnets:)
        @context, @subnets = context, subnets
      end

      # 已有 NVE/EVPN 的缺映射业务单独推导，不把不完整关联当作从未部署。
      def review_missing_mappings(rows, vni:)
        rows.select { |row| row[:missing] == [ "VLAN" ] }.each do |row|
          evidence = @context.observations(rows) { |peer| { missing: peer[:missing], gateway: peer[:svi]&.fetch("addresses", []), vrf: peer[:svi]&.dig("vrf") } }
          item = @context.recommendation(host: row[:host], vni: vni, code: "fabric_vlan_mapping_missing", title: "Complete the VLAN/VNI association for an existing service", evidence: evidence)
          plan = Service::Mapping.infer(vni, row, rows)
          change = plan&.to_h
          conflicts = change ? @subnets.conflicts(change, except: [ row[:host], "Vlan#{change['vlan']}" ]) : []
          if conflicts.any?
            item[:evidence].concat(conflicts)
            item[:blockers] << "Subnets overlap across SVIs/VNIs within the same VRF; adding a mapping must not extend the conflict: #{conflicts.map { |entry| "#{entry[:name]} #{entry[:interface]}" }.join(', ')}"
            plan = nil
          end
          if plan
            local_svi = row[:config].fetch("interfaces").fetch("Vlan#{change['vlan']}")
            item[:evidence] = evidence.map do |entry|
              entry[:host] == row[:host] ? entry.merge(vlan: change["vlan"].to_s, value: { missing: [ "VLAN/VNI mapping" ], gateway: local_svi["addresses"], vrf: local_svi["vrf"] }) : entry
            end
            item[:impact] = "Attaching an existing VLAN to an existing VXLAN service may immediately extend the broadcast domain; no VLAN is created and gateways and ACLs are unchanged."
            item[:prerequisites] << "The unmapped local VLAN's gateway, VRF, Anycast identity and ACL match a complete peer, and NVE/EVPN already match; confirm that this service should be attached locally."
            item[:expected] = "Local VLAN/VNI association is complete, VNI state meets expectations, existing gateway and ACL remain unchanged, and service acceptance passes."
            item[:resolves] = [ { code: "nve_l2_without_vlan", vni: vni } ]
            @context.propose!(item, plan, service_blocked: false)
          else
            item[:blockers] << "No unique and complete service correspondence exists; compare the local unmapped VLAN, gateway, VRF and ACL with peer configuration. Do not infer VLAN from VNI numbers."
          end
        end
      end

      # 网关不一致与地址迁移分开；未知目标不做替换，仅允许无冲突的缺失地址补齐。
      def review_gateway(rows, vni:, service_blocked:)
        values = rows.map { |row| row[:svi]&.dig("addresses")&.sort }.uniq
        return if values.size == 1
        evidence = @context.observations(rows) { |row| row[:svi]&.dig("addresses") }
        @context.finding(vni: vni, code: "fabric_gateway", title: "Gateway addresses differ for the same service", evidence: evidence)
        configured = values.compact.reject(&:empty?)
        expected = configured.first if configured.size == 1
        address = expected.first if expected&.size == 1
        consistent = !values.include?(nil) && shared_gateway_identity?(rows)
        rows.each do |row|
          next if expected && row[:svi]&.dig("addresses")&.sort == expected
          change = { "kind" => "svi_gateway_add", "vlan" => row[:vlan].to_i, "vni" => vni, "vrf" => row[:svi]&.dig("vrf"), "address" => address }
          conflicts = address ? @subnets.conflicts(change) : []
          item = @context.recommendation(host: row[:host], vni: vni, code: "fabric_gateway", title: "Gateway addresses must be consistent", evidence: evidence + conflicts)
          if conflicts.empty? && consistent && address &&
              (plan = ChangePlan.candidate(change, config: row[:config]))
            @context.propose!(item, plan, service_blocked: service_blocked)
          else
            item[:blockers] << "An existing address, cross-SVI/VNI subnet conflict, inconsistent VRF/Anycast mode/MAC, or lack of a unique gateway prevents this change; confirm the migration design first. Do not add duplicate gateways."
            item[:blockers] << "Conflicting interfaces in the Fabric: #{conflicts.map { |conflict| "#{conflict[:name]} #{conflict[:interface]}" }.join(', ')}" if conflicts.any?
          end
        end
      end

      private

      def shared_gateway_identity?(rows)
        identities = rows.map { |row| [ row[:svi]&.dig("vrf"), row[:svi]&.dig("anycast"), row[:config]["anycast_mac"] ] }.uniq
        return false unless identities.size == 1
        vrf, anycast, mac = identities.first
        anycast == true && vrf.is_a?(String) && !vrf.empty? && mac.is_a?(String) && !mac.empty?
      end
    end
  end
end
