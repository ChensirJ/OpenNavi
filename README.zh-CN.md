<p align="center">
  <img src="docs/OpenNavi.png" alt="OpenNavi" width="112" height="112">
</p>
<h1 align="center">OpenNavi</h1>
<p align="center">
  <strong>原生 macOS 数据库工作台，支持 PostgreSQL、MySQL、SQLite 和 Redis</strong>
</p>
<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="#快速开始">快速开始</a> · <a href="#快捷键">快捷键</a>
</p>

OpenNavi 使用 SwiftUI 和 AppKit 构建。在同一个窗口里，可以写 SQL、查看完整字段、修改记录，也可以把结果切换为图表。第一次试用只需新建一个 SQLite 文件，无需启动数据库服务器。

![SQLite 工作台：左侧浏览表，右侧执行查询并按商品价格查看结果](docs/screenshots/workspace-zh.png)

**macOS 14 及以上 · 简体中文和英文 · [查看源码版本](https://github.com/ChensirJ/OpenNavi/tags)**

[连接](#连接) · [SQL](#sql) · [数据编辑](#数据编辑) · [结构设计](#结构设计) · [图表](#图表) · [Redis](#redis) · [迁移](#迁移) · [运维](#运维) · [开发](#开发)

## 快速开始

[下载 OpenNavi 1.0.30 安装包及校验文件](https://github.com/ChensirJ/OpenNavi/releases/tag/v1.0.30)（Apple Silicon，macOS 14+）。安装包未经 Developer ID 签名或 Apple 公证，macOS 可能阻止安装。

准备好完整版 Xcode 和 Homebrew。以下命令从源码构建本地应用；仓库不提供经 Apple 公证的安装包。

```sh
git clone https://github.com/ChensirJ/OpenNavi.git
cd OpenNavi
brew install libpq mysql-client pkgconf
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export PKG_CONFIG_PATH="$(brew --prefix libpq)/lib/pkgconfig:$(brew --prefix mysql-client)/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
sh Scripts/build-app.sh
open .build/OpenNavi.app
```

**切换语言**：在 macOS 菜单栏选择 **OpenNavi → Language / 语言**，选择简体中文、English 或跟随系统，然后退出并重新打开应用。跟随系统时，中文环境显示简体中文，其余环境显示英文。SQL、用户数据、对象名称和数据库服务器返回的消息保留原文。

### 一分钟做出第一张图

选择 **新建连接 → SQLite → 新建数据库**。将以下查询粘贴到查询标签页，按 **⌘ 回车** 运行。示例不建表，也不改动任何数据。

```sql
WITH orders(month, sales) AS (
  VALUES ('01', 9450), ('02', 12500), ('03', 11200),
         ('04', 15600), ('05', 13900), ('06', 18500)
)
SELECT month, sales FROM orders ORDER BY month;
```

切换到 **图表**，分类选 `month`，数值选 `sales`。最高的一根柱应该是 6 月的 **18,500**。切回 **表格** 即可核对六行原始结果。

![1 至 6 月销售额柱状图](docs/screenshots/chart-results-zh.png)

## 连接

| 引擎 | 连接方式 | 常用功能 |
| --- | --- | --- |
| SQLite | 打开或新建本地文件 | 表和视图、SQL、文件备份、完整性检查、VACUUM |
| PostgreSQL | 主机、端口、数据库、用户及 TLS 设置 | Schema、游标翻页、行编辑草稿、角色和活跃查询 |
| MySQL | 连接 MySQL 8.x 服务 | 多结果集、InnoDB 数据编辑与同步、用户和进程 |
| Redis | 打开 Redis 工作台 | Key 浏览、TTL、集合编辑器和 RESP2 命令行 |

- **快速重连与切库**：双击侧栏中已保存的连接即可重连（默认保存密码到 macOS 钥匙串，悬浮支持快速删除）。支持按名称和颜色区分环境，点击顶部连接胶囊可在同一 PostgreSQL / MySQL 实例下快速切换数据库。
- **TLS 与保活重连**：PostgreSQL 支持 `prefer`（默认）、`disable`（局域网无 SSL 实例）、`require`、`verify-ca`、`verify-full` 模式，默认开启 TCP Keepalive（30s 空闲探测）并在空闲断连后自动静默重连；兼容 PostgreSQL 12+。MySQL 支持连接超时与 SSL 模式设置。
- **查找对象与备注**：侧栏支持按 Schema 折叠/展开、按表名与表注释搜索，并直接展示表注释；支持切换表和视图、函数、触发器、索引与序列。右键可查看 DDL、复制名称或生成 SELECT 语句。

## SQL

点击标签栏的 **+**，默认在当前数据库开启独立会话，不共享原标签的事务。未连接数据库时，新标签也保持未连接。

有选区时只运行选中 SQL，没有选区时运行全文；执行慢查询时可点击遮罩中的 **停止查询** 立即中断（PostgreSQL `PQcancel` / MySQL `KILL QUERY`）。不同标签页独立保留 SQL 草稿、补全缓存和结果。

- **实时文字补全**：输入字母或 `.` 自动弹出上下文感知补全列表（`FROM`/`JOIN` 后优先表/视图与注释，`schema.` 或 `别名.` 后补全对应表或字段，大库按需加载字段；支持 `↑`/`↓`/`Tab`/`Enter`/`Esc` 及 `Control + Space` 手动触发）。
- **语法提醒与报错行跳转**：报错时在编辑器对应行显示红点与淡红高亮，底部状态栏附加中文语法提示，点击 `第 N 行 ↗` 直接跳转光标到报错行。
- **可视化执行计划（EXPLAIN）**：点击 **执行计划** 自动以可视化卡片呈现扫描方式（全表扫描警告/索引扫描健康）、预估成本进度条与中文通俗解读，也可一键切换原始文本。
- **撤销与编辑体验**：内置独立撤销栈（`⌘Z` / `⇧⌘Z`，格式化 SQL 亦可撤销），支持 `⌘/` 注释、`⌘D` 复制行、`⌘]`/`⌘[` 缩进调整及 `⌘F` 查找替换。也可以从 **工具箱** 运行本地 SQL 文件。

**历史与片段** 最多保留 300 条查询记录，包括 SQL、连接、耗时、状态和行数。可按 SQL 或连接搜索、筛选失败记录、复制、载入、单条删除或清空。内置模板涵盖分页、分组、连接、CTE、窗口函数和事务；还可保存自定义片段，隐藏或恢复内置模板。

![查询历史：状态筛选、搜索和单条操作](docs/screenshots/history-zh.png)

> 历史记录和仪表板可能保存 SQL 中的字面值，请勿把凭据写入 SQL。本地语法检查不代表查询已执行。DROP、TRUNCATE、ALTER TABLE 及未检测到外层 WHERE 的 UPDATE/DELETE 会触发风险提醒，但不能替代数据库权限控制。

## 数据编辑

### 浏览、筛选和排序

表浏览按 **每页 100 行** 展示。SQL 查询预览最多 **1,000 行**，最多展示 **20 组结果**。导出前请先看状态栏：当前页或查询预览不等于整张表。

在 PostgreSQL 和 MySQL 表浏览中，可以搜索整表或组合列条件。支持全部满足、任一满足、嵌套分组、数值比较、文本包含和 NULL 判断。按住 Shift 点击表头追加排序列，拖动分隔线调整列宽。普通 SQL 结果筛选只搜索已加载的数据。

![组合筛选：价格大于 100，且备注不为 NULL](docs/screenshots/filters-zh.png)

### 修改和提交

1. 打开**有显式主键的表**，点击结果栏中的 **+ 新增行** 或 **编辑数据**，也可直接双击可写单元格进入行内编辑；编辑时按 **Tab / Shift+Tab** 可顺畅切换到下一列/上一列。视图和任意 SQL 结果不能直接当作可写表。
2. 当字段有数据库备注时，结果集表头自动以**主标题显示备注、下方小字显示列名**；`NULL` 值以浅灰斜体徽标呈现以区分字符串 `"NULL"`。
3. 提交前预览新增、修改和标记删除的记录。PostgreSQL 网格草稿可跨页保留。如其他客户端修改了原行，请重新加载并核对冲突。回滚能力取决于底层存储是否支持事务。

![数据编辑器：顶部为新增行，下面为待提交的修改](docs/screenshots/editor-zh.png)

### 查看 JSON 和复制记录

结果单元格支持直接划选文字按 **⌘C** 复制，也支持单击选中单元格按 **⌘C** 复制。右键单元格可查看完整内容、格式化 JSON、复制单元格值、复制列名或复制为 WHERE 条件；整行可复制为 **TSV（适合直接粘贴到 Excel）**、JSON 或 SQL INSERT。

![商品 JSON 格式化视图及字符、字节统计](docs/screenshots/json-zh.png)

## 结构设计

**新建表** 打开可视化设计器。可以设置列类型、默认值、非空、主键、唯一、自增，并添加索引和外键。执行前先核对生成的 DDL。在 **结构** 标签页点击 **编辑结构** 打开的是表设计器，而不是数据编辑器。部分 SQLite 结构变更需要重建表。

![库存表字段定义与 CREATE TABLE 实时预览](docs/screenshots/designer-zh.png)

**ER 图** 读取数据库中已声明的外键。针对千表级大库默认智能选取关联最紧密的 24 张表，左侧提供可折叠选表栏（支持 Schema、关键字、仅看有外键表筛选及「一键展开关联表」，上限 60 张表以保持流畅）。支持拖动卡片、双指缩放、双击浏览数据与导出 PNG。若两张表只有业务关联、没有声明外键，图中不会自动补线。

![客户、订单、明细和商品之间的外键关系](docs/screenshots/er-zh.png)

**测试数据**：右键表可生成测试行。按列设置递增序列、随机数、姓名、邮箱、时间戳、UUID、枚举或固定值等规则。写入前先检查五行样例，建议只在测试库使用。

## 图表

在结果区从 **表格** 切到 **图表**，可选择柱状图、条形图、折线图、面积图、散点图、饼图或环形图。图表最多使用 100 行。查询应返回分类列和至少一个数值列。饼图与环形图要求数值非负且合计大于零。

需要重复查看时，打开 **仪表板 → 新增仪表板 → 添加图表**。数据源有两种配置方式：

| 数据源 | 使用方式 |
| --- | --- |
| 手写 SQL | 粘贴只读查询，例如快速开始中的 SQL。可显式填写分类列和数值列名，默认使用前两列。 |
| 选择表与字段 | 下拉选择表或视图、分类字段、数值字段和聚合方式。数据库执行分组，最多返回 100 个分类。 |

![图表配置：手写 SQL 与选择表和字段两种模式](docs/screenshots/chart-zh.png)

聚合支持求和、平均、计数、最小值和最大值。可加文本筛选，复制图表对比指标，调整卡片顺序，单独刷新或全部刷新。每张卡片显示最高值及对应分类。刷新会在当前连接上运行保存的查询。

![仪表板：月销售额与商品价格对比](docs/screenshots/dashboard-zh.png)

## Redis

打开 **工具箱 → Redis 工作台**。选择逻辑数据库，以 `product:*` 等模式筛选 Key。选中后查看类型和 TTL。浏览器最多扫描展示 500 个 Key。支持编辑 String、Hash、List、Set、ZSet，也可新建 Key。

![Redis Hash 字段和 CLI 中的有序集合查询](docs/screenshots/redis-zh.png)

从命令模板选择或手动输入命令，按 **回车** 执行。以下示例逐条运行，键名来自截图用的测试库，请按实际情况替换。Redis 写命令会立即生效，没有 SQL 表格的草稿提交步骤。

```text
PING
SCAN 0 MATCH product:* COUNT 100
HGETALL product:42
TTL product:42
ZRANGE popular 0 2 WITHSCORES
```

## 迁移

| 任务 | 行为和边界 |
| --- | --- |
| 结构比较 | 在同种引擎之间比较表、列、主键和索引。勾选差异后预览、复制或导出 DDL，方向是**让目标与源一致**。比较本身不会执行变更。 |
| 数据比较与同步 | 按主键匹配，核对目标原值与源值，只将勾选的新增、修改和删除写到目标。列名、类型和主键须匹配。适用于小表核对，不是持续复制工具。 |
| 跨库数据传输 | 在 SQLite、PostgreSQL、MySQL 之间迁移表结构，可选择带数据。请检查类型映射与逐表报告。超限表会跳过，不会仅复制部分数据。 |
| CSV 导入 | 以 UTF-8 追加数据，首行填写目标列名。空字段按空字符串传递，单条记录上限为 32 MiB。 |
| 导出结果 | 可导出 CSV、JSON、SQL INSERT、TSV 或 Markdown。导出前检查当前结果是表分页还是有限行数的查询预览。 |
| SQL 转储与备份 | 按行输出单表或整库的结构与 INSERT 语句。逻辑转储不等于完整物理备份。SQLite 可通过备份中心另存文件，再重新打开验证。 |

**操作前确认限制**：数据比较每侧最多 10,000 行，另有快照容量与表结构检查。数据传输默认每表最多 50,000 行。外键、触发器、索引和授权需要另外核对。MySQL 替换时会将原表保留为 `_on_backup_*`。执行替换前请验证恢复方案。

## 运维

- **服务器监控**：查看 PostgreSQL 活跃查询、MySQL 进程或 SQLite 存储统计。支持每三秒刷新、取消支持的查询，以及 SQLite 完整性检查和 VACUUM。可用操作取决于引擎与权限。
- **用户与权限**：查看 PostgreSQL 角色和 MySQL 用户，创建或删除账号，授予或撤销权限。确认前请核对主机和对象范围。SQLite 没有服务器用户体系。
- **批作业**：将有序的 SQL、CSV 导入、只读查询导出步骤绑定到数据库。可选择遇错停止或继续。后续步骤失败不会撤销已提交的步骤或已生成的文件。批导入上限为 64 MiB；批导出上限为 100,000 行及 64 MiB。
- **定时计划**：设置单次或重复任务、查看运行历史、撤销后台凭据。用户登录期间，即使关闭窗口，用户级 LaunchAgent 仍可执行作业。超过 90 秒宽限期的历史触发不会补跑。PostgreSQL 后台运行需单独授权钥匙串凭据。

## 快捷键

| 快捷键 | 操作 |
| --- | --- |
| ⌘ 回车 | 运行选区或全文 SQL |
| ⌘ Z / ⌘ ⇧ Z | 撤销 / 重做（含格式化操作） |
| ⌘ / | 注释 / 取消注释当前行或选中多行 |
| ⌘ D | 复制当前行或选中内容 |
| ⌘ ] / ⌘ [ | 增加 / 减少缩进 |
| Control + Space / ⌥ Esc | 手动呼出 SQL 补全菜单 |
| ⌘ F / ⌘ ⌥ F / ⌘ G | 查找 / 替换 / 下一个匹配 |
| Tab / ⇧ Tab（网格编辑） | 切换到下一列 / 上一列可写单元格 |
| ⌘ O | 管理 SQLite 文件 |
| ⌘ ⌥ L / ⌘ ⌥ D | 连接管理 / 断开会话 |
| ⌘ ⇧ ] | 下一个查询标签页 |
| ⌘ ⌥ E / ⌘ ⇧ B | 导出 CSV / 备份中心 |

## 开发

```sh
swift test
# Docker: mysql:8.4, postgres:16, redis:7-alpine
sh Scripts/test-isolated.sh
```

集成脚本要求上述镜像已在本机，使用回环地址启动临时实例，结束时停止。请勿将写入测试指向业务数据库。[截图脚本](Scripts/verify-databases.sh) 用隔离样例渲染原生界面。文中截图来自 SQLite 示例数据和临时 Redis 服务。

- [Swift 源码](Sources/OpenNavi) · [测试](Tests/OpenNaviTests) · [语言资源](Sources/OpenNavi/Language.swift)
- [本地打包](Scripts/package-macos.sh) 与 [安装包校验](Scripts/verify-package.sh)。临时签名不等同于 Developer ID 签名或 Apple 公证。
- [MCP 验收工具](Scripts/opennavi-mcp.py)：仅面向指定的本地 PostgreSQL 验收表，并非通用数据库接口。
