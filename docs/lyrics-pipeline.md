# 当前歌词链路

本文描述歌词磁贴实际使用的路径。入口是 `lib/widgets/builtin/lyrics.dart`，取词由 `LyricsFetcher130` 完成。`lib/lyrics/engine.dart` 中的通用引擎仍保留，但不代表磁贴已经使用其中全部来源与功能。

## 从播放器到画面

```text
Windows 系统媒体会话（SMTC）
  → 曲目标题、歌手、时长、播放位置与状态
  → 比较曲目标识，换歌或 source / trans / credits 设置变化时触发加载（_loadSeq 防并发乱序）
  → 按来源设置并发搜索并汇总候选
  → Lrc.rankSongsStrictFirst 严格优先排序，依次尝试前 5 个候选
  → 各平台取词统一产出 LyricsData
  → _finalizeData 优化管线（空行守卫 → SyncDowngrade 降级 → 制作名单过滤 → 纯音乐守卫）
  → LyricsView.fromData 渲染模型与歌词磁贴渲染
```

原生媒体桥位于 `windows/runner/`，Dart 调用经 `lib/native/native_bridge.dart`。磁贴使用 60ms 驱动检查播放状态和更新显示；这不等于每 60ms 向歌词平台查询。歌词加载主要由曲目变化以及 `onSettingsChange()`（当 `source`、`trans`、`credits` 发生变化且当前有曲目在播时）触发。

曲目标识包含标题、歌手和取整到秒的时长，用于区分同名现场版、录音室版等。播放器切歌时可能短暂无有效会话，组件保留宽限处理，避免立即清空画面。每次加载递增 `_loadSeq`，并在请求间通过 `shouldCancel` 及返回后校对 `_loadSeq` 与 `_trackKey`，防止慢请求覆盖新请求或新曲目。

## 来源设置

| 设置值 | 查询范围 | 失败行为 |
| --- | --- | --- |
| `auto` | 网易云、QQ 音乐、酷狗候选并行汇总 | 前 5 个排序候选均未取到可用歌词时回退 LRCLIB |
| `netease` | 只查询网易云 | 返回未找到，不访问其他来源 |
| `qq` | 只查询 QQ 音乐 | 返回未找到，不访问其他来源 |
| `kugou` | 只查询酷狗 | 返回未找到，不访问其他来源 |
| `lrclib` | 只查询 LRCLIB | 按标题变体顺序尝试精确接口，再尝试搜索接口 |

单源选择约束实际请求范围。它既用于排查某个平台问题，也避免在用户只选择一个来源时发出不必要的跨平台请求。

自动模式并不采用“哪个平台先返回就用哪个”。先收集并去重候选，再通过 `Lrc.rankSongsStrictFirst` 对标题、歌手、时长打分并排序（先严格匹配、后追加去重后的剥后缀匹配），按分数从高到低依次尝试最多 5 个候选；遇到异常、空行率过高或单行纯音乐占位时自动回退下一个候选。

## 查询规模与匹配

标题通过 `Lrc.titleVariants` 生成变体，当前取最多两个。查询集合由“标题变体 + 歌手”以及“只搜歌手”组成，并按字符串去重，所以单个来源最多有三个搜索查询。

自动模式候选搜索最多是 **3 个来源 × 3 个查询 = 9 个搜索请求**。之后按排序尝试最多 5 个候选取词；LRCLIB 兜底会按标题变体顺序尝试精确接口，最后使用搜索接口（同样通过 `Lrc.rankSongsStrictFirst` 排序回退）。整个流程的网络请求总数还取决于各平台内部取词和重试逻辑，不能把 9 当作全流程总数。

只搜歌手用于处理播放器标题与曲库标题跨语言、翻译或罗马字不同的情况。`Lrc.rankSongs` 通过歌名否决闸（`nameScore <= 0`）与总分门槛（`< 60`）拦截同歌手但歌名无关的翻唱条目；在计算剥后缀核心标题时先对原始标题做 `_stripNameTail` 再 `norm`，确保如 `天元 - 纯音乐` 能正确剥离后缀匹配 `天元`。

匹配阈值和正则以 `lib/widgets/builtin/lrc.dart` 为准。本文不复制一份容易过期的权重表；修改算法时应同时运行已有歌词匹配回归测试。

## 语言与版本选择

当前取词器不消费 `preferLang`，界面中未生效的语言偏好选项已移除；旧配置中的键保留，不会清除用户数据。候选继续按严格匹配优先与歌曲评分规则选择，不增加未经验证的语言过滤。

不能单凭汉字比例将歌词认定为中文：日文也含有大量汉字。翻译是否显示，由实际取回的歌词数据及 `trans` 开关决定，翻译开关不提供自动翻译功能。切换 `trans` 时组件会立即重绘以同步显隐和行高，同时触发新一次取词保证翻译文本一致。

## 解析、优化与显示

`LyricsFetcher130.fetchView` 为主出口，返回统一渲染模型 `LyricsView?`（同时保留 `fetch()` 映射为 `List<LrcLine>?` 供旧调用方兼容）：

- **QQ 音乐 / 酷狗**：复用 `lib/lyrics/engine_sources.dart` 的 `QQMusicBridge` / `KugouBridge` 获取 `LyricsData`。
- **网易云**：携带顶层扁平 `_neHeaders`（`Referer` 与 `User-Agent`，匹配 `WidgetContext._fetch` 头白名单）请求 `/api/song/lyric`，解析 `lrc.lyric` 与 `tlyric.lyric` 构造含 `FullTextLineInfo` 的 `LyricsData`。
- **LRCLIB**：解析 `syncedLyrics` 为 `LyricsData`。

各来源产出的 `LyricsData` 统一进入 `_finalizeData`：
1. **取消检查**：若 `_cancelled` 已触发则直接放弃。
2. **空行守卫**：调用 `hasRealLyrics` 校验非空行占比须 `>= 50%`，拦截只有空时间戳的损坏歌词。
3. **逐字降级**：调用 `SyncDowngrade.downgradeToLineSyncedList` 将逐字音节行统一降级为起止时间完整的纯文本行，并将 `syncTypes` 设为 `SyncTypes.lineSynced`。
4. **制作名单过滤**：当 `settings['credits'] != true` 时，结合 `InfoLines.checkInfoLines` 与 `_creditRe` 过滤作词/作曲/混音/版权声明行；仅当过滤后剩余非空行 `>= 4` 时采纳过滤结果，防止短歌词被误清空。
5. **纯音乐 / 占位守卫**：过滤后非空行不足 2 行（或全部匹配 `纯音乐|请欣赏|instrumental|no lyrics|暂无歌词`）时返回 `null`，促使编排层继续回退下一候选。
6. **渲染模型转换**：经 `LyricsView.fromData(..., wantTranslation: settings['trans'] == true)` 生成 `LyricsView`。

## 缓存与生命周期

当前采用**现搜现用**：新曲目加载不读取歌词磁盘缓存，成功结果也不落盘。原因是平台可能偶发返回空行或错误歌词，缓存会让暂时错误持续存在。

这不影响当前歌曲的内存显示状态，也不取消组件存储层供其他数据使用的缓存 API。

磁贴卸载后不应继续开始下一批查询或提交界面结果。WidgetContext 拒绝卸载后的新请求，并释放登记的超时定时器；已发出的底层 HTTP 传输并不保证被取消，各平台桥接路径还需要各自的存活检查。

## 外部接口边界

网易云、QQ 和酷狗使用的接口可能出现限流、空列表、返回结构变化或取词失败。QQ 的限流可能表现为 HTTP 200 且候选为空，因此不能只看 HTTP 状态码判断搜索成功。

LRCLIB 的可达性随网络环境变化，不保证任何地区都可直连。没有匹配结果时显示未找到；不要用另一首歌填补空白。

## 验证

```powershell
flutter analyze --no-pub
flutter test --no-pub test/lyrics_fetch_settings_test.dart
flutter test --no-pub test/lyrics
flutter test --no-pub test/lyrics_switch_test.dart test/lyrics_view_test.dart test/lyrics_seek_test.dart test/lyrics_browse_test.dart
```

常规测试使用假请求或固定数据，不用于证明真实平台当前可用。有意验证外部平台时再运行：

```powershell
flutter test --no-pub --tags live --run-skipped
```

联网验证会向外部服务发送请求，失败时结合实际网络、请求目标、候选匹配和解析日志定位，不要把所有“未找到”都归为渲染问题。
