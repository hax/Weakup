# Weakup PR #12 事后回顾：一个合盖开关如何长成 root 状态机

> 范围：Weakup 的「合盖保持唤醒」功能
> Pull Request：[Zzzode/Weakup#12](https://github.com/Zzzode/Weakup/pull/12)
> 分支：`feature/closed-lid-sleep`（fork `hax/Weakup`）
> 归档时代码 head：`9028e9d`
> 处置：关闭 PR，不合并；保留分支作为参考
> 日期：2026-12-28

## 一、结论

这个功能的目标很小：让 Weakup 在合上 Mac 屏幕时保持唤醒，并在异常退出或重新启动后尽量恢复正常的休眠行为。

最初的 `b78ee21` 很直接：通过管理员授权安装两条精确的 `pmset` sudoers 规则；应用调用 `sudo -n pmset -a disablesleep 1/0`；在用户目录写一个恢复记录，启动和退出时尝试恢复。

最终分支却有 32 个功能提交、1,826 行 helper/manager 生产代码、981 个测试。其中后 31 个提交主要是在逐条处理 Copilot 的审阅意见。最后一个代码提交是 `9028e9d`；PR 最终被关闭而没有合并。

核心教训不是某条测试写错了，而是：**我们一直在认真修 Copilot 指出的局部问题，却很少重新问：这个机制本身是否应该存在。**

## 二、最初设计是合理的

初始提交修改 16 个文件，约 `+2075/-27`。它已经有恢复记录、退出前恢复、管理员授权和失败保护，但整体仍然是一个单用户、单实例的桌面应用功能。

当时的机制可以概括为：

1. 管理员脚本在 `/etc/sudoers.d/` 写入类似规则：

   ```text
   #501 ALL=(root) NOPASSWD: \
     /usr/bin/pmset -a disablesleep 0, \
     /usr/bin/pmset -a disablesleep 1
   ```

2. 用户点启用时，应用先写 pending/journal，再执行精确的 `sudo pmset`。
3. 用户关闭功能、退出应用或重新启动应用时，如果 journal 说明是 Weakup 打开了 flag，就执行恢复。
4. 如果启用前 `SleepDisabled` 已经是 1，Weakup 不把它当成自己的，不会擅自关闭。

这个方案的边界很清楚：

- sudoers 只允许当前 UID 执行两条精确命令；
- 同一 UID 的其他进程也能用这两条命令，这是 sudoers 的粒度限制，但它只能切换睡眠开关，不能执行任意 root 命令；
- 没有 root helper、后台 daemon、Perl、token 或全机器状态机。

它当然不完美，例如无法消除所有「旧命令晚到」的竞态，也没有真正的 root 级所有权记录；但这些是小应用可以接受并明确记录的残余风险。

## 三、范围膨胀逐轮复盘

### 1. 2026-12-24 17:41 — 崩溃时残留的 `pmset` 命令

初版提交之后，Copilot 给出第一条高危意见：

> **Recovery can clear the journal while a surviving enable command is in flight**

具体内容：应用崩溃后，之前启动的 `sudo/pmset` 子进程可能还活着；新实例启动恢复时读到 `SleepDisabled=0`，清除了 journal，随后旧进程才把 flag 写成 1。结果是睡眠被禁用，却没有恢复记录。它建议引入一个持有锁的 supervising helper 来协调进程生命周期。同时还提了两条普通问题：恢复错误信息未本地化；退出测试没覆盖启用命令仍在运行的情况。

**合理设计**

- 本地化、补退出测试：直接修，成本低且是真实用户可见问题。
- 进程残留竞态：先判断它在「单用户、菜单栏小工具」中是否值得处理。这个窗口要求应用恰好在特权命令执行期间崩溃，概率很低。合理做法是明确接受并记录为残余风险；如果确实要修，也应先评估更小的生命周期约束，而不是因为一条 review 就引入常驻 root helper。
- 至少应写一个架构决策：为什么直接 `pmset` 方案不够，helper 会增加哪些权限面和维护成本。

**实际做了什么**

`17911bb` 直接引入独立的 root Swift helper，把 `pmset` 写入和 journal 放到 root 侧，并增加跨进程锁。从这一刻起，原始的两条 sudoers 命令变成了 root helper 协议。

**后果**

这是整个范围膨胀的起点。之后的绝大多数高危问题，都是这个新 helper 及其 root 状态带来的，而不是原始功能本身的问题。

### 2. 2026-12-25 20:46 — helper 的安装来源和 probe 副作用

Copilot 这一轮指出：

> **Verify staged helper before installing or granting root access**

应用可执行文件对用户可写；在管理员对话框打开期间，另一个进程可以替换它，随后脚本会把它安装成免密 root 可执行文件。另两条是：

- **Keep journal-free authorization probes from mutating sleep state**：授权预检可能在未登记 ownership 的情况下真实恢复睡眠，误清别人打开的 flag；
- **Retain shared helper when removing a user's authorization**：多个用户共享一个 helper 脚本时，一个用户移除授权会删掉别人恢复所需的 helper。

**合理设计**

如果坚持不用 helper，这三条都不存在。既然已经引入 helper，第一、二条是必须修的权限和副作用漏洞；但第三条已经说明「共享 helper」的模型与 per-user sudoers 不匹配，正确动作应是重新评估 helper 是否值得保留，而不是继续扩大它的状态。

**实际做了什么**

`fc34356` 把 helper 改成管理员脚本内嵌的 shell 脚本，不再复制应用二进制；`3d32d47` 又把共享 helper 改成每 UID 一个 helper，并给每个用户分状态。这个过程中还引入了 shell 锁方案。

**后果**

- root helper 从「一个带锁的 pmset 包装器」变成多用户文件布局；
- shell helper 没有原生 `flock`/`O_NOFOLLOW`，为后续 Perl 依赖和 token 读取埋下伏笔；
- 每个新文件路径和锁规则又成为下一轮 review 的对象。

### 3. 2026-12-25 21:08–21:24 — 跨用户会话、父目录符号链接和「原子所有权」

Copilot 的评论包括：

> **Shared helper blocks recovery for previously authorized users**
> **User-controlled parent symlink can redirect privileged journal deletion**
> **Claim sleep-prevention ownership atomically with enabling the flag**
> **Track active sessions before clearing the shared sleep flag**

含义是：共享 helper 保存最后安装者的 UID，会让先前用户的 helper 命令失败；journal 的父目录在用户 home 下，符号链接可能让 root 删除别的目录里的同名文件；如果另一个工具或 UID 在预检和 `begin` 之间打开了 flag，helper 会错误地把它登记成自己的所有权；多个 UID 的活跃 session 没被共同记录时，一个用户释放会把另一个用户的睡眠抑制清掉。另有一条测试问题：第二个「per-UID」测试其实仍硬编码 UID 501。

**合理设计**

产品定位是单用户应用，不需要支持多个用户同时持有活跃 session。只需要保证：

- A 用户安装的 sudoers 规则不能被 B 用户使用；
- B 用户看不到 A 的 pending/journal，因此不会把 A 的 flag 当成自己的来恢复。

防「另一个用户自动扩权」用按 UID 的 sudoers 规则文件就够了，不需要全局 owner 和跨用户活跃 session 表。至于 root 删除用户目录路径的风险，只有引入 root helper 才会出现；正确做法是不让 root 去操作 home journal，而不是继续给 root 路径加防御。

**实际做了什么**

`3d32d47`、`2ecd664` 等提交引入了每 UID helper/状态、root 侧 owner/session 记录、原子 claim 和跨用户会话计数；测试也扩展为双 UID 场景。

**后果**

「单用户工具」被按多用户事务系统建模。之后每个恢复、退出、移除操作都必须考虑「另一个 UID 的活跃 session」，复杂性不可逆地上升。

### 4. 2026-12-25 21:50–22:09 — 不确定的启用结果、退出码和 boot identity

Copilot 指出：

> **Preserve recovery ownership until SleepDisabled is confirmed off**
> **Avoid claiming sleep was restored for all exit 69 failures**
> **Expire stale session records after reboot**

第一条是真实正确性问题：`pmset` 可能已经把 flag 改成 1，但回读失败；原代码此时删除 session/ownership，之后 `release` 因找不到 session 而成功返回，应用清掉恢复标记，实际睡眠仍被禁用。第二条是错误码 69 也包含「状态目录不可访问/符号链接」等情况，不能都显示「已恢复正常睡眠」。第三条说持久 session 没有 boot identity，重启后旧 session 会被算作活跃，导致最后一个用户释放后仍残留 flag。

**合理设计**

- 「启用结果不确定时不能丢掉恢复所有权」：应当修，属于原始直接 `pmset` 方案也需要面对的正确性问题，可以只保留 pending 记录，不必上升到 root 所有权系统。
- 错误码要区分具体原因：应当修。
- boot UUID：对单用户应用不是必需。启动时看到自己的 pending 就尝试恢复；如果系统已经清掉 flag，恢复操作是无害的 no-op。为过期记录建 boot identity 是解决我们自己引入的 root 跨用户 session 表的问题。

**实际做了什么**

保留 ownership、区分恢复失败类型，同时增加 boot UUID、启动时清理上一启动的 stale session 和 owner 记录。

**后果**

又多了 boot 维度、owner 记录的生命周期和过期规则；状态机从「当前是否 pending」变成「哪个 boot、哪个用户、哪个 session 仍算活跃」。

### 5. 2026-12-25 23:01–2026-12-26 01:10 — 取消、子进程、重复实例和管理员工作

这一波评论包括：

> **If the user cancels after begin, stop before acquire**
> **A repeated acquire truncates an already-active record**
> **A second process can recover and release the first process's session**
> **Quitting while a restore or removal administrator dialog is pending can leave its command running after relaunch**
> **Persist a root-owned managed-rule marker**

对应事实是：

- 记录 pending 后如果用户关闭开关、退出或收起，原流程仍会启动 `acquire` 把睡眠禁用；
- 重复 `acquire` 覆盖旧记录时若崩溃，会留下空记录，随后 `release` 误判成功；
- 两个同 UID 的 Weakup 进程会把对方的 session 当成自己的；
- 管理员对话框可能在应用退出后才执行 root 命令；
- 本地「已安装授权」默认值丢失后，root helper/marker 还在却隐藏了 Remove Authorization。

**合理设计**

- 取消后绝不能继续启用：必须修，和 helper 无关。
- 不因写失败丢弃已有活跃记录：应当修。
- 同用户单实例：一个用户态单实例锁就够，属于合理且低成本的保护；不需要 root 全局锁。
- 管理员对话框排队和退出等待：是 helper 架构带来的；原始直接 `sudo pmset` 没有需要保活的管理员脚本队列，不应为它扩展协议。
- root marker：是为了证明「规则是 Weakup 管理的」而引入的。合理做法是直接检查 sudoers 规则内容、UID 范围和头部 marker，不需要额外的 root 状态文件。

**实际做了什么**

增加了取消前复查、保留活跃记录、每用户实例锁、manager 延迟初始化、退出时等待管理员任务，以及 root marker 和授权证据回退。

**后果**

应用自身从简单的启用/恢复两态，增加为「排队、取消、退出等待、管理员授权中、移除授权中」等多状态；root 侧也多了 marker 生命周期。

### 6. 2026-12-26 01:38–02:39 — 重启持久化和「旧命令会操作新会话」

Copilot 先指出 `pmset disablesleep` 跨重启持久，崩溃后重启可能丢失 ownership 和 session；随后在 time-token 引入后又指出：

> **Prevent stale release subprocesses from releasing a new session**
> **A surviving old-generation begin can recreate an old-token intent after the replacement reads an absent journal**
> **Write token records atomically to preserve existing state**
> **Handle backwards clock changes in token ordering**
> **Re-read journal token after registration to release the correct generation**

逻辑链条是：旧实例的 `release` 子进程延迟到新实例恢复并重新启用后才执行，它只按 UID 找到新 session 并释放；旧实例的 `begin` 晚到又可能在新实例读取空 journal 后重新创建旧 intent；于是需要 session token 区分 generation。随后又发现 token 文件截断、时钟回退导致 token 排序错误、启动恢复拿错 token。

**合理设计**

这些都是真实的并发竞态，但前提是已经选择了「helper 与重启后跨代持续状态」。对单用户小应用，正确选择是限制模型：不允许同 UID 并发实例；应用崩溃时接受极小的旧命令晚到窗口，或者只对「不冒险自动恢复」做保守处理。不能为了消除这个窗口而不断给每个操作增加 generation。

**实际做了什么**

`f881ec2` 处理跨重启所有权，`8291128` 开始引入 session token 和 generation，随后 `c419bb2`、`f5aa35a`、`9f2387d` 增加 retired token、live token、原子写入、时钟无关比较和恢复后重读 journal。

**后果**

这是复杂度第二次跃升。每个 `begin`、`acquire`、`release`、`register` 都必须携带、比较、轮换 token，token 文件本身也变成了新的并发对象；下一轮 review 开始围绕 token 文件的读取、覆盖和清理找问题。

### 7. 2026-12-26 05:40–06:32 — 平台锁不存在、锁内阻塞任意 stdin 和 token 文件攻击面

Copilot 指出：

> **Use a lock implementation available on all supported macOS versions**
> **Bound stdin reads before acquiring the shared lock**
> **Unbounded token read can exhaust memory or hang under the global lock**
> **Open the live-token file without following symlinks or creating files**
> **Bound lock retries and return exit 69 on persistent failures**
> **Avoid deleting a lock acquired after stale-holder check**

具体是：宣称支持 macOS 13+，但 macOS 14.5 没有 `/usr/bin/lockf`，probe 成功而所有写操作失败；拿着全机器锁读 stdin，可用一个永不换行的管道卡住所有用户；用户可写 token 文件可被换成巨大行或 FIFO，让 root 内存耗尽或永久阻塞；`exec 9<>` 跟随符号链接并创建文件，可能创建 root 文件；`shlock` 失败无限重试导致退出挂起；旧锁回收又可能删掉新持有者的锁。还指出 token 发布错误没本地化。

**合理设计**

这里只有「所选锁在支持系统上不存在」是直接的平台 bug；其余全部是因为已经引入了 root helper、全机器锁和用户可写 live token 文件。最合理的设计决策仍然是回退这个架构，而不是在 shell 里模拟安全的打开、锁和超时。如果继续，至少应该回到原生 Swift helper 使用 Darwin API，不应不断在 shell/Perl 之间换锁实现。

**实际做了什么**

先改用 `/usr/bin/shlock`，再改成 `/usr/bin/perl` 调用 `flock`；加入锁前限时读取、`O_NOFOLLOW` 限长读取、重试上限、原子写入、错误本地化，最后 `7f911b1` 用 Perl `flock` 替代 shlock stale 文件删除。

**后果**

- 引入 Perl 运行时依赖，且 probe 没有验证 Perl 可用性；
- helper、验证脚本和后来的管理员移除脚本都依赖 shell + Perl + 系统调用细节；
- 针对 token 文件攻击面的每次修补又扩大测试和错误处理代码。

### 8. 2026-12-27 11:39–12:41 — 为空闲启动和移除授权补 generation 校验

最后一波 Copilot 评论全部围绕新 token 状态机：

> **Bootstrap misses sessions created after initialization**
> **Reconcile journals before removing authorization**
> **Validate session generation under lock before deleting authorization artifacts**
> **Allow retrying cleanup when helper is missing and no journal exists**
> **Allow removal fallback after failed registration without a journal**
> **Validate authorization generation before revoking without a journal**

具体包括：

- 初始两个恢复 marker 都不存在时，空闲启动不注册新 token，旧 token 的延迟 helper 请求创建的 session 不会被 pending 跟踪；
- Remove Authorization 先把 `isRemovingAuthorization=true`，会跳过启动注册和 journal 复查；
- 管理员移除脚本若在应用崩溃后恢复执行，可能在新实例启用睡眠之后删除新实例的 helper 和授权；
- 处理这些又带来部分清理、注册失败和 nil token 旁路等三个新的清理可达性问题。

**合理设计**

到这里已经不是「再修一个边界」的问题。这些都是 helper/token 事务模型自身产生的，正确动作是停止逐条修补、承认当前架构与单用户应用不匹配，回到更简单的设计。对一个只切换系统睡眠开关的工具，不能把「管理员脚本跨崩溃的 generation 校验」作为合并前置条件。

**实际做了什么**

`5bf3114`、`e39d546`、`e256df0`、`9028e9d` 又增加了空闲注册、移除前恢复、移除脚本内 token/锁校验、无 journal 清理回退，共四个修复提交。最后一条要求即使注册失败也必须传入原 token，并在有 journal 时同时匹配 live/current token。

**后果**

- 所有 44 条线程最终都被回复并 resolve；
- 同一批机制又产生了下一层清理和兼容分支；
- 直到用户明确质疑范围，代码修改才停止。

### 9. 维护者的五条意见不能混进「Copilot 带偏」

在 Copilot 第一轮之后，维护者本人 Yzzode 还提了五条意见，它们不属于上述范围膨胀：

1. **P0**：普通用户 `stat` `/etc/sudoers.d` 会 `EACCES`，导致授权已安装却永远检测为 false；建议依赖 `sudo -n -k -l`，不要靠文件存在性。
2. **P1**：`cmp -s` 导致权限错误无法修复、未来规则改一个注释就不能升级。
3. **P1**：同样的逐字节比较导致规则格式变化后无法移除。
4. SwiftLint：`Bool?` 被 `discouraged_optional_boolean` 禁止，建议显式枚举。
5. SwiftLint：测试中 `try #require` 取 UserDefaults 替代强制解包。

这五条是明确的真实代码问题，修正它们是必要的。它们也没有要求引入 helper、token 或多用户事务；后面的范围膨胀不能归因于维护者。

## 四、这些轮次暴露的共同错误

逐轮看，每一轮都有「Copilot 指出真实局部问题 → 我们认真修复 → 新机制产生新攻击面」的闭环。具体问题已经在上文逐条给出，不再重复。共同错误是决策顺序反了：

1. **先接受问题成立，再接受问题所依赖的架构成立。** 我们很少先问「如果把这个机制删掉，这条问题还存在吗？」
2. **把「单用户应用」换成了隐含威胁模型：多 UID 并发、旧命令可无限延迟、管理员脚本可跨崩溃执行。** 一旦采用这个模型，永远能找出下一条合理竞态。
3. **把回复并 resolve 线程当成完成标准。** 自动循环鼓励局部消红点，没有人为「整体是否更简单」负责。
4. **测试数量掩盖了架构问题。** 981 个测试主要证明复杂状态机内部自洽，不证明这套状态机值得存在，也没有覆盖真机授权、真实管理员对话框、真实 `pmset` 和合盖恢复。
5. **没有停止条件。** 当修复开始需要新的解释器依赖、新的 generation、甚至管理员移除脚本里的 token 协议时，应该停下来重新评估，而不是继续提交。

可量化的代价是：初始功能之后又增加了 31 个提交；初始提交约 `+2075/-27`，之后累计 `+3889/-400`；最后 helper 和 manager 两个生产文件合计 1,826 行；Copilot 共留下 39 条线程意见，另有维护者 5 条。这不仅说明 review 活跃，更说明实现已经被 review 反向塑造成复杂系统。

## 五、如果重做，流程应怎么变

不是再列一次「保留 A、删除 B」，而是把判断规则前置：

1. **先写清威胁模型和不做的范围**：单用户应用；不支持多 UID 并发 session；同一 UID 的其他进程可以执行这两条精确 `pmset` 命令；崩溃、旧子进程晚到按可接受残余风险记录。
2. **每条意见先分类**：
   - 原始设计的真实用户 bug → 修；
   - 新引入 root 机制内部的竞态 → 不自动修，先问这个机制是否必要；
   - 纯测试/lint → 修。
3. **架构变更要显式审批**：引入 root helper、全机器锁、跨用户状态、token/generation 这类变化，不能夹在某个普通 review 修复里顺手做。
4. **设硬停止条件**：一旦需要依赖非原生解释器补能力缺口，或需要给每个操作传 generation，就停止自动实现、交回维护者重新设计。
5. **自动任务只处理已确认范围内的意见**；范围外意见保持 unresolved 并写理由，不为了清零数字回复或改代码。
6. **最终完成标准包括真实用户路径验证**，不能只看单元测试和 mock。

## 六、最终状态和归档决定

关闭前 PR 仍为 OPEN，正式 `reviewDecision` 是 `CHANGES_REQUESTED`；最后代码 head 为 `9028e9d`，自 2026-12-27 04:54:37 UTC 后没有新活动。44 条 discussion threads 全部 resolved，0 unresolved。最后验证结果是 981 项测试 / 57 套件通过，合盖相关 80 项 / 4 套件通过，应用打包成功；真实 sudoers 安装、管理员对话框、`SleepDisabled` 修改和物理合盖验证均未进行。

处置决定：**关闭本 PR，不合并当前分支，也不继续处理后续 review。** 保留该分支作为反例和参考资料；如以后继续这项工作，应从 `main` 或 `b78ee21` 开一个干净分支，只保留维护者指出的真实问题及上文认定的真实正确性修复，用最小架构重新提交并完成真机验证。
