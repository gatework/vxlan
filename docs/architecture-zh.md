# VXLAN 业务与实现边界

当前实现是独立 Ruby gem，不依赖 Rails、数据库或 Motor。它把设备证据、业务判断、候选变更、设备执行分开；宿主决定清单、凭据、报告目录和执行时机。使用入口见 [CLI 说明](../bin/README.md)，设备操作规则见 [修复建议](remediation.md)。

## 业务链路

```text
CLI Options：配置 + 本批有效环境 + 显式 Fabric 策略
  → Collect：设备选择、并发、逐设备结果和报告
  → Connector：独占操作租约与会话生命周期
  → Collector / CtxDriver::Reader：同设备顺序读取
  → CiscoNxos::Profile / Parsers：命令解析与证据完整性
  → Observation / Snapshot：不可变事实
  → Recommendations + Fabric::Review：本机诊断与共同业务比较
  → Report：总览、设备诊断、证据、可选脚本、聚合计划
  → Apply：单项选择、交互确认、重读、逐条记账、配置回读
```

`collect`、`parse`、`review` 不下发业务配置。`--scripts` 只导出建议；只有 `apply --plan plan.json --item ID` 可以进入变更链路。cfg 是审阅产物，不能作为任意脚本交给 apply 执行。

## 领域职责

| 对象 | 负责的知识 | 不承担的职责 |
| --- | --- | --- |
| `Config` / `RuntimeParser` | 平台、型号及维度解析，返回 Observation | 清单、凭据、设备连接 |
| `CiscoNxos::ConfigurationState` | 一次解析的可变状态、关联归约 | 跨设备基线或变更意图 |
| `Observation` / `Snapshot` | 事实、完整性、来源摘要、时间与不可变身份 | 宣告网络健康 |
| `Config::Review` | 完整配置内 VLAN/NVE/EVPN/VRF 关系 | 运行可达性和部署意图 |
| `Config::Evidence` | 保存快照中唯一、外层及记录层均完整的配置证据 | 补全缺失字段或替调用者猜测完整性 |
| `Fabric::Scope` | 显式 Fabric/角色、唯一成员归属、覆盖缺口 | 根据设备名猜测角色 |
| `Service::Catalog` | 联合 VLAN/NVE/EVPN 识别业务，保留不完整部署；归一化 RT 与有效 NVE 组播 | 推断所有设备都应部署业务 |
| `Fabric::Review` | 同角色共同 VNI 的网关、ACL、承载、路由比较；Fabric 内网段冲突 | 以多数票选择策略或删除保护 |
| `Service::Mapping` | 用完整一致对端证明本机唯一缺失 VLAN/VNI 关联，返回满足前提的计划对象 | 根据 VNI 数字编码猜 VLAN |
| `SubnetIndex` | 单设备 SVI 按 VRF、地址族和前缀查询重叠，保留重复地址及来源顺序 | 将非法地址判为无冲突、替代变更执行前检查 |
| `AclPolicy` | 有序转发规则与已解析地址组的不可变策略身份 | 把未知依赖当作空策略、选择权威基线 |
| `ChangePlan` | 唯一构造入口、不可变参数与命令、配置上下文保持不变的约束 | 任意 CLI、连接会话、自动重试或自动回退 |
| `ChangePlan::VlanVni` / `SviGateway` / `SviAcl` | 各自业务增量的参数校验、命令、执行前提、目标回读和允许变化的字段 | 重复判断其他动作类型 |
| CLI `Report` / `Apply` | 产物发布、交互确认、执行记账 | 将配置回读等同业务流量验收 |

解析状态可以可变；对外交付的 Observation/Snapshot 深复制并冻结事实。解析器使用 Symbol 键，报告和计划使用 JSON 字符串键；审查输入是保存后的设备文档。不要把解析状态、报告文档和执行计划混用。

子职责的目录与常量对应。`CLI::Report` 持有公共 `CtxRunner::Report` 和领域 `CLI::ReviewPublisher`，前者管理私有存储、检查点及发布恢复，后者合并建议并组织本次批次的产物。`CLI::Review::Report` 与 `CLI::Review::Fabric` 只格式化显式传入的数据。宿主通过 `CLI::Report` 调用 `build_review`、`write_review`、`finish_review` 与 `fabric_text`，无需混入内部模块。`CLI::Connector` 保持采集会话的生命周期，`CLI::ApplySession` 适配单项变更的读写回执。

原先直接混入格式化模块的宿主应持有一个批次对应的 `CLI::Report` 实例，用它调用上述入口和 `review_collected_fabric`。`display_fabric_value` 已改为私有方法。需要完整文本时调用 `fabric_text(audit, documents)`，需要单项值时从审查结果的 `:findings` 读取结构化证据。

`Fabric::Review` 每次调用创建独立的 `ReviewContext`，由 `GatewayReview`、`AclReview` 和 `SubnetReview` 分别处理网关与关联、ACL 及跨 VNI 网段重叠。角色上下文只在本次审查内共享输出。导出结果与输入容器解除共享并深冻结，读取未命中主机可用 `result[:device_items].fetch(host, [])`。

## 采集和配置来源

参数优先级统一为命令行 > 进程环境 > YAML > `.env` > 内置默认值。文件按系统目录、用户配置目录、脚本目录、启动目录、显式文件逐层覆盖，数组整体替换，文件中的相对路径以各自来源目录为准。`.env` 合并到本批独立环境；凭据、Netdisco 与参数共享该有效环境，不改写调用者 ENV。Fabric 策略在连接前验证并固定，文件中途改变不影响本批。

静态设备和 Netdisco 来源互斥。先统一校验设备身份、筛选与重复地址，再连接。不同设备并行，同设备命令串行。`Collector` 在读取平台或回调任何连接器方法前固定目标、Fabric、型号和维度。`collect` 通过注入的连接器执行开关会话流程，`collect_session` 借用已有会话，由调用者负责生命周期。原生适配器在操作租约内执行，核心库不实现 SSH、提示符或重连。

`CLI::Collect` 交给 `connector_factory` 的设备身份和共享 SSH 参数值已经深冻结。工厂可以在本次调用独有的参数 Hash 里替换选项。需要修改字符串时先复制，避免更改批次登记的地址或其他设备的凭据。`CLI::Connector` 在构造时固定目标和登录参数。如另传 `:host`，必须与设备地址一致。传输对象、日志器和事件回调仍使用调用方提供的实例。

注入连接器必须只回调一次会话。重复回调不会重采或覆盖首次事实，批次记录 `session_reentered` 并保持失败；没有回调记录 `session_not_opened`。

配置先于依赖它的运行维度读取，结果保持用户请求顺序。只有完整配置证明功能未启用时才接受相应空表；空正文不能普遍解释为无数据。BGP 非空表必须有明确 EVPN 作用域，矛盾路由身份隔离整个作用域；CDP 单值冲突不可由后续声明恢复；NVE 复制地址须为已知标记或合法组播地址。断链后保留首次错误和 skipped 标记，不重放命令。关闭失败保留已获取事实，并使采集状态失败。线程异常或取消先回收本批线程，再结束批次。

## 从事实到业务建议

业务身份是显式 Fabric、角色和已部署 VNI。Leaf 与 Border 分别比较，Spine 出现业务承载时提示角色冲突。VLAN/NVE/EVPN 任一事实均可证明业务已开始部署；缺环节不等于未部署。未部署设备只列覆盖差异，不自动铺开业务。

本机建议、Fabric 审查与执行计划通过 `Config::Evidence.complete_record(document)` 取得已保存的配置。采集与执行回读通过 `Config::Evidence.complete_observation_record(observation)` 校验尚未序列化的记录。两个入口都要求外层完整、恰有一条记录且内层配置审查完成。缺少审查状态、部分解析或多份配置都需要补采。离线入口还校验规范主机地址及快照目标，避免不同身份写入同一设备方案。

ACL 比较包含方向、有序规则及引用地址组成员；保持相对顺序的重新编号和 remark 不改变转发语义。重复或非法序号不能得到策略身份。`AclPolicy.resolve` 对完整已知规则返回不可变值，对未知规则或依赖返回 nil；明确的空 ACL 与未知策略分别表达。缺失、空组、未知依赖不能证明策略一致。`portgroup`、`object-group` 与 `time-range` 的依赖尚未建模，引用这些依赖的 ACL 即使文本相同也会报告依赖未验证，并阻断自动候选。同名不同内容保留为待决，少数节点有 ACL 也不能推导多数节点应该撤销保护。补建 ACL 还需检查其他接口的既有引用，防止单项操作激活共享定义。

网关及关联补齐需要明确 VRF、Anycast 身份与唯一地址，并检查全 Fabric 同 VRF 的跨 VNI 网段重叠，包含不同掩码的包含关系；多台 Anycast 的相同网段证据先合并。纯二层业务仍比较 VLAN 映射，同一设备重复映射也须报告。NVE 复制方式包括继承的全局组播；EVPN 与租户 RT 归一化后比较。角色、证据、承载或路由声明冲突会阻止相关变更生成。

建议状态分为 candidate、blocked、investigate。candidate 仍需确认业务意图，不能直接代表批准基线。跨设备建议合并到本机诊断后才生成最终产物，已被可靠增量解决的同一缺项不再重复标为无法推导。

`ChangePlan.build(change)` 只在输入边界判别一次动作类型，拒绝未知类型、未声明字段和非法参数；构造时复制并冻结参数、命令与回退。各子类维护自身不变量，不在多个调用层重复分支。`ChangePlan.candidate(change, config:)` 供推导使用：前提不足返回 nil，保留待核实诊断。报告边界使用 `to_h` 导出普通数据；不序列化 Ruby 对象标识。

## 下发与结果确认

下发只接受带 SHA256 校验文件的聚合计划和明确的 item。用户在真实终端审阅目标、前提、影响、命令与回退，准确输入包含目标、批次摘要和 item 的确认文本后，才连接设备。不存在 `--yes` 或管道确认入口。

交互确认前从文件构造并固定一个计划对象，核对文件中的命令与回退；连接后重读完整目标配置，对比计划指纹并重新检查动作前提。确认、发送和回读使用同一对象，命令不会在确认后因输入修改而改变。执行器复制并冻结前后配置，避免会话读取器复用容器而覆盖执行前事实。一次操作只允许一次会话回调；没有回调、回调重复或没有完成配置回读，都不能报告成功。

每条命令前持久化意图，返回后记录回执；任一步骤失败或中断立即停止。开始发送后出现不确定结果保持 uncertain，不自动重试、回退或保存 running-config。配置验收和会话收尾完成后才记录 configuration_verified，仍需业务流量验收。

回读复验动作的不变量：空 SVI 补网关必须恰为计划中的单个地址，且无同 VRF 网段重叠；VLAN/VNI 关联保持 VNI 唯一；新建 ACL 不得激活所选接口和方向以外的引用。这些谓词由生成前提与回读共用，不能仅凭目标字段出现就报告成功。

`plan.satisfied?(after, before:)` 必须同时提供执行前事实，且起点本身须满足 `plan.eligible?(before)`。除所选动作允许的字段外，已建模配置保持一致，包含既有 ACL、Anycast MAC、MTU、接口和承载。原始配置摘要、审查诊断和由事实推导的网段关系会随合法增量变化，不参与这项上下文比较；ACL 序号与备注仍按转发语义比较。额外漂移使结果保持 uncertain。

目标设备指纹覆盖解析出的配置事实。跨设备参考来自审查批次，apply 当前只重读目标设备，参考设备的新鲜度、设备版本和业务意图仍须确认人核对；该边界不保证跨设备事务或阻止其他运维人员同时修改设备。

## 产物与性能

日常入口为 summary.txt → devices/*.txt → scripts/*.cfg；evidence/*.json 供程序重放，plan.json 保存全部诊断、Fabric 对比和有限增量。无候选命令不生成空 cfg，无 Markdown 报告。目录 0700、文件 0600。文件及新建目录的父目录均同步，批次目录同步失败时 apply 不连接设备。先发布 incomplete 检查点，最后提交最终摘要；保存失败不能伪装为采集成功。

业务目录预先按 VNI 索引 VLAN 映射，批次收尾按 host 索引已完成设备，地址组按序号索引查重。一次角色组审查按设备和 ACL 名称解析策略并复用；网关冲突查询按设备建立 SVI 网段索引，覆盖相等、包含和被包含的前缀，保留 VRF、VNI 和排除接口边界。相关范围中的非法地址仍使审查失败，不因索引跳过；下次审查重新建立索引，避免输入变化后复用旧事实。跨设备前提成立后才构造候选计划。补挂已有 ACL 无需为每个 SVI 重扫全设备引用；新增定义仍核对全部既有引用，并在被阻断时展示受影响接口。生成计划时每台设备仅计算一次配置指纹，聚合变更原地合并；采集和审查共用设备文件命名方法。并发仅用于独立设备；解析及规则比较保持纯本地计算。性能样例 `benchmark/tables.rb` 校验结果后报告耗时和分配量，合成基准不代表真实网络时延。

## 验证入口

采集宿主直接复用 `Net::Connector::Parallel::Pool` 和 `Net::Connector::Resources`，不维护独立线程池或资源预算。资源不足在创建批次报告和连接设备前失败；预算按筛选后活跃设备数计算。公共执行器保序交付、停止并回收取消的任务，Collector 保持每台设备顺序读取。纯解析核心不加载传输库；公共配置、进度及执行依赖仅由 CLI 按需加载。

- `bundle exec rake`：解析、生命周期、CLI、审查、建议、交互执行、报告故障与取消测试，代码检查及离线示例。
- `bundle exec ruby script/verify_contracts.rb`：隔离副本中的定向契约变异，原工作树不被修改。
- `bundle exec ruby -Ilib benchmark/tables.rb`：多规模本地解析及引用构建。
- `bundle exec rake build` 后，在 Bundler 外运行 `ruby script/verify_package.rb pkg/vxlan-VERSION.gem`，核对包内容、独立安装、正式命令与离线报告布局。未发布依赖的参数顺序见[发布说明](release.md)。

本地 PTY 和合成回执验证连接器及失败边界，不等于真实设备写入测试。实机只读配置重采、历史运行表重放、合成测试分别记录来源与时间，不能相互替代。
