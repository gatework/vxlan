# frozen_string_literal: true

require_relative "safe_inspection"
require_relative "config/evidence"
require "ctx_parser/result"

module Vxlan
  # 配置证据约束运行查询：明确未启用的功能才允许空回显或省略查询。
  class CollectionPlan
    include SafeInspection

    ABSENCE_CODES = { vpc: :vpc_not_configured, nve_peers: :nve_not_configured, nve_vnis: :nve_not_configured,
      port_channels: :port_channels_not_configured }.freeze
    private_constant :ABSENCE_CODES

    def initialize(profile:, configuration: nil)
      @profile, @configuration = profile, configuration
    end

    def parse_many(names, body, complete:, command:)
      if complete == true && names.is_a?(Array) && names.size == 1 && ABSENCE_CODES.key?(names.first) && blank_response?(body) &&
          unconfigured?(names.first) && command == @profile.command(names.first)
        name = names.first
        return { name => CtxParser::Result.new(status: :complete, issues: [ { code: ABSENCE_CODES.fetch(name) } ]) }
      end
      @profile.parse_many(names, body, complete: complete, command: command)
    end

    # 仅当同一会话的完整配置证明功能未启用时，才接受空运行回显。
    def unconfigured?(name)
      settings = Config::Evidence.complete_observation_record(@configuration)
      return false unless settings
      case name
      when :vpc then vpc_absent?(settings)
      when :nve_peers, :nve_vnis then nve_absent?(settings[:nve])
      when :port_channels
        interfaces_match?(settings[:interfaces]) do |interface, values|
          !interface.match?(/\A(?:po|port-channel)\d+(?:\.\d+)?\z/i) && !values.key?(:channel_group)
        end
      else false
      end
    end

    private

    # 未声明域时，功能开关、成员和 peer-link 仍可能要求保留 vPC 查询。
    def vpc_absent?(settings)
      return false unless settings.key?(:vpc_domain) && settings[:vpc_domain].nil?
      features = settings[:features]
      return false unless features.is_a?(Array) && features.all? { |name| name.is_a?(String) && !name.strip.empty? }
      return false if features.any? { |name| name.match?(/\A\s*vpc(?:\s|\z)/i) }
      interfaces_match?(settings[:interfaces]) { |_name, values| !values.key?(:vpc_id) && !values.key?(:peer_link) }
    end

    # 已审查的空接口表符合条件，缺表或字段损坏时不能推导缺失。
    def interfaces_match?(interfaces)
      interfaces.is_a?(Hash) && interfaces.all? do |name, values|
        name.is_a?(String) && !name.empty? && values.is_a?(Hash) && yield(name, values)
      end
    end

    # 解析器用空成员表表示没有 NVE，旧记录也可显式声明接口为空。其他设置与缺失结论相矛盾。
    def nve_absent?(nve)
      return false unless nve.is_a?(Hash) && !nve.empty? && (nve.keys - %i[interface members]).empty?
      nve[:interface].nil? && (!nve.key?(:members) || nve[:members] == {})
    end

    # strip 会吞掉 NUL、孤立回车等损坏证据，交给原解析器保留行号和诊断。
    def blank_response?(body)
      body.is_a?(String) && body.ascii_only? && /\A[ \t\r\n]*\z/.match?(body) && !body.match?(/\r(?!\n)/)
    end
  end
end
