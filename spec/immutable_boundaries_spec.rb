# frozen_string_literal: true

require_relative "spec_helper"
require "pp"
require "vxlan/cli/collect"
require "vxlan/cli/apply"

RSpec.describe "Immutable facts and evidence" do
  it "copies timestamps to UTC and rejects missing or mutable times" do
    time = Time.utc(2026, 1, 1)
    attributes = { target: { host: "192.0.2.1" }, fabric_key: "LAB", observations: {} }
    value = Vxlan::Snapshot.new(**attributes, observed_at: time)
    time.localtime("+09:00")
    expect(value.observed_at.utc_offset).to eq(0)
    [ nil, { mutable: [] } ].each do |invalid|
      expect { Vxlan::Snapshot.new(**attributes, observed_at: invalid) }.to raise_error(ArgumentError)
    end
  end

  it "never expands environment, session or configuration details in diagnostic representations", :aggregate_failures do
    secret = "PRIVATE_VALUE"
    env = { "NC_DEVICE_PASSWORD" => secret }
    record = { "target" => { "host" => "192.0.2.1", "name" => secret }, "snapshot" => { "observations" => { "configuration" => { "records" => [ env ] } } } }
    policy = { "fabrics" => { secret => { "leaves" => %w[192.0.2.1 192.0.2.2] } } }
    rules = [ { "sequence" => 10, "action" => "deny", "expression" => "ip addrgroup #{secret} any" } ]
    groups = { secret => [ "192.0.2.1/32" ] }
    plan = Vxlan::ChangePlan.build("kind" => "svi_acl", "vlan" => 8, "vni" => 10008, "acl" => secret, "direction" => "out",
      "entries" => rules, "address_groups" => groups, "create_acl" => true, "previous_binding" => nil)
    values = [
      Vxlan::CLI::Connector.new(record.fetch("target"), password: secret), Vxlan::CLI::Options.new([], env: env, out: $stdout),
      Vxlan::CLI::Collect.new(env: env), Vxlan::CLI::Apply.new(env: env), Vxlan::CLI::ApplySession.new(env),
      Vxlan::Snapshot.new(target: record.fetch("target"), fabric_key: secret, observations: {}, observed_at: Time.utc(2026, 1, 1)),
      Vxlan::Recommendations.new(record), Vxlan::Config::Review.new(env), Vxlan::AclPolicy.resolve({ "address_groups" => groups }, rules),
      Vxlan::BgpNeighbors.new(env), Vxlan::PrefixListReferences.new(env), Vxlan::Fabric::Review.new([ record ], policy),
      Vxlan::Fabric::Scope.new(policy), Vxlan::Service::Catalog.new(env), plan,
      Vxlan::SubnetIndex.new("interfaces" => { "Vlan8" => { "addresses" => [ secret ] } })
    ]
    values.each do |value|
      expect(value.inspect).to include(value.class.name)
      expect([ value.inspect, value.to_s, PP.pp(value, +"") ].join("\n")).not_to include(secret), value.class.name
    end
    expect(plan.to_h["acl"]).to eq(secret)
  end

  it "rejects mutable observation identities and mismatched snapshot dimensions" do
    expect { Vxlan::Observation.new(name: +"interfaces", status: :complete) }.to raise_error(ArgumentError)
    observation = Vxlan::Observation.new(name: :interfaces, status: :complete)
    [ { configuration: observation }, { interfaces: Object.new }, [] ].each do |dimensions|
      expect { Vxlan::Snapshot.new(target: { host: "192.0.2.1" }, fabric_key: "LAB", observations: dimensions, observed_at: Time.now.utc) }.to raise_error(ArgumentError)
    end
  end

  it "copies dimension entries without retaining a hash default or default proc" do
    [ Hash.new({ collect: +"mutable" }), Hash.new { |_hash, _key| raise "caller callback" } ].each do |dimensions|
      observation = Vxlan::Observation.new(name: :interfaces, status: :complete)
      dimensions[:interfaces] = observation
      snapshot = Vxlan::Snapshot.new(target: { host: "192.0.2.1" }, fabric_key: "LAB", observations: dimensions, observed_at: Time.now.utc)
      expect(snapshot.observations[:missing]).to be_nil
      expect(snapshot.observations[:interfaces]).to equal(observation)
      expect(snapshot).to be_complete
    end
  end

  it "keeps string interpolation as private as inspect for facts and snapshots" do
    observation = Vxlan::Observation.new(name: :configuration, status: :complete,
      records: [ { description: "PRIVATE_FACT" } ], evidence: [ { reference: "PRIVATE_EVIDENCE" } ])
    snapshot = Vxlan::Snapshot.new(target: { host: "192.0.2.1", name: "PRIVATE_TARGET" }, fabric_key: "LAB",
      observations: { configuration: observation }, observed_at: Time.now.utc)
    [ observation, snapshot ].each do |value|
      expect("#{value}").to eq(value.inspect)
      expect("#{value}").not_to include("PRIVATE_")
    end
  end

  it "keeps pretty printing as private as inspect for facts and snapshots", :aggregate_failures do
    observation = Vxlan::Observation.new(name: :configuration, status: :complete,
      records: [ { description: "PRIVATE_FACT" } ], evidence: [ { reference: "PRIVATE_EVIDENCE" } ])
    snapshot = Vxlan::Snapshot.new(target: { host: "192.0.2.1", name: "PRIVATE_TARGET" }, fabric_key: "LAB",
      observations: { configuration: observation }, observed_at: Time.now.utc)
    [ observation, snapshot ].each do |value|
      output = PP.pp(value, +"")
      expect(output).not_to include("PRIVATE_")
      expect(output.strip).to eq(value.inspect)
    end
  end

  [ Vxlan::Observation ].each do |type|
    context type.name do
      let(:attributes) { type == CtxParser::Result ? {} : { name: :configuration } }

      it "detaches nested facts and diagnostics without freezing caller data" do
        records = [ { name: +"leaf", nested: { members: [ +"Ethernet1/1" ] } } ]
        issues = [ { code: :partial_source, fields: [ +"name" ] } ]
        value = type.new(**attributes, status: :partial, records: records, issues: issues)
        records.first[:name].replace("caller changed")
        records.first[:nested][:members].clear
        issues.first[:fields].clear

        expect(value.records).to eq([ { name: "leaf", nested: { members: [ "Ethernet1/1" ] } } ])
        expect(value.issues).to eq([ { code: :partial_source, fields: [ "name" ] } ])
        expect { value.records.first[:nested][:members].clear }.to raise_error(FrozenError)
        expect { value.issues.first[:fields].first.replace("changed") }.to raise_error(FrozenError)
      end

      it "keeps replacement facts independent while preserving Data value semantics" do
        original = type.new(**attributes, status: :complete, records: [ { name: "leaf" } ])
        input = [ { name: +"replacement" } ]
        replaced = original.with(status: :partial, records: input)
        input.first[:name].clear
        expect(replaced.records).to eq([ { name: "replacement" } ])
        expect(original.records).to eq([ { name: "leaf" } ])
        expect(replaced.to_h[:status]).to eq(:partial)
      end
    end
  end

  [ Vxlan ].each do |domain|
    it "detaches #{domain} evidence and timestamps from caller state" do
      evidence = [ { command: +"show test", sha256: +("a" * 64), bytes: 1 } ]
      time = Time.now
            value = domain::Observation.new(name: :configuration, status: :complete,
        evidence: evidence, started_at: time, completed_at: time)
      evidence.first[:command].clear
      time.localtime("+09:00")

      expect(value.evidence.first[:command]).to eq("show test")
      expect(value.completed_at.utc_offset).to eq(0)
      expect { value.evidence.clear }.to raise_error(FrozenError)
      expect { value.completed_at.localtime("+07:00") }.to raise_error(FrozenError)
    end

    it "protects #{domain} snapshot identity and dimension coverage from caller mutation" do
      dimensions = { configuration: domain::Observation.new(name: :configuration, status: :complete) }
      target = { host: +"192.0.2.1", id: +"leaf-1" }
      attributes = { fabric_key: +"LAB" }
      value = domain::Snapshot.new(target: target, observations: dimensions, observed_at: Time.now, **attributes)
      dimensions.clear
      target[:host].replace("192.0.2.2")
      attributes[:fabric_key]&.clear

      expect(value).to be_complete
      expect(value.target.host).to eq("192.0.2.1")
      expect(value.fabric_key).to eq("LAB")
      expect { value.observations.clear }.to raise_error(FrozenError)
      expect { value.target.id.clear }.to raise_error(FrozenError)
      expect(value.observed_at).to be_frozen
    end
  end
end
