# swarm-pg

A client for PostgreSQL, written in [swarm](https://github.com/bllyanos/swarmlang) alone. It is
experimental, like swarm itself.

```sh
swarm add git@github.com:bllyanos/swarm-pg.git
```

It is imported as `pg`, and needs swarm 0.3.

```swarm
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

[sworm](https://github.com/bllyanos/sworm) makes tables of structs with it, and asks for their rows.

## Statements

| | |
| --- | --- |
| `call Run(sql)` | how many rows it changed. Can be several statements with `;`, which count together |
| `call Run(sql, values)` | the same for one statement, with values for its places |
| `call Query(sql, values)` | all rows |
| `call First(sql, values)` | the first row, if there is any |

- **Values never stand in the text of a statement**, so nobody can break out of them. A tuple or a list
  fills `$1`, `$2` and so on, and one value fills `$1`. A struct or a map fills `:name`.
- **A list is several values.** One value that is a list stands in another one:
  `call Query("... where id = any($1)", [[1, 2, 3]])`.
- **A row** becomes a struct or a map by the names of its columns, a tuple by their order, or a single
  value. `@pg.Name("created_at")` before a field gives it another name in tables.
- **Structs in a tuple** for a join: `select u.id as "0.id", p.id as "1?.id", p.title as "1?.title" from ...`
  is a `(User, Option[Post])`. The number says to which part of the tuple a column belongs, and with a `?`
  the part is `None` if all of its columns are NULL. For fields with a `@json.Name`, that is the name here.
- A statement with values is prepared once for each connection, and only sent again after that.
- **`call` gives up after 5 seconds**, as always in swarm, and the server goes on. `within 60_000` waits
  longer, and `?statement_timeout=5000` in the address stops the server too.

| Postgres | swarm |
| --- | --- |
| `int2`, `int4`, `int8` | `Int` |
| `float4`, `float8` | `Float` |
| `numeric` | `Decimal`, with all of its digits |
| `bool` | `Bool` |
| `timestamptz`, `timestamp` | `Int`, a moment as in `time.now()`. `created::text` gives a text |
| `json`, `jsonb` | any type that fits, or `Json` |
| `bytea` | `Bytes` |
| lists, like `int[]` | `List` |
| all others, like `text`, `uuid`, `date` and enums | `String`, or a type whose shapes have no fields |
| NULL | `None` |

## Transactions

```swarm
moved = pg.transaction(db, tx -> do
  call Run("update accounts set amount = amount - $1 where id = $2", (10, from)) on tx?
  call Run("update accounts set amount = amount + $1 where id = $2", (10, to)) on tx
end)
```

- All of it counts if the function gives an `Ok`. An `Err` or a crash takes everything back, and so does
  a statement that failed, even if nobody looked at its `Err`.
- **Only what goes to `tx` belongs to it.** With `db` it goes over another connection.
- `pg.transaction(tx, ...)` in there can fail on its own.

## Channels

`pg.listen` tells an actor what is said on some channels, and `pg.notify` says something there:

```swarm
server Orders do
  on Notified(_: String, id: String), do: io.print("a new order:", id)
  on Missed, do: io.print("look at the table again")
end

pg.listen(db, ["orders"], spawn Orders())?
pg.notify(db, "orders", "17")?
```

- **In a transaction**, `pg.notify(tx, ...)` is heard when that counts, and never if it does not.
- **It has a connection of its own**, beside those of the pool. If that breaks, it makes a new one, tries again
  as long as it takes, and then sends `Missed`: nobody keeps what was said in between. So what counts
  stands in a table, and a message only says that it is worth a look.
- **An actor that is slow** only makes its own listener wait. Postgres then keeps the messages, 8 GB of
  them if nothing else is set.
- A text has up to 8,000 bytes, and the name of a channel up to 63. It is taken as it is, with capitals and all.
- It ends with the actor or with the pool, or with `cast Close on` what `pg.listen` gives.

## Much data

```swarm
count = pg.copy_in(db, "copy numbers (id, name) from stdin", out -> do
  cast Send(pg.line([Some("1"), Some("one")])) on out
  cast Send(pg.line([Some("2"), None])) on out
  Ok()
end)?

size = pg.fold_copy(db, "copy numbers to stdout (format csv)", 0, (size, piece) -> Ok(size + bytes.length(piece)))?

sum = pg.fold_rows(db, User, "select * from users where age > $1", 18, 0, (sum, user) -> Ok(sum + user.id))?
```

- **None of it is in the memory as a whole.** Whoever is faster waits for the other side.
- **`copy_in`** counts as a whole or not at all: an `Err` or a crash takes it back. If the server
  wants no more, as after a row that does not fit, the function is stopped.
- **`pg.line`** writes a row as `copy` wants it, so no text can break out of its place. Everything else that
  Postgres takes, like `(format csv)`, goes as it is.
- **`fold_copy`** gives whole rows, one or several in a piece.
- **`fold_rows`** gives rows as values of a type, and gets them in pieces of about 256 KB. In a transaction the
  function can send other statements to `tx` in between. With a pool it is a transaction of its own.
- A single row still has to fit in the memory.
- With `tx` they belong to that transaction. During a `copy`, every other statement for `tx` is an `Err`.

## Jobs

The module `jobs` of swarm works with a pool as it does with SQLite, and then several machines share the
work:

```swarm
emails: Queue[Email] = jobs.queue(db, "emails")?
pg.transaction(db, tx -> jobs.add(jobs.within(emails, tx), Email(to: "ada@example.com")))?
spawn App(jobs.work(emails, send))      # a supervisor with a jobs.Worker, on every machine
```

Each job goes to one worker. If its machine is gone, another one does it half a minute later. The
clock of the database counts, and not those of the machines.

## Nodes of a cluster

Programs that [work as one](https://github.com/bllyanos/swarmlang/blob/main/docs/guide/cluster.md) have to find each
other. If they share a database anyway, nothing else is needed for that:

```swarm
cluster.join(cluster.Settings(find: pg.nodes(db), secret: options.unwrap(system.env("CLUSTER_SECRET"))))
```

Every node writes the address at which Postgres sees it into the table `cluster_nodes`, every 5 seconds, and one that
was silent for 30 is taken off. If the database is gone for a while, the nodes stay together: they only cannot
find new ones. `pg.nodes(db, 7001)` is for another port.

- This needs swarm 0.4, and the rest of this package works with 0.3.
- It does not work through PgBouncer, as Postgres then only sees that.

## Mistakes

An `Err` is a text with the code of Postgres at its end, and `pg.code` finds that:

```swarm
match call Run("insert into users (name) values ($1)", name) on db do
  Ok(_) -> "welcome"
  Err(why) -> if pg.code(why) == Some("23505") do "this name is taken" else "sorry" end
end
```

If a connection breaks, the next statement makes a new one. The one that was on its way is an `Err`, as
nobody knows whether it was done. It is never sent twice.

## The address

`postgres://name:password@host:5432/database`, and behind a `?` with `&` between them:

- `sslmode=require`: everything goes over TLS. **The server always has to prove who it is**, as with
  `verify-full` elsewhere. `sslrootcert=ca.pem` names the certificates to trust, if they are not those of
  the system. Without `sslmode`, nothing is encrypted.
- `pool=20`: at most so many connections. It is 10 if nothing is said, and they are made when needed.
  When all of them are busy, statements wait in a row, and each gets the first one that is free.
- Whatever Postgres knows, like `statement_timeout=5000`, `search_path=shop` or `application_name=shop`.

The password goes by SCRAM. MD5 is refused, and a password in the open only goes over TLS.

## What it cannot do yet

- Stopping a statement on the server when nobody waits for it any more, other than with
  `statement_timeout`.

## Tests

`./test.sh` starts a Postgres in Docker, runs the tests, and takes it away again. `./test.sh postgres:18`
takes another version.
