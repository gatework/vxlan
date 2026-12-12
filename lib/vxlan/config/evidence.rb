# frozen_string_literal: true

module Vxlan
  class Config
    # 设备快照只有唯一且完成配置审查的记录，才能用于缺失推导或变更计划。
    module Evidence
      # 外层采集成功不能覆盖记录层的部分解析或多份配置歧义。
      def self.complete_record(document)
        observation = document&.dig("snapshot", "observations", "configuration")
        return unless observation && observation["status"] == "complete"
        record = single_record(observation["records"])
        record if record && record["review_status"] == "complete"
      end

      # 采集与回读直接消费解析器的 Symbol 键记录，不能与已序列化的字符串状态混用。
      def self.complete_observation_record(observation)
        return unless observation&.complete?
        record = single_record(observation.records)
        record if record && record[:review_status] == :complete
      end

      def self.single_record(records)
        return unless records.is_a?(Array) && records.size == 1
        records.first if records.first.is_a?(Hash)
      end
      private_class_method :single_record
    end
  end
end
