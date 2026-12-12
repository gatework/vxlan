# frozen_string_literal: true

require "ctx_runner/fingerprint"
require_relative "../safe_inspection"
require_relative "../acl_policy"
require_relative "../change_plan"

module Vxlan
  module Fabric
    # 同一角色内每份 ACL 仅解析一次；服务挂载与全局同名定义分别检查。
    class AclReview
      include SafeInspection

      def initialize(context, configs)
        @context, @configs = context, configs
        @policies = configs.transform_values do |config|
          config.fetch("acls", {}).transform_values { |entries| AclPolicy.resolve(config, entries) }
        end
      end

      def review_service(rows, vni:, service_blocked:)
        %w[in out].each do |direction|
          review_direction(rows, vni: vni, direction: direction, service_blocked: service_blocked)
        end
      end

      # 同名 ACL 即使暂未挂载也报告规则差异，避免补挂时激活不同策略。
      def review_catalog
        definitions, references = {}, {}
        @configs.each do |host, config|
          groups = {}
          config.fetch("acls", {}).each do |name, entries|
            policy = @policies.dig(host, name)
            rules = policy&.rules || AclPolicy.rules(entries)
            (definitions[name] ||= []) << { host: host, entries: entries, semantics: rules, policy: policy&.to_h }
            if policy
              groups.merge!(policy.address_groups)
            elsif rules
              # 未解析依赖仍保留引用；缺定义与空组是不同事实。
              AclPolicy.address_group_references(rules).compact.each do |group|
                members = config.fetch("address_groups", {})[group]
                groups[group] = members&.uniq&.sort
              end
            end
          end
          groups.each { |name, members| (references[name] ||= []) << { host: host, value: members } }
        end
        definitions.sort.each { |name, rows| compare_definitions(name, rows) }
        references.sort.each do |name, rows|
          next unless rows.map { |row| row[:value] }.uniq.size > 1
          @context.finding(code: "fabric_address_group", title: "ACL address group #{name} has different or missing members; compare only services referencing this object and do not copy automatically", evidence: rows)
        end
      end

      private

      def compare_definitions(name, rows)
        if rows.map { |row| row[:semantics] }.uniq.size > 1 || rows.map { |row| row[:policy] }.uniq.size > 1
          @context.finding(code: "fabric_acl_content", title: "Same-name ACL #{name} has different ordered rules or dependencies (including unattached definitions)", evidence: rows)
        end
        unknown = rows.select { |row| row[:policy].nil? }
        return if unknown.empty?
        @context.finding(code: "fabric_acl_dependency", title: "ACL #{name} has unverified dependencies; policy consistency cannot be established (including unattached definitions)", evidence: unknown)
      end

      def review_direction(rows, vni:, direction:, service_blocked:)
        bindings = rows.map { |row| bindings_for(row)&.dig(direction) }.uniq
        return if bindings == [ nil ]
        different_binding = bindings.size > 1
        unless different_binding
          attached_policies = rows.map { |row| @policies.dig(row[:host], bindings.first) }.uniq
          return if attached_policies.size == 1 && attached_policies.first
        end
        code = different_binding ? "fabric_acl_binding" : "fabric_acl_content"
        evidence = attachment_evidence(rows, direction)
        report_differences(evidence, vni: vni, direction: direction, code: code)

        names = bindings.compact
        name = names.first if names.size == 1
        policy, source_entries = verified_source(rows, name: name, direction: direction)
        vrfs = rows.map { |row| row[:svi]&.dig("vrf") }.uniq
        shared_vrf = vrfs.size == 1 && vrfs.first.is_a?(String) && !vrfs.first.empty?
        bindings_known = evidence.none? { |entry| entry[:value].nil? }
        rows.each do |row|
          current_name = bindings_for(row)&.dig(direction)
          next if policy && current_name == name && @policies.dig(row[:host], name) == policy

          item = @context.recommendation(host: row[:host], vni: vni, code: code, title: "Align #{direction} access control", evidence: evidence)
          create = name && !row[:config].fetch("acls", {}).key?(name)
          change = { "kind" => "svi_acl", "vlan" => row[:vlan].to_i, "vni" => vni, "direction" => direction, "acl" => name,
            "entries" => source_entries, "create_acl" => create, "previous_binding" => current_name, "address_groups" => policy&.address_groups }
          if policy && shared_vrf && bindings_known && (plan = ChangePlan.candidate(change, config: row[:config]))
            item[:prerequisites] << "The basis is an ACL attached to this service with matching ordered contents; even if fewer nodes attach it, a majority without an ACL is not grounds for removal. Confirm that the service should uniformly use this ACL."
            @context.propose!(item, plan, service_blocked: service_blocked)
          else
            item[:blockers] << "ACL names, ordered rules, address group members, VRF or current bindings do not establish consistency; choose authoritative rules and complete dependencies. Do not automatically overwrite or remove access control."
            check_shared_bindings(item, row, name: name, direction: direction) if create
          end
        end
      end

      # 未挂载定义也约束一致性，只有实际挂载且已验证的定义可提供原始序号。
      def verified_source(rows, name:, direction:)
        return unless name
        definitions = rows.select { |row| @policies.fetch(row[:host]).key?(name) }
        distinct_policies = definitions.map { |row| @policies.dig(row[:host], name) }.uniq
        return unless distinct_policies.size == 1 && distinct_policies.first
        attached = definitions.select { |row| bindings_for(row)&.dig(direction) == name }
        source = attached.min_by { |row| row[:host] }
        [ distinct_policies.first, source.dig(:config, "acls", name) ] if source
      end

      def bindings_for(row)
        bindings = row[:svi]&.dig("acl_bindings")
        bindings if AclPolicy.valid_bindings?(bindings)
      end

      def attachment_evidence(rows, direction)
        @context.observations(rows) do |row|
          bindings = bindings_for(row)
          next unless bindings
          name = bindings[direction]
          entries = name && row[:config].fetch("acls", {})[name]
          policy = @policies.dig(row[:host], name)
          { acl: name, defined: !entries.nil?, entries: entries, policy_verified: !policy.nil?,
            address_groups: policy&.address_groups, digest: policy && CtxRunner::Fingerprint.call(policy.to_h) }
        end
      end

      def report_differences(evidence, vni:, direction:, code:)
        @context.finding(vni: vni, code: code, title: "#{direction} ACL attachments or ordered rules differ", evidence: evidence)
        undefined = evidence.select { |row| row.dig(:value, :acl) && !row[:value][:defined] }
        @context.finding(vni: vni, code: "fabric_acl_undefined", title: "#{direction} ACL is attached but its local definition is missing", evidence: undefined) if undefined.any?
        unresolved = evidence.select { |row| row.dig(:value, :defined) && !row[:value][:policy_verified] }
        @context.finding(vni: vni, code: "fabric_acl_dependency", title: "#{direction} ACL dependencies are missing, empty or unparsed; policy consistency cannot be established", evidence: unresolved) if unresolved.any?
      end

      def check_shared_bindings(item, row, name:, direction:)
        shared = AclPolicy.bindings(row[:config], name) - [ { "interface" => "Vlan#{row[:vlan]}", "direction" => direction } ]
        return if shared.empty?
        references = shared.map { |binding| "#{binding['interface']} #{binding['direction']}" }.join(", ")
        item[:blockers] << "Creating #{name} would also activate existing references: #{references}. Review policy and rollback for all affected interfaces together; do not execute this as completion of a single SVI."
      end
    end
  end
end
