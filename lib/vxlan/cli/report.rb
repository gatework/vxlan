# frozen_string_literal: true

require_relative "../safe_inspection"
require "digest"
require "json"
require "ctx_runner/report"
require "ctx_runner/evidence"
require "ctx_cli/input"
require_relative "review_publisher"

module Vxlan
  module CLI
    # 宿主按批次保存事实；配置事实可能敏感，目录 0700、文件 0600。
    class Report
      include SafeInspection

      # 私有证据发布由公共业务对象管理；本类只组织领域报告。
      class Error < CtxRunner::Report::Error; end

      def initialize(root, scripts: false)
        @report = CtxRunner::Report.new(root, error_class: Error)
        @publisher = ReviewPublisher.new(store: @report, scripts: scripts)
        @sources, @source_lock = {}, Mutex.new
      end

      def directory = @report.directory
      def recovery_failed? = @report.recovery_failed?
      def write_execution(state) = @report.write_execution(state)

      # 保留宿主的公开入口，格式化与审查发布均通过显式对象调用。
      def self.target_basename(device) = Review::Report.target_basename(device)
      def fabric_text(audit, documents) = Review::Fabric.fabric_text(audit, documents)
      def build_review(sources, policy: nil, standalone: true) = @publisher.build_review(sources, policy: policy, standalone: standalone)

      def write_review(document, basename:, source:, source_sha256:, advice: nil)
        @publisher.write_review(document, basename: basename, source: source, source_sha256: source_sha256, advice: advice)
      end

      def finish_review(entries, source_batch:, standalone: true)
        @publisher.finish_review(entries, source_batch: source_batch, standalone: standalone)
      end

      # 每台完成后立即原子保存，即使批次随后取消仍可读取已完成证据。
      def write(result, snapshot: nil)
        device = result.fetch(:target)
        name = self.class.target_basename(device)
        # 保存状态属于批次宿主；不能让正在发布的文件预先声明自身已保存。
        body = result.except(:report_saved).merge(snapshot: snapshot&.to_h)
        document = CtxRunner::Evidence.wrap(body, kind: "collection")
        # 批次收尾前只写事实和诊断，避免被 Fabric 角色或依赖否决的草稿留在磁盘。
        advice = Review::Report.diagnostics(Recommendations.new(document).call)
        document = document.merge("recommendations" => advice)
        json = JSON.pretty_generate(document, max_nesting: 128) + "\n"
        path = File.join(directory, "evidence", "#{name}.json")
        digest = Digest::SHA256.hexdigest(json)
        @report.prepare_directory(File.join(directory, "evidence"))
        @report.publish("evidence/#{name}.json", json)
        entry = write_review(document, basename: name, source: path, source_sha256: digest, advice: advice)
        @source_lock.synchronize { @sources[path] = digest.freeze }
        entry
      end

      # 仅回读本批已交付的证据，按字面路径和写入时的指纹核对，不扫描同目录其他文件。
      def review_collected_fabric(policy)
        saved = @source_lock.synchronize { @sources.to_a }
        sources = saved.sort.map do |path, digest|
          body = CtxCli::Input.read(path: path)
          raise IOError, "Saved evidence changed before review" unless Digest::SHA256.hexdigest(body) == digest
          [ path, body, JSON.parse(body, max_nesting: 128) ]
        end
        build_review(sources, policy: policy, standalone: false) unless sources.empty?
      end

      # 摘要不嵌入配置事实，只汇总状态与诊断，供终端和自动化共用。
      def finish(results, interrupted: false, requested: [], report_error: nil, execution_error: nil, output_error: nil)
        @report.finish(results, interrupted: interrupted, requested: requested, report_error: report_error,
          execution_error: execution_error, output_error: output_error, review: @publisher.summary) do |summary|
          pending = summary.fetch("pending")
          text = [ "VXLAN evidence: #{summary.fetch('status')}; completed #{summary.fetch('completed')} devices", "Categories: #{summary.fetch('counts')}", "Complete evidence does not establish Fabric health." ]
          text << "Per-device diagnostics: devices/; candidate scripts: scripts/; no candidate configuration was executed."
          text << @publisher.text if @publisher.text
          text << "Batch report status: see summary.json; evidence status in text does not confirm report publication."
          text << "Report error: #{summary['report_error']}" if summary["report_error"]
          text << "Execution error: #{summary['execution_error']}" if summary["execution_error"]
          text << "Progress output error: #{summary['output_error']['error_type']}; device results retained" if summary["output_error"]
          summary.fetch("devices").each do |r|
            saved = r["report_saved"] == true ? "saved" : "persistence unconfirmed"
            text << "#{r['target']['host']}\t#{r['target']['name']}\t#{r['status']}\t#{saved}\t#{r['error']}"
          end
          pending.each { |device| text << "#{device['host']}\t#{device['name']}\tnot collected" }
          text.join("\n") + "\n"
        end
      end
    end
  end
end
