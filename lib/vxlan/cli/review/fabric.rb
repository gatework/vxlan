# frozen_string_literal: true

require "json"
require "ctx_runner/fingerprint"

module Vxlan
  module CLI
    class Review
      # Fabric 文本只呈现已有发现，不重新计算基线或混入下发决策。
      module Fabric
        extend self

        # 同一角色的覆盖信息和设备名称各建一次索引，后续分组保持原始证据顺序。
        def fabric_text(audit, documents)
          names = documents.to_h do |document|
            device = document.fetch("target")
            [ device.fetch("host"), device["name"] ]
          end
          lines = [ "Fabric shared-service consistency", "Scope: compare shared VNIs within explicit Fabrics and roles; compare Leaf and Border separately, and check Spine for service-bearing configuration.", "Deployment facts combine VLAN/NVE/EVPN evidence; incomplete deployment does not mean absence. Deployment scope differences are retained.", "ACL comparison includes ordered rules and dependencies; a majority without an ACL is not grounds for removal.", "" ]
          lines.concat(coverage_lines(audit, names)) if audit[:inventory]
          audit[:findings].each_with_index do |finding, index|
            lines << "#{index + 1}. #{finding[:fabric]} / #{finding[:role] || 'entire Fabric'} / #{finding[:vni] ? "VNI #{finding[:vni]}" : 'shared policy'}: #{finding[:title]}"
          end
          audit[:findings].each_with_index do |finding, index|
            lines.concat([ "", "[#{index + 1}] #{finding[:fabric]} / #{finding[:role] || 'entire Fabric'} / #{finding[:vni] || 'shared policy'} — #{finding[:title]}", "Rule: #{finding[:code]}" ])
            lines.concat(evidence_lines(finding, names))
          end
          lines.join("\n") + "\n"
        end

        private

        def coverage_lines(audit, names)
          inventory = audit.fetch(:inventory)
          coverage = audit.fetch(:coverage).group_by { |entry| [ entry[:fabric], entry[:role] ] }
          lines = [ "Coverage: included #{inventory[:assigned].size} devices; excluded #{inventory[:unassigned].size} devices; missing evidence #{inventory[:missing].size} devices." ]
          inventory[:groups].each do |fabric, roles|
            lines << "#{fabric}: Leaf #{roles['leaves'].size} / Border #{roles['borders'].size} / Spine #{roles['spines'].size}"
            %w[leaves borders].each do |role|
              services = coverage.fetch([ fabric, role ], [])
              partial = services.select { |entry| entry[:incomplete].any? }
              lines << "  #{role}: deployed services #{services.size}, services shared across devices #{services.count { |entry| entry[:deployed].size >= 2 }}, incomplete associations #{partial.size}."
              partial.each { |entry| lines << "    VNI #{entry[:vni]} missing: #{entry[:incomplete].map { |host| names[host] || host }.join(', ')}" }
            end
          end
          lines << ""
        end

        def evidence_lines(finding, names)
          evidence = finding[:evidence]
          return address_group_lines(evidence, names) if finding[:code] == "fabric_address_group"
          return [ JSON.pretty_generate(evidence, max_nesting: 128) ] unless evidence.is_a?(Array) && evidence.all? { |row| row.is_a?(Hash) }

          lines = []
          grouped = evidence.group_by { |row| [ row[:vlan] || row[:interface] || "shared", row_value(row) ] }
          grouped.each do |(vlan, value), members|
            devices = members.map { |row| row[:name] || names[row[:host]] || row[:host] }
            lines.concat([ "  VLAN/interface #{vlan}: #{value}", "    #{devices.join(', ')}" ])
          end
          return lines unless evidence.any? { |row| row.key?(:semantics) }

          evidence.group_by { |row| row[:semantics] }.each_with_index do |(rules, members), variant|
            lines << "  Rule version #{variant + 1}: #{device_names(members, names)}"
            lines.concat(rules ? rules.map { |rule| "    #{rule['action']} #{rule['expression']}" } : [ "    Rules unverified" ])
          end
          lines
        end

        def address_group_lines(evidence, names)
          defined = evidence.filter_map { |row| row[:value] }
          common = defined.reduce(:&) || []
          lines = [ "  Members common to defined versions (not an approved baseline): #{common.empty? ? 'none' : common.join(', ')}" ]
          evidence.group_by { |row| row[:value] }.each do |members, rows|
            lines << "  #{device_names(rows, names)}"
            if members
              extra = members - common
              lines << "    #{members.size} members; outside the common set: #{extra.empty? ? 'none' : extra.join(', ')}"
            else
              lines << "    No definition provided or object evidence not collected"
            end
          end
          lines
        end

        def device_names(rows, names)
          rows.map { |row| names[row[:host]] || row[:host] }.join(", ")
        end

        def row_value(row)
          if row.key?(:semantics)
            return "Rules unverified" unless row[:semantics]
            policy = row[:policy] ? "Rule and dependency version #{CtxRunner::Fingerprint.call(row[:policy])[0, 12]}" : "Dependencies unverified"
            return "#{row[:entries].size} rules, #{policy}"
          end
          value = row.fetch(:value) { row.except(:host, :name, :vlan, :entries, :semantics) }
          display_fabric_value(value.is_a?(Hash) ? value.except(:entries) : value)
        end

        # 机器字段转换为运维读法，显式保留缺失和未知。
        def display_fabric_value(value)
          if value.is_a?(Hash) && value.key?(:acl)
            return "No ACL attached" unless value[:acl]
            return "#{value[:acl]}; local definition missing" unless value[:defined]
            return "#{value[:acl]}; defined, but dependencies unverified" unless value[:policy_verified]
            "#{value[:acl]}; defined, version #{value[:digest].to_s[0, 12]}"
          elsif value.is_a?(Array)
            value.empty? ? "No address configured" : value.join(", ")
          elsif value.nil?
            "not provided"
          elsif value.is_a?(Hash)
            JSON.generate(value)
          else
            value.to_s
          end
        end
      end
    end
  end
end
