# OpenNavi

[English](README.md) · **简体中文**

OpenNavi 是使用 SwiftUI 和 AppKit 构建的原生 macOS 数据库工作台，支持 PostgreSQL、MySQL、SQLite 和 Redis。

![SQLite 查询工作台实机截图](docs/screenshots/workspace-zh.png)

## 快速开始

需要 macOS 14 或更高版本、完整 Xcode 和 Homebrew。此版本发布源码，不提供已公证安装包。

```sh
git clone https://github.com/ChensirJ/OpenNavi.git
cd OpenNavi
brew install libpq mysql-client pkgconf
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export PKG_CONFIG_PATH="$(brew --prefix libpq)/lib/pkgconfig:$(brew --prefix mysql-client)/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
sh Scripts/build-app.sh
open .build/OpenNavi.app
```

选择「新建连接 → SQLite」新建本地文件，无需数据库服务器。运行以下查询后切换到「图表」：

```sql
SELECT 'January' AS month, 9450 AS sales
UNION ALL SELECT 'February', 12500;
```

通过「OpenNavi → Language / 语言」选择简体中文、英文或跟随系统，重启后生效。部分高级界面和诊断信息仍为中文。

## 主要功能

- **SQL 工作台**：多标签查询、格式化、执行计划、历史与代码片段。
- **数据编辑**：分页、按列筛选、可编辑字段双击修改以及提交前预览。
- **可视化**：结果图表、可缩放 ER 图、支持手写 SQL 或下拉选择表和字段的仪表板。
- **数据库管理**：表设计、结构比较、导出和批作业调度。具体功能取决于引擎和权限。
- **Redis 工作台**：浏览键值、设置 TTL、选择命令模板、回车执行命令。

![图表配置实机截图](docs/screenshots/chart-zh.png)

截图来自 macOS 实际运行的原生视图，使用临时 SQLite 示例数据。

## 验证

在上述环境执行 `swift test`。数据库集成脚本会创建并修改测试对象，请仅使用隔离的测试环境。执行结构变更和同步前请备份数据。
