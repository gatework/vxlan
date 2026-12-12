# frozen_string_literal: true

require "ctx_cli/input"
require "ctx_parser/immutable"
require "yaml"
require_relative "../fabric/scope"

module Vxlan
  module CLI
    # 路径一经显式指定就必须有有效策略，空 YAML 不能退化成未请求 Fabric 审查。
    module FabricPolicy
      def self.read(path)
        raise ArgumentError, "fabric_policy must be a path" unless path.is_a?(String) && !path.strip.empty?
        policy = YAML.safe_load(CtxCli::Input.read(path: path), aliases: false)
        Fabric::Scope.new(policy)
        CtxParser::Immutable.copy(policy)
      end
    end
  end
end
