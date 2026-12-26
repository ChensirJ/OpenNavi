# OpenNavi

**English** · [简体中文](README.zh-CN.md)

OpenNavi is a native macOS database workbench built with SwiftUI and AppKit. Explore PostgreSQL, MySQL and SQLite databases, or inspect Redis keys and run commands without leaving the app.

![OpenNavi running a SQLite query](docs/screenshots/workspace-en.png)

## What you can do

- **Query:** open multiple tabs, format SQL, inspect execution plans, and reuse history and snippets.
- **Edit:** browse paginated tables, filter columns, edit supported cells in place and review pending changes before committing.
- **Visualize:** switch query results to charts, build dashboards from SQL or selected fields, and explore relationships in a zoomable ER diagram.
- **Manage:** design tables, compare schemas, export results, and schedule batch jobs. Available operations depend on the engine and permissions.
- **Redis:** browse keys, inspect values, set TTLs and press Return to run CLI commands.

![Chart settings with SQL and table sources](docs/screenshots/chart-en.png)

Screenshots are native app views rendered on macOS with a temporary SQLite database, not mockups.

## Build and run

Requires macOS 14 or later, full Xcode, and Homebrew. Start with an empty SQLite database; no server is required.

```sh
git clone https://github.com/ChensirJ/OpenNavi.git
cd OpenNavi
brew install libpq mysql-client pkgconf
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export PKG_CONFIG_PATH="$(brew --prefix libpq)/lib/pkgconfig:$(brew --prefix mysql-client)/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
sh Scripts/build-app.sh
open .build/OpenNavi.app
```

Choose **New Connection → SQLite**, create a file, then run:

```sql
SELECT 'January' AS month, 9450 AS sales
UNION ALL SELECT 'February', 12500;
```

Select **Chart** to compare the two months. To change the interface language, choose **OpenNavi → Language / 语言**, then restart. The default follows the system (Chinese or English). Some diagnostics and advanced views remain in Chinese.

## Testing and distribution

Run `swift test` with the environment above. For database integration tests use disposable instances only; the scripts create and modify test objects. Back up data before applying schema or synchronization changes.

This is a **source release**. Local builds are not Apple-notarized distribution packages. Do not commit database files, credentials, or signing identities.
