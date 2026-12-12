# frozen_string_literal: true

require_relative "safe_inspection"
require "ipaddr"
require "ctx_parser/immutable"

module Vxlan
  # ACL 的业务身份是有序转发规则与引用对象，序号和备注不改变策略。
  AclPolicy = Data.define(:rules, :address_groups) do
    include SafeInspection

    # 策略与解析输入解除共享，比较和导出都使用同一份不可变事实。
    def initialize(rules:, address_groups:)
      super(rules: CtxParser::Immutable.copy(rules), address_groups: CtxParser::Immutable.copy(address_groups))
    end

    # 未采集、非法或未支持的规则保持未知，完整空定义仍可单独表达。
    def self.rules(entries)
      return nil unless entries.is_a?(Array) && entries.all? do |entry|
        entry.is_a?(Hash) && entry["sequence"].is_a?(Integer) && entry["sequence"].between?(1, 4_294_967_295) &&
          %w[permit deny remark].include?(entry["action"]) && entry["expression"].is_a?(String)
      end
      return nil unless entries.map { |entry| entry["sequence"] }.uniq.size == entries.size
      entries.sort_by { |entry| entry.fetch("sequence") }.filter_map do |entry|
        entry.slice("action", "expression") unless entry["action"] == "remark"
      end
    end

    # 仅检查转发规则。关键字不区分大小写，对象名称保留原文，缺失名称保留为 nil。
    def self.address_group_references(rules)
      rules.flat_map do |rule|
        rule["expression"].scan(/(?<!\S)addrgroup(?=\s|\z)(?:\s+(\S+))?/i).flatten
      end.uniq
    end

    # 未知端口组或时间范围不能证明策略一致；已解析地址组按成员集合比较。
    def self.resolve(config, entries)
      return nil unless config.is_a?(Hash)
      rules = self.rules(entries)
      return nil unless rules
      return nil if rules.any? { |rule| rule["expression"].match?(/(?<!\S)(?:portgroup|object-group|time-range)(?!\S)/i) }
      names = address_group_references(rules)
      return nil if names.include?(nil)
      definitions = config["address_groups"]
      return nil unless names.empty? || definitions.is_a?(Hash)
      groups = names.sort.to_h do |name|
        members = definitions[name]
        return nil unless valid_group_members?(members) && members.any?
        [ name, members.uniq.sort ]
      end
      new(rules: rules, address_groups: groups)
    end

    # 空组可以作为已观察事实，但不能证明被引用策略的依赖已满足。
    def self.valid_group_members?(members)
      members.is_a?(Array) && members.all? { |value| value.is_a?(String) && value.include?("/") && IPAddr.new(value).ipv4? }
    rescue IPAddr::Error
      false
    end

    # 空映射明确表示未挂载，缺表或非法方向不能作为确定的绑定状态。
    def self.valid_bindings?(bindings)
      bindings.is_a?(Hash) && bindings.all? { |direction, name| %w[in out].include?(direction) && name.is_a?(String) && !name.empty? }
    end

    # 新建定义影响本机全部既有引用，审查与动作前后检查共用引用范围。
    def self.bindings(config, name)
      config.fetch("interfaces", {}).flat_map do |interface, values|
        bindings = values["acl_bindings"]
        next [] unless bindings.is_a?(Hash)
        bindings.filter_map { |direction, acl| { "interface" => interface, "direction" => direction } if acl == name }
      end
    end

    # 仅在报告边界转为普通数据，不把 Ruby 对象的 inspect 当成策略摘要。
    def to_h = { "rules" => rules, "address_groups" => address_groups }.freeze
  end
end
