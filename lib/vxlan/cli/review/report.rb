# frozen_string_literal: true

require "json"

module Vxlan
  module CLI
    class Review
      # 只负责设备与批次报告的呈现。输入来自本次审查，不读写发布器状态。
      module Report
        module_function

        # 采集和离线审查共用稳定名称，保留 IPv6 地址并避免设备名成为路径。
        def target_basename(device)
          name = device.fetch("name").gsub(/[^A-Za-z0-9_.-]/, "_").sub(/\A\./, "_")[0, 100]
          "#{name}-#{device.fetch('host').gsub(/[^A-Za-z0-9_.-]/, '_')}"
        end

        # 默认只输出诊断和核查步骤；命令和动作只在 --scripts 时保留。
        def diagnostics(advice)
          advice.merge(items: advice[:items].map { |item| item.except(:change, :template).merge(commands: [], rollback: []) })
        end

        # 每项包含作用域、条件、命令及注释化回退，不将多项当成原子变更。
        def script_text(items)
          lines = [ "! Candidate configuration, not executed; review the matching devices/*.txt first. Do not paste the entire batch.", "! apply reads only the explicitly selected item from plan.json; it does not execute this cfg file." ]
          items.each do |item|
            lines.concat([ "", "! #{item[:scope]} / #{item[:title]}", "! Plan item: #{item[:plan_id] || 'Review draft only; interactive execution unsupported'}" ])
            lines.concat(item[:prerequisites].map { |condition| "! Prerequisite: #{condition}" })
            lines.concat(item[:commands])
            lines << "! Conditional rollback (not executed automatically): "
            lines.concat(item[:rollback].map { |command| "! #{command}" })
            lines << "! Verification: #{item[:verify].join(' ; ')}"
          end
          lines.join("\n") + "\n"
        end

        # 文本按设备、证据、问题、动作顺序组织，完整跨设备证据位于聚合计划。
        def device_text(entry, document)
          advice, device = entry.values_at(:advice, :target)
          lines = [ "Device: #{device['name']} (#{device['host']})", "Mode: diagnostics and planning; no device configuration executed", "Evidence time: #{advice[:observed_at] || 'unknown'}", "Source: #{entry[:source]}", "Source file SHA256: #{entry[:source_sha256]}",
            "Recommendations: #{entry[:counts]}", "Command file: #{entry[:script] || 'not generated'}", "Command SHA256: #{entry[:script_sha256] || 'none'}", "Plan file: plan.json; interactive plan items: #{entry[:plans].size} items", "" ]
          lines << "Collection status: #{document['status']}" if document["status"]
          configuration_time = document.dig("snapshot", "observations", "configuration", "evidence", 0, "observed_at")
          lines << "Configuration evidence time: #{configuration_time}" if configuration_time
          lines << "No current rules matched; this does not establish network health." if advice[:items].empty?
          advice[:items].each_with_index do |item, index|
            lines.concat([ "", "#{index + 1}. #{item[:scope]} — #{item[:title]}", "Status: #{item[:status]}; rule: #{item[:code]}", "Impact: #{item[:impact]}" ])
            evidence = item[:category] == "fabric" ? Array(item[:evidence]).select { |row| row[:host] == device["host"] } : item[:evidence]
            lines.concat([ "Local evidence: ", JSON.pretty_generate(evidence, max_nesting: 128) ])
            lines << "Cross-device comparison: summary.txt; full raw comparison: audits / fabric in plan.json." if item[:category] == "fabric"
            if item[:plan_id]
              lines << "Interactive plan item: #{item[:plan_id]}"
              lines << "Run in the batch directory: vxlan apply --plan plan.json --item #{item[:plan_id]}"
            end
            { prerequisites: "Prerequisites", blockers: "Unresolved information", commands: "Candidate configuration (not executed)", rollback: "Conditional rollback", verify: "Read-only verification", template: "Incomplete template (not executable)" }.each do |key, title|
              values = item[key] || []
              lines.concat([ "#{title}: ", *values.map { |value| "  #{value}" } ]) if values.any?
            end
            lines << "Acceptance: #{item[:expected]}" if item[:expected]
            lines << "Command reference: #{item[:references].join(' ')}" if item[:references]&.any?
          end
          lines.join("\n") + "\n"
        end

        # 总览先给计数和入口，再给跨设备差异，详细命令只在设备报告/脚本中展示。
        def summary_text(summary, fabric_text:)
          entries, counts = summary.values_at(:reports, :counts)
          active = entries.count { |entry| entry[:counts].values.sum.positive? }
          lines = [ "VXLAN diagnostics and configuration recommendations; mode: review; no device changes executed.", "Report completion status is authoritative in summary.json.", "Devices: #{entries.size} devices; with recommendations #{active} devices; no rules matched #{entries.size - active} devices (does not establish health).",
            "Recommendations: unresolved #{counts['blocked']}, candidates #{counts['candidate']}, investigations #{counts['investigate']}; aggregated Fabric differences #{summary[:fabric_findings]} items.",
            "Plan: #{entries.sum { |entry| entry[:plans].size }} changes available for interactive execution; #{entries.count { |entry| entry[:script] }} candidate scripts. Candidate counts differ from executable plan counts.",
            "Read in order: summary.txt -> devices/<device>.txt -> scripts/<device>.cfg -> the selected plan item in plan.json.",
            "evidence/ stores collection evidence used by the program; routine review does not require opening it. devices/ contains readable diagnostics only.",
            "plan.json.sha256 verifies the aggregate plan; events.jsonl records this offline review, not device sessions or execution receipts.", "Applying requires selecting one --item, interactive confirmation, configuration readback and fingerprint verification; there is no automatic bulk execution.", "" ]
          entries.sort_by { |entry| [ entry[:counts].values.sum.positive? ? 0 : 1, entry[:target]["name"].to_s ] }.each do |entry|
            lines.concat([ "#{entry[:target]['host']} #{entry[:target]['name']} unresolved=#{entry[:counts].fetch('blocked', 0)} candidates=#{entry[:counts].fetch('candidate', 0)} investigations=#{entry[:counts].fetch('investigate', 0)}",
              "  Device report: #{entry[:report]}", "  Command file: #{entry[:script] || 'not generated'}; executable plans: #{entry[:plans].size} items" ])
          end
          lines.concat([ "", fabric_text ]) if fabric_text
          lines.join("\n") + "\n"
        end
      end
    end
  end
end
