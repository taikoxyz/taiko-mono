# 收尾范围与证据边界

权威来源是 `source.json` 固定的主分支提交和 SPEC 字节。本文所称“收尾”
是三组有限接口检查的交付，不是整个 Etna 协议或旧 PR 的所有目标完成。
模型和 CFG、原始 TLC 结果及独立 review 共同构成证据；本表自身不是证明。

## 对应关系

| 选定结论                                                                                                              | SPEC 规则                                                                    | 模型入口            | 明确的外部前提                                                                                  |
| --------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- | ------------------- | ----------------------------------------------------------------------------------------------- |
| 块开始的 snapshot 先于本块交易；H 决定 H+2，X 的交易首次影响 X+3                                                      | STAKE-4.2-4..7; COMM-4.3-1/3/13                                              | `CommitteePipeline` | 输入的 L1 anchor 已认证；stock CometBFT 按给定 validator updates 工作。                         |
| 失败调用保留旧 snapshot 并转 fallback；miss 按父块 live seats 归属，处罚先于释放，top-up 可重新入席                   | CONS-3.4-7a; STAKE-4.1-13b/14a/14c/16; STAKE-4.2-5/6/6a; COMM-4.3-3a/8b/9/16 | `CommitteePipeline` | 小的整数 stake/权重实例，忽略签名传播和投票轮次；输入的缺签集合必须满足有效 commit 的权重门槛。 |
| 固定 job 在竞争 landing 后仍覆盖原始完整区间；实际 c 的内部 cut 必须同时匹配 EL、Comet 和 FI identity                 | LAND-6.1-2..13; PROOF-6.2-8..10; BATCH-6.3-8..14                             | `LandingRecovery`   | 证明、完整数据和身份认证被视为可信接口；不证明哈希函数或真实 guest。                            |
| recovery 执行时检查 generation/c/nonce/期限/授权参数，授权不冻结 landing，成功恢复保留当前 checkpoint 并固定新 origin | RECOV-8.3-3/7..19; RECOV-8.4-3/4                                             | `LandingRecovery`   | DAO 授权本身及 payload 有效性是前提；EVM revert、列表校验及重入实现不在此小模型内。             |
| 重启不抹去持久防双签状态；pending trust 与连续性丢失关闭 admission；新 generation 由本节点 finalized L1 认证          | RECOV-8.2-1..6; SYNC-9-4..14; START-10-6                                     | `SignerAdmission`   | WAL/前驱/恢复状态验证是明确的外部认证接口；不证明 stock replay、RPC/进程归属或认证实现。        |

## 如何验收

- 每个 `normal` 配置必须完整搜索结束；启用性质看 CFG，有限域看模型定义。
- `control` 必须触发所指定的不变量；其他报错不能替代预期反例。
- `witness` 需要一条非空的合法历史，避免禁用全部操作也能“通过”。
- 独立读者检查原始轨迹、正常结果和修复结果，而不只阅读 wrapper 的绿色输出。
- 整个小集合通过后仍只适用于这三份独立模型；没有建立它们的组合 refinement。

## 本轮实际结果

本轮用 Java 17、固定的 TLC 1.7.4、一个 worker、seed 1、512 MiB heap 和
每项 45 秒上限，执行全部 21 个配置。独立验证者和 reviewer 分别核对了
26 个输入哈希、正常日志和原始见证。12 项 wrapper 回归也已实际通过。

| 正常配置          | generated / distinct states | 剩余队列 | 本机耗时 |
| ----------------- | --------------------------- | -------- | -------- |
| CommitteePipeline | 198,344 / 70,130            | 0        | 4.718 s  |
| LandingRecovery   | 1,639,813 / 199,269         | 0        | 18.852 s |
| SignerAdmission   | 783,731 / 220,688           | 0        | 8.160 s  |

另有 11 个 control 触发各自指定性质，7 个 witness 找到目标历史。这三类
结果分开统计；见证和故障控制不计作额外的正常图证明。耗时只说明这台
机器的此次有限搜索，不是协议延迟或生产容量。

完整本机 receipt SHA-256：
`9625e6cefbba27d3a61b6bc8cb10e7748660b22cad9f13c523aca53d7728ff52`。
独立字面故障重放 summary SHA-256：
`e47393184c2b2459c894a586f8af6de9f8f60321bee82b44188431022ed8fead`。
CI 会另行产生带自身运行时间的 receipt，不能要求其 JSON 哈希等于本机
结果；应对照实际执行的 source/model/CFG/tool 输入哈希。

首个发布提交 `4dcb87a0` 的 [hosted CI](https://github.com/taikoxyz/taiko-mono/actions/runs/47288251260)
已通过。官方 artifact 的下载摘要已核对；其中 21 项原始结果和 26 个输入
哈希均与提交及本机执行一致。这个结果仍只适用于本表声明的有限范围。

## 有限实例与审查中补齐的盲区

| 模型              | 实际范围                                                                                                                                         |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| CommitteePipeline | 七块、两席、三把 key、最多两次成功 lifecycle 交易；初值 A12/B4；missLimit=2、releaseLimit=4、罚款 ceil(stake/4)；固定 fallback，三个阈值分支。   |
| LandingRecovery   | 高度 0..3、一个固定 job、一次竞争 landing、一次 recovery；两个 Comet 分支具有相同 EL 标签；nonce/time 的小域、可重新授权；FI cursor=i 代表路径。 |
| SignerAdmission   | 两个 generation、两种高度、每高度两个代表性有序 HRS 标记、两次 fresh signature、两个 session、一个新 checkpoint；认证实现是外部前提。            |

原来十二个 HRS 标记的 signer 正常图在 45 秒时未完成，原始日志保留为
INCONCLUSIVE。四标记实例不使用 VIEW、不固定事件顺序，也不追认原图。
本轮不主张一般 proposal/round/step 语义的缩小域提升定理。

整批检查最初绿色后，独立 reviewer 仍找到了后状态观测不足。独立验证者
实际重现过四种错误完整搜索后仍 PASS：拒绝 recover 却递增 nonce/generation，
以及 landing 保留旧 head 或写错 current。这些旧 receipt 保留为失败的
验证设计证据；当前断言已补齐并重新核对原始反例。

最终对 13 处隔离的字面 guard/写入修改进行了重放，包括上述四项、处罚
不扣款、错误 origin generation、错误 landing parent/suffix、提前委员会
更新和使用共享 generation 准入。全部在不改变 normal CFG 的情况下触发
`Safety`、TLC exit 12，正常 gate 返回失败。没有用解析错误或超时替代。
这组实验验证检查的灵敏度，不构成新的真实协议缺陷。

另一个审阅发现是合法行为被模型排除了：未使用的 domain 在第二次连接
时，本应能连续签同高度递增的 HRS。新增的第 21 个配置（一个 witness）实际经过
`Connect → Disconnect → Connect → GrantTrust → rank1 → rank2`，没有假借
第一条连接或 replay admission。源代码与实际轨迹均已独立复核。

## 历史工作如何处理

| 既有材料                                                    | 本轮处理                                              |
| ----------------------------------------------------------- | ----------------------------------------------------- |
| PR #22387 中更早 SPEC 版本的模型、native receipts、控制实验 | 保留原始版本归属，作为历史依据；未自动对齐本轮 SPEC。 |
| 十二个 Free safety 搜索，0/12 完整结束                      | 原目标仍 OPEN/INCONCLUSIVE，本轮小模型不关闭它们。    |
| 十四项 runtime WAITING 与十九项历史 INCONCLUSIVE            | 保留各自范围，不折算成完成百分比。                    |
| 原来的整体进度估计                                          | 不用作这轮的验收标准。                                |

## 仍然开放

真实合约、ABCI/client、EL 和 guest 对这些接口的实现一致性；签名字节和
密码学；完整 WAL replay 与进程/会话认证；任意金额的取整与完整 staking
生命周期；动态 fallback 全集合与任意规模委员会；全部 FI 路径和资源预算；
多 job、多个 generation、锚点延迟与全部模块的自由组合；在显式公平性和
可用性前提下的无界活性。有限见证、CI 和本轮小实例都不关闭这些义务。

在当前信任前提下没有发现反例，不等于协议已经被证明没有缺陷；故障注入
触发模型性质，也不自动构成真实协议缺陷。
