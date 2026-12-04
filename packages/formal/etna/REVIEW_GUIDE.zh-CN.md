# 怎样 review 这一小组 TLA+ 验证

目标是让协议 reviewer 看得出“到底检查了什么、结论有多大”。无需先学会
编写全部模型。先读一个具体交错，再对照动作、性质、CFG 和原始轨迹。

## 第一遍：用 recovery 理解建模

协议规则见定稿 SPEC 的 `RECOV-8.3-3/7/8`：授权绑定 generation、当前
checkpoint、nonce 和期限；授权不冻结 landing；recover 执行时再次检查。

一个值得检查的顺序是：

```text
checkpoint = 100
授权 recovery，参数绑定 checkpoint 100
竞争者提交有效 landing，checkpoint 变成 105
尝试执行原来的 recovery 授权
应拒绝；checkpoint、generation、nonce 不发生部分更新
```

这里的 100/105 只是解释用的标签，实际有限模型使用更小的高度域。
`LandingRecovery.tla` 是这组规则的入口。它同时需要允许没有竞争 landing
时的合法 recovery，否则“从不接受旧授权”可能仅仅因为 recovery 从未发生。

先回答三个问题，再看 TLC 是否通过：

1. `Next` 是否允许授权和执行之间插入 landing？如果模型禁止这个顺序，
   就没有检查我们担心的问题。
2. 接受条件是否对比执行时的状态？把参数在准备时检查过一遍不够。
3. 删除 checkpoint 检查后，观测性质是否真的失败？观测不能使用同一个
   fault 开关把检查本身也关闭。

读原始反例时，逐步检查变量变化和动作名称。一个模型反例还需对照协议：
是协议允许了错误，是模型表达错了，还是环境假设不成立？不要直接把每次
TLC 报错写成协议缺陷。

## 只需先认识这些记号

| 记号                            | 直觉                                                          |
| ------------------------------- | ------------------------------------------------------------- |
| `VARIABLES`                     | 这份模型追踪的状态；没有列出的现实信息可能被抽象掉了。        |
| `Init`                          | 允许的起点，不一定只允许一组初值。                            |
| `x' = x + 1`                    | 一个动作前后的状态关系；撇号表示下一状态的 x。                |
| `/\`、`\/`                      | 并且、或者。`Next` 中的或者通常表达可选事件。                 |
| `UNCHANGED x`                   | 这个动作不修改 x；检查有没有漏掉应保留或应变化的状态。        |
| `Spec == Init /\ [][Next]_vars` | 从初态出发，每一步满足 Next 或所有追踪变量保持不变。          |
| `INVARIANTS`                    | CFG 中实际启用的状态性质；只定义性质并不会让 TLC 自动检查它。 |
| `PROPERTY` / fairness           | 时间性质及其环境调度前提；安全性检查不自动证明最终会恢复。    |

TLC 穷举的是模型和 CFG 允许的有限状态空间。它不会自己补充没有建模的
动作，也不会把两把钥匙的结果自动推广到任意规模的委员会。

## 第二遍：读 CFG，再读结果

每个 CFG 的第一行写测试驱动的期望，第二行写类别：

```tla
\* EXPECT: PASS
\* KIND: safety
SPECIFICATION Spec
```

`EXPECT`/`KIND` 是 wrapper 读取的注释；TLC 的实际任务由下面的
`SPECIFICATION`、常量、`INVARIANTS` 等决定。两部分都要看。

- `safety`：完整探索正常模型，所有启用性质都保持。图必须搜索结束。
- `control`：故意移除一个关键规则，应违反指定性质。解析失败或违反
  `TypeOK` 不能替代我们要检测的旧授权错误。
- `witness`：写一个“目标状态从未到达”的性质，然后找到其反例，说明
  有一条历史能到达目标。它不证明所有公平执行最终到达目标。

用 README 的完整命令跑整个小集合。只看一个例子时加 `--case`；输出目录
中的 `receipt.json` 会标记这不是完整集合。先检查退出码、结果类别和
原始 `tlc.log`，再查看图是否结束、反例触发哪个性质、轨迹是否符合语义。

从仓库根目录，先把 README 的工具与输出变量设好，再跑这三个具体案例：

```sh
"$PYTHON" -I -S -B packages/formal/etna/check.py \
  --java "$JAVA" --tlc-jar "$TLA2TOOLS_JAR" --output-dir "$EVIDENCE_DIR" \
  --case LandingRecovery--normal \
  --case LandingRecovery--stale-recovery \
  --case LandingRecovery--stale-rejection-recovery
```

| 实际配置                                        | 模型选择与被检查性质                              | 如何解读                                     |
| ----------------------------------------------- | ------------------------------------------------- | -------------------------------------------- |
| `LandingRecovery--normal.cfg`                   | `Fault="none"`，`Safety` 的全部子性质             | 有限正常图必须搜索结束。                     |
| `LandingRecovery--stale-recovery.cfg`           | `Fault="stale-recovery"`，`RecoveryExecutionTime` | 错误接受旧 c 授权后，该性质应报错。          |
| `LandingRecovery--stale-rejection-recovery.cfg` | `Fault="none"`，`DenyStaleRejectionAndRecovery`   | 反例表示拒绝旧授权后仍能重新授权并合法恢复。 |

第三项原始见证的一段状态投影是：`Authorize` 在 c=0 捕获参数，`Compete`
把 c 推到 1，`Recover` 拒绝旧参数，然后再次 `Authorize`/`Recover` 成功。
读日志时核对 `s.auth.c`、`s.c`、`s.g`、`s.nonce`：拒绝后协议状态必须
完全不变，成功后 c 保持 1，generation/nonce 各递增一次。拒绝判定与
拒绝时不产生任何部分写入是两项不同的义务，都需要实际后状态断言。

## Reviewer 最有价值的四个质疑

1. **有没有把坏输入假设掉？** 例如“调用者总提交最新授权”是环境约束，
   不能替代合约在执行时拒绝旧参数。
2. **好路径真的存在吗？** 禁用所有操作也能满足许多安全性质。检查
   合法恢复、跨内部 checkpoint 的旧 job 成功落地，以及安全重启的见证。
3. **缩小状态是否保留了问题？** 重点看范围边界、固定动作顺序、状态
   合并、对称性和外部认证接口。剩余边界必须出现在 COVERAGE 中。
4. **检查能看见真实错误吗？** 关键 guard 删除、状态写错、旧状态复用后，
   必须得到对应性质的反例，不能只得到一个绿色的 wrapper 总结。

## 读完以后可以独立确认什么

对每一行覆盖结论，尝试不看作者总结地回答：

```text
哪条 SPEC 规则？
模型用哪些状态和动作表达？哪些事实只是外部假设？
哪个性质检查它？CFG 有没有实际启用？
参数范围多大？是否完整搜索？好路径有没有发生？
改坏哪个规则会出现什么反例？
这段证据还不能说明什么？
```

答案清楚后，再 review 委员会与 signer 模型。三者分别通过仍不等于它们
组合后的全协议已经验证，也不等于真实合约/client/guest 与模型等价。
本包的结束条件以这些可复核结论为准，不以“全协议完成百分比”为准。
