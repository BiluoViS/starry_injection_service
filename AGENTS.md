# AGENTS.md — starry_injection_service

Starry 的本地注入服务:`/v1/injections:resolve` 端点的**唯一实现**。
回答"这一轮该注入什么",方式是把外部资产翻译成 Starry canonical
(`starry_character_card_codec`),然后把选择、排序、预算准入委托给提示词核心
(`starry_prompt_compiler`)。

Flutter app 不另写一份,而是 import 同一个类
(`starry/lib/features/starry/data/services/injection_service_host.dart:69`),
只换 assetSource / healthSource / bindingsSource。这不是装饰性要求:
`injection_resolver.dart:10-13` 记录了曾经存在的第二份 Node mock 实现,
它的 matcher 是朴素子串匹配,`matchWholeWords` / `caseSensitive` /
`selectiveLogic` 全部失效,而 fail-open 把这个分歧藏了很久。

## 1. 架构边界

**服务层不重新实现匹配、排序或裁剪。** 当前代码遵守了这条:

- matching → `WorldInfoMatcher.findMatchingEntriesWithMetadata`(`injection_resolver.dart:201-208`)
- ordering + 预算准入 → `WorldInfoBudgetAdmissionService.admitWorldInfoUnits`(`:418`)
- `:131` 那个 sort 发生在 admission **之后**,只决定响应的呈现顺序
  (`:114-123` 有说明),不是优先级排序。五键优先级只存在于
  `world_info_budget_admission.dart:172-203`。

### 已知例外:服务端跳过 `buildPlan`

`injection_resolver.dart:400-416` **手工构造 `PromptExecutionPlan`**,
直接调 `:418` 的 admission,从不调用 compiler 的 `buildPlan` 与
`buildFromExecutionPlan`(全仓搜这两个名字,命中 0)。

这是刻意的架构分工,但必须知道它的代价。`buildPlan`
(`starry_prompt_compiler/lib/src/planner/prompt_execution_planner.dart:20-75`)
**不是纯组装**,它还包含:

| 阶段 | 位置 | 内容 |
|---|---|---|
| `_filterUnits` | `:318-371` | 四道筛选门 |
| `_applyOverrides` | `:378-526` | persona override 决策 |
| `_buildShellSequence` | `:528-582` | 锚点序列,用 2 个比较器(`:867-909`) |
| `_buildOutletMap` | `:584-604` | outlet 分组,用 `_compareOutletUnits`(`:911-925`) |
| `_buildHistorySplicePoints` | `:659-678`、`:927-942` | depth 分桶与排序 |

**admission 这一段没有漂移** —— 服务端填的字段与 admission 实际读取的
8 个字段逐项对齐,`budgetTier` 与 compiler `:1270-1281` **行为等价**
(compiler 多一个 `.trim()`,但 `tier` 上游已 trim,差异不可达)。

三处刻意的不一致中,两处确实零影响:`sourceOrder` 无 `1200` 偏移(只做相对
比较)、`percent: 1` 配 `capTokens` 返回的就是 `available`。

**但 `contentTemplate` 不包 `[comment]` 前缀这一处不是零影响** ——
它经 `world_info_budget_admission.dart:129` 进入 `_estimateTextTokens`
(`:216-221`,算式为 `(trim().length / 4).ceil() + 4`),每条相差约
`⌈(len(comment)+3)/4⌉` token,**在预算边界上会改变被丢弃的条目集合**。
这不是 bug(宿主自己包 `【世界书:`,服务端返回裸内容是对的),但改动内容
包装时不要假设它对准入无影响。

**真实差异在"服务端没有 buildPlan 的那几类决策"**:`sessionDisableOverlay` /
`characterDisableOverlay` / `generationType` 三道门、persona override、
锚点与 depth 路由,在本包中**完全不存在**(全仓无 `PromptDisableOverlay`、
无 `generationType`)。同一套资产经 app 完整装配路径与经注入服务,
在这四个维度上**会给出不同结果**。

这符合契约(注入服务只返回扁平 entries,位置由宿主决定,
见 `resolve_injections.dart:1-11`),但改动这一带时必须清楚:
你不是在一条"等价的简化路径"上工作。

### fail-open 的主体是客户端,不是服务端

两侧分工相反,不要混:

- **服务端主动上报失败,不 fail-open**:`handleResolve` 把六类失败映射成
  400/401/404/409/422(`starry_local_injection_server.dart:68-137`),
  未预期异常变 500(`:218` 设初值,`:229-235` 兜底 catch 用它)。`:56-58` 明确反对"回 200 空计划" ——
  那与"没东西可注入"无法区分,会把 bug 藏起来。
- **宿主侧对注入失败一律 fail-open**:客户端把一切失败转成分类结果而非抛出
  (`src/client/resolve-injections.ts:154-197`),两个接缝在无计划或任何 throw 时
  原样返回(`src/dsh/index.ts:651`、`:662-665`、`:714`、`:724-727`)。
  **两个接缝都**把宿主自己的 `next()` 留在 fail-open catch 之外:卡接缝 `:630`(try 之前)、pre-step `:678`(内层 catch 之外)
  (`:673-678`)—— 宿主的错误仍是宿主的错误。

两者串联:服务端 400 → 客户端分类为 `bad-request` → warn 后不注入、对话继续。

`recall.enabled` 的主动拒绝(`resolve_injections.dart:89-95` → HTTP 400)
属于前一句(请求畸形),是**必要的 fail-closed 校验**:静默接受会让宿主以为
已关掉、实际仍在注入。静态分析看不出它有调用方,**不要当死代码删**。

### R1:坏 stored binding 是独立结局,不得回退 default

`resolveWorkspace` 新增第七个结局 `bindingBroken`。一个 stored workspace 行
**匹配了请求路径、但其 `profileId` 指向的 profile 已被删除**,旧实现回成
`noBinding`(200 空计划),且 detail 从不上线,于是"配置过又坏了"与"从没配置"
无法区分。现在:

- 该结局映射为 **HTTP 409 `error: binding_broken`**(同 `library_unavailable`
  一族),body 只带 `profileId`(短 id,**绝不**带匹配到的绝对路径)。
- **不回退 default/其他 profile**:这是失败安全的核心。在此注入默认卡,等于把
  默认人设塞进用户明确绑定到别处的工作区,看起来像成功。
- 对未改动的客户端严格向后兼容:DSH 客户端 `classify(status)` 把任意 4xx 归为
  `bad-request` 并 warn 后 fail-open 不注入;它也只读已知 `outcome` 值,而我们
  **没有**往 200 body 加新 `outcome` 枚举(那条会被客户端当未知丢弃)。诊断信号
  因此走非 200 状态码,而不是新 wire 字段。

同一结局覆盖**两类**坏 stored binding,wire 都是 409 `binding_broken`:

1. **dangling profile**:行的 key 能归一化、匹配了请求,但 `profileId` 指向已删除
   profile(上文)。
2. **unreadable path**:行的 `normalizedPath` 在有效平台风味下**无法归一化**。旧
   实现直接 `continue` 静默跳过,于是该行若是本工作区的专属绑定,会让更浅的父级
   绑定或 default 获胜——注入错角色。现在 `recoverSuspectedBindingPath` 用两条
   线索尽力推断该行归属(另一平台风味重读 `normalizedPath`,以及行的
   `displayPath`);只要恢复出的路径确实是请求的祖先/本身、且比最佳干净匹配更
   具体(或根本没有干净匹配),就判 `bindingBroken`,**不落到父级/default**。
   恢复出的绝对路径**不**上线,detail 只说"this workspace 的 stored binding
   path 读不出来"。这是 best-effort 门:一条与请求无关的坏行仍按原样跳过,不会
   株连其他工作区(见 `a corrupt stored row does not disable the others`)。

`socket onError` 旧实现只打字面量 `'socket error'`,丢弃了异常本身;现在经
`StarryLocalInjectionServer.describeSocketError` 保留 error 的 runtimeType 与
`OSError` 数值 code(含 `SocketException.osError`)。**message 不原样记录**:走本包
内保守脱敏 `_sanitizeMessage`(UNC/Windows 盘符/POSIX 绝对路径替换为 `<path>`、
压成单行、限长),未知错误只回 runtimeType——**刻意不用 `error.toString()`**,避免
诊断行意外带上绝对路径。`_handle` 的兜底 500 日志也只追加 `error.runtimeType`,
不记 message/path。

## 2. 跨仓契约:与 starry-dsh-plugin 成对维护

客户端在 `D:\Starry-1.07\starry-dsh-plugin`(TypeScript)。**改协议必须两侧一起改。**

截至当前 HEAD(服务端 `9e3f865` / 客户端 `90339f2`),四条曾经不对齐的项
**均已接线**:

| 项 | 现状 |
|---|---|
| `/v1/bindings` | 两侧完整。客户端 `src/client/bindings.ts:125` 实现,`src/dsh/index.ts:471` 生产调用,启动即跑 + 每 60s 一次,结果落设置卡 |
| `outcome` | 服务端无条件发送;客户端边界层已保留(`src/client/resolve-injections.ts:186-193`)。**但仍无读取方** —— 按 `CONTRACT.md:397` 它只许用于诊断展示、禁止用于分支注入,所以这是"待接的展示面",不是契约违背 |
| `recall` | 客户端 wire 类型与导出俱在,`resolve-injections.ts:151` 原样序列化整个请求,**能发送**;只是 DSH 适配器当前未填 |
| `model` | 两侧都填。客户端取自宿主本步 `variables.model` 快照(`src/dsh/index.ts:637-639`),**取不到就 fail-open 不发请求**(`:643`、`:686`),不猜默认值;还进了卡缓存键(`:840-845`) |

**Linux discovery 两侧路径已完全对齐**,不要再当故障修:

- 服务端写 `$XDG_CONFIG_HOME/Starry/endpoint.json`
  (`endpoint_discovery_file.dart:63-66`),否则 `$HOME/.config/Starry/endpoint.json`(`:67-72`)
- 客户端按同样顺序查找这两个路径(`src/client/discovery.ts:70-77`)
- 目录段 `Starry/`、文件名 `endpoint.json`、`XDG_CONFIG_HOME` 空白值判定语义
  三项**全部逐字对齐**;Linux 已是独立 `else if` 分支,旧的 macOS 误分类已移除
- `~/.starry/endpoint.json` 仅作末位兜底,不影响命中

## 3. 重复与未接线

**locator 解析**在服务端有 type / id 两份手写 `lastIndexOf` 实现,加公开的
library 解析一处:

- 取 library:只剩 `workspace_resolution.dart:139` 的公开 `libraryOfLocator`。
  `file_bindings_read_source.dart` 曾有一份逐字节等价的私有 `_libraryOf`,
  已删除,该处现直接调 `libraryOfLocator`。
- 取 type / id:`workspace_request_rewrite.dart:30` 与 `:22` —— 各仅一份。
  其 `hash < 0` 与 library 版 `hash <= 0` 的差异**是语义所需**
  (type 在 `#` 右侧,`#` 在下标 0 时 type 仍可解析),**不要"对齐"掉**
- 客户端 `src/dsh/index.ts:950` 的 TS 副本是**有意重复**
  (`:946-949` 说明:locator 语法属于 wire 契约,不属于任何一侧实现),
  不在收敛范围内

**零调用项**(删前仍需确认不是对外契约):

- `WorkspaceResolutionResult.isResolved` / `toJson()`、`FileBindingsReadSource.view`
  已删除(均零引用;`toJson()` 仅自身测试,那条测试一并移除)。
- `resolutionFailure()`(`workspace_resolution.dart:294`)—— 仅测试;
  生产走 `workspace_request_rewrite.dart:99-128` 的等价 throw

**`starry_injection_service_dev.dart` 的三个导出不要按零引用删** ——
使用方在 IDE 里不显眼:

- `bin/serve.dart:24`(三个导出全用到)
- `tool/failopen_matrix.dart:26`(手工 fail-open 验收矩阵,不在 `dart test` 内)
- **跨仓生产使用**:`starry/.../injection_service_host.dart:24`,
  以 `show EndpointDiscoveryFile` 限定导入

## 4. 安全

- 只绑 loopback(`starry_local_injection_server.dart:203`),token 用
  `Random.secure()` 取 128 bit(`endpoint_discovery_file.dart:266-273`)。
- **discovery 文件已收紧到 0600**:`endpoint_discovery_file.dart` 的 `write` 先用
  `_createOwnerOnly` **以 0600 创建** `.tmp`,再由 `_restrictToOwner` 兜底确认。
  **收紧刻意排在 `renameSync` 之前** —— rename 才是"发布"动作,先发布后收紧会留下一个
  任何本地用户都能读到 token 的窗口。改这一带时不要调换顺序。Windows 跳过
  (靠 `%APPDATA%` 继承 ACL),失败被有意吞掉(权限宽松好过服务起不来),
  但不再静默:`_warn` 会写 stderr 并记入 `EndpointDiscoveryFile.permissionWarnings`。
- **为什么是"创建即 0600"而不是"创建后 chmod"**:曾经的实现按 umask 创建 `.tmp`
  再调 `chmod` **子进程**收紧,于是 apiKey 会在一个可预测路径上以 0644 停留一次
  fork/exec 的时间。这个窗口是**实测到的**,不是推断:独立观察进程在 8/8 次写入中
  都抓到 `0o644`,中位 11.0ms(10.0–32.5ms);改为创建即 0600 + 进程内 `chmod(2)`
  后,同一观察进程在 12/12 次写入中 `0o644` 采样为 **0/1753**,`.tmp` 存活期从
  ~11ms 降到 ~0.3ms。子进程 `chmod` 实测 ~6.5ms/次,进程内 ~0.002ms/次。
  **收紧仅靠终值断言看不出来** —— 终值一直是 0600,这正是该窗口长期不可见的原因;
  钉住它的是 `endpoint_discovery_file_test.dart` 里那条用并发 isolate 采样 `.tmp`
  的用例。
- **0600 保证以"文件系统真的执行 ownership 权限"为前提。** 在强制固定权限的挂载上
  (典型是 WSL 的 DrvFs/9p `/mnt/<盘符>`,一切文件报 `777`、`chmod` 被静默忽略)
  该保证**不成立**,且这不是代码能修的 —— 本仓实测:`/tmp`(tmpfs)`chmod 600` → `600`,
  而 `/mnt/d`、`/mnt/c`(`9p aname=drvfs`)`chmod 600` 后仍是 `777`。
  把 discovery 文件放到这类挂载上,等于把 token 暴露给所有本地用户;
  `_restrictToOwner` 会在这种情况下产生一条 `permissionWarnings`。
- **跨 uid 实际窃读未被验证**:本机只有一个普通用户且 `strace` 不可用,
  上述结论建立在 mode 位与读取观察进程之上,**不是**来自另一账号的 syscall 轨迹。
  不要在任何地方把它升级成"已证实跨用户窃读"。


## 5. 验证

```powershell
dart analyze
dart test
dart format --set-exit-if-changed .
```

三条当前全绿。**计数随平台不同,必须分开看**:

| 平台 | analyze | test | format |
|---|---|---|---|
| Linux(tmpfs,权限位生效) | 无 issue | **264 通过 + 0 skipped** | 35 文件 0 changed |
| Windows | 无 issue | **270 通过 + 3 skipped** | 35 文件 0 changed |

Windows 这一行为本机实测值（Dart 3.12.2）。R1 给 workspace 解析新增了第七个结局
`bindingBroken`（见下），它的 5 个新用例与平台无关；Linux 行仍需在 Linux 上实跑，
本机无法替其计数。

CI 不检查本包格式(详见 `starry_prompt_compiler/AGENTS.md` 第 4 节),
提交前自己跑。

那 3 个 skipped 来自 `endpoint_discovery_file_test.dart` 的 POSIX 权限位用例
(两条终值用例 + 一条 `.tmp` 中间态用例),Windows 上跳过、Linux 上会实跑。
**Windows 全绿对这三条不构成证据** —— 验收权限相关改动必须在 Linux 上跑,
且 skipped 应为 0。在 Linux 侧跑本仓要用绝对路径的原生 Dart
(`/home/allen/flutter/bin/cache/dart-sdk/bin/dart`);WSL 里 `which dart`
可能指向 Windows 版,在 Linux 下不可用。

跑测试时会看到一行 `argument error: unknown --fault mode: "nonsense"`,
那是 `cli_serve_test.dart` 的**负向用例预期输出**,不是失败。

协议改动还要在 `starry-dsh-plugin` 侧跑它自己的测试,并实际跑一次端到端注入
—— 两侧各自单测全绿也可能契约对不上。

## 6. 约定

- 端点行为是对外契约。改请求/响应字段、改默认值、改失败语义,都要在交付说明
  里写清客户端需要做什么。
- 不写墓碑注释,不为假想未来预埋兼容层。旧端点 `/v1/rewrite`、`/v1/plan`
  已移除并有 404 回归测试钉住(`test/http_contract_test.dart:125-126`),
  **不要恢复**。当前端点恰三条:`POST /v1/injections:resolve`、
  `GET /v1/health`、`GET /v1/bindings`。
- 不在工作区根目录 `D:\Starry-1.07` 下创建任何文件,规则见根目录 `AGENTS.md`。
