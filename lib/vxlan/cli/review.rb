# frozen_string_literal: true

require_relative "../safe_inspection"
require "ctx_cli/command"
require "ctx_cli/review"
require_relative "fabric_policy"
require_relative "../acl_policy"
require "ipaddr"
require "ctx_runner/evidence"
require_relative "report"

module Vxlan
  module CLI
    # 只读打开已有批次，生成独立建议批次；不加载凭据或建立设备连接。
    class Review
      include SafeInspection

      # 注入输出流，离线批次可通过 CLI 或宿主调用。
      def initialize(out: $stdout, error: $stderr)
        @out, @error = out, error
      end

      # 返回零只代表建议生成完成，不代表问题已修复或候选配置已获批准。
      def run(argv)
        command = CtxCli::Command.new(banner: "Usage: vxlan review --batch DIR [--output DIR] (generate recommendations offline without executing configuration)", out: @out) do |p, options|
          p.on("--fabric-policy FILE", "Explicit Fabric/Leaf/Border/Spine inventory YAML") { |value| options[:fabric_policy] = value }
          p.on("--batch DIR", "Collected batch containing evidence/*.json") { |value| options[:batch] = value }
          p.on("--[no-]scripts", "Optionally export configuration suggestions; diagnostics only by default") { |value| options[:scripts] = value }
          p.on("--output DIR", "Private output root; defaults to reviews inside the batch") { |value| options[:output] = value }
          p.on("-h", "--help", "Show help") { options[:help] = true }
        end
        CtxCli::Review.new(command: command, directory: "evidence", adapter: self, out: @out, error: @error).run(argv)
      end

      # 领域结构、建议和身份冲突必须在创建输出目录前全部校验。
      def prepare(documents, options)
        documents.each do |entry|
          document = entry.fetch(2)
          validate(document)
          entry << Recommendations.new(document).call
        end
        devices = documents.map { |_path, _body, document| document.fetch("target") }
        hosts = devices.map { |device| device.fetch("host") }
        names = devices.map { |device| CLI::Report.target_basename(device) }
        raise ArgumentError, "Duplicate device identity or output name" unless hosts.uniq == hosts && names.uniq == names
        FabricPolicy.read(options.fetch(:fabric_policy)) if options.key?(:fabric_policy)
      end

      # 公共入口完成预检后才调用发布；领域报告格式保持独立。
      def publish(documents, options, batch:, context:)
        report = CLI::Report.new(options[:output] || File.join(batch, "reviews"), scripts: options[:scripts] == true)
        report.build_review(documents, policy: context)
        "Recommendations generated: #{report.directory}/summary.txt; #{documents.size} devices; no device changes executed."
      end

      private

      # 先校验公共证据外壳，再验证领域记录。
      def validate(document)
        CtxRunner::Evidence.validate(document, names: CiscoNxos::Profile::DECLARATIONS.by_dimension.keys) { |record, dimension| validate_record(record, dimension) }
      end

      # 在输出目录创建前验证所有会参与建议生成的嵌套字段。
      def validate_record(record, dimension)
        return unless dimension == "configuration"
        CtxRunner::Evidence.array(record.fetch("review_findings", []))
        validate_services(record)
        CtxRunner::Evidence.map(record.fetch("interfaces", {})).each_value { |interface| validate_interface(interface) }
        validate_access_control(record)
      end

      # JSON 中的表键来自十进制整数，值仍是整数。不能把前导零当作八进制或截去非法后缀。
      def validate_services(record)
        mappings = record.fetch("vlan_vnis", {})
        unless mappings.is_a?(Hash) && mappings.all? { |vlan, vni| id_key?(vlan, 1..4094) && optional_vni?(vni) }
          raise ArgumentError, "Invalid VLAN/VNI mapping"
        end
        nve = record.fetch("nve", {})
        raise ArgumentError, "Invalid NVE/BGP structure" unless nve.is_a?(Hash) && record.fetch("bgp", {}).is_a?(Hash)
        members = CtxRunner::Evidence.map(nve.fetch("members", {}))
        evpn = CtxRunner::Evidence.map(record.fetch("evpn", {}))
        [ members, evpn ].each do |table|
          raise ArgumentError, "Invalid VNI key" unless table.each_key.all? { |key| id_key?(key, 1..16_777_215) }
        end
        evpn.each_value { |entry| CtxRunner::Evidence.array(entry.fetch("route_targets", [])) }
        CtxRunner::Evidence.map(record.fetch("vrfs", {})).each_value do |vrf|
          raise ArgumentError, "Invalid VRF VNI" unless optional_vni?(vrf["vni"])
          CtxRunner::Evidence.array(vrf.fetch("route_targets", []))
        end
      end

      def id_key?(key, range)
        key.is_a?(String) && key.match?(/\A[1-9]\d{0,7}\z/) && range.cover?(key.to_i)
      end

      def optional_vni?(value)
        value.nil? || (value.is_a?(Integer) && value.between?(1, 16_777_215))
      end

      def validate_interface(interface)
        addresses = interface.fetch("addresses", [])
        bindings = interface.fetch("acl_bindings", {})
        unless addresses.is_a?(Array) && addresses.all? { |address| address.is_a?(String) && address.include?("/") }
          raise ArgumentError, "Invalid interface addresses"
        end
        addresses.each { |address| IPAddr.new(address) }
        raise ArgumentError, "Invalid ACL binding" unless AclPolicy.valid_bindings?(bindings)
      end

      def validate_access_control(record)
        acls = record.fetch("acls", {})
        raise ArgumentError, "Invalid ACL structure" unless acls.is_a?(Hash)
        acls.each_value { |entries| raise ArgumentError, "Invalid ACL rule structure" unless AclPolicy.rules(entries) }
        groups = record.fetch("address_groups", {})
        raise ArgumentError, "Invalid address group structure" unless groups.is_a?(Hash)
        groups.each_value { |members| raise ArgumentError, "Invalid address group members" unless AclPolicy.valid_group_members?(members) }
      end
    end
  end
end
