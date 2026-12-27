# Word in Context · wordincontxt

一款面向 macOS 的本地英语词汇与上下文阅读工具。用你真正感兴趣的主题生成自然文章，在阅读中遇到目标词、标记掌握情况，再借助复习队列和学习分析巩固。词库是学习目标集合，不等于你的全部词汇能力。

## 开始使用

**环境：** macOS 14 或更新版本，Swift 6 工具链（可通过 Xcode 或对应的命令行工具取得）。项目使用 SwiftPM，主要依赖 GRDB / SQLite 和 llama.swift。仓库的 `Package.resolved` 锁定依赖版本；正常开发请不要随意刷新依赖。原生 macOS 运行与打包才是正式验收路径，Windows / Linux 不是当前 App 的支持平台。

从源码启动：

```bash
git clone https://github.com/Zekilou/mac_word.git
cd mac_word
swift build
swift run WordRecitingApp
```

1. **词库**：导入 Anki `.apkg` 或自己的 CSV（例如表头 `front,back`，或者 `lemma,front,back`）。
2. **词汇**：可选初始化词汇状态。生成一段英文，按自己的真实理解标记词汇；无需为每个词建闪卡。
3. **设置 → 模型**：选择进程内 GGUF 模型，或者已运行的 Ollama / OpenAI 兼容服务。模型顾问提供硬件与内存参考；真正生成所需时间与质量因模型而异。
4. **学习 → 创作**：选择目标词、输入感兴趣的主题，生成正文；也可以改写现有文章。检查实际融入的词和未成功融入的词，不以强行覆盖全部词为目标。
5. **学习 → 阅读 / 背诵**：阅读已配置的 RSS 内容或用闪卡复习；选择实际认识程度。
6. **数据 → 分析**：查看掌握度、记忆质量、学习行为及负载估计。概率是模型估计，不是标准化词汇量测试成绩。

## 本地数据和网络

- 日常词库、复习、词事件与生成历史保存在本机 SQLite 数据库：`~/Library/Application Support/wordincontxt/db.sqlite`。
- 词汇和卡片管理相互区分；删除学习目标不应被理解为删除全局学习记录。
- 设置 → 储存支持 SQLite 快照备份和词汇 CSV 导出。CSV 是交换词面等信息的格式，不是数据库全部状态的替代品；迁移完整历史请保留完整 SQLite 快照。恢复前关闭 App，并先另外保存现有数据库，不要用 CSV 冒充完整恢复。
- 本地运行不等于永不联网：RSS、模型下载、远程 API 或远程嵌入服务在启用或使用时会访问相应服务；选择远程模型时请考虑你发送的文章、词汇和提示词。API 密钥由 Keychain 管理。不要将实际词库、数据库、凭据提交到仓库。

## 工程结构

```
WordRecitingApp   AppKit 入口与窗口
  └─ WordRecitingUI   SwiftUI 页面、设置与设计系统
       └─ WordRecitingCore   ECS 图、SQLite、词汇证据、调度、生成、LLM、RSS
```

`World.run(System)` 是业务写入入口，`GraphQueries` 封装图查询；词元、卡片、文章、事件和上下文使用有向关系建模。Core 不依赖 UI。当前复习排期提供 SM-2 和词频调制策略；FSRS v4 仍未实现。

- [原始产品和架构设计](docs/superpowers/specs/2026-08-07-word-reciting-macos-design.md)（早期方案，部分默认值已演进）
- [开发备忘录及历史验证](备忘录.md)
- [模块拆分与 WordCore 收敛](docs/handoff/2026-11-03-word-core-consolidation.md)

## 验证与打包

在 Mac 上针对本次改动执行对应的 XCTest；整合检查再执行一次全套测试：

```bash
swift test
bash -n scripts/create-app-bundle.sh
bash scripts/create-app-bundle.sh -o "$PWD/.build/package-smoke"
```

打包脚本在指定目录创建 `wordincontxt.app`；它会替换同目录下的同名 App 产物，请选择独立输出目录。脚本未建立对外分发的签名、公证流程，不应当把本地打包成功当成分发成功。

后续最小原生验收：

- 在新的测试账户或隔离测试数据下启动，避免修改真实词库；
- 导入合成词库，按主题生成并实际阅读文章，明确成功/未融入的词；
- 检查 RSS 重开、词汇标记及背诵排期；使用合成词和事件，不导入私人语料；
- 备份测试库、检查能够打开快照；恢复仅在独立测试环境；
- 在不同于构建路径的环境打开打包 App，确认词频资源、字词状态和模型加载，避免开发机的 `.build` 资源回退掩盖分发错误。
