# frozen_string_literal: true

require_relative "../parser"

module Vxlan
  module CiscoNxos
    module Parsers
      # 根据响应表头解释接口汇总列。
      class ShowInterfaceBrief < Parser
        EMPTY = "interfaces".freeze
        IDENTITY = %i[interface].freeze
        INTERFACE = /\A(?:mgmt\d+|Eth(?:ernet)?\d[\w\/.-]*|Po\d+|port-channel\d+|Vlan\d+|Lo\d+|loopback\d+|nve\d+)\z/i

        STATES = %w[up down connected notconnect disabled admin-down].freeze
        STATUS_COLUMNS = { management: 2, ethernet: 4, port_channel: 4, description: 1, mtu: 1 }.freeze
        private_constant :STATES, :STATUS_COLUMNS

        private

        # 识别表头时固定列布局，后续行不再依赖原文的大小写。
        def header_layout(line)
          case line
          when /\APort\s+VRF\s+Status\s+IP Address(?:\s+Speed\s+MTU)?\z/i then :management
          when /\A(?:Port|Interface)\s+Name\s+Status\s+Vlan\s+Duplex\s+Speed\s+Type\z/i then :named
          when /\AEthernet\s+VLAN\s+Type\s+Mode\s+Status\s+Reason\s+Speed\s+(?:Port|Protocol)\z/i then :ethernet
          when /\APort-channel\s+VLAN\s+Type\s+Mode\s+Status\s+Reason\s+Speed\s+(?:Port|Protocol)\z/i then :port_channel
          when /\AInterface\s+Status\s+Description\z/i then :description
          when /\AInterface\s+Secondary VLAN\(Type\)\s+Status Reason\z/i then :secondary
          when /\APort\s+Status Reason\s+MTU\z/i then :mtu
          end
        end

        def parse_rows(text)
          layout = nil
          each_content_line(text) do |line, number|
            if (header = header_layout(line))
              layout = header
              @header = true
              next
            end
            next if line.match?(/\AInterface(?:\s+Ch #)?\z/i)

            row = parse_interface_row(line, layout) if layout
            row ? @rows << row : record_unparsed_row(number)
          end
        end

        def parse_interface_row(line, layout)
          words = line.split(" ")
          return unless INTERFACE.match?(words.first)
          return named_interface(line, words.first) if layout == :named

          # 仅 Secondary VLAN(Type) 列的宽度不固定，其余布局必须按表头定位状态。
          column = STATUS_COLUMNS.fetch(layout) { words.index { |word| STATES.include?(word.downcase) } }
          return unless column && STATES.include?(words[column]&.downcase)
          row = { interface: words.first, state: words[column].downcase, detail: words.drop(column + 1).join(" ") }
          case layout
          when :management
            return unless [ 4, 6 ].include?(words.size) && (words[3] == "--" || ip_address?(words[3]))
            return if words.size == 6 && !words[5].match?(/\A\d+\z/)
            row.merge!(vrf: words[1], ip_address: words[3])
            row.merge!(speed: words[4], mtu: words[5].to_i) if words.size == 6
          when :ethernet, :port_channel
            return unless words.size >= 8
            row.merge!(vlan: words[1], type: words[2], mode: words[3], reason: words[5...-2].join(" "), speed: words[-2])
            row[layout == :ethernet ? :port_channel : :protocol] = words.last
          when :description
            row[:description] = row[:detail]
          when :secondary
            return unless column >= 2
            row.merge!(secondary_vlan: words[1...column].join(" "), reason: row[:detail])
          when :mtu
            return unless words.size >= 4 && words.last.match?(/\A\d+\z/)
            row.merge!(reason: words[2...-1].join(" "), mtu: words.last.to_i)
          end
          row
        end

        # Name 可包含状态字，以完整的 VLAN、双工与速率列定位实际状态。
        def named_interface(line, interface)
          match = /\A\S+\s+(.*?)\s+(connected|notconnect|disabled|admin-down|up|down)\s+(\d+|routed|trunk|unassigned|--)\s+(full|half|a-full|a-half|auto|--)\s+(\S+)\s+(.+)\z/i.match(line)
          return unless match
          { interface: interface, state: match[2].downcase, detail: match.captures.drop(2).join(" "), name: match[1],
            vlan: match[3], duplex: match[4], speed: match[5], type: match[6] }
        end
      end
    end
  end
end
