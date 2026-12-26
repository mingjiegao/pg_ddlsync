# pg_ddlsync user test matrix

**Can I change a table, keep writing to it, and trust what each subscriber sees?** Use this document to design and name cases for PostgreSQL 19 and pg_ddlsync 1.0. It describes expected behavior. A listed case makes no claim about current test coverage. Start with [six representative cases](#case-examples) for a first pass.

| What I want to do | Start here |
| --- | --- |
| Install, connect, or adopt existing tables | [First use](#first-use) |
| Plan a migration or find out which changes stay local | [Schema changes](#schema-changes) · [Data types and conversions](#data-types-and-conversions) |
| Deploy while applications are reading and writing | [Transactions and concurrency](#transactions-and-concurrency) |
| Change who receives a table or stop tracking it | [Subscriptions and routing](#subscriptions-and-routing) |
| Diagnose a problem, restore a backup, or switch writers | [Operations and recovery](#operations-and-recovery) |
| Generate a test or extend the matrix | [Case examples](#case-examples) · [Checking coverage](#checking-routine-coverage) · [Adding cases](#adding-cases) |

## How to read the matrix

1. **Pick a user action.** Start with [the quick start](README.md#quick-start), [supported SQL](README.md#supported-ddl-matrix) and [operating procedures](docs/operations.md) for the user-facing contract.
2. **Expand one row.** In a workflow table, every comma-separated key in **Run** is a separate case. `base` names the baseline case. In the schema grid, each applicable **column** is a separate case. The case ID is `row.key`, for example `COL-02.live` or `JOIN-03.preseeded`. An arrow within an action means ordered steps in the same case.
3. **Use the row's starting state.** Apply the defaults below only where the row is silent. Each case starts independently. Check intermediate results after each committed step. Within one transaction, check intermediate changes on the issuing node only.
4. **Check the outcome and the next operation.** Check the change on the subscriber even when the publisher reports success.

Priorities guide case generation. **P0** protects first use, committed data and recovery from silent divergence. **P1** covers routine variations, errors and operating procedures. **P2** exercises scale and sustained workload. Priorities do not prescribe a test runner or CI schedule.

### Default user setup

- One writer **A** and one subscriber **B**. The same subscription carries the business publication and `p_ddl`. Use default settings, matching builds and a ready subscription. An administrator sets up replication and registers tables. An ordinary table owner runs migrations. Use the administrative role for subscription and publication changes.
- Use `app.orders(id integer PRIMARY KEY, qty integer, note text)` and an independent `app.payments(id integer PRIMARY KEY)` on the same subscription. Both are registered unless the case concerns setup. Begin live cases with order `(1, 4, 'old')` on both nodes. Reserve ID 2 for a new order and a distinct payment ID for each progress check.
- Adapt only the prerequisites needed for the action. For example, create an index before testing its removal and start without a primary key when adding one. Provide matching dependent types on both nodes unless deliberately testing a missing type.
- Before each case, record the intended recipients, expected table names, definitions and rows independently of what the extension reports. For a multi-node change, check every intended destination and every excluded destination.

### What proves the result

| Outcome | Required observations |
| --- | --- |
| **Sync** | After commit, compare the relevant definitions by qualified name and the exact old and new rows by key. Exercise the changed behavior. The next payment arrives exactly once. Excluded destinations retain their prior state. |
| **Reject** | The issuing session gets an actionable error identifying the problem. Roll back the failed transaction if necessary. Check the original state on all nodes, correct the request and prove a valid operation succeeds. |
| **Blocked** | The transaction committed on A. The affected subscriber identifies the failing object or dependency. No part of that transaction or later payment becomes visible there. Repair the cause, resume and verify the entire backlog once. |
| **Local** | Only the issuing node changes the specified property. Replicated data and a subsequent supported change still reach their intended destinations. |
| **Undo** | No rolled-back definition, registration or row survives. Earlier committed work remains. A subsequent valid transaction succeeds. |
| **Wait** | Prove the operation is waiting for the specified user action. Check which work still completes, release the blocker and verify the final state. |
| **Check** | Verify the stated diagnostic or operational decision against a known condition. For read-only actions, verify the underlying state is unchanged. |

Use a bounded wait for a specific result. For absence checks, first observe a later committed marker on the same healthy subscription. For an expected stall, observe the actual blocker or replay error before checking absence. A timeout, a running worker and a zero error count are each insufficient evidence. Compare definitions **and** historical values even when new writes match.

## First use

### Connect two databases

| ID | Priority | Starting point and user action | Run | Expected result |
| --- | --- | --- | --- | --- |
| START-01 | P0 | Follow the README on two fresh databases, from installation through both renames. | base | **Sync**. Use a bounded subscriber-side wait for the registered `app.vip_orders` and both rows. Prices are 100 and 300, discounts are 10 and 50, and the item index exists. No user-created triggers are needed. |
| START-02 | P1 | Check readiness before the first registration with one missing prerequisite. | preload, logical-wal, sender, activity-tracking | **Check**. Identify the missing prerequisite, correct it, restart where required and complete START-01. |
| START-03 | P0 | Add the extension to a database that already publishes business tables. | explicit, schema, all-with-exclusions | **Check**. Business membership, exclusions and options survive. Business publications do not expose extension tables. Existing writes still arrive. |
| START-04 | P1 | Install where an unrelated publication already uses `p_ddl`. | base | **Reject**. Preserve the original publication and its members. Resolve the name conflict and retry. |
| START-05 | P0 | Attach DDL replication to a running data subscription with streaming off and default refresh. | add-publication, set-publication | **Sync**. Previously copied rows stay unique. After registration a new column and its first value arrive together. |
| START-06 | P0 | Attempt an incompatible subscription setup, including attaching a two-phase stream with a prepared payment or replacing a disabled channel. | attach-without-refresh, streaming-on, two-phase-on, second-incoming-ddl, two-phase-attach, disabled-channel | **Reject**. Preserve the existing subscription, its origin and any prepared work. After normal transaction completion or planned retirement, retry with one compatible subscription and verify an actual migration. |

### Decide how to enroll a table

Assume a healthy subscription. For a missing or unmapped target, start the subscription **before** adding the new table to an explicit publication. For a populated source, seed the rows on A before adding the table, so that registration is the first operation that can block on B. For a ready target, finish the initial copy or verify matching preseeded data first.

| ID | Priority | Source and destination before registration | Run | Checks | User action and expected result |
| --- | --- | --- | --- | --- | --- |
| JOIN-01 | P0 | A empty, table absent on B | schema-missing, schema-exists | — | Register before the first insert. **Sync** creates the table and its supported objects. Insert and read the first order. |
| JOIN-02 | P0 | A and B empty, existing compatible target | ready, new-unmapped | — | Register. **Sync** reuses B's table. Verify a later migration and write without rebuilding B. |
| JOIN-03 | P0 | A populated, matching definition on B | initial-copy, preseeded | — | Wait for native copy to finish, or verify all subscribed data independently before using `copy_data = false`. Register once ready. **Sync** keeps each old row once. |
| JOIN-04 | P0 | A populated, B lacks the table or a ready mapping. A's sender is streaming. | missing-table, unmapped-table | blocked, resume, rows | Register prematurely. **Blocked**. Prepare matching data and a ready mapping at a consistent point, then retry replay. No empty replacement or duplicate copy. |
| JOIN-05 | P0 | B has a conflicting existing definition | column-name, type, nullability, stored-formula, virtual-formula | blocked, resume, rows | Register. **Blocked**. Identify the mismatch and correct it on B. Verify the registration and a later write after replay resumes. |
| JOIN-06 | P0 | A cannot establish a usable route | unpublished, no-ready-slot, inactive-slot, business-only, split-subscriptions | — | Register. **Reject** on A before enrollment. Restore coverage on one subscription and retry. |
| JOIN-07 | P1 | A's table or publication cannot carry the required changes | partitioned, inherited, temporary, unlogged, foreign, zero-column, row-filter, column-list | — | Attempt enrollment. **Reject** the incompatible setup. A compatible ordinary table can still be registered. |
| JOIN-08 | P1 | A's table includes an unsupported constraint | foreign-key, exclusion, deferrable | — | Register. **Reject** with the existing definition and rows intact. |
| JOIN-09 | P0 | Same table name in two schemas, only one selected for tracking | qualified-name, quoted-mixed-case, changed-search-path | — | Register and rename the chosen table. **Sync** changes exactly that object. Verify the other table by name and data. |
| JOIN-10 | P0 | Both encodings represent `café`. Use that column in a generated expression. | utf8-latin1-new, latin1-utf8-new, utf8-latin1-existing, latin1-utf8-existing, utf8-utf8-existing, framing | — | Register a missing empty target or a ready populated one. **Sync** preserves the identifier, formula, computed values and next write. |
| JOIN-11 | P1 | A user tries to register from a subscriber or enroll an already registered table | subscriber, duplicate | — | **Reject**. Preserve the existing registration set and timestamps. Use `refresh_table` for a new destination. |
| JOIN-12 | P0 | Native copy is still in progress while A updates an old row and inserts another. | during-copy, after-copy | — | Attempt registration with a short lock timeout during COPY. **Reject** without registering on either node. Wait for READY, compare both rows and retry. **Sync** one registration, a new column and a fresh write. |
| JOIN-13 | P0 | A failed concurrent unique index build leaves an invalid index on an empty source table. | invalid-index | — | **Reject** registration with the index name and no event. Remove the invalid index and retry. **Sync** two rows with the same indexed value. |

## Schema changes

Read **across** a row to see how existing data changes the contract. Read **down** a column to generate a suite for one stage of a table's life.

| Key | Starting point | Action |
| --- | --- | --- |
| `new` | Empty table on A, no table on B | Define the feature on A **before** registration. Register and exercise it with the first row. |
| `empty` | Registered, both tables empty | Apply the change on A and commit. Insert the first row afterwards. |
| `live` | Registered, existing rows on both nodes | Apply the change on A and commit. Check old values before inserting new rows. |
| `undo` | Same setup as `live` | Run the change in a transaction, confirm it took effect on A, then roll back. Compare the original state and test the old behavior. |

**S** = Sync, **R** = Reject, **L** = Local, **U** = Undo. **—** generates no case. For example, renaming requires an existing object, and a rejected live change has no successful change to undo. Each non-dash cell is mandatory at its row's priority. The last column adds checks for successful changes. For other outcomes, apply the [outcome rules](#what-proves-the-result) to the same objects.

Apply backfill checks to `live`. For `undo` verify the original rows. For `new` and `empty`, seed a row after creation or migration before probing updates or deletes. After a table drop, check absence and use a different table for the progress marker. Isolate deliberately invalid writes in separate transactions or savepoints so they cannot undo a valid migration.

| ID | Priority | User action | new | empty | live | undo | What the user must be able to verify |
| --- | --- | --- | :---: | :---: | :---: | :---: | --- |
| COL-01 | P0 | Add a nullable text column | S | S | S | U | Old rows read NULL. New rows distinguish NULL, empty text and explicit text. |
| COL-02 | P0 | Add `discount integer NOT NULL DEFAULT 10` | S | S | S | U | Old and omitted values are 10. An explicit 50 stays 50. NULL is rejected. |
| COL-03 | P0 | Add `created_at timestamptz DEFAULT now()` | S | S | R | — | With no backfill, each new order has the timestamp assigned on A. |
| COL-04 | P0 | Add nullable `created_at` → set `DEFAULT now()` for future writes | — | S | S | U | An old row stays NULL. A later omitted value gets A's timestamp. |
| COL-05 | P0 | Change `qty` from integer to bigint | — | S | S | U | Old quantity stays 4. A new quantity of 3000000000 round-trips. |
| COL-06 | P1 | Change the collation of a text column to a shared nondefault collation | — | S | S | U | Compare the named collation and ordering of the same sample strings. |
| COL-07 | P0 | Drop `note` | — | S | S | U | The field disappears. Remaining values stay with the correct keys. Update a remaining field. |
| COL-08 | P0 | Rename `qty` to `units` | — | S | S | U | New name works, old name is gone and subsequent writes use `units`. |
| COL-09 | P1 | Set a column default to 9 → change it to 42 → drop it | — | S | S | U | Check the default after each step. Earlier values stay fixed. Later omitted values give 9, 42, then NULL. |
| COL-10 | P1 | Replace a non-NULL default with `SET DEFAULT NULL` | — | S | S | U | Existing values remain. An omitted value produces NULL. |
| GEN-01 | P0 | Add a stored generated total `qty * 2` | S | S | S | U | An old quantity of 4 gives 8. Updating it to 5 gives 10. |
| GEN-02 | P1 | Add a virtual generated total `qty * 2` | S | S | S | U | Check virtual mode and read the recalculated value after updating `qty`. |
| GEN-03 | P0 | Replace a stored expression `qty * 2` with `qty * 3` | — | S | S | U | The existing total changes from 8 to 12. Future writes use the new formula. |
| GEN-04 | P1 | Drop a stored generation expression | — | S | S | U | Existing results remain. The application can now supply the value. |
| ID-01 | P0 | Define a `serial` key | S | — | — | — | The owned sequence and default exist. Two generated keys arrive unchanged. |
| ID-02 | P0 | Define an identity key starting at 10 with increment 5 | S | — | — | — | Compare identity mode, options and assigned keys 10 and 15. |
| ID-03 | P1 | Add identity to an existing non-null integer column → change its increment → drop identity | — | S | S | U | Start above existing keys. Check each definition, generated keys and the return to explicit values. |
| ID-04 | P0 | Narrow multiple identity columns when subscriber counters differ from the publisher | — | — | S | — | Reset only counters outside the new type bounds and retain assigned keys and valid local counters. |
| KEY-01 | P0 | Add a named NOT NULL constraint | S | S | S | U | Check the name and nullability. An attempted NULL fails. |
| KEY-02 | P0 | Add a named CHECK requiring positive `qty` | S | S | S | U | Valid rows remain. A negative quantity fails with the named check. |
| KEY-03 | P0 | Add a UNIQUE constraint on a business key | S | S | S | U | Duplicate keys fail. Distinct keys work. |
| KEY-04 | P0 | Define a primary key on a table without one | S | S | S | U | The key identifies the intended columns. Updates and deletes find the correct row. |
| KEY-05 | P1 | Add a CHECK as `NOT VALID` → repair existing violations → validate | — | — | S | U | New violations fail immediately. Validation succeeds only after the old offending row is fixed. |
| KEY-06 | P1 | Rename a constraint → drop it | — | S | S | U | The new name works. The previously forbidden write succeeds after removal. |
| IDX-01 | P0 | Create a non-unique index on `qty` | S | S | S | U | Match columns and ordering. Both old and new rows can be queried. |
| IDX-02 | P1 | Create a partial expression index | S | S | S | U | Match expression and predicate, including rows inside and outside the predicate. |
| IDX-03 | P1 | Rename an index → drop it | — | S | S | U | Only the new name exists after rename. Neither name remains after drop. |
| IDX-04 | P0 | Use an eligible unique index as replica identity | S | S | S | U | Check the selected key. Update that key and delete by the new value. |
| OBJ-01 | P0 | Rename `orders` to `vip_orders` | — | S | S | U | The old name disappears. The next change and insert follow the new name. |
| OBJ-02 | P0 | Drop a single registered table | — | S | S | U | The table and registration disappear on each recipient. A same-name replacement starts unregistered. |
| OBJ-03 | P1 | Add a comment containing quotes and non-ASCII text | S | S | S | U | Read back the exact text on the intended object. |
| LOCAL-01 | P1 | Set a table storage option such as `fillfactor` | — | L | L | U | B retains its chosen storage settings. A subsequent column addition still arrives. |
| LIMIT-01 | P0 | Add an identity column in one `ADD COLUMN` | — | R | R | — | No partial column remains. Contrast creating the table with identity in ID-02. |
| LIMIT-02 | P0 | Change type with an explicit `USING` expression | — | R | R | — | Preserve the old values and type even if this particular expression would be lossless. |

### Additional migration scenarios

These rows specify additional combinations. They do not multiply the entire grid by every option.

| ID | Priority | User action | Run | Expected result |
| --- | --- | --- | --- | --- |
| MIX-01 | P0 | In a single ALTER, widen `qty` and add a stored bigint generated from `qty * 2`. | add-first, type-first | **Sync**. Read 8 for the old row. Insert quantity 3000000000 and read 6000000000. Verify a later payment. |
| MIX-02 | P0 | Change both integer columns of `CHECK (paid = due)` to text in one ALTER. | base | **Sync**. Old values and check survive. Different new values still fail. |
| MIX-03 | P0 | Drop a column with a dependent constraint → reuse its constraint name in the same ALTER. | check, unique | **Sync**. The old dependency is gone. Only the replacement rule is enforced. |
| MIX-04 | P0 | Attach an existing unique index using `USING INDEX`. | primary-key, unique | **Sync**. Preserve the intended key and resulting index name, with no duplicate index. |
| MIX-05 | P1 | Change NOT NULL enforcement. | set-not-null, drop-not-null, drop-named-not-null, validate-named-not-null | **Sync**. Check nullability and NULL writes. For validation, begin with a named `NOT VALID` constraint and verify existing rows and the validation state. New NULLs already fail. |
| MIX-06 | P1 | Add → replace → remove a comment on a named object. | table, column, index, constraint | **Sync**. Check each value and final absence. Neighboring objects retain their comments. |
| MIX-07 | P0 | Apply a supported column addition alongside another change in one ALTER. | local-option, rejected-using | **Sync** the column and keep the option **local**. For `rejected-using`, **reject** the whole statement, including the column. |
| MIX-08 | P0 | Backfill on populated tables under different session settings. | date-style, float-precision, time-zone, money | **Sync** for fixed dates, exact float values, instants with an explicit offset and monetary defaults entered with a decimal comma. Compare stored values on old rows independently of formatting. |
| MIX-09 | P0 | Request a setting-dependent or time-dependent rewrite of existing rows. | date-to-timestamptz, domain-default-now | **Reject**. Preserve old values. Use a deterministic migration or a future-only default. |
| MIX-10 | P1 | Change the original serial definition before registering an empty table. | rename-sequence, replace-default, drop-default | **Sync**. Match ownership and actual default. Never restore a default the user removed. |
| MIX-11 | P1 | Round-trip a typed column, default and explicit value in existing and new rows. | decimal, boolean, uuid, jsonb, bytea, array, enum, interval | **Sync**. Check type and modifiers, NULL versus non-NULL, and typed equality. Pre-create shared types. |
| MIX-12 | P1 | Add a generated column to a publication that would also send stored generated values, or enable that publication option later. | registration, change-column, change-publication | **Reject** the incompatible operation. Retry with generated values computed locally. |
| MIX-13 | P1 | Run routine local administration on A. | owner, grants, statistics, compression, vacuum, reindex, cluster | **Local**. Verify the intended local effect and unchanged business definitions and rows on B. |
| MIX-14 | P1 | Attempt a restricted change on a tracked table. | set-schema, set-unlogged, add-serial, foreign-key, exclusion, deferrable, concurrent-index-create, concurrent-index-drop, cascade-drop | **Reject**. The table and dependent objects remain usable. Run concurrent-index requests outside a transaction. |
| MIX-15 | P1 | In a single ALTER, drop and recreate a column under the same name, add a column then set its default, or add one with a default then set NOT NULL. | replace, default, not-null | **Reject** the entire statement with guidance naming the column. Repeat as separate statements in one transaction. Verify backfill, future-only defaults and nullability. |
| MIX-16 | P0 | Widen an integer column while adding or dropping identity and NOT NULL. Drop identity and its named NOT NULL together. Drop a column, conditionally drop its CHECK and reuse the name. | add, drop, named-drop, implicit-drop | **Sync** the sequence type and limit on addition. Remove the sequence on drop. Preserve old values, accept NULL after the drop and check that the new constraint targets the surviving column. |
| MIX-17 | P0 | Drop NOT NULL by column or constraint and add a primary key in the same ALTER. Also specify a replacement NOT NULL before or after the key. | column, constraint, key-first, named-first | **Sync** exactly one NOT NULL with the expected name. Update and delete using the key, then drop the key and verify the NOT NULL survives. |
| MIX-18 | P0 | Validate a pending CHECK and change another column from bigint to integer in one ALTER. Repeat with a violating row. | valid, retry | **Reject** the conflict without changing the type, row or validation state. **Sync** the clean migration and the retry after repair. Check old and new rows. |
| MIX-19 | P1 | Combine column creation with identity or generated expression changes. Try identity with SET UNLOGGED, three parents, two access methods or two changes to constraint inheritance. Replace a key column and its primary key in one step. | identity, mode, options, persistence, expression, inherit, method, constraint, rekey | **Reject** the entire statement. Verify no event, original rows and definitions on both nodes, and later replication. |
| MIX-20 | P0 | Combine attachment, identity, nullability, constraint replacement, generated columns or column removal with other actions on a populated table. | attach, identity, nulls, replace, generated, rewrite | **Sync**. Check index ownership, updated keys, old and new values, rewrites and the final definitions. |
| MIX-21 | P1 | Add columns while changing existing defaults, rewrite the table, then clear ten defaults, restore five and drop nonadjacent columns in batches. | backfill, defaults, drop | **Sync**. Check old rows, new defaults, NULLs, column order and the next update. |
| SEQ-01 | P0 | Rename, change options, drop or change ownership of a serial or identity sequence after registration. Try to attach an unrelated sequence. | serial, identity, alias, options, unlogged, persistence, table, detach, attach, create, drop, subscriber, restart | **Reject** unlogged owned sequences and independent structural changes. Allow local RESTART, pre-registration setup and unrelated sequence changes. Verify later generated values. |
| SEQ-02 | P0 | Add an identity with a named sequence on an existing column. | unlogged, logged | **Reject** UNLOGGED with no partial changes or events. **Sync** LOGGED and check both sequence persistence flags and generated values. |
| VALUE-01 | P0 | Compute stored columns and backfills using tableoid or object references. | register, add, replace, generated, backfill, numeric, nested, least, arrays, sort, compare, nullif-oid, mixed, distinct-oid, domain, stored, convert, portable, null-safe | **Reject** numeric results, mixed numeric lists and ordering of references or their arrays without registration, partial DDL or events. **Sync** ordinary references and null-safe equality. |
| VALUE-02 | P0 | Create referenced tables in opposite order. Use their references in a partial unique index, index expression or enforced CHECK before or after registration. | index, constraint, rank, predicate, expression, greatest, arrays, nested, mixed, numbers, check, portable, membership | **Reject** node-local ordering and numeric OIDs without emitting events. **Sync** same-type equality, IN, ANY and NULLIF null tests. Refresh and check both generated values and the index. |
| KEY-07 | P1 | Add a column with an inline deferrable UNIQUE or PRIMARY KEY, specify only INITIALLY DEFERRED, or explicitly request an immediate UNIQUE key. | unique, primary, deferred, immediate | **Reject** the deferred forms, retaining the old key and data. **Sync** the immediate form. Refresh registration and write again. |
| KEY-08 | P0 | Replace both stored expressions used by a CHECK in one ALTER. Only updating the first would violate the check. | paired | **Reject** an invalid final pair. **Sync** a valid pair and verify both historical and new values. |
| RETRY-01 | P0 | Shorten `varchar`, narrow `numeric`, set `NOT NULL`, or add `UNIQUE` or `CHECK` with a violating row. | varchar, numeric, not-null, unique, check | **Reject** the migration. Check the diagnostic, original rows and definitions on both nodes. Correct only the offending row and retry the same migration. **Sync** the repaired and untouched rows and a new write. The old violation now fails on insert. |
| RETRY-02 | P0 | Replace a single-column primary key with `(region, id)`. Reuse an ID across regions, change one region and delete by the new key. | composite | **Sync** the ordered key and each row change. The other region keeps its row. |
| RETRY-03 | P1 | Add `UNIQUE NULLS NOT DISTINCT` to a column containing one NULL. | nulls-not-distinct | **Sync** the constraint. Both nodes reject a second NULL. After replacing the first NULL with a value, insert a new NULL and verify both rows. |
| RETRY-04 | P1 | Drop a column `IF EXISTS` and add a column `IF NOT EXISTS` with a default. Change one backfilled value and rerun the same migration. | repeat | **Sync** the first change. Repeating it preserves the updated value and the untouched backfill. A new row still receives the default. |

### PostgreSQL 19 table and index forms

These cases use the same PostgreSQL revision as CI. Review the [CREATE TABLE][create], [CREATE TABLE AS][ctas], [ALTER TABLE][alter], [DROP TABLE][drop], [CREATE INDEX][index], [ALTER INDEX][alter-index] and [DROP INDEX][drop-index] synopses when adding syntax. Check what reaches B, what stays local and what must fail before a change takes effect. A successful example of one clause does not cover every combination of clauses.

| ID | Priority | User action | Run | Expected result |
| --- | --- | --- | --- | --- |
| FORM-01 | P0 | Enroll a populated CREATE TABLE AS after native initial copy. Also create an empty result with renamed columns, then repeat both CREATE forms with IF NOT EXISTS. | data, empty, retry | **Sync** the old and new rows exactly once, including the new default on the copied table and numeric precision on the empty table. Repeated creation is a **local** no-op. |
| FORM-02 | P1 | Register a table created with LIKE, INCLUDING ALL or INCLUDING ALL EXCLUDING DEFAULTS. | plain, included, excluded | **Sync** the resulting definition without the template on B. Check identity, defaults, generated values, indexes and comments. |
| FORM-03 | P1 | Specify heap, a source-only tablespace, compression, column storage and fillfactor for a table and its unique index. | storage | Keep physical settings **local**. **Sync** the row and enforce uniqueness on both nodes. |
| FORM-04 | P0 | Register composite keys, inline UNIQUE NULLS DISTINCT and composite UNIQUE NULLS NOT DISTINCT keys, named NOT NULL and CHECK constraints with inheritance or enforcement options, and primary and unique keys with WITHOUT OVERLAPS. Include a non-key column in each ordinary key on a table declared WITHOUT OIDS. | keys, checks, period | **Sync** the definitions. Update and delete by composite key. Check duplicate NULLs, invalid quantities, unenforced checks and conflicting periods. |
| NOTE-01 | P1 | Add different comments to a primary key, a unique constraint and their backing indexes before registration. Rename a key and change or remove comments. | keys, rename | **Sync** both kinds of comments independently without creating duplicate indexes. |
| NOTE-02 | P0 | Set and clear comments on the system column `ctid` and a user column named `"CTID"` on the same registered table. | system, quoted | Keep system column comments **local** without channel events. **Sync** each change to the quoted column exactly once. |
| NOTE-03 | P1 | Comment on a domain constraint used by a registered table. | domain | **Local**. Check the comment on A only, no event and a subsequent insert on B. |
| NOTE-04 | P1 | Bootstrap quoted objects with multiline comments. Roll back a rename and deletion, rename a key and remove only its index comment. | report, rename | **Sync**. Compare all four comments with the schema report and check surviving metadata, event count and data. |
| FORM-05 | P1 | Try registering range and default leaves, list and hash parents and leaves, inline and temporal foreign keys, a non-heap table, unlogged CTAS and temporary tables with each ON COMMIT option. | range-leaf, default-leaf, list-parent, list-leaf, hash-parent, hash-leaf, inline-fk, period-fk, nonheap, unlogged-ctas, preserve, delete, drop | **Reject** without registration or a new table on B. Verify continued replication. |
| FORM-06 | P0 | Drop registered and ordinary tables together in either order. Try DROP RESTRICT with a dependent view on A, then only on B. Repeat with IF EXISTS after removal. | first, last, publisher, subscriber, missing | **Reject** mixed drops and the publisher dependency without partial removal. **Blocked** at the subscriber dependency. Remove the view and resume. Verify registration cleanup, queued payment and a harmless retry. |
| FORM-07 | P1 | Use LIKE INCLUDING DEFAULTS or INCLUDING ALL on a template with a serial key. Register the copy while B lacks the template's sequence. | defaults, all | **Blocked**. No partial table or later payment appears. Create the named sequence on B and resume. The copy references that sequence without owning it. Check interleaved keys, a new column and subsequent writes. |
| FORM-08 | P1 | For each LIKE option, include just that option, then exclude it from INCLUDING ALL. Register the result and insert a row. | comments, compression, constraints, defaults, generated, identity, indexes, statistics, storage, all | **Sync** the selected logical properties and row values without the template on B. Compression, extended statistics and storage remain **local**. |
| FORM-09 | P1 | Try enrolling a composite foreign key for every pairing of ON DELETE and ON UPDATE actions. Include column lists for SET NULL and SET DEFAULT. | simple, full, partial | **Reject**. PostgreSQL rejects MATCH PARTIAL and ON UPDATE column lists. pg_ddlsync refuses the remaining foreign keys. Roll back the table and an earlier column addition with no event or registration. Verify the next migration and write. |
| FORM-10 | P1 | Register a LIKE copy with a stored generated column preceding its input column. Include defaults, generation expressions and indexes. | forward | **Sync** without the template on B. Verify column order, default input and recomputation after an update. |
| FORM-11 | P1 | Add a primary key with WITHOUT OVERLAPS to existing multirange values. | overlap, empty, valid | **Reject** overlapping and empty values without emitting events. **Sync** the key for adjacent stays and accept a new disjoint stay. |
| FORM-13 | P1 | Declare three array dimensions. Drop and set a default in one action group, then clear five defaults. | rank, defaults-pub, defaults-sub, catalog-pub, catalog-sub | **Reject** the declaration. **Sync** multidimensional values in a declared one-dimensional column. Verify all three generations of rows and the absence of overrides. |
| AMEND-01 | P1 | Tune column options, storage or statistics, table storage, clustering, row security, triggers and rewrite rules. Repeat SET LOGGED, SET WITHOUT OIDS and conditional removal of absent generation and identity properties. | options, storage, storage-pair, statistics, compression, fillfactor, cluster, compatibility, rls, all, trigger, rule, retry | **Local**. Check each mode on A before changing or resetting it. B keeps its own settings, including the absence of A's trigger and rule. No-op requests preserve the original column. |
| AMEND-02 | P1 | Request an access method, inheritance change, constraint deferrability or enforcement change, named NOT NULL inheritance change, NOT VALID foreign key or cascading constraint removal. | heap, default, inherit, detach, deferrable, enforced, named, foreign, cascade | **Reject**. Check the diagnostic, unchanged table, keys, constraints, indexes and existing row. A later migration and write succeed. |
| AMEND-03 | P1 | Replace a virtual expression, add a NOT ENFORCED check or add a temporal unique key with WITHOUT OVERLAPS. | virtual, pending, period | **Sync**. Read the new expression on old and new rows. A disabled check admits violating rows. Both nodes permit adjacent bookings and reject overlaps. |
| INDEX-01 | P1 | Build an unnamed index on ONLY the ordinary table, a covering partial index with explicit collation, operator class and mixed NULL ordering, GIN, GiST, the legacy rtree alias, SP-GiST, BRIN with operator class parameters, an expression index or a unique index with NULLS NOT DISTINCT. | unnamed, cover, inverted, spatial, rtree, spgist, summary, expr, singleton | **Sync**. Compare each name and full definition, including storage options. Both nodes reject a second NULL for the unique index. |
| INDEX-02 | P1 | Set and reset index storage options, expression statistics and an extension dependency. | options, statistics, dependency | **Local**. Check A after both changes and confirm B keeps its initial settings. |
| INDEX-03 | P1 | Specify a tablespace at index creation, drop two indexes together, mix registered and unregistered tables in one DROP INDEX or drop a primary key index with RESTRICT. Try unsupported per-column options and a custom access method without a default operator class. | tablespace, multiple, mixed, constraint, options, opclass | **Reject**. Both nodes retain the original definitions and row. The unrelated index also survives. |
| INDEX-04 | P1 | Drop a present index with IF EXISTS and RESTRICT, retry its rename and removal, or build and drop a concurrent subscriber-only index with explicit local DDL enabled. | retry, concurrent | **Sync** the first drop. Skipped statements leave other indexes intact. The subscriber index stays **local** and a subsequent migration arrives. |
| INDEX-05 | P0 | Select a unique index as replica identity on a table without a primary key. Rename its column and index, then widen the key from integer to bigint. | replica-key | **Sync**. Check the selected index and type. Change a key to 3333333333 and delete by the new value. The other row survives. |
| INDEX-06 | P1 | Build a partial index on ready jobs. Update one job into the predicate and another out of it. | predicate | **Sync**. Verify a query uses the partial index and returns exactly the expected job before and after the update. Other teams keep their rows. |
| INDEX-07 | P0 | Use a UNIQUE constraint index as replica identity before or after registration, then widen and update the key together. Also try switching with an unvalidated NOT NULL. | bootstrap, live, pending | **Sync** the identity, index and constraint comments. Delete by the new key. **Reject** the switch until validation and refuse dropping NOT NULL until switching to FULL. |
| INDEX-08 | P0 | Index a stored generated column directly, in an expression and in a partial index predicate before or after registration. Replace its expression twice. | bootstrap, live | **Reject** a formula that violates CHECK. **Sync** the corrected formula. Verify historical values and actual index scans after rejection, rewrite and subsequent writes. |
| INDEX-09 | P1 | Attach a two-column unique index with an included column, rename the index, then drop the constraint by its new name. | cover | **Sync** the rename without replacing the index. A different included value still conflicts until the constraint and index are removed. |
| BOUND-01 | P0 | Register a table declared with OF, with or without a primary key. Try an existing typed target. Try OF and NOT OF on a registered table, then add a composite column. | key, plain, target, alter, column | **Reject** typed sources and binding changes. **Blocked** on a typed target until detached. **Sync** ordinary composite columns. |
| BOUND-02 | P0 | Attach a registered table to a partition root, or make it a parent via CREATE TABLE, a nested CREATE SCHEMA, a foreign table or ALTER TABLE. Attach and detach unrelated tables and their indexes. | attach, create, nested, foreign, foreign-alter, inherit, local, finalize, concurrent, interrupt, resume | **Reject** links to a registered table. No child, partition or channel event survives. **Local** unrelated operations still work, including concurrent detach. FINALIZE completes an interrupted detach and fails when no detach is pending. |
| BOUND-03 | P1 | Move a table and its index to a publisher-only tablespace, then move all objects back with NOWAIT. | single, all | **Local**. Verify both placements, no channel event and the next rename and write. |
| BOUND-04 | P0 | Drop a shared dependency with CASCADE. Repeat on the subscriber and recover from a failed drop in the same session. | domain, enum, generated, default, check, index, collation, owner, subscriber, rollback | **Reject** indirect changes. Preserve all dependents, allow unrelated drops and replicate the next migration and writes. |
| BOUND-05 | P1 | Remove two children in succession and register the former parent. Try to add a child again. | remaining, detached, relink | **Reject** registration while any child remains. **Sync** DDL and writes immediately after the last link is gone. Reject a new link. |
| IDX-05 | P0 | Reference the table's own index in a column expression, array literal, domain default or CHECK before and after registration. | default, generated, populated, check, early, rewrite, alter, array, domain | **Reject** unresolved names during bootstrap or index attachment. **Sync** populated registration, refresh and explicit overrides. Check dependent defaults and CHECK constraints after index creation and verify backfilled rows. |
| BOUND-06 | P0 | Drop another table's serial column or unique constraint with CASCADE when a registered default references its sequence or index. | column, key, target, local | **Reject** indirect changes on both nodes. Preserve defaults and subsequent writes. **Local** when all affected objects are unmanaged. |

[create]: https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/doc/src/sgml/ref/create_table.sgml
[ctas]: https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/doc/src/sgml/ref/create_table_as.sgml
[alter]: https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/doc/src/sgml/ref/alter_table.sgml
[drop]: https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/doc/src/sgml/ref/drop_table.sgml
[index]: https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/doc/src/sgml/ref/create_index.sgml
[alter-index]: https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/doc/src/sgml/ref/alter_index.sgml
[drop-index]: https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/doc/src/sgml/ref/drop_index.sgml

### Required observations for compound DDL and object references

For REF cases, create the same objects in opposite order on the two nodes. Use three starting points. In `empty` bootstrap a missing table, in `ready` register two pre-existing tables with matching rows and in `live` change a registered table with a historical row. Verify native results first. Each entry in **Checks** is required separately for every Run key, with `pub` and `sub` denoting the two nodes.

| ID | Priority | User action | Run | Checks | Expected result |
| --- | --- | --- | --- | --- | --- |
| FORM-12 | P0 | Combine ALTER TYPE USING with a constraint drop, a second USING or a column drop. | drop-check, pair, drop-col | error, unchanged, events | **Reject** at the publisher without changes to the earlier row, constraint, columns or channel. |
| INDEX-10 | P0 | Roll back and retry replacing a UNIQUE replica identity with another index under the same constraint name. | swap | rollback-pub, rollback-sub, new-pub, new-sub, reuse, writes-pub, writes-sub, delete-pub, delete-sub | **Sync** the committed switch. Check index reuse, writes before and after the switch and deletion when the old key has duplicates. |
| REF-01 | P0 | Compare same-type references in a stored generated column. | empty-equal, empty-in, empty-any, empty-nullif, ready-equal, ready-in, ready-any, ready-nullif, live-equal, live-in, live-any, live-nullif | applied, refreshed, rows-pub, registered-pub, flags-pub, rows-sub, registered-sub, flags-sub | **Sync** and refresh. Compare stored true and false values, including backfill. |
| REF-02 | P0 | Order object references in a stored generated column. | empty-numeric, empty-least, empty-array-lt, empty-array-sort, ready-numeric, ready-least, ready-array-lt, ready-array-sort, live-numeric, live-least, live-array-lt, live-array-sort | error, unchanged | **Reject** with the local OID diagnostic. Roll back the marker, DDL and registration. |
| REF-03 | P0 | Compare same-type references in a CHECK. | empty-equal, empty-in, empty-any, empty-nullif, ready-equal, ready-in, ready-any, ready-nullif, live-equal, live-in, live-any, live-nullif | applied, refreshed, rows-pub, registered-pub, check-pub, rows-sub, registered-sub, check-sub | **Sync** and refresh. Exercise a violating row on both nodes. |
| REF-04 | P0 | Order object references in a CHECK. | empty-numeric, empty-least, empty-array-lt, empty-array-sort, ready-numeric, ready-least, ready-array-lt, ready-array-sort, live-numeric, live-least, live-array-lt, live-array-sort | error, unchanged | **Reject** with the local OID diagnostic. Roll back the marker, DDL and registration. |
| REF-05 | P0 | Compare same-type references in a unique expression index. | empty-equal, empty-in, empty-any, empty-nullif, ready-equal, ready-in, ready-any, ready-nullif, live-equal, live-in, live-any, live-nullif | applied, refreshed, rows-pub, registered-pub, unique-pub, nonmatch-pub, rows-sub, registered-sub, unique-sub, nonmatch-sub | **Sync** and refresh. Duplicate true and duplicate false keys must both conflict. |
| REF-06 | P0 | Order object references in a unique expression index. | empty-numeric, empty-least, empty-array-lt, empty-array-sort, ready-numeric, ready-least, ready-array-lt, ready-array-sort, live-numeric, live-least, live-array-lt, live-array-sort | error, unchanged | **Reject** with the local OID diagnostic. Roll back the marker, DDL and registration. |
| REF-07 | P0 | Compare same-type references in a partial unique index. | empty-equal, empty-in, empty-any, empty-nullif, ready-equal, ready-in, ready-any, ready-nullif, live-equal, live-in, live-any, live-nullif | applied, refreshed, rows-pub, registered-pub, unique-pub, nonmatch-pub, rows-sub, registered-sub, unique-sub, nonmatch-sub | **Sync** and refresh. Only matching rows participate in uniqueness. |
| REF-08 | P0 | Order object references in a partial unique index. | empty-numeric, empty-least, empty-array-lt, empty-array-sort, ready-numeric, ready-least, ready-array-lt, ready-array-sort, live-numeric, live-least, live-array-lt, live-array-sort | error, unchanged | **Reject** with the local OID diagnostic. Roll back the marker, DDL and registration. |

### Data types and conversions

Use a separate table for each case. Provide matching definitions for the enum, composite type and domain on both nodes. For each successful migration, compare the type, length or precision, collation, default expression and values on both nodes. Check the existing row before writing new rows. Include a new omitted value, a different explicit value and SQL NULL. Distinguish JSON null from SQL NULL, empty binary data from NULL, and empty arrays from arrays with a NULL element.

TYPE-01 and TYPE-02 each cover 78 declarations. These include the 40 [PostgreSQL 19 general-purpose types](https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/doc/src/sgml/datatype.sgml#L31), eight catalog and identifier types, 12 built-in ranges and multiranges, jsonpath, a composite, a domain, an enum and 14 arrays. Compare declared array dimensions as well as stored values. TYPE-04 covers the three serial declarations. XML requires a PostgreSQL build with libxml.

For cases with `dml-pub` and `dml-sub`, update the first row and delete the newest row after migration. Check all remaining keys and values on both nodes against the expected typed values.

The key `internal-char` uses PostgreSQL's single-byte `"char"`, while `char` uses `char(5)`. The `regclass` case uses text replication and references to `pg_catalog.pg_class` and `pg_catalog.pg_type`. The keys `lsn`, `snapshot` and `txid-snapshot` refer to `pg_lsn`, `pg_snapshot` and `txid_snapshot`. The keys `range` and `multirange` use integer bounds.

| ID | Priority | User action | Run | Checks | Expected result |
| --- | --- | --- | --- | --- | --- |
| DEFAULT-01 | P0 | Convert domain columns while setting one default to NULL and dropping another. Add inherited and explicitly NULL columns, change the shared domain default and widen one column. | layout, rewrite, omitted, replace, inherit, history | — | **Sync** both sets of column defaults. Check rounding, historical backfill and omitted values. A DROP and SET on the same column retain the explicit value even when SET is written first. |
| DEFAULT-02 | P0 | Clear an integer default with SET DEFAULT NULL and add identity while widening the column. Roll back and retry. Repeat with a typed NULL on a column with no prior default, then use the new sequence in another default. | rollback, widen, retry, dependent, generated, mode, increment, drop, restore, constants | — | **Undo** leaves no event. **Sync** the new identities, dependent default, modes and increments. After dropping identity in both input orders, verify sequence removal, restored defaults and new writes. |
| DEFAULT-03 | P0 | Attach a UNIQUE index whose old name is needed by an identity sequence added in the same ALTER. Write ADD IDENTITY first. | attach, reuse, write | — | **Sync** the attachment without replacing the subscriber index. Verify sequence ownership under the released name and the historical and generated keys. |
| TYPE-01 | P1 | Register an empty table with a typed column and a constant default. B has no table. | bigint, bit, varbit, boolean, box, bytea, char, varchar, cidr, circle, date, double, inet, integer, interval, json, jsonb, line, lseg, macaddr, macaddr8, money, numeric, path, lsn, snapshot, point, polygon, real, smallint, text, time, timetz, timestamp, timestamptz, tsquery, tsvector, txid-snapshot, uuid, xml, internal-char, name, oid, oid8, tid, xid, xid8, regclass, array, smallint-array, name-array, real-array, double-array, char-array, varchar-array, timestamp-array, inet-array, int8range-array, int8multirange-array, enum-array, domain-array, composite-array, composite, domain, enum, jsonpath, range, multirange, int8range, int8multirange, numrange, nummultirange, tsrange, tsmultirange, tstzrange, tstzmultirange, daterange, datemultirange | definition, history-pub, history-sub, write-pub, write-sub, dml-pub, dml-sub | **Sync**. The first row uses the declared default. Check later values independently. |
| TYPE-02 | P0 | Add a typed column with a constant default to a populated table. After more inserts, replace the default. | bigint, bit, varbit, boolean, box, bytea, char, varchar, cidr, circle, date, double, inet, integer, interval, json, jsonb, line, lseg, macaddr, macaddr8, money, numeric, path, lsn, snapshot, point, polygon, real, smallint, text, time, timetz, timestamp, timestamptz, tsquery, tsvector, txid-snapshot, uuid, xml, internal-char, name, oid, oid8, tid, xid, xid8, regclass, array, smallint-array, name-array, real-array, double-array, char-array, varchar-array, timestamp-array, inet-array, int8range-array, int8multirange-array, enum-array, domain-array, composite-array, composite, domain, enum, jsonpath, range, multirange, int8range, int8multirange, numrange, nummultirange, tsrange, tsmultirange, tstzrange, tstzmultirange, daterange, datemultirange | definition, history-pub, history-sub, write-pub, write-sub, dml-pub, dml-sub, replacement, changed-pub, changed-sub | **Sync**. The historical row gets the original default. Replacing the default changes only subsequent omitted values. |
| TYPE-03 | P0 | Register an empty table against an existing target with a narrower declaration of the same type. | length, precision | blocked, resume, rows | **Blocked**. Registration and a later payment wait. Widen varchar(8) to varchar(32) or numeric(5,2) to numeric(12,2) on B. Verify replay once and write a value beyond the previous limit. |
| TYPE-04 | P1 | Register a serial column, insert a row, then try adding another serial column on that table. | smallserial, serial, bigserial | error, history-pub, history-sub, write-pub, write-sub | **Sync** the original column, integer width, NOT NULL constraint and owned sequence. **Reject** the addition without leaving a column or sequence. Check two generated values and an explicit value. |
| TYPE-05 | P1 | Add a default to a new column on a populated table, then change it after explicit, omitted and NULL writes. | negative-scale, numeric-special, float-special, date-special, timestamp-special, dst-fold, dst-gap, bounds, nested, unbounded, empty, disjoint, large-bytea, large-xml | definition, history-pub, history-sub, write-pub, write-sub, dml-pub, dml-sub, replacement, changed-pub, changed-sub | **Sync**. Check negative-scale rounding, NaN and infinities, the repeated and skipped hours at DST transitions, array bounds and NULL elements, range endpoints and empty sets, and full 1 MiB binary and XML payloads. |
| TYPE-06 | P1 | Register a UUID primary key with a `uuidv7()` default. Try adding another UUID column with that default after inserting a row. Retry by adding a nullable column and setting the default separately. | uuidv7 | error, history, rows, delete | **Reject** the volatile backfill. **Sync** the staged change, generated version 7 values and the historical NULL. Update and delete by the replicated key. |
| LOCALE-01 | P1 | With text replication and `disable_on_error`, send a money value from `en_US.UTF-8` to `de_DE.UTF-8`. | money | — | **Blocked**. Check the money input error and queued payment. Match `lc_monetary` on B, re-enable the subscription and check the original amount, a new negative amount and a backfilled fee in numeric units. |
| LOCALE-02 | P1 | Use the same collation name for case-insensitive ICU on A and libc C on B. Enroll a unique text column and a table using the collation only in a generation expression. | collation, expression | — | **Check** different sort and duplicate outcomes. Pause writes and match B’s rules. Simulate a stale recorded version, rebuild affected indexes before refreshing the version, then compare old and new rows, ordering and uniqueness. |
| LOCALE-03 | P0 | Compare a text range and a multirange array using a same-named collation with different providers. | range | — | **Check** that the report identifies the range collation and provider difference, that a stored membership test differs and that matching collations compare equal. |
| LOCALE-04 | P1 | Use IntervalStyle `sql_standard` on A and `iso_8601` on B. Add DAY TO SECOND(2), YEAR TO MONTH and unrestricted intervals to a populated table. Roll back, retry and change the defaults. | interval | — | **Sync**. Check the source setting after rollback and commit. Compare declarations, defaults and binary values for mixed signs, rounding across midnight and both infinities. |
| LOCALE-05 | P1 | Set `xmloption` to `content` on A and `document` on B with text replication and `disable_on_error`. Send `<a/><b/>` first as a native insert on an unregistered table, then as an ADD COLUMN default on a registered table with an existing row. | xml | — | **Blocked** in each case. Check the XML document error, absent row or column and queued payment. Set B to `content`, re-enable and verify the original fragment and payment before the next case. |
| DOMAIN-01 | P0 | In UTF-8 databases with C locale, define a text domain with `pg_unicode_fast`. Override it with `COLLATE "default"` during registration, column addition or type conversion. For `inherit`, leave the domain collation unchanged. Add a stored column computing `lower(name)`. | register, add, convert, inherit | — | **Sync**. Verify the effective collation and the computed value for an old and a new name starting with É. Only the inherited rule lowercases É to é. |
| DOMAIN-02 | P0 | Register against an existing target that inherits a domain's collation while the source column overrides it. | existing | blocked, resume, rows | **Blocked**. Match the column collation on B, then check registration, a queued payment and a subsequent write. |
| DOMAIN-03 | P0 | On populated tables, add columns whose domains have different defaults on A and B. Include an absent default, DEFAULT NULL and an explicit value. Align the domains and change the default. | values, compare, check-function, inherit | — | **Sync** the publisher's historical values. The report shows the local defaults and functions called by domain checks. Future inserts still inherit the new domain default. |
| DEP-01 | P0 | Compare same-named dependencies and an existing table before registration. Repair types, functions and operator implementations. Leave a different default and an extra CHECK through registration and refresh, then update a previously valid row. | enum, composite, function, operator, default, check, blocked, retry | — | **Check** definitions before use. **Blocked** on the target CHECK. Repair, retry the entire transaction and check old and new generated values. |
| DEP-02 | P0 | Compare nested types, register against opposite enum orders, then repair and retry. | enum-array, existing, bootstrap, domain, composite, function | — | Detect divergent dependencies before enrollment. Reversed enum labels stop registration on both existing and automatically created targets before any row commits. |
| DEP-03 | P0 | Reverse enums reached through expressions and ranges. Retry enrollment, refresh and ALTER after repair. | expression, default, range, multirange, refresh, alter, rewrite, domain-default, function-result, operator-result | — | Compare schema reports. Reject a different label order despite identical SQL, roll back the entire transaction and verify stored values after correction. |
| DEP-04 | P0 | Reverse the enum returned by an operator in a CHECK at registration or during ALTER, or in an expression index or a partial unique index. Also try extra subscriber rules on a pre-existing table. | bootstrap, check, index, key, local, origin | — | **Blocked** on enum drift before the next insert. Compare reports and verify rollback of the preceding payment and schema change. Repair and retry once. **Sync** when only local checks and indexes use an additional type. **Blocked** if a local check masks a missing column dependency. |
| DEP-05 | P0 | Reverse an enum referenced only by a domain CHECK, directly or through a function result. Reach the domain through columns, nested arrays and composite fields, or an expression index. | report, bootstrap, write, refresh, origin, nested, once, values, index, local | — | **Blocked** on incompatible registration, refresh or incremental DDL. Report the labels, roll back the earlier payment and check each enum once. **Sync** after repair. A subscriber-only table rule may add dependencies but cannot replace a required domain dependency. |
| DEP-06 | P0 | Reverse OID order between nodes and use a regclass domain CHECK through a column, array, index or table CHECK. Preflight a subscriber-only domain change. | register, alter, index, check, refresh, equal, report, target, retry | — | **Reject** node-local ordering with no partial DDL or events. **Sync** reference equality. **Blocked** when a pre-existing target has the unsafe domain rule. After repair, deliver the transaction once and retain the additional portable table CHECK. |
| DEP-07 | P0 | Add a column or change its type to a domain with a subscriber-only CHECK that orders regclass OIDs. Also reach the domain through an array of composites with an array field. | add, convert, nested | error, unchanged, events, retry, types, rows | **Blocked** during ALTER before any later write. Roll back the columns and earlier payment without an extra enum event. Repair the domain, retry once, and compare both column types and rows. |
| ARRAY-01 | P1 | Declare `integer[][]` at registration, in ADD COLUMN or during ALTER TYPE. Also try registering inferred arrays from LIKE and CREATE TABLE AS. For `value`, use `integer[]` with a two-dimensional value. | register, add, convert, like, ctas, value | — | **Reject** zero or multiple declared dimensions without partial registration or migration. Retry after declaring `integer[]`. **Sync** the value. Check the reported declaration separately from the stored dimensions and all elements. |
| ARRAY-02 | P1 | Register an `integer[]` column against an existing `integer[][]` target. | existing | blocked, resume, rows | **Blocked** until B declares one dimension. Check the registration, queued payment and a two-dimensional value after repair. |
| CAST-01 | P0 | Change the type of a column with a default, a historical value and a NULL. Observe the new definition inside a transaction and roll back. Repeat and commit. | varchar, char, smallint, numeric, timestamp, timestamptz, time, real, json, cidr, array, bit, to-text, from-text, shorten, unpad, integer, bigint, scale, round, double, date, to-date, jsonb, varbit, inet, macaddr, domain, collate, array-scale | definition, history-pub, history-sub, write-pub, write-sub, dml-pub, dml-sub, original-pub, original-sub, undo-pub, undo-sub, trial, restored-pub, restored-sub, commit | **Undo** preserves the original definition and value. **Sync** converts both the historical value and the default. Exercise the target type with a new input. |
| CAST-02 | P0 | Try to convert a populated column with a default and a NULL. | length, cidr-length, inet-length, xml-length, overflow, precision, to-zone, from-zone, range, uuid, integer | definition, history-pub, history-sub, write-pub, write-sub, dml-pub, dml-sub, original-pub, original-sub, undo-pub, undo-sub, error | **Reject** truncation (including network addresses and XML longer than char(8)), integer or numeric overflow, both directions between timestamp and timestamptz, and missing assignment casts from int4range to int4multirange or text to uuid or integer. Check SQLSTATE, unchanged rows and declaration, then write using the original default. |
| CAST-03 | P1 | For every permitted direction below, change a populated column with a default and a NULL. Roll back once and retry. | bigint-double, bigint-integer, bigint-numeric, bigint-real, bigint-smallint, bit-varbit, boolean-char, boolean-text, boolean-varchar, box-polygon, char-text, char-varchar, cidr-char, cidr-inet, cidr-text, cidr-varchar, date-timestamp, double-bigint, double-integer, double-numeric, double-real, double-smallint, inet-char, inet-cidr, inet-text, inet-varchar, integer-bigint, integer-double, integer-numeric, integer-real, integer-smallint, interval-time, json-jsonb, jsonb-json, macaddr-macaddr8, macaddr8-macaddr, numeric-bigint, numeric-double, numeric-integer, numeric-real, numeric-smallint, path-polygon, point-box, polygon-path, real-bigint, real-double, real-integer, real-numeric, real-smallint, smallint-bigint, smallint-double, smallint-integer, smallint-numeric, smallint-real, text-char, text-varchar, time-interval, timestamp-date, timestamp-time, timetz-time, varbit-bit, varchar-char, varchar-text, xml-char, xml-text, xml-varchar | definition, history-pub, history-sub, write-pub, write-sub, dml-pub, dml-sub, original-pub, original-sub, undo-pub, undo-sub, trial, restored-pub, restored-sub, commit | **Undo** preserves the source. **Sync** the converted historical value and default, NULL, and a fresh target value. |
| CAST-04 | P0 | On the same inputs, try conversions that depend on time zone or currency settings. | bigint-money, date-timestamptz, integer-money, money-numeric, numeric-money, time-timetz, timestamp-timestamptz, timestamptz-date, timestamptz-time, timestamptz-timestamp, timestamptz-timetz | definition, history-pub, history-sub, write-pub, write-sub, dml-pub, dml-sub, original-pub, original-sub, undo-pub, undo-sub, error | **Reject** with SQLSTATE `0A000`. Verify the original definition, historical values, default and subsequent writes on both nodes. |

CAST-03 and CAST-04 use `source-target` keys. Together they cover all 77 directed [PostgreSQL 19 catalog casts](https://github.com/postgres/postgres/blob/6c0cd5f849a3c4203fb9773aa641c76403fdfb38/src/include/catalog/pg_cast.dat) between distinct members of the 40 general-purpose types with implicit or assignment context. Use values that fit both declarations, including char(32) for network addresses and XML. Expect 66 conversions and 11 refusals. CAST-01 and CAST-02 also cover changes in modifiers, arrays, domains and errors outside these catalog directions.

Use these contrasting inputs for CAST-01.

| Key | Conversion | Observable boundary |
| --- | --- | --- |
| varchar, char | varchar(10) → varchar(64), char(5) → char(12) | Write 64 or 12 characters respectively. |
| smallint, real | smallint → integer, real → double precision | Preserve 32767 or 4.125. Write 60000 or 9.123456789012345. |
| numeric | numeric(10,4) → numeric(12,2) | 12.3456 rounds to 12.35. Write 9999999999.99. |
| timestamp, timestamptz, time | Timestamp precision 6 → 3 with and without time zone, time precision 6 → 0 | Round through midnight, preserve the instant across offsets and round 09:59:59.999999 to 10:00. |
| json, cidr | json → jsonb, cidr → inet | Preserve object content or the original network. Write nested JSON or a host address with a subnet mask. |
| array, bit | integer[] → bigint[], bit(4) → bit varying(8) | Preserve NULL elements or the initial bit pattern. Write an element of 3000000000 or an eight-bit string. |
| to-text, from-text, shorten, unpad | varchar → text, text → varchar(8), varchar(20) → varchar(4), char(4) → varchar | Remove a length limit, fill a new limit exactly and remove blank padding. |
| integer, bigint, scale | integer → bigint, bigint → numeric(20,2), numeric(12,2) → numeric(14,4) | Write 3000000000, preserve a 12-digit value and use the new fractional digits. |
| round, double | numeric → integer, double precision → numeric(10,3) | Check −4.50 becomes −5 and 12.3456 becomes 12.346. |
| date, to-date | date → timestamp, timestamp → date | Preserve leap day, supply midnight or discard the time of day. |
| jsonb, varbit | jsonb → json, bit varying(6) → bit varying(15) | Compare serialized JSON text and store ten bits including leading zeros. |
| inet, macaddr | inet → cidr, macaddr → macaddr8 | Discard host bits and verify the expanded address. |
| domain, collate, array-scale | numeric → price domain, text → varchar with C collation, integer[] → numeric(10,2)[] | Preserve the amount, compare collations and retain NULL elements while converting numbers. |

## Transactions and concurrency

Run these scenarios with ordinary application sessions. In a transaction that touches multiple tables, check the whole transaction at each destination. Independent subscribers can catch up at different times.

| ID | Priority | User action | Run | Expected result |
| --- | --- | --- | --- | --- |
| MIG-01 | P0 | Generate 16 legal migrations per seed (19 and 97) from a native temporary table's current columns. Apply the same transactions to a registered table, including renames, reuse of old names and writes on both sides of DDL. | add, drop, rename, reuse, type, set-default, drop-default, history, insert, update, delete, commit, rollback, savepoint, progress | **Sync** or **Undo** after every step. After a separate payment, compare both nodes to native PostgreSQL for column order, types, nullability, defaults, old and new rows, updates, deleted keys and the entire row set. Rolled-back DDL and rows must leave no trace. |
| TX-01 | P0 | In one transaction, insert an order → add `discount DEFAULT 10` → insert another order with discount 50 → write a payment. | commit, rollback | **Sync** on commit with discounts 10 and 50, or **Undo** on rollback. Nothing is visible remotely before commit. |
| TX-02 | P0 | Write an order → savepoint → add a column and write a payment → roll back to the savepoint → update the order → commit. | base | **Sync** only the final order. The temporary column and payment never appear. |
| TX-03 | P0 | Add a column → rename it → update it → drop it → add the same name with a different type. | one-transaction, separate-commits | **Sync**. With separate commits, check each intermediate name and value on B, including the update before the drop. After the final commit, only the replacement definition and its own values survive. Insert using the final type. |
| TX-04 | P0 | Change a column and write through the new definition in one transaction. | insert, update, delete, bulk-copy, upsert, merge | **Sync**. Check exact keys, values and deleted keys, including unaffected rows. For both ON CONFLICT and MERGE, update an existing order and insert a new order in one statement. |
| TX-05 | P0 | Register two new tables within one transaction. Leave the second unpublished for `second-invalid`. | commit, rollback, second-invalid | Commit enrolls both. Rollback or an unhandled second error leaves neither enrolled. Verify each with a later compatible change. |
| TX-06 | P0 | Truncate orders on A, then insert again. Try a role before and after granting TRUNCATE. | commit, rollback, denied, delegated | **Sync** only the replacement row on commit. **Undo** restores the old rows on rollback. The role needs TRUNCATE to empty the table. Payments are unaffected. |
| TX-07 | P0 | On B, attempt a local change to a registered table. | alter, drop, truncate, truncate-with-local-table | **Reject** the entire statement, including local tables in the same truncate. A publisher write still arrives. |
| TX-08 | P1 | Intentionally correct a local comment on B with the documented override, then turn it off. | terminal, relay | **Local**. C retains its prior comment on a relay. The next unauthorized local edit fails. |
| TX-09 | P1 | Keep a prepared quantity update open in an application session. Execute it before and after a second session adds a column with a default or widens the quantity to bigint. | prepared-add, prepared-type | **Sync**. Observe the first change on B before migrating. Reuse the same statement. Verify the original quantity plus both increments and the new default or a quantity above the integer limit. |
| TX-10 | P1 | Write a large JSONB document, then add a column and update other fields in the same transaction. | unchanged-jsonb | **Sync**. Verify the complete original document on B before and after the migration. Check both updated fields on the same order. |
| TX-11 | P1 | Force logical decoding to spill to disk. Insert a batch, then add a column and another batch inside a savepoint. Roll back to the savepoint and reuse those keys with a different column. | spill | **Sync**. Confirm multiple spills on the subscription slot. Check every payload, the backfilled default and the final definition. No discarded column or row survives. |
| TX-12 | P0 | Drop, recreate and register a table under the same name after a write. Change a column type in the replacement. | rollback, commit | **Undo** the trial at a savepoint. **Sync** the committed replacement, subsequent rename and update. Only the new mapping and registration remain. |
| TX-13 | P0 | Roll back an identity drop to a savepoint, narrow the type, insert a row and add a domain column missing on relay B. | rollback, retry, cascade, protocol | **Stop** with B's original sequence and rows intact. Forward no partial changes. After repair, **sync** each write once, reset B's invalid counter and preserve C's valid counter. |
| CON-01 | P0 | Hold enrollment open on A while a second session alters the same table. | register-commit, register-abort, unregister-commit, unregister-abort | **Wait**. Use a comment on a table present on both nodes. Only `register-commit` and `unregister-abort` replicate it. |
| CON-02 | P0 | Hold a reader on B. On A, perform the operation on orders, then commit a separate payment. | ordinary-index, table-rewrite | Index and payment arrive with the reader open. A conflicting rewrite must **wait**. The later payment follows it after release. |
| CON-03 | P1 | Hold a migration open on orders on A. Migrate payments from another session. | commit-orders, abort-orders | The independent migration can finish before orders is released. Check both tables after the first session commits or aborts. |
| CON-04 | P0 | Two sessions try to remove the two remaining publication routes, one each. | read-committed, repeatable-read | Exactly one removal commits. Verify a surviving route with a new default and a row that uses it. |
| CON-05 | P0 | Lock two tables in opposite order, time out one migration and retry. | retry | The failed migration emits no events. Its retry changes each intended row once. |

## Subscriptions and routing

In **fan-out**, B and C receive orders, only B receives payments, and only C receives shipments. In a **cascade**, A sends to B and B sends to C through a differently named publication. A cascade with one exclusion omits payments from B → C. Check B and C separately. Use an additional shared marker when a payment is intentionally excluded.

| ID | Priority | User action | Run | Expected result |
| --- | --- | --- | --- | --- |
| REG-01 | P0 | Pause B, try a refresh, queue an ALTER, unregister and try to register again. Resume, then re-register in a migration that depends on a missing domain. | paused-refresh, paused-register, pause, unregister, rollback, retry, refresh, next | **Reject** refresh and registration on the inactive slot. Replay queued DDL before unregistering and keep native writes flowing. **Blocked** without partial re-registration or writes. Repair the domain and retry once. Refresh preserves the new timestamps and a later rename and insert succeed. |
| ROUTE-01 | P0 | Publish orders, register it, change its default and insert a row. | table, schema, all-tables, overlapping-publications | **Sync**. One registration, one effective change and one new row per recipient, even when two publications cover the same table. |
| ROUTE-02 | P0 | Run `TX-01.commit` on shared orders and add a column to payments. | fan-out, cascade-with-one-exclusion | **Sync** only on intended paths. Verify the payment and its new column on B. Neither should arrive on C. |
| ROUTE-03 | P0 | Add a subscriber after earlier migrations. Pause DDL, prepare it, call `refresh_table` twice on A. | empty-missing, populated-ready, new-last-hop | **Sync**. No duplicate rows or reset registration timestamps on existing nodes. The next index and order reach the newcomer. |
| ROUTE-04 | P0 | On A, remove the last publication path to one subscriber while another still receives the table. | drop-member, set-members, exclude, rename, drop-publication | **Reject**. Change the default from 9 to 42 and insert. Check the definition and the value 42 on both recipients. |
| ROUTE-05 | P0 | Add an alternative subscription route first, wait for readiness and remove the original. | publisher-removal, subscriber-removal | **Sync** continues once per recipient. Verify DDL and writes before and after the switch. |
| ROUTE-06 | P0 | On B, try to remove required coverage from a managed subscription. | detach-ddl, drop-last-business, set-without-last-business, remove-without-refresh | **Reject**. Check the old subscription still delivers a new index and order. |
| ROUTE-07 | P0 | On A, unregister and wait for all nodes → make a compatible local comment → insert a row → detach intentionally. | direct, cascade | Tracking stops everywhere. The comment stays on A. Native DML still arrives until detachment. |
| ROUTE-08 | P1 | After detachment, independently reconcile definitions and rows. Reattach and register again. | previously-empty, previously-populated | **Sync** resumes from the verified baseline. No historical data is copied twice. |
| ROUTE-09 | P1 | Check downstream coverage from a selected node. | covered-relay, terminal, unrelated-stream, missing-ddl, offline-slot | **Check**. Covered relay returns true. Terminal and unrelated-only return false. Missing DDL or an unverifiable slot yields a diagnostic. Check the next hop independently. |
| ROUTE-10 | P1 | Pause and resume replication or change the local capture setting on B. | disable-enable, local-capture-off | A disabled subscription queues both DDL and rows while its slot retains them. Disabling local capture alone still allows incoming changes. |
| ROUTE-11 | P0 | Use `origin = none` on both links of a cascade. Restore `origin = any` on the second link. | source, relay, restored | **Check**. B receives A's changes. C receives B's local marker but misses A's table. The relay warns and returns false. After reconnection a new registration, column and row arrive. Earlier changes stay missing. |
| ROUTE-12 | P0 | Limit business publication actions on one fan-out branch. Restore them with an overlapping publication. Remove one row on B and update it on A during a rename. | delete, truncate, writes, overlap, missing-update | **Check** the slot warning and the omitted operations. DDL and the other branch still progress. Restoring coverage affects future writes. A missing update increments `confl_update_missing` while the rename and insert commit. Repair the row and update again. |
| ROUTE-13 | P1 | Use binary COPY and replication with enum, array, JSONB and bytea columns. Switch to text and rename a column. | binary, text | **Sync**. Compare old and new rows including array lower bounds and zero bytes. Verify a later update and insert through the renamed column. |
| ROUTE-14 | P0 | Specify the expected slots for managed migrations during fan-out. | owner, inactive, missing, unmatched, scoped, commit, rollback | Reject a missing or unmatched required destination, including a disconnect before commit. Preserve the correct requirements across savepoints. |
| ROUTE-15 | P0 | Mix implicit and explicit readiness checks, roll back inner changes, lose a slot and try local two-phase commit. | mixed, outer, scoped, disappeared, prepare, dml, unguarded, noop, concurrent | Retain each statement's scope and previous matches at commit. Reject PREPARE only while guarded migrations remain. |
| ROUTE-16 | P0 | Replicate native and registered regclass references across different object OIDs. Switch binary transport off. | binary, text | **Check** the binary warning and the referenced object on both nodes. New text values resolve by name. Older binary rows retain the foreign OID. |
| ROUTE-17 | P0 | Replace an all-tables route with a schema route in a nested savepoint. Release it, undo the outer change and then retry. | rollback, switch | **Sync**. Only committed events carry the respective publication names. Both subscribers receive historical values and later inserts. |

## Operations and recovery

Use the [operations guide](docs/operations.md) as the operator's playbook. After a repair, verify the registration inventory, definitions, old rows, queued rows, a fresh change and an unrelated write. Repeat downstream. Compare error and conflict counts with their pre-test values.

| ID | Priority | Starting point and user action | Run | Expected result |
| --- | --- | --- | --- | --- |
| OPS-01 | P1 | Run the status report against a known condition. | publisher-only, healthy, disabled, lock-wait, initial-copy, missing-mapping | **Check**. Identify the correct subscription, table and state, or the absence of an incoming subscription. No data changes. |
| OPS-02 | P0 | Compare schemas, data and the expected inventory after deliberate drift. | missing-index, wrong-default, different-formula, stale-old-row, missing-registration | **Check**. Identify the actual difference even when later rows match. A schema comparison alone cannot detect a stale row. |
| OPS-03 | P1 | Preview retained history, apply cleanup, then resume a lagging subscriber with retained WAL. | publisher, relay | Preview changes nothing. Cleanup removes only eligible local history, leaves registrations intact and does not prevent catch-up. |
| OPS-04 | P1 | Try cleanup with an invalid retention period. | zero, negative, infinite | **Reject**. No history or business rows are removed. |
| REC-01 | P0 | Add a column of an enum type missing on B, write through it and queue a separate payment. | auto-retry, disabled-on-error | **Blocked**. Restore only the missing type and enable if necessary. The original column, row and payment arrive once. |
| REC-02 | P0 | Interrupt delivery while a transaction changes orders and payments. Retain the required WAL. | disconnect, subscriber-crash-during-apply, publisher-restart-after-commit | **Sync** after reconnection. No partial transaction, duplicate order or lost update. |
| REC-03 | P0 | Discover that a change was already missed, or that the old stream cannot resume. | acknowledged-drift, missing-slot, lost-wal | **Check**. Pause changes. A membership refresh cannot reconstruct history. Reconcile or rebuild from a verified snapshot, reconnect and verify fresh progress. |
| REC-04 | P0 | Restore a full publisher backup to an empty database, then reconnect an already matching subscriber. | ordinary-names, same-name-different-schemas | **Sync**. Use different local table IDs on restore. Preserve registrations by qualified name and original timestamps. One correct `p_ddl`, no old DDL replay. A new index and row both arrive. |
| REC-05 | P1 | Restore an older backup without a registration inventory. | base | **Check** against a separate table list. Re-enroll verified tables before allowing migrations. Prove new DDL arrives. |
| REC-06 | P0 | Provision a database with the extension already installed. | template-clone, promoted-physical-standby | A template clone has a distinct stable identity and can receive DDL. A promoted physical standby retains the writer's identity. Verify the next migration. |
| REC-07 | P0 | Switch writers after stopping source writes, checking catch-up and explicitly synchronizing sequence counters. | serial, identity-step-five | Verify the first new key is 4 after 1–3, or 20 after 10 and 15. No duplicates. The old writer stays fenced. |
| REC-08 | P0 | The old writer is unreachable and its final sequence values are unknown. | base | **Check**. Keep writes paused until the old writer is isolated, data reconciled and safe next keys established. A matching maximum ID alone is insufficient. |
| REC-09 | P1 | After REC-07, try to add a column on the new writer while the incoming subscription is disabled. Then permanently retire the subscription with the former writer offline and retry. | paused, retired | **Reject** while paused. After retirement, retain registration timestamps, backfill all prior rows and write through the new column using the next key. Clean up the inactive slot in isolation. |
| REC-10 | P0 | A missing type on B blocks a migration after DDL and writes to two tables. Reconcile the entire transaction on B while disabled, then skip its finish LSN and resume. | skip | **Blocked** without partial changes or later payments. **Check** both tables before skipping. The next payment, a rename and new writes arrive once. |
| REC-11 | P0 | Pause a failover subscription and synchronize its slot to a physical standby. Commit a migration and writes, wait for physical replay, stop A and promote the standby. | failover | **Sync**. Reconnect using the retained slot at its acknowledged position. Verify identity, registrations, pending changes and a fresh migration with no duplicates or new copy. |
| REC-12 | P0 | Enable require_ready_ddl and pause the subscription. Resume it, then promote a physical standby without a failover slot. | reconnect, absent | Reject managed migrations while disconnected, allow them after reconnect and reject them again when the slot is missing. |
| REC-13 | P0 | Promote a physical standby of a paused subscriber while a migration is queued. | subscriber | Preserve replication origin progress, registrations and READY mappings. Apply queued and new transactions once. |
| REC-14 | P0 | Promote a subscriber during apply or promote the middle node of a cascade. | inflight, repeat, spill, cascade | Replay both DDL and writes exactly once after each promotion, including spilled transactions. Verify the next migration. |
| REC-15 | P0 | Check promotion positions against the publisher before takeover. | unsynced, position, lag, ready, stale, no-sync | Force promotion in an isolated test with missing WAL and verify that the ordinary write history is incomplete. Distinguish a missing slot, a different acknowledged position, and delayed physical replay. Check all positions again after catch-up. |
| REC-16 | P1 | Clean up channel history during a backlog and an open migration. | cleanup | Resume via retained WAL and verify committed DDL and data. |
| REC-17 | P0 | Promote both a caught-up subscriber and a disconnected standby that missed an acknowledged transaction. | ready, behind, origin, unknown, marker | Require the original subscription, physical replay cutoff, upstream origin and READY mappings before resumption. A new marker alone cannot prove continuity. |
| REC-18 | P0 | A missing enum disables apply during a migration. Promote B's caught-up standby, retry once before repairing the type and again after repair. | disabled, promote, blocked, retry, next | **Blocked** on both attempts without the enum. No partial changes, later payment or skipped transaction. Preserve the subscription, origin and READY mappings. **Sync** the whole backlog once after repair, then rename the column and exercise both defaults. |
| LOAD-01 | P2 | Register and alter 1,000 tables with 20 initial rows and one post-change row per table. | base | **Sync**. Check the expected inventory, all 21 rows per table and each new definition. Report elapsed time and lag. |
| LOAD-02 | P2 | Insert 100,000 rows → add a column → insert another 100,000 in the same transaction. | commit, rollback | **Sync** both row shapes or **Undo** everything. Compare keys and values for both batches. |
| LOAD-03 | P2 | Run 20,000 single-row transactions from eight clients during migrations. | fan-out, cascade | Compare committed keys, values, indexes and errors at each destination. Record writer latency and time to catch up after writes stop. |
| LOAD-04 | P2 | Run four writers during repeated default changes and index rebuilds. Pause one subscriber, observe a payment on a live subscriber, then resume the paused one. | soak | **Sync** the backlog and final payment. Verify every increment, row, registration, column, default and index. Check for apply errors and missing updates. Record latency, WAL, storage, I/O and catch-up times. |
| LOAD-05 | P2 | Register 20 tables with 64 data columns each, one historical row and three indexes per table. Add a non-null column and insert a second row. | source, sink, errors | **Sync** all definitions, valid indexes, defaults and both complete rows, with zero apply or table synchronization errors. Use `PG_DDLSYNC_SCALE=full` for 10,000 tables. |

## Case examples

For a first pass, generate `START-01.base`, `JOIN-03.initial-copy`, `COL-02.live`, `TX-01.rollback`, `ROUTE-04.rename` and `REC-01.disabled-on-error`. These six cases exercise fresh setup, existing data, a common migration, rollback, a rejected change and recovery after a committed change.

### COL-02.live

Start with order 1 on A and B. Run the following migration on A as the table owner.

```sql
ALTER TABLE app.orders ADD COLUMN discount integer NOT NULL DEFAULT 10;
```

Check the definition and order 1 on each node before continuing. Then run these writes on A.

```sql
INSERT INTO app.orders (id, qty) VALUES (2, 5);
INSERT INTO app.orders (id, qty, discount) VALUES (3, 6, 50);
INSERT INTO app.payments VALUES (101);
```

After payment 101 arrives, query both nodes in key order.

```sql
SELECT id, qty, discount FROM app.orders ORDER BY id;
```

| id | qty | discount | What this proves |
| ---: | ---: | ---: | --- |
| 1 | 4 | 10 | Historical row was backfilled. |
| 2 | 5 | 10 | Omitted value used the default on A. |
| 3 | 6 | 50 | Explicit value survived. |

Verify that B also defines `DEFAULT 10` and `NOT NULL`. A row sent with 10 does not prove the default exists on B. On each node, attempt an explicit NULL inside a separate transaction and roll it back. Confirm that the constraint rejected the value and no row remains.

### ROUTE-04.rename and REC-01.disabled-on-error

| Checkpoint | ROUTE-04.rename | REC-01.disabled-on-error |
| --- | --- | --- |
| Given | Start with `qty DEFAULT 9`. B subscribes to `p_east`, C to `p_west`. Both carry orders and both subscriptions include `p_ddl`. | Only A defines enum `app.grade` with labels `A` and `B`. B disables its subscription on error. |
| When | Rename `p_east` on A. B has no other route to orders. | In one transaction on A, add `grade app.grade` and insert an order with grade `A`. Commit, then insert payment 102. |
| Immediately | A rejects the rename. Both original publications remain. | A commits. B reports the missing type. Neither the new column, the new order nor payment 102 is visible there. |
| Next action | Keep `p_east`, change the `qty` default on A to 42 and insert with the value omitted. | Create only the matching enum on B and enable the subscription. |
| Pass condition | B and C both define the new default and have exactly one copy of the new row with 42. | B has the column, one correctly graded order and one payment 102. A later write arrives. |

## Checking routine coverage

CI checks all three priorities, using the short P2 workloads. It also runs the [binary upgrade rehearsal](docs/validation.md#upgrade-rehearsal) from 1.1.0. That rehearsal needs a separate installation and is reported independently of matrix counts. For a routine local check after a successful `make check`, run `perl tools/check_matrix.pl` from the extension directory. For a separate build tree, pass its `tmp_check/log` directory as the argument. The command compares P0 and P1 IDs with passing TAP descriptions. It reports missing IDs and unknown names. The full matrix requires PostgreSQL built with libxml and ICU, plus installed `en_US.UTF-8` and `de_DE.UTF-8` locales. TAP skips cases whose prerequisites are missing and the checker reports their IDs.

To include P2 as in CI, use the following commands from the PostgreSQL source root. The load suite reports timings in the TAP log. Compare results on equivalent machines. There is no fixed latency threshold.

```sh
PG_DDLSYNC_LOAD=1 make -C contrib/pg_ddlsync check
(cd contrib/pg_ddlsync && PG_DDLSYNC_LOAD=1 perl tools/check_matrix.pl)
```

For rows listing names in **Checks**, each passing TAP description names a specific observation as `ID.key@check`, for example `INDEX-10.swap@delete-sub`. Each observation must have its own assertion. The checker rejects missing, duplicate or unknown checks. A skipped assertion cannot satisfy a check. For other rows, the checker counts each ID once even when several assertions share it. Review those assertions against the expected result. A matching label alone cannot establish that the test checks the right result.

### Sustained writes and delayed delivery

`LOAD-04.soak` defaults to six seconds of writes, two direct subscribers and a total target of 200 transactions per second. Use at least four seconds, two subscribers and ten transactions per second. Run a longer qualification on a dedicated host with enough CPU, memory and disk for each local cluster and retained WAL. For example, to run for 24 hours with eight subscribers, use the following command from the PostgreSQL source root.

```sh
PG_DDLSYNC_LOAD=1 PG_DDLSYNC_SOAK_SECONDS=86400 \
  PG_DDLSYNC_SUBSCRIBERS=8 PG_DDLSYNC_SOAK_TPS=1000 \
  make -C contrib/pg_ddlsync check PROVE_TESTS=t/091_soak.pl
```

Four pgbench clients update 1,024 keys. The table owner changes the default and rebuilds an index about every 30 seconds on long runs. One subscriber pauses for half the run or approximately 60 seconds, whichever comes first. Watch disk space and the per-round samples in `contrib/pg_ddlsync/tmp_check/log/regress_log_091_soak`. They report WAL generated since startup of the writers, maximum slot backlog and retention, database size, cumulative PostgreSQL read and write bytes on the publisher, and memory allocated to the persistent DDL session.

Compare the writer, table lock acquisition and migration p50, p95 and p99 latencies, time to replay the queued marker and time to reach the final marker everywhere. Writer latency includes scheduling delay at the requested rate. Long runs sample about 50,000 transactions. The migration measurement includes acquiring the table lock and collecting the memory sample. Set `PG_TEST_TIMEOUT_DEFAULT` in seconds if a single catch-up operation needs more than the TAP timeout. A short run checks the workflow only.

## Adding cases

1. Start in this matrix before writing a new test. Find the row by **user intent**. Reuse the same ID for equivalent SQL spellings with the same observable behavior. Add a named `Run` key for a distinct input. Add a row for a new decision, operation or outcome. Add a grid column only for a reusable stage that changes many operations.
2. Use a permanent `FAMILY-NN` row ID and lowercase keys containing letters, digits or hyphens. Never reuse retired IDs or renumber rows for display. Keep `base` when extending a single-case row and explain what it means. For a new grid row, decide every cell explicitly.
3. Specify a valid setup, one deliberate difference, the issuing node, the commit boundary, expected recipients and observable pass criteria. If an expectation is undecided, record the question separately before generating a pass/fail case.
4. For a regression, preserve the smallest failing user workflow and a nearby successful control. Add an explicit combination when two dimensions interact, as in MIX-01. Expand only the listed keys and cells. Avoid a Cartesian product of every SQL operation, topology and failure.
5. Put the exact case ID in the generated test name or description. A test may cover several IDs if each has independent evidence. Count a case as covered only when every required observation is asserted. Track results separately by revision so the matrix remains a stable specification.

For example, to test comment removal on a different supported object, add its key to `MIX-06`. A different spelling of the same removal keeps its ID. A request to remove the comment locally on a subscriber has a different outcome and belongs under `TX-07`.

Use this record for each generated case, regardless of the testing tool.

```text
ID and priority
User goal
Given     Nodes, roles, routing, object definitions, initial rows
When      Ordered actions by node and session, commit or rollback
Then      Outcome at the issuer and each included or excluded destination
Evidence  Expected definitions, row values, errors and progress marker
Recovery  Trigger for retry, corrective action and follow-up operation if needed
```
