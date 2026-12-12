# frozen_string_literal: true

require_relative "../spec_helper"
require "vxlan/cli/report"
require "tmpdir"

RSpec.describe Vxlan::CLI::Report do
  around do |example|
    Dir.mktmpdir do |directory|
      @root = File.join(directory, "reports")
      example.run
    end
  end

  let(:result) { { target: { "host" => "192.0.2.10", "name" => "LEAF" }, status: :complete, dimensions: {} } }

  it "keeps the report API independent of the formatter's internal value conversion" do
    report = described_class.new(@root)
    expect(report).to respond_to(:build_review, :write_review, :finish_review, :fabric_text)
    expect(report).not_to respond_to(:display_fabric_value)
  end

  it "does not reuse a previous Fabric comparison when finalizing independent entries" do
    report = described_class.new(@root)
    document = { "target" => result.fetch(:target), "snapshot" => nil }
    policy = { "fabrics" => { "LAB" => { "leaves" => %w[192.0.2.10 192.0.2.11] } } }
    source = [ File.join(@root, "evidence", "leaf.json"), JSON.generate(document), document ]
    first = report.build_review([ source ], policy: policy, standalone: false)
    expect(first.fetch(:fabric_findings)).to eq(1)

    summary = report.finish_review([], source_batch: @root)
    expect(summary.fetch(:fabric_findings)).to eq(0)
    expect(JSON.parse(File.read(File.join(report.directory, "plan.json"))).fetch("fabric")).to be_nil
    expect(File.read(File.join(report.directory, "summary.txt"))).not_to include("LAB")
  end

  def snapshot_with_draft
    observation = Vxlan::Config.new.parse(<<~CONFIG, complete: true)
      hostname LEAF
      nv overlay evpn
      vlan 95
        vn-segment 10095
      interface nve1
        no shutdown
        host-reachability protocol bgp
        member vni 10095
          ingress-replication protocol bgp
      evpn
        vni 10096 l2
          rd auto
          route-target import auto
          route-target export auto
    CONFIG
    { observations: { configuration: observation } }
  end

  it "keeps provisional evidence and device diagnostics free of scripts until the final review" do
    report = described_class.new(@root, scripts: true)
    report.write(result, snapshot: snapshot_with_draft)
    expect(File).not_to exist(File.join(report.directory, "scripts"))
    provisional = File.read(File.join(report.directory, "evidence", "LEAF-192.0.2.10.json"))
    expect(provisional).not_to include("configure terminal")
    expect(File.read(File.join(report.directory, "devices", "LEAF-192.0.2.10.txt"))).not_to include("configure terminal")
    report.review_collected_fabric(nil)
    expect(File.read(File.join(report.directory, "scripts", "LEAF-192.0.2.10.cfg"))).to include("vni 10095 l2")
    expect(File.read(File.join(report.directory, "evidence", "LEAF-192.0.2.10.json"))).to eq(provisional)
  end

  it "never leaves a withdrawn local script behind even when another member is unavailable" do
    [ true, false ].each do |present|
      report = described_class.new(@root, scripts: true)
      report.write(result, snapshot: snapshot_with_draft)
      other = result.merge(target: { "host" => "192.0.2.11", "name" => "OTHER" })
      report.write(other, snapshot: snapshot_with_draft) if present
      report.review_collected_fabric("fabrics" => { "LAB" => { "spines" => %w[192.0.2.10 192.0.2.11] } })
      plan = JSON.parse(File.read(File.join(report.directory, "plan.json")))
      expect(plan.fetch("changes")).to be_empty
      expect(plan["devices"]).to all(include("script" => nil))
      expect(plan["audits"].flat_map { |audit| audit["items"] }).to all(include("status" => "blocked", "commands" => []))
      expect(File).not_to exist(File.join(report.directory, "scripts"))
    end
  end

  it "reviews the exact saved evidence in a literal path and creates visible filenames for dot-prefixed names" do
    report = described_class.new("#{@root}[AB]")
    device = { "host" => "192.0.2.10", "name" => ".LEAF" }
    report.write(result.merge(target: device), snapshot: snapshot_with_draft)
    report.review_collected_fabric(nil)
    summary = report.finish([ result.merge(target: device, report_saved: true) ], requested: [ device ])
    expect(summary.dig("review", "devices")).to eq(1)
    names = Dir.children(File.join(report.directory, "evidence"))
    expect(names).to contain_exactly(a_string_ending_with("-192.0.2.10.json"))
    expect(names.first).not_to start_with(".")
  end

  it "refuses to plan from missing or changed evidence after a successful write" do
    [ :missing, :changed ].each do |state|
      report = described_class.new(@root, scripts: true)
      report.write(result, snapshot: snapshot_with_draft)
      path = File.join(report.directory, "evidence", "LEAF-192.0.2.10.json")
      state == :missing ? File.unlink(path) : File.write(path, "{}")
      expect { report.review_collected_fabric(nil) }.to raise_error(state == :missing ? Errno::ENOENT : IOError)
      expect(File).not_to exist(File.join(report.directory, "plan.json"))
      expect(File).not_to exist(File.join(report.directory, "scripts"))
    end
  end

  it "makes every newly created directory durable before publishing an execution intent" do
    root = File.join(@root, "nested", "executions")
    synced = []
    original = File.method(:open)
    allow(File).to receive(:open) do |*args, **kwargs, &operation|
      next original.call(*args, **kwargs) unless operation
      original.call(*args, **kwargs) do |file|
        allow(file).to receive(:fsync).and_wrap_original do |sync|
          synced << file.path if file.stat.directory?
          sync.call
        end
        operation.call(file)
      end
    end
    report = described_class.new(root)
    expect(synced).to eq([ File.dirname(@root), @root, File.join(@root, "nested"), root ])
    report.write_execution("status" => "confirmed")
    expect(synced.last).to eq(report.directory)
    expect(JSON.parse(File.read(File.join(report.directory, "execution.json")))).to include("status" => "confirmed")
  end

  it "does not expose a writable journal when the batch parent cannot be synced" do
    Dir.mkdir(@root, 0o700)
    original = File.method(:open)
    allow(File).to receive(:open) do |*args, **kwargs, &operation|
      next original.call(*args, **kwargs) unless operation
      original.call(*args, **kwargs) do |file|
        allow(file).to receive(:fsync).and_raise(Errno::EIO) if file.path == @root
        operation.call(file)
      end
    end
    expect { described_class.new(@root) }.to raise_error(Errno::EIO)
    expect(Dir[File.join(@root, "*", "execution.json")]).to be_empty
  end

  it "allows a symlink ancestor such as macOS /tmp while requiring a real report root" do
    parent = File.dirname(@root)
    link = File.join(parent, "alias")
    File.symlink(parent, link)
    report = described_class.new(File.join(link, "reports"))
    report.write_execution("status" => "confirmed")
    expect(File).to exist(File.join(report.directory, "execution.json"))
    expect(File).not_to be_symlink(File.dirname(report.directory))
  end

  it "keeps user-facing device reports separate from machine evidence" do
    report = described_class.new(@root)
    report.write(result)
    expect(Dir.children(File.join(report.directory, "devices"))).to eq([ "LEAF-192.0.2.10.txt" ])
    path = File.join(report.directory, "evidence", "LEAF-192.0.2.10.json")
    expect(JSON.parse(File.read(path))["target"]["host"]).to eq("192.0.2.10")
    expect(File.read(File.join(report.directory, "devices", "LEAF-192.0.2.10.txt"))).to include(path)
  end

  it "retains a safe checkpoint when final replacement never committed and storage stays full" do
    report = described_class.new(@root)
    original = File.method(:rename)
    attempts = 0
    allow(File).to receive(:rename) do |source, target|
      attempts += 1 if target.end_with?("/summary.json")
      raise Errno::ENOSPC if target.end_with?("/summary.json") && attempts >= 2
      original.call(source, target)
    end
    expect { report.finish([ result.merge(report_saved: true) ]) }.to raise_error(described_class::Error)
    expect(File).to exist(File.join(report.directory, "summary.json"))
    saved = JSON.parse(File.read(File.join(report.directory, "summary.json")))
    expect(saved).to include("status" => "incomplete", "completed" => 1)
  end

  it "invalidates an older successful summary when a cancelled finish cannot publish its checkpoint" do
    report = described_class.new(@root)
    report.finish([ result.merge(report_saved: true) ])
    original = File.method(:rename)
    allow(File).to receive(:rename) do |source, target|
      raise Errno::ENOSPC if target.end_with?("/summary.json")
      original.call(source, target)
    end
    expect { report.finish([ result.merge(report_saved: true) ], interrupted: true) }.to raise_error(described_class::Error)
    expect(File).not_to exist(File.join(report.directory, "summary.json"))
  end

  it "leaves an explicitly incomplete JSON checkpoint when text summary publication fails" do
    report = described_class.new(@root)
    original = File.method(:rename)
    allow(File).to receive(:rename) do |source, target|
      raise Errno::ENOSPC, "private-summary-detail" if target.end_with?("/summary.txt")
      original.call(source, target)
    end
    expect { report.finish([ result.merge(report_saved: true) ], requested: [ result.fetch(:target) ]) }.to raise_error(described_class::Error)
    expect(File).to exist(File.join(report.directory, "summary.json"))
    saved = JSON.parse(File.read(File.join(report.directory, "summary.json")))
    expect(saved).to include("status" => "incomplete", "completed" => 1, "report_error" => "report_finalization_unconfirmed")
    expect(saved.fetch("devices").first).to include("status" => "complete", "report_saved" => true)
  end

  [ :rename, :directory_sync ].each do |phase|
    it "restores the incomplete checkpoint after final JSON #{phase} fails, retaining the original error" do
      report = described_class.new(@root)
      original = File.method(:rename)
      json_renames = 0
      allow(File).to receive(:rename) do |source, target|
        json_renames += 1 if target.end_with?("/summary.json")
        if json_renames == 2 && target.end_with?("/summary.json")
          raise Errno::ENOSPC if phase == :rename
        end
        original.call(source, target)
      end
      original_open = File.method(:open)
      allow(File).to receive(:open) do |*args, **kwargs, &operation|
        next original_open.call(*args, **kwargs) unless operation
        original_open.call(*args, **kwargs) do |file|
          if phase == :directory_sync && json_renames == 2 && file.stat.directory?
            allow(file).to receive(:fsync).and_raise(Errno::EIO)
          end
          operation.call(file)
        end
      end
      expect { report.finish([ result.merge(report_saved: true) ]) }.to raise_error(described_class::Error) { |error|
        expect(error.phase).to eq(phase)
      }
      expect(File).to exist(File.join(report.directory, "summary.json"))
      saved = JSON.parse(File.read(File.join(report.directory, "summary.json")))
      expect(saved).to include("status" => "incomplete", "report_error" => "report_finalization_unconfirmed")
      expect(File.read(File.join(report.directory, "summary.txt"))).to include("summary.json")
    end
  end

  it "retains interrupted status in the checkpoint when summary publication fails" do
    report = described_class.new(@root)
    original = File.method(:rename)
    allow(File).to receive(:rename) do |source, target|
      raise Errno::ENOSPC if target.end_with?("/summary.txt")
      original.call(source, target)
    end
    expect { report.finish([], interrupted: true) }.to raise_error(described_class::Error)
    expect(File).to exist(File.join(report.directory, "summary.json"))
    expect(JSON.parse(File.read(File.join(report.directory, "summary.json")))).to include("status" => "interrupted")
  end

  it "rejects a preexisting root accessible by other users" do
    Dir.mkdir(@root, 0o755)
    expect { described_class.new(@root) }.to raise_error(ArgumentError, /0700/)
    expect(Dir.children(@root)).to be_empty
    expect(File.stat(@root).mode & 0o777).to eq(0o755)
  end

  it "rejects a symlink root without writing through it" do
    target = "#{@root}-target"
    Dir.mkdir(target, 0o700)
    File.symlink(target, @root)
    [ @root, "#{@root}/", "#{@root}/." ].each do |path|
      expect { described_class.new(path) }.to raise_error(ArgumentError, /0700/)
    end
    expect(Dir.children(target)).to be_empty
  end

  it "retains committed JSON and safe publication details when device text cannot be renamed" do
    report = described_class.new(@root)
    original = File.method(:rename)
    allow(File).to receive(:rename) do |source, target|
      raise Errno::ENOSPC, "private-file-detail" if target.end_with?(".txt")
      original.call(source, target)
    end
    expect { report.write(result) }.to raise_error(IOError) { |error|
      expect(error.class.name).to eq("Vxlan::CLI::Report::Error")
      expect(error.relative).to eq("devices/LEAF-192.0.2.10.txt")
      expect(error.phase).to eq(:rename)
      expect(error).not_to be_committed
      expect(error.message + error.inspect).not_to include("private-file-detail")
    }
    expect(File).to exist("#{report.directory}/evidence/LEAF-192.0.2.10.json")
    expect(Dir["#{report.directory}/devices/.*.tmp"]).to be_empty
  end

  it "distinguishes committed output from confirmed directory durability" do
    report = described_class.new(@root)
    original = File.method(:open)
    allow(File).to receive(:open) do |*args, **kwargs, &operation|
      next original.call(*args, **kwargs) unless operation
      original.call(*args, **kwargs) do |file|
        allow(file).to receive(:fsync).and_raise(Errno::EINVAL, "private-sync-detail") if file.path == File.join(report.directory, "evidence")
        operation.call(file)
      end
    end
    expect { report.write(result) }.to raise_error(IOError) { |error|
      expect(error.class.name).to eq("Vxlan::CLI::Report::Error")
      expect(error.phase).to eq(:directory_sync)
      expect(error).to be_committed
      expect(error.message).not_to include("private-sync-detail")
    }
    expect(File).to exist("#{report.directory}/evidence/LEAF-192.0.2.10.json")
  end

  it "syncs each published file and its containing directory with private permissions" do
    report = described_class.new(@root)
    synced = []
    original = File.method(:open)
    allow(File).to receive(:open) do |*args, **kwargs, &operation|
      next original.call(*args, **kwargs) unless operation
      original.call(*args, **kwargs) do |file|
        allow(file).to receive(:fsync).and_wrap_original do |sync|
          synced << file.path if file.stat.directory?
          sync.call
        end
        operation.call(file)
      end
    end
    report.write(result)
    report.finish([ result ], requested: [ result.fetch(:target) ])
    expect(synced).to eq([ report.directory, "#{report.directory}/evidence", report.directory, "#{report.directory}/devices" ] + [ report.directory ] * 3)
    Dir["#{report.directory}/**/*"].each do |path|
      expect(File.stat(path).mode & 0o777).to eq(File.directory?(path) ? 0o700 : 0o600)
    end
  end

  it "does not report complete when requested targets have never been collected" do
    report = described_class.new(@root)
    missing = { "host" => "192.0.2.11", "name" => "SPARE" }
    summary = report.finish([ result ], requested: [ result.fetch(:target), missing ])
    expect(summary.fetch("status")).to eq("incomplete")
    expect(summary.fetch("pending")).to eq([ missing ])
  end

  it "renders the fixed document after the caller changes the original results" do
    report = described_class.new(@root)
    publisher = report.instance_variable_get(:@report)
    original_result = result
    results = [ original_result ]
    allow(publisher).to receive(:finish).and_wrap_original do |original, *args, **options, &render|
      original.call(*args, **options) do |document|
        original_result[:target]["host"] = "changed-host"
        original_result[:status] = :failed
        results.clear
        render.call(document)
      end
    end
    summary = report.finish(results)
    text = File.read(File.join(report.directory, "summary.txt"))
    expect(text).to include("192.0.2.10", "complete")
    expect(text).not_to include("changed-host")
    expect(summary).to eq(JSON.parse(File.read(File.join(report.directory, "summary.json"))))
    expect(summary.fetch("completed")).to eq(1)
    expect(summary.fetch("devices").first).to include("status" => "complete")
  end
end
