# frozen_string_literal: true

require "ctx_runner/configuration_session"
require_relative "../config"
require_relative "../config/evidence"

module Vxlan
  module CLI
    # 读写、回执及单会话约束交由 Runner 和 Driver 维护。
    class ApplySession < CtxRunner::ConfigurationSession
      # 在公共会话转换为字符串键之前，核对领域记录的唯一性和配置审查状态。
      class Readback
        def initialize
          @config = Config.new
        end

        def parse(...)
          observation = @config.parse(...)
          raise ArgumentError, "Configuration evidence is incomplete" unless Config::Evidence.complete_observation_record(observation)
          observation
        end
      end
      private_constant :Readback

      def initialize(native)
        super(session: CtxDriver::Session.new(native), preparation_commands: [ "terminal length 0", "terminal width 511" ],
          configuration_command: "show running-config", parser: Readback.new)
      end
    end
  end
end
