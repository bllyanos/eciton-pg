# tetramorium-pg

A PostgreSQL client for [Tetramorium](https://github.com/bllyanos/tetramorium-lang), written entirely in Tetramorium. It has a connection
pool, typed rows, transactions, `LISTEN`/`NOTIFY` and `COPY`.

**Status: experimental**, like Tetramorium itself. The API can change with every version. It needs Tetramorium 0.6.

**[Documentation](https://terium.editiano.com/orm/postgres/index.html)**, together with that of the ORM

## Installation

```sh
terium add github.com/bllyanos/tetramorium-pg
```

The module is imported as `pg`.

## Usage

```terium
import io
import pg

struct User do
  id: Int
  name: String
  age: Option[Int]
end

fn work() Result[Void, String] do
  db = pg.connect("postgres://app:secret@localhost/shop")?
  call Run("create table if not exists users (id bigserial primary key, name text not null, age int)") on db?

  call Run("insert into users (name, age) values ($1, $2)", ("ada", 36)) on db?
  users: List[User] = call Query("select * from users where age >= $1", 18) on db?
  first: Option[String] = call First("select name from users order by id") on db?

  io.print(users, first)
  Ok()
end

fn main() do
  io.print(work())
end
```

[orm](https://github.com/bllyanos/tetramorium-orm) is an ORM that works with this client.

## Statements

| | |
| --- | --- |
| `call Run(sql)` | returns the number of affected rows. Several statements, separated by `;`, are atomic |
| `call Run(sql, values)` | the same for a single statement with parameters |
| `call Query(sql, values)` | returns all rows |
| `call First(sql, values)` | returns the first row, or `None` |

- **Values are bound as parameters**, and are never part of the SQL string. This prevents SQL injection. A tuple or a
  list fills `$1`, `$2` and so on, and a single value fills `$1`. A struct or a map fills named placeholders like
  `:name`.
- **A list is several parameters.** To pass an array as one parameter, wrap it in another list:
  `call Query("... where id = any($1)", [[1, 2, 3]])`.
- **Rows are decoded into types.** A struct or a map takes the columns by name, a tuple by their order, and with a
  single column a row is that value. `@pg.Name("created_at")` before a field sets its column name.
- **Structs in a tuple** are for joins: `select u.id as "0.id", p.id as "1?.id", p.title as "1?.title" from ...`
  is a `(User, Option[Post])`. The number is the index in the tuple. With a `?`, that element is `None` if all of its
  columns are NULL. Fields with a `@json.Name` use that name here.
- **Prepared statements:** a statement with values is prepared once for each connection, and reused after that.
- **The timeout of a `call` is 5 seconds**, as always in Tetramorium, but the statement continues on the server.
  `within 60_000` waits longer, and `?statement_timeout=5000` in the connection URL also cancels it on the server.

| PostgreSQL | Tetramorium |
| --- | --- |
| `int2`, `int4`, `int8` | `Int` |
| `float4`, `float8` | `Float` |
| `numeric` | `Decimal`, with full precision |
| `bool` | `Bool` |
| `timestamptz`, `timestamp` | `Int`, a timestamp like `time.now()`. `created::text` returns a string |
| `json`, `jsonb` | any type that matches, or `Json` |
| `bytea` | `Bytes` |
| arrays, like `int[]` | `List` |
| all others, like `text`, `uuid`, `date` and enums | `String`, or a sum type whose variants have no fields |
| NULL | `None` |

## Transactions

```terium
moved = pg.transaction(db, tx -> do
  call Run("update accounts set amount = amount - $1 where id = $2", (10, from)) on tx?
  call Run("update accounts set amount = amount + $1 where id = $2", (10, to)) on tx
end)
```

- The transaction is committed if the function returns an `Ok`. It is rolled back after an `Err`, a crash, or a failed
  statement, even if its `Err` was ignored.
- **Only statements that are sent to `tx` belong to it.** Those sent to `db` use another connection.
- `pg.transaction(tx, ...)` is a nested transaction (a savepoint), which can be rolled back on its own.

## LISTEN and NOTIFY

`pg.listen` subscribes an actor to channels, and `pg.notify` sends a notification:

```terium
actor Orders do
  on Notified(_: String, id: String), do: io.print("a new order:", id)
  on Missed, do: io.print("look at the table again")
end

pg.listen(db, ["orders"], spawn Orders())?
pg.notify(db, "orders", "17")?
```

- **In a transaction**, `pg.notify(tx, ...)` is delivered on commit, and never after a rollback.
- **It uses a dedicated connection**, in addition to those of the pool. If that is lost, it reconnects, retries until
  it succeeds, and then sends `Missed`, as PostgreSQL does not keep notifications for disconnected clients. So store
  important data in a table, and use a notification only as a signal to query it.
- **A slow actor** only blocks its own listener. PostgreSQL queues the notifications in the meantime, up to 8 GB by
  default.
- A payload is limited to 8,000 bytes, and the name of a channel to 63 bytes. Names are case-sensitive.
- The subscription ends with the actor or the pool, or with `cast Close on` the address that `pg.listen` returns.

## Bulk data

```terium
count = pg.copy_in(db, "copy numbers (id, name) from stdin", out -> do
  cast Send(pg.line([Some("1"), Some("one")])) on out
  cast Send(pg.line([Some("2"), None])) on out
  Ok()
end)?

size = pg.fold_copy(db, "copy numbers to stdout (format csv)", 0, (size, piece) -> Ok(size + bytes.length(piece)))?

sum = pg.fold_rows(db, User, "select * from users where age > $1", 18, 0, (sum, user) -> Ok(sum + user.id))?
```

- **The data is streamed** and never in memory as a whole. The faster side waits for the slower one (backpressure).
- **`copy_in`** is atomic: an `Err` or a crash rolls it back. If the server reports an error, for example for an
  invalid row, the function is stopped.
- **`pg.line`** encodes a row in the text format of `copy`, and escapes special characters. All other formats of
  PostgreSQL, like `(format csv)`, can be sent as they are.
- **`fold_copy`** passes complete rows to the function, one or several in a chunk.
- **`fold_rows`** decodes rows into a type, and fetches them in batches of about 256 KB. In a transaction, the function
  can send other statements to `tx` in between. With a pool, it runs in a transaction of its own.
- A single row still has to fit in memory.
- With `tx`, they are part of that transaction. During a `copy`, every other statement for `tx` returns an `Err`.

## Background jobs

The module `jobs` of the standard library works with a pool as it does with SQLite. Several machines can then share the
work:

```terium
emails: Queue[Email] = jobs.queue(db, "emails")?
pg.transaction(db, tx -> jobs.add(jobs.within(emails, tx), Email(to: "ada@example.com")))?
spawn App(jobs.work(emails, send))      # a supervisor with a jobs.Worker, on every machine
```

Each job is taken by one worker. If its machine fails, another worker retries the job after half a minute. All times are
those of the database server, so the clocks of the machines do not matter.

## Cluster discovery

The nodes of a [cluster](https://github.com/bllyanos/tetramorium-lang/blob/main/docs/guide/cluster.md) have to discover each
other. If they share a database, that needs no other service:

```terium
cluster.join(cluster.Settings(find: pg.nodes(db), secret: options.unwrap(system.env("CLUSTER_SECRET"))))
```

Every 5 seconds, each node writes its address, as PostgreSQL sees it, into the table `cluster_nodes`. A node without a
heartbeat for 30 seconds is removed. If the database is unavailable, the nodes stay connected, but cannot discover new
ones. The default port is 7000, and `pg.nodes(db, 7001)` sets another one.

This does not work through PgBouncer, as PostgreSQL then only sees the address of the proxy.

## Error handling

An `Err` is a string that ends with the SQLSTATE error code of PostgreSQL. `pg.code` extracts it:

```terium
match call Run("insert into users (name) values ($1)", name) on db do
  Ok(_) -> "welcome"
  Err(why) -> if pg.code(why) == Some("23505") do "this name is taken" else "sorry" end
end
```

If a connection is lost, the next statement opens a new one. A statement that was in progress returns an `Err`, as it is
unknown whether it was executed. It is never retried automatically.

## Connection URL

`postgres://name:password@host:5432/database`, with these parameters after a `?`, separated by `&`:

- `sslmode=require`: encrypts the connection with TLS. **The certificate of the server is always verified**, like
  `verify-full` in other clients. `sslrootcert=ca.pem` is a file with trusted root certificates, instead of those of
  the system. Without `sslmode`, the connection is not encrypted.
- `pool=20`: the maximum number of connections, 10 by default. They are opened on demand. If all of them are in use,
  statements wait in a FIFO queue for the next free one.
- All run-time parameters of PostgreSQL, like `statement_timeout=5000`, `search_path=shop` or `application_name=shop`.

Passwords are authenticated with SCRAM-SHA-256. MD5 is refused, and a cleartext password is only sent over TLS.

## Limitations

- A statement is not cancelled on the server when its caller has timed out, except with `statement_timeout`.

## Tests

```sh
./test.sh                # starts PostgreSQL in Docker, runs the tests, and removes the container
./test.sh postgres:18    # uses another image
```

## License

Licensed under either of

- [Apache License, Version 2.0](LICENSE-APACHE)
- [MIT license](LICENSE-MIT)

at your option.

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in this project by you,
as defined in the Apache-2.0 license, shall be dual licensed as above, without any additional terms or conditions.
