# frozen_string_literal: true

require "ctx_parser/immutable"
require "ctx_runner/evidence"
require_relative "../safe_inspection"
require_relative "../config/evidence"
require_relative "../service/catalog"
require_relative "scope"
require_relative "review_context"
require_relative "subnet_review"
require_relative "gateway_review"
require_relative "acl_review"

module Vxlan
  module Fabric
    # 显式 Fabric 边界内比较已部署业务；设备角色和部署范围不由多数票推导。
    class Review
      include SafeInspection

      # 比较范围由业务策略统一验证，审查器只负责组织规则与建议。
      def initialize(documents, policy)
        @documents = documents.to_h { |document| [ document.fetch("target").fetch("host"), document ] }
        raise ArgumentError, "Duplicate device identity" unless @documents.size == documents.size
        @scope = Scope.new(policy)
      end

      # 每次调用重新读取输入和构建索引，导出独立结果，避免之前的证据随输入变化。
      def call
        inventory = @scope.coverage(@documents.keys)
        result = { schema_version: CtxRunner::Evidence::VERSION, kind: "fabric_review", scope: "same_role_same_deployed_vni", inventory: inventory, findings: [], device_items: {}, coverage: [] }
        if inventory[:unassigned].any?
          context = ReviewContext.new(fabric: "unassigned", documents: @documents, result: result)
          context.finding(code: "fabric_scope_unassigned", title: "Collected devices are outside the Fabric policy and are not covered by cross-device review", evidence: inventory[:unassigned])
        end
        @scope.groups.each do |fabric, group|
          context = ReviewContext.new(fabric: fabric, documents: @documents, result: result)
          review_fabric(context, group)
        end
        CtxParser::Immutable.copy(result)
      end

      private

      def review_fabric(context, group)
        configs = group.values.flatten.to_h { |host| [ host, Config::Evidence.complete_record(@documents[host]) ] }
        unknown = configs.select { |_host, config| config.nil? }.keys
        if unknown.any?
          context.finding(code: "fabric_evidence_incomplete", title: "Member configuration evidence is incomplete; change inference stopped for this Fabric", evidence: unknown)
        else
          subnets = SubnetReview.new(context, configs)
          %w[leaves borders].each do |role|
            hosts = group.fetch(role)
            review_group(context.for_role(role), configs.slice(*hosts), subnets: subnets) if hosts.any?
          end
        end

        # 已观察到的本机角色冲突不依赖其他成员，仍要阻止本机草稿。
        review_spines(context.for_role("spines"), configs.slice(*group.fetch("spines")).compact)
        subnets&.call
      end

      # 比较同角色已部署的业务。缺少映射时没有可定位的 SVI，仍保留承载差异。
      def review_group(context, configs, subnets:)
        gateways = GatewayReview.new(context, subnets: subnets)
        acls = AclReview.new(context, configs)
        Service::Catalog.new(configs).services.sort.each do |vni, rows|
          deployed = rows.map { |row| row[:host] }.uniq
          incomplete = rows.select { |row| row[:missing].any? }
          context.coverage(vni: vni, deployed: deployed, not_deployed: configs.keys - deployed, incomplete: incomplete.map { |row| row[:host] }.uniq)
          conflicts = rows.select { |row| row[:layer_conflict] }
          if conflicts.any?
            context.finding(vni: vni, code: "fabric_vni_layer_conflict", title: "The same VNI has conflicting L2 and L3 declarations",
              evidence: context.observations(conflicts) { "L2/L3" })
          end
          if incomplete.any?
            context.finding(vni: vni, code: "fabric_service_incomplete", title: "Service deployment has started, but VLAN/NVE/EVPN associations are incomplete",
              evidence: context.observations(incomplete) { |row| { missing: row[:missing] } })
            gateways.review_missing_mappings(rows, vni: vni)
          end
          if deployed.size != rows.size
            context.finding(vni: vni, code: "fabric_vlan_mapping_ambiguous", title: "One Leaf maps multiple VLANs to the same VNI",
              evidence: rows.map { |row| row.slice(:host, :vlan) })
            next
          end
          next if rows.size < 2
          transport_conflict = review_transport(context, rows, vni: vni)
          service_blocked = incomplete.any? || conflicts.any? || transport_conflict
          mapped = rows.select { |row| row[:vlan] }
          next if mapped.size < 2
          context.compare(mapped, vni: vni, code: "fabric_vlan_mapping", title: "Local VLAN IDs differ for the same VNI") { |row| row[:vlan] }
          next unless mapped.any? { |row| row[:svi] && (row[:svi]["anycast"] || row[:svi].fetch("addresses", []).any?) }
          gateways.review_gateway(mapped, vni: vni, service_blocked: service_blocked)
          acls.review_service(mapped, vni: vni, service_blocked: service_blocked)
          %w[vrf anycast mtu shutdown].each do |field|
            context.compare(mapped, vni: vni, code: "fabric_#{field}", title: "Service SVI #{field} differs") { |row| row[:svi]&.dig(field) }
          end
          context.compare(mapped, vni: vni, code: "fabric_anycast_mac", title: "Anycast gateway MACs differ") { |row| row[:config]["anycast_mac"] }
        end
        acls.review_catalog
      end

      # 每项都要执行，首个差异不能短路其他承载和路由检查。
      def review_transport(context, rows, vni:)
        replication = context.compare(rows, vni: vni, code: "fabric_replication", title: "NVE replication modes or multicast group declarations differ") do |row|
          Service::Catalog.nve_member(row[:config], row[:nve])&.slice("replication", "multicast_group")
        end
        arp = context.compare(rows, vni: vni, code: "fabric_arp_suppression", title: "Explicit ARP suppression settings differ") { |row| row[:nve]&.dig("suppress_arp") }
        targets = context.compare(rows, vni: vni, code: "fabric_route_targets", title: "EVPN import/export RT declarations differ; verify routing reachability and isolation") do |row|
          row[:evpn] && Service::Catalog.route_targets(row[:evpn]["route_targets"], asn: row[:config].dig("bgp", "asn"), vni: vni)
        end
        tenants = rows.select { |row| row[:svi]&.dig("vrf") }
        routing = context.compare(tenants, vni: vni, code: "fabric_tenant_routing", title: "Tenant VNIs or route import/export declarations differ for a shared service") do |row|
          Service::Catalog.tenant(row[:config], row[:svi]["vrf"])
        end
        replication || arp || targets || routing
      end

      def review_spines(context, configs)
        configs.each do |host, config|
          services = Service::Catalog.new(host => config).services
          next if services.empty?
          evidence = [ { host: host, value: { role: "spines", l2_vnis: services.keys.sort } } ]
          context.finding(code: "fabric_role_conflict", title: "Declared as Spine but contains L2 service-bearing configuration", evidence: evidence)
          item = context.recommendation(host: host, code: "fabric_role_conflict", title: "Verify whether the Spine should act as a service VTEP", evidence: evidence)
          item[:blockers] << "Confirm the role or migration remnants first; NVE presence does not automatically make a Spine a Leaf. Do not automatically add service configuration or delete NVE."
        end
      end
    end
  end
end
