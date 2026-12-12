# frozen_string_literal: true

require_relative "spec_helper"
require "open3"
require "rbconfig"

RSpec.describe Vxlan::CollectionPlan do
  let(:profile) { Vxlan::CiscoNxos::Profile.new }
  let(:configuration) { Vxlan::Config.new.parse("hostname LEAF\nend\n", complete: true) }
  let(:plan) { described_class.new(profile: profile, configuration: configuration) }

  it "recognizes only completed, correctly attributed blank responses for a reviewed, unconfigured feature" do
    { vpc: :vpc_not_configured, nve_peers: :nve_not_configured, nve_vnis: :nve_not_configured,
      port_channels: :port_channels_not_configured }.each do |name, code|
      command = profile.command(name)
      value = plan.parse_many([ name ], " \t\r\n\n", complete: true, command: command).fetch(name)
      expect(value).to be_complete
      expect(value.issues).to eq([ { code: code } ])
      expect(plan.parse_many([ name ], "", complete: false, command: command).fetch(name)).not_to be_complete
      expect { plan.parse_many([ name ], "", complete: true, command: "show running-config") }.to raise_error(ArgumentError)
      expect { plan.parse_many([ name, nil ], "", complete: true, command: command) }.to raise_error(ArgumentError)
    end
  end

  it "requires a single reviewed configuration record to infer absence" do
    record = configuration.records.first
    [ [ record, record ], [ record.merge(review_status: :partial) ], [ {} ] ].each do |records|
      selection = described_class.new(profile: profile, configuration: configuration.with(records: records))
      expect(selection.unconfigured?(:vpc)).to be(false)
      expect(selection.unconfigured?(:nve_vnis)).to be(false)
    end
  end

  it "keeps incomplete or contradictory feature details unknown" do
    record = configuration.records.first
    [ {}, { members: nil }, { members: { 10008 => { associate_vrf: false } } }, { source_interface: "loopback0" } ].each do |settings|
      selection = described_class.new(profile: profile, configuration: configuration.with(records: [ record.merge(nve: settings) ]))
      expect(selection.unconfigured?(:nve_peers)).to be(false)
      expect(selection.unconfigured?(:nve_vnis)).to be(false)
    end
    [ nil, { "Ethernet1/1" => nil }, { "" => {} } ].each do |interfaces|
      selection = described_class.new(profile: profile, configuration: configuration.with(records: [ record.merge(interfaces: interfaces) ]))
      expect(selection.unconfigured?(:port_channels)).to be(false)
      expect(selection.unconfigured?(:vpc)).to be(false)
    end
    malformed = record.merge(features: [ nil ], interfaces: { "Ethernet1/1" => { channel_group: false } })
    selection = described_class.new(profile: profile, configuration: configuration.with(records: [ malformed ]))
    expect(selection.unconfigured?(:vpc)).to be(false)
    expect(selection.unconfigured?(:port_channels)).to be(false)
  end

  it "loads its empty-query result without the root entrypoint" do
    code = <<~RUBY
      require "vxlan/collection_plan"
      configuration = Data.define(:records) { def complete? = true }.new([{ review_status: :complete, nve: { interface: nil } }])
      profile = Object.new
      def profile.command(_name) = "show nve peers"
      plan = Vxlan::CollectionPlan.new(profile: profile, configuration: configuration)
      result = plan.parse_many([:nve_peers], "", complete: true, command: "show nve peers").fetch(:nve_peers)
      abort "Missing complete empty evidence" unless result.complete? && result.records.empty? && result.issues == [{ code: :nve_not_configured }]
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", code)
    expect(status.success?).to be(true), output
  end
end
