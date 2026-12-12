# frozen_string_literal: true

require "digest"
require "json"
require "time"
require "ctx_runner/evidence"
require "ctx_runner/fingerprint"
require_relative "../safe_inspection"
require_relative "../fabric/review"
require_relative "../recommendations"
require_relative "../change_plan"
require_relative "review/report"
require_relative "review/fabric"

module Vxlan
  module CLI
    # 一个发布器对应一个批次。设备交付可以并发，只有收尾时才保存已完成的审查摘要。
    class ReviewPublisher
      include SafeInspection

      attr_reader :summary, :text

      def initialize(store:, scripts:)
        @store, @scripts = store, scripts
      end

      # 证据和比较只在本次调用内流转，避免把前一次审查的差异带入独立报告。
      def build_review(sources, policy: nil, standalone: true)
        documents = sources.map { |entry| entry.fetch(2) }
        audit = policy && Vxlan::Fabric::Review.new(documents, policy).call
        fabric_text = Review::Fabric.fabric_text(audit, documents) if audit
        entries = sources.map do |path, body, document, local_advice|
          device = document.fetch("target")
          additions = audit&.dig(:device_items, device.fetch("host"))
          advice = Recommendations.combine(local_advice || Recommendations.new(document).call, additions)
          write_review(document, basename: Review::Report.target_basename(device), source: path,
            source_sha256: Digest::SHA256.hexdigest(body), advice: advice)
        end
        finish_review(entries, source_batch: File.dirname(sources.first.fetch(0), 2), standalone: standalone,
          audit: audit, fabric_text: fabric_text)
      end

      # 配置和回退集中于每设备一份 cfg，有限类型动作汇总到批次计划。
      def write_review(document, basename:, source:, source_sha256:, advice: nil)
        raise ArgumentError, "Invalid report name" unless basename.match?(/\A[A-Za-z0-9_.-]+\z/)
        advice ||= Recommendations.new(document).call
        advice = @scripts ? advice.merge(items: advice.fetch(:items).map(&:dup)) : Review::Report.diagnostics(advice)
        entry = { target: advice[:target], counts: advice[:counts], basename: basename, report: "devices/#{basename}.txt", source: source,
          source_sha256: source_sha256, script: nil, script_sha256: nil, plans: [], changes: {},
          advice: advice.merge(source: source, source_sha256: source_sha256) }
        publish_candidates(entry, document) if @scripts
        @store.prepare_directory(File.join(@store.directory, "devices"))
        @store.publish(entry[:report], Review::Report.device_text(entry, document))
        entry
      end

      # JSON 状态最后提交，中途失败保留未完成检查点和已经发布的事实。
      def finish_review(entries, source_batch:, standalone: true, audit: nil, fabric_text: nil)
        counts = entries.each_with_object(Hash.new(0)) { |entry, total| entry[:counts].each { |key, count| total[key] += count } }
        public_entries = entries.map { |entry| entry.except(:advice, :changes) }
        summary = { schema_version: CtxRunner::Evidence::VERSION, kind: "review", layout_version: 3, mode: "review", status: "incomplete", review_only: true, devices: entries.size, counts: counts, source_batch: source_batch,
          reports: public_entries, plan: "plan.json", plan_sha256: nil, fabric_findings: audit ? audit.fetch(:findings).size : 0 }
        @store.checkpoint("summary.json", summary) if standalone
        summary[:plan_sha256] = publish_plan(entries, public_entries, audit: audit)
        publish_events(public_entries)
        text = Review::Report.summary_text(summary, fabric_text: fabric_text)
        completed = summary.merge(status: "complete")
        if standalone
          @store.publish("summary.txt", text)
          @store.finalize("summary.json", completed, checkpoint: summary)
        end
        @text = text
        @summary = completed
      end

      private

      def publish_candidates(entry, document)
        items = entry.fetch(:advice).fetch(:items)
        candidates = items.select { |item| item[:status] == "candidate" }
        return if candidates.empty?
        config = Config::Evidence.complete_record(document)
        append_changes(entry, document, candidates, config: config) if config
        drafts = candidates.select { |item| item[:commands].any? }
        return if drafts.empty?
        script = Review::Report.script_text(drafts)
        entry[:script] = "scripts/#{entry[:basename]}.cfg"
        entry[:script_sha256] = Digest::SHA256.hexdigest(script)
        @store.prepare_directory(File.join(@store.directory, "scripts"))
        @store.publish(entry[:script], script)
      end

      # 只有通过类型化前提校验的草稿才有计划 ID，每台设备只计算一次配置指纹。
      def append_changes(entry, document, candidates, config:)
        config_sha256 = nil
        candidates.each do |item|
          next unless item[:change]
          plan = ChangePlan.candidate(item[:change], config: config)
          next unless plan
          change = plan.to_h
          id = [ entry[:basename], change["kind"], "vlan#{change['vlan']}", change["direction"], CtxRunner::Fingerprint.call(change)[0, 12] ].compact.join("--")
          config_sha256 ||= CtxRunner::Fingerprint.call(config)
          entry[:changes][id] = { schema_version: CtxRunner::Evidence::VERSION, kind: "change", platform: "cisco_nxos", target: document.fetch("target"), expected_config_sha256: config_sha256,
            source: entry[:source], source_sha256: entry[:source_sha256], change: change, commands: plan.commands, rollback: plan.rollback,
            scope: item[:scope], title: item[:title], prerequisites: item[:prerequisites], impact: item[:impact], verify: item[:verify] }
          item[:plan_id] = id
          entry[:plans] << id
        end
      end

      def publish_plan(entries, public_entries, audit:)
        plan = { schema_version: CtxRunner::Evidence::VERSION, kind: "change_plan", platform: "cisco_nxos", mode: "review", devices: public_entries, audits: entries.map { |entry| entry[:advice] },
          changes: entries.each_with_object({}) { |entry, all| all.merge!(entry[:changes]) }, fabric: audit&.except(:device_items) }
        body = JSON.pretty_generate(plan, max_nesting: 128) + "\n"
        digest = Digest::SHA256.hexdigest(body)
        @store.publish("plan.json", body)
        @store.publish("plan.json.sha256", digest + "\n")
        digest
      end

      def publish_events(entries)
        events = entries.map do |entry|
          JSON.generate(event: "device_reviewed", reviewed_at: Time.now.utc.iso8601(6), host: entry[:target]["host"], source_sha256: entry[:source_sha256],
            counts: entry[:counts], report: entry[:report], script: entry[:script], executed: false)
        end
        @store.publish("events.jsonl", events.join("\n") + (events.empty? ? "" : "\n"))
      end
    end
  end
end
