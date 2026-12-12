# frozen_string_literal: true

require "ipaddr"
require_relative "../safe_inspection"
require_relative "../subnet_index"

module Vxlan
  module Fabric
    # 同一 Fabric 内共享设备索引，角色范围不限制跨 VNI 网段冲突检查。
    class SubnetReview
      include SafeInspection

      def initialize(context, configs)
        @context, @configs = context, configs
        @subnet_indexes = {}
      end

      # 目标机没有重复地址还不够；其他 Leaf 的跨 VNI 重叠同样阻止扩散网关。
      def conflicts(change, except: nil)
        @configs.flat_map do |host, config|
          index = (@subnet_indexes[host] ||= SubnetIndex.new(config))
          excluded = except&.first == host ? except.last : nil
          index.conflicts(address: change["address"], vrf: change["vrf"], vni: change["vni"], except_interface: excluded).map do |entry|
            { host: host, name: @context.device_name(host), **entry }
          end
        end
      end

      # 同 VRF 内按规范网段区间扫描，保留跨 VNI 的包含关系；同网段多台证据先合并。
      def call
        subnets = Hash.new { |hash, key| hash[key] = [] }
        @configs.each do |host, config|
          config.fetch("interfaces", {}).each do |name, svi|
            next unless name.match?(/\AVlan\d+\z/) && svi["anycast"]
            vni = config.fetch("vlan_vnis", {})[name.delete_prefix("Vlan")]
            next unless vni
            svi.fetch("addresses", []).each do |address|
              network = IPAddr.new(address)
              subnets[[ svi["vrf"], network.ipv4?, network.to_i, network.to_range.last.to_i ]] << { host: host, interface: name, vni: vni, address: address }
            end
          end
        end
        subnets.group_by { |(vrf, ipv4, _start, _finish), _rows| [ vrf, ipv4 ] }.each do |(vrf, _ipv4), networks|
          active = []
          networks.sort_by { |(key, _rows)| key[2] }.each do |key, rows|
            active.reject! { |other_key, _other_rows| other_key[3] < key[2] }
            conflicts = active.filter_map do |_other_key, other_rows|
              combined = other_rows + rows
              combined if combined.map { |row| row[:vni] }.uniq.size > 1
            end
            conflicts << rows if rows.map { |row| row[:vni] }.uniq.size > 1
            conflicts.each do |evidence|
              @context.finding(code: "fabric_subnet_vni_conflict", title: "VRF #{vrf} has overlapping subnets across different VNIs; verify the migration or isolation design", evidence: evidence)
            end
            active << [ key, rows ]
          end
        end
      end
    end
  end
end
