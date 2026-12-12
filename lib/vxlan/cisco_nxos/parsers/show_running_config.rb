# frozen_string_literal: true

require "digest"
require "ipaddr"
require_relative "../syntax"
require_relative "../syntax/interfaces"
require_relative "../syntax/routing"
require_relative "../syntax/policies"
require_relative "../document"
require_relative "../configuration_state"
require_relative "../../config/review"
require "ctx_parser/configuration"
require "ctx_parser/values"

module Vxlan
  module CiscoNxos
    module Parsers
      # 按 NX-OS 缩进确定作用域；相关语法不受支持时保留部分结果。
      class ShowRunningConfig < CtxParser::Configuration
        include Syntax::Interfaces
        include Syntax::Routing
        include Syntax::Policies

        private

        # 解析运行配置，不依赖传输或资产清单。
        def parse_output(text, complete:)
          configuration_state = CiscoNxos::ConfigurationState.new
          @issues = configuration_state.issues
          @conflicts = {}
          @policy_sequences = {}
          @policy_sources = {}.compare_by_identity
          @sources = {}
          @global_scopes = {}
          @setting_sources = {}.compare_by_identity
          @configuration_conflict_count = 0
          @feature_sources = []
          @disabled_feature_sources = []
          data = configuration_state.data
          begin
            blocks = read_configuration(text, comments: /\A!/, boundaries: /\Aend\z/, document_class: Document)
          rescue EncodingError
            return CtxParser::Result.new(status: :partial, issues: [ { code: :invalid_encoding } ])
          end
          blocks.each { |block| parse_block(block, data) }
          @issues.concat(document.issues)
          finalize_policies(data)
          # 所有声明读取完毕后再关联模板与网段，避免配置先后顺序改变关联结果。
          configuration_state.finalize_facts
          @feature_sources.each { |block, feature| capture(block, feature, [ :features, data[:features].index(feature) ]) }
          @disabled_feature_sources.each { |block, feature| capture(block, feature, [ :disabled_features, data[:disabled_features].index(feature) ]) }
          data[:config_digest] = Digest::SHA256.hexdigest(@cursor.lines.map(&:raw).reject { |line| line.strip.empty? || line.lstrip.start_with?("!") }.map(&:rstrip).join("\n"))
          @issues << { code: :output_incomplete } unless complete
          status = @issues.empty? ? :complete : :partial
          data[:review_status] = status
          data[:review_findings] = Vxlan::Config::Review.new(data).call(complete: status == :complete)
          CtxParser::Result.new(status: status, records: [ data ], issues: @issues)
        end

        # 分派单个配置块，同时保留来源作用域。
        def parse_block(block, data)
          analyze(block) { parse_setting(block, data) }
        rescue Syntax::InvalidValue
          # analyze 已标记最内层无效来源，诊断沿用对外的配置块起始行。
          @issues << { code: :invalid_configuration_value, line: block.line }
        end

        # 在所属父级配置作用域内解释一项支持的设置。
        def parse_setting(block, data)
          case block.text
          when /\Ahostname (\S+)\z/
            name = $1
            store_global_scope(data, :hostname, block, empty: nil, duplicate_code: :duplicate_hostname) { name }
          when /\Afeature (.+)\z/
            data[:features] << $1
            @feature_sources << [ block, $1 ]
          when /\Ano feature (.+)\z/
            data[:disabled_features] << $1
            @disabled_feature_sources << [ block, $1 ]
          when /\Ainterface breakout module (\d+) port (\d+) map (\d+g-\d+x)\z/
            module_id, port, mapping = integer($1, 1..65_535), integer($2, 1..65_535), $3
            key = "#{module_id}/#{port}"
            store_unique_fact(data[:breakouts], key, block, path: [ :breakouts, key ]) { { module_id: module_id, port: port, map: mapping } }
          when /\Ainterface (\S+)\z/ then parse_interface_block(block, data, name: $1.sub(/\Avlan/i, "Vlan"))
          when /\Avlan ([\d,-]+)\z/ then parse_vlan_block(block, data, selection: $1)
          when /\Avrf context (\S+)\z/ then store_unique_fact(data[:vrfs], $1, block, path: [ :vrfs, $1 ]) { vrf(block) }
          when "evpn" then parse_evpn_block(block, data)
          when /\Avpc domain (\d+)\z/
            identifier = $1
            store_global_scope(data, :vpc_domain, block, empty: nil, duplicate_code: :duplicate_vpc_domain) do
              id = integer(identifier, 1..1000)
              vpc(block).merge(id: id)
            end
          when /\Arouter bgp (\d+)\z/
            identifier = $1
            store_global_scope(data, :bgp, block, empty: {}, duplicate_code: :duplicate_bgp_process) do
              asn = integer(identifier, 1..4_294_967_295)
              routing(block, protocol: :bgp).merge(asn: asn)
            end
          when /\Arouter ospf (\S+)\z/ then store_unique_fact(data[:ospf], $1, block, path: [ :ospf, $1 ]) { routing(block, protocol: :ospf) }
          when /\Aip prefix-list / then prefix_list(block, data[:prefix_lists], family: "ipv4")
          when /\Aipv6 prefix-list / then prefix_list(block, data[:ipv6_prefix_lists], family: "ipv6")
          when /\Aroute-map (\S+) (permit|deny) (\d+)\z/
            name, action, sequence = $1, $2, integer($3, 1..65_535)
            entries = (data[:route_maps][name] ||= [])
            policy_entry(block, collection: :route_maps, name: name, sequence: sequence, entries: entries) { route_map(block).merge(action: action, sequence: sequence) }
          when /\Aobject-group ip address (\S+)\z/
            name = $1
            store_unique_fact(data[:address_groups], name, block, path: [ :address_groups, name ]) { address_group(block) }
          when /\Aip access-list (\S+)\z/ then parse_acl_block(block, data, name: $1)
          when /\Aip route /
            data[:static_routes] << scope(block, [ :static_routes, data[:static_routes].size ]) { static_route(block) }
          when "nv overlay evpn", "no nv overlay evpn"
            assign(data, :nv_overlay_evpn, block.text == "nv overlay evpn", block)
            capture(block, data[:nv_overlay_evpn], [ :nv_overlay_evpn ]) if data.key?(:nv_overlay_evpn)
          when /\Afabric forwarding anycast-gateway-mac (\S+)\z/
            mac = $1
            Syntax.parse_value { CtxParser::Values.mac_address(mac) }
            assign(data, :anycast_mac, mac, block)
            capture(block, data[:anycast_mac], [ :anycast_mac ]) if data.key?(:anycast_mac)
          when /\A(?:interface|vlan|vrf|router|vpc|evpn|feature|ip prefix-list|ipv6 prefix-list|route-map)\b/ then issue(block)
          when /\A(?:%|ERROR:|Invalid command|--More--)/i then issue(block, :invalid_command_output)
          else
            check_unhandled(block)
          end
        end

        # NVE 是全局单例，其余接口按名称关联并保留冲突来源。
        def parse_interface_block(block, data, name:)
          if name.match?(/\Anve\d+\z/i)
            store_global_scope(data, :nve, block, empty: { members: {} }, duplicate_code: :multiple_nve_interfaces) { nve(block).merge(interface: name) }
          else
            store_unique_fact(data[:interfaces], name, block, path: [ :interfaces, name ]) { interface(block) }
            settings = data[:interfaces][name]
            # VRF 歧义不能等同于默认 VRF；排除此接口，阻止跨接口借址和网段推导。
            if settings && @setting_sources.fetch(settings, {}).key?(:vrf) && !settings.key?(:vrf)
              exclude_conflicted_scope(data[:interfaces], name, block)
            end
          end
        end

        # VLAN 范围先校验，汇总行不单独建立映射。
        def parse_vlan_block(block, data, selection:)
          ids = selection.split(",", -1).flat_map do |part|
            raise Syntax::InvalidValue unless /\A\d+(?:-\d+)?\z/.match?(part)
            first, last = part.split("-").map { |value| integer(value, 1..4094) }
            raise Syntax::InvalidValue if last && last < first
            (first..(last || first)).to_a
          end.uniq
          # NX-OS 先输出 VLAN 汇总，再输出各 VLAN 的独立配置块。
          return if block.children.empty?

          mappings = block.children.select { |child| child.text.start_with?("vn-segment") }
          ids.each do |id|
            store_unique_fact(data[:vlan_vnis], id, block, path: [ :vlan_vnis, id ]) do
              raise Syntax::InvalidValue if mappings.size > 1
              vni = mappings.first && analyze(mappings.first) { integer(mappings.first.text.delete_prefix("vn-segment "), 1..16_777_215) }
              raise Syntax::InvalidValue if vni && ids.size != 1
              vni
            end
          end
          block.children.each { |child| ignore(child) unless mappings.include?(child) }
        end

        # 逐 VNI 捕获 EVPN 声明，非法子块保留本行诊断。
        def parse_evpn_block(block, data)
          analyze_children(block) do |child|
            if (match = /\Avni (\d+) (l[23])\z/i.match(child.text))
              id = integer(match[1], 1..16_777_215)
              store_unique_fact(data[:evpn], id, child, path: [ :evpn, id ]) { vrf(child, address_families: false).merge(type: match[2].downcase) }
            else
              issue(child)
            end
          end
        end

        # ACL 仅保留转发规则，重复序号使整份定义不可用于变更。
        def parse_acl_block(block, data, name:)
          entries = block.children.filter_map do |child|
            analyze(child) do
              next ignore(child) if /\A(?:(?:\d+ )?remark\b|statistics per-entry\z)/.match?(child.text)
              match = /\A(\d+) (permit|deny) (.+)\z/.match(child.text)
              if match
                { sequence: integer(match[1], 1..4_294_967_295), action: match[2], expression: match[3] }
              else
                issue(child)
                nil
              end
            end
          end
          store_unique_fact(data[:acls], name, block, path: [ :acls, name ]) do
            raise Syntax::InvalidValue unless entries.map { |entry| entry[:sequence] }.uniq.size == entries.size
            entries
          end
        end

        # 解析 VRF 定义及其 VNI 或 route-target 关联。
        def vrf(block, address_families: true)
          values = { route_targets: [], routes: [] }
          analyze_children(block) do |child|
            case child.text
            when /\Avni (\d+)\z/ then assign(values, :vni, integer($1, 1..16_777_215), child)
            when /\Ard (\S+)\z/ then assign(values, :rd, $1, child)
            when /\Aroute-target / then values[:route_targets] << route_target(child)
            when /\Aaddress-family (.+)\z/
              family = $1
              next issue(child) unless address_families && %w[ipv4\ unicast ipv6\ unicast].include?(family)

              targets_start = values[:route_targets].size
              exports_start = values.fetch(:exports, []).size
              analyze_children(child) do |setting|
                case setting.text
                when /\Aroute-target / then values[:route_targets] << route_target(setting).merge(address_family: family)
                when /\Aexport vrf default(?: (\d+))? map (\S+)( allow-vpn)?\z/
                  limit, route_map, allow_vpn = $1, $2, !$3.nil?
                  (values[:exports] ||= []) << { vrf: "default", prefix_limit: limit && integer(limit, 1..2_147_483_647),
                    route_map: route_map, allow_vpn: allow_vpn, address_family: family }
                else issue(setting)
                end
              end
              values[:route_targets].drop(targets_start).each_with_index do |target, index|
                capture(child, target, @source_path + [ :route_targets, targets_start + index ])
              end
              values.fetch(:exports, []).drop(exports_start).each_with_index do |export, index|
                capture(child, export, @source_path + [ :exports, exports_start + index ])
              end
            when /\Aip route /
              values[:routes] << scope(child, @source_path + [ :routes, values[:routes].size ]) { static_route(child) }
            when /\Adescription / then ignore(child)
            else issue(child)
            end
          end
          values
        end

        # 归一化 route-target 方向及地址族作用域。
        def route_target(block)
          match = /\Aroute-target (import|export|both) (\S+)( evpn)?\z/.match(block.text)
          raise Syntax::InvalidValue unless match
          { direction: match[1], target: match[2], evpn: !match[3].nil? }
        end

        # 解析 vPC 域配置，不推断运行可用性。
        def vpc(block)
          values = { peer_keepalive: {}, virtual_peer_link: {}, peer_gateway: false, peer_switch: false, layer3_peer_router: false }
          analyze_children(block) do |child|
            case child.text
            when /\Apeer-keepalive (.+)\z/ then assign(values, :peer_keepalive, parse_keyword_pairs($1, %w[destination source vrf]), child)
            when /\Avirtual peer-link (.+)\z/ then assign(values, :virtual_peer_link, parse_keyword_pairs($1, %w[destination source dscp]), child)
            when "peer-gateway" then values[:peer_gateway] = true
            when "peer-switch" then values[:peer_switch] = true
            when "layer3 peer-router" then values[:layer3_peer_router] = true
            when "fast-convergence" then ignore(child)
            when /\A(?:role priority|system-priority|auto-recovery|delay restore|ip arp synchronize)\b/ then ignore(child)
            else issue(child)
            end
          end
          values
        end

        # 提取支持的键值配置对。
        def parse_keyword_pairs(text, allowed)
          words = text.split(" ")
          raise Syntax::InvalidValue unless words.size.even? && (words.each_slice(2).map(&:first) - allowed).empty?
          values = words.each_slice(2).to_h.transform_keys(&:to_sym)
          raise Syntax::InvalidValue unless values.size == words.size / 2
          %i[source destination].each { |key| values[key] = ip_address(values[key]) if values[key] }
          integer(values[:dscp], 0..63) if values[:dscp]
          values
        end

        # 归一化静态路由及可选下一跳属性。
        def static_route(block)
          words = block.text.split(" ")
          raise Syntax::InvalidValue if words.size < 4
          validate_static_next_hop(words.drop(3))

          { prefix: ipv4_prefix(words[2]), next_hop: words[3], options: words.drop(4).join(" ") }
        end

        # IP route 的下一跳是 IPv4 或出接口；接口分词形式不能误当作地址拒绝。
        def validate_static_next_hop(words)
          hop = words.first
          interface = /\A(?:ethernet\d+(?:\/\d+){1,2}(?:\.\d+)?|port-channel\d+(?:\.\d+)?|vlan\d+|mgmt\d+|null0)\z/i
          offset = if interface.match?(hop)
            1
          elsif /\A(?:ethernet|port-channel|vlan|mgmt|null)\z/i.match?(hop)
            raise Syntax::InvalidValue unless words[1] && interface.match?(hop + words[1])

            2
          else
            0
          end
          hop = words[offset]
          # 出接口之后可直接跟已有选项；其余词须先作为 IPv4 下一跳校验。
          return if offset.positive? && (hop.nil? || /\A(?:name|tag|track|vrf|\d+)\z/.match?(hop))

          raise Syntax::InvalidValue unless IPAddr.new(ip_address(hop)).ipv4?
        end

        # 解析十进制整数，并校验声明的边界。
        def integer(value, range)
          raise Syntax::InvalidValue unless value.is_a?(String)
          Syntax.parse_value { CtxParser::Values.integer(value, min: range.min, max: range.max) }
        end

        # 校验并归一化 IPv4 或 IPv6 主机地址，不接受网络前缀。
        def ip_address(value)
          Syntax.parse_value { CtxParser::Values.ip_address(value, allow_zone: true) }
        end

        # 归一化已配置的网络前缀及所属地址族。
        def network_prefix(value, family: nil)
          unless value.is_a?(String) && /\A[0-9a-f:.]+\/\d+\z/i.match?(value)
            raise Syntax::InvalidValue, "A network prefix is required"
          end
          network = Syntax.parse_value { IPAddr.new(value) }
          raise Syntax::InvalidValue if family == "ipv4" && !network.ipv4? || family == "ipv6" && !network.ipv6?

          "#{network}/#{network.prefix}"
        end

        # 校验网络前缀，不静默修正错误语法。
        def ipv4_prefix(value, preserve_host_bits: false)
          Syntax.parse_value { CtxParser::Values.ipv4_prefix(value, preserve_host_bits: preserve_host_bits) }
        end

        # 单值配置可重复确认，冲突后移除歧义字段并使两端来源失效。
        def assign(values, key, value, block)
          sources = (@setting_sources[values] ||= {})
          if sources.key?(key) && (!values.key?(key) || values[key] != value)
            @cursor.mark(sources.fetch(key).index, state: :invalid)
            values.delete(key)
            @configuration_conflict_count += 1
            issue(block, :conflicting_configuration_value)
          else
            sources[key] ||= block
            values[key] = value
          end
        end

        # 排除身份后保留冲突状态，后续重复块不能重新恢复歧义事实。
        def exclude_conflicted_scope(collection, key, block)
          collection.delete(key)
          @conflicts[[ collection.object_id, key ]] = true
          issue(block, :conflicting_configuration_value)
        end

        # 全局单例共享唯一身份规则，歧义后恢复空形状供下游安全读取。
        def store_global_scope(data, key, block, empty:, duplicate_code:)
          store_unique_fact(@global_scopes, key, block, path: [ key ], duplicate_code: duplicate_code) { yield }
        ensure
          data[key] = @global_scopes.fetch(key, empty)
        end

        # 保存唯一身份的事实及来源；重复身份整体排除，后续声明不能恢复。
        def store_unique_fact(hash, key, block, path:, duplicate_code: :duplicate_identity)
          identity = [ hash.object_id, key ]
          if hash.key?(key) || @conflicts[identity]
            @configuration_conflict_count += 1
            @conflicts[identity] = true
            hash.delete(key)
            @cursor.mark(@sources[identity].index, state: :invalid) if @sources[identity]
            issue(block, duplicate_code)
            return
          end
          @sources[identity] = block
          hash[key] = scope(block, path) { yield }
        rescue Syntax::InvalidValue
          @conflicts[identity] = true
          hash.delete(key)
          raise
        end

        # 忽略无关系统设置，但不将位置错误的已建模语法视为完整。
        def check_unhandled(block)
          pending = [ block ]
          until pending.empty?
            entry = pending.pop
            if /\A(?:no )?(?:hostname|interface|vlan|vrf|router|vpc|evpn|feature|object-group|ip address|ip router ospf|ip access-group|ip prefix-list|ipv6 prefix-list|ip access-list|route-map|vn-segment|member vni|route-target|channel-group|fabric forwarding|mtu|ip unnumbered|ip ospf network|switchport mode|switchport access vlan|ip forward|ipv6 address)\b/.match?(entry.text)
              issue(entry)
            else
              @cursor.mark(entry.index, state: :ignored)
            end
            pending.concat(entry.children.reverse)
          end
        end

        # 忽略已知叶子语句时，不能隐藏其嵌套配置作用域。
        def ignore(block)
          @cursor.mark(block.index, state: :ignored)
          pending = block.children.dup
          until pending.empty?
            child = pending.pop
            issue(child)
            pending.concat(child.children)
          end
          nil
        end

        # 将稳定诊断代码关联到对应来源行。
        def issue(block, code = :unsupported_configuration)
          @issues << { code: code, line: block.line }
          state = code == :unsupported_configuration ? :unsupported : :invalid
          @cursor.mark(block.index, state: state)
        end

        # 已知叶子语句不能静默容纳另一条已建模配置命令。
        def unparsed_child(block) = check_unhandled(block)
      end
    end
  end
end
