# 岚港测试夹具

岚港观测站、值守员陆离及其关联资料是为本仓回归测试编写的原创虚构内容。

| 文件 | 格式与作用 |
|---|---|
| `atlas-watcher.card.json` | `chara_card_v2`，含五条内嵌世界书条目 |
| `atlas-observatory.worldbook.json` | SillyTavern 对象映射世界书，覆盖常驻和中文召回 |
| `atlas-crews.worldbook.json` | SillyTavern 对象映射世界书，覆盖常驻和跨书排序 |
| `atlas-weather.worldbook.json` | SillyTavern 对象映射世界书，覆盖多词匹配和内嵌条目联动 |
| `binding.json` | 文件资产源的卡片和世界书索引 |

三本书禁用递归扫描。观测站条目正文引用其他词，但这些词不应被当作新的查询。
“折光”可通过词法召回触发“逆折光”；“陆亭”同时匹配天气书和角色卡内嵌条目。
两个常驻条目的 SillyTavern `order` 分别为 1 和 5，用于验证导入时的顺序转换。

| 场景 | `worldbookIds` | 关注点 |
|---|---|---|
| 单书基线 | `["atlas-observatory"]` | 条目按 `insertionOrder` 升序 |
| 两书合并 | `["atlas-observatory","atlas-crews"]` | `order` 打平时按数组顺序 |
| 交换顺序 | `["atlas-crews","atlas-observatory"]` | 上一条结果随之改变，否则 `sourceOrder` 未生效 |
| 三书全开 | 三本全传 | 摊平顺序确定，重复三次结果一致 |
| 预算收紧 | 三书 + 低 `injectRatio` | 低优先级条目先被整条裁掉，常驻条目保留 |

在注入服务仓库运行 `dart test test/real_assets_e2e_test.dart`；DSH 插件的
`test/injection-reaches-model.test.mjs` 也通过本地 HTTP 使用这组夹具。
