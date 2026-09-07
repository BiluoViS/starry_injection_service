# 卡拉彼丘测试资产（SillyTavern 原生格式）

`starry_injection_service` 端到端测试的素材。全部为 SillyTavern 兼容 JSON —— **这是刻意的**：
被测的正是「ST 方言经 `starry_character_card_codec` 翻译成 Starry canonical」这条入站路径，
喂 canonical 形状的资产会把要测的翻译层整个跳过。

> 迁移说明：本目录原为 `starry-mock-service/assets/`（Node mock 时代）。Node mock 已于
> 2026-08-28 在九项 fail-open 矩阵通过后整体退役，资产与本文档一并迁入这里。资产文件逐字节未改。

## 文件清单

| 文件 | 类型 | 条目数 | 用途 |
|---|---|---|---|
| `michele-lee.card.json` | 角色卡 `chara_card_v2` | 内嵌 5 条 | 主角色卡：米雪儿·李 |
| `klbq-worldview-core.worldbook.json` | 世界书 | 9 条（1 条常驻） | 世界观基础：弦化、巴布洛、真实荒野、科摩斯塔 |
| `klbq-factions.worldbook.json` | 世界书 | 8 条（1 条常驻） | 三大阵营 + 引航者 + 米雪儿的人际关系 |
| `klbq-collapse.worldbook.json` | 世界书 | 5 条 | 崩溃症、轮回治疗法、米雪儿父亲线 |
| `binding.json` | 资产索引 | — | `FileInjectionAssetSource` 的 id → 文件映射 |

**一本书一个文件**，共 3 本，可以直接测多书合并与摊平顺序。

## 为什么这样切分（对测排序有用的点）

1. **`order` 值刻意错开且跨书重叠**：三本书的 `order` 都从小数字起步（core 有 1，collapse 有 1 和 5，
   factions 有 5）。注意 ST 的 `order` 是**降序**语义（大者优先），入站层取反成 canonical
   `insertion_order = -order`，之后**升序**生效；跨书打平时才轮到 `sourceOrder`（由 `worldbookIds`
   数组顺序决定）。这组数据能直接暴露两个 bug：
   - 漏掉入站取反、直接拿 ST 的 `order` 当 `insertion_order` → 顺序整体翻转；
   - 用 map/set 迭代加载条目 → `sourceOrder` 不稳定，同一组输入多跑几次结果会飘。
2. **`constant: true` 常驻条目共 2 条**（世界总纲、引航者身份），用来验证常驻项是否恒定注入、
   且不被预算裁掉。
3. **同一话题横跨两本书**：米雪儿父亲乔治·李同时出现在角色卡内嵌条目和 `klbq-collapse` 里。
   可以验证卡内嵌世界书（`book` 恒为 `card:embedded`，排在 `worldbookIds` 之前）与共享世界书条目的
   相对位置，以及重复主题会不会被去重或叠加。
4. **关键词有交集**：`崩溃症`、`轮回`、`星绘`、`心夏` 等词在多本书里都能命中，便于测激活与去重逻辑。

## 已知的匹配短板（2026-08-28 实机验收发现）

`klbq-collapse` 父亲线条目（uid=3）的关键词是 `乔治·李` / `乔治` / `米雪儿的父亲` / `昏迷` / `白虎`
—— **没有单独的「父亲」**。于是用户说「你父亲怎么了」时该条目**不触发**（只有卡内嵌那条命中，
它的关键词恰好是「父亲」）。

这不是 bug，是中文子串匹配的固有短板：英文靠 `\b` 词边界能把 `father` 从 `grandfather` 里分出来，
中文没有空格只能退化成裸子串，于是关键词写长了会漏（本例），写短了会滥触发（写「父」会命中
「父母」「师父」）。**故意保留这个样本**，它是 BM25 / 分词那条待办的真实回归素材 ——
比凭空设计阈值有价值。补短关键词能临时缓解，但那只是把问题挪到下一个没想到的说法上。

## 建议的排序测试用例

| 场景 | `worldbookIds` 传参 | 关注点 |
|---|---|---|
| 单书基线 | `["klbq-worldview-core"]` | 条目是否按 `insertionOrder` 升序 |
| 两书合并 | `["klbq-worldview-core","klbq-factions"]` | order 打平时是否按数组顺序 |
| 交换顺序 | `["klbq-factions","klbq-worldview-core"]` | 上一条的结果应当随之改变，否则 `sourceOrder` 没生效 |
| 三书全开 | 三个全传 | 多书摊平的确定性；跑 3 次结果应完全一致 |
| 预算收紧 | 三书 + 调低 `injectRatio` | 低档条目先被裁；`ignoreBudget` 与常驻条目应保留。注意预算准入是**整条保留或整条丢弃**，正文不会被截断 |

以上场景均已落成自动测试，见 `test/real_assets_e2e_test.dart`。

## 资料来源

bilibili 卡拉彼丘 WIKI：米雪儿·李角色页、语音台词页、超弦体设定页；世界观总结；官方角色简介。
角色卡的台词风格锚点直接取自游戏内语音原文（如「打起精神来，游戏还没有结束呢！」
「失去了过去并不代表没有未来」）。

## 校验

```powershell
cd D:\Starry-1.07\starry_injection_service
dart test test/real_assets_e2e_test.dart
```

原 `validate-assets.mjs`（38 项 Node 侧检查）随 mock 一并退役 —— 它校验的是 JSON 形状，
而现在这些资产每次测试都要真的走完 codec → compiler → resolve，覆盖面严格更强。
