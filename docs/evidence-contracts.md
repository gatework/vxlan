# 证据契约与验收记录

## 配置唯一性与空回显

配置维度必须为 `complete`，记录数组长度必须恰为一，且该条记录的 `review_status` 为 `complete`，才允许推导缺失或构造计划。数组中的 `nil` 或 `false` 也计入长度。契约变异 `single-reviewed-record` 专门检查将长度判断替换成无块 `one?` 后是否会误接收多条记录。

在同一会话中，只有已审查配置明确证明相应功能未配置、查询名称唯一、命令匹配且回执完整时，采集器才接受对应的空回显。空白只包括空格、水平制表符、LF 和 CRLF。孤立回车、NUL、损坏编码及其他控制字符交给原解析器诊断。无效配置编码返回 `partial` 和 `invalid_encoding`，不生成配置记录。

缺少 vPC 域时仍检查功能开关、接口成员和 peer-link。任一配置存在就保留查询，空回显不能证明未启用。聚合接口、聚合子接口和 `channel-group` 声明同样阻止将空端口聚合表解释为未配置。

`CiscoNxos::Syntax::InvalidValue` 仅表示输入值无效。配置解析沿用配置块的诊断行号，来源游标单独标记最内层的非法行。后续独立错误按自己的来源记录。来源捕获或 EVPN 行解码器自身的参数错误向上抛出，便于定位实现缺陷。

离线审查要求配置 JSON 使用解析器的标识格式。VLAN、NVE 成员和 EVPN 表的键使用无前导零的十进制字符串，已知 VNI 值使用整数。示例为 `"vlan_vnis": {"8": 10008, "9": null}`，其中 `null` 表示已观察到本地 VLAN 尚未映射。手工生成的旧文档应在副本中对照来源核实标识，避免自动转换造成键冲突或改变原证据指纹。

## EVPN summary evidence update (2026-10-23)

配置邻居总数在每个物理 VRF/AF 段内核对所有主表记录；缺失、额外记录和矛盾声明使证据为 partial。capable 与全部记录数不同，仅核对其不超过配置总数及重复声明一致性，不据它推断逐邻居健康。零配置邻居可证明空表；没有声明总数的历史格式仍按已有语法/完整采集契约处理。

管理关闭状态保留为 `shut_(admin)`；未建立会话显示的 AS 0 表达为 `remote_as: nil`，已建立行仍必须有合法非零 AS。路由类型表允许 PfxRcd 显示与主表一致的状态，保留 `prefixes_received: nil`，不以类型计数合计伪造总数。已知总数继续约束类型计数之和；缺失、重复、身份或状态不匹配的统计仍为 partial。后续重复主表头不会清除之前未完成的统计证据。

依据为 [Cisco NX-OS 9.3(x) 配置指南](https://www.cisco.com/c/en/us/td/docs/switches/datacenter/nexus9000/sw/93x/label-switching/b-cisco-nexus-9000-series-nx-os-label-switching-configuration-guide-93x/b-cisco-nexus-9000-series-nx-os-label-switching-configuration-guide-93x_chapter_01000.html) 中的管理关闭/soft reconfiguration 格式、[Cisco DevNet BGP CLI 参考](https://developer.cisco.com/docs/nx-api-cli-reference-for-the-cisco-nexus-9000-series-platform/bgp-commands/) 的 AS 0/Idle 与 dampening 格式，以及 [Cisco Multisite 排障文档](https://www.cisco.com/c/en/us/support/docs/switches/nexus-9000-series-switches/215780-troubleshoot-evpn-vxlan-in-multisite-env.html) 的主表与类型统计关联。最后一份材料明确列出对应边界网关为 N9K-C93108TC-FX、NX-OS 9.3(1)。测试使用保留地址重组的文档格式，不是新的实机采集，也不证明所有设备版本兼容。

现有解析测试验收上述边界。契约变异脚本在临时副本中检验本仓库实现，并复制当前 Bundler 选中的 Runner 库以验证已迁移的报告/执行契约；不改动已安装 gem，不隐式加载相邻源码。运行结果记录依赖来源和版本。历史证据与既有源样本继续保留如下。

本轮从代码规范审查收紧到三条纵向链路：解析事实与完整性、失败与报告收尾、声明规则一致性。方案见 [实施计划](superpowers/plans/2026-10-19-evidence-contracts.md)，约束见 [设计](superpowers/specs/2026-10-19-evidence-contracts.md)。已有 WIP 保留，未提交或发布。

## 来源与预期

新增样本和字面量预期见 `spec/fixtures/evidence/manifest.json`。每份样本带 SHA-256、命令、平台、转换说明及来源等级；预期不通过生产辅助方法生成。清单另记录 5 份历史 fixture 的哈希，来源统一标为 `historical_origin_unverified`，不能因测试名称包含 live 就当作已核实的实机样本。

BGP 样本从本机历史保存回显提取，清单原文 SHA-256 经独立审查在 17 份原始回显中唯一匹配。只去除已验证命令回显/提示符，替换 IPv4/AS 身份并规范化数据行空白，保留计数、时长与表边界；设备型号与版本未随来源记录，保持未知。

## 契约矩阵

| 边界 | 不变量 | 原始依据/输入 | 长期验收 |
| --- | --- | --- | --- |
| BGP 统计 | 已展示类型之和不得超过总前缀；允许未展示类型 | 保存回显派生 BGP 主表与统计表，人工逐列字面量预期 | evidence_contract_spec.rb；上下界和 Type-12；upper-bound 变异 |
| 配置身份 | 等价主机/动态前缀共享冲突身份，VRF 分离，事实键保留首次原文 | 合成对抗配置；沿用原 store_unique_fact 与来源失效机制 | evidence_contract_spec.rb；canonical-neighbor-key 变异 |
| 摘要收尾 | 文本未发布或最终 JSON 未提交时不能声明整批完成 | 真实临时文件、rename/fsync 故障注入 | report_spec.rb、collect_spec.rb；checkpoint/recovery 变异 |
| 取消与重复收尾 | 首次异常/取消优先；未提交失败保留安全检查点；旧成功摘要不能冒充新状态 | 最终 rename 后 Interrupt、后续 ENOSPC、重复 finish；Queue/Thread.raise 独立演练 | report_spec.rb、collect_spec.rb、parallel_spec.rb |

## 报告发布规则与能力边界

先原子发布 `incomplete`（或 `interrupted`）检查点，再发布人类可读文本，最后发布最终 JSON。文本显示证据状态并指向 JSON；JSON 为批次状态来源。检查点使用安全代码 `report_finalization_unconfirmed`，设备文件及已获取事实保持独立。

最终写入尚未替换时保留原检查点，避免多余恢复 I/O 反而破坏它。已经替换后同步失败或发生取消时，尽力恢复检查点；新一次 finish 若无法建立检查点，旧 complete 摘要尽力失效。恢复与删除均失败时 `Report#recovery_failed?` 为真，CLI 输出明确诊断，仍保留原始异常/退出码（持久化失败 2、取消 130），不重放设备查询。

**此协议不承诺存储拒绝所有恢复/删除时的绝对一致性。** 此时盘上旧 complete 仍可能存在，不能忽略本次非零退出码及恢复未确认诊断。删除也未增加目录同步保证，不能据此推断崩溃后的持久状态。两独立 gem 保留同构实现，未为去重引入新的共享依赖。

## 可复现验证

```sh
# 测试、静态检查、离线范例
bundle exec rake
# 临时副本定向植入错误，原工作树不受修改
bundle exec ruby script/verify_contracts.rb
```

变异运行先验证同一临时副本的基线通过，再要求植入错误后出现实际断言失败；语法/加载异常及零测试不算捕获。输出每个变异的检测结果与失败数。每个失败用例还检查异常类型，要求 RSpec 断言失败且没有非断言异常；各工具自带 NoMethodError 负向控制，确认它不会算作成功捕获。这是定向契约验证，不是全仓变异覆盖率。

```sh
# 只读回放本机已有完整回执，输出哈希和状态，不输出私有正文/设备路径
bundle exec ruby script/replay_evidence.rb /path/to/saved-captures bgp_neighbors
# 对比另一源码快照；输出含实际 library_root，脚本校验加载来源
EVIDENCE_LIBRARY=/path/to/baseline/lib bundle exec ruby script/replay_evidence.rb /path/to/saved-captures bgp_neighbors
```

本轮回放 17 份历史保存回显（17 complete）。原文包含命令回显和提示符，只有首行精确匹配已声明命令、末行符合单行提示符边界时才提取正文；原文/正文哈希分别记录。重构前后所有记录摘要、状态和诊断 **0 差异**。原始输入集合哈希：`0908195283f4ded37fef529396b007d74dc30590c78081de22c560daa290f07f`。私有原文及逐份结果仅保留本机临时目录，未进入仓库或安装包。

## 独立性与未验证范围

独立审查比较本轮起始源码快照与候选实现、重新验证样本预期，并额外复现真实线程二次取消及极端存储故障。新增别名仅为测试演练，不增加业务平台。没有新增设备采集；历史回放和官方样例不等于当前设备固件、SSH、AP 登录或生产部署验收。

## 本轮结果

Ruby 4.0.7：`bundle exec rake` 为 286 examples、0 failures，RuboCop 75 文件通过；4 个正式变异全部被断言捕获，1 个非断言异常负向控制正确排除。严格回放与起始快照 0 差异；独立审查的生产实现与验收工具问题均已复现并关闭。安装包已通过隔离安装、脱离源码加载、CLI/离线入口及打包文件清单验证。
