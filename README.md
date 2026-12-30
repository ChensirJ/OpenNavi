<p align="center">
  <img src="docs/OpenNavi.png" alt="OpenNavi" width="112" height="112">
</p>
<h1 align="center">OpenNavi</h1>
<p align="center">
  <strong>A native macOS workbench for PostgreSQL, MySQL, SQLite and Redis</strong>
</p>
<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="#quick-start">Quick start</a> · <a href="#keyboard-shortcuts">Shortcuts</a>
</p>

OpenNavi is built with SwiftUI and AppKit. Run a query, inspect a value, edit a row, or turn the result into a chart in the same window. For a local trial, all you need is a new SQLite file.

![A SQLite query sorted by product price, with the schema browser and result grid](docs/screenshots/workspace-en.png)

**macOS 14+ · English and Simplified Chinese · [Source releases](https://github.com/ChensirJ/OpenNavi/tags)**

[Connections](#connections) · [SQL](#sql) · [Editing](#editing) · [Schema design](#schema-design) · [Charts](#charts) · [Redis](#redis) · [Migration](#migration) · [Operations](#operations) · [Development](#development)

## Quick start

[Download the OpenNavi 1.0.30 installer and checksum](https://github.com/ChensirJ/OpenNavi/releases/tag/v1.0.30) for Apple Silicon on macOS 14+. This package is not Developer ID signed or notarized, so macOS may block installation.

Install full Xcode and Homebrew. The following builds a local app from source. The repository does not ship an Apple-notarized installer.

```sh
git clone https://github.com/ChensirJ/OpenNavi.git
cd OpenNavi
brew install libpq mysql-client pkgconf
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export PKG_CONFIG_PATH="$(brew --prefix libpq)/lib/pkgconfig:$(brew --prefix mysql-client)/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
sh Scripts/build-app.sh
open .build/OpenNavi.app
```

**Language:** choose **OpenNavi → Language / 语言 → English**, **简体中文**, or **System**, then quit and reopen the app. The system setting selects Chinese for Chinese locales and English otherwise. SQL, user data, object names and messages from database servers retain their original text.

### Try a chart in one minute

Choose **New Connection → SQLite → New Database**. Paste the following into a query tab and press **⌘ Return**. This example creates no tables and changes no data.

```sql
WITH orders(month, sales) AS (
  VALUES ('01', 9450), ('02', 12500), ('03', 11200),
         ('04', 15600), ('05', 13900), ('06', 18500)
)
SELECT month, sales FROM orders ORDER BY month;
```

Select **Chart**, set **Category** to `month` and **Measure** to `sales`. June should be the tallest column at **18,500**. Switch back to **Table** to inspect all six values.

![Monthly sales from January to June](docs/screenshots/chart-results-en.png)

## Connections

| Engine | Start here | Tools |
| --- | --- | --- |
| SQLite | Open or create a local file | Tables and views, SQL, file backups, integrity checks, VACUUM |
| PostgreSQL | Host, port, database, user and TLS settings | Schemas, cursor paging, row drafts, roles, active queries |
| MySQL | Connect to a MySQL 8.x server | Multiple results, InnoDB editing and sync, users and processes |
| Redis | Open the Redis workbench | Key browser, TTL, collection editors and RESP2 CLI |

- **Reconnect & switch databases:** double-click a saved connection in the sidebar (passwords default to macOS Keychain; hover to quick-delete). Click the top-right connection capsule to switch databases on the same PostgreSQL or MySQL server.
- **TLS, keepalive & auto-reconnect:** PostgreSQL supports `prefer` (default), `disable` (LAN servers without SSL), `require`, `verify-ca`, and `verify-full`, with TCP keepalives (30s idle) and silent auto-reconnect on idle drops, plus PostgreSQL 12+ compatibility. MySQL honors connect timeouts and SSL modes.
- **Objects & comments:** collapse/expand schemas in the sidebar, search by table name or table comment, and inspect views, functions, triggers, indexes and sequences. Right-click to view DDL, copy names or generate SELECT statements.

## SQL

Click **+** in the tab bar to open a separate session in the current database. Transactions stay in their original tab. If you are disconnected, the new tab starts disconnected too.

Run the selected text, or the entire editor if nothing is selected; click **Stop Query** on the busy overlay to cancel long-running queries (`PQcancel` on PostgreSQL / `KILL QUERY` on MySQL). Query tabs keep separate drafts, completion caches and results.

- **Live SQL autocomplete:** context-aware floating popup as you type (tables with comments after `FROM`/`JOIN`, schema/alias dot completion, on-demand column loading for large databases; `↑`/`↓`/`Tab`/`Enter`/`Esc`, or `Control+Space` to trigger manually).
- **Syntax hints & error-line jump:** highlights the error line in the gutter, shows actionable syntax hints in the bottom bar, and jumps straight to the error line on click.
- **Visual EXPLAIN plan:** **Explain** renders an interactive card tree showing scan health (full scan warnings vs. index scans), relative cost bars, plain-language explanations and a raw-text toggle.
- **Undo & editor shortcuts:** dedicated per-editor undo stack (`⌘Z`/`⇧⌘Z`, including Format SQL), `⌘/` line comments, `⌘D` duplicate line/selection, `⌘]`/`⌘[` indent/outdent and `⌘F` find/replace. Open SQL files from **Tools**.

**History & Snippets** keeps up to 300 history entries with SQL, connection, duration, status and row count. Search by SQL or connection, filter failures, copy or reload a query, delete an entry or clear the history. Built-in templates cover pagination, grouping, joins, CTEs, window functions and transactions. Save your own snippets or hide and restore built-ins.

![Query history with status filters, search and per-query actions](docs/screenshots/history-en.png)

> History and dashboard queries may contain literal values. Avoid embedding secrets in SQL. Local syntax checks do not execute the query. A warning about DROP, TRUNCATE, ALTER TABLE or UPDATE/DELETE without an outer WHERE is a reminder, not an authorization boundary.

## Editing

### Browse, filter and sort

Table browsing uses **100 rows per page**. SQL previews are limited to **1,000 rows** and display up to **20 result sets**. Check the status bar before exporting: a preview or page is not a full table.

On PostgreSQL and MySQL table pages, search across the table or combine column conditions. Match all or any, nest groups, compare numbers and text, and test for NULL. Shift-click headers to extend the sort. Drag a divider to resize a column. In a query result, filtering only searches loaded data.

![Column filter: price greater than 100 and note is not NULL](docs/screenshots/filters-en.png)

### Change rows safely

1. Open a **table with an explicit primary key**. Use **Edit Data** for the table editor. In supported server grids, double-click a writable cell or switch to the single-record form. Views and arbitrary SQL results are not automatically writable.
2. Choose **Add Row**. New rows appear at the top. Leave a field at its database default, enter a value, or explicitly set NULL. An empty string is different from either of those. Existing primary keys, generated fields and binary cells are read-only.
3. Review inserts, updates and marked deletions before committing. PostgreSQL grid drafts can span pages. If another client changes a row, reload and reconcile it rather than blindly retrying. Rollback guarantees require transactional storage.

![Table editor with an inserted row and a pending update](docs/screenshots/editor-en.png)

### Inspect JSON and copy rows

Right-click a cell to inspect the full value, pretty-print JSON or copy a WHERE condition. Copy a row as JSON or SQL INSERT for a reproducible example.

![Formatted product JSON with character and byte counts](docs/screenshots/json-en.png)

## Schema design

**New Table** opens a visual designer. Choose column types, defaults, nullability, primary keys, uniqueness and auto-increment, then add indexes and foreign keys. Inspect the generated DDL before applying it. On the **Structure** tab, **Edit Schema** opens the designer, not the row editor. Some SQLite changes require rebuilding the table.

![Inventory table definition and live CREATE TABLE preview](docs/screenshots/designer-en.png)

**ER Diagram** reads foreign keys from the connected database. Search to highlight a table, drag cards, pinch to zoom from 50% to 200%, double-click a card to browse its data, or export PNG. Missing lines usually mean the relationship is not declared as a foreign key.

![Customers, orders, line items and products linked by foreign keys](docs/screenshots/er-en.png)

**Test data:** right-click a table to generate test rows. Choose per-column rules such as sequences, random numbers, names, email addresses, timestamps, UUIDs, lists or constants. Inspect the five-row preview before writing. Use a disposable database.

## Charts

For a quick view, switch from **Table** to **Chart**. Choose column, bar, line, area, scatter, pie or donut. The chart uses up to 100 rows. Return a label column and at least one numeric column. Pie and donut values must be nonnegative with a positive total.

For reusable charts, open **Dashboard → New Dashboard → Add Chart**. Choose a source:

| Source | How to use it |
| --- | --- |
| SQL | Paste a read-only query such as the quick-start example. Choose category and measure columns by name, or use the first two columns. |
| Table & Fields | Pick a table or view, category, numeric field and aggregate. The database groups the result and returns up to 100 categories. |

![Chart configuration with SQL and Table & Fields source modes](docs/screenshots/chart-en.png)

Choose sum, average, count, minimum or maximum. Add a text filter, duplicate cards to compare metrics, move them earlier or later, and refresh one card or all cards. Each card shows the leading category and its value. Refresh runs the saved queries against the current connection.

![Dashboard comparing monthly sales and product prices](docs/screenshots/dashboard-en.png)

## Redis

Open **Tools → Redis Workbench**. Choose a logical database, filter keys with patterns such as `product:*`, select a key and inspect its type and TTL. The browser scans up to 500 keys. Edit strings, hash fields, lists, sets and sorted sets, or create a new key.

![A Redis hash and a sorted-set query in the CLI](docs/screenshots/redis-en.png)

Select a template or type a command and press **Return**. Try these individually. The example names come from the screenshot fixture; substitute keys from your test instance. Redis writes execute immediately, without the SQL grid's draft stage.

```text
PING
SCAN 0 MATCH product:* COUNT 100
HGETALL product:42
TTL product:42
ZRANGE popular 0 2 WITHSCORES
```

## Migration

| Task | What happens |
| --- | --- |
| Compare schemas | Compare tables, columns, primary keys and indexes within the same engine. Select differences to preview, copy or export DDL that would make the **target match the source**. Comparison does not apply it. |
| Compare and sync data | Match rows by primary key, inspect before/after values and apply selected inserts, changes or deletes to the target. Column names, types and primary keys must match. Intended for small tables, not replication. |
| Transfer tables | Copy schemas with optional data between SQLite, PostgreSQL and MySQL. Inspect type mappings and the per-table report. Data transfers skip oversized tables rather than copying a partial result. |
| CSV import | Append UTF-8 rows. The first record names target columns. Empty fields are passed as empty strings. A single record is limited to 32 MiB. |
| Export results | Export CSV, JSON, SQL INSERT, TSV or Markdown. Check whether the active result is a page or a bounded preview. |
| SQL dump and backup | Stream schema and INSERT statements for a table or database. A logical dump is not a complete physical backup. For SQLite, use Backups to save a separate file and reopen it to verify. |

**Plan around the limits:** comparison snapshots are bounded at 10,000 rows per side, with additional size and schema checks. Data transfer defaults to 50,000 rows per table. Review foreign keys, triggers, indexes and grants separately. MySQL replacement retains the previous table under an `_on_backup_*` name. Verify a recovery path before replacing data.

## Operations

- **Server monitor:** inspect PostgreSQL activity, MySQL processes or SQLite storage statistics. Enable three-second refresh, cancel supported queries, or run SQLite integrity checks and VACUUM. The available actions depend on the engine and privileges.
- **Access management:** inspect PostgreSQL roles and MySQL users, create or remove accounts, and grant or revoke privileges. Check the host and object scope before confirming. SQLite has no server accounts.
- **Batch jobs:** bind ordered SQL, CSV import and read-only CSV export steps to a database. Choose whether to stop on error. Earlier committed steps and output files survive later failures. Batch imports are limited to 64 MiB; exports to 100,000 rows and 64 MiB.
- **Schedules:** configure one-time or recurring jobs, inspect run history and revoke background credentials. A user LaunchAgent can run while logged in with the window closed. Missed triggers outside the 90-second grace period are not replayed. PostgreSQL background access requires separate Keychain authorization.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘ Return | Run selection or editor SQL |
| ⌘ Z / ⌘ ⇧ Z | Undo / Redo (including Format SQL) |
| ⌘ / | Toggle line comments (`-- `) |
| ⌘ D | Duplicate current line or selection |
| ⌘ ] / ⌘ [ | Indent / Outdent lines |
| Control + Space / ⌥ Esc | Trigger SQL autocomplete |
| ⌘ F / ⌘ ⌥ F / ⌘ G | Find / Replace / Next match |
| Tab / ⇧ Tab (grid edit) | Move to next / previous editable column |
| ⌘ O | Manage SQLite files |
| ⌘ ⌥ L / ⌘ ⌥ D | Connections / disconnect |
| ⌘ ⇧ ] | Next query tab |
| ⌘ ⌥ E / ⌘ ⇧ B | Export CSV / backups |

## Development

```sh
swift test
# Docker: mysql:8.4, postgres:16, redis:7-alpine
sh Scripts/test-isolated.sh
```

The integration script expects those images locally, starts disposable instances on loopback and stops them on exit. Avoid pointing write tests at real databases. [The screenshot harness](Scripts/verify-databases.sh) renders native views with isolated fixtures. Screenshots above use SQLite sample data and a temporary Redis server.

- [Swift sources](Sources/OpenNavi) · [Tests](Tests/OpenNaviTests) · [Language catalog](Sources/OpenNavi/Language.swift)
- [Local packaging](Scripts/package-macos.sh) and [verification](Scripts/verify-package.sh). Ad hoc signing is not Developer ID signing or notarization.
- [MCP acceptance harness](Scripts/opennavi-mcp.py): restricted to a designated local PostgreSQL test table, not a general-purpose database endpoint.

## License scope

MITNC-1.1 applies only to original project material that the project copyright holder has authority to relicense. Third-party material, dependencies, and assets remain subject to their respective licenses. See [LICENSE](LICENSE).
