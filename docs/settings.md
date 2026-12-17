# Kephal 配置文件与迁移

每个数据目录独立管理配置。正式版默认使用 `~/.kephal`，开发版默认使用 `~/.kephal-dev`。指定 `--data-dir` 时以该目录为准。配置不会写入项目的 Git 工作区。

## 文件分工

| 相对路径 | 保存的内容 |
| --- | --- |
| `settings.json` | 格式版本、文件索引、通知、更新、代理、终端、远程访问等全局选项 |
| `config/providers/<id>.json` | 一个供应商的连接信息、模型列表和各模型开关 |
| `config/runtimes.json` | 各运行时的可执行文件路径、模型、推理强度、环境变量等 |
| `config/sandbox.json` | 全局沙箱策略、路径规则和项目引用 |
| `extensions.json` | 扩展、MCP、技能、插件和钩子的全局配置及项目引用 |
| `config/projects/<project_id>.json` | 该项目的沙箱和扩展覆盖值，有覆盖时才生成 |

项目 ID、路径、工作区模式、默认运行时、默认模型、推理强度和服务档位仍由 SQLite 项目记录管理，通过 `project.update` 修改。会话和历史记录继续由原有存储管理。

主文件示例

```json
{
  "schema_version": 2,
  "config": {
    "providers": ["local", "office"],
    "runtimes": "config/runtimes.json",
    "sandbox": "config/sandbox.json",
    "projects_dir": "config/projects"
  },
  "notifications": { "mute_sound": true }
}
```

`providers` 的顺序决定路由优先级。常规 ID 直接作为文件名，不适合作为文件名的旧 ID 在磁盘上使用 `encoded-<SHA256>`，原始 ID 保留在索引和文件内。未配置的分区可省略。守护进程只接受约定的相对路径，拒绝符号链接和大小写冲突的供应商 ID。

在 `config/sandbox.json` 的 `projects` 和 `extensions.json` 的 `project_overrides` 中，已注册的项目路径可以指向同一个项目文件。例子为 `{"/work/demo":{"$project":"proj-1"}}`。读取时校验项目 ID 和路径，再还原到原有的路径映射。未注册路径仍内联保存，沙箱沿用最长路径匹配。移除最后一组覆盖值会删除对应文件。

## 读取和保存

`settings.get` 返回包含完整 `settings` 的兼容视图以及 `settings_api: 2`。桌面端连接旧守护进程时使用旧保存接口。旧接口 `settings.save` 接受完整的逻辑设置对象，会替换所有设置。不要把磁盘上的主文件或 RPC 返回的外层对象传给它。

新建会话优先使用本次明确选择的值，再应用运行时匹配的项目默认值，最后回退到运行时设置。桌面端在项目没有指定相应默认值时仍可沿用上次选择。已有会话保持原有设置。

| RPC | 参数和行为 |
| --- | --- |
| `settings.patch` | 按字段合并 `notifications`、`title_generator`、`updater`、`storage`、`proxy`，支持 `bridge_codex_to_pi` 和 `auto_sync_local_magpie` 两个开关 |
| `runtimes.save` | `{"id":"pi","config":{"model":"example"}}` 只更新该运行时指定的字段 |
| `providers.save` | 按 `id` 新建或更新单个供应商。省略 `models` 保留旧列表，传入数组替换列表 |
| `providers.delete` | 按 `id` 从索引和磁盘移除对应供应商 |
| `project.settings.get` | 按 `project_id` 返回项目覆盖值 `overrides` 及运行时、模型、工作区和沙箱等 `effective` 字段 |
| `project.settings.save` | 替换传入的 `sandbox` 或 `extensions` 配置块。未传的块保留，传 `null` 或空对象清除该块 |
| `project.settings.reset` | 仅传 `project_id` 清除两类覆盖。加上 `"extensions":true` 或 `"sandbox":true` 可单独清除一类。保留 SQLite 项目记录 |

全局和运行时的字段合并支持用 `null` 删除对应子字段。供应商、运行时和全局的局部更新返回 `probe` 与 `quotas`，用于决定是否重新探测运行时和刷新额度。更改通知不会触发这两项操作。沙箱、终端、远程访问和计算机使用等专用保存接口仍负责各自的校验。

以下命令假定目标数据目录的新版守护进程已启动。替换示例项目 ID 后再运行。

```sh
kephal ctl settings.patch '{"notifications":{"mute_sound":true}}'
kephal ctl project.settings.get '{"project_id":"proj-1"}'
kephal ctl project.settings.save '{"project_id":"proj-1","sandbox":{"backend":"inherit","project_read":true}}'
kephal ctl project.settings.reset '{"project_id":"proj-1","sandbox":true}'
```

## 迁移与故障恢复

1. 新版守护进程首次打开旧配置时，保留原始 `settings.json.v1.bak`。如需迁移旧扩展映射，也保留 `extensions.json.v1.bak`。已有备份不会被覆盖。旧版完整代理列表沿用原有的一次性 OpenCode 升级逻辑。只读加载不会执行落盘迁移。
2. 每次写入只发布发生变化的文件。守护进程先写入 `config/.settings-undo.json`，再用临时文件同步和原子替换各配置及其 `.bak` 副本。写入失败时尝试回滚，若进程在提交途中退出，下次启动先执行恢复。不要手动删除待恢复的日志。
3. `.bak` 是最近提交内容的副本。文件缺失或无法解析时尝试从副本读取，守护进程启动时修复。无法还原的引用、未知格式版本或无可用副本的损坏文件会报错。请先备份整个数据目录，再检查报错的文件与索引是否匹配。
4. 降级前先退出桌面端和守护进程，保存完整的当前数据目录。旧守护进程不支持分片索引。可在独立目录恢复迁移前备份，将 `*.v1.bak` 复制回各自的原文件名。备份只包含迁移前的设置，迁移后的变更需另行保留。

配置、备份、恢复日志及 `settings.get` 的完整响应都可能包含凭据。新写入的配置和备份在 POSIX 系统上使用 `0600` 权限。不要提交到版本库或贴到诊断日志。单个配置文件上限为 64 MiB，恢复日志上限为 256 MiB。
