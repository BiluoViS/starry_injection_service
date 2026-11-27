# AGENTS.md — starry_injection_service

Starry 的本地注入服务:`/v1/injections:resolve` 端点的**唯一实现**。
回答"这一轮该注入什么",方式是把外部资产翻译成 Starry canonical
(`starry_character_card_codec`),然后把选择、排序、预算准入委托给提示词核心
(`starry_prompt_compiler`)。

Flutter app 通过 `injection_service_host.dart` 使用同一个服务类，
只换 assetSource / healthSource / bindingsSource。
不得在宿主重新实现 matcher；`matchWholeWords`、`caseSensitive`、
`selectiveLogic` 的语义由提示词编译包负责。

## 1. 架构边界

**服务层不重新实现匹配、排序或裁剪。** 当前代码遵守了这条:

- matching → `WorldInfoMatcher.findMatchingEntriesWithMetadata`。
- 统一规划 → `PromptExecutionPlanner.buildDomainPlan`。
- 冻结正文 → `DomainPromptCompiler.prepareCandidates`。
- 宿主计费 → `PromptAdmissionBudget`；服务消费外部注入额度，不推断模型容量。
- ordering + 预算准入 → `WorldInfoBudgetAdmissionService.admitCandidates`。
- `_inInjectionOrder` 在准入之后只决定响应顺序；优先级由编译包统一判断。

### 扁平注入宿主的明确策略

服务使用 `WorldInfoPlanningMode.flatInjections`、
`PromptContentPolicy.literalInjectionText` 和
`WorldInfoAdmissionMode.injectionAllowance`，不手工构造执行计划。
该端点返回扁平 `entries`，位置与最终模型上下文属于外部宿主：

- 不添加 `[comment]` / `[World Info]`，不裁去首尾空白，不执行宏或正则。
- 保留端点成本口径 `(content.trim().length / 4).ceil() + 4`；不套用
  Starry 模型链的 ASCII/Unicode 估算器，否则预算边界会改变。
- 宿主已给出注入份额，子预算 `percent: 1`、`capTokens: availableTokens`，
  不再次折扣。`ignoreBudget` 绕过这份注入额度；最终总预算仍由外部宿主检查。
- `mandatory` 在这个外部份额中是分配优先级，可以整条拒绝；Starry 完整模型
  链中的必选身份与知识仍执行严格预算下限，默认准入模式不得改变。
- 端点不提供生成类型、Persona、会话禁用层或插入锚点，扁平模式不应用这些
  由外部宿主负责的装配选项。
- 入库格式 ID 不作为跨书唯一键：运行条目 ID 使用宿主书 ID 与条目 UID 的
  摘要，匹配、规划、准入均保留来源；响应及去重仍使用原 `book` / `uid`。

上述差异属于 `/v1/injections:resolve` 外部契约，不是 Starry 生产发送的回退路径。
预算整条准入、字节原文、同 UID 跨书来源和去重分别由 resolver 回归测试覆盖。

DSH 角色快照的私有 worker 允许额外提供带消息边界的本机扫描上下文。匹配器读取书级与条目级深度及显式来源；条目角色和位置单独返回。无法投递的命中项不参与准入并返回原位置用于诊断。正文与注入额度仍由同一核心以原文策略处理；历史字段及结构化结果不进入 HTTP 接口。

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

### 损坏的 stored binding 不得回退 default

`resolveWorkspace` 使用 `bindingBroken` 表示匹配到工作区、
但 profile 不存在或路径不可读的 stored binding。
该结局与没有配置绑定的 `noBinding` 分开：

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
2. **unreadable path**:行的 `normalizedPath` 在有效平台风味下**无法归一化**。
   `recoverSuspectedBindingPath` 用两条
   线索尽力推断该行归属(另一平台风味重读 `normalizedPath`,以及行的
   `displayPath`);只要恢复出的路径确实是请求的祖先/本身、且比最佳干净匹配更
   具体(或根本没有干净匹配),就判 `bindingBroken`,**不落到父级/default**。
   恢复出的绝对路径**不**上线,detail 只说"this workspace 的 stored binding
   path 读不出来"。这是 best-effort 门:一条与请求无关的坏行仍按原样跳过,不会
   株连其他工作区(见 `a corrupt stored row does not disable the others`)。

`socket onError` 经 `StarryLocalInjectionServer.describeSocketError`
保留 error 的 runtimeType 与
`OSError` 数值 code(含 `SocketException.osError`)。**message 不原样记录**:走本包
内保守脱敏 `_sanitizeMessage`(UNC/Windows 盘符/POSIX 绝对路径替换为 `<path>`、
压成单行、限长),未知错误只回 runtimeType——**刻意不用 `error.toString()`**,避免
诊断行意外带上绝对路径。`_handle` 的兜底 500 日志也只追加 `error.runtimeType`,
不记 message/path。

## 2. 跨仓契约:与 starry-dsh-plugin 成对维护

客户端在同级 `starry-dsh-plugin`（TypeScript）。**改协议必须两侧一起改。**

当前接口分工：

| 项 | 现状 |
|---|---|
| `/v1/bindings` | 两侧完整。客户端 `src/client/bindings.ts:125` 实现,`src/dsh/index.ts:471` 生产调用,启动即跑 + 每 60s 一次,结果落设置卡 |
| `outcome` | 服务端无条件发送;客户端边界层已保留(`src/client/resolve-injections.ts:186-193`)。**但仍无读取方** —— 按 `CONTRACT.md:397` 它只许用于诊断展示、禁止用于分支注入,所以这是"待接的展示面",不是契约违背 |
| `recall` | 客户端 wire 类型与导出俱在,`resolve-injections.ts:151` 原样序列化整个请求,**能发送**;只是 DSH 适配器当前未填 |
| `model` | 两侧都填。客户端取自宿主本步 `variables.model` 快照(`src/dsh/index.ts:637-639`),**取不到就 fail-open 不发请求**(`:643`、`:686`),不猜默认值;还进了卡缓存键(`:840-845`) |

Linux discovery 两侧使用相同路径和选择顺序：

- 服务端写 `$XDG_CONFIG_HOME/Starry/endpoint.json`
  (`endpoint_discovery_file.dart:63-66`),否则 `$HOME/.config/Starry/endpoint.json`(`:67-72`)
- 客户端按同样顺序查找这两个路径(`src/client/discovery.ts:70-77`)
- 目录段 `Starry/`、文件名 `endpoint.json`、`XDG_CONFIG_HOME` 空白值判定语义
  三项必须逐字对齐；Linux 使用独立平台分支
- `~/.starry/endpoint.json` 仅作末位兜底,不影响命中

## 3. 重复与未接线

**locator 解析**在服务端有 type / id 两份手写 `lastIndexOf` 实现,加公开的
library 解析一处:

- 取 library：复用 `workspace_resolution.dart` 的公开 `libraryOfLocator`。
- 取 type / id:`workspace_request_rewrite.dart:30` 与 `:22` —— 各仅一份。
  其 `hash < 0` 与 library 版 `hash <= 0` 的差异**是语义所需**
  (type 在 `#` 右侧,`#` 在下标 0 时 type 仍可解析),**不要"对齐"掉**
- 客户端 `src/dsh/index.ts:950` 的 TS 副本是**有意重复**
  (`:946-949` 说明:locator 语法属于 wire 契约,不属于任何一侧实现),
  不在收敛范围内

**测试与公开入口**：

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
- `.tmp` 必须创建即 0600，并在发布前确认权限；不得先按宽松 umask
  创建再等待 chmod 子进程。验收同时检查终值与临时文件中间态，
  `endpoint_discovery_file_test.dart` 的并发 isolate 用例覆盖中间态。
- **0600 保证以"文件系统真的执行 ownership 权限"为前提。** 在强制固定权限的挂载上
  (典型是 WSL 的 DrvFs/9p `/mnt/<盘符>`,一切文件报 `777`、`chmod` 被静默忽略)
  该保证不成立，必须验证目标文件系统实际应用权限位。
  把 discovery 文件放到这类挂载上,等于把 token 暴露给所有本地用户;
  `_restrictToOwner` 会在这种情况下产生一条 `permissionWarnings`。
- 跨用户读取的判断必须有另一账号的实际访问证据，
  不得仅凭 mode 位或同账号观察升级为“已证实跨用户窃读”。


## 5. 验证

```powershell
dart analyze
dart test
dart format --set-exit-if-changed .
```

验证以当前命令结果为准，分别记录平台与跳过项。
GitHub Actions 已停用；本地完成格式检查，不触发付费 CI。

`endpoint_discovery_file_test.dart` 的 POSIX 权限位用例
(两条终值用例 + 一条 `.tmp` 中间态用例),Windows 上跳过、Linux 上会实跑。
**Windows 全绿对这三条不构成证据** —— 验收权限相关改动必须在 Linux 上跑,
且相关 skipped 应为 0。在 Linux 侧跑本仓要用原生 Linux Dart；
WSL 里 `which dart`
可能指向 Windows 版,在 Linux 下不可用。

跑测试时会看到一行 `argument error: unknown --fault mode: "nonsense"`,
那是 `cli_serve_test.dart` 的**负向用例预期输出**,不是失败。

协议改动还要在 `starry-dsh-plugin` 侧跑它自己的测试,并实际跑一次端到端注入
—— 两侧各自单测全绿也可能契约对不上。

## 6. 约定

- 端点行为是对外契约。改请求/响应字段、改默认值、改失败语义,都要在交付说明
  里写清客户端需要做什么。
- `/v1/injections:resolve` 支持会话显式选择的 `assetLocators`，形如
  `local#character/id` 或 `account:hash#worldbook/id`。此形态与工作区和裸 ID
  互斥，最多一张角色卡；只交给 `LocatorInjectionAssetSource` 按指定库读取。
  宿主会话保留用户选择，Gateway 继续负责资源解析、匹配和预算。关闭的库不得
  回退当前库或默认角色。
- 不写墓碑注释，不为假想未来预埋兼容层。未声明的端点返回 404，
  由 `test/http_contract_test.dart` 验证。当前端点恰三条:`POST /v1/injections:resolve`、
  `GET /v1/health`、`GET /v1/bindings`。
- 临时产物放系统临时目录，正式交付遵守工作区 `AGENTS.md`。
