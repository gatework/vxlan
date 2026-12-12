# frozen_string_literal: true

module Vxlan
  # 进程级配置和显式 vrf default 都有来源，不能用同名 Hash 键相互覆盖。
  module RoutingScopes
    def self.each(process, &block)
      return enum_for(:each, process) unless block_given?
      yield "default", process
      process.fetch(:vrfs, {}).each(&block)
    end
  end
end
