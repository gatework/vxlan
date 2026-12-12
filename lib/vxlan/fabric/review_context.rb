# frozen_string_literal: true

require_relative "../safe_inspection"

module Vxlan
  module Fabric
    # 每个角色有固定的证据范围，多个检查共享本次调用的输出，不切换审查器的实例状态。
    class ReviewContext
      include SafeInspection

      def initialize(fabric:, documents:, result:, role: nil)
        @fabric, @role, @documents, @result = fabric, role, documents, result
      end

      def for_role(role)
        self.class.new(fabric: @fabric, role: role, documents: @documents, result: @result)
      end

      def device_name(host) = @documents.fetch(host).fetch("target")["name"]

      def observations(rows)
        rows.map { |row| { host: row[:host], name: device_name(row[:host]), vlan: row[:vlan], value: yield(row) } }
      end

      def coverage(vni:, deployed:, not_deployed:, incomplete:)
        @result[:coverage] << { fabric: @fabric, role: @role, vni: vni, deployed: deployed, not_deployed: not_deployed, incomplete: incomplete }
      end

      # 比较结果由本次检查直接返回，避免通过其他检查是否写入发现来判断冲突。
      def compare(rows, vni:, code:, title:, &value)
        return false if rows.size < 2
        evidence = observations(rows, &value)
        return false unless evidence.map { |row| row[:value] }.uniq.size > 1
        finding(vni: vni, code: code, title: title, evidence: evidence)
        true
      end

      def finding(code:, title:, evidence:, vni: nil)
        @result[:findings] << { fabric: @fabric, role: @role, vni: vni, code: code, title: title, evidence: evidence }
      end

      # 所有建议初始为待决项，只有通过类型化变更校验后才能加入命令。
      def recommendation(host:, code:, title:, evidence:, vni: nil)
        item = { code: code, category: "fabric", scope: "#{@fabric} / #{@role} / #{vni ? "VNI #{vni}" : 'role review'}", title: title, status: "blocked", evidence: evidence,
          prerequisites: [ "Applicable only within this Fabric and the same deployed service scope; verify the service access policy and maintenance window.", "Read configuration again before applying; any change makes the plan stale. Confirm each item on each device; do not replay in bulk." ], blockers: [],
          commands: [], rollback: [], verify: [ "show running-config", "show nve vni", "show ip interface brief vrf all" ],
          impact: "Changing a gateway or ACL may affect reachability and service isolation; service acceptance is still required after configuration readback passes.", expected: "Gateways and access control are consistent for the shared service; permitted and denied traffic match the design.", references: [] }
        (@result[:device_items][host] ||= []) << item
        item
      end

      # 类型化增量才可导出可交互执行的计划，冲突项只有证据和待确认信息。
      def propose!(item, plan, service_blocked:)
        if service_blocked
          item[:blockers] << "Service-bearing associations or replication/routing declarations conflict for a shared service; resolve these prerequisites before generating gateway or ACL changes."
          return
        end
        item.merge!(status: "candidate", change: plan.to_h, commands: plan.commands, rollback: plan.rollback)
      end
    end
  end
end
