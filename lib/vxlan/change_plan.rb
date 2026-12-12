# frozen_string_literal: true

require_relative "safe_inspection"
require "ctx_runner/fingerprint"
require "ipaddr"
require "ctx_parser/immutable"
require_relative "acl_policy"

module Vxlan
  # 一个已校验、不可变的业务增量；命令、适用前提和回读由同一对象负责。
  class ChangePlan
    include SafeInspection

    class InvalidChange < ArgumentError; end

    # 子类可独立 require，按固定名单加载，输入内容不参与文件名或常量解析。
    autoload :VlanVni, File.expand_path("change_plan/vlan_vni", __dir__)
    autoload :SviGateway, File.expand_path("change_plan/svi_gateway", __dir__)
    autoload :SviAcl, File.expand_path("change_plan/svi_acl", __dir__)

    FIELDS = %w[kind vlan vni].freeze
    EMPTY_MAP = {}.freeze
    private_constant :EMPTY_MAP
    attr_reader :commands, :rollback

    # 类型判别只发生在输入边界，不接受任意脚本或未声明字段。
    def self.build(change)
      raise InvalidChange, "Change must be a mapping" unless change.is_a?(Hash)
      case change["kind"]
      when "vlan_vni_add" then VlanVni.new(change)
      when "svi_gateway_add" then SviGateway.new(change)
      when "svi_acl" then SviAcl.new(change)
      else raise InvalidChange, "Unsupported change type"
      end
    end

    # 审查中的未知或冲突仍为待核实建议，不能构造可执行计划。
    def self.candidate(change, config:)
      plan = build(change)
      plan if plan.eligible?(config)
    rescue InvalidChange
      nil
    end

    # 构造时一次校验和渲染，随后调用者不能改变已确认的参数或命令。
    def initialize(change)
      raise InvalidChange, "Use ChangePlan.build to construct a domain change" if instance_of?(ChangePlan)
      unless change.is_a?(Hash) && change.keys.all?(String) && (change.keys - self.class::FIELDS).empty? && change["kind"] == self.class::KIND
        raise InvalidChange, "Invalid change fields"
      end
      begin
        @change = CtxParser::Immutable.copy(change)
      rescue ArgumentError
        raise InvalidChange, "Change must contain plain data", cause: nil
      end
      validate_parameters!
      @commands, @rollback = CtxParser::Immutable.copy(render)
      freeze
    end

    # 报告边界保持普通数据及原有指纹，不引入对象序列化格式。
    def to_h = @change

    # 不完整事实不能满足动态前提；输入错误不能变成肯定结果。
    def eligible?(config)
      valid_state?(config) && eligible_state?(config) == true
    end

    # 只允许从合格起点到目标状态；其余已建模业务事实必须完整保留。
    def satisfied?(after, before:)
      return false unless eligible?(before) && valid_state?(after) && mapped_svi(after)
      original = preserved_context(before)
      !original.nil? && original == preserved_context(after) && target_state?(after) == true
    end

    private

    # 公开入口也接收离线普通数据。缺失的可选表与类型损坏的表分开判断。
    def valid_state?(config)
      return false unless config.is_a?(Hash) && config["vlan_vnis"].is_a?(Hash) && config["interfaces"].is_a?(Hash)
      return false if config.key?("review_status") && config["review_status"] != "complete"
      return false unless config.fetch("acls", EMPTY_MAP).is_a?(Hash) && config.fetch("address_groups", EMPTY_MAP).is_a?(Hash)
      return false unless valid_interface?(config["interfaces"][svi_name])
      l2_service?(config)
    end

    # 补挂已有 ACL 只读取目标接口，涉及其他接口的动作在扫描时逐条校验。
    def valid_interface?(svi)
      svi.is_a?(Hash) && svi.fetch("acl_bindings", EMPTY_MAP).is_a?(Hash) && (!svi.key?("addresses") || svi["addresses"].is_a?(Array))
    end

    # 即使使用旧版计划，回读发现同一 VNI 声明为 L3 时也不能再关联 L2 业务。
    def l2_service?(config)
      vni = @change.fetch("vni")
      findings = config.fetch("review_findings", [])
      return false unless findings.is_a?(Array) && findings.all? { |finding| finding.is_a?(Hash) }
      return false if findings.any? { |finding| finding["code"] == "vni_layer_conflict" && finding["vni"] == vni }
      vrfs = config.fetch("vrfs", EMPTY_MAP)
      return false unless vrfs.is_a?(Hash) && vrfs.each_value.all? { |vrf| vrf.is_a?(Hash) && vrf["vni"] != vni }
      nve = config.fetch("nve", EMPTY_MAP)
      evpn = config.fetch("evpn", EMPTY_MAP)
      return false unless nve.is_a?(Hash) && evpn.is_a?(Hash)
      members = nve.fetch("members", EMPTY_MAP)
      return false unless members.is_a?(Hash)
      key = vni.to_s
      if members.key?(key)
        member = members.fetch(key)
        return false unless member.is_a?(Hash) && member["associate_vrf"] == false
      end
      return true unless evpn.key?(key)
      control = evpn.fetch(key)
      control.is_a?(Hash) && control["type"] == "l2"
    end

    # 三种动作均定位已有 L2 业务，VLAN/VNI 不从字符串或名称猜测。
    def validate_parameters!
      raise InvalidChange, "Invalid VLAN" unless @change["vlan"].is_a?(Integer) && @change["vlan"].between?(1, 4094)
      raise InvalidChange, "Invalid VNI" unless @change["vni"].is_a?(Integer) && @change["vni"].between?(1, 16_777_215)
    end

    # 网关相关增量必须携带明确租户及单个已验证 IPv4 前缀。
    def validate_gateway!
      address = @change["address"]
      unless @change["vrf"].is_a?(String) && !@change["vrf"].empty? && address.is_a?(String) &&
          address.match?(/\A\d{1,3}(?:\.\d{1,3}){3}\/\d{1,2}\z/) && IPAddr.new(address).ipv4?
        raise InvalidChange, "Verified service gateway is missing"
      end
    rescue IPAddr::Error
      raise InvalidChange, "Invalid service gateway", cause: nil
    end

    # 目标接口由已验证 VLAN 唯一定位，不接受自由接口表达式。
    def svi_name = "Vlan#{@change['vlan']}"

    # 关联存在且未指向其他业务时才有可变更的 SVI。
    def mapped_svi(config)
      config.dig("interfaces", svi_name) if config.fetch("vlan_vnis", {})[@change["vlan"].to_s] == @change["vni"]
    end

    # 网关增量不能改租户、Anycast 模式或与本机其他业务网段重叠。
    def gateway_context?(config)
      target_interface = svi_name
      svi = config.dig("interfaces", target_interface)
      return false unless svi && svi["anycast"] == true && svi["vrf"] == @change["vrf"]
      network = IPAddr.new(@change.fetch("address"))
      config.fetch("interfaces", {}).each do |name, other|
        return false unless other.is_a?(Hash)
        next if name == target_interface || other["vrf"] != @change["vrf"]
        return false unless other["addresses"].is_a?(Array)
        return false if other["addresses"].any? do |address|
          next true unless address.is_a?(String)
          candidate = IPAddr.new(address)
          network.include?(candidate) || candidate.include?(network)
        end
      end
      true
    rescue IPAddr::Error
      false
    end

    # 元数据与可推导事实不参与漂移比较；每种动作只移除其允许变化的字段。
    def preserved_context(config)
      begin
        context = CtxRunner::Fingerprint.canonical(config)
      rescue ArgumentError
        return nil
      end
      context = context.except("config_digest", "review_status", "review_findings", "segments", "unnumbered_addresses")
      if (acls = context["acls"])
        acls.transform_values! { |entries| AclPolicy.rules(entries) }
        return nil if acls.value?(nil)
      end
      remove_changed_fields!(context)
      context
    end
  end
end
